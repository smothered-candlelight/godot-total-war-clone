class_name FormationLayout
extends RefCounted

# ---------------------------------------------------------------------------
# Formation & order-target geometry (extracted from BattleManager in Phase 14.1).
#
# Pure, UI-independent layout functions shared by both order execution and the
# live RMB drag preview so predicted green boxes always match issued orders:
#   * `order_entries()`      — groups selection by squad_id without splitting
#   * `order_targets()`      — plain move targets (respecting saved squad shapes
#                              and spacing multiple squads apart cleanly)
#   * `line_place_entries()` — long RMB drag line orders (single-rank stretch
#                              when room allows, depth-aware multi-row wrapping
#                              when cramped; preview never mutates squad_shapes)
#   * `apply_formation()`    — O-key preset formations (default, line, column,
#                              square, circle, spread) with map-edge centering
# ---------------------------------------------------------------------------

const FORMATION_KINDS := ["default", "line", "column", "square", "circle", "spread"]


static func _alive(u) -> bool:
	return u != null and is_instance_valid(u) and not u.dead


static func clamp_map_point(p: Vector3, map_half: float) -> Vector3:
	var bound := map_half - 4.0
	p.x = clampf(p.x, -bound, bound)
	p.z = clampf(p.z, -bound, bound)
	return p


# Split `selection` into movable entries, preserving first-seen order.
# ALL selected members of the same squad are grouped into ONE rigid entry even
# when non-contiguous in `selection`, and duplicate unit references are skipped
# so previews never render extra phantom unit boxes.
static func order_entries(selection: Array) -> Array:
	var entries: Array = []
	var by_squad := {} # sid -> Dictionary entry
	var seen_units := {} # instance_id -> true
	for u in selection:
		if not _alive(u):
			continue
		var uid: int = u.get_instance_id()
		if seen_units.has(uid):
			continue
		seen_units[uid] = true
		var sid := int(u.squad_id)
		if sid >= 0:
			if by_squad.has(sid):
				(by_squad[sid]["units"] as Array).append(u)
			else:
				var ent := {"squad": sid, "units": [u]}
				by_squad[sid] = ent
				entries.append(ent)
		else:
			entries.append({"squad": -1, "units": [u]})
	return entries


# Grid formation slots around an origin.
static func formation_slots(selection: Array, origin: Vector3, spacing: float) -> Array:
	var n := maxi(selection.size(), 1)
	var cols := int(ceil(sqrt(float(n))))
	var rows := int(ceil(float(n) / float(cols)))
	var slots: Array = []
	var idx := 0
	for u in selection:
		if not _alive(u):
			continue
		var col := idx % cols
		var row := idx / cols
		slots.append(origin + Vector3(
			(col - (cols - 1) * 0.5) * spacing,
			0.0,
			(row - (rows - 1) * 0.5) * spacing))
		idx += 1
	return slots


