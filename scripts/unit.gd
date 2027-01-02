class_name Unit
extends Node3D

const UnitData := preload("res://scripts/unit_data.gd")
const Personalities := preload("res://scripts/personalities.gd")
const CombatActions := preload("res://scripts/combat_actions.gd")
const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")

const SEPARATION_RADIUS := 2.0
# Per-type footprints (Phase 13): `body_size` in units.json scales the 3D box
# model and derives an axis-aligned collision footprint (`sep_ext`, half-width
# and half-depth in metres including clearance). Separation resolves like an
# AABB overlap — a wide cavalry horse claims more room than a foot archer — so
# units of different sizes can never stack on the same square metre.
const SEP_MARGIN := 0.2 # extra clearance added to each body half-width/depth
# Legacy fixed tick; per-type `atk_rate` in the unit data supersedes it.
# Kept as the fallback cadence for data without an atk_rate.
const ATTACK_TICK := 1.0 # seconds between attack ticks

# --- Morale / routing constants (Phase 12) ---------------------------------
const CHARGE_WINDOW := 1.5 # a unit counts as charging this long after moving
const MORALE_HIT_FACTOR := 80.0 # full-strength-wound morale erosion scale
const MORALE_RECOVER := 4.0 # morale regained per second out of enemy contact
const MORALE_ROUT := 25.0 # below this the unit routes (flees)
const MORALE_RESUME := 55.0 # a routed unit must recover to this to rally
const LABEL_UPDATE_INTERVAL := 0.25
const CHASE_RANGE_FACTOR := 1.5 # ranged units chase up to this x range
# Immediate self-defense threat radius while advancing toward a soft-goal
# designated attack target (Phase 14).
const IMMEDIATE_THREAT_MIN := 4.5

# --- MD-style neighbor-list reuse -----------------------------------------
# Instead of re-scanning the whole battlefield every frame (O(n^2) per tick),
# a unit caches its current enemy and only re-scans when:
#   * the cached target dies / becomes invalid, or
#   * TARGET_REFRESH seconds of SIMULATED time have passed.
# This mirrors Verlet neighbor lists in molecular dynamics: expensive list
# updates happen on an interval (with a skin of extra range), while the cheap
# per-step work only touches the cached neighbours. The stagger below spreads
# re-scans across frames so no two units thrash at once.
const TARGET_REFRESH := 0.5
const TARGET_STAGGER := 0.35
# A cached target is still worth keeping while within chase range + this skin.
const TARGET_KEEP_MARGIN := 1.5

var type_id: String = "sword"
var custom_display_name: String = ""
var team: int = 0 # 0 = player (blue-ish), 1 = enemy (red-ish), 2 = building
var hp: float = 100.0
var max_hp: float = 100.0
var dead: bool = false

# Stable spawn-order index assigned by BattleManager; -1 in standalone tests.
var sim_index: int = -1

var target_pos: Vector3 = Vector3.ZERO
var has_move_order: bool = false
var retreating: bool = false
var escaped: bool = false
var _attack_target = null # backing field for `attack_target`
# Designated target squad (Phase 14): when attacking a unit that belongs to a
# squad, automatically switch `attack_target` to another living member of the
# same squad upon its death, clearing only when the entire squad is destroyed.
var attack_target_squad: int = -1
# Setting `attack_target = null` externally cancels the squad target too, while
# internal death detection in `_refresh_attack_target()` reads `_attack_target`
# directly so it can auto-switch to the next surviving squad member.
var attack_target:
	get:
		return _attack_target
	set(v):
		_attack_target = v
		if v == null:
			attack_target_squad = -1
var selected: bool = false

# Ammunition for ranged types: -1 means unlimited. Out of arrows the unit holds
# fire instead of swishing empty bows at point-blank range.
var ammo_left: int = -1
# Set by a "fire at range" attack order: the unit stops at its weapon range and
# shoots instead of closing to melee. Derived from volley_mode when the order
# is issued (see BattleManager._issue_orders_to).
var order_ranged: bool = false

# Per-unit ranged orders (Phase 9). volley_mode: true = hold at weapon range
# and fire, false = close in for melee. snipe_mode: fire ONLY on an explicit
# attack order — a sniping unit holds its fire even inside weapon range.
# Defaults come from the unit type's "default_volley" / "default_snipe" fields
# in units.json, or the battle-wide settings when the type omits them.
var volley_mode: bool = true
var snipe_mode: bool = false

# Squad membership (Phase 9): squad number, -1 = unassigned. Unlike groups,
# a unit belongs to AT MOST ONE squad; squads are commanded as a single unit.
var squad_id: int = -1

# Destructible buildings (Phase 11): static, team-2 obstacles that both armies
# can order attacks against but which auto-targeting ignores. They block
# movement through their `sep_radius` and fight back with their own attack.
var is_building: bool = false
# Optional pluggable AI behavior id from `units.json` -> `"ai"` (Phase 15).
var ai_id: String = ""
var sep_radius: float = SEPARATION_RADIUS # largest footprint half-extent (queries)
# Collision footprint half-extents (x, z) including SEP_MARGIN — set from the
# unit type's `body_size` in setup(). Defaults match a 1.6m foot soldier.
var body_size := Vector3(1.6, 1.4, 1.6)
var sep_ext := Vector2(SEPARATION_RADIUS, SEPARATION_RADIUS)

# Derived armor delta from scavenged equipment (cold appearance stays in
# BattleManager.appearance_store — hot struct carries only a single float).
var armor_bonus_from_gear: float = 0.0

var _attack_cd := 0.0
var _label_timer := 0.0
var _fighting := false
var free_roam := false
var _swing_eff := 1.0

# --- Phase 20: Action-frame combat, 16 personalities & duels ---------------
var personality_id: String = "ISTJ"
var combat_action: int = CombatActions.Action.IDLE
var combat_phase: int = CombatActions.Phase.NONE
var combat_phase_timer: float = 0.0
var _action_timings: Array = [0.0, 0.0, 0.0, 1.0]
var _action_hit_applied := false
var _action_target = null
var duel_partner = null # Unit currently locked in a 1v1 duel with self

# --- Extended attribute model (Phase 12) ----------------------------------
# morale   - 0..100; casualties erode it, low morale weakens the unit and
#            eventually routes it. Recovered slowly when out of enemy contact.
# routed   - while true the unit flees instead of fighting and cannot be hit
#            by its own attack logic; ends once morale is back above resume.
var morale: float = 100.0
var _routed: bool = false
var routed: bool:
	get:
		return _routed
	set(v):
		var was := _routed
		_routed = v
		if v and not was:
			_on_routed_entered()
# _clock accumulates simulation time (frozen while paused); all cooldowns,
# buff expiries and the charge window are measured against it.
var _clock := 0.0
var _last_move_at := -99.0
var _move_dir: Vector3 = Vector3.ZERO
var velocity_xz: Vector3 = Vector3.ZERO
var _nav_path: PackedVector3Array = PackedVector3Array()
var _nav_idx := 0
var _nav_replan_timer := 0.0
# buffs       - temporary effect id -> {mult|add, until}
# ability_cd  - ability id -> simulation-clock time it becomes usable again.
var buffs := {}
var ability_cd := {}

# Cached nearest-enemy list (Unit), MD neighbor-list style.
var cached_enemy = null
var _tgt_timer := 0.0
var _accum_dt := 0.0 # accumulated sim_delta when time-sliced by BattleManager
var batch_managed := false # when true, BattleManager drives step_sim() in slices

