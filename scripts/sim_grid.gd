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
var _cells := {}                  # Vector2i cell -> Array[int] cell-slots


func build(p_pos: PackedVector3Array, p_team: PackedInt32Array, p_ids: PackedInt32Array) -> void:
	pos = p_pos
	team = p_team
	ids = p_ids
	count = p_pos.size()
	_cells.clear()
	for i in count:
		var k := _cell_key(pos[i].x, pos[i].z)
		if not _cells.has(k):
			_cells[k] = []
		_cells[k].append(i)


static func _cell_key(x: float, z: float) -> Vector2i:
	return Vector2i(int(floori(x / CELL_SIZE)), int(floori(z / CELL_SIZE)))


func _key_at(p: Vector3) -> Vector2i:
	return _cell_key(p.x, p.z)


# Sim-indices of every unit within `radius` of point p. Returns a fresh Array
# (neighbour sets are tiny thanks to the cutoff), caller may mutate it.
func nearby(p: Vector3, radius: float) -> Array:
	var out: Array = []
	var cr := int(ceilf(radius / CELL_SIZE))
	var c := _key_at(p) # Vector2i; .y is the z axis
	var r2 := radius * radius
	for dx in range(-cr, cr + 1):
		for dz in range(-cr, cr + 1):
			var bucket: Array = _cells.get(Vector2i(c.x + dx, c.y + dz), [])
			for i in bucket:
				var d := pos[i] - p
				d.y = 0.0
				if d.length_squared() <= r2:
					out.append(ids[i])
	return out


# Sim-index of the nearest enemy within max_range, or -1.
func nearest_enemy(from: Vector3, my_team: int, max_range: float) -> int:
	var best := -1
	var best_d2 := max_range * max_range
	var cr := int(ceilf(max_range / CELL_SIZE))
	var c := _key_at(from) # Vector2i; .y is the z axis
	for dx in range(-cr, cr + 1):
		for dz in range(-cr, cr + 1):
			var bucket: Array = _cells.get(Vector2i(c.x + dx, c.y + dz), [])
			for i in bucket:
				if team[i] == my_team:
					continue
				var d := pos[i] - from
				var d2 := d.length_squared()
				if d2 < best_d2:
					best_d2 = d2
					best = ids[i]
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