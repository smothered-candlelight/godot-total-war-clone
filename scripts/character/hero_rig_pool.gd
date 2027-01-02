class_name HeroRigPool
extends Node3D

# ---------------------------------------------------------------------------
# Distance-Based Pooled LOD 0 / LOD 1 Character Rig Manager (Milestone 3).
#
# Architectural guarantees:
#   1. **Purely Distance-Based with Hysteresis:**
#        * LOD 0: enter <= `lod0_dist` (18 m), exit > `lod0_dist + lod0_hyst` (20 m)
#        * LOD 1: enter <= `lod1_dist` (45 m), exit > `lod1_dist + lod1_hyst` (48 m)
#      Prevents rapid boundary thrashing when the camera hovers near a threshold.
#   2. **O(k) Spatial Promotion (NEVER Full-Army Scans):**
#      Queries only `sim_grid.nearby(cam_pos, lod1_dist + lod1_hyst)` (Standard
#      mode) or `mega_sim.query_nearby_slots(cam_pos, ...)` (Mega-Sim mode),
#      plus active `DuelManager` focus points.
#   3. **LRU Baked ArrayMesh Cache (~48 entries) + Per-Frame Bake Budget (1-2):**
#      Caps expensive GNM morph + bitmask-culling bakes per frame. Units waiting
#      for their bake slot are NOT added to the returned `promoted_ids` set, so
#      `UnitRenderer` keeps rendering them cleanly in LOD 2 with zero pop-in.
#   4. **Live Scavenging Cache Invalidation:**
#      `invalidate_unit(unit_id)` evicts stale baked meshes for `unit_id` and
#      marks its active rig slot dirty for priority re-assembly.
#   5. **Zero-Pop Animation Phase Sync:**
#      Carries normalized `anim_phase` across LOD 2 <-> LOD 1 <-> LOD 0 handoffs.
# ---------------------------------------------------------------------------

const Settings := preload("res://scripts/settings.gd")
const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")
const GNMAssetLoader := preload("res://scripts/character/gnm_asset_loader.gd")
const CharacterAssembler := preload("res://scripts/character/character_assembler.gd")
const SkeletonModifierAdapter := preload("res://scripts/character/skeleton_modifier_adapter.gd")

const FLIP_Y_BASIS := Basis(Vector3(-1.0, 0.0, 0.0), Vector3(0.0, 1.0, 0.0), Vector3(0.0, 0.0, -1.0))

# Configurable thresholds & caps
var lod0_dist := 18.0
var lod0_hysteresis := 2.0
var lod0_max_rigs := 8
var lod1_dist := 45.0
var lod1_hysteresis := 3.0
var lod1_max_rigs := 24
var bakes_per_frame := 2
var lru_cache_size := 48
var min_dwell_sec := 0.75 # prevents musical-chairs cap-eviction flickering in dense crowds

# Pre-allocated rig pools (Array of RigSlot dicts)
var _lod0_pool: Array = []
var _lod1_pool: Array = []
var _active_by_unit := {}   # unit_id -> RigSlot dict
var _unit_tier := {}        # unit_id -> 0 | 1 (hysteresis state)
var _unit_dwell := {}       # unit_id -> seconds spent continuously promoted
var _demote_cooldown := {}  # unit_id -> remaining seconds before re-promoting after cap eviction
var _dirty_units := {}      # unit_id -> true (scavenged while promoted)

# LRU Bake Cache: key "unit_id:version:tier" -> BakeResult dict; _lru_order tracks recency
var _bake_cache := {}
var _lru_order: Array[String] = []

# Telemetry for automated tests & perf logging
var last_frame_bakes := 0
var total_bakes := 0
var cache_hits := 0
var cache_evictions := 0
var last_lod0_active := 0
var last_lod1_active := 0
var last_pending_bakes := 0


func _ready() -> void:
	reload_settings()
	GNMAssetLoader.prewarm()
	_ensure_pools()


func reload_settings() -> void:
	lod0_dist = maxf(Settings.getf("character.lod0_dist", 18.0), 4.0)
	lod0_hysteresis = clampf(Settings.getf("character.lod0_hysteresis", 2.0), 0.25, 10.0)
	lod0_max_rigs = clampi(Settings.geti("character.lod0_max_rigs", 8), 2, 32)
	lod1_dist = maxf(Settings.getf("character.lod1_dist", 45.0), lod0_dist + 6.0)
	lod1_hysteresis = clampf(Settings.getf("character.lod1_hysteresis", 3.0), 0.5, 15.0)
	lod1_max_rigs = clampi(Settings.geti("character.lod1_max_rigs", 24), 4, 120)
	bakes_per_frame = clampi(Settings.geti("character.bakes_per_frame", 2), 1, 8)
	lru_cache_size = clampi(Settings.geti("character.lru_cache_size", 48), 8, 256)