# Cached BattleManager (the parent). Null when running standalone
# (e.g. `godot -s test_combat.gd`), in which case brute-force fallbacks run.
var _mgr = null
var _mod_loader_cached = null
var _mod_loader_checked := false
var _atk_range_c := 2.4
var _is_ranged_c := false
var _chase_range_c := 4.4
var _imm_threat_c := IMMEDIATE_THREAT_MIN

var _blob: MeshInstance3D
var _label: Label3D
var _ring: MeshInstance3D
var _base_material: StandardMaterial3D
var lightweight_visuals: bool = false

# Shared visual resource caches so 4,000+ units don't duplicate thousands of
# identical BoxMesh / CylinderMesh / StandardMaterial3D GPU resources.
static var _shared_box_meshes := {}    # Vector3 size -> BoxMesh
static var _shared_body_mats := {}     # String "type:team" -> StandardMaterial3D
static var _shared_ring_meshes := {}   # int radius_cm -> CylinderMesh
static var _shared_ring_mat: StandardMaterial3D = null


func setup(p_type_id: String, p_team: int, p_lightweight: bool = false) -> void:
	type_id = p_type_id
	team = p_team
	lightweight_visuals = p_lightweight and not is_building
	var data: Dictionary = UnitData.get_data(type_id)
	max_hp = float(data["max_hp"])
	hp = max_hp
	ammo_left = int(data.get("ammo", -1))
	morale = clampf(float(data.get("morale", 100.0)), 0.0, 100.0)
	_buff_clock_reset()
	if data.has("default_volley"):
		volley_mode = bool(data["default_volley"])
	if data.has("default_snipe"):
		snipe_mode = bool(data["default_snipe"])
	ai_id = str(data.get("ai", ""))
	personality_id = Personalities.roll_for_type(type_id)
	# Stagger initial target & label timers so 2,000 units never spike on frame 1.
	_tgt_timer = randf_range(0.05, TARGET_REFRESH + TARGET_STAGGER)
	_label_timer = randf_range(0.0, LABEL_UPDATE_INTERVAL)
	combat_action = CombatActions.Action.IDLE
	combat_phase = CombatActions.Phase.NONE
	combat_phase_timer = 0.0
	_action_hit_applied = false
	_action_target = null
	duel_partner = null
	_apply_body_size(data)
	_atk_range_c = float(data["atk_range"])
	_is_ranged_c = bool(data["ranged"])
	_chase_range_c = _atk_range_c * CHASE_RANGE_FACTOR if _is_ranged_c else _atk_range_c + 2.0
	_imm_threat_c = IMMEDIATE_THREAT_MIN if _is_ranged_c else maxf(_atk_range_c + 1.5, IMMEDIATE_THREAT_MIN)
	_build_visuals(data)


func _ready() -> void:
	_mgr = get_parent()


# Data-driven size model (Phase 13): `body_size` [w,h,d] per unit type scales
# the mesh AND derives the collision footprint. Types without the field keep
# the default foot-soldier proportions, so old data keeps working.
func _apply_body_size(data: Dictionary) -> void:
	var bs = data.get("body_size", null)
	if bs != null and (bs as Array).size() >= 3:
		body_size = Vector3(float(bs[0]), float(bs[1]), float(bs[2]))
	sep_ext = Vector2(body_size.x * 0.5, body_size.z * 0.5) + Vector2(SEP_MARGIN, SEP_MARGIN)
	sep_radius = maxf(sep_ext.x, sep_ext.y)


func _build_visuals(data: Dictionary) -> void:
	# Large-battle lightweight mode (4,000–5,000+ units): skip creating per-unit
	# MeshInstance3D / Label3D children on Frame 0 so UnitRenderer batches all
	# bodies & selection rings via MultiMeshInstance3D without blowing GPU/RAM!
	if lightweight_visuals:
		return
	# Data-driven 3D model support (Phase 15): if the unit definition specifies
	# a PackedScene path (`"scene": "res://..."`), instantiate it as the visual
	# body; fall back cleanly to the procedural box/house mesh otherwise.
	var scene_path := str(data.get("scene", "")).strip_edges()
	if not scene_path.is_empty() and ResourceLoader.exists(scene_path):
		var packed = load(scene_path)
		if packed is PackedScene:
			var model = (packed as PackedScene).instantiate()
			if model is Node3D:
				model.name = "CustomModel"
				add_child(model)
				_blob = model as MeshInstance3D if model is MeshInstance3D else null
				_build_ring_and_label(data)
				_refresh_label()
				return
	if is_building:
		_build_building_visuals(data)
		_build_ring_and_label(data)
		_refresh_label()
		return
	# Shared procedural box mesh + team-tinted material per (type_id, team).
	var mesh: BoxMesh
	if _shared_box_meshes.has(body_size):
		mesh = _shared_box_meshes[body_size] as BoxMesh
	else:
		mesh = BoxMesh.new()
		mesh.size = body_size
		_shared_box_meshes[body_size] = mesh
	_blob = MeshInstance3D.new()
	_blob.mesh = mesh
	_blob.position = Vector3(0, body_size.y * 0.5, 0)
	var mkey := "%s:%d" % [type_id, team]
	var mat: StandardMaterial3D
	if _shared_body_mats.has(mkey):
		mat = _shared_body_mats[mkey] as StandardMaterial3D
	else:
		mat = StandardMaterial3D.new()
		mat.albedo_color = _team_tint(data["color"] as Color)
		_shared_body_mats[mkey] = mat
	_base_material = mat
	_blob.material_override = mat
	add_child(_blob)

	_build_ring_and_label(data)
	_refresh_label()


func _build_building_visuals(data: Dictionary) -> void:
	# Buildings are houses: a wall box plus a darker roof slab on top.
	var mat := StandardMaterial3D.new()
	mat.albedo_color = data["color"] as Color
	_base_material = mat
	var walls := BoxMesh.new()
	walls.size = Vector3(2.8, 2.6, 2.8)
	_blob = MeshInstance3D.new()
	_blob.mesh = walls
	_blob.position = Vector3(0, 1.3, 0)
	_blob.material_override = mat
	add_child(_blob)
	var roof_mat := StandardMaterial3D.new()
	roof_mat.albedo_color = (data["color"] as Color).darkened(0.35)
	var roof := BoxMesh.new()
	roof.size = Vector3(3.2, 0.7, 3.2)
	var roof_mi := MeshInstance3D.new()
	roof_mi.mesh = roof
	roof_mi.position = Vector3(0, 2.95, 0)
	roof_mi.material_override = roof_mat
	add_child(roof_mi)


func _build_ring_and_label(_data: Dictionary) -> void:
	# Selection ring (hidden until selected). Shares CylinderMesh + material.
	var rr := maxf(sep_ext.x, sep_ext.y) + 0.25
	var rkey := int(roundf(rr * 100.0))
	var ring_mesh: CylinderMesh
	if _shared_ring_meshes.has(rkey):
		ring_mesh = _shared_ring_meshes[rkey] as CylinderMesh
	else:
		ring_mesh = CylinderMesh.new()
		ring_mesh.top_radius = rr
		ring_mesh.bottom_radius = rr
		ring_mesh.height = 0.05
		_shared_ring_meshes[rkey] = ring_mesh
	if _shared_ring_mat == null:
		_shared_ring_mat = StandardMaterial3D.new()
		_shared_ring_mat.albedo_color = Color(1.0, 0.9, 0.2)
		_shared_ring_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_ring = MeshInstance3D.new()
	_ring.mesh = ring_mesh
	_ring.material_override = _shared_ring_mat
	_ring.position = Vector3(0, 0.05, 0)
	_ring.visible = false
	add_child(_ring)

	ensure_label()


