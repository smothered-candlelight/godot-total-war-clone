class_name VerletNeighbors
extends RefCounted

# ---------------------------------------------------------------------------
# Uniform Spatial Grid + GROMACS-style Verlet Neighbor Lists (Phase 19).
#
# Instead of rebuilding spatial buckets on an arbitrary timer or querying a
# map-wide KD-tree every frame, each unit keeps a compact neighbor slice within
# `r_list = r_cutoff + r_skin`. Rebuilds are triggered ONLY when:
#   * the active living-unit set changes (spawn/death/escape), OR
#   * the maximum displacement of any unit since the last build exceeds
#     `0.5 * r_skin` (Verlet's exact safety criterion — no pair outside
#     `r_list` can enter `r_cutoff` before a rebuild occurs).
#
# Positions and velocities are stored in flat Structure-of-Arrays (SoA) packed
# buffers so both CPU RVO2 and Phase 21 GPU compute shaders can share the same
# memory layout.
# ---------------------------------------------------------------------------

const DEFAULT_CUTOFF := 5.5
const DEFAULT_SKIN := 2.5
const MAX_NEIGHBORS_PER_SLOT := 16

var r_cutoff := DEFAULT_CUTOFF
var r_skin := DEFAULT_SKIN
var cell_size := DEFAULT_CUTOFF + DEFAULT_SKIN

var count := 0
var pos_x := PackedFloat32Array()
var pos_z := PackedFloat32Array()
var vel_x := PackedFloat32Array()
var vel_z := PackedFloat32Array()
var radius := PackedFloat32Array()
var team := PackedInt32Array()
var is_static := PackedByteArray() # 1 = building, 2 = stationary non-building unit, 0 = moving
var ids := PackedInt32Array()      # stable unit.sim_index

var _build_pos_x := PackedFloat32Array()
var _build_pos_z := PackedFloat32Array()
var _gx0 := 0
var _gz0 := 0
var _gw := 1
var _gh := 1
var _cell_start := PackedInt32Array()
var _cell_count := PackedInt32Array()
var _sorted_slots := PackedInt32Array()
var _slot_cell := PackedInt32Array()
var slot_of_id := {}      # sim_index -> slot index
var offsets := PackedInt32Array()   # size = count + 1
var neighbors := PackedInt32Array() # flat neighbor slot indices

# Instrumentation counters (verified by tests & benchmarks).
var rebuild_count := 0
var skin_skips := 0
var _last_membership_hash := 0


func configure(p_cutoff: float, p_skin: float) -> void:
	r_cutoff = maxf(p_cutoff, 2.0)
	r_skin = maxf(p_skin, 1.0)
	cell_size = r_cutoff + r_skin


# Fast O(n) check: updates live positions/velocities in-place and triggers a
# full grid + Verlet list rebuild ONLY when membership changed or any unit
# drifted beyond half the Verlet skin (`0.5 * r_skin`).
func sync(all_units: Array) -> bool:
	var live: Array = []
	var mhash := 0
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		live.append(u)
		mhash = ((mhash * 33) ^ int(u.sim_index)) & 0x7fffffff

	if live.size() != count or mhash != _last_membership_hash or count == 0:
		rebuild(live, mhash)
		return true

	# Same membership: update live kinematics and check max drift vs half-skin.
	var half_skin2 := (0.5 * r_skin) * (0.5 * r_skin)
	var need_rebuild := false
	for i in count:
		var u = live[i]
		if int(u.sim_index) != ids[i]:
			need_rebuild = true
			break
		var px: float = u.global_position.x
		var pz: float = u.global_position.z
		pos_x[i] = px
		pos_z[i] = pz
		var v: Vector3 = u.velocity_xz if "velocity_xz" in u else Vector3.ZERO
		vel_x[i] = v.x
		vel_z[i] = v.z
		is_static[i] = 1 if u.is_building else (2 if (v.x * v.x + v.z * v.z < 0.04) else 0)
		var dx := px - _build_pos_x[i]
		var dz := pz - _build_pos_z[i]
		if dx * dx + dz * dz >= half_skin2:
			need_rebuild = true

	if need_rebuild:
		rebuild(live, mhash)
		return true

	skin_skips += 1
	return false