func _ensure_pools() -> void:
	while _lod0_pool.size() < lod0_max_rigs:
		_lod0_pool.append(_create_rig_slot(0, _lod0_pool.size()))
	while _lod1_pool.size() < lod1_max_rigs:
		_lod1_pool.append(_create_rig_slot(1, _lod1_pool.size()))


func _create_rig_slot(tier: int, idx: int) -> Dictionary:
	var root := Node3D.new()
	root.name = "HeroRig_LOD%d_%02d" % [tier, idx]
	root.visible = false
	root.process_mode = Node.PROCESS_MODE_DISABLED
	add_child(root)

	var skel := GNMPlaceholderFactory.create_skeleton()
	root.add_child(skel)

	var body_mi := MeshInstance3D.new()
	body_mi.name = "BodyMesh"
	if tier >= 1:
		body_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	skel.add_child(body_mi)

	var soft_root := Node3D.new()
	soft_root.name = "SoftOutfits"
	skel.add_child(soft_root)

	var anim_player := AnimationPlayer.new()
	anim_player.name = "AnimPlayer"
	root.add_child(anim_player)
	anim_player.add_animation_library(&"", GNMPlaceholderFactory.get_animation_library())

	var anim_tree: AnimationTree = null
	var mod_handles := {}
	if tier == 0:
		# Full LOD 0 stack: AnimationTree + ordered SkeletonModifier3D stack
		anim_tree = _build_lod0_anim_tree(anim_player)
		root.add_child(anim_tree)
		mod_handles = SkeletonModifierAdapter.install_lod0_stack(skel, root)
		SkeletonModifierAdapter.set_modifiers_active(mod_handles, false)

	return {
		"tier": tier,
		"index": idx,
		"root": root,
		"skeleton": skel,
		"body_mi": body_mi,
		"soft_root": soft_root,
		"rigid_sockets": {},
		"anim_player": anim_player,
		"anim_tree": anim_tree,
		"mod_handles": mod_handles,
		"unit_id": -1,
		"applied_version": -1,
		"current_state": -1,
		"expr_indices": [],
		"cloth_mat": null,
		"body_mat": null,
	}


static func _build_lod0_anim_tree(anim_player: AnimationPlayer) -> AnimationTree:
	var tree := AnimationTree.new()
	tree.name = "AnimTree"
	tree.anim_player = NodePath("../" + anim_player.name)
	var sm := AnimationNodeStateMachine.new()
	for st_name in AnimationRegistry.STATE_KEYS:
		var node := AnimationNodeAnimation.new()
		node.animation = StringName(st_name)
		sm.add_node(StringName(st_name), node)
	tree.tree_root = sm
	tree.active = false # driven explicitly via playback / AnimPlayer seek for deterministic phase sync
	return tree


# ---------------------------------------------------------------------------
# Cache Management & Live Scavenging Invalidation
# ---------------------------------------------------------------------------

func invalidate_unit(unit_id: int) -> void:
	var prefix := "%d:" % unit_id
	for i in range(_lru_order.size() - 1, -1, -1):
		if _lru_order[i].begins_with(prefix):
			var k := _lru_order[i]
			_lru_order.remove_at(i)
			_bake_cache.erase(k)
	_dirty_units[unit_id] = true
	if _active_by_unit.has(unit_id):
		var slot: Dictionary = _active_by_unit[unit_id]
		slot["applied_version"] = -1


func _cache_key(unit_id: int, version: int, tier: int) -> String:
	return "%d:%d:%d" % [unit_id, version, tier]


func _cache_get(key: String) -> Variant:
	if not _bake_cache.has(key):
		return null
	cache_hits += 1
	_lru_order.erase(key)
	_lru_order.append(key)
	return _bake_cache[key]


func _cache_put(key: String, bake: Dictionary) -> void:
	if _bake_cache.has(key):
		_lru_order.erase(key)
	_bake_cache[key] = bake
	_lru_order.append(key)
	while _lru_order.size() > lru_cache_size:
		var oldest: String = _lru_order.pop_front()
		_bake_cache.erase(oldest)
		cache_evictions += 1


func cache_size() -> int:
	return _bake_cache.size()