func ensure_label() -> Label3D:
	if _label != null and is_instance_valid(_label):
		return _label
	_label = Label3D.new()
	_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_label.font_size = 40
	_label.position = Vector3(0, 4.2 if is_building else 2.4, 0)
	_label.modulate = Color(0.85, 0.85, 0.85) if team == 0 else Color(1.0, 0.7, 0.7)
	add_child(_label)
	_refresh_label()
	return _label


func _team_tint(c: Color) -> Color:
	# Brighten for the player, darken for the enemy so teams read at a glance.
	return c if team == 0 else c.darkened(0.35)


func set_selected(v: bool) -> void:
	selected = v
	if _ring:
		_ring.visible = v


func command_move(p_target: Vector3, p_offset: Vector3) -> void:
	free_roam = false
	target_pos = p_target + p_offset
	has_move_order = true
	retreating = false
	attack_target = null
	attack_target_squad = -1
	order_ranged = false
	_request_nav_path(target_pos)


func _request_nav_path(dest: Vector3) -> void:
	_nav_idx = 0
	_nav_replan_timer = 2.5
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("find_nav_path"):
		_nav_path = _mgr.find_nav_path(global_position, dest)
	else:
		_nav_path = PackedVector3Array([dest])


func _current_move_waypoint(sim_delta: float) -> Vector3:
	if _nav_path.is_empty():
		return target_pos
	_nav_replan_timer -= sim_delta
	if _nav_replan_timer <= 0.0 and _nav_idx < _nav_path.size() - 1:
		# Re-evaluate traffic-aware coarse road route periodically on long marches.
		_request_nav_path(target_pos)
	while _nav_idx < _nav_path.size() - 1:
		var wp: Vector3 = _nav_path[_nav_idx]
		var d2 := Vector2(wp.x - global_position.x, wp.z - global_position.z).length()
		if d2 <= 4.5:
			_nav_idx += 1
		else:
			break
	if _nav_idx < _nav_path.size():
		return _nav_path[_nav_idx]
	return target_pos


func command_retreat(exit_pos: Vector3) -> void:
	if dead or is_building or routed:
		return
	free_roam = false
	target_pos = exit_pos
	has_move_order = true
	retreating = true
	attack_target = null
	attack_target_squad = -1
	order_ranged = false


func command_attack(target, p_ranged: bool = false) -> void:
	free_roam = false
	attack_target = target
	attack_target_squad = -1
	if target != null and is_instance_valid(target) and not target.dead \
			and int(target.squad_id) >= 0:
		attack_target_squad = int(target.squad_id)
	has_move_order = false
	retreating = false
	# Only ranged types can hold a fire-at-range order; melee units always charge.
	order_ranged = p_ranged and bool(UnitData.get_data(type_id)["ranged"])


# Halt: cancel every active order and stand put. Deliberately does NOT touch
# volley_mode / snipe_mode - a halt stops movement, not fire discipline.
func command_halt() -> void:
	free_roam = false
	has_move_order = false
	retreating = false
	target_pos = global_position
	attack_target = null
	attack_target_squad = -1
	order_ranged = false
	_nav_path = PackedVector3Array()
	_nav_idx = 0
	velocity_xz = Vector3.ZERO


# Return this unit to autonomous battle AI (free-roam), clearing explicit orders.
func command_free_roam() -> void:
	if dead or is_building or routed:
		return
	has_move_order = false
	retreating = false
	attack_target = null
	attack_target_squad = -1
	order_ranged = false
	_nav_path = PackedVector3Array()
	_nav_idx = 0
	free_roam = true


func swing_efficiency() -> float:
	return _swing_eff


# Battle speed / pause control (item: battle speed bar). The manager owns the
# authoritative speed; units simply scale their simulated delta by it.
func _sim_scale() -> float:
	if _mgr == null or not is_instance_valid(_mgr):
		return 1.0
	if _mgr.has_method("get_sim_scale"):
		return float(_mgr.get_sim_scale())
	return 1.0


# Set the cached enemy without extending its refresh timer (used by the
# manager's parallel scan so cadence stays in one place).
func set_cached_target(t) -> void:
	cached_enemy = t


# Ranged types fire until their quiver is empty; melee units are unlimited.
func _has_ammo() -> bool:
	return ammo_left < 0 or ammo_left > 0


# Max distance at which this unit will consider an enemy worth chasing/fighting.
func chase_range() -> float:
	return _chase_range_c


# Distance within which an intervening enemy counts as an immediate threat
# that should be engaged before continuing toward a distant designated target.
func immediate_threat_range() -> float:
	return _imm_threat_c


# Maintain the designated attack target: if the target died and belonged to a
# squad (`attack_target_squad >= 0`), automatically retarget to the nearest
# living member of that squad so the order persists until the squad is wiped.
func _refresh_attack_target():
	if _attack_target != null:
		if is_instance_valid(_attack_target) and not _attack_target.dead:
			return _attack_target
		_attack_target = null
	if attack_target_squad >= 0:
		var next_t = _find_squad_target(attack_target_squad)
		if next_t != null:
			_attack_target = next_t
			return _attack_target
		attack_target_squad = -1
	return null


func _find_squad_target(sid: int):
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("nearest_squad_member"):
		return _mgr.nearest_squad_member(sid, global_position, team)
	# Standalone fallback (no manager).
	var best = null
	var best_d := INF
	for u in get_tree().get_nodes_in_group("units"):
		var other := u as Unit
		if other == null or not is_instance_valid(other) or other.dead \
				or other.team == team or other.is_building:
			continue
		if int(other.squad_id) != sid:
			continue
		var d := global_position.distance_to(other.global_position)
		if d < best_d:
			best_d = d
			best = other
	return best


func _nearest_immediate_threat(max_range: float):
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("scan_nearest_for"):
		return _mgr.scan_nearest_for(self, max_range)
	return _nearest_enemy(max_range)


func _resolve_enemy(chase_range: float):
	# Locked in an active 1v1 duel: always focus the duel partner.
	if duel_partner != null:
		if is_instance_valid(duel_partner) and not duel_partner.dead and not duel_partner.routed:
			return duel_partner
		duel_partner = null

	var designated = _refresh_attack_target()

	# Snipe mode (Phase 9): without an explicit attack order the unit ignores
	# everything — it holds its fire even with enemies inside weapon range and
	# does not chase. The order itself still works via attack_target below.
	if snipe_mode and designated == null:
		return null

	# Soft-goal attack order (Phase 14): if the designated target is already in
	# weapon range, fight it directly. While still moving toward a distant
	# designated target, defend against any immediate threat blocking the way
	# first without discarding `attack_target` / `attack_target_squad`.
	if designated != null:
		var data: Dictionary = UnitData.get_data(type_id)
		var atk_range := float(data["atk_range"])
		if global_position.distance_to(designated.global_position) <= atk_range + 0.5:
			return designated
		if not (snipe_mode and bool(data["ranged"])):
			var threat = _nearest_immediate_threat(immediate_threat_range())
			if threat != null and threat != designated and threat.duel_partner == null:
				return threat
		return designated

	# Fast path: cached enemy still close enough to be worth keeping (skip
	# enemies currently locked in a 1v1 duel so bystanders don't interfere).
	if cached_enemy != null and is_instance_valid(cached_enemy) \
			and not cached_enemy.dead and _is_hostile_to(cached_enemy.team) \
			and not cached_enemy.is_building and cached_enemy.duel_partner == null \
			and _tgt_timer > 0.0 \
			and global_position.distance_to(cached_enemy.global_position) <= chase_range + TARGET_KEEP_MARGIN:
		return cached_enemy

	_request_scan(chase_range)
	if cached_enemy != null and is_instance_valid(cached_enemy) and cached_enemy.duel_partner != null:
		cached_enemy = null
	return cached_enemy


