extends RefCounted

# ---------------------------------------------------------------------------
# Linked-cell spatial hash grid ("sim grid") — the same trick molecular
# dynamics codes use to escape the O(n^2) all-pairs force evaluation:
#
#   * INTERACTIONS HAVE A CUT-OFF RADIUS. Unit queries (who is in melee
#     range, who am I crowding?) only care about nearby units, exactly like
#     interatomic potentials that vanish beyond a cutoff.
#   * LINKED CELLS (Verlet's cell-list method): the map is divided into
#     fixed-size cells; each unit lives in one bucket. A query scans only
#     the buckets overlapping the query radius, so cost scales with local
#     density instead of total population.
#   * MD "SKIN": positions cached in the grid stay valid for a short while
#     (units move less than the skin between rebuilds), so the grid can be
#     rebuilt on an interval instead of every frame.
#
# Positions/teams are stored in parallel arrays indexed by the unit's STABLE
# `sim_index` (assigned by BattleManager at spawn and never reused), so a
# worker thread computing results for index i always refers to the same unit
# on the main thread — "parallel compute, serial apply".
# ---------------------------------------------------------------------------

const CELL_SIZE := 8.0            # metres per grid cell
const SKIN := 2.0                 # how far units may drift between rebuilds before a query can go stale
const GRID_REBUILD_INTERVAL := 0.15 # seconds between linked-cell rebuilds (MD "skin" cadence)

var count := 0
var pos := PackedVector3Array()   # [cell-slot] position at build time
var team := PackedInt32Array()    # [cell-slot] team id
var ids := PackedInt32Array()     # [cell-slot] global sim_index of the unit
var is_bldg := PackedByteArray()  # [cell-slot] 1 if static building

# Flat counting-sort cell grid (Phase 22): zero Dictionary<Vector2i, Array>
# heap allocations per rebuild, cache-friendly O(N) build and O(k) queries.
var _gx0 := 0
var _gz0 := 0
var _gw := 1
var _gh := 1
var _cell_start := PackedInt32Array()
var _cell_count := PackedInt32Array()
var _sorted_slots := PackedInt32Array()
var _slot_cell := PackedInt32Array()
var _team_slots := {}             # team -> PackedInt32Array of non-building slots


func build(p_pos: PackedVector3Array, p_team: PackedInt32Array,
		p_ids: PackedInt32Array, p_bldg: PackedByteArray = PackedByteArray()) -> void:
	pos = p_pos
	team = p_team
	ids = p_ids
	count = p_pos.size()
	if p_bldg.size() == count:
		is_bldg = p_bldg
	else:
		is_bldg = PackedByteArray()
		is_bldg.resize(count)
		is_bldg.fill(0)
	_team_slots.clear()
	if count == 0:
		_gw = 1
		_gh = 1
		_cell_start.resize(1); _cell_start[0] = 0
		_cell_count.resize(1); _cell_count[0] = 0
		_sorted_slots.resize(0)
		return

	var inv_cell := 1.0 / CELL_SIZE
	var min_cx := int(floori(pos[0].x * inv_cell))
	var max_cx := min_cx
	var min_cz := int(floori(pos[0].z * inv_cell))
	var max_cz := min_cz
	for i in range(1, count):
		var cx := int(floori(pos[i].x * inv_cell))
		var cz := int(floori(pos[i].z * inv_cell))
		if cx < min_cx: min_cx = cx
		elif cx > max_cx: max_cx = cx
		if cz < min_cz: min_cz = cz
		elif cz > max_cz: max_cz = cz

	_gx0 = min_cx
	_gz0 = min_cz
	_gw = maxi(max_cx - min_cx + 1, 1)
	_gh = maxi(max_cz - min_cz + 1, 1)
	var total_cells := _gw * _gh
	_cell_count.resize(total_cells)
	_cell_count.fill(0)
	_slot_cell.resize(count)

	var tmp_teams := {}
	for i in count:
		var cx := int(floori(pos[i].x * inv_cell)) - _gx0
		var cz := int(floori(pos[i].z * inv_cell)) - _gz0
		var c := cz * _gw + cx
		_slot_cell[i] = c
		_cell_count[c] += 1
		if is_bldg[i] == 0:
			var t := team[i]
			if not tmp_teams.has(t):
				tmp_teams[t] = []
			(tmp_teams[t] as Array).append(i)

	_cell_start.resize(total_cells)
	var acc := 0
	for c in total_cells:
		_cell_start[c] = acc
		acc += _cell_count[c]

	var write_ptr := _cell_start.duplicate()
	_sorted_slots.resize(count)
	for i in count:
		var c := _slot_cell[i]
		var dst := write_ptr[c]
		_sorted_slots[dst] = i
		write_ptr[c] = dst + 1

	for t in tmp_teams:
		_team_slots[t] = PackedInt32Array(tmp_teams[t])


static func _cell_key(x: float, z: float) -> Vector2i:
	return Vector2i(int(floori(x / CELL_SIZE)), int(floori(z / CELL_SIZE)))


func _key_at(p: Vector3) -> Vector2i:
	return _cell_key(p.x, p.z)