func release_all() -> void:
	for uid in _active_by_unit.keys():
		_release_slot(_active_by_unit[uid] as Dictionary)
	_active_by_unit.clear()
	_unit_tier.clear()
	_unit_dwell.clear()
	_demote_cooldown.clear()
	last_lod0_active = 0
	last_lod1_active = 0
	last_pending_bakes = 0
	last_frame_bakes = 0


func _release_slot(slot: Dictionary) -> void:
	slot["unit_id"] = -1
	slot["applied_version"] = -1
	slot["current_state"] = -1
	var ap := slot.get("anim_player", null) as AnimationPlayer
	if ap != null and is_instance_valid(ap):
		ap.stop()
	if int(slot["tier"]) == 0:
		SkeletonModifierAdapter.set_modifiers_active(slot["mod_handles"] as Dictionary, false)
	var root := slot["root"] as Node3D
	if root != null and is_instance_valid(root):
		root.visible = false
		root.process_mode = Node.PROCESS_MODE_DISABLED


# ---------------------------------------------------------------------------
# Standard Node3D Spatial Promotion (`sim_grid.gd` — NEVER Full-Army Scan!)
# ---------------------------------------------------------------------------

func sync_standard(sim_grid, all_units: Array, appearance_store, cam: Camera3D,
		delta: float, active_duels: Array = []) -> Dictionary:
	_ensure_pools()
	last_frame_bakes = 0
	last_pending_bakes = 0
	if cam == null or appearance_store == null:
		release_all()
		return {}

	var cam_pos := cam.global_position
	var query_r := lod1_dist + lod1_hysteresis + 2.0

	# O(k) spatial candidate collection via `sim_grid.gd` (plus active duelists).
	var cand_map := {} # unit_id -> Unit
	if sim_grid != null and sim_grid.count > 0:
		# Build fast sim_index lookup only for the queried local subset.
		var nearby_ids: Array = sim_grid.nearby(cam_pos, query_r)
		var id_set := {}
		for nid in nearby_ids:
			id_set[int(nid)] = true
		for d in active_duels:
			var a = d.get("a", null)
			var b = d.get("b", null)
			if a != null and is_instance_valid(a) and not a.dead:
				cand_map[int(a.sim_index)] = a
			if b != null and is_instance_valid(b) and not b.dead:
				cand_map[int(b.sim_index)] = b
		# Resolve local IDs through BattleManager's O(1) unit_by_sim_index if available.
		var bm := get_parent().get_parent() if get_parent() != null else null
		if bm != null and bm.has_method("unit_by_sim_index"):
			for nid in id_set.keys():
				var u = bm.unit_by_sim_index(int(nid))
				if u != null and not u.dead and not u.is_building \
						and u.get_node_or_null("CustomModel") == null:
					cand_map[int(nid)] = u
		else:
			for u in all_units:
				if u != null and is_instance_valid(u) and not u.dead and not u.is_building \
						and id_set.has(int(u.sim_index)):
					cand_map[int(u.sim_index)] = u
	else:
		# Small standalone test fallback when sim_grid hasn't been constructed yet.
		var r2 := query_r * query_r
		for u in all_units:
			if u == null or not is_instance_valid(u) or u.dead or u.is_building:
				continue
			if cam_pos.distance_squared_to(u.global_position) <= r2:
				cand_map[int(u.sim_index)] = u

	_tick_cooldowns(delta)
	# Evaluate distance + hysteresis per candidate.
	var use_frustum_bias := not DisplayServer.get_name().to_lower().contains("headless")
	var scored: Array = [] # [{uid, unit, dist, rank_dist, want_tier}]
	for uid_v in cand_map.keys():
		var uid := int(uid_v)
		if not appearance_store.has_unit(uid):
			continue
		var u = cand_map[uid_v]
		var wp: Vector3 = u.global_position
		var d2 := cam_pos.distance_squared_to(wp)
		var want_tier := _evaluate_tier_with_hysteresis(uid, d2, u.duel_partner != null)
		if want_tier < 0:
			continue
		var dist := sqrt(d2)
		var rdist := _candidate_rank_dist(uid, dist, wp, cam, use_frustum_bias, u.duel_partner != null)
		scored.append({"uid": uid, "unit": u, "dist": dist, "rank_dist": rdist, "want_tier": want_tier})

	var desired := _assign_slots_stable(scored, lod0_max_rigs, lod1_max_rigs, "unit")

	# Release rigs for units that moved out of range or changed LOD tier.
	for uid_v in _active_by_unit.keys():
		var uid := int(uid_v)
		var slot: Dictionary = _active_by_unit[uid]
		if not desired.has(uid) or int(desired[uid]["tier"]) != int(slot["tier"]):
			_release_slot(slot)
			_active_by_unit.erase(uid)
			_unit_dwell.erase(uid)
			if not desired.has(uid):
				_unit_tier.erase(uid)
				_demote_cooldown[uid] = min_dwell_sec

	var gw := get_node_or_null("/root/GameWorld")
	var promoted_ids := {}
	last_lod0_active = 0
	last_lod1_active = 0

	for uid_v in desired.keys():
		var uid := int(uid_v)
		var tier := int(desired[uid]["tier"])
		var u = desired[uid]["unit"]
		var ver: int = appearance_store.appearance_version[uid]
		var ckey := _cache_key(uid, ver, tier)
		var slot: Dictionary = _active_by_unit.get(uid, {})
		var already_bound := (not slot.is_empty()) and int(slot["applied_version"]) == ver and not _dirty_units.has(uid)
		var bake: Variant = null
		if not already_bound:
			bake = _cache_get(ckey)
			if bake == null:
				if last_frame_bakes >= bakes_per_frame:
					# Bake budget exhausted this frame -> keep unit visible in LOD 2!
					last_pending_bakes += 1
					continue
				bake = CharacterAssembler.bake_character(
					appearance_store.dna_seed[uid],
					appearance_store.preset_id[uid],
					appearance_store.outfit_slots[uid],
					appearance_store.get_colors(uid),
					tier
				)
				_cache_put(ckey, bake as Dictionary)
				last_frame_bakes += 1
				total_bakes += 1
			if slot.is_empty():
				slot = _claim_free_slot(tier)
				if slot.is_empty():
					continue
				slot["unit_id"] = uid
				slot["applied_version"] = -1
				_active_by_unit[uid] = slot
			CharacterAssembler.apply_bake_to_rig(bake as Dictionary,
					slot["skeleton"] as Skeleton3D,
					slot["body_mi"] as MeshInstance3D,
					slot["soft_root"] as Node3D,
					slot["rigid_sockets"] as Dictionary)
			slot["applied_version"] = ver
			slot["cloth_mat"] = (bake as Dictionary).get("cloth_material", null)
			slot["body_mat"] = (bake as Dictionary).get("body_material", null)
			slot["expr_indices"] = (bake as Dictionary).get("expr_indices", [])
			_dirty_units.erase(uid)

		# Unit uses Basis.looking_at (-Z forward), whereas GNM v4 faces +Z -> rotate 180 deg around Y
		_update_rig_pose(slot, u.global_position, u.global_basis * FLIP_Y_BASIS,
				u.anim_state_id(), u.anim_phase_norm(),
				_look_target_for_unit(u), gw, delta)
		_unit_tier[uid] = tier
		_unit_dwell[uid] = float(_unit_dwell.get(uid, 0.0)) + maxf(delta, 0.0)
		promoted_ids[uid] = true
		if tier == 0:
			last_lod0_active += 1
		else:
			last_lod1_active += 1

	return promoted_ids


