class_name RoadNavGraph
extends RefCounted

# ---------------------------------------------------------------------------
# Coarse Road & Terrain Navigation Graph with Traffic Awareness (Phase 19).
#
# Provides macro-level pathfinding for long marches:
#   * Samples a coarse navigation grid across the battlefield plus dedicated
#     road polyline nodes (roads, bridges/crossings) from GameWorld.
#   * Base edge cost = distance / terrain_speed_mult, so armies naturally
#     prefer fast roads and bridges over slow rivers and dense forests.
#   * Live Traffic Awareness: `update_traffic(all_units)` bins unit density
#     onto graph nodes so A* routes around heavily congested chokepoints.
#   * Feeds smoothed macro waypoints into each unit's RVO2 local avoidance.
# ---------------------------------------------------------------------------

const MIN_PATH_DIST := 20.0 # short orders steer directly via RVO2
const CONGESTION_WEIGHT := 0.35 # cost penalty per unit crowding a coarse node

var nodes: PackedVector2Array = PackedVector2Array()
var node_is_road: PackedByteArray = PackedByteArray()
var node_traffic: PackedFloat32Array = PackedFloat32Array()
var adj: Array = [] # node_idx -> Array of {to: int, base_cost: float}
var _spacing := 16.0
var _map_half := 80.0
var _grid_cols := 0
var _grid_bound := 76.0
var _built := false


func build_from_world(gw) -> void:
	nodes = PackedVector2Array()
	node_is_road = PackedByteArray()
	node_traffic = PackedFloat32Array()
	adj.clear()
	_built = false
	if gw == null:
		return

	_map_half = float(gw.map_half)
	# Keep node count around ~120-260 regardless of map scale so A* stays <0.5ms.
	_spacing = clampf(_map_half / 5.0, 12.0, 48.0)

	var bound := _map_half - 4.0
	var cols := maxi(int(floorf((bound * 2.0) / _spacing)) + 1, 3)
	_grid_cols = cols
	_grid_bound = bound
	var grid_ids: Array = []
	grid_ids.resize(cols * cols)

	# 1. Coarse terrain grid nodes.
	for gx in cols:
		for gz in cols:
			var x := lerpf(-bound, bound, float(gx) / float(cols - 1))
			var z := lerpf(-bound, bound, float(gz) / float(cols - 1))
			var is_rd := str(gw.cell_type_at(x, z)) == "road"
			var nid := _add_node(Vector2(x, z), is_rd)
			grid_ids[gx * cols + gz] = nid

	# Connect 8-neighborhood coarse grid edges.
	for gx in cols:
		for gz in cols:
			var a: int = grid_ids[gx * cols + gz]
			for dx in range(-1, 2):
				for dz in range(-1, 2):
					if dx == 0 and dz == 0:
						continue
					var nx := gx + dx
					var nz := gz + dz
					if nx < 0 or nx >= cols or nz < 0 or nz >= cols:
						continue
					var b: int = grid_ids[nx * cols + nz]
					if b > a:
						_add_edge(a, b, gw)

	# 2. Explicit road polyline nodes (high-speed arterial corridors & bridges).
	var road_polys: Array = gw._roads_poly if "_roads_poly" in gw else []
	for rp in road_polys:
		if not (rp is Dictionary):
			continue
		var pts: Array = rp.get("points", [])
		var prev_nid := -1
		for i in pts.size():
			var p: Vector2 = pts[i]
			p.x = clampf(p.x, -bound, bound)
			p.y = clampf(p.y, -bound, bound)
			if i > 0:
				# Subdivide long road segments so units can enter/exit anywhere.
				var prev_p: Vector2 = pts[i - 1]
				prev_p.x = clampf(prev_p.x, -bound, bound)
				prev_p.y = clampf(prev_p.y, -bound, bound)
				var seg_len := prev_p.distance_to(p)
				var subs := maxi(int(ceilf(seg_len / (_spacing * 0.8))), 1)
				for s in range(1, subs + 1):
					var sp := prev_p.lerp(p, float(s) / float(subs))
					var nid := _add_node(sp, true)
					if prev_nid >= 0:
						_add_edge(prev_nid, nid, gw, true)
					_connect_to_nearest_grid(nid, gw)
					prev_nid = nid
			else:
				var nid := _add_node(p, true)
				_connect_to_nearest_grid(nid, gw)
				prev_nid = nid

	# Legacy centered road band (`_road`) if present.
	var legacy_road: Dictionary = gw._road if "_road" in gw else {}
	if float(legacy_road.get("half_width", 0.0)) > 0.0:
		var prev_nid := -1
		var steps := maxi(int(ceilf((bound * 2.0) / (_spacing * 0.8))), 4)
		for s in range(steps + 1):
			var x := lerpf(-bound, bound, float(s) / float(steps))
			var nid := _add_node(Vector2(x, 0.0), true)
			if prev_nid >= 0:
				_add_edge(prev_nid, nid, gw, true)
			_connect_to_nearest_grid(nid, gw)
			prev_nid = nid

	node_traffic.resize(nodes.size())
	node_traffic.fill(0.0)
	_built = nodes.size() > 0


func _add_node(p: Vector2, is_road: bool) -> int:
	var idx := nodes.size()
	nodes.append(p)
	node_is_road.append(1 if is_road else 0)
	adj.append([])
	return idx