# Sim-indices of every unit within `radius` of point p.
func nearby(p: Vector3, radius: float) -> Array:
	var out: Array = []
	if count == 0:
		return out
	var inv_cell := 1.0 / CELL_SIZE
	var cr := int(ceilf(radius / CELL_SIZE))
	var cx0 := int(floori(p.x * inv_cell)) - _gx0
	var cz0 := int(floori(p.z * inv_cell)) - _gz0
	var x_lo := maxi(cx0 - cr, 0)
	var x_hi := mini(cx0 + cr, _gw - 1)
	var z_lo := maxi(cz0 - cr, 0)
	var z_hi := mini(cz0 + cr, _gh - 1)
	var r2 := radius * radius
	for cz in range(z_lo, z_hi + 1):
		var row := cz * _gw
		for cx in range(x_lo, x_hi + 1):
			var c := row + cx
			var st := _cell_start[c]
			var en := st + _cell_count[c]
			for k in range(st, en):
				var i := _sorted_slots[k]
				var dx := pos[i].x - p.x
				var dz := pos[i].z - p.z
				if dx * dx + dz * dz <= r2:
					out.append(ids[i])
	return out


# Sim-index of the nearest non-building enemy within max_range, or -1.
func nearest_enemy(from: Vector3, my_team: int, max_range: float) -> int:
	if count == 0:
		return -1
	var best := -1
	var best_d2 := max_range * max_range
	var inv_cell := 1.0 / CELL_SIZE
	var cr := mini(int(ceilf(max_range / CELL_SIZE)), 7)
	var cx0 := int(floori(from.x * inv_cell)) - _gx0
	var cz0 := int(floori(from.z * inv_cell)) - _gz0
	for ring in range(0, cr + 1):
		if ring == 0:
			if cx0 >= 0 and cx0 < _gw and cz0 >= 0 and cz0 < _gh:
				var c := cz0 * _gw + cx0
				var st := _cell_start[c]
				var en := st + _cell_count[c]
				for k in range(st, en):
					var i := _sorted_slots[k]
					if team[i] == my_team or is_bldg[i] != 0:
						continue
					var d := pos[i] - from
					var d2 := d.length_squared()
					if d2 < best_d2:
						best_d2 = d2
						best = ids[i]
		else:
			for dx in range(-ring, ring + 1):
				var cx: int = cx0 + dx
				if cx < 0 or cx >= _gw:
					continue
				for dz_v in [-ring, ring]:
					var cz: int = cz0 + int(dz_v)
					if cz < 0 or cz >= _gh:
						continue
					var c: int = cz * _gw + cx
					var st := _cell_start[c]
					var en := st + _cell_count[c]
					for k in range(st, en):
						var i := _sorted_slots[k]
						if team[i] == my_team or is_bldg[i] != 0:
							continue
						var d := pos[i] - from
						var d2 := d.length_squared()
						if d2 < best_d2:
							best_d2 = d2
							best = ids[i]
			for dz in range(-ring + 1, ring):
				var cz: int = cz0 + dz
				if cz < 0 or cz >= _gh:
					continue
				for dx_v in [-ring, ring]:
					var cx: int = cx0 + int(dx_v)
					if cx < 0 or cx >= _gw:
						continue
					var c: int = cz * _gw + cx
					var st := _cell_start[c]
					var en := st + _cell_count[c]
					for k in range(st, en):
						var i := _sorted_slots[k]
						if team[i] == my_team or is_bldg[i] != 0:
							continue
						var d := pos[i] - from
						var d2 := d.length_squared()
						if d2 < best_d2:
							best_d2 = d2
							best = ids[i]
		if best >= 0:
			var inner_r := float(ring) * CELL_SIZE
			if best_d2 <= inner_r * inner_r:
				return best

	if best >= 0 or max_range <= float(cr) * CELL_SIZE:
		return best

	# Long-range (>56m) macro search: O(1) strided sample across opposing teams.
	for t in _team_slots:
		if int(t) == my_team:
			continue
		var slots: PackedInt32Array = _team_slots[t]
		var sz := slots.size()
		if sz == 0:
			continue
		var stride := maxi(sz / 32, 1)
		var k := 0
		while k < sz:
			var i := slots[k]
			var d := pos[i] - from
			var d2 := d.length_squared()
			if d2 < best_d2:
				best_d2 = d2
				best = ids[i]
			k += stride
	return best


# ---------------------------------------------------------------------------
# Parallel passes (static so WorkerThreadPool tasks can call them).
#
# Workers only READ the grid and write to disjoint index ranges of `out`
# ("parallel compute, serial apply"); results are applied on the main thread.
# ---------------------------------------------------------------------------

static func nearest_scan_chunk(grid, out: PackedInt32Array, p_pos: PackedVector3Array,
		p_team: PackedInt32Array, ranges: PackedFloat32Array,
		lo: int, hi: int, flag) -> void:
	for i in range(lo, hi):
		out[i] = grid.nearest_enemy(p_pos[i], p_team[i], ranges[i])
	flag.done = true