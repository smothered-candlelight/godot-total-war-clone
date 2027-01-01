class_name RVO2Solver
extends RefCounted

# ---------------------------------------------------------------------------
# 2D Optimal Reciprocal Collision Avoidance (RVO2 / ORCA) Solver (Phase 19).
#
# Computes collision-free XZ velocities for crowded unit formations using the
# Verlet neighbor list (`scripts/verlet_neighbors.gd`):
#   * Moving peers share avoidance responsibility reciprocally (0.5 / 0.5).
#   * Stationary units and static buildings take 0 responsibility (moving unit
#     takes full responsibility 1.0) so crowds flow around parked units and
#     houses cleanly instead of deadlocking.
#   * Solves the resulting 2D half-plane linear program (`_lp2` + `_lp3`
#     infeasible-crowd fallback) for the safe velocity closest to `pref_vel`.
# ---------------------------------------------------------------------------

const EPS := 0.00001
const DEFAULT_TIME_HORIZON := 1.4
const STATIC_TIME_HORIZON := 0.85
const MIN_CLEARANCE := 0.08
# Standard RVO2 cap: only the closest K neighbors matter (distant ones are
# occluded), preventing O(k^3) LP3 blowup in dense 2,000+ unit formations.
const MAX_ORCA_NEIGHBORS := 8


# Compute an ORCA collision-free 2D velocity (XZ) for unit `sim_index` given
# its desired `pref_vel` and `max_speed`. `exclude_sim_id` (e.g., an active
# melee attack_target) is skipped from hard avoidance when closing to strike.
static func compute_velocity(verlet, sim_index: int, live_pos: Vector2,
		pref_vel: Vector2, max_speed: float, goal_dist: float = 999.0,
		exclude_sim_id: int = -1, extra_obstacles: Array = []) -> Vector2:
	if verlet == null or max_speed <= 0.001:
		return Vector2.ZERO
	var slot: int = verlet.slot_for(sim_index)
	if slot < 0:
		return pref_vel.limit_length(max_speed)

	var my_pos := live_pos
	# If the unit was teleported far from its cached Verlet slot, skip stale neighbors.
	var cached_pos := Vector2(verlet.pos_x[slot], verlet.pos_z[slot])
	if my_pos.distance_squared_to(cached_pos) > verlet.r_skin * verlet.r_skin * 4.0:
		return pref_vel.limit_length(max_speed)
	var my_vel := Vector2(verlet.vel_x[slot], verlet.vel_z[slot])
	var my_r: float = verlet.radius[slot]

	var line_pts: Array[Vector2] = []
	var line_dirs: Array[Vector2] = []

	var lo: int = verlet.offsets[slot]
	var hi: int = verlet.offsets[slot + 1]
	var r_cut2: float = verlet.r_cutoff * verlet.r_cutoff

	# Symmetry-breaking lateral bias when a stationary blocker sits directly
	# ahead along `pref_vel` (prevents dead-center cutoff-wall braking).
	var pref_len := pref_vel.length()
	var pref_dir := pref_vel / pref_len if pref_len > EPS else Vector2.ZERO
	var pref_right := Vector2(-pref_dir.y, pref_dir.x)
	var opt_vel := pref_vel

	var cand_slots := PackedInt32Array()
	var cand_d2 := PackedFloat32Array()
	for idx in range(lo, hi):
		var j: int = verlet.neighbors[idx]
		if j == slot:
			continue
		if exclude_sim_id >= 0 and verlet.ids[j] == exclude_sim_id:
			continue
		var dx: float = verlet.pos_x[j] - my_pos.x
		var dz: float = verlet.pos_z[j] - my_pos.y
		var dist_sq := dx * dx + dz * dz
		if dist_sq > r_cut2:
			continue
		# Insertion-keep only the closest MAX_ORCA_NEIGHBORS neighbors.
		var sz := cand_slots.size()
		if sz < MAX_ORCA_NEIGHBORS:
			cand_slots.append(j)
			cand_d2.append(dist_sq)
		else:
			var worst_k := 0
			var worst_d := cand_d2[0]
			for k in range(1, sz):
				if cand_d2[k] > worst_d:
					worst_d = cand_d2[k]
					worst_k = k
			if dist_sq < worst_d:
				cand_slots[worst_k] = j
				cand_d2[worst_k] = dist_sq

	for c_i in cand_slots.size():
		var j: int = cand_slots[c_i]
		var other_pos := Vector2(verlet.pos_x[j], verlet.pos_z[j])
		var rel_pos := other_pos - my_pos
		var dist_sq: float = cand_d2[c_i]
		var other_vel := Vector2(verlet.vel_x[j], verlet.vel_z[j])
		var other_r: float = verlet.radius[j]
		var st_flag: int = int(verlet.is_static[j])
		var other_building: bool = st_flag == 1
		var other_idle: bool = st_flag == 2
		# If a non-building idle ally sits right on our target goal, share
		# responsibility gently so we close in and the idle ally yields aside.
		if other_idle and pref_len > EPS:
			var fwd := rel_pos.dot(pref_dir)
			var lat := rel_pos.dot(pref_right)
			var goal_pt := my_pos + pref_dir * goal_dist
			if other_pos.distance_to(goal_pt) < my_r + other_r + 0.5:
				continue
			if fwd > 0.0 and fwd < goal_dist - 0.35 and absf(lat) < my_r + other_r + 0.45:
				var slip_sign := 1.0 if absf(lat) < 0.25 else -signf(lat)
				var urgency := clampf(1.0 - fwd / maxf(verlet.r_cutoff, 1.0), 0.25, 1.0)
				opt_vel += pref_right * slip_sign * max_speed * 0.55 * urgency
		_add_orca_line(my_vel, other_vel, rel_pos, dist_sq,
				my_r + other_r + MIN_CLEARANCE, other_building or other_idle,
				line_pts, line_dirs)

	# Optional soft exclusion circles (e.g., active duel rings in Phase 20).
	for obs in extra_obstacles:
		if not (obs is Dictionary):
			continue
		var opos: Vector2 = obs["pos"]
		var orad: float = float(obs["radius"])
		var rel_pos := opos - my_pos
		var dist_sq := rel_pos.length_squared()
		var max_d := my_r + orad + 4.0
		if dist_sq > max_d * max_d:
			continue
		_add_orca_line(my_vel, Vector2.ZERO, rel_pos, dist_sq,
				my_r + orad + MIN_CLEARANCE, true, line_pts, line_dirs)

	if line_pts.is_empty():
		return pref_vel.limit_length(max_speed)

	opt_vel = opt_vel.limit_length(max_speed)
	var result := opt_vel
	var fail_idx := _linear_program_2(line_pts, line_dirs, max_speed, opt_vel, false, result)
	var out_vel: Vector2 = fail_idx[1]
	if int(fail_idx[0]) < line_pts.size():
		out_vel = _linear_program_3(line_pts, line_dirs, int(fail_idx[0]), max_speed, out_vel)
	return out_vel.limit_length(max_speed)