# ---------------------------------------------------------------------------
# Mega-Sim O(k) Spatial Promotion (`MegaArmySim.query_nearby_slots`)
# ---------------------------------------------------------------------------

func sync_mega_sim(mega_sim, appearance_store, cam: Camera3D, delta: float, active_duels: Array = []) -> PackedInt32Array:
	_ensure_pools()
	last_frame_bakes = 0
	last_pending_bakes = 0
	var out := PackedInt32Array()
	if cam == null or mega_sim == null or appearance_store == null:
		release_all()
		return out

	var cam_pos := cam.global_position
	var query_r := lod1_dist + lod1_hysteresis + 2.0
	var near_slots: PackedInt32Array = mega_sim.query_nearby_slots(cam_pos, query_r)
	var rf: PackedFloat32Array = mega_sim.get_render_floats()

	# Also guarantee currently active in-range rigs & nearby active duelists stay evaluated!
	var duelist_set := {}
	for d in active_duels:
		if bool(d.get("is_mega", false)):
			var sa := int(d.get("slot_a", -1))
			var sb := int(d.get("slot_b", -1))
			if sa >= 0: duelist_set[sa] = true
			if sb >= 0: duelist_set[sb] = true

	var seen_slots := {}
	var cand_slots := PackedInt32Array()
	for s in near_slots:
		if not seen_slots.has(s):
			seen_slots[s] = true
			cand_slots.append(s)
	for extra_uid in duelist_set.keys():
		var s := int(extra_uid)
		if not seen_slots.has(s) and s >= 0 and s < int(mega_sim.count) and mega_sim.is_bldg[s] == 0:
			var o_d := s * 8
			if o_d + 5 < rf.size() and (int(roundf(rf[o_d + 5])) & 1) == 0:
				seen_slots[s] = true
				cand_slots.append(s)
	for uid_v in _active_by_unit.keys():
		var s := int(uid_v)
		if not seen_slots.has(s) and s >= 0 and s < int(mega_sim.count) and mega_sim.is_bldg[s] == 0:
			var o_a := s * 8
			if o_a + 5 < rf.size() and (int(roundf(rf[o_a + 5])) & 1) == 0:
				seen_slots[s] = true
				cand_slots.append(s)

	_tick_cooldowns(delta)
	var use_frustum_bias := not DisplayServer.get_name().to_lower().contains("headless")
	var scored: Array = []
	for s in cand_slots:
		if not appearance_store.has_unit(s):
			continue
		var o := s * 8
		var wp := Vector3(rf[o], rf[o + 1], rf[o + 2])
		var d2 := cam_pos.distance_squared_to(wp)
		var is_duel := duelist_set.has(s)
		var wt := _evaluate_tier_with_hysteresis(s, d2, is_duel)
		if wt < 0:
			continue
		var dist := sqrt(d2)
		var rdist := _candidate_rank_dist(s, dist, wp, cam, use_frustum_bias, is_duel)
		scored.append({"uid": s, "pos": wp, "yaw": rf[o + 3], "anim_pack": rf[o + 7], "dist": dist, "rank_dist": rdist, "want_tier": wt})

	var eff_max_0 := mini(lod0_max_rigs, 6) if int(mega_sim.count) >= 4000 else lod0_max_rigs
	var eff_max_1 := mini(lod1_max_rigs, 12) if int(mega_sim.count) >= 4000 else lod1_max_rigs
	var desired := _assign_slots_stable(scored, eff_max_0, eff_max_1, "entry")

	for uid_v in _active_by_unit.keys():
		var uid := int(uid_v)
		var slot: Dictionary = _active_by_unit[uid]
		if not desired.has(uid) or int(desired[uid]["tier"]) != int(slot["tier"]):
			_release_slot(slot)
			_active_by_unit.erase(uid)
			_unit_dwell.erase(uid)
			if not desired.has(uid):
				_unit_tier.erase(uid)
				_demote_cooldown[uid] = min_dwell_sec

	var gw := get_node_or_null("/root/GameWorld")
	last_lod0_active = 0
	last_lod1_active = 0

	for uid_v in desired.keys():
		var uid := int(uid_v)
		var tier := int(desired[uid]["tier"])
		var entry: Dictionary = desired[uid]["entry"]
		var ver: int = appearance_store.appearance_version[uid]
		var ckey := _cache_key(uid, ver, tier)
		var slot: Dictionary = _active_by_unit.get(uid, {})
		var already_bound := (not slot.is_empty()) and int(slot["applied_version"]) == ver and not _dirty_units.has(uid)
		var bake: Variant = null
		if not already_bound:
			bake = _cache_get(ckey)
			if bake == null:
				if last_frame_bakes >= bakes_per_frame:
					last_pending_bakes += 1
					continue
				bake = CharacterAssembler.bake_character(
					appearance_store.dna_seed[uid],
					appearance_store.preset_id[uid],
					appearance_store.outfit_slots[uid],
					appearance_store.get_colors(uid),
					tier
				)
				_cache_put(ckey, bake as Dictionary)
				last_frame_bakes += 1
				total_bakes += 1
			if slot.is_empty():
				slot = _claim_free_slot(tier)
				if slot.is_empty():
					continue
				slot["unit_id"] = uid
				slot["applied_version"] = -1
				_active_by_unit[uid] = slot
			CharacterAssembler.apply_bake_to_rig(bake as Dictionary,
					slot["skeleton"] as Skeleton3D,
					slot["body_mi"] as MeshInstance3D,
					slot["soft_root"] as Node3D,
					slot["rigid_sockets"] as Dictionary)
			slot["applied_version"] = ver
			slot["cloth_mat"] = (bake as Dictionary).get("cloth_material", null)
			slot["body_mat"] = (bake as Dictionary).get("body_material", null)
			slot["expr_indices"] = (bake as Dictionary).get("expr_indices", [])
			_dirty_units.erase(uid)

		var anim_pack := maxf(float(entry["anim_pack"]), 0.0)
		var st_id := clampi(int(floorf(anim_pack)), 0, 11)
		var phase := fposmod(anim_pack, 1.0)
		var basis := Basis(Vector3.UP, float(entry["yaw"]))
		_update_rig_pose(slot, entry["pos"] as Vector3, basis, st_id, phase, null, gw, delta)
		_unit_tier[uid] = tier
		_unit_dwell[uid] = float(_unit_dwell.get(uid, 0.0)) + maxf(delta, 0.0)
		out.append(uid)
		if tier == 0:
			last_lod0_active += 1
		else:
			last_lod1_active += 1

	return out


