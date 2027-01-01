class_name SimScheduler
extends RefCounted

# ---------------------------------------------------------------------------
# Simulation maintenance kernel (extracted from BattleManager in Phase 14.1):
#   * Stable `sim_index -> Unit` registry (`_units_by_id`) immune to array
#     compaction when dead units are freed.
#   * Linked-cell spatial hash grid (`scripts/sim_grid.gd`) rebuilt on an
#     MD "skin" cadence (`grid_rebuild_interval`) for local O(k) separation
#     and nearest-enemy queries.
#   * Parallel target-scan passes on WorkerThreadPool ("parallel compute,
#     serial apply") for large battles (`>= par_min_units` units), excluding
#     static buildings from auto-targeting.
# ---------------------------------------------------------------------------

const SimGrid := preload("res://scripts/sim_grid.gd")
const VerletNeighbors := preload("res://scripts/verlet_neighbors.gd")
const RVO2Solver := preload("res://scripts/rvo2_solver.gd")
const RoadNavGraph := preload("res://scripts/road_nav_graph.gd")

var grid_rebuild_interval := 0.15
var par_interval := 0.5
var par_min_units := 40
var traffic_update_interval := 0.6

var sim_grid = null # SimGrid instance
var verlet := VerletNeighbors.new()
var road_graph := RoadNavGraph.new()
var _units_by_id := {} # stable sim_index -> Unit
var _next_sim_index := 0
var _grid_timer := 0.0
var _traffic_timer := 0.0
var _verlet_frame_skip := 0

var _par_running := false
var _par_flags: Array = [] # SimFlag refs, one per worker chunk
var _par_out := PackedInt32Array()
var _par_src: Array = [] # direct Unit refs matching _par_out slots
var _par_slot_of := {} # sim_index -> slot index in _par_out
var _par_timer := 0.0
var par_applies := 0


func register_unit(u) -> int:
	var id := _next_sim_index
	_next_sim_index += 1
	u.sim_index = id
	_units_by_id[id] = u
	return id


func unit_by_sim_index(id: int):
	var u = _units_by_id.get(id, null)
	if u != null and is_instance_valid(u):
		return u
	return null


func prune() -> void:
	for sid_key in _units_by_id.keys():
		if not is_instance_valid(_units_by_id[sid_key]):
			_units_by_id.erase(sid_key)


func maintain(delta: float, all_units: Array, battle_over: bool) -> void:
	if battle_over:
		return
	# GROMACS-style Verlet neighbor list: on large battles (>=250 units) the
	# 4 m Verlet skin safely covers several frames, so syncing every 3rd frame
	# avoids 2,000-unit per-frame GDScript array passes with zero missed pairs.
	var n := all_units.size()
	if n < 250 or (_verlet_frame_skip % 3) == 0:
		verlet.sync(all_units)
	_verlet_frame_skip += 1
	_traffic_timer -= delta
	if _traffic_timer <= 0.0:
		_traffic_timer = traffic_update_interval
		road_graph.update_traffic(all_units)
	_grid_timer -= delta
	if _grid_timer <= 0.0 or sim_grid == null:
		_grid_timer = grid_rebuild_interval
		rebuild_grid(all_units)
	if n < par_min_units:
		return
	if _par_running:
		var all_done := true
		for f in _par_flags:
			all_done = all_done and f.done
		if all_done:
			apply_parallel_results()
			_par_running = false
			_par_flags.clear()
			par_applies += 1
	else:
		_par_timer -= delta
		if _par_timer <= 0.0:
			_par_timer = par_interval
			dispatch_parallel_scan(all_units)


func rebuild_grid(all_units: Array, sync_verlet: bool = false) -> void:
	var p := PackedVector3Array()
	var t := PackedInt32Array()
	var ids := PackedInt32Array()
	var bldg := PackedByteArray()
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		p.append(u.global_position)
		t.append(u.team)
		ids.append(u.sim_index)
		bldg.append(1 if u.is_building else 0)
	if sim_grid == null:
		sim_grid = SimGrid.new()
	sim_grid.build(p, t, ids, bldg)
	if sync_verlet:
		verlet.sync(all_units)


func grid_nearby_in_radius(pos: Vector3, radius: float, team_filter: int = -1) -> Array:
	var out: Array = []
	if sim_grid == null or sim_grid.count == 0:
		return out
	for id in sim_grid.nearby(pos, radius):
		var other = unit_by_sim_index(id)
		if other == null or other.dead:
			continue
		if team_filter >= 0 and int(other.team) != team_filter:
			continue
		out.append(other)
	return out


func build_road_graph(gw) -> void:
	road_graph.build_from_world(gw)


func find_nav_path(from_pos: Vector3, to_pos: Vector3) -> PackedVector3Array:
	return road_graph.find_path(from_pos, to_pos)


func rvo2_velocity(u, pref_vel: Vector2, max_speed: float, goal_dist: float = 999.0,
		exclude_sim_id: int = -1, extra_obstacles: Array = []) -> Vector2:
	if u == null or u.sim_index < 0 or verlet.count == 0:
		return pref_vel.limit_length(max_speed)
	var live_pos := Vector2(u.global_position.x, u.global_position.z)
	return RVO2Solver.compute_velocity(verlet, u.sim_index, live_pos, pref_vel,
			max_speed, goal_dist, exclude_sim_id, extra_obstacles)