static func _add_orca_line(my_vel: Vector2, other_vel: Vector2, rel_pos: Vector2,
		dist_sq: float, combined_r: float, other_static: bool,
		line_pts: Array[Vector2], line_dirs: Array[Vector2]) -> void:
	var rel_vel := my_vel - other_vel
	var combined_r_sq := combined_r * combined_r
	var inv_tau := 1.0 / (STATIC_TIME_HORIZON if other_static else DEFAULT_TIME_HORIZON)
	var resp := 1.0 if other_static else 0.5

	var u := Vector2.ZERO
	var dir := Vector2.ZERO

	if dist_sq > combined_r_sq:
		# No current overlap: project relative velocity out of the truncated
		# velocity obstacle cone.
		var w := rel_vel - inv_tau * rel_pos
		var w_len_sq := w.length_squared()
		var dot_prod := w.dot(rel_pos)

		if dot_prod < 0.0 and dot_prod * dot_prod > combined_r_sq * w_len_sq:
			# Project on cutoff circle.
			var w_len := sqrt(w_len_sq)
			var unit_w := w / maxf(w_len, EPS)
			dir = Vector2(unit_w.y, -unit_w.x)
			u = (combined_r * inv_tau - w_len) * unit_w
		else:
			# Project on left or right leg of the velocity obstacle cone.
			var leg := sqrt(maxf(dist_sq - combined_r_sq, 0.0))
			var det_val := _det(rel_pos, w)
			# Right-hand symmetry break for exact head-on approaches.
			if absf(det_val) < 0.01:
				det_val = 1.0
			if det_val > 0.0:
				dir = Vector2(rel_pos.x * leg - rel_pos.y * combined_r,
						rel_pos.x * combined_r + rel_pos.y * leg) / dist_sq
			else:
				dir = -Vector2(rel_pos.x * leg + rel_pos.y * combined_r,
						-rel_pos.x * combined_r + rel_pos.y * leg) / dist_sq
			u = rel_vel.dot(dir) * dir - rel_vel
	else:
		# Currently overlapping: resolve penetration smoothly over a short step.
		var inv_step := 1.0 / 0.18
		var dist := sqrt(dist_sq)
		var away := -rel_pos / dist if dist > EPS else Vector2(1.0, 0.0)
		var w := rel_vel + inv_step * (combined_r - dist) * away
		# Tangent perpendicular to push-out normal.
		dir = Vector2(away.y, -away.x)
		var push_mag := maxf((combined_r - dist) * inv_step - rel_vel.dot(away), 0.0)
		u = away * push_mag
		# Ensure the half-plane normal points along `away`.
		line_pts.append(my_vel + resp * u)
		line_dirs.append(dir)
		return

	line_pts.append(my_vel + resp * u)
	line_dirs.append(dir)