func _request_scan(chase_range: float) -> void:
	_tgt_timer = TARGET_REFRESH + fmod(float(get_instance_id()) * 0.13, TARGET_STAGGER)
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("scan_nearest_for"):
		cached_enemy = _mgr.scan_nearest_for(self, chase_range)
	else:
		cached_enemy = _nearest_enemy(chase_range)


func _mod_loader():
	if not _mod_loader_checked:
		_mod_loader_checked = true
		_mod_loader_cached = get_node_or_null("/root/ModLoader")
	return _mod_loader_cached


func _is_hostile_to(other_team: int) -> bool:
	var ml = _mod_loader()
	if ml != null and ml.has_method("are_hostile"):
		return bool(ml.are_hostile(team, other_team))
	return team != other_team


func _nearest_enemy(max_range: float):
	# Standalone brute-force fallback (no manager): used by `-s` test runs.
	var best: Node3D = null
	var best_dist := max_range
	for u in get_tree().get_nodes_in_group("units"):
		var other := u as Unit
		if other == null or not is_instance_valid(other) or other.dead \
				or not _is_hostile_to(other.team) or other.is_building:
			continue
		var d := global_position.distance_to(other.global_position)
		if d < best_dist:
			best_dist = d
			best = other
	return best


func get_display_name() -> String:
	if not custom_display_name.is_empty():
		return custom_display_name
	return str(UnitData.get_data(type_id).get("display", type_id))


func _refresh_label() -> void:
	if _label == null:
		return
	var pct := int(clamp(hp / max_hp, 0.0, 1.0) * 100.0)
	_label.text = "%s  %d%%" % [get_display_name(), pct]


func _process(delta: float) -> void:
	if dead or batch_managed:
		return
	var sim_delta := delta * _sim_scale()
	if sim_delta <= 0.0:
		return # battle paused / speed 0: simulation is frozen entirely
	step_sim(sim_delta, delta)


# Single simulation step for this unit (called by `_process` in small battles
# or in time-sliced batches by `BattleManager` in 250–5,000 unit battles).
func step_sim(sim_delta: float, real_delta: float = -1.0) -> void:
	if dead or sim_delta <= 0.0:
		return
	var label_dt := sim_delta if real_delta < 0.0 else real_delta

	var data: Dictionary = UnitData.get_data(type_id)
	var atk_range := float(data["atk_range"])
	var is_ranged := bool(data["ranged"])
	var chase := chase_range()

	_clock += sim_delta
	_buff_clock_reset()
	_attack_cd = maxf(_attack_cd - sim_delta, 0.0)
	_tgt_timer = maxf(_tgt_timer - sim_delta, 0.0)

	# --- Combat (Phase 20: Single-Action Frame State Machine) -----------
	# Units commit to ONE action at a time (light/heavy/ranged attack, dodge,
	# block, parry, or staggered hitstun) with explicit startup/active/recovery
	# durations. Shooting still does not block explicit movement orders.
	var enemy = _resolve_enemy(chase)
	var in_weapon_range := false
	if enemy != null:
		in_weapon_range = global_position.distance_to(enemy.global_position) <= atk_range + 0.5
	_fighting = in_weapon_range
	_update_routed(enemy, sim_delta)
	_tick_combat_action(enemy, in_weapon_range, data, is_ranged, sim_delta)
	if enemy != null and in_weapon_range and not has_move_order and not routed and not is_building:
		_face_towards(enemy.global_position)

	# --- Anti-stacking & cross-army separation --------------------------
	# Query the spatial grid ONCE per frame and reuse the neighbor list for
	# positional de-overlapping, stationary courtesy yield, and forward
	# obstacle-avoidance steering.
	var nearby: Array = []
	var sep_imp := Vector3.ZERO
	if not is_building:
		nearby = _nearby_units()
		sep_imp = _separation_impulse_from(nearby)
		if sep_imp.length_squared() > 0.0001:
			var push_vec := sep_imp
			# Stationary idle unit bumped by an actively moving unit: add a
			# gentle sideways yield so it steps out of the mover's lane
			# instead of sliding straight ahead along the mover's path.
			if not has_move_order and not _fighting and not routed and attack_target == null:
				for o in nearby:
					if o != null and is_instance_valid(o) and not o.dead \
							and (float(o._clock) - float(o._last_move_at)) <= 0.15 \
							and not separation_push_from(o).is_zero_approx():
						push_vec += Vector3(-sep_imp.z, 0.0, sep_imp.x) * 0.45
						break
			var push := push_vec * separation_push_speed() * sim_delta
			global_position.x = clampf(global_position.x + push.x, -_bound(), _bound())
			global_position.z = clampf(global_position.z + push.z, -_bound(), _bound())
			var gw := get_node_or_null("/root/GameWorld")
			if gw != null and gw.has_method("height_at"):
				global_position.y = float(gw.height_at(global_position.x, global_position.z))

	# --- Movement -------------------------------------------------------
	if is_building:
		return # buildings are static: they shoot, they do not march
	var move_speed := move_speed_now()
	var moved_this_tick := false
	if has_move_order and not retreating:
		var dxz := Vector2(target_pos.x - global_position.x, target_pos.z - global_position.z)
		if dxz.length() <= 0.4:
			has_move_order = false
			_nav_path = PackedVector3Array()
			_nav_idx = 0
	if routed:
		# Broken units flee away from threats and toward the nearest map edge
		# so they can escape the battlefield and count as survivors.
		var flee_dir := _nearest_edge_dir()
		if enemy != null and is_instance_valid(enemy):
			var away: Vector3 = global_position - (enemy as Node3D).global_position
			away.y = 0.0
			if away.length_squared() > 0.01:
				flee_dir = (away.normalized() * 0.65 + flee_dir * 0.35).normalized()
		_move_towards(global_position + flee_dir * 28.0,
				move_speed * 1.15, sim_delta, sep_imp, nearby)
		moved_this_tick = true
		if _check_map_escape():
			return
	elif retreating:
		_move_towards(target_pos, move_speed * 1.05, sim_delta, sep_imp, nearby)
		moved_this_tick = true
		if _check_map_escape():
			return
	elif has_move_order:
		var wp := _current_move_waypoint(sim_delta)
		_move_towards(wp, move_speed, sim_delta, sep_imp, nearby)
		moved_this_tick = true
	elif enemy != null and attack_target != null and enemy != attack_target and not routed:
		# Defending against an immediate threat en route to our soft-goal
		# designated target: melee units engage the threat until it's dealt
		# with (then resume marching toward `attack_target`); ranged units hold
		# and shoot the immediate threat in self-defense.
		if not is_ranged and not in_weapon_range:
			_move_towards(enemy.global_position, move_speed, sim_delta, sep_imp, nearby)
			moved_this_tick = true
	elif attack_target != null and is_instance_valid(attack_target) and not attack_target.dead:
		# Pursue a designated attack target. A fire-at-range order halts once
		# inside weapon range; melee/charge halts at footprint contact distance
		# so opposing armies collide cleanly without push-pull vibration.
		var stand_off := atk_range * 0.95 if order_ranged \
				else _melee_stand_off(attack_target, atk_range)
		if global_position.distance_to(attack_target.global_position) > stand_off:
			_move_towards(attack_target.global_position, move_speed, sim_delta, sep_imp, nearby)
			moved_this_tick = true
	elif enemy != null and not in_weapon_range and not is_ranged and not routed:
		# Chase a melee-band enemy that is out of weapon range.
		_move_towards(enemy.global_position, move_speed, sim_delta, sep_imp, nearby)
		moved_this_tick = true
	elif not has_move_order and not routed:
		# Pluggable AI (Phase 15): check unit-specific `ai_id`, or `"default_enemy"`
		# override for team 1; fall back to the built-in enemy advance.
		var ml = _mod_loader()
		var ai_fn = null
		if ml != null and ml.has_method("get_ai"):
			if not ai_id.is_empty():
				ai_fn = ml.get_ai(ai_id)
			elif team == 1:
				ai_fn = ml.get_ai("default_enemy")
		if ai_fn is Callable and (ai_fn as Callable).is_valid():
			(ai_fn as Callable).call(self, sim_delta, enemy, _mgr)
			moved_this_tick = (_clock - _last_move_at) <= 0.01
		elif team == 1 or free_roam:
			# Simple battle AI (enemy default or player Free-Roam): advance toward nearest hostile,
			# fanning out around blocking allies instead of clumping on one point, and halting cleanly
			# at melee contact or ranged volley distance.
			var prey = _resolve_enemy(200.0)
			if prey != null:
				var d_prey := global_position.distance_to(prey.global_position)
				var hold_dist := (atk_range * 0.92) if (is_ranged and volley_mode) else _melee_stand_off(prey, atk_range)
				if d_prey > hold_dist:
					var goal_p: Vector3 = _free_roam_spread_goal(prey.global_position, nearby) if free_roam else prey.global_position
					_move_towards(goal_p, move_speed * (0.85 if free_roam else 0.6), sim_delta, sep_imp, nearby)
					moved_this_tick = true
				else:
					_face_towards(prey.global_position)

	if not moved_this_tick:
		velocity_xz = Vector3.ZERO

	_label_timer -= label_dt
	if _label_timer <= 0.0:
		_label_timer = LABEL_UPDATE_INTERVAL
		if _label != null and _label.visible:
			_refresh_label()