# ---------------------------------------------------------------------------
# Hysteresis, Slot Claiming & Zero-Pop Animation Sync
# ---------------------------------------------------------------------------

func _tick_cooldowns(delta: float) -> void:
	if _demote_cooldown.is_empty():
		return
	var dt := maxf(delta, 0.0)
	for uid_v in _demote_cooldown.keys():
		var rem := float(_demote_cooldown[uid_v]) - dt
		if rem <= 0.0:
			_demote_cooldown.erase(uid_v)
		else:
			_demote_cooldown[uid_v] = rem


# Smooth ranking distance (in meters) for challenger ordering & eviction comparison.
# Uses smooth camera-forward cosine (never a sharp screen-edge frustum cliff!) so
# units grazing the viewport border never flicker.
func _candidate_rank_dist(uid: int, dist: float, wp: Vector3,
		cam: Camera3D, use_frustum_bias: bool, is_dueling: bool) -> float:
	var r := dist
	if is_dueling:
		r *= 0.72
	if use_frustum_bias and cam != null:
		var to_u := (wp + Vector3(0.0, 0.9, 0.0)) - cam.global_position
		var cam_fwd := -cam.global_basis.z
		var fwd_dot := to_u.normalized().dot(cam_fwd) if to_u.length_squared() > 0.01 else 1.0
		if fwd_dot < 0.0:
			r += 14.0
		elif fwd_dot < 0.35:
			r += lerpf(6.0, 0.0, fwd_dot / 0.35)
	if not _active_by_unit.has(uid) and _demote_cooldown.has(uid):
		r += 12.0
	return r


