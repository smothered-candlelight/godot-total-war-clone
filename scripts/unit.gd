class_name Unit
extends Node3D

const UnitData := preload("res://scripts/unit_data.gd")

const SEPARATION_RADIUS := 2.0
const ATTACK_TICK := 1.0 # seconds between attack ticks
const LABEL_UPDATE_INTERVAL := 0.25
const CHASE_RANGE_FACTOR := 1.5 # ranged units chase up to this x range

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
var team: int = 0 # 0 = player (blue-ish), 1 = enemy (red-ish)
var hp: float = 100.0
var max_hp: float = 100.0
var dead: bool = false

# Stable spawn-order index assigned by BattleManager; -1 in standalone tests.
var sim_index: int = -1

var target_pos: Vector3 = Vector3.ZERO
var has_move_order: bool = false
var attack_target = null # Unit; focused-fire order from the player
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
var sep_radius: float = SEPARATION_RADIUS # collision radius for separation

var _attack_cd := 0.0
var _label_timer := 0.0
var _fighting := false

# Cached nearest-enemy list (Unit), MD neighbor-list style.
var cached_enemy = null
var _tgt_timer := 0.0

# Cached BattleManager (the parent). Null when running standalone
# (e.g. `godot -s test_combat.gd`), in which case brute-force fallbacks run.
var _mgr = null

var _blob: MeshInstance3D
var _label: Label3D
var _ring: MeshInstance3D
var _base_material: StandardMaterial3D


func setup(p_type_id: String, p_team: int) -> void:
	type_id = p_type_id
	team = p_team
	var data: Dictionary = UnitData.get_data(type_id)
	max_hp = float(data["max_hp"])
	hp = max_hp
	ammo_left = int(data.get("ammo", -1))
	if data.has("default_volley"):
		volley_mode = bool(data["default_volley"])
	if data.has("default_snipe"):
		snipe_mode = bool(data["default_snipe"])
	_build_visuals(data)


func _ready() -> void:
	_mgr = get_parent()


func _build_visuals(data: Dictionary) -> void:
	if is_building:
		_build_building_visuals(data)
		_build_ring_and_label(data)
		_refresh_label()
		return
	# Blob body: a colored box standing on the ground.
	var mesh := BoxMesh.new()
	mesh.size = Vector3(1.6, 1.4, 1.6)
	_blob = MeshInstance3D.new()
	_blob.mesh = mesh
	_blob.position = Vector3(0, 0.7, 0)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = _team_tint(data["color"] as Color)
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


func _build_ring_and_label(data: Dictionary) -> void:
	# Selection ring (hidden until selected).
	var ring_mesh := CylinderMesh.new()
	ring_mesh.top_radius = 1.3
	ring_mesh.bottom_radius = 1.3
	ring_mesh.height = 0.05
	_ring = MeshInstance3D.new()
	_ring.mesh = ring_mesh
	var ring_mat := StandardMaterial3D.new()
	ring_mat.albedo_color = Color(1.0, 0.9, 0.2)
	ring_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_ring.material_override = ring_mat
	_ring.position = Vector3(0, 0.05, 0)
	_ring.visible = false
	add_child(_ring)

	# Name + HP label floating above.
	_label = Label3D.new()
	_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_label.font_size = 40
	_label.position = Vector3(0, 4.2 if is_building else 2.4, 0)
	_label.modulate = Color(0.85, 0.85, 0.85) if team == 0 else Color(1.0, 0.7, 0.7)
	add_child(_label)


func _team_tint(c: Color) -> Color:
	# Brighten for the player, darken for the enemy so teams read at a glance.
	return c if team == 0 else c.darkened(0.35)


func set_selected(v: bool) -> void:
	selected = v
	if _ring:
		_ring.visible = v


func command_move(p_target: Vector3, p_offset: Vector3) -> void:
	target_pos = p_target + p_offset
	has_move_order = true
	attack_target = null
	order_ranged = false


func command_attack(target, p_ranged: bool = false) -> void:
	attack_target = target
	has_move_order = false
	# Only ranged types can hold a fire-at-range order; melee units always charge.
	order_ranged = p_ranged and bool(UnitData.get_data(type_id)["ranged"])