# Directional AABB contact distance to `target` in XZ plus a tiny clearance so
# melee attackers halt right at the separation boundary instead of fighting it.
func _melee_stand_off(target, atk_range: float) -> float:
	var off: Vector3 = target.global_position - global_position
	var dx := absf(off.x)
	var dz := absf(off.z)
	var oext: Vector2 = target.sep_ext
	var ex: float = sep_ext.x + oext.x
	var ez: float = sep_ext.y + oext.y
	var dist_xz := sqrt(dx * dx + dz * dz)
	var contact := sep_radius + float(target.sep_radius)
	if dist_xz > 0.001:
		var tx := ex / (dx / dist_xz) if dx > 0.001 else INF
		var tz := ez / (dz / dist_xz) if dz > 0.001 else INF
		contact = minf(tx, tz)
	return minf(atk_range + 0.35, contact + 0.05)


func _on_routed_entered() -> void:
	set_selected(false)
	command_halt()
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("on_unit_routed"):
		_mgr.on_unit_routed(self)


func _face_towards(p: Vector3) -> void:
	if is_building:
		return
	var dir := p - global_position
	dir.y = 0.0
	if dir.length_squared() > 0.01:
		global_basis = Basis.looking_at(dir.normalized(), Vector3.UP)


# Smoothly orient along movement direction so marching units walk forward
# instead of crab-walking sideways across the battlefield.
func _face_velocity(vel: Vector3, delta: float) -> void:
	if is_building:
		return
	var d := Vector3(vel.x, 0.0, vel.z)
	if d.length_squared() <= 0.04:
		return
	var target_b := Basis.looking_at(d.normalized(), Vector3.UP)
	var t := clampf(delta * 10.0, 0.0, 1.0)
	global_basis = global_basis.orthonormalized().slerp(target_b, t)


# Under Free Roam, if friendly soldiers already block the direct corridor to
# `prey_pos`, bias the approach laterally toward the less crowded flank so
# soldiers fan out into a line/envelope instead of clustering in a tight pile.
func _free_roam_spread_goal(prey_pos: Vector3, nearby: Array) -> Vector3:
	var to_p := prey_pos - global_position
	to_p.y = 0.0
	var dist := to_p.length()
	if dist < 2.2 or nearby.is_empty():
		return prey_pos
	var fwd := to_p / dist
	var right := Vector3(-fwd.z, 0.0, fwd.x)
	var left_crowd := 0.0
	var right_crowd := 0.0
	var ahead_block := 0.0
	for o in nearby:
		if o == null or o == self or not is_instance_valid(o) or o.dead or o.team != team:
			continue
		var rel: Vector3 = (o as Node3D).global_position - global_position
		rel.y = 0.0
		var f := rel.dot(fwd)
		var l := rel.dot(right)
		if f > -0.5 and f < minf(dist, 5.5) and absf(l) < 3.6:
			if absf(l) < 1.8 and f > 0.2:
				ahead_block += 1.0
			if l >= 0.0:
				right_crowd += 1.0
			else:
				left_crowd += 1.0
	if ahead_block <= 0.0:
		return prey_pos
	var side := -1.0 if right_crowd > left_crowd else (1.0 if left_crowd > right_crowd else (1.0 if (sim_index & 1) == 0 else -1.0))
	var spread := clampf(ahead_block * 1.4, 1.4, 4.2)
	return prey_pos + right * (side * spread)


func _bound() -> float:
	var gw := get_node_or_null("/root/GameWorld")
	var mh := float(gw.map_half) if gw != null else 80.0
	if routed or retreating:
		return mh + 4.0
	return mh - 4.0


func _escape_bound() -> float:
	var gw := get_node_or_null("/root/GameWorld")
	var mh := float(gw.map_half) if gw != null else 80.0
	return mh - 1.5


func _nearest_edge_dir() -> Vector3:
	var gw := get_node_or_null("/root/GameWorld")
	var mh := float(gw.map_half) if gw != null else 80.0
	var dx_neg := absf(global_position.x - (-mh))
	var dx_pos := absf(mh - global_position.x)
	var dz_neg := absf(global_position.z - (-mh))
	var dz_pos := absf(mh - global_position.z)
	# Slight bias toward own team's friendly edge.
	if team == 0:
		dx_neg *= 0.75
	elif team == 1:
		dx_pos *= 0.75
	var best := dx_neg
	var dir := Vector3(-1.0, 0.0, 0.0)
	if dx_pos < best:
		best = dx_pos
		dir = Vector3(1.0, 0.0, 0.0)
	if dz_neg < best:
		best = dz_neg
		dir = Vector3(0.0, 0.0, -1.0)
	if dz_pos < best:
		dir = Vector3(0.0, 0.0, 1.0)
	return dir


func _check_map_escape() -> bool:
	if dead or is_building or not (routed or retreating):
		return false
	var eb := _escape_bound()
	if absf(global_position.x) >= eb or absf(global_position.z) >= eb:
		_escape_battlefield()
		return true
	return false