func _add_edge(a: int, b: int, gw, force_road: bool = false) -> void:
	var pa := nodes[a]
	var pb := nodes[b]
	var dist := pa.distance_to(pb)
	if dist < 0.01:
		return
	var avg_speed := 1.0
	if force_road:
		var rd_info: Dictionary = gw.terrain_types.get("road", {})
		avg_speed = maxf(float(rd_info.get("speed_mult", 1.4)), 0.1)
	else:
		# Sample 3 points along the edge so rivers & forests carry accurate cost.
		var s0 := float(gw.speed_mult_at(Vector3(pa.x, 0.0, pa.y)))
		var mid := (pa + pb) * 0.5
		var s1 := float(gw.speed_mult_at(Vector3(mid.x, 0.0, mid.y)))
		var s2 := float(gw.speed_mult_at(Vector3(pb.x, 0.0, pb.y)))
		avg_speed = maxf((s0 + s1 * 2.0 + s2) * 0.25, 0.1)
	var cost := dist / avg_speed
	(adj[a] as Array).append({"to": b, "base_cost": cost})
	(adj[b] as Array).append({"to": a, "base_cost": cost})


func _connect_to_nearest_grid(road_nid: int, gw) -> void:
	var p := nodes[road_nid]
	var connect_r := _spacing * 1.15
	var connect_r2 := connect_r * connect_r
	var best_idx := -1
	var best_d2 := INF
	for i in road_nid:
		if node_is_road[i] != 0:
			continue
		var d2 := nodes[i].distance_squared_to(p)
		if d2 < best_d2:
			best_d2 = d2
			best_idx = i
		if d2 <= connect_r2:
			_add_edge(road_nid, i, gw)
	if best_idx >= 0 and best_d2 > connect_r2:
		_add_edge(road_nid, best_idx, gw)


# Update live per-node traffic congestion from all living units in O(N) using
# direct grid indexing (instead of O(N * M) linear scan over all graph nodes).
func update_traffic(all_units: Array) -> void:
	if not _built or nodes.is_empty() or _grid_cols < 2:
		return
	var n := nodes.size()
	for i in n:
		node_traffic[i] *= 0.35 # smooth exponential decay
	var inv_span := float(_grid_cols - 1) / maxf(_grid_bound * 2.0, 1.0)
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		var gx := clampi(int(roundf((u.global_position.x + _grid_bound) * inv_span)), 0, _grid_cols - 1)
		var gz := clampi(int(roundf((u.global_position.z + _grid_bound) * inv_span)), 0, _grid_cols - 1)
		var nid := gx * _grid_cols + gz
		if nid >= 0 and nid < n:
			node_traffic[nid] += 3.0 if u.is_building else 1.0


func set_node_traffic(nid: int, value: float) -> void:
	if nid >= 0 and nid < node_traffic.size():
		node_traffic[nid] = maxf(value, 0.0)


func nearest_node(p: Vector2) -> int:
	var best := -1
	var best_d2 := INF
	for i in nodes.size():
		var d2 := nodes[i].distance_squared_to(p)
		if d2 < best_d2:
			best_d2 = d2
			best = i
	return best


# Traffic-aware A* pathfinder from `from_pos` to `to_pos` (returns world XZ
# waypoints as PackedVector3Array, ending at `to_pos`).
func find_path(from_pos: Vector3, to_pos: Vector3) -> PackedVector3Array:
	var out := PackedVector3Array()
	var a2 := Vector2(from_pos.x, from_pos.z)
	var b2 := Vector2(to_pos.x, to_pos.z)
	if not _built or a2.distance_to(b2) < MIN_PATH_DIST:
		out.append(to_pos)
		return out

	var start := nearest_node(a2)
	var goal := nearest_node(b2)
	if start < 0 or goal < 0 or start == goal:
		out.append(to_pos)
		return out

	var n := nodes.size()
	var g_score := PackedFloat32Array()
	g_score.resize(n)
	g_score.fill(INF)
	var f_score := PackedFloat32Array()
	f_score.resize(n)
	f_score.fill(INF)
	var came_from := PackedInt32Array()
	came_from.resize(n)
	came_from.fill(-1)
	var closed := PackedByteArray()
	closed.resize(n)
	closed.fill(0)

	# Admissible heuristic: straight-line distance divided by max road speed (1.5).
	g_score[start] = 0.0
	f_score[start] = nodes[start].distance_to(nodes[goal]) / 1.5
	var open: Array[int] = [start]

	while not open.is_empty():
		var best_pos := 0
		var cur: int = open[0]
		var best_f := f_score[cur]
		for k in range(1, open.size()):
			var cand: int = open[k]
			if f_score[cand] < best_f:
				best_f = f_score[cand]
				cur = cand
				best_pos = k
		open.remove_at(best_pos)
		if cur == goal:
			break
		if closed[cur] != 0:
			continue
		closed[cur] = 1

		var edges: Array = adj[cur]
		for e in edges:
			var nxt: int = int(e["to"])
			if closed[nxt] != 0:
				continue
			var traffic_mult := 1.0 + CONGESTION_WEIGHT * node_traffic[nxt]
			var tent_g := g_score[cur] + float(e["base_cost"]) * traffic_mult
			if tent_g < g_score[nxt]:
				came_from[nxt] = cur
				g_score[nxt] = tent_g
				f_score[nxt] = tent_g + nodes[nxt].distance_to(nodes[goal]) / 1.5
				if not open.has(nxt):
					open.append(nxt)

	if came_from[goal] == -1:
		out.append(to_pos)
		return out

	# Reconstruct waypoints (skipping start node if we're already close to it).
	var rev: Array[Vector2] = []
	var cur_n := goal
	while cur_n != -1:
		rev.append(nodes[cur_n])
		if cur_n == start:
			break
		cur_n = came_from[cur_n]
	rev.reverse()

	for i in rev.size():
		if i == 0 and rev.size() > 1 and a2.distance_to(rev[0]) < _spacing * 0.75:
			continue
		if i == rev.size() - 1 and b2.distance_to(rev[i]) < _spacing * 0.75:
			continue
		out.append(Vector3(rev[i].x, 0.0, rev[i].y))
	out.append(to_pos)
	return out