# Halt: cancel every active order and stand put. Deliberately does NOT touch
# volley_mode / snipe_mode - a halt stops movement, not fire discipline.
func command_halt() -> void:
	has_move_order = false
	target_pos = global_position
	attack_target = null
	order_ranged = false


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
	var data: Dictionary = UnitData.get_data(type_id)
	var atk_range := float(data["atk_range"])
	return atk_range * CHASE_RANGE_FACTOR if bool(data["ranged"]) else atk_range + 2.0


func _resolve_enemy(chase_range: float):
	# Snipe mode (Phase 9): without an explicit attack order the unit ignores
	# everything — it holds its fire even with enemies inside weapon range and
	# does not chase. The order itself still works via attack_target below.
	if snipe_mode and attack_target == null:
		return null

	# A focused attack order overrides nearest-enemy targeting and lets the
	# unit pursue its target anywhere on the field.
	if attack_target != null:
		if is_instance_valid(attack_target) and not attack_target.dead:
			return attack_target
		attack_target = null

	# Fast path: cached enemy still close enough to be worth keeping.
	if cached_enemy != null and is_instance_valid(cached_enemy) \
			and not cached_enemy.dead and cached_enemy.team != team \
			and _tgt_timer > 0.0 \
			and global_position.distance_to(cached_enemy.global_position) <= chase_range + TARGET_KEEP_MARGIN:
		return cached_enemy

	_request_scan(chase_range)
	return cached_enemy


func _request_scan(chase_range: float) -> void:
	_tgt_timer = TARGET_REFRESH + fmod(float(get_instance_id()) * 0.13, TARGET_STAGGER)
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("scan_nearest_for"):
		cached_enemy = _mgr.scan_nearest_for(self, chase_range)
	else:
		cached_enemy = _nearest_enemy(chase_range)


func _nearest_enemy(max_range: float):
	# Standalone brute-force fallback (no manager): used by `-s` test runs.
	var best: Node3D = null
	var best_dist := max_range
	for u in get_tree().get_nodes_in_group("units"):
		var other := u as Unit
		if other == null or not is_instance_valid(other) or other.dead \
				or other.team == team or other.is_building:
			continue
		var d := global_position.distance_to(other.global_position)
		if d < best_dist:
			best_dist = d
			best = other
	return best


func _refresh_label() -> void:
	if _label == null:
		return
	var data: Dictionary = UnitData.get_data(type_id)
	var pct := int(clamp(hp / max_hp, 0.0, 1.0) * 100.0)
	_label.text = "%s  %d%%" % [data["display"], pct]


func _process(delta: float) -> void:
	if dead:
		return

	var sim_delta := delta * _sim_scale()
	if sim_delta <= 0.0:
		return # battle paused / speed 0: simulation is frozen entirely

	var data: Dictionary = UnitData.get_data(type_id)
	var atk_range := float(data["atk_range"])
	var chase := chase_range()

	_attack_cd = maxf(_attack_cd - sim_delta, 0.0)
	_tgt_timer = maxf(_tgt_timer - sim_delta, 0.0)

	# --- Combat ---------------------------------------------------------
	# Shooting no longer blocks movement: units fight and march at once,
	# so an explicit move order always relocates the unit (this fixes
	# archers refusing to move while any enemy was alive).
	var enemy = _resolve_enemy(chase)
	var in_weapon_range := false
	if enemy != null:
		in_weapon_range = global_position.distance_to(enemy.global_position) <= atk_range + 0.5
	_fighting = in_weapon_range
	if enemy != null and in_weapon_range and _attack_cd <= 0.0 and _has_ammo():
		_attack_cd = ATTACK_TICK
		if ammo_left >= 0:
			ammo_left -= 1
		var mult: float = UnitData.damage_multiplier(type_id, enemy.type_id)
		var variance := randf_range(0.9, 1.1)
		enemy.take_damage(float(data["atk"]) * mult * variance)
	if enemy != null and in_weapon_range and not has_move_order:
		_face_towards(enemy.global_position)

	# --- Anti-stacking (Phase 11) ----------------------------------------
	# Separation normally steers MOVING units around each other, but stationary
	# blobs (fighting at a chokepoint, parked after an order) could pile into the
	# exact same spot. Idle units therefore also get a direct positional push so
	# they can never overlap.
	if not is_building and not has_move_order and attack_target == null:
		var push := _separation_impulse() * separation_push_speed() * sim_delta
		if push.length_squared() > 0.0001:
			global_position.x = clampf(global_position.x + push.x, -_bound(), _bound())
			global_position.z = clampf(global_position.z + push.z, -_bound(), _bound())

	# --- Movement -------------------------------------------------------
	if is_building:
		return # buildings are static: they shoot, they do not march
	if has_move_order and global_position.distance_to(target_pos) > 0.4:
		_move_towards(target_pos, float(data["speed"]), sim_delta)
	elif attack_target != null and is_instance_valid(attack_target) and not attack_target.dead:
		# Pursue a focused attack order. A fire-at-range order halts the unit once
		# it is inside its own weapon range, so archers volley instead of charging.
		var stand_off := atk_range * 0.95 if order_ranged else 0.0
		if not order_ranged \
				or global_position.distance_to(attack_target.global_position) > stand_off:
			_move_towards(attack_target.global_position, float(data["speed"]), sim_delta)
	elif enemy != null and not in_weapon_range and not bool(data["ranged"]):
		# Chase a melee-band enemy that is out of weapon range.
		_move_towards(enemy.global_position, float(data["speed"]), sim_delta)
	elif team == 1 and not has_move_order:
		# Simple enemy AI: advance toward the nearest player unit.
		var prey = _resolve_enemy(200.0)
		if prey:
			_move_towards(prey.global_position, float(data["speed"]) * 0.6, sim_delta)

	_label_timer -= delta
	if _label_timer <= 0.0:
		_label_timer = LABEL_UPDATE_INTERVAL
		_refresh_label()