func _escape_battlefield() -> void:
	if dead:
		return
	escaped = true
	dead = true
	set_selected(false)
	has_move_order = false
	retreating = false
	attack_target = null
	attack_target_squad = -1
	order_ranged = false
	if _label != null:
		_label.visible = false
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("on_unit_escaped"):
		_mgr.on_unit_escaped(self)
	queue_free()


func separation_push_speed() -> float:
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("get_separation_push"):
		return float(_mgr.get_separation_push())
	return 2.5


func move_speed_now() -> float:
	var data: Dictionary = UnitData.get_data(type_id)
	var s := float(data["speed"])
	if buffs.has("speed_mult"):
		s *= float(buffs["speed_mult"].get("mult", 1.0))
	return maxf(s, 0.1)


func _is_moving_against(heading: Vector3) -> bool:
	return not is_building and (_clock - _last_move_at) <= 0.15 \
			and _move_dir.dot(heading) < -0.35


func _move_towards(p: Vector3, speed: float, delta: float,
		cached_sep: Variant = null, cached_nearby: Variant = null) -> void:
	var to_p := p - global_position
	to_p.y = 0.0
	var dist_to_goal := to_p.length()
	if dist_to_goal < 0.01:
		return
	var desired := to_p / dist_to_goal
	var right := Vector3(-desired.z, 0.0, desired.x)
	_last_move_at = _clock
	_move_dir = desired

	# Terrain matters: roads speed units up, forests/rivers slow them down.
	var gw := get_node_or_null("/root/GameWorld")
	var terrain_mult := 1.0
	var bound := _bound()
	if gw != null:
		terrain_mult = float(gw.speed_mult_at(global_position))
	var eff_speed := speed * terrain_mult

	# Phase 19: Verlet neighbor list + 2D RVO2/ORCA collision avoidance when
	# running under BattleManager. Falls back to standalone steering in `-s` tests.
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("rvo2_compute_velocity") \
			and sim_index >= 0:
		var pref_speed := minf(eff_speed, dist_to_goal / maxf(delta, 0.016))
		var pref_v2 := Vector2(desired.x, desired.z) * pref_speed
		var excl_id := -1
		if not has_move_order and attack_target != null and is_instance_valid(attack_target):
			excl_id = int(attack_target.sim_index)
		var rvo_v2: Vector2 = _mgr.rvo2_compute_velocity(self, pref_v2, eff_speed, dist_to_goal, excl_id)
		var sep_v: Vector3 = cached_sep if cached_sep is Vector3 else _separation_impulse()
		var step_v := Vector3(rvo_v2.x, 0.0, rvo_v2.y)
		if sep_v.length_squared() > 0.001:
			step_v += sep_v * 0.65
		if step_v.length() > eff_speed * 1.15:
			step_v = step_v.normalized() * eff_speed * 1.15
		velocity_xz = step_v
		_face_velocity(step_v if step_v.length_squared() > 0.09 else desired, delta)
		global_position += step_v * delta
		global_position.x = clampf(global_position.x, -bound, bound)
		global_position.z = clampf(global_position.z, -bound, bound)
		if gw != null and gw.has_method("height_at"):
			global_position.y = float(gw.height_at(global_position.x, global_position.z))
		return

	# Standalone fallback (no BattleManager, e.g. `test_combat.gd`).
	var nearby: Array = cached_nearby if cached_nearby is Array else _nearby_units()
	var sep: Vector3 = cached_sep if cached_sep is Vector3 else _separation_impulse_from(nearby)
	var steer := desired + sep
	var avoid_side := 0.0
	for other in nearby:
		if other == null or other == self or not is_instance_valid(other) or other.dead:
			continue
		if not has_move_order and other == attack_target:
			continue
		var rel: Vector3 = other.global_position - global_position
		rel.y = 0.0
		var fwd := rel.dot(desired)
		var lat := rel.dot(right)
		var clear_r := sep_radius + float(other.sep_radius) + 0.35
		var lookahead := clear_r + 1.8
		if fwd > -0.25 and fwd < lookahead and fwd < dist_to_goal - 0.35 and absf(lat) < clear_r:
			var urgency := clampf(1.0 - maxf(fwd, 0.0) / lookahead, 0.25, 1.0)
			var head_on: bool = other._is_moving_against(desired)
			var slip_sign := 1.0
			if head_on:
				slip_sign = 1.0 if absf(lat) < clear_r * 0.45 else -signf(lat)
			elif absf(lat) >= 0.25:
				slip_sign = -signf(lat)
			avoid_side += slip_sign * urgency * 1.15
	if absf(avoid_side) > 0.01:
		steer += right * clampf(avoid_side, -1.8, 1.8)
	var opp := -sep.dot(desired)
	if opp > 0.005:
		var contact_sign := 1.0
		if absf(avoid_side) > 0.05:
			contact_sign = signf(avoid_side)
		elif absf(sep.dot(right)) > 0.15:
			contact_sign = signf(sep.dot(right))
		steer += right * contact_sign * maxf(opp * 1.6, 0.95)
	if steer.length_squared() < 0.0001:
		steer = right
	var dir := steer.normalized()
	velocity_xz = dir * eff_speed
	_face_velocity(velocity_xz, delta)
	global_position += velocity_xz * delta
	global_position.x = clampf(global_position.x, -bound, bound)
	global_position.z = clampf(global_position.z, -bound, bound)
	if gw != null and gw.has_method("height_at"):
		global_position.y = float(gw.height_at(global_position.x, global_position.z))


func _nearby_units() -> Array:
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("grid_nearby_units"):
		return _mgr.grid_nearby_units(self)
	var out: Array = []
	var r := sep_query_radius()
	var r2 := r * r
	for u in get_tree().get_nodes_in_group("units"):
		var other := u as Unit
		if other == null or other == self or not is_instance_valid(other) or other.dead:
			continue
		var d := other.global_position - global_position
		d.y = 0.0
		if d.length_squared() <= r2:
			out.append(other)
	return out


func _separation_impulse_from(nearby: Array) -> Vector3:
	var imp := Vector3.ZERO
	var crowd := 0
	var swing_r2 := (sep_radius * 2.35) * (sep_radius * 2.35)
	for other in nearby:
		if other == null or other == self or not is_instance_valid(other) or other.dead:
			continue
		var d: Vector3 = other.global_position - global_position
		d.y = 0.0
		if d.length_squared() < swing_r2:
			crowd += 1
		imp += separation_push_from(other)
	_swing_eff = clampf(1.0 - maxf(float(crowd - 2), 0.0) * 0.18, 0.30, 1.0)
	return imp


func _separation_impulse() -> Vector3:
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("grid_separation_impulse"):
		return _mgr.grid_separation_impulse(self)
	return _separation_impulse_from(_nearby_units())


# Query radius for spatial-grid neighbours: big footprints (cavalry, buildings)
# and proactive forward avoidance need a wider search than the legacy constant.
func sep_query_radius() -> float:
	return maxf(SEPARATION_RADIUS, sep_radius) * 2.0 + 2.2