# Per-unit move targets for a plain move order to `point` (unit instance id ->
# world target). Multiple squads with remembered shapes are spaced on a grid
# around `point` using their bounding extents so they never stack on one spot.
static func order_targets(selection: Array, point: Vector3,
		squad_shapes: Dictionary, spacing: float, map_half: float) -> Dictionary:
	var out := {}
	var entries := order_entries(selection)
	if entries.is_empty():
		return out
	# Single squad with a complete saved shape: place directly around `point`.
	if entries.size() == 1:
		var e0: Dictionary = entries[0]
		var sid0 := int(e0["squad"])
		var units0: Array = e0["units"]
		if sid0 >= 0 and squad_shapes.has(sid0):
			var saved0: Dictionary = squad_shapes[sid0]
			var complete0 := saved0.size() == units0.size()
			for u in units0:
				if complete0 and not saved0.has(u):
					complete0 = false
			if complete0:
				for u in units0:
					out[u.get_instance_id()] = point + (saved0[u] as Vector3)
				return out
			squad_shapes.erase(sid0)
		var slots0 := formation_slots(selection, point, spacing)
		var i0 := 0
		for u in units0:
			if i0 < slots0.size():
				out[u.get_instance_id()] = slots0[i0]
			i0 += 1
		return out

	# Multiple entries: if none carry a remembered shape, use the compact grid.
	var any_saved := false
	for e in entries:
		var sid := int(e["squad"])
		if sid >= 0 and squad_shapes.has(sid):
			any_saved = true
			break
	if not any_saved:
		var slots := formation_slots(selection, point, spacing)
		var idx := 0
		for u in selection:
			if not _alive(u):
				continue
			if idx < slots.size():
				out[u.get_instance_id()] = slots[idx]
			idx += 1
		return out

	# Lay out shape-remembering entries on a non-overlapping anchor grid.
	var entry_offs: Array = []
	var max_w := spacing
	var max_d := spacing
	for e in entries:
		var sid := int(e["squad"])
		var units: Array = e["units"]
		var offs_map := {}
		var used_saved := false
		if sid >= 0 and squad_shapes.has(sid):
			var saved: Dictionary = squad_shapes[sid]
			var complete := saved.size() == units.size()
			for u in units:
				if complete and not saved.has(u):
					complete = false
			if complete:
				for u in units:
					offs_map[u] = saved[u]
				used_saved = true
			else:
				squad_shapes.erase(sid)
		if not used_saved:
			var boffs := block_offsets(units.size(), spacing)
			for i in units.size():
				offs_map[units[i]] = boffs[i]
		var min_x := 0.0
		var max_x := 0.0
		var min_z := 0.0
		var max_z := 0.0
		for v in offs_map.values():
			var vv: Vector3 = v
			min_x = minf(min_x, vv.x)
			max_x = maxf(max_x, vv.x)
			min_z = minf(min_z, vv.z)
			max_z = maxf(max_z, vv.z)
		max_w = maxf(max_w, (max_x - min_x) + spacing)
		max_d = maxf(max_d, (max_z - min_z) + spacing)
		entry_offs.append({"units": units, "offs": offs_map})

	var n_ent := entry_offs.size()
	var cols := int(ceil(sqrt(float(n_ent))))
	var rows := int(ceil(float(n_ent) / float(cols)))
	var bound := map_half - 4.0
	for i in n_ent:
		var col := i % cols
		var row := i / cols
		var anchor := point + Vector3(
			(col - (cols - 1) * 0.5) * max_w,
			0.0,
			(row - (rows - 1) * 0.5) * max_d)
		var item: Dictionary = entry_offs[i]
		var offs_map: Dictionary = item["offs"]
		for u in item["units"]:
			var t: Vector3 = anchor + (offs_map[u] as Vector3)
			t.x = clampf(t.x, -bound, bound)
			t.z = clampf(t.z, -bound, bound)
			out[u.get_instance_id()] = t
	return out


# Continuous squad formation along a dragged span `span_along` (Phase 15.1):
# smoothly transitions with zero cliff jumps as `span_along` grows:
#   1. Compact blob       (span <= (cols_min - 1) * s): sqrt(k) x sqrt(k) at spacing s
#   2. Drawn-out blob     ((cols_min - 1) * s < span < (k - 1) * s): columns step up
#                         one unit at a time (e.g. 3x3 -> 4x3 -> 5x2 -> 6x2 -> 7x2 -> 8x2)
#                         while outer columns track the span smoothly
#   3. Dense single line  (span == (k - 1) * s): k x 1 at spacing s
#   4. Sparse single line (span > (k - 1) * s):  k x 1 stretching evenly across `span`
static func stretched_block_offsets(k: int, span_along: float, dir: Vector3,
		side: Vector3, spacing: float, max_cols_cap: int = 0) -> Array:
	if k <= 0:
		return []
	if k == 1:
		return [Vector3.ZERO]
	var s := maxf(spacing, 0.5)
	var limit := clampi(max_cols_cap, 1, k) if max_cols_cap > 0 else k
	var cols_min := clampi(int(ceil(sqrt(float(k)))), 1, limit)
	var fit_cols := int(floor(maxf(span_along, 0.0) / s)) + 1
	var cols := clampi(fit_cols, cols_min, limit)
	var rows := int(ceil(float(k) / float(cols)))
	var col_sp := s
	if cols > 1 and span_along > float(cols - 1) * s:
		col_sp = span_along / float(cols - 1)
	var row_sp := s
	var offs: Array = []
	var idx := 0
	for r in rows:
		var row_count := mini(cols, k - idx)
		for c in row_count:
			# Rank 0 stands right ON the drag line; deeper ranks form BEHIND it
			# along `+side` (instead of straddling both sides of the drag line).
			offs.append(dir * ((float(c) - float(row_count - 1) * 0.5) * col_sp)
					+ side * (float(r) * row_sp))
			idx += 1
	return offs


