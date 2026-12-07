extends Node

# Phase 2 regression test: terrain data, mod overlays, groups, selection pane.
# Launched by battle_manager when the TW_SELFTEST env var is set:
#   Godot_console.exe --path .   (with TW_SELFTEST=1 in the environment)

var mgr = null
var fails := 0


func _ready() -> void:
	mgr = get_parent() # BattleManager
	await get_tree().process_frame

	# --- terrain ---------------------------------------------------------
	check("road at center", String(GameWorld.cell_type_at(0.0, 0.0)) == "road")
	var river_found := false
	for x in range(-80, 81):
		if GameWorld.cell_type_at(float(x), 30.0) == "river":
			river_found = true
			break
	check("river band exists", river_found)
	check("road speeds up (>1)", GameWorld.speed_mult_at(Vector3(0, 0, 0)) > 1.0)
	var slows := false
	for i in 800:
		var x := randf() * 160.0 - 80.0
		var z := randf() * 160.0 - 80.0
		if GameWorld.speed_mult_at(Vector3(x, 0.0, z)) < 0.9:
			slows = true
			break
	check("some terrain slows units", slows)
	var terrain_found := false
	for c in mgr.get_children():
		if c.name == "TerrainMesh":
			terrain_found = true
	check("terrain mesh built", terrain_found)

	# --- mod overlays ----------------------------------------------------
	var ud = load("res://scripts/unit_data.gd")
	check("scout mod type loaded", ud.TYPES.has("scout"))
	if ud.TYPES.has("scout"):
		check("scout stats merged", int(ud.TYPES["scout"]["max_hp"]) == 70 and float(ud.TYPES["scout"]["speed"]) == 14.0)
	var scout_spawned := false
	for u in mgr.player_units:
		if u.type_id == "scout":
			scout_spawned = true
	check("modded unit auto-spawned", scout_spawned)
	check("army scaled to 6 types (18)", mgr.player_units.size() == 18 and mgr.enemy_units.size() == 18)

	# --- groups ----------------------------------------------------------
	mgr._select_all()
	check("select all = 18", mgr.selection.size() == 18)
	mgr._assign_group(1)
	check("group 1 created", mgr.unit_groups.has(1) and mgr.unit_groups[1].size() == 18)
	mgr._clear_selection()
	check("deselect", mgr.selection.size() == 0)
	mgr._select_group(1)
	var all_sel := true
	for u in mgr.selection:
		if not u.selected:
			all_sel = false
	check("recall group 1", mgr.selection.size() == 18 and all_sel)
	mgr._assign_group(1) # same key again -> ungroup
	check("ungrouped on repeat", not mgr.unit_groups.has(1))
	mgr._select_group(1)
	check("empty group recalls nothing", mgr.selection.size() == 0)

	# --- selection pane ----------------------------------------------------
	mgr._refresh_pane()
	await get_tree().process_frame
	await get_tree().process_frame
	check("pane shows one row per alive unit (%d)" % _alive_count(mgr),
		_count_rows(mgr) == _alive_count(mgr))
	var u0 = mgr.player_units[0]
	mgr._ctrl_held_at_press = false
	mgr._on_pane_row(u0)
	check("pane row click selects only that unit",
			mgr.selection.size() == 1 and u0.selected)
	# Phase 7: a plain click on an already-selected row must NOT toggle it off.
	mgr._ctrl_held_at_press = false
	mgr._on_pane_row(u0)
	check("pane re-click keeps single selection",
			mgr.selection.size() == 1 and u0.selected and mgr.selection[0] == u0)
	# Phase 7: ctrl+click adds a second unit to the selection.
	var u1 = mgr.player_units[1]
	mgr._ctrl_held_at_press = true
	mgr._on_pane_row(u1)
	check("ctrl+click adds to selection",
			mgr.selection.size() == 2 and u0.selected and u1.selected)
	# Phase 7: ctrl+click on a selected unit removes just that one.
	mgr._on_pane_row(u0)
	check("ctrl+click removes from selection",
			mgr.selection.size() == 1 and not u0.selected and mgr.selection[0] == u1)
	# Phase 7: plain click replaces the whole selection (TW default).
	mgr._ctrl_held_at_press = false
	mgr._on_pane_row(mgr.player_units[2])
	check("plain click replaces selection",
			mgr.selection.size() == 1 and mgr.selection[0] == mgr.player_units[2]
			and u1.selected == false)
	mgr._ctrl_held_at_press = false
	mgr._clear_selection()

	# --- phase 7: grouped rows are adjacent and boxed ----------------------
	var ga = mgr.player_units[0] # pike column, first
	var gb = mgr.enemy_units[0]
	var gc = mgr.player_units[mgr.player_units.size() - 1] # last spawn order
	mgr.unit_groups.clear()
	mgr.unit_groups[3] = [ga, gc]
	mgr.unit_groups[7] = []	# empty group must not draw a box
	mgr._refresh_pane()
	var groups := _group_boxes(mgr)
	check("exactly one group box for the non-empty group", groups.size() == 1)
	if groups.size() == 1:
		var box: PanelContainer = groups[0]
		var members := 0
		for c in box.get_child(0).get_children():
			if c.name.begins_with("Row_"):
				members += 1
		check("group box contains both grouped units", members == 2)
		# The two rows of a group must be consecutive children (adjacent).
		var kids: Array = box.get_child(0).get_children()
		var first_idx := -1
		var last_idx := -1
		for i in kids.size():
			if kids[i].name == "Row_%d" % ga.get_instance_id():
				first_idx = i
			elif kids[i].name == "Row_%d" % gc.get_instance_id():
				last_idx = i
		check("grouped unit rows are adjacent", first_idx >= 0 and last_idx >= 0
				and absi(first_idx - last_idx) == 1)
	var headers := _group_headers(mgr)
	check("group header names the group",
			headers.size() == 1 and str(headers[0].text).find("3") != -1)
	check("ungrouped units still listed", _count_rows(mgr) == _alive_count(mgr))
	# A unit in two groups is listed once, under its lowest group.
	mgr.unit_groups[1] = [gc]
	mgr._refresh_pane()
	var gc_rows := 0
	for box in _group_boxes(mgr):
		for c in box.get_child(0).get_children():
			if c.name == "Row_%d" % gc.get_instance_id():
				gc_rows += 1
	check("unit in two groups appears once", gc_rows == 1 and _group_boxes(mgr).size() == 2)
	# Selected rows must be visually distinct, not merely darker text.
	mgr._clear_selection()
	ga.set_selected(true)
	mgr.selection = [ga]
	mgr._refresh_pane()
	var row = _find_row(mgr, ga)
	check("selected row is filled (stylebox override)", row.get_theme_stylebox("normal") != null)
	var sb: StyleBox = row.get_theme_stylebox("normal")
	check("selected row background is opaque and bright",
			sb is StyleBoxFlat and (sb as StyleBoxFlat).bg_color.a > 0.5
			and (sb as StyleBoxFlat).bg_color.v > 0.4)
	check("selected row has a marker prefix", str(row.text).begins_with(mgr.PANE_SELECTED_PREFIX))
	var other = _find_row(mgr, mgr.player_units[5])
	var osb: StyleBox = other.get_theme_stylebox("normal")
	check("unselected row is a plain dark style",
			osb is StyleBoxFlat and (osb as StyleBoxFlat).bg_color.a < 0.9
			and not str(other.text).begins_with(mgr.PANE_SELECTED_PREFIX))
	mgr._clear_selection()
	mgr.unit_groups.clear()
	mgr._refresh_pane()

	# --- drag rectangle (phase 6) ---------------------------------------
	mgr._drag_active = true
	mgr._set_drag_rect(Vector2(10, 20), Vector2(40, 80))
	var pts = mgr._drag_border.points
	check("drag rect is a closed quad", pts.size() == 5)
	check("drag rect axis-aligned",
			pts[0] == Vector2(10, 20) and pts[1] == Vector2(40, 20)
			and pts[2] == Vector2(40, 80) and pts[3] == Vector2(10, 80)
			and pts[4] == pts[0])
	# drag from bottom-right to top-left must produce the same rectangle
	mgr._set_drag_rect(Vector2(40, 80), Vector2(10, 20))
	check("drag rect direction-independent", mgr._drag_border.points[0] == Vector2(10, 20))
	mgr._drag_active = false
	mgr._drag_fill.visible = false
	mgr._drag_border.visible = false

	# --- battle speed controls (phase 6) ---------------------------------
	check("speed defaults to 1x", mgr.battle_speed == 1.0 and not mgr.battle_paused)
	mgr._set_speed(2.0)
	check("speed preset 2x syncs slider",
			mgr.battle_speed == 2.0 and mgr._speed_slider.value == 2.0)
	mgr._change_speed(-100.0)
	check("speed clamps to minimum", mgr.battle_speed == mgr.speed_min)
	mgr._change_speed(100.0)
	check("speed clamps to maximum", mgr.battle_speed == mgr.speed_max)
	mgr._toggle_pause()
	check("pause -> sim scale 0", mgr.get_sim_scale() == 0.0)
	mgr._toggle_pause()
	check("resume -> restores speed", mgr.get_sim_scale() == mgr.battle_speed)
	# Paused combat must be frozen: two adjacent melee units, zero damage while paused.
	mgr.battle_speed = 1.0
	var pa = mgr._spawn_unit("sword", 0, Vector3(0, 0, -2.5))
	var ea = mgr._spawn_unit("sword", 1, Vector3(0, 0, 2.5))
	await get_tree().create_timer(0.5).timeout
	var hp_pa := float(pa.hp)
	var hp_ea := float(ea.hp)
	mgr.battle_paused = true
	await get_tree().create_timer(1.0).timeout
	check("paused combat is frozen", float(pa.hp) == hp_pa and float(ea.hp) == hp_ea)
	mgr._toggle_pause() # resume
	var deadline := 0.0
	while deadline < 4.0 and float(pa.hp) == hp_pa and float(ea.hp) == hp_ea:
		await get_tree().create_timer(0.2).timeout
		deadline += 0.2
	check("resumed combat damages", float(pa.hp) < hp_pa or float(ea.hp) < hp_ea)

	# --- spatial grid vs brute force (phase 6) ---------------------------
	for frame in 30:
		await get_tree().process_frame
	check("grid was built", mgr.sim_grid != null and mgr.sim_grid.count > 0)
	var mismatches := 0
	for probe_u in mgr.player_units:
		if not is_instance_valid(probe_u) or probe_u.dead:
			continue
		var brute: Node3D = null
		var brute_d := 45.0
		for o in mgr._all_units:
			if o == probe_u or not is_instance_valid(o) or o.dead or o.team == probe_u.team:
				continue
			var d = probe_u.global_position.distance_to(o.global_position)
			if d < brute_d:
				brute_d = d
				brute = o
		var via_mgr = mgr.scan_nearest_for(probe_u, brute_d + 0.2)
		# Same nearest unit, or within a skin of it (grid may be one rebuild stale).
		if brute != null:
			var vd = via_mgr.global_position.distance_to(brute.global_position) if via_mgr != null else 999.0
			if via_mgr == null or vd > brute_d + 3.0:
				print("[DIAG] targeting mismatch: %s vs brute=%s (d=%.1f, brute_d=%.1f)" % [
					str(via_mgr), str(brute), vd, brute_d])
				mismatches += 1
	check("grid targeting matches brute force", mismatches == 0)

	await _run_phase7_input_tests()

	print("--------------------------------------------------")
	if fails == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", fails)
	get_tree().quit()