# Box-overlap separation between two units using their per-type footprints
# (Phase 13). Each unit contributes an axis-aligned rectangle of half-width
# sep_ext.x and half-depth sep_ext.y; when the rectangles overlap the pair is
# pushed apart along whichever axis penetrates least. Applies across ALL armies
# and buildings. Rotation is ignored — footprints stay world-aligned, which
# keeps the maths cheap and stable.
func separation_push_from(other) -> Vector3:
	var off: Vector3 = global_position - other.global_position
	off.y = 0.0
	var oext: Vector2 = other.sep_ext
	var ex: float = sep_ext.x + oext.x
	var ez: float = sep_ext.y + oext.y
	var ox := ex - absf(off.x)
	var oz := ez - absf(off.z)
	if ox <= 0.0 or oz <= 0.0:
		return Vector3.ZERO
	if ox <= oz:
		var sx := signf(off.x)
		if absf(off.x) < 0.001:
			sx = 1.0 if get_instance_id() > other.get_instance_id() else -1.0
		return Vector3(sx, 0.0, 0.0) * ox
	var sz := signf(off.z)
	if absf(off.z) < 0.001:
		sz = 1.0 if get_instance_id() > other.get_instance_id() else -1.0
	return Vector3(0.0, 0.0, sz) * oz


# --- Phase 20: Single-action frame state machine ----------------------------
func start_action(act: int, target = null) -> void:
	var data: Dictionary = UnitData.get_data(type_id)
	var rate := maxf(float(data.get("atk_rate", 1.0)), 0.05)
	combat_action = act
	_action_timings = CombatActions.scaled_timings(act, rate)
	_action_hit_applied = false
	_action_target = target
	if float(_action_timings[0]) > 0.0:
		combat_phase = CombatActions.Phase.STARTUP
		combat_phase_timer = float(_action_timings[0])
	elif float(_action_timings[1]) > 0.0:
		combat_phase = CombatActions.Phase.ACTIVE
		combat_phase_timer = float(_action_timings[1])
	elif float(_action_timings[2]) > 0.0:
		combat_phase = CombatActions.Phase.RECOVERY
		combat_phase_timer = float(_action_timings[2])
	else:
		combat_action = CombatActions.Action.IDLE
		combat_phase = CombatActions.Phase.NONE
		combat_phase_timer = 0.0


func _tick_combat_action(enemy, in_weapon_range: bool, data: Dictionary,
		is_ranged: bool, sim_delta: float) -> void:
	# If external code (e.g., tests) reset `_attack_cd = 0.0`, let an idle/recovering
	# ranged unit start its next shot cleanly.
	if combat_action != CombatActions.Action.IDLE and combat_phase == CombatActions.Phase.RECOVERY \
			and is_ranged and _attack_cd <= 0.0 and combat_phase_timer > 0.05:
		combat_action = CombatActions.Action.IDLE
		combat_phase = CombatActions.Phase.NONE
		combat_phase_timer = 0.0

	var rem := sim_delta
	var safety := 0
	while rem > 0.0 and safety < 6:
		safety += 1
		if combat_action == CombatActions.Action.IDLE:
			if enemy != null and in_weapon_range and not routed and not retreating and _has_ammo():
				var act: int = CombatActions.choose_action(self, enemy, data, is_ranged)
				start_action(act, enemy)
			else:
				break
		if combat_phase_timer > rem:
			combat_phase_timer -= rem
			rem = 0.0
			break
		rem -= maxf(combat_phase_timer, 0.0)
		combat_phase_timer = 0.0
		if combat_phase == CombatActions.Phase.STARTUP:
			combat_phase = CombatActions.Phase.ACTIVE
			combat_phase_timer = float(_action_timings[1])
			_trigger_active_action(enemy, data, is_ranged)
		elif combat_phase == CombatActions.Phase.ACTIVE:
			if not _action_hit_applied:
				_trigger_active_action(enemy, data, is_ranged)
			combat_phase = CombatActions.Phase.RECOVERY
			combat_phase_timer = float(_action_timings[2])
		else:
			combat_action = CombatActions.Action.IDLE
			combat_phase = CombatActions.Phase.NONE
			combat_phase_timer = 0.0
			_action_target = null
			_action_hit_applied = false
			break


func _trigger_active_action(fallback_enemy, data: Dictionary, is_ranged: bool) -> void:
	if _action_hit_applied:
		return
	var is_atk := combat_action == CombatActions.Action.LIGHT_ATTACK \
			or combat_action == CombatActions.Action.HEAVY_ATTACK \
			or combat_action == CombatActions.Action.RANGED_SHOT
	if not is_atk:
		_action_hit_applied = true
		return
	var tgt = _action_target if (_action_target != null and is_instance_valid(_action_target) and not _action_target.dead) else fallback_enemy
	if tgt == null or not is_instance_valid(tgt) or tgt.dead or routed or retreating or not _has_ammo():
		_action_hit_applied = true
		return
	var atk_range := float(data["atk_range"])
	if global_position.distance_to(tgt.global_position) > atk_range + 1.0:
		_action_hit_applied = true
		return
	_action_hit_applied = true
	_attack_cd = 1.0 / maxf(float(data.get("atk_rate", 1.0)), 0.05)
	if ammo_left >= 0:
		ammo_left -= 1
	var mult: float = UnitData.damage_multiplier(type_id, tgt.type_id)
	mult *= float(_action_timings[3]) # light vs heavy attack multiplier
	var variance := randf_range(0.9, 1.1)
	if tgt.is_building:
		mult *= maxf(float(data.get("building_damage", 1.0)), 0.0)
	if not is_ranged and _clock - _last_move_at <= CHARGE_WINDOW:
		mult *= maxf(float(data.get("charge_bonus", 1.0)), 1.0)
	if buffs.has("atk_mult"):
		mult *= float(buffs["atk_mult"].get("mult", 1.0))
	var morale_factor := 0.55 + 0.45 * clampf(morale, 0.0, 100.0) / 100.0
	var room_factor := lerpf(0.65, 1.0, _swing_eff) if is_ranged else _swing_eff
	var raw := float(data["atk"]) * mult * variance * morale_factor * room_factor
	tgt.resolve_hit(raw, type_id, not is_ranged, self)


# --- Defensive attributes (Phase 12, upgraded to action-frames in Phase 20) --
# Active single-action defense takes priority:
#   * Active DODGE  -> avoids incoming hit completely (zero dmg/morale loss)
#   * Active PARRY  -> negates melee hit AND staggers attacker for a counter!
#   * Active BLOCK  -> mitigates melee damage by `block_reduction`
#   * Units committed to attacking/recovering/staggered CANNOT passively defend!
func resolve_hit(raw: float, attacker_type: String, melee: bool, attacker = null) -> void:
	if dead:
		return
	var d: Dictionary = UnitData.get_data(type_id)
	if not is_building:
		if combat_action == CombatActions.Action.DODGE and combat_phase == CombatActions.Phase.ACTIVE:
			return # clean active dodge: zero damage, exits cooldown before attacker!
		if melee and combat_action == CombatActions.Action.PARRY and combat_phase == CombatActions.Phase.ACTIVE:
			# Crisp parry: negates blow and staggers attacker into hitstun!
			if attacker != null and is_instance_valid(attacker) and not attacker.dead and not attacker.is_building:
				attacker.start_action(CombatActions.Action.STAGGERED)
			return
		if melee and combat_action == CombatActions.Action.BLOCK and combat_phase == CombatActions.Phase.ACTIVE:
			raw *= 1.0 - clampf(float(d.get("block_reduction", 0.45)), 0.0, 1.0)
		elif combat_action == CombatActions.Action.IDLE:
			# Uncommitted idle unit still gets a modest passive reflex check
			# against ranged shots or surprise hits.
			if randf() < clampf(float(d.get("dodge", 0.0)) * 0.5, 0.0, 0.45):
				return
			if melee:
				var blk := clampf(float(d.get("block", 0.0)) * 0.5, 0.0, 0.45)
				if randf() < blk:
					raw *= 1.0 - clampf(float(d.get("block_reduction", 0.4)), 0.0, 1.0)
	var pierce := clampf(
			float(UnitData.get_data(attacker_type).get("armor_piercing", 0.0))
			if attacker_type != "" else 0.0, 0.0, 1.0)
	var armor := effective_armor() * (1.0 - pierce)
	var final_dmg := raw * (1.0 - clampf(armor, 0.0, 0.9))
	# Mod combat hook (Phase 15): mods may inspect, scale, or cancel damage.
	var ml = _mod_loader()
	if ml != null and ml.has_method("emit_hook"):
		var ctx := {
			"attacker": attacker,
			"defender": self,
			"amount": final_dmg,
			"melee": melee,
			"cancel": false,
		}
		ml.emit_hook("before_damage", ctx)
		if bool(ctx.get("cancel", false)):
			return
		final_dmg = maxf(float(ctx.get("amount", final_dmg)), 0.0)
	take_damage(final_dmg, attacker)
	if ml != null and ml.has_method("emit_hook"):
		ml.emit_hook("after_damage", {
			"attacker": attacker,
			"defender": self,
			"amount": final_dmg,
			"melee": melee,
		})


