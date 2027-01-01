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
var _cells := {}                  # Vector2i cell -> Array[int] cell-slots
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
	_cells.clear()
	_team_slots.clear()
	var tmp_teams := {}
	for i in count:
		var k := _cell_key(pos[i].x, pos[i].z)
		if not _cells.has(k):
			_cells[k] = []
		(_cells[k] as Array).append(i)
		if is_bldg[i] == 0:
			var t := team[i]
			if not tmp_teams.has(t):
				tmp_teams[t] = []
			(tmp_teams[t] as Array).append(i)
	for t in tmp_teams:
		_team_slots[t] = PackedInt32Array(tmp_teams[t])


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


# Sim-index of the nearest non-building enemy within max_range, or -1.
# Uses expanding concentric cell shells (capped at 7 cells = 56 m) so long-range
# queries (e.g. 200 m AI advance) never scan 51x51 empty cells; beyond 56 m it
# performs a fast strided sample over opposing-team slots in O(1).
func nearest_enemy(from: Vector3, my_team: int, max_range: float) -> int:
	var best := -1
	var best_d2 := max_range * max_range
	var cr := mini(int(ceilf(max_range / CELL_SIZE)), 7)
	var c := _key_at(from) # Vector2i; .y is the z axis
	for ring in range(0, cr + 1):
		if ring == 0:
			var b0: Array = _cells.get(c, [])
			for i in b0:
				if team[i] == my_team or is_bldg[i] != 0:
					continue
				var d := pos[i] - from
				var d2 := d.length_squared()
				if d2 < best_d2:
					best_d2 = d2
					best = ids[i]
		else:
			for dx in range(-ring, ring + 1):
				for dz in [-ring, ring]:
					var bucket: Array = _cells.get(Vector2i(c.x + dx, c.y + dz), [])
					for i in bucket:
						if team[i] == my_team or is_bldg[i] != 0:
							continue
						var d := pos[i] - from
						var d2 := d.length_squared()
						if d2 < best_d2:
							best_d2 = d2
							best = ids[i]
			for dz in range(-ring + 1, ring):
				for dx in [-ring, ring]:
					var bucket: Array = _cells.get(Vector2i(c.x + dx, c.y + dz), [])
					for i in bucket:
						if team[i] == my_team or is_bldg[i] != 0:
							continue
						var d := pos[i] - from
						var d2 := d.length_squared()
						if d2 < best_d2:
							best_d2 = d2
							best = ids[i]
		# Once we found a foe closer than the inner edge of the next ring, stop!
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