func check(label: String, ok: bool) -> void:
	print(("PASS  " if ok else "FAIL  ") + label)
	if not ok:
		fails += 1


# ---------------------------------------------------------------------------
# Phase 7 input regressions (Tab, Space, mouse wheel, moddable settings).
# Events are injected through the real viewport pipeline so GUI focus handling
# is exercised exactly as it is in play.
# ---------------------------------------------------------------------------
func _run_phase7_input_tests() -> void:
	var vp := get_viewport()
	var cam: Camera3D = _find_camera(mgr.get_tree().get_root())

	# --- settings layer ---------------------------------------------------
	var ud = load("res://scripts/settings.gd")
	ud.ensure_loaded()
	check("settings loaded from data/", ud.getf("camera.wheel_step", -1.0) > 0.0)
	check("settings geti works", ud.geti("input.group_count", -1) == 9)
	check("settings missing key falls back", ud.getf("nope.nope.deep", 7.5) == 7.5)
	var b = ud.parse_binding("ctrl+1")
	check("binding parse ctrl+1", b != null and int(b["keycode"]) == KEY_1
			and (int(b["mask"]) & KEY_MASK_CTRL) != 0)
	check("binding parse named key", ud.parse_binding("space") != null
			and int(ud.parse_binding("space")["keycode"]) == KEY_SPACE)
	check("binding parse rejects garbage", ud.parse_binding("") == null)
	var ev_ctrl := InputEventKey.new()
	ev_ctrl.keycode = KEY_1
	ev_ctrl.ctrl_pressed = true
	check("modifier_held detects ctrl", ud.modifier_held(ev_ctrl, "ctrl"))
	check("modifier_held rejects missing mod", not ud.modifier_held(ev_ctrl, "shift"))
	ud.apply_camera_bindings()
	check("camera actions registered in InputMap",
			InputMap.has_action("camera_forward") and InputMap.has_action("camera_right"))
	# Modding path: change a value at runtime and reload -> manager picks it up.
	var old_radius: float = mgr.click_pick_radius_px
	ud.DATA["ui"]["click_pick_radius_px"] = 137.0
	mgr._load_settings()
	check("manager reloads settings values", mgr.click_pick_radius_px == 137.0)
	ud.DATA["ui"]["click_pick_radius_px"] = old_radius
	mgr._load_settings()

	var pause_btn: Button = mgr._pause_btn
	check("pause button exists", pause_btn != null)

	# --- Space toggles exactly once per press ------------------------------
	# (Double registration came from the focused Button activating on Space in
	# addition to the hotkey handler; UI buttons are FOCUS_NONE now, so no
	# control can hold keyboard focus and steal the key.)
	if pause_btn != null:
		check("UI controls hold no keyboard focus (FOCUS_NONE)", pause_btn.focus_mode == Control.FOCUS_NONE)
	mgr.battle_paused = false
	vp.push_input(_key(KEY_SPACE))
	await get_tree().process_frame
	check("Space pauses once", mgr.battle_paused == true)
	vp.push_input(_key(KEY_SPACE))
	await get_tree().process_frame
	check("Space resumes (no double toggle)", mgr.battle_paused == false)
	# Auto-repeat must not keep toggling.
	var echo := _key(KEY_SPACE)
	echo.echo = true
	vp.push_input(echo)
	await get_tree().process_frame
	check("Space auto-repeat ignored", mgr.battle_paused == false)

	# --- Tab selects all, even while a Button holds keyboard focus ----------
	# (The other half of the regression: force a Button to take focus, which is
	# exactly what happened in play before phase 7.)
	if pause_btn != null:
		pause_btn.focus_mode = Control.FOCUS_ALL
		await get_tree().process_frame
		pause_btn.grab_focus()
		await get_tree().process_frame
		check("a Button holds keyboard focus (regression setup)", pause_btn.has_focus())
	mgr._clear_selection()
	vp.push_input(_key(KEY_TAB))
	await get_tree().process_frame
	check("Tab selects all units", mgr.selection.size() == mgr.player_units.size())

	# --- Mouse wheel scrolls the camera up/down and does not latch ----------
	if cam != null:
		cam._wheel_target = 0.0
		var y0 := cam.global_position.y
		for i in 3:
			vp.push_input(_wheel(MOUSE_BUTTON_WHEEL_UP))
			await get_tree().process_frame
		await get_tree().create_timer(0.5).timeout
		check("wheel up raises the camera", cam.global_position.y > y0 + 1.0)
		var y1 := cam.global_position.y
		for i in 3:
			vp.push_input(_wheel(MOUSE_BUTTON_WHEEL_DOWN))
			await get_tree().process_frame
		await get_tree().create_timer(0.5).timeout
		check("wheel down lowers the camera", cam.global_position.y < y1 - 1.0)
		# No stuck input: with no further events the camera must settle.
		var y2 := cam.global_position.y
		await get_tree().create_timer(0.4).timeout
		check("wheel does not latch (settles)", absf(cam.global_position.y - y2) < 0.5)
		check("wheel input accumulator drained", absf(cam._wheel_target) < 0.1)
		# Middle-drag pans.
		cam._pan_active = true
		cam._pan_target = Vector2.ZERO
		var p0 := cam.global_position
		vp.push_input(_motion(Vector2(120, 60)))
		await get_tree().create_timer(0.5).timeout
		check("middle-drag pans the camera", cam.global_position.distance_to(p0) > 1.0)
		cam._pan_active = false
		cam._pan_target = Vector2.ZERO
		cam.global_position = p0

	# --- Esc / group keys still work through _input ------------------------
	mgr._select_all()
	var n_sel: int = mgr.selection.size()
	vp.push_input(_key(KEY_ESCAPE))
	await get_tree().process_frame
	check("Esc deselects", mgr.selection.size() == 0 and n_sel > 0)
	mgr.unit_groups.clear()
	mgr._select_all()
	mgr._assign_group(4)
	mgr._clear_selection()
	vp.push_input(_key(KEY_4))
	await get_tree().process_frame
	check("group recall key works via _input", mgr.selection.size() > 0)
	mgr._select_group(4)
	vp.push_input(_key_ctrl(KEY_4))
	await get_tree().process_frame
	check("ctrl+group key ungroups via _input", not mgr.unit_groups.has(4))
	mgr.unit_groups.clear()