func effective_armor() -> float:
	var a := float(UnitData.get_data(type_id).get("armor", 0.0)) + armor_bonus_from_gear
	if buffs.has("armor_add"):
		a += float(buffs["armor_add"].get("add", 0.0))
	return clampf(a, 0.0, 0.9)


# Zero-pop unified animation state & normalized phase [0..1) shared across
# LOD 0 (AnimationTree), LOD 1 (AnimationPlayer), and LOD 2 (GPU bone texture).
func anim_state_id() -> int:
	return AnimationRegistry.resolve_state(combat_action, velocity_xz.length_squared(), routed, dead)


func anim_phase_norm() -> float:
	if combat_action != CombatActions.Action.IDLE:
		var su := float(_action_timings[0])
		var ac := float(_action_timings[1])
		var rc := float(_action_timings[2])
		var total := maxf(su + ac + rc, 0.05)
		var elapsed := 0.0
		if combat_phase == CombatActions.Phase.STARTUP:
			elapsed = maxf(su - combat_phase_timer, 0.0)
		elif combat_phase == CombatActions.Phase.ACTIVE:
			elapsed = su + maxf(ac - combat_phase_timer, 0.0)
		else:
			elapsed = su + ac + maxf(rc - combat_phase_timer, 0.0)
		return clampf(elapsed / total, 0.0, 0.999)
	# Locomotion / idle continuous phase derived from sim clock + deterministic offset.
	var offset := fmod(float(maxi(sim_index, 0)) * 0.173, 1.0)
	var freq := 1.8 if routed else (1.25 if velocity_xz.length_squared() > 0.25 else 0.55)
	return fposmod(_clock * freq + offset, 1.0)


func _update_routed(enemy, sim_delta: float) -> void:
	if is_building:
		return
	# Morale regrows only out of the enemy's notice: no enemy within 25 m and
	# the unit slowly steadies, until a routed unit rallies again.
	var threatened := enemy != null \
			and global_position.distance_to(enemy.global_position) < 25.0
	if not threatened:
		morale = clampf(morale + MORALE_RECOVER * sim_delta, 0.0, 100.0)
		if routed and morale >= MORALE_RESUME:
			routed = false


func adjust_morale(delta: float) -> void:
	if dead or is_building:
		return
	morale = clampf(morale + delta, 0.0, 100.0)
	if not routed and morale <= MORALE_ROUT:
		routed = true
	elif routed and morale >= MORALE_RESUME:
		routed = false


func take_damage(amount: float, killer = null) -> void:
	if dead:
		return
	hp -= amount
	# Every wound shakes the unit, scaled by its personality resilience.
	var prof: Dictionary = Personalities.get_profile(personality_id)
	var res := clampf(float(prof.get("morale_resilience", 1.0)), 0.5, 1.6)
	adjust_morale(-(amount / maxf(max_hp, 1.0)) * MORALE_HIT_FACTOR * res)
	if hp <= 0.0:
		_die(killer)


# --- Abilities (Phase 12) ---------------------------------------------------
func abilities() -> Array:
	var data: Dictionary = UnitData.get_data(type_id)
	var ab = data.get("abilities", [])
	return ab if ab is Array else []


func can_use_ability(ab: Dictionary) -> bool:
	if dead or routed:
		return false
	return _clock >= float(ability_cd.get(str(ab.get("id", "")), 0.0))


func ability_cooldown_left(ab: Dictionary) -> float:
	var t := float(ability_cd.get(str(ab.get("id", "")), 0.0))
	return maxf(t - _clock, 0.0)


func use_ability(ab: Dictionary) -> bool:
	if not can_use_ability(ab):
		return false
	var id := str(ab.get("id", ""))
	ability_cd[id] = _clock + maxf(float(ab.get("cooldown", 10.0)), 1.0)
	var eff: Dictionary = ab.get("effect", {}) as Dictionary
	var dur := maxf(float(eff.get("duration", 0.0)), 0.0)
	if eff.has("morale_restore"):
		morale = clampf(morale + float(eff["morale_restore"]), 0.0, 100.0)
		if routed and morale >= MORALE_RESUME:
			routed = false
	if eff.has("heal"):
		hp = minf(max_hp, hp + float(eff["heal"]))
	if dur > 0.0:
		if eff.has("atk_mult"):
			buffs["atk_mult"] = {"mult": float(eff["atk_mult"]), "until": _clock + dur}
		if eff.has("speed_mult"):
			buffs["speed_mult"] = {"mult": float(eff["speed_mult"]), "until": _clock + dur}
		if eff.has("armor_add"):
			buffs["armor_add"] = {"add": float(eff["armor_add"]), "until": _clock + dur}
	# Custom mod-registered ability effects (Phase 15).
	var ml = _mod_loader()
	if ml != null and ml.has_method("get_ability_effect"):
		for k in eff.keys():
			var handler = ml.get_ability_effect(str(k))
			if handler is Callable and (handler as Callable).is_valid():
				(handler as Callable).call(self, eff[k], eff, _mgr)
	return true


func _buff_clock_reset() -> void:
	for k in buffs.keys():
		if float(buffs[k].get("until", 0.0)) <= _clock:
			buffs.erase(k)


func _die(killer = null) -> void:
	if dead:
		return
	dead = true
	set_selected(false)
	has_move_order = false
	attack_target = null
	attack_target_squad = -1
	order_ranged = false
	if _label != null:
		_label.visible = false
	var ml = _mod_loader()
	if ml != null and ml.has_method("emit_hook"):
		ml.emit_hook("unit_killed", {"unit": self, "killer": killer, "mgr": _mgr})
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("on_unit_killed"):
		_mgr.on_unit_killed(self)
	var visual: Node3D = _blob if _blob != null else get_node_or_null("CustomModel") as Node3D
	if visual != null:
		var tween := create_tween()
		tween.tween_property(visual, "scale", Vector3(0.1, 0.1, 0.1), 0.4)
		tween.tween_callback(queue_free)
	else:
		queue_free()