# Local O(k) nearby living units from Verlet neighbor list (or spatial grid fallback).
func grid_nearby_units(u) -> Array:
	var out: Array = []
	if u == null or u.sim_index < 0:
		return out
	# Fast path: reuse pre-computed Verlet CSR neighbor slice (zero cell-hash lookups).
	if verlet != null and verlet.count > 0:
		var slot: int = verlet.slot_for(u.sim_index)
		if slot >= 0:
			var r := float(u.sep_query_radius())
			var r2 := r * r
			var ux: float = u.global_position.x
			var uz: float = u.global_position.z
			for idx in range(verlet.offsets[slot], verlet.offsets[slot + 1]):
				var j: int = verlet.neighbors[idx]
				var dx: float = verlet.pos_x[j] - ux
				var dz: float = verlet.pos_z[j] - uz
				if dx * dx + dz * dz <= r2:
					var other = unit_by_sim_index(verlet.ids[j])
					if other != null and other != u and not other.dead:
						out.append(other)
			return out
	if sim_grid == null or sim_grid.count == 0:
		return out
	for id in sim_grid.nearby(u.global_position, u.sep_query_radius()):
		if id == u.sim_index:
			continue
		var other = unit_by_sim_index(id)
		if other == null or other == u or other.dead:
			continue
		out.append(other)
	return out


# Local O(k) separation impulse from the grid across ALL armies and buildings.
func grid_separation_impulse(u) -> Vector3:
	var imp := Vector3.ZERO
	for other in grid_nearby_units(u):
		imp += u.separation_push_from(other)
	return imp


# Nearest hostile non-building unit for `u` within `chase_range`.
func scan_nearest_for(u, chase_range: float, all_units: Array):
	if not _par_running:
		var slot: int = _par_slot_of.get(u.sim_index, -1)
		if slot >= 0 and slot < _par_out.size():
			var pid: int = _par_out[slot]
			var t = unit_by_sim_index(pid) if pid >= 0 else null
			if t != null and t != u \
					and not t.dead and _is_hostile(u.team, t.team) and not t.is_building \
					and u.global_position.distance_to(t.global_position) <= chase_range:
				return t
	if sim_grid != null and sim_grid.count > 0 and u.sim_index >= 0:
		var id: int = sim_grid.nearest_enemy(u.global_position, u.team, chase_range)
		if id < 0:
			return null # grid already excluded buildings; avoid O(N) brute-force stall
		var t = unit_by_sim_index(id)
		if t != null and not t.dead and t != u and not t.is_building \
				and _is_hostile(u.team, t.team):
			return t
		return null
	# Grid cold (not built yet): brute-force fallback.
	var best = null
	var best_d := chase_range
	for o in all_units:
		if o == null or not is_instance_valid(o) or o == u or o.dead \
				or not _is_hostile(u.team, o.team) or o.is_building:
			continue
		var d: float = u.global_position.distance_to(o.global_position)
		if d < best_d:
			best_d = d
			best = o
	return best


func dispatch_parallel_scan(all_units: Array) -> void:
	if _par_running:
		return
	_par_src.clear()
	_par_slot_of.clear()
	var p := PackedVector3Array()
	var t := PackedInt32Array()
	var ids := PackedInt32Array()
	var ranges := PackedFloat32Array()
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		_par_src.append(u)
		_par_slot_of[u.sim_index] = p.size()
		p.append(u.global_position)
		t.append(u.team)
		ids.append(u.sim_index)
		ranges.append(float(u.chase_range()))
	var n := p.size()
	if n == 0:
		_par_src.clear()
		_par_slot_of.clear()
		return
	_par_out.resize(n)
	for i in n:
		_par_out[i] = -1
	var snap := SimGrid.new()
	snap.build(p, t, ids)
	var threads := clampi(OS.get_processor_count() - 1, 1, 4)
	_par_flags.clear()
	for c in threads:
		var lo := n * c / threads
		var hi := n * (c + 1) / threads
		if hi <= lo:
			continue
		var flag := SimFlag.new()
		_par_flags.append(flag)
		WorkerThreadPool.add_task(SimGrid.nearest_scan_chunk.bind(
				snap, _par_out, p, t, ranges, lo, hi, flag))
	_par_running = true


func apply_parallel_results() -> void:
	for i in mini(_par_src.size(), _par_out.size()):
		var u = _par_src[i]
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		var id: int = _par_out[i]
		if id < 0:
			continue
		var t = unit_by_sim_index(id)
		if t == null or t == u or t.dead or not _is_hostile(u.team, t.team) or t.is_building:
			continue
		u.set_cached_target(t)
		u._tgt_timer = 0.5 + randf() * 0.2


static func _is_hostile(team_a: int, team_b: int) -> bool:
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		var loader = (ml as SceneTree).root.get_node_or_null("ModLoader")
		if loader != null and loader.has_method("are_hostile"):
			return bool(loader.are_hostile(team_a, team_b))
	return team_a != team_b


class SimFlag extends RefCounted:
	var done := false