func rebuild(live_units: Array, mhash: int = -1) -> void:
	var n := live_units.size()
	count = n
	_last_membership_hash = mhash
	pos_x.resize(n)
	pos_z.resize(n)
	vel_x.resize(n)
	vel_z.resize(n)
	radius.resize(n)
	team.resize(n)
	is_static.resize(n)
	ids.resize(n)
	_build_pos_x.resize(n)
	_build_pos_z.resize(n)
	slot_of_id.clear()

	if n == 0:
		offsets.resize(1); offsets[0] = 0
		neighbors.resize(0)
		rebuild_count += 1
		return

	var inv_cell := 1.0 / maxf(cell_size, 1.0)
	var min_cx := 2147483647
	var max_cx := -2147483647
	var min_cz := 2147483647
	var max_cz := -2147483647
	for i in n:
		var u = live_units[i]
		var px: float = u.global_position.x
		var pz: float = u.global_position.z
		var v: Vector3 = u.velocity_xz if "velocity_xz" in u else Vector3.ZERO
		pos_x[i] = px
		pos_z[i] = pz
		_build_pos_x[i] = px
		_build_pos_z[i] = pz
		vel_x[i] = v.x
		vel_z[i] = v.z
		radius[i] = float(u.sep_radius)
		team[i] = int(u.team)
		is_static[i] = 1 if u.is_building else (2 if (v.x * v.x + v.z * v.z < 0.04) else 0)
		var sid := int(u.sim_index)
		ids[i] = sid
		slot_of_id[sid] = i
		var cx := int(floori(px * inv_cell))
		var cz := int(floori(pz * inv_cell))
		if cx < min_cx: min_cx = cx
		if cx > max_cx: max_cx = cx
		if cz < min_cz: min_cz = cz
		if cz > max_cz: max_cz = cz

	# Flat counting-sort uniform grid (zero Dictionary<Vector2i, Array> allocations).
	_gx0 = min_cx
	_gz0 = min_cz
	_gw = maxi(max_cx - min_cx + 1, 1)
	_gh = maxi(max_cz - min_cz + 1, 1)
	var total_cells := _gw * _gh
	_cell_count.resize(total_cells)
	_cell_count.fill(0)
	_slot_cell.resize(n)
	for i in n:
		var c := (int(floori(pos_z[i] * inv_cell)) - _gz0) * _gw + (int(floori(pos_x[i] * inv_cell)) - _gx0)
		_slot_cell[i] = c
		_cell_count[c] += 1

	_cell_start.resize(total_cells)
	var acc := 0
	for c in total_cells:
		_cell_start[c] = acc
		acc += _cell_count[c]

	var write_ptr := _cell_start.duplicate()
	_sorted_slots.resize(n)
	for i in n:
		var c := _slot_cell[i]
		var dst := write_ptr[c]
		_sorted_slots[dst] = i
		write_ptr[c] = dst + 1

	# Build compact CSR Verlet neighbor list within r_list = r_cutoff + r_skin.
	var r_list := r_cutoff + r_skin
	var r_list2 := r_list * r_list
	offsets.resize(n + 1)
	var flat: Array[int] = []
	for i in n:
		offsets[i] = flat.size()
		var px := pos_x[i]
		var pz := pos_z[i]
		var cx := int(floori(px * inv_cell)) - _gx0
		var cz := int(floori(pz * inv_cell)) - _gz0
		var x_lo := maxi(cx - 1, 0)
		var x_hi := mini(cx + 1, _gw - 1)
		var z_lo := maxi(cz - 1, 0)
		var z_hi := mini(cz + 1, _gh - 1)
		var added := 0
		for ncz in range(z_lo, z_hi + 1):
			if added >= MAX_NEIGHBORS_PER_SLOT:
				break
			var row := ncz * _gw
			for ncx in range(x_lo, x_hi + 1):
				var c := row + ncx
				var st := _cell_start[c]
				var en := st + _cell_count[c]
				for k in range(st, en):
					var j := _sorted_slots[k]
					if j == i:
						continue
					var dx := pos_x[j] - px
					var dz := pos_z[j] - pz
					if dx * dx + dz * dz <= r_list2:
						flat.append(j)
						added += 1
						if added >= MAX_NEIGHBORS_PER_SLOT:
							break
				if added >= MAX_NEIGHBORS_PER_SLOT:
					break
	offsets[n] = flat.size()
	neighbors = PackedInt32Array(flat)
	rebuild_count += 1


func slot_for(sim_index: int) -> int:
	return int(slot_of_id.get(sim_index, -1))


func neighbor_count(slot: int) -> int:
	if slot < 0 or slot >= count:
		return 0
	return offsets[slot + 1] - offsets[slot]