# Centered grid of k offsets spaced by s.
static func block_offsets(k: int, s: float) -> Array:
	var cols := maxi(1, int(ceil(sqrt(float(k)))))
	var rows := int(ceil(float(k) / float(cols)))
	var offs: Array = []
	var idx := 0
	for r in rows:
		for c in cols:
			if idx >= k:
				break
			offs.append(Vector3(
				(float(c) - float(cols - 1) * 0.5) * s, 0.0,
				(float(r) - float(rows - 1) * 0.5) * s))
			idx += 1
	return offs


# Block of k offsets aligned to `dir` (columns) and `side` (rows) with explicit
# column count `cols` and spacing `s`.
static func block_offsets_aligned(k: int, cols: int, s: float,
		dir: Vector3, side: Vector3) -> Array:
	cols = clampi(cols, 1, maxi(k, 1))
	var rows := int(ceil(float(k) / float(cols)))
	var offs: Array = []
	var idx := 0
	for r in rows:
		var row_count := mini(cols, k - idx)
		for c in row_count:
			# Rank 0 stands right ON the drag line; deeper ranks form BEHIND it.
			offs.append(dir * ((float(c) - float(row_count - 1) * 0.5) * s)
					+ side * (float(r) * s))
			idx += 1
	return offs


static func entry_compact_cols(e: Dictionary) -> int:
	var k := (e["units"] as Array).size()
	if int(e["squad"]) < 0 or k <= 1:
		return 1
	return clampi(int(ceil(sqrt(float(k)))), 1, k)


static func entry_cramped_dims(e: Dictionary, max_cols: int) -> Vector2i:
	var k := (e["units"] as Array).size()
	if int(e["squad"]) < 0 or k <= 1:
		return Vector2i(1, 1)
	var cols := clampi(mini(max_cols, int(ceil(sqrt(float(k))))), 1, k)
	var rows := int(ceil(float(k) / float(cols)))
	return Vector2i(cols, rows)


# Ray length from `a` along unit `dir` until it leaves [-bound, bound]^2.
static func chord_length(a: Vector3, dir: Vector3, bound: float) -> float:
	var tmax := 1000.0
	for axis in [0, 2]:
		var d := dir[axis]
		if absf(d) < 0.0001:
			continue
		var edge := bound if d > 0.0 else -bound
		var t := (edge - float(a[axis])) / d
		if t > 0.0:
			tmax = minf(tmax, t)
	return maxf(tmax, 0.0)


static func lateral_offsets(a: Vector3, side: Vector3, bound: float, s: float) -> Array:
	var a_lat := a.dot(side)
	var pos_room := int(floor((bound - a_lat) / maxf(s, 0.5)))
	var neg_room := int(floor((bound + a_lat) / maxf(s, 0.5)))
	var offs := [0]
	for i in range(1, mini(maxi(pos_room, neg_room), 48) + 1):
		if i <= pos_room:
			offs.append(i)
		if i <= neg_room:
			offs.append(-i)
	return offs


static func _entry_center(e: Dictionary) -> Vector3:
	var c := Vector3.ZERO
	var n := 0
	for u in e["units"]:
		if u != null and is_instance_valid(u):
			c += u.global_position
			n += 1
	return c / float(maxi(n, 1))