func _face_towards(p: Vector3) -> void:
	var dir := p - global_position
	dir.y = 0.0
	if dir.length_squared() > 0.01:
		var target := global_position + dir
		if target.is_zero_approx():
			target = global_position + dir.normalized()
		global_basis = global_basis.looking_at(target, Vector3.UP)


func _bound() -> float:
	var gw := get_node_or_null("/root/GameWorld")
	if gw != null:
		return float(gw.map_half) - 4.0
	return 76.0

func separation_push_speed() -> float:
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("get_separation_push"):
		return float(_mgr.get_separation_push())
	return 2.5

func _move_towards(p: Vector3, speed: float, delta: float) -> void:
	var dir := p - global_position
	dir.y = 0.0
	dir = dir.normalized()

	# Separation: push away from other units crowding this one. With the
	# manager's linked-cell grid this is a local O(k) query instead of an
	# O(n) scan over every unit on the field (MD cutoff-radius logic).
	dir += _separation_impulse()

	dir = dir.normalized()
	# Terrain matters: roads speed units up, forests/rivers slow them down.
	# Node lookup (not the autoload identifier) so headless -s test runs work too.
	var gw := get_node_or_null("/root/GameWorld")
	var terrain_mult := 1.0
	var bound := _bound()
	if gw != null:
		terrain_mult = float(gw.speed_mult_at(global_position))
	global_position += dir * speed * terrain_mult * delta
	global_position.x = clampf(global_position.x, -bound, bound)
	global_position.z = clampf(global_position.z, -bound, bound)
	if gw != null and gw.has_method("height_at"):
		# Sit on the 3D heightfield (Phase 11) instead of floating over slopes.
		global_position.y = float(gw.height_at(global_position.x, global_position.z))


func _separation_impulse() -> Vector3:
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("grid_separation_impulse"):
		return _mgr.grid_separation_impulse(self)
	# Standalone fallback: brute-force over the "units" group.
	var imp := Vector3.ZERO
	for u in get_tree().get_nodes_in_group("units"):
		var other := u as Unit
		if other == null or other == self or not is_instance_valid(other) or other.dead:
			continue
		var offset := global_position - other.global_position
		offset.y = 0.0
		var d := offset.length()
		var r := maxf(SEPARATION_RADIUS, other.sep_radius)
		if d < r and d > 0.01:
			imp += (offset / d) * (r - d)
	return imp


func take_damage(amount: float) -> void:
	if dead:
		return
	hp -= amount
	if hp <= 0.0:
		_die()


func _die() -> void:
	dead = true
	set_selected(false)
	has_move_order = false
	var tween := create_tween()
	tween.tween_property(_blob, "scale", Vector3(0.1, 0.1, 0.1), 0.4)
	tween.tween_callback(queue_free)