static func _det(a: Vector2, b: Vector2) -> float:
	return a.x * b.y - a.y * b.x


# Standard RVO2 1D linear program along half-plane `line_no`.
static func _linear_program_1(pts: Array[Vector2], dirs: Array[Vector2],
		line_no: int, radius: float, opt_vel: Vector2, dir_opt: bool) -> Array:
	var p: Vector2 = pts[line_no]
	var d: Vector2 = dirs[line_no]
	var dot_p := p.dot(d)
	var disc := dot_p * dot_p + radius * radius - p.length_squared()
	if disc < 0.0:
		return [false, Vector2.ZERO]
	var sqrt_disc := sqrt(disc)
	var t_left := -dot_p - sqrt_disc
	var t_right := -dot_p + sqrt_disc

	for i in line_no:
		var denom := _det(d, dirs[i])
		var numer := _det(dirs[i], p - pts[i])
		if absf(denom) <= EPS:
			if numer < 0.0:
				return [false, Vector2.ZERO]
			continue
		var t := numer / denom
		if denom >= 0.0:
			t_right = minf(t_right, t)
		else:
			t_left = maxf(t_left, t)
		if t_left > t_right:
			return [false, Vector2.ZERO]

	var res: Vector2
	if dir_opt:
		res = p + (t_right if opt_vel.dot(d) > 0.0 else t_left) * d
	else:
		var t := d.dot(opt_vel - p)
		t = clampf(t, t_left, t_right)
		res = p + t * d
	return [true, res]


# Standard RVO2 2D linear program. Returns [first_failed_index, best_velocity].
static func _linear_program_2(pts: Array[Vector2], dirs: Array[Vector2],
		radius: float, opt_vel: Vector2, dir_opt: bool, init_vel: Vector2) -> Array:
	var res := init_vel
	if dir_opt:
		res = opt_vel * radius
	elif opt_vel.length_squared() > radius * radius:
		res = opt_vel.normalized() * radius
	else:
		res = opt_vel

	for i in pts.size():
		if _det(dirs[i], pts[i] - res) > 0.0:
			var lp1 := _linear_program_1(pts, dirs, i, radius, opt_vel, dir_opt)
			if not bool(lp1[0]):
				return [i, res]
			res = lp1[1]
	return [pts.size(), res]


# Infeasible-crowd fallback: minimizes maximum violation across all constraints.
static func _linear_program_3(pts: Array[Vector2], dirs: Array[Vector2],
		begin_line: int, radius: float, init_vel: Vector2) -> Vector2:
	var res := init_vel
	var distance := 0.0
	for i in range(begin_line, pts.size()):
		if _det(dirs[i], pts[i] - res) > distance:
			var proj_pts: Array[Vector2] = []
			var proj_dirs: Array[Vector2] = []
			for j in i:
				var det_ij := _det(dirs[i], dirs[j])
				var lp_p: Vector2
				if absf(det_ij) <= EPS:
					if dirs[i].dot(dirs[j]) > 0.0:
						continue
					lp_p = 0.5 * (pts[i] + pts[j])
				else:
					lp_p = pts[i] + (_det(dirs[j], pts[i] - pts[j]) / det_ij) * dirs[i]
				var lp_d := (dirs[j] - dirs[i]).normalized()
				proj_pts.append(lp_p)
				proj_dirs.append(lp_d)
			var opt_dir := Vector2(-dirs[i].y, dirs[i].x)
			var lp2 := _linear_program_2(proj_pts, proj_dirs, radius, opt_dir, true, res)
			if int(lp2[0]) == proj_pts.size():
				res = lp2[1]
			distance = _det(dirs[i], pts[i] - res)
	return res