func _key(kc: int) -> InputEventKey:
	var e := InputEventKey.new()
	e.keycode = kc
	e.pressed = true
	return e


func _key_ctrl(kc: int) -> InputEventKey:
	var e := _key(kc)
	e.ctrl_pressed = true
	return e


func _wheel(b: int) -> InputEventMouseButton:
	var e := InputEventMouseButton.new()
	e.button_index = b
	e.pressed = true
	e.position = Vector2(300, 300)
	e.global_position = Vector2(300, 300)
	return e


func _motion(p: Vector2) -> InputEventMouseMotion:
	var e := InputEventMouseMotion.new()
	e.position = p
	e.global_position = p
	e.relative = Vector2(60, 40)
	return e


func _find_camera(n: Node) -> Camera3D:
	if n is Camera3D:
		return n
	for c in n.get_children():
		var f := _find_camera(c)
		if f != null:
			return f
	return null


func _alive_count(mgr_node) -> int:
	var n := 0
	for u in mgr_node.player_units:
		if is_instance_valid(u) and not u.dead:
			n += 1
	return n


func _count_rows(n: Node) -> int:
	var rows := 0
	for c in n.get_children():
		if c.name.begins_with("Row_"):
			rows += 1
		else:
			rows += _count_rows(c)
	return rows


func _collect_focusable(n: Node) -> bool:
	var found := false
	for c in n.get_children():
		if c is Control and (c as Control).focus_mode != Control.FOCUS_NONE:
			found = true
		if _collect_focusable(c):
			found = true
	return found


func _find_row(n: Node, u) -> Button:
	for c in n.get_children():
		if c.name == "Row_%d" % u.get_instance_id() and c is Button:
			return c
		var f = _find_row(c, u)
		if f != null:
			return f
	return null


func _group_boxes(n: Node) -> Array:
	var out: Array = []
	for c in n.get_children():
		if c is PanelContainer and c.name.begins_with("GroupBox_"):
			out.append(c)
		else:
			out.append_array(_group_boxes(c))
	return out


func _group_headers(n: Node) -> Array:
	var out: Array = []
	for c in n.get_children():
		if c.name.begins_with("GroupHeader_"):
			out.append(c)
		else:
			out.append_array(_group_headers(c))
	return out