static func _place_line_entry(e: Dictionary, anchor: Vector3, issue: bool,
		out: Array, squad_shapes: Dictionary, spacing: float, map_half: float,
		dir: Vector3 = Vector3.ZERO, side: Vector3 = Vector3.ZERO,
		span_along: float = 0.0, cramped_cols: int = 0) -> void:
	var units: Array = e["units"]
	var sid := int(e["squad"])
	if sid < 0 or units.size() == 1:
		for u in units:
			var p := clamp_map_point(anchor, map_half)
			out.append(p)
			if issue:
				u.command_move(p, Vector3.ZERO)
		return
	var offs: Array = []
	if span_along > 0.0 and not dir.is_zero_approx():
		offs = stretched_block_offsets(units.size(), span_along, dir, side, spacing)
	elif cramped_cols > 0 and not dir.is_zero_approx():
		offs = block_offsets_aligned(units.size(), cramped_cols, spacing, dir, side)
	if offs.is_empty():
		offs = block_offsets(units.size(), spacing)
	var new_shape := {}
	for i in units.size():
		var target_p := clamp_map_point(anchor + (offs[i] as Vector3), map_half)
		new_shape[units[i]] = target_p - anchor
		out.append(target_p)
		if issue:
			units[i].command_move(target_p, Vector3.ZERO)
	# Only persist squad shape when the order is actually ISSUED, never on preview.
	if issue:
		squad_shapes[sid] = new_shape


static func line_place_entries(selection: Array, squad_shapes: Dictionary,
		a: Vector3, b: Vector3, issue: bool, out: Array,
		spacing: float, map_half: float) -> void:
	out.clear()
	var entries := order_entries(selection)
	if entries.is_empty():
		return
	var bound := map_half - 4.0
	a = clamp_map_point(a, map_half)
	b = clamp_map_point(b, map_half)
	var seg := b - a
	seg.y = 0.0
	if seg.length() < 1.5:
		for e in entries:
			for u in e["units"]:
				out.append(b)
				if issue:
					u.command_move(b, Vector3.ZERO)
		return
	var dir := seg.normalized()
	var base_side := Vector3(-dir.z, 0.0, dir.x)
	# Determine which side of the dragged line is "behind" the line using the
	# current centroid of the selected units so all deeper ranks form BEHIND the
	# drawn front line regardless of drag direction (L->R, R->L, T->B, B->T).
	var sel_center := Vector3.ZERO
	var sel_n := 0
	for e in entries:
		for u in e["units"]:
			if u != null and is_instance_valid(u):
				sel_center += u.global_position
				sel_n += 1
	var mid_line := (a + b) * 0.5
	var side := base_side
	if sel_n > 0:
		sel_center /= float(sel_n)
		var to_units := sel_center - mid_line
		to_units.y = 0.0
		var dot_s := to_units.dot(base_side)
		if absf(dot_s) > 0.5:
			side = base_side if dot_s > 0.0 else -base_side
	var s := spacing

	var scored: Array = []
	for e in entries:
		scored.append({"e": e, "p": _entry_center(e).dot(dir)})
	scored.sort_custom(func(x, y): return float(x["p"]) < float(y["p"]))
	entries.clear()
	for item in scored:
		entries.append(item["e"])

	# Continuous line placement (Phase 15.1):
	# Compute each entry's compact width (`min_w`) and full single-line width
	# (`full_w`). As drag length `L` increases:
	#   * L >= single_total: sparse single-layer line (uniform spacing L/(N-1))
	#   * min_total <= L < single_total: smooth blend from compact blobs through
	#     intermediate drawn-out multi-rank blobs into dense single-layer lines
	#   * L < min_total: cramped depth-aware multi-row wrapping
	var seg_len := seg.length()
	var m := entries.size()
	var total_units := 0
	var min_widths: Array = []
	var full_widths: Array = []
	var min_sum := 0.0
	var full_sum := 0.0
	for e in entries:
		var k := (e["units"] as Array).size()
		total_units += k
		var cmin := entry_compact_cols(e)
		var mw := float(cmin - 1) * s
		var fw := float(k - 1) * s
		min_widths.append(mw)
		full_widths.append(fw)
		min_sum += mw
		full_sum += fw
	var gaps_total := float(maxi(m - 1, 0)) * s
	var min_total := min_sum + gaps_total
	var single_total := full_sum + gaps_total

	if seg_len >= single_total and total_units > 1:
		# Dense-to-sparse single-layer line: every unit spaced uniformly by
		# `unit_sp = seg_len / (total_units - 1) >= s`, keeping squads contiguous.
		var unit_sp := seg_len / float(total_units - 1)
		var cursor := 0.0
		for e in entries:
			var k := (e["units"] as Array).size()
			var span := float(k - 1) * unit_sp
			var anchor := clamp_map_point(a + dir * (cursor + span * 0.5), map_half)
			_place_line_entry(e, anchor, issue, out, squad_shapes, s, map_half,
					dir, side, span)
			cursor += span + unit_sp
		return

	if seg_len >= min_total or m == 1:
		# Smooth transition from compact blob -> drawn-out blob -> dense single line.
		# For a single squad even shorter than `min_total`, stretched_block_offsets
		# holds the compact blob cleanly without arbitrary jumping.
		var t := clampf((seg_len - min_total) / maxf(single_total - min_total, 0.001), 0.0, 1.0)
		var cursor := 0.0
		for i in m:
			var e: Dictionary = entries[i]
			var span := lerpf(float(min_widths[i]), float(full_widths[i]), t) \
					if m > 1 else seg_len
			var anchor := clamp_map_point(a + dir * (cursor + span * 0.5), map_half)
			_place_line_entry(e, anchor, issue, out, squad_shapes, s, map_half,
					dir, side, span)
			cursor += span + s
		return

	# Cramped (multi-entry drag shorter than compact blobs side-by-side):
	# depth-aware multi-row wrapping so wrapped bands never overlap.
	var cap := maxi(2, int(floor(seg_len / maxf(s, 0.5))) + 1)
	cap = mini(cap, maxi(int(floor(chord_length(a, dir, bound) / maxf(s, 0.5))) + 1, 2))
	var row_offs := lateral_offsets(a, side, bound, s)

	var rows_plan: Array = []
	var cur_row: Array = []
	var col := 0
	for e in entries:
		var dims := entry_cramped_dims(e, cap)
		var need := dims.x + (1 if int(e["squad"]) >= 0 else 0)
		if not cur_row.is_empty() and col + dims.x > cap:
			rows_plan.append(cur_row)
			cur_row = []
			col = 0
		cur_row.append({"e": e, "dims": dims, "col_start": col, "need": need})
		col += need
	if not cur_row.is_empty():
		rows_plan.append(cur_row)

	var a_lat := a.dot(side)
	var pos_room := int(floor((bound - a_lat) / maxf(s, 0.5)))
	var max_lat_steps := maxi(pos_room, 1)

	var lat_cursor := 0.0
	for r_idx in rows_plan.size():
		var row_items: Array = rows_plan[r_idx]
		var max_depth := 1
		for it in row_items:
			max_depth = maxi(max_depth, (it["dims"] as Vector2i).y)
		var band_front := lat_cursor
		if band_front > float(max_lat_steps) and not row_offs.is_empty():
			band_front = float(abs(row_offs[mini(r_idx, row_offs.size() - 1)]))
		for it in row_items:
			var e: Dictionary = it["e"]
			var dims: Vector2i = it["dims"]
			var c_center := float(int(it["col_start"])) + float(dims.x) * 0.5
			var anchor := clamp_map_point(a + side * (band_front * s) \
					+ dir * (c_center * s), map_half)
			_place_line_entry(e, anchor, issue, out, squad_shapes, spacing, map_half,
					dir, side, 0.0, dims.x)
		lat_cursor += float(max_depth) + (0.5 if max_depth > 1 else 0.0)


