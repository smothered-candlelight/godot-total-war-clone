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
var _cells := {}          # Vector2i -> Array[int] (slot indices)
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
	_cells.clear()

	var inv_cell := 1.0 / maxf(cell_size, 1.0)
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
		var ck := Vector2i(int(floori(px * inv_cell)), int(floori(pz * inv_cell)))
		if not _cells.has(ck):
			_cells[ck] = []
		(_cells[ck] as Array).append(i)

	# Build compact CSR Verlet neighbor list within r_list = r_cutoff + r_skin,
	# capped to MAX_NEIGHBORS_PER_SLOT per unit so dense 2,000+ unit formations
	# stay strictly O(N) without blowing up neighbor memory or RVO2 cost.
	var r_list := r_cutoff + r_skin
	var r_list2 := r_list * r_list
	offsets.resize(n + 1)
	var flat: Array[int] = []
	for i in n:
		offsets[i] = flat.size()
		var px := pos_x[i]
		var pz := pos_z[i]
		var cx := int(floori(px * inv_cell))
		var cz := int(floori(pz * inv_cell))
		var added := 0
		for dx_c in range(-1, 2):
			if added >= MAX_NEIGHBORS_PER_SLOT:
				break
			for dz_c in range(-1, 2):
				var bucket: Array = _cells.get(Vector2i(cx + dx_c, cz + dz_c), [])
				for j in bucket:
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