# Monotonic 2-pass incumbent-preserving slot allocator (ZERO musical-chairs flicker!):
#   * Pass 1 (LOD 0): Retains active LOD 0 incumbents still inside `lod0_exit`;
#     fills free LOD 0 slots with closest `want_tier == 0` candidates; only allows
#     a challenger to evict the farthest mature incumbent (dwell >= min_dwell_sec)
#     if the challenger is at least `LOD0_EVICT_MARGIN` (3.5 m) closer!
#   * Pass 2 (LOD 1): Same for active LOD 1 incumbents still inside `lod1_exit`,
#     with `LOD1_EVICT_MARGIN` (5.0 m) eviction margin!
func _assign_slots_stable(scored: Array, cap0: int, cap1: int, payload_key: String) -> Dictionary:
	const LOD0_EVICT_MARGIN := 3.5
	const LOD1_EVICT_MARGIN := 5.0
	var by_uid := {}
	for e in scored:
		by_uid[int(e["uid"])] = e

	# --- Pass 1: LOD 0 ---
	var chosen0: Array = [] # Array of candidate dicts
	var in0 := {}
	for uid_v in _active_by_unit.keys():
		var uid := int(uid_v)
		if int((_active_by_unit[uid] as Dictionary)["tier"]) == 0 and by_uid.has(uid):
			var e: Dictionary = by_uid[uid]
			if int(e["want_tier"]) == 0:
				chosen0.append(e)
				in0[uid] = true
	if chosen0.size() > cap0:
		chosen0.sort_custom(func(a, b): return float(a["rank_dist"]) < float(b["rank_dist"]))
		chosen0.resize(cap0)
		in0.clear()
		for e in chosen0:
			in0[int(e["uid"])] = true

	var chal0: Array = []
	for e in scored:
		var uid := int(e["uid"])
		if int(e["want_tier"]) == 0 and not in0.has(uid):
			chal0.append(e)
	chal0.sort_custom(func(a, b): return float(a["rank_dist"]) < float(b["rank_dist"]))

	var ci0 := 0
	while chosen0.size() < cap0 and ci0 < chal0.size():
		var ce: Dictionary = chal0[ci0]
		chosen0.append(ce)
		in0[int(ce["uid"])] = true
		ci0 += 1

	# Controlled replacement: only evict a mature incumbent if challenger is >= 3.5m closer!
	while ci0 < chal0.size() and chosen0.size() == cap0:
		var ce: Dictionary = chal0[ci0]
		var best_victim := -1
		var worst_dist := -1.0
		for i in chosen0.size():
			var inc: Dictionary = chosen0[i]
			var iuid := int(inc["uid"])
			if float(_unit_dwell.get(iuid, 0.0)) < min_dwell_sec:
				continue
			var idist := float(inc["rank_dist"])
			if idist > worst_dist:
				worst_dist = idist
				best_victim = i
		if best_victim >= 0 and float(ce["rank_dist"]) + LOD0_EVICT_MARGIN < worst_dist:
			var old_uid := int((chosen0[best_victim] as Dictionary)["uid"])
			in0.erase(old_uid)
			chosen0[best_victim] = ce
			in0[int(ce["uid"])] = true
			ci0 += 1
		else:
			break

	# --- Pass 2: LOD 1 ---
	var chosen1: Array = []
	var in1 := {}
	for uid_v in _active_by_unit.keys():
		var uid := int(uid_v)
		if in0.has(uid) or not by_uid.has(uid):
			continue
		# Retain active LOD 1 incumbents (and LOD 0 step-downs still within lod1_exit!)
		var e: Dictionary = by_uid[uid]
		chosen1.append(e)
		in1[uid] = true
	if chosen1.size() > cap1:
		chosen1.sort_custom(func(a, b): return float(a["rank_dist"]) < float(b["rank_dist"]))
		chosen1.resize(cap1)
		in1.clear()
		for e in chosen1:
			in1[int(e["uid"])] = true

	var chal1: Array = []
	for e in scored:
		var uid := int(e["uid"])
		if not in0.has(uid) and not in1.has(uid):
			chal1.append(e)
	chal1.sort_custom(func(a, b): return float(a["rank_dist"]) < float(b["rank_dist"]))

	var ci1 := 0
	while chosen1.size() < cap1 and ci1 < chal1.size():
		var ce: Dictionary = chal1[ci1]
		chosen1.append(ce)
		in1[int(ce["uid"])] = true
		ci1 += 1

	while ci1 < chal1.size() and chosen1.size() == cap1:
		var ce: Dictionary = chal1[ci1]
		var best_victim := -1
		var worst_dist := -1.0
		for i in chosen1.size():
			var inc: Dictionary = chosen1[i]
			var iuid := int(inc["uid"])
			if float(_unit_dwell.get(iuid, 0.0)) < min_dwell_sec:
				continue
			var idist := float(inc["rank_dist"])
			if idist > worst_dist:
				worst_dist = idist
				best_victim = i
		if best_victim >= 0 and float(ce["rank_dist"]) + LOD1_EVICT_MARGIN < worst_dist:
			var old_uid := int((chosen1[best_victim] as Dictionary)["uid"])
			in1.erase(old_uid)
			chosen1[best_victim] = ce
			in1[int(ce["uid"])] = true
			ci1 += 1
		else:
			break

	var desired := {}
	for e in chosen0:
		var uid := int(e["uid"])
		desired[uid] = {"tier": 0, payload_key: e["unit"] if payload_key == "unit" else e}
	for e in chosen1:
		var uid := int(e["uid"])
		desired[uid] = {"tier": 1, payload_key: e["unit"] if payload_key == "unit" else e}
	return desired