# Apply one of the O-key preset formations to `selection`, updating
# `squad_shapes` for participating squads. Returns the number of units moved.
static func apply_formation(selection: Array, squad_shapes: Dictionary,
		kind: String, cam: Camera3D, spacing: float, map_half: float) -> int:
	var alive: Array = []
	for u in selection:
		if _alive(u):
			alive.append(u)
	if alive.is_empty():
		return 0
	var center := Vector3.ZERO
	for u in alive:
		center += u.global_position
	center /= float(alive.size())
	center.y = 0.0

	var fwd := Vector3(0.0, 0.0, -1.0)
	if cam != null:
		fwd = -cam.global_basis.z
		fwd.y = 0.0
		if fwd.length_squared() < 0.01:
			fwd = Vector3(0.0, 0.0, -1.0)
		fwd = fwd.normalized()
	var side := Vector3(-fwd.z, 0.0, fwd.x)
	var s := spacing
	var n := alive.size()
	var rels: Array = []
	match kind:
		"line", "column":
			var along := side if kind == "line" else -fwd
			var across := -fwd if kind == "line" else side
			var cap := maxi(12, int((map_half * 2.0 - 8.0) / maxf(s, 0.5)))
			var first_row_len := mini(n, cap)
			for i in n:
				var row := int(float(i) / float(cap))
				var col := int(fmod(float(i), float(cap))) \
						- int(float(first_row_len - 1) * 0.5)
				rels.append(along * (float(col) * s) + across * (float(row) * s))
		"square":
			var cols := maxi(1, int(ceil(sqrt(float(n)))))
			var rows2 := int(ceil(float(n) / float(cols)))
			for i in n:
				var col2 := int(fmod(float(i), float(cols))) \
						- int(float(cols - 1) * 0.5)
				var row2 := int(float(i) / float(cols)) \
						- int(float(rows2 - 1) * 0.5)
				rels.append(Vector3(float(col2) * s, 0.0, float(row2) * s))
		"circle":
			var radius := maxf(s * 0.75, float(n) * s / (2.0 * PI))
			for i in n:
				var ang := TAU * float(i) / float(n)
				rels.append(Vector3(cos(ang) * radius, 0.0, sin(ang) * radius))
		"spread":
			for i in n:
				var rel: Vector3 = (alive[i].global_position - center)
				rel.y = 0.0
				if rel.length() < s * 0.5:
					var ang2 := TAU * float(i) / 3.0
					rel = Vector3(cos(ang2), 0.0, sin(ang2)) * (s * 0.75)
				else:
					rel *= 1.6
				rels.append(rel)
		_:
			var cols3 := maxi(1, int(ceil(sqrt(float(n)))))
			var rows3 := int(ceil(float(n) / float(cols3)))
			for i in n:
				var col3 := int(fmod(float(i), float(cols3))) \
						- int(float(cols3 - 1) * 0.5)
				var row3 := int(float(i) / float(cols3)) \
						- int(float(rows3 - 1) * 0.5)
				rels.append(Vector3(float(col3) * s, 0.0, float(row3) * s))

	var bound := map_half - 4.0
	var min_rx := 0.0
	var max_rx := 0.0
	var min_rz := 0.0
	var max_rz := 0.0
	for r in rels:
		var rv: Vector3 = r
		min_rx = minf(min_rx, rv.x)
		max_rx = maxf(max_rx, rv.x)
		min_rz = minf(min_rz, rv.z)
		max_rz = maxf(max_rz, rv.z)
	if -bound - min_rx <= bound - max_rx:
		center.x = clampf(center.x, -bound - min_rx, bound - max_rx)
	else:
		center.x = 0.0
	if -bound - min_rz <= bound - max_rz:
		center.z = clampf(center.z, -bound - min_rz, bound - max_rz)
	else:
		center.z = 0.0

	var targets: Array = []
	for i in n:
		var t: Vector3 = center + (rels[i] as Vector3)
		t.x = clampf(t.x, -bound, bound)
		t.z = clampf(t.z, -bound, bound)
		targets.append(t)
		alive[i].command_move(alive[i].global_position, t - alive[i].global_position)

	var groups := {}
	for i in n:
		var sid := int(alive[i].squad_id)
		if sid < 0:
			continue
		if not groups.has(sid):
			groups[sid] = []
		(groups[sid] as Array).append([alive[i], targets[i]])
	for sid in groups.keys():
		var pairs_: Array = groups[sid]
		var anchor := Vector3.ZERO
		for p in pairs_:
			anchor += p[1]
		anchor /= float(pairs_.size())
		var shape := {}
		for p in pairs_:
			shape[p[0]] = p[1] - anchor
		squad_shapes[sid] = shape
	return n