# Purely distance-based tier resolver with hysteresis margins:
#   LOD 0: enter <= 18 m, exit > 20 m (±2 m)
#   LOD 1: enter <= 45 m, exit > 48 m (±3 m)
# Returns 0, 1, or -1 (stay in LOD 2/3).
func _evaluate_tier_with_hysteresis(uid: int, dist2: float, is_dueling: bool) -> int:
	var prev := int(_unit_tier.get(uid, -1))
	var d0_enter := lod0_dist * lod0_dist
	var d0_exit := (lod0_dist + lod0_hysteresis) * (lod0_dist + lod0_hysteresis)
	var d1_enter := lod1_dist * lod1_dist
	var d1_exit := (lod1_dist + lod1_hysteresis) * (lod1_dist + lod1_hysteresis)

	# Duelists within LOD 1 distance get an expanded LOD 0 window so duels stay hero-quality.
	if is_dueling and dist2 <= d1_enter:
		return 0

	if prev == 0:
		if dist2 <= d0_exit:
			return 0
		if dist2 <= d1_exit:
			return 1
		return -1
	if prev == 1:
		if dist2 <= d0_enter:
			return 0
		if dist2 <= d1_exit:
			return 1
		return -1
	# Currently LOD 2/3: must cross enter threshold to promote.
	if dist2 <= d0_enter:
		return 0
	if dist2 <= d1_enter:
		return 1
	return -1


func _claim_free_slot(tier: int) -> Dictionary:
	var pool: Array = _lod0_pool if tier == 0 else _lod1_pool
	for s in pool:
		if int((s as Dictionary)["unit_id"]) < 0:
			return s as Dictionary
	return {}


func _update_rig_pose(slot: Dictionary, world_pos: Vector3, world_basis: Basis,
		anim_state: int, anim_phase: float, look_world_pos: Variant, gw, _delta: float) -> void:
	var root := slot["root"] as Node3D
	if not root.visible:
		root.visible = true
		root.process_mode = Node.PROCESS_MODE_INHERIT
		if int(slot["tier"]) == 0:
			SkeletonModifierAdapter.set_modifiers_active(slot["mod_handles"] as Dictionary, true)
	root.global_position = world_pos
	root.global_basis = world_basis

	# Zero-pop animation phase synchronization with GPU Bone-Matrix Texture!
	var ap := slot["anim_player"] as AnimationPlayer
	var st := AnimationRegistry.get_state(anim_state)
	var anim_name := str(st.get("name", "idle"))
	if ap != null and ap.has_animation(StringName(anim_name)):
		var anim := ap.get_animation(StringName(anim_name))
		if anim != null:
			if int(slot["current_state"]) != anim_state or ap.current_animation != anim_name:
				ap.play(StringName(anim_name))
				slot["current_state"] = anim_state
			var seek_t := clampf(anim_phase, 0.0, 0.999) * maxf(anim.length, 0.01)
			ap.seek(seek_t, true)

	# LOD 0 extras: SkeletonModifier3D IK/LookAt updates + facial morphs + joint-angle wrinkles
	if int(slot["tier"]) == 0:
		SkeletonModifierAdapter.update_targets(slot["mod_handles"] as Dictionary,
				root, look_world_pos, gw)
		_update_lod0_facial_and_wrinkles(slot, anim_state, anim_phase)


func _update_lod0_facial_and_wrinkles(slot: Dictionary, anim_state: int, anim_phase: float) -> void:
	var bmi := slot["body_mi"] as MeshInstance3D
	if bmi != null and bmi.mesh != null and bmi.mesh.get_blend_shape_count() >= 3:
		var combat_intense := 1.0 if anim_state in [3, 4, 8, 9] else 0.0
		var shout := sin(anim_phase * PI) * combat_intense
		var ex: Array = slot.get("expr_indices", [])
		var i0 := int(ex[0]) if ex.size() >= 3 else 0
		var i1 := int(ex[1]) if ex.size() >= 3 else 1
		var i2 := int(ex[2]) if ex.size() >= 3 else 2
		bmi.set_blend_shape_value(i0, 0.55 * combat_intense) # brow_furrow
		bmi.set_blend_shape_value(i1, 0.75 * shout)          # jaw_shout
		bmi.set_blend_shape_value(i2, 0.35 * combat_intense) # eye_squint
	var skel := slot["skeleton"] as Skeleton3D
	var flex := 0.0
	if skel != null:
		var sp_idx := GNMPlaceholderFactory.bone_index("spine_02")
		if sp_idx >= 0 and sp_idx < skel.get_bone_count():
			flex = clampf(skel.get_bone_pose_rotation(sp_idx).get_angle() * 1.4, 0.0, 1.0)
	var cmat := slot.get("cloth_mat", null) as ShaderMaterial
	if cmat != null:
		cmat.set_shader_parameter("u_wrinkle_strength", flex)
	var bmat := slot.get("body_mat", null) as ShaderMaterial
	if bmat != null:
		bmat.set_shader_parameter("u_wrinkle_strength", flex * 0.65)


static func _look_target_for_unit(u) -> Variant:
	if u == null or not is_instance_valid(u):
		return null
	var foe = u.duel_partner if u.duel_partner != null else (u.attack_target if u.attack_target != null else u.cached_enemy)
	if foe != null and is_instance_valid(foe) and not foe.dead:
		return (foe as Node3D).global_position + Vector3(0.0, 1.6, 0.0)
	return null


func active_lod0_count() -> int:
	return last_lod0_active


func active_lod1_count() -> int:
	return last_lod1_active


func get_rig_for_unit(unit_id: int) -> Dictionary:
	return _active_by_unit.get(unit_id, {}) as Dictionary
