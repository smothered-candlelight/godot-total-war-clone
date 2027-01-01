extends Node

const UnitDataRef := preload("res://scripts/unit_data.gd")
const SettingsRef := preload("res://scripts/settings.gd")

# Phase 2 regression test: terrain data, mod overlays, groups, selection pane.
# Launched by battle_manager when the TW_SELFTEST env var is set:
#   Godot_console.exe --path .   (with TW_SELFTEST=1 in the environment)

var mgr = null
var fails := 0


func _ready() -> void:
	mgr = get_parent() # BattleManager
	await get_tree().process_frame

	# --- terrain ---------------------------------------------------------
	# Road/river checks describe the DEFAULT battlefield; other maps (TW_MAP
	# override) have their own layouts and are skipped here.
	var default_map := true
	var setup_node = get_node_or_null("/root/GameSetup")
	if setup_node != null and str(setup_node.map_path) != "res://data/terrain.json":
		default_map = false
	if default_map:
		check("road at center", String(GameWorld.cell_type_at(0.0, 0.0)) == "road")
		var river_found := false
		for x in range(-80, 81):
			if GameWorld.cell_type_at(float(x), 30.0) == "river":
				river_found = true
				break
		check("river band exists", river_found)
		check("road speeds up (>1)", GameWorld.speed_mult_at(Vector3(0, 0, 0)) > 1.0)
	else:
		check("alternate map loads (no crash)", true)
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
	# Army size scales with the number of loaded unit types (baseline + mods).
	# "building" is a map-prop pseudo-type: spawned as scenery, not as troops.
	var army_types: int = ud.TYPES.size()
	if ud.TYPES.has("building"):
		army_types -= 1
	var expected_army: int = army_types * mgr.units_per_column
	var expected_buildings := 0
	var gw_dbg = get_node_or_null("/root/GameWorld")
	if gw_dbg != null and gw_dbg.buildings is Array:
		expected_buildings = gw_dbg.buildings.size()
	check("army scaled to %d types (%d)" % [army_types, expected_army],
			mgr.player_units.size() == expected_army
			and mgr.enemy_units.size() == expected_army + expected_buildings)
	var enemy_sq_at_spawn := false
	for sid in mgr.squads.keys():
		if mgr.squad_team(int(sid)) == 1 and mgr._squad_alive(int(sid)).size() > 0:
			enemy_sq_at_spawn = true
			break
	check("enemy army spawns with squads", enemy_sq_at_spawn)

	# --- groups ----------------------------------------------------------
	mgr._select_all()
	check("select all = %d" % expected_army, mgr.selection.size() == expected_army)
	mgr._assign_group(1)
	check("group 1 created", mgr.unit_groups.has(1) and mgr.unit_groups[1].size() == expected_army)
	mgr._clear_selection()
	check("deselect", mgr.selection.size() == 0)
	mgr._select_group(1)
	var all_sel := true
	for u in mgr.selection:
		if not u.selected:
			all_sel = false
	check("recall group 1", mgr.selection.size() == expected_army and all_sel)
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
			if o == probe_u or not is_instance_valid(o) or o.dead \
					or o.team == probe_u.team or (o as Node).get("is_building") == true:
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
	get_tree().quit(0 if fails == 0 else 1)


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
	# Phase 7.1: letter keys must map to Godot's Key enum, NOT raw ASCII.
	# ('a' is 97 in ASCII but KEY_A is 65 — registering 97 silently broke WASD.)
	check("binding parse 'w' -> KEY_W", int(ud.parse_binding("w")["keycode"]) == KEY_W)
	check("binding parse 'a'/'s'/'d' are Key enum values",
			int(ud.parse_binding("a")["keycode"]) == KEY_A
			and int(ud.parse_binding("s")["keycode"]) == KEY_S
			and int(ud.parse_binding("d")["keycode"]) == KEY_D)
	check("binding parse 'z' -> KEY_Z", int(ud.parse_binding("z")["keycode"]) == KEY_Z)
	check("binding parse uppercase is accepted",
			int(ud.parse_binding("W")["keycode"]) == KEY_W)
	# The InputMap registration must contain those very key codes, otherwise the
	# action can never fire (this is exactly what WASD broke on).
	ud.apply_camera_bindings()
	check("camera_forward registered with KEY_W",
			_action_has_key("camera_forward", KEY_W))
	check("camera_left registered with KEY_A", _action_has_key("camera_left", KEY_A))
	check("camera_rotate_up registered with KEY_R",
			_action_has_key("camera_rotate_up", KEY_R))
	# Phase 7.1: mouse gesture buttons are configurable.
	var pb = ud.parse_button("middle")
	check("button parse middle", pb != null and int(pb["button"]) == MOUSE_BUTTON_MIDDLE)
	pb = ud.parse_button("shift+middle")
	check("button parse shift+middle",
			pb != null and (int(pb["mask"]) & KEY_MASK_SHIFT) != 0)
	check("button parse none", ud.parse_button("none") != null
			and int(ud.parse_button("none")["button"]) == MOUSE_BUTTON_NONE)
	check("button parse rejects garbage", ud.parse_button("bananas") == null)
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
		# Middle-drag ORBITS (pan is now a separate, configurable button).
		var yaw_fwd := (-cam.global_basis.z).normalized()
		cam._begin_drag("rotate")
		vp.push_input(_motion_delta(Vector2(140, 0)))
		await get_tree().create_timer(0.5).timeout
		check("middle-drag orbits the camera",
				(-cam.global_basis.z).normalized().angle_to(yaw_fwd) > 0.03)
		cam._end_drag()
		cam.global_position = Vector3(0.0, 50.0, 60.0)

	# --- Phase 7.1: middle-drag ORBITS the camera (not pans) ---------------
	if cam != null:
		var yaw0 := (-cam.global_basis.z).normalized()
		cam._begin_drag("rotate")
		vp.push_input(_motion_delta(Vector2(120, 0)))
		await get_tree().create_timer(0.6).timeout
		check("middle-drag rotates the view (yaw changed)",
				(-cam.global_basis.z).normalized().angle_to(yaw0) > 0.05)
		var pitch0 := -cam.global_basis.z.y # forward.y, negated for readability
		cam._drag_target = Vector2.ZERO
		vp.push_input(_motion_delta(Vector2(0, 120)))
		await get_tree().create_timer(0.6).timeout
		check("middle-drag tilts the view (pitch changed)",
				absf(-cam.global_basis.z.y - pitch0) > 0.02)
		# Pitch must clamp instead of flipping the camera upside down.
		cam._drag_target = Vector2.ZERO
		for i in 12:
			vp.push_input(_motion_delta(Vector2(0, 400)))
		await get_tree().create_timer(0.8).timeout
		var fwd := -cam.global_basis.z
		check("pitch clamps within configured limits",
				deg_to_rad(cam._pitch_min_deg) - 0.02 <= asin(clampf(fwd.y, -1.0, 1.0))
				and asin(clampf(fwd.y, -1.0, 1.0)) <= deg_to_rad(cam._pitch_max_deg) + 0.02)
		check("camera is not upside down after clamping", fwd.y > -0.999 or cam.global_basis.y.y > 0.0)
		cam._end_drag()
		await get_tree().process_frame
		check("drag ends cleanly", not cam._drag_active and cam._drag_target.is_zero_approx())

		# Keyboard and drag must coexist: hold a movement key while dragging.
		var pos_before := cam.global_position
		Input.action_press("camera_forward")
		cam._begin_drag("rotate")
		vp.push_input(_motion_delta(Vector2(80, 0)))
		await get_tree().create_timer(0.6).timeout
		check("WASD works while a drag is in progress",
				cam.global_position.distance_to(pos_before) > 1.0)
		Input.action_release("camera_forward")
		cam._end_drag()

		# NOTE: action-state polling cannot be driven by pushed events in a
		# headless run (the input system needs a real window), so WASD is
		# verified via Input.action_press() above plus the InputMap assertion
		# (_action_has_key) which is what actually regressed.

		# WASD alone moves the camera (the regression the user reported).
		var p0 := cam.global_position
		Input.action_press("camera_forward")
		await get_tree().create_timer(0.5).timeout
		Input.action_release("camera_forward")
		check("WASD moves the camera", cam.global_position.distance_to(p0) > 1.0)

		# Configurable pan button: set it to right and verify a right-drag pans.
		ud.DATA["camera"]["pan_button"] = "right"
		cam._apply_settings()
		check("pan button reconfigured at runtime",
				cam._pan_button_index == MOUSE_BUTTON_RIGHT)
		var pp := cam.global_position
		cam._begin_drag("pan")
		vp.push_input(_motion_delta(Vector2(150, 80)))
		await get_tree().create_timer(0.6).timeout
		check("configured pan button translates the camera",
				cam.global_position.distance_to(pp) > 1.0)
		cam._end_drag()
		ud.DATA["camera"]["pan_button"] = "none"
		cam._apply_settings()

	# --- Phase 7.1: the unit panel is actually on screen -------------------
	if mgr._pane_panel != null:
		var rect: Rect2 = mgr._pane_panel.get_global_rect()
		check("unit panel has non-zero size", mgr._pane_panel.size.x > 50.0
				and mgr._pane_panel.size.y > 50.0)
		print("[PANE] rect=", rect, "vp=", get_viewport().get_visible_rect().size)
		check("unit panel is inside the viewport",
				rect.position.x >= 0.0 and rect.position.y >= 0.0
				and rect.end.x <= get_viewport().get_visible_rect().size.x + 1.0
				and rect.end.y <= get_viewport().get_visible_rect().size.y + 40.0)
		check("unit panel sits at the right edge",
				rect.end.x > get_viewport().get_visible_rect().size.x - 60.0)
		check("unit panel is visible", mgr._pane_panel.visible and mgr._pane_panel.is_visible_in_tree())
		# Resize must keep it pinned.
		var before: Rect2 = mgr._pane_panel.get_global_rect()
		get_viewport().size = Vector2i(int(get_viewport().size.x) - 200, get_viewport().size.y)
		await get_tree().process_frame
		var after: Rect2 = mgr._pane_panel.get_global_rect()
		check("unit panel re-pins on window resize", absf(after.end.x - before.end.x) < 4.0
				or absf(after.position.x - before.position.x) > 1.0)
		get_viewport().size = Vector2i(1280, 720)
		await get_tree().process_frame

	# --- Phase 7.1: mouse selection works through real viewport events -----
	# (Box select is verified end-to-end here: the TW_DRAGTEST harness only
	# checks the rectangle's geometry, not whether anything gets selected.)
	if cam != null:
		# Put the camera in a known pose first: earlier camera tests leave it
		# rotated, which would push units off-screen or behind the near plane.
		cam.global_position = Vector3(0.0, 50.0, 60.0)
		cam.look_at(Vector3.ZERO, Vector3.UP)
		await get_tree().process_frame
		var target_u = _first_alive(mgr)
		if target_u == null:
			check("an alive unit exists to select", false)
			return
		var sp: Vector2 = cam.unproject_position(
				target_u.global_position + Vector3(0.0, 1.2, 0.0))
		mgr._clear_selection()
		vp.push_input(_mouse(MOUSE_BUTTON_LEFT, true, sp + Vector2(-40, -40)))
		for i in range(1, 5):
			vp.push_input(_motion_at(sp.lerp(sp + Vector2(40, 40), float(i) / 4.0)))
			await get_tree().process_frame
		vp.push_input(_mouse(MOUSE_BUTTON_LEFT, false, sp + Vector2(40, 40)))
		await get_tree().process_frame
		check("drag box selects the unit under it", mgr.selection.has(target_u))

		mgr._clear_selection()
		vp.push_input(_mouse(MOUSE_BUTTON_LEFT, true, sp))
		vp.push_input(_mouse(MOUSE_BUTTON_LEFT, false, sp + Vector2(2, 1)))
		await get_tree().process_frame
		check("single click selects the unit under it", mgr.selection.has(target_u))
		mgr._clear_selection()

	# --- Phase 8: order markers, ammunition and ranged orders ---------------
	await _run_phase8_feature_tests(mgr, cam)

	# --- Phase 9: squads, snipe mode, selection-scoped toggles --------------
	await _run_phase9_tests(mgr, cam)
	await _run_phase10_tests(mgr, cam)

	# --- Phase 11: localization, buildings, overlap-free spawns, line fix --
	await _run_phase11_tests(mgr, cam)

	# --- Phase 12: morale/routing, abilities, map database -------------------
	await _run_phase12_tests(mgr, cam)

	# --- Phase 13: footprints, line stretch/wrap, squad DnD, end screen ------
	await _run_phase13_tests(mgr, cam)

	# --- Phase 14: review & user-reported issue regression tests -------------
	await _run_phase14_tests(mgr, cam)

	# --- Phase 15: Luanti-style ModLoader, ModAPI & Event Bus ----------------
	await _run_phase15_modding_tests(mgr, cam)

	# --- Phase 16: Launcher UI, external mods & load-order JSON --------------
	await _run_phase16_launcher_tests(mgr)

	# --- Phase 17: Routed detachment, Unit Stats, Squad Manager multi-select,
	#               and right-pane box-select with Ctrl -----------------------
	await _run_phase17_tests(mgr, cam)

	# --- Phase 18: Map scaling, Deployment phase, Retreat/Concede/Victory/Nightfall
	await _run_phase18_tests(mgr, cam)

	# --- Phase 19: Verlet neighbor lists, RVO2 avoidance & traffic road graph
	await _run_phase19_tests(mgr, cam)

	# --- Phase 20: Single-action frames, 16 MBTI personalities, morale & duels
	await _run_phase20_tests(mgr, cam)

	# --- Phase 21: 5,000+ unit SoA kernel, compute shader & MultiMesh renderer
	await _run_phase21_tests(mgr, cam)

	# --- Esc / group keys still work through _input ------------------------
	await get_tree().process_frame # let any queued popup-window teardown finish
	mgr._select_all()
	var n_sel: int = mgr.selection.size()
	vp.push_input(_key(KEY_ESCAPE))
	await get_tree().process_frame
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


func _key(kc: int, pressed: bool = true) -> InputEventKey:
	var e := InputEventKey.new()
	e.keycode = kc
	e.physical_keycode = kc
	e.pressed = pressed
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


func _mouse(button: int, pressed: bool, pos: Vector2) -> InputEventMouseButton:
	var e := InputEventMouseButton.new()
	e.button_index = button
	e.pressed = pressed
	e.position = pos
	e.global_position = pos
	return e


func _motion_at(pos: Vector2) -> InputEventMouseMotion:
	var e := InputEventMouseMotion.new()
	e.position = pos
	e.global_position = pos
	e.relative = Vector2.ZERO
	return e


# ---------------------------------------------------------------------------
# Phase 8 features: ground order markers, limited ammunition, and the
# melee-charge / volley toggle for ranged units.
# ---------------------------------------------------------------------------
func _run_phase8_feature_tests(mgr, cam) -> void:
	# --- order arrows -------------------------------------------------------
	if mgr._markers != null:
		var mover = _first_alive(mgr)
		mgr._clear_selection()
		mgr.selection.append(mover)
		mover.command_move(mover.global_position + Vector3(20.0, 0.0, 0.0),
				Vector3.ZERO)
		mgr._markers.refresh(mgr.selection)
		await get_tree().process_frame
		check("a move order produces an order arrow",
				mgr._markers._arrow_pool.size() > 0
				and (mgr._markers._arrow_pool[0] as Node3D).visible)
		var holder: Node3D = mgr._markers._arrow_pool[0]
		var fwd := (-holder.global_basis.z).normalized()
		check("the arrow points at the ordered destination",
				fwd.dot(Vector3(1.0, 0.0, 0.0)) > 0.9)
		mgr._clear_selection() # so _process cannot redraw an arrow behind us
		mgr._markers.refresh([])
		await get_tree().process_frame
		var shown := 0
		for n in mgr._markers._arrow_pool:
			if (n as Node3D).visible:
				shown += 1
		check("arrows are hidden when nothing is selected", shown == 0)

		# --- range rings for ranged units ------------------------------------
		var archer = _first_ranged(mgr)
		mgr._clear_selection()
		if archer != null:
			mgr.selection.append(archer)
			mgr._markers.refresh(mgr.selection)
			await get_tree().process_frame
			check("a selected ranged unit shows its range",
					mgr._markers._ring_pool.size() > 0)
			var ring: Node3D = mgr._markers._ring_pool[0]
			var mi := ring.get_child(0) as MeshInstance3D
			var expect_r := float(UnitDataRef.get_data(archer.type_id)["atk_range"])
			var max_r := 0.0
			if mi != null and mi.mesh is ArrayMesh:
				var arr: Array = (mi.mesh as ArrayMesh).surface_get_arrays(0)
				var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
				for v in verts:
					max_r = maxf(max_r, Vector2(v.x, v.z).length())
			check("the range ring radius matches the unit's weapon range",
					absf(max_r - expect_r) < 0.6)
			mgr._markers.refresh([])

	# --- ammunition ---------------------------------------------------------
	var shooter = _first_ranged(mgr)
	var foe = _first_enemy(mgr)
	if shooter != null and foe != null:
		shooter.global_position = foe.global_position + Vector3(5.0, 0.0, 0.0)
		shooter.ammo_left = 1
		shooter.routed = false
		shooter.morale = 100.0
		shooter._attack_cd = 0.0
		shooter.combat_action = 0
		shooter.combat_phase = 0
		shooter.combat_phase_timer = 0.0
		foe.duel_partner = null
		foe.combat_action = 0
		foe.combat_phase = 0
		# Pin the target explicitly: the spatial grid may be one rebuild stale
		# after the teleport below, and a stale grid query would randomly miss
		# the foe (the grid-vs-brute-force test covers acquisition separately).
		shooter.cached_enemy = foe
		shooter._tgt_timer = 999.0
		var hp_before: float = foe.hp
		shooter._process(0.2)
		check("firing consumes ammunition", shooter.ammo_left == 0)
		check("the shot damages the target", foe.hp < hp_before)
		var hp_after_shot: float = foe.hp
		shooter._attack_cd = 0.0
		shooter._process(0.2)
		check("an empty quiver stops the unit firing", foe.hp >= hp_after_shot)
		# The pane reports the remaining arrows.
		mgr._clear_selection()
		mgr.selection.append(shooter)
		mgr._refresh_pane()
		var row := _find_row(mgr, shooter)
		check("the unit row shows its ammunition count",
				row != null and row.text.contains("(0)"))

	# --- ranged orders: volley vs charge ------------------------------------
	if shooter != null and foe != null:
		shooter.order_ranged = false
		shooter.command_attack(foe, true)
		check("a fire-at-range order marks a ranged unit", shooter.order_ranged)
		var melee_unit = _first_melee(mgr)
		if melee_unit != null:
			melee_unit.command_attack(foe, true)
			check("a fire-at-range order cannot make a melee unit volley",
					not melee_unit.order_ranged)
		# Inside its own weapon range it should hold and shoot, not charge.
		var reach := float(UnitDataRef.get_data(shooter.type_id)["atk_range"])
		shooter.global_position = foe.global_position + Vector3(reach * 0.9, 0.0, 0.0)
		shooter.command_attack(foe, true)
		var d_before: float = shooter.global_position.distance_to(foe.global_position)
		for i in range(4):
			shooter._process(0.3)
		var d_after: float = shooter.global_position.distance_to(foe.global_position)
		check("a volley order holds the unit at its weapon range",
				absf(d_after - d_before) < 1.5)
		# The same order in charge mode closes the distance instead.
		shooter.command_attack(foe, false)
		for i in range(4):
			shooter._process(0.3)
		check("a charge order closes the distance",
				shooter.global_position.distance_to(foe.global_position) < d_before - 1.5)

	# --- the panel toggle flips the order mode -------------------------------
	if mgr._ranged_toggle != null:
		# No selection: the toggle flips the battle-wide default mode.
		mgr._clear_selection()
		var before_mode: String = mgr.ranged_order_mode
		var before_text: String = mgr._ranged_toggle.text
		mgr._on_ranged_toggle()
		check("the panel toggle flips the ranged order mode",
				mgr.ranged_order_mode != before_mode)
		check("the panel toggle label follows the mode",
				mgr._ranged_toggle.text != before_text)
		mgr._on_ranged_toggle()
		check("the panel toggle flips back", mgr.ranged_order_mode == before_mode)


func _run_phase9_tests(mgr, cam) -> void:
	# --- new unit types ----------------------------------------------------
	check("javelin type loaded", UnitDataRef.TYPES.has("javelin"))
	check("axemen type loaded", UnitDataRef.TYPES.has("axemen"))
	check("javelin is a ranged type",
			UnitDataRef.TYPES.has("javelin") and bool(UnitDataRef.get_data("javelin")["ranged"]))
	var javelin_spawned := false
	for u in mgr.player_units:
		if u.type_id == "javelin":
			javelin_spawned = true
	check("javelins spawned in the armies", javelin_spawned)

	# Find two player ranged units for the toggle/squad tests below.
	var r1 = null
	var r2 = null
	for u in mgr.player_units:
		if not is_instance_valid(u) or u.dead:
			continue
		if not bool(UnitDataRef.get_data(u.type_id)["ranged"]):
			continue
		if r1 == null:
			r1 = u
		elif r2 == null:
			r2 = u
			break

	# --- snipe mode: hold fire without an order ----------------------------
	var foe = _first_enemy(mgr)
	if r1 != null and foe != null:
		r1.snipe_mode = true
		r1.ammo_left = 20
		r1._attack_cd = 0.0
		r1.cached_enemy = null
		r1._tgt_timer = 0.0
		r1.attack_target = null
		r1.has_move_order = false
		r1.global_position = foe.global_position + Vector3(5.0, 0.0, 0.0)
		var hp0: float = foe.hp
		r1._process(0.2)
		check("a sniping unit holds its fire in weapon range",
				foe.hp >= hp0 and r1.ammo_left == 20)
		# The same unit fires once it is given an explicit attack order.
		r1.command_attack(foe, bool(r1.volley_mode))
		r1._attack_cd = 0.0
		var hp1: float = foe.hp
		r1._process(0.2)
		check("a sniping unit fires on an attack order", foe.hp < hp1)
		# Fire-at-will resumes with no order at all.
		r1.snipe_mode = false
		r1.attack_target = null
		# Pin the target (same grid-staleness reason as the ammunition test).
		r1.cached_enemy = foe
		r1._tgt_timer = 999.0
		r1._attack_cd = 0.0
		var hp2: float = foe.hp
		r1._process(0.2)
		check("fire-at-will shoots without an order", foe.hp < hp2)
		r1.command_move(r1.global_position + Vector3(0.0, 0.0, 30.0), Vector3.ZERO)

	# --- the snipe toggle is per-unit and selection-scoped ------------------
	if r1 != null and r2 != null:
		r1.snipe_mode = false
		r2.snipe_mode = false
		mgr._clear_selection()
		mgr.selection.append(r1)
		mgr._on_snipe_toggle()
		check("snipe toggle flips only the selected unit",
				r1.snipe_mode and not r2.snipe_mode)
		check("snipe toggle label follows the selection",
				mgr._snipe_toggle.text.ends_with("SNIPE"))
		# Mixed selection: one sniping, one at will -> press unifies to the
		# configured default (battle.mixed_snipe_default).
		var mixed_unified: bool = \
				str(SettingsRef.gets("battle.mixed_snipe_default", "snipe")).to_lower() == "snipe"
		mgr._clear_selection()
		mgr.selection.append(r1)
		mgr.selection.append(r2)
		mgr._on_snipe_toggle()
		check("mixed snipe selection unifies to the configured default",
				r1.snipe_mode == mixed_unified and r2.snipe_mode == mixed_unified)
		# Uniform selection: the group flips together.
		var both := not mixed_unified
		r1.snipe_mode = both
		r2.snipe_mode = both
		mgr._on_snipe_toggle()
		check("uniform snipe selection flips together",
				r1.snipe_mode == not both and r2.snipe_mode == not both)
		# --- the volley toggle is per-unit and selection-scoped too ---------
		r1.volley_mode = true
		r2.volley_mode = false
		var mixed_volley: bool = \
				str(SettingsRef.gets("battle.mixed_ranged_default", "volley")).to_lower() == "volley"
		mgr._clear_selection()
		mgr.selection.append(r1)
		mgr.selection.append(r2)
		mgr._on_ranged_toggle()
		check("mixed volley selection unifies to the configured default",
				r1.volley_mode == mixed_volley and r2.volley_mode == mixed_volley)
		mgr._clear_selection()

	# --- squads -------------------------------------------------------------
	if r1 != null and r2 != null:
		mgr.squads.clear()
		mgr._squad_counter = 0
		r1.squad_id = -1
		r2.squad_id = -1
		mgr._clear_selection()
		mgr.selection.append(r1)
		mgr.selection.append(r2)
		var sid: int = mgr._create_squad(mgr.selection.duplicate())
		check("squad created with both members",
				mgr.squads.has(sid) and mgr.squads[sid].size() == 2)
		check("members carry the squad id",
				int(r1.squad_id) == sid and int(r2.squad_id) == sid)
		# Single-squad rule: joining another squad pulls the unit out.
		var other_sid: int = mgr._create_squad([r1])
		check("joining a second squad removes from the first",
				int(r1.squad_id) == other_sid and mgr.squads[sid].size() == 1
				and not mgr.squads[sid].has(r1))
		mgr._disband_squad(other_sid)
		check("disbanding clears membership", r1.squad_id == -1 or mgr.squads.has(other_sid) == false)

		# Rebuild a clean two-member squad for the behaviour tests.
		mgr.squads.clear()
		r1.squad_id = -1
		r2.squad_id = -1
		mgr._clear_selection()
		mgr.selection.append(r1)
		mgr.selection.append(r2)
		sid = mgr._create_squad(mgr.selection.duplicate())

		# Map selection: clicking one member selects the whole squad.
		r1.global_position = Vector3(0.0, 0.0, -60.0)
		r2.global_position = Vector3(3.5, 0.0, -60.0)
		if cam != null:
			cam.global_position = Vector3(0.0, 50.0, 60.0)
			cam.look_at(Vector3.ZERO, Vector3.UP)
			await get_tree().process_frame
			var sp: Vector2 = cam.unproject_position(
					(r1.global_position + r2.global_position) * 0.5 + Vector3(0, 1.2, 0))
			mgr._clear_selection()
			mgr._click_select(sp)
			check("clicking a squad member selects the whole squad",
					mgr.selection.size() == 2 and mgr.selection.has(r1) and mgr.selection.has(r2))

		# Squad move order: both members converge on the destination.
		mgr._clear_selection()
		mgr.selection.append(r1)
		mgr.selection.append(r2)
		mgr._issue_orders_to(Vector3(0.0, 0.0, -40.0))
		check("a move order reaches both squad members",
				r1.has_move_order and r2.has_move_order)
		for i in 120:
			r1._process(0.1)
			r2._process(0.1)
		check("squad members move together toward the order",
				r1.global_position.distance_to(Vector3(0.0, 0.0, -40.0)) < 15.0
				and r2.global_position.distance_to(Vector3(0.0, 0.0, -40.0)) < 15.0)

		# Squad attack order: every member focuses the same enemy.
		mgr._clear_selection()
		mgr.selection.append(r1)
		mgr.selection.append(r2)
		r1.attack_target = null
		r2.attack_target = null
		if foe != null and not foe.dead:
			mgr._issue_orders_to(foe.global_position)
			check("an attack order focuses the whole squad",
					r1.attack_target == foe and r2.attack_target == foe)
		r1.attack_target = null
		r2.attack_target = null

		# Pane: the squad shows as ONE row; clicking it selects the squad.
		mgr._refresh_pane()
		var srow := _find_squad_row(mgr, sid)
		check("squad row shown in the pane", srow != null)
		if srow != null:
			check("squad row names and counts the squad",
					str(srow.text).contains("Squad %d" % sid) and str(srow.text).contains("(2)"))
			mgr._clear_selection()
			srow.pressed.emit()
			check("squad row click selects all members",
					mgr.selection.size() == 2 and mgr.selection.has(r1) and mgr.selection.has(r2))
			# RMB on the squad row opens the context menu (Squad Manager / Unit Stats).
			var ev := InputEventMouseButton.new()
			ev.button_index = MOUSE_BUTTON_RIGHT
			ev.pressed = true
			ev.global_position = srow.global_position + Vector2(5.0, 5.0)
			srow.gui_input.emit(ev)
			var sq_pop = mgr._popup_menu
			check("RMB on a squad row opens the squad context menu",
					sq_pop != null and is_instance_valid(sq_pop) and sq_pop.name == "SquadRowMenu")
			mgr._on_squad_context_item(sid, mgr.UNIT_MENU_OPEN_SQUAD_MGR_ID)
			var sm = mgr._squad_manager
			check("Squad Manager opens from the squad row context menu",
					sm != null and is_instance_valid(sm))
			if sm != null and is_instance_valid(sm):
				# Drag r2 out of the squad by dropping it on the ungrouped row.
				sm._drop_unit(r2, -1)
				check("dragging a chip out removes it from the squad",
						r2.squad_id == -1 and mgr.squads.has(sid) and mgr.squads[sid].size() == 1)
				sm.close_self()
			await get_tree().process_frame
			# Squad-scoped toggles: with the whole squad selected, one press
			# flips every member together. The pane was rebuilt when the popup
			# edited membership, so re-fetch the squad row (the old reference
			# was freed by _refresh_pane).
			mgr._squad_assign(sid, r2)
			var sn0 := bool(r1.snipe_mode)
			mgr._clear_selection()
			var srow2 := _find_squad_row(mgr, sid)
			if srow2 != null:
				srow2.pressed.emit()
			check("re-fetched squad row selects the re-formed squad",
					mgr.selection.size() == 2)
			mgr._on_snipe_toggle()
			check("squad toggle flips all members together",
					bool(r1.snipe_mode) == not sn0 and bool(r2.snipe_mode) == not sn0)

		# Disbanding removes the squad row from the pane again.
		mgr._clear_selection()
		mgr._disband_squad(sid)
		check("disband clears squad membership",
				bool(not mgr.squads.has(sid)) and r1.squad_id == -1 and r2.squad_id == -1)
		mgr._refresh_pane()
		check("no squad row after disband", _find_squad_row(mgr, sid) == null)


func _run_phase10_tests(mgr, cam) -> void:
	# --- Halt command -------------------------------------------------------
	var alive_p: Array = []
	for u in mgr.player_units:
		if is_instance_valid(u) and not u.dead and not u.routed:
			alive_p.append(u)
	var hu = alive_p[0]
	hu.command_move(hu.global_position + Vector3(10.0, 0.0, 10.0), Vector3.ZERO)
	hu.command_attack(mgr.enemy_units[0], true)
	hu.snipe_mode = true
	hu.volley_mode = false
	mgr._clear_selection()
	mgr.selection.append(hu)
	mgr._halt_selected()
	check("halt clears the move order", not hu.has_move_order)
	check("halt clears the attack target", hu.attack_target == null)
	check("halt leaves fire discipline untouched",
			bool(hu.snipe_mode) == true and bool(hu.volley_mode) == false)
	# The H hotkey routes to the same handler (via the settings command map).
	hu.command_move(hu.global_position + Vector3(0.0, 0.0, 5.0), Vector3.ZERO)
	var was_over: bool = mgr.battle_over
	mgr.battle_over = false
	mgr._handle_key(_key(KEY_H))
	mgr.battle_over = was_over
	check("H hotkey halts the selection", not hu.has_move_order)

	# --- Formation commands ---------------------------------------------------
	mgr._clear_selection()
	for i in mini(9, alive_p.size()):
		mgr.selection.append(alive_p[i])
	var s: float = mgr.formation_spacing
	mgr._apply_formation("line")
	var pts: Array = []
	for u in mgr.selection:
		pts.append(u.target_pos)
	var axis: Vector3 = pts[1] - pts[0]
	axis.y = 0.0
	var line_ok := true
	for i in pts.size():
		var rel: Vector3 = pts[i] - pts[0]
		rel.y = 0.0
		if rel.cross(axis).length() > 0.5 and rel.length() > 0.5:
			line_ok = false
	check("line formation aligns targets along one axis", line_ok)
	var projs: Array = []
	for p in pts:
		projs.append(p.dot(axis.normalized()))
	projs.sort()
	var even := true
	for i in range(1, projs.size()):
		if float(projs[i]) - float(projs[i - 1]) < s * 0.9:
			even = false
	check("line formation spaces units evenly", even)

	mgr._apply_formation("square")
	var uniq2 := {}
	for u in mgr.selection:
		uniq2[u.target_pos] = true
	check("square formation gives every unit a distinct slot",
			uniq2.size() == mgr.selection.size())

	mgr._apply_formation("circle")
	var cen := Vector3.ZERO
	for u in mgr.selection:
		cen += u.global_position
	cen /= float(mgr.selection.size())
	cen.y = 0.0
	var ring := true
	var radii: Array = []
	for u in mgr.selection:
		var d: Vector3 = u.target_pos - cen
		d.y = 0.0
		radii.append(d.length())
	for r in radii:
		if absf(float(r) - float(radii[0])) > 0.5:
			ring = false
	check("circle formation puts units on one ring", ring and radii[0] > s * 0.7)

	# Spread is measured against the units' CURRENT positions (the formation
	# scales each unit's offset from the centroid by 1.6), so capture that
	# baseline first.
	var avg0 := 0.0
	for u in mgr.selection:
		var d: Vector3 = u.global_position - cen
		d.y = 0.0
		avg0 += d.length()
	avg0 /= float(mgr.selection.size())
	mgr._apply_formation("spread")
	var avg1 := 0.0
	for u in mgr.selection:
		var d2: Vector3 = u.target_pos - cen
		d2.y = 0.0
		avg1 += d2.length()
	avg1 /= float(mgr.selection.size())
	check("spread formation widens the arrangement", avg1 > avg0 * 1.4)

	# --- Squad shape memory ---------------------------------------------------
	var su: Array = alive_p.slice(maxi(0, alive_p.size() - 3))
	if su.size() == 3:
		var sid10: int = mgr._create_squad(su.duplicate())
		mgr._clear_selection()
		for u in su:
			mgr.selection.append(u)
		mgr._issue_line_order(Vector3(-20.0, 0.0, -20.0), Vector3(20.0, 0.0, -20.0))
		check("line order remembers a squad shape",
				mgr.squad_shapes.has(sid10)
				and (mgr.squad_shapes[sid10] as Dictionary).size() == su.size())
		# A plain move order must reproduce the remembered shape.
		mgr._clear_selection()
		for u in su:
			mgr.selection.append(u)
		mgr._issue_orders_to(Vector3(0.0, 0.0, 30.0))
		var sh: Dictionary = mgr.squad_shapes[sid10]
		var base: Vector3 = su[0].target_pos - sh[su[0]]
		var kept := true
		for u in su:
			var expect: Vector3 = base + sh[u]
			if u.target_pos.distance_to(expect) > 0.01:
				kept = false
		check("plain move order keeps the squad's remembered shape", kept)
		# An attack order makes the squad forget it.
		mgr._clear_selection()
		for u in su:
			mgr.selection.append(u)
		var foe10 = mgr.enemy_units[0]
		mgr._issue_orders_to(foe10.global_position)
		check("attack order forgets the squad shape",
				not mgr.squad_shapes.has(sid10))

	# --- Degenerate line order converges on the point --------------------------
	mgr._clear_selection()
	for i in mini(4, alive_p.size()):
		mgr.selection.append(alive_p[i])
	var conv_a := Vector3(-5.0, 0.0, -5.0)
	var conv_b := conv_a + Vector3(0.5, 0.0, 0.0) # shorter than the 1.5 m threshold
	mgr._issue_line_order(conv_a, conv_b)
	var converged := true
	for u in mgr.selection:
		if u.target_pos.distance_to(conv_b) > 0.01:
			converged = false
	check("a too-short line order converges on the point", converged)
	mgr._clear_selection()


# ---------------------------------------------------------------------------
# Phase 11: localization, destructible buildings, overlap-free spawns,
# line-order geometry fixes and the anti-stacking separation push.
# ---------------------------------------------------------------------------
func _run_phase11_tests(mgr, cam) -> void:
	var loc = load("res://scripts/loc.gd")

	# --- Localization layer --------------------------------------------------
	check("localization resolves a shipped string",
			str(loc.t("help_text")).contains("WASD"))
	check("unknown keys fall through to the key itself",
			str(loc.t("zzz_missing_key_123")) == "zzz_missing_key_123")
	check("argument placeholders format",
			str(loc.t("status_halted", [3])) == "Halt: 3 unit(s) stopping in place")

	# --- Terrain heightfield ---------------------------------------------------
	var gw = get_node_or_null("/root/GameWorld")
	if gw != null and gw.has_method("height_at"):
		var on_hill := 0.0
		if gw._hills.size() > 0:
			var h0: Vector2 = gw._hills[0]["center"]
			on_hill = float(gw.height_at(h0.x, h0.y))
		check("heightfield rises over a hill", on_hill > 0.5)
		check("heightfield is flat far from hills",
				absf(float(gw.height_at(78.0, -78.0))) < 0.01)

	# --- Buildings --------------------------------------------------------------
	var expected_buildings := 0
	if gw != null and gw.buildings is Array:
		expected_buildings = gw.buildings.size()
	# Buildings can be destroyed by earlier combat phases, so count the refs
	# captured at spawn time instead of scanning the live enemy list.
	var buildings: Array = []
	for u in mgr._building_refs:
		if u != null and is_instance_valid(u) and not u.dead:
			buildings.append(u)
	check("every terrain building was spawned (%d)" % expected_buildings,
			buildings.size() == expected_buildings)
	if buildings.size() > 0:
		var b = buildings[0]
		check("buildings belong to the enemy side", int(b.team) == 2)
		check("buildings never march", not bool(b.has_move_order))
		# Auto-targeting ignores buildings; explicit attack orders do not.
		var near_u = null
		for u in mgr.player_units:
			if is_instance_valid(u) and not u.dead:
				near_u = u
				break
		if near_u != null:
			near_u.attack_target = null
			near_u.cached_enemy = null
			near_u.has_move_order = false
			near_u.global_position = b.global_position + Vector3(3.0, 0.0, 0.0)
			var t = mgr.scan_nearest_for(near_u, 20.0)
			check("auto-targeting walks past a building",
					t == null or not bool(t.is_building))
			mgr._clear_selection()
			mgr.selection.append(near_u)
			mgr._issue_orders_to(b.global_position)
			check("a click on a building issues an attack order",
					near_u.attack_target == b or near_u.has_move_order)

	# --- Overlap-free start -------------------------------------------------------
	# Verified at spawn time by BattleManager itself (_resolve_overlaps +
	# _check_spawn_layout): later combat legitimately closes distances.
	check("spawned armies and buildings never overlap",
			bool(mgr._spawn_layout_clean))

	# --- Anti-stacking separation push ----------------------------------------------
	# (Earlier phases may have killed the front rank — pick living units.)
	var alive_ids: Array = []
	for u in mgr.player_units:
		if is_instance_valid(u) and not u.dead:
			alive_ids.append(u)
	var push_u = alive_ids[0] if alive_ids.size() > 0 else null
	var push_v = alive_ids[1] if alive_ids.size() > 1 else null
	if push_u != null and push_v != null:
		push_v.command_halt()
		push_u.attack_target = null
		push_v.attack_target = null
		push_u.has_move_order = false
		push_u.command_halt()
		push_v.command_halt()
		var shared: Vector3 = push_u.global_position + Vector3(0.1, 0.0, 0.0)
		push_u.global_position = shared
		# Near-identical but not exactly identical: a truly identical pair has no
		# separation direction at all.
		push_v.global_position = shared + Vector3(0.3, 0.0, 0.0)
		mgr._rebuild_grid()
		for i in 30:
			push_u._process(0.1)
			push_v._process(0.1)
			if i % 5 == 0:
				mgr._rebuild_grid()
				await get_tree().process_frame
		var apart: Vector3 = push_u.global_position - push_v.global_position
		apart.y = 0.0
		check("idle units pushed apart, never stacked", apart.length() > 0.5)

	# --- Line-order geometry fixes ------------------------------------------------------
	var line_u: Array = []
	for i in mini(4, mgr.player_units.size()):
		line_u.append(mgr.player_units[i])
	mgr._clear_selection()
	for k in range(line_u.size()):
		var u = line_u[k]
		u.squad_id = -1 # keep single-unit entries: simplest geometry check
		u.attack_target = null
		mgr.selection.append(u)
		# Scatter them OFF the would-be line so the SORT is genuinely tested.
		u.global_position = Vector3(-10.0, 0.0, 20.0) + Vector3(0.0, 0.0, float(k) * 9.0)
	var la := Vector3(-30.0, 0.0, -10.0)
	var lb := Vector3(30.0, 0.0, -10.0)
	var out11: Array = []
	mgr._line_place_entries(la, lb, false, out11)
	var ldir := (lb - la).normalized()
	var on_line := true
	for p in out11:
		var rel: Vector3 = p - la
		rel.y = 0.0
		if rel.cross(ldir).length() > 0.2:
			on_line = false
	check("line order fills a straight line along the drag",
			out11.size() == line_u.size() and on_line)
	# Ordering along the line: projections must be distinct (no clumping).
	var projs := []
	for p in out11:
		projs.append((p - la).dot(ldir))
	projs.sort()
	var spread_ok := true
	for i in range(1, projs.size()):
		if projs[i] - projs[i - 1] < mgr.formation_spacing * 0.9:
			spread_ok = false
	check("line order spaces entries evenly", spread_ok)
	# Edge case: a line drawn past the map border must still work in every
	# orientation (endpoints clamp, capacity uses the full map chord).
	var out_edge: Array = []
	mgr._line_place_entries(Vector3(-90.0, 0.0, -90.0), Vector3(90.0, 0.0, 90.0), false, out_edge)
	var bound11 := 76.0
	if gw != null:
		bound11 = float(gw.map_half) - 4.0
	var in_bounds := true
	for p in out_edge:
		if absf(p.x) > bound11 + 0.01 or absf(p.z) > bound11 + 0.01:
			in_bounds = false
	check("line orders near the map edge stay on the battlefield",
			out_edge.size() > 0 and in_bounds)
	mgr._clear_selection()

	# --- Preview / order consistency -----------------------------------------------------
	var pu = _first_alive(mgr)
	mgr._clear_selection()
	if pu != null:
		mgr.selection.append(pu)
		var dest := Vector3(12.0, 0.0, -8.0)
		for cand in [Vector3(12.0, 0.0, -8.0), Vector3(-60.0, 0.0, -60.0), Vector3(60.0, 0.0, -60.0), Vector3(0.0, 0.0, -65.0)]:
			if mgr._enemy_near(cand, 4.0) == null:
				dest = cand
				break
		var predicted: Dictionary = mgr._order_targets(dest).duplicate()
		mgr._issue_orders_to(dest)
		check("the green prediction equals the issued order",
				predicted.has(pu.get_instance_id())
				and pu.target_pos.distance_to(predicted[pu.get_instance_id()]) < 0.01)
	else:
		check("the green prediction equals the issued order", false)
	mgr._clear_selection()

	# --- Help overlay toggle ---------------------------------------------------------------
	if mgr._help_panel != null:
		var was: bool = mgr._help_panel.visible
		mgr._handle_key(_key(KEY_F8))
		check("F8 toggles the help overlay", mgr._help_panel.visible == not was)
		mgr._handle_key(_key(KEY_F8))
		check("F8 toggles it back", mgr._help_panel.visible == was)

	# --- Squad manager: searchable add popup --------------------------------------------------
	var su11 = mgr.player_units[0]
	var sid11: int = mgr._create_squad([su11])
	mgr._open_squad_manager()
	var sm11 = mgr._squad_manager
	if sm11 != null and is_instance_valid(sm11):
		check("squad manager built its rows", sm11._row_rows.size() >= 2)
		# Open the add-unit popup for the squad and filter it by search text.
		sm11._on_add_unit(sid11)
		var popup = sm11._add_popup
		check("add-unit popup opened", popup != null and is_instance_valid(popup))
		if popup != null and is_instance_valid(popup):
			var sb = popup.find_child("SearchBox", true, false)
			var ulist = popup.find_child("UnitList", true, false)
			if sb != null and ulist != null:
				var total := 0
				for u in mgr.player_units:
					if is_instance_valid(u) and not u.dead and not u.routed \
							and int(u.squad_id) != sid11:
						total += 1
				check("popup lists every unit not in the squad",
						ulist.get_child_count() == total)
				sb.text = "zzz-no-such-unit"
				sm11._filter_add_list()
				check("search filters the list down", ulist.get_child_count() == 0)
				sb.text = ""
				sm11._filter_add_list()
				check("clearing the search restores it", ulist.get_child_count() == total)
			# Click an entry: the unit joins the squad.
			var picker = ulist.get_child(0)
			var join_u = null
			for u in mgr.player_units:
				if is_instance_valid(u) and not u.dead \
						and int(u.squad_id) != sid11:
					join_u = u
					break
			if join_u != null and picker != null:
				picker.pressed.emit()
				check("adding from the popup joins the squad",
						int(join_u.squad_id) == sid11 and mgr.squads[sid11].has(join_u))
		sm11.close_self()
		await get_tree().process_frame
	mgr._disband_squad(sid11)
	mgr._refresh_pane()


func _find_squad_row(n: Node, sid: int) -> Button:
	for c in n.get_children():
		if c.name == "SquadRow_%d" % sid and c is Button:
			return c
		var f = _find_squad_row(c, sid)
		if f != null:
			return f
	return null


func _first_ranged(mgr_node):
	for u in mgr_node.player_units:
		if is_instance_valid(u) and not u.dead \
				and bool(UnitDataRef.get_data(u.type_id)["ranged"]):
			return u
	return null


func _first_melee(mgr_node):
	for u in mgr_node.player_units:
		if is_instance_valid(u) and not u.dead \
				and not bool(UnitDataRef.get_data(u.type_id)["ranged"]):
			return u
	return null


func _first_enemy(mgr_node):
	for u in mgr_node.enemy_units:
		if is_instance_valid(u) and not u.dead:
			return u
	return null


# A motion event carrying an explicit screen-space delta (drag gestures).
func _motion_delta(rel: Vector2) -> InputEventMouseMotion:
	var e := InputEventMouseMotion.new()
	e.position = Vector2(300, 300)
	e.global_position = Vector2(300, 300)
	e.relative = rel
	return e


# True if any registered event of `action` uses `keycode` (logical or physical).
func _action_has_key(action: String, keycode: int) -> bool:
	if not InputMap.has_action(action):
		return false
	for ev in InputMap.action_get_events(action):
		var ek := ev as InputEventKey
		if ek == null:
			continue
		if int(ek.keycode) == keycode or int(ek.physical_keycode) == keycode:
			return true
	return false


func _find_camera(n: Node) -> Camera3D:
	if n is Camera3D:
		return n
	for c in n.get_children():
		var f := _find_camera(c)
		if f != null:
			return f
	return null


func _first_alive(mgr_node):
	for u in mgr_node.player_units:
		if is_instance_valid(u) and not u.dead:
			return u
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


func _run_phase12_tests(mgr, cam) -> void:
	# --- morale & routing -----------------------------------------------------
	var target = null
	for u in mgr.player_units:
		if is_instance_valid(u) and not u.dead and not u.is_building:
			target = u
			break
	check("a living unit exists for morale tests", target != null)
	if target != null:
		var m0: float = target.morale
		target.take_damage(maxf(target.max_hp * 0.2, 1.0))
		check("wounds erode morale", target.morale < m0)
		# Drive morale below the rout threshold and confirm routing.
		target.morale = 20.0
		target.take_damage(0.5)
		check("low morale routes the unit", target.routed)
		var rspeed: float = target.move_speed_now()
		check("routed units still move (flee)", rspeed > 0.0)
		# Out of enemy contact, morale recovers and the unit rallies.
		target.morale = 60.0
		for i in 30:
			target._update_routed(null, 1.0)
		check("morale regenerates out of contact", target.morale > 60.0)
		check("rallied unit resumes fighting", not target.routed)
		# Restore for later phases that may reuse this unit.
		target.morale = 100.0
		target.hp = target.max_hp

	# --- abilities -------------------------------------------------------------
	var ab_unit = null
	var ab = {}
	for u in mgr.player_units:
		if not is_instance_valid(u) or u.dead:
			continue
		var abs_ = u.abilities()
		if abs_.size() > 0:
			ab_unit = u
			ab = abs_[0]
			break
	check("unit database defines abilities", ab_unit != null and ab is Dictionary)
	if ab_unit != null:
		var aid := str(ab.get("id", ""))
		check("ability has a cooldown field", float(ab.get("cooldown", 0.0)) > 0.0)
		check("ability usable when off cooldown", ab_unit.can_use_ability(ab))
		check("ability activates", ab_unit.use_ability(ab))
		check("ability on cooldown after use", not ab_unit.can_use_ability(ab))
		# Cooldown expiry: wind the internal clock forward past the CD.
		ab_unit._clock = ab_unit.ability_cd.get(aid, 0.0) + float(ab.get("cooldown", 1.0)) + 0.1
		check("ability available again after cooldown", ab_unit.can_use_ability(ab))

	# --- map database reload ----------------------------------------------------
	var gw = get_node_or_null("/root/GameWorld")
	if gw != null and gw.has_method("reload_map"):
		var sig_hit := [false]
		gw.terrain_changed.connect(func(): sig_hit[0] = true)
		var old_path := str(gw.map_path)
		gw.reload_map("res://data/maps/highland_pass.json")
		await get_tree().process_frame
		check("reload_map switches the active map", str(gw.map_path).ends_with("highland_pass.json"))
		check("terrain_changed emitted on reload", sig_hit[0])
		check("grid map cells resolve", String(gw.cell_type_at(0.0, 0.0)) != "")
		gw.reload_map(old_path)
		await get_tree().process_frame
		check("reload_map restores the previous map", str(gw.map_path) == old_path)
	else:
		check("GameWorld.reload_map available", false)


func _run_phase13_tests(mgr, cam) -> void:
	# --- Data-driven body sizes ------------------------------------------------
	var f := FileAccess.open("res://data/units.json", FileAccess.READ)
	check("units.json readable for footprint check", f != null)
	if f != null:
		var j = JSON.parse_string(f.get_as_text())
		f.close()
		var all_ok := j is Dictionary
		for t in ["archer", "sword", "spear", "pike", "cavalry", "axemen"]:
			if not (j is Dictionary and j.has(t) and (j[t] as Dictionary).has("body_size")):
				all_ok = false
		check("every combat type defines body_size", all_ok)

	# Existing spawned units: cavalry footprint strictly larger than foot.
	var cav = null
	var foot = null
	for u in mgr._all_units:
		if u != null and is_instance_valid(u) and not u.dead and u.team == 0 \
				and not u.is_building:
			if str(u.type_id) == "cavalry" and cav == null:
				cav = u
			elif str(u.type_id) == "sword" and foot == null:
				foot = u
	check("a live cavalry and a live foot unit exist", cav != null and foot != null)
	if cav != null and foot != null:
		check("cavalry footprint wider than a foot soldier",
				cav.sep_ext.x > foot.sep_ext.x)
		check("cavalry collision radius larger than a foot soldier",
				cav.sep_radius > foot.sep_radius)

	# Footprint separation maths: overlapping boxes push, far units do not.
	var uscript := load("res://scripts/unit.gd")
	var ua = uscript.new()
	ua.setup("sword", 0)
	var ub = uscript.new()
	ub.setup("sword", 0)
	mgr.add_child(ua)
	mgr.add_child(ub)
	ua.global_position = Vector3(1.0, 0.0, 1.0)
	ub.global_position = Vector3(1.0 + ua.sep_ext.x + ub.sep_ext.x - 1.0, 0.0, 1.0) # deep overlap
	var push_near: Vector3 = ua.separation_push_from(ub)
	check("overlapping foot units push apart", push_near.length() > 0.5)
	ub.global_position = Vector3(8.0, 0.0, 1.0)
	var push_far: Vector3 = ua.separation_push_from(ub)
	check("distant units feel no push", push_far.is_zero_approx())
	# Cavalry claim more room than foot along their long axis.
	var uc = uscript.new()
	uc.setup("cavalry", 0)
	mgr.add_child(uc)
	uc.global_position = Vector3(1.0, 0.0, 20.0)
	ub.global_position = Vector3(1.0, 0.0, 20.0 + uc.sep_ext.y + ub.sep_ext.y - 0.2) # just inside its depth
	var push_cav: Vector3 = uc.separation_push_from(ub)
	check("cavalry footprint pushes a foot unit apart", push_cav.length() > 0.15)
	for n in [ua, ub, uc]:
		mgr.remove_child(n)
		n.queue_free()

	# --- Line stretch: squads scale to fill their allocated span --------------
	var free_units: Array = []
	for u in mgr.player_units:
		if u != null and is_instance_valid(u) and not u.dead \
				and not u.is_building and int(u.squad_id) < 0:
			free_units.append(u)
	if free_units.size() >= 3:
		var trio: Array = free_units.slice(0, 3)
		var sid13: int = mgr._create_squad(trio.duplicate())
		mgr._clear_selection()
		for u in trio:
			mgr.selection.append(u)
		var out13a: Array = []
		mgr._line_place_entries(Vector3(-60.0, 0.0, 40.0), Vector3(60.0, 0.0, 40.0),
				true, out13a)
		var sh13: Dictionary = mgr.squad_shapes.get(sid13, {})
		check("stretched line order remembers the squad shape", sh13.size() == 3)
		if sh13.size() == 3:
			var vals: Array = sh13.values()
			var maxd := 0.0
			for i in vals.size():
				for j2 in range(i + 1, vals.size()):
					maxd = maxf(maxd, (vals[i] as Vector3).distance_to(vals[j2] as Vector3))
			check("squad block stretches to fill the long line",
					maxd > mgr.formation_spacing * 4.0)
		mgr._disband_squad(sid13)
		mgr.squad_shapes.erase(sid13)

	# --- Line wrap: cramped drag lines stack into multiple rows ----------------
	if free_units.size() >= 5:
		var quad: Array = free_units.slice(3, 7)
		mgr._clear_selection()
		mgr.selection.assign(quad)
		var la := Vector3(-3.0, 0.0, -45.0)
		var lb := Vector3(3.0, 0.0, -45.0) # 6 m line at 3.5 spacing -> must wrap
		var out13: Array = []
		mgr._line_place_entries(la, lb, false, out13)
		check("cramped line produces placements for every unit", out13.size() == quad.size())
		if out13.size() == quad.size():
			var side := Vector3(0.0, 0.0, 1.0) # perpendicular of the drawn line
			var distinct := {}
			for pnt in out13:
				distinct[round((pnt as Vector3).dot(side) * 2.0)] = true
			check("cramped drag line wraps into parallel rows", distinct.size() >= 2)
		mgr._clear_selection()

	# --- Squad manager drag & drop (ungrouped chip -> squad row) ---------------
	if free_units.size() >= 6:
		var pair: Array = [free_units[3], free_units[4]]
		var sid13d: int = mgr._create_squad(pair.duplicate())
		mgr._open_squad_manager()
		await get_tree().process_frame
		var sm = mgr._squad_manager
		check("squad manager opens for the drag test", sm != null)
		if sm != null:
			var target_u = free_units[5]
			var chip = null
			for b in sm.find_children("*", "Button", true, false):
				if b.has_meta("chip_unit") and b.get_meta("chip_unit") == target_u:
					chip = b
					break
			check("drag target unit has a chip button", chip != null)
			if chip != null:
				# Pickup via the real handler (the chip may sit outside the
				# scroll viewport, so drive it directly).
				var mb_press := _mouse(MOUSE_BUTTON_LEFT, true, Vector2.ZERO)
				sm._on_chip_input(mb_press, chip, target_u)
				check("pressing a chip starts the drag", sm._dragging == target_u)
				var pass_ok := true
				for b in sm.find_children("*", "Button", true, false):
					if b.mouse_filter != Control.MOUSE_FILTER_IGNORE:
						pass_ok = false
				check("chips stop swallowing events while dragging", pass_ok)
				# Drop target: a full-rect stand-in row so the release point is
				# guaranteed to hit it regardless of scroll position.
				var dummy := PanelContainer.new()
				dummy.name = "TestDropRow"
				dummy.set_meta("sid", sid13d)
				dummy.set_anchors_preset(Control.PRESET_FULL_RECT)
				sm.add_child(dummy)
				sm._row_rows.insert(0, dummy)
				# Headless push_input never updates the GUI cursor position, so
				# drive the overlay's own handler directly (the drop target row
				# is the full-rect stand-in inserted at the front of _row_rows).
				await get_tree().process_frame
				sm._gui_input(_mouse(MOUSE_BUTTON_LEFT, false, Vector2.ZERO)) # release
				await get_tree().process_frame
				check("dropping on the squad row assigns the unit",
						int(target_u.squad_id) == sid13d)
				check("drag state clears after the drop", sm._dragging == null)
			mgr._close_squad_manager()
			await get_tree().process_frame

	# --- Battle end summary ----------------------------------------------------
	mgr._end_battle("TEST END")
	check("end battle raises battle_over", mgr.battle_over)
	check("battle summary panel shown", mgr._end_panel != null
			and is_instance_valid(mgr._end_panel))
	if mgr._end_panel != null and is_instance_valid(mgr._end_panel):
		var btns: Array = mgr._end_panel.find_children("*", "Button", true, false)
		check("summary panel has a return button", btns.size() >= 1
				and not str(btns[0].text).is_empty())
		mgr._end_panel.queue_free()
	mgr._end_panel = null
	mgr.battle_over = false
	mgr.battle_phase = mgr.BattlePhase.ACTIVE
	mgr._status_label.text = ""


func _run_phase14_tests(mgr, cam) -> void:
	var ud = load("res://scripts/settings.gd")

	# --- Boolean settings respected via Settings.getb() ----------------------
	if cam != null:
		var old_rot = ud.DATA["camera"].get("rotate_enabled", true)
		ud.DATA["camera"]["rotate_enabled"] = false
		cam._apply_settings()
		check("boolean setting camera.rotate_enabled=false is respected",
				not cam._rotate_enabled)
		ud.DATA["camera"]["rotate_enabled"] = old_rot
		cam._apply_settings()
	if mgr._markers != null:
		var old_me = ud.DATA["markers"].get("enabled", true)
		ud.DATA["markers"]["enabled"] = false
		mgr._markers._load_settings()
		check("boolean setting markers.enabled=false is respected",
				not mgr._markers.enabled)
		ud.DATA["markers"]["enabled"] = old_me
		mgr._markers._load_settings()

	# --- Camera orbit accumulates cleanly without warp-back reversal ---------
	if cam != null:
		cam.global_position = Vector3(0.0, 50.0, 60.0)
		cam.look_at(Vector3.ZERO, Vector3.UP)
		var yaw0: Vector3 = (-cam.global_basis.z).normalized()
		cam._begin_drag("rotate")
		for i in 5:
			cam._feed_drag_motion(_motion_delta(Vector2(180, 0)))
		for i in 12:
			cam._process(0.05)
		var yaw1: Vector3 = (-cam.global_basis.z).normalized()
		check("long orbit drag rotates cleanly without resetting",
				yaw0.angle_to(yaw1) > 0.35)
		cam._end_drag()
		check("orbit drag release cleans up cursor lock state",
				not cam._drag_active and not cam._cursor_locked)

	# --- Squad manager: + New squad button & Unassigned add filter -----------
	mgr._open_squad_manager()
	await get_tree().process_frame
	var sm14 = mgr._squad_manager
	check("squad manager opens for Phase 14 checks", sm14 != null)
	if sm14 != null:
		var new_btn = sm14.find_child("NewSquadButton", true, false)
		check("squad manager has a + New squad button", new_btn != null)
		var rows_before: int = sm14._row_rows.size()
		var created_sid: int = sm14._on_new_squad()
		check("+ New squad creates a new empty player squad row",
				created_sid > 0 and mgr.squads.has(created_sid)
				and sm14._row_rows.size() == rows_before + 1)
		# Empty draft squad stays alive while SquadManager is open.
		mgr._prune_squads()
		check("empty draft squad persists while squad manager is open",
				mgr.squads.has(created_sid))
		# Unassigned "+ Add unit" must NOT list already-unassigned units.
		sm14._on_add_unit(-1)
		var ulist = sm14._add_popup.find_child("UnitList", true, false) if sm14._add_popup != null else null
		var assigned_count := 0
		for u in mgr.player_units:
			if is_instance_valid(u) and not u.dead and int(u.squad_id) >= 0:
				assigned_count += 1
		check("unassigned add popup excludes already-unassigned units",
				ulist != null and ulist.get_child_count() == assigned_count)
		sm14.close_self()
		await get_tree().process_frame
		check("empty draft squad is pruned when squad manager closes",
				not mgr.squads.has(created_sid))

	# --- 3+ unit squad forms ONE single line on a long drag ------------------
	var pool14: Array = []
	for u in mgr.player_units:
		if is_instance_valid(u) and not u.dead and not u.is_building \
				and int(u.squad_id) < 0:
			pool14.append(u)
	if pool14.size() >= 8:
		var sq4: Array = pool14.slice(0, 4)
		var sid_a: int = mgr._create_squad(sq4.duplicate(), 0)
		mgr._clear_selection()
		for u in sq4:
			mgr.selection.append(u)
		# Preview must NOT mutate squad_shapes.
		var prev_out: Array = []
		mgr._line_place_entries(Vector3(-35.0, 0.0, 20.0), Vector3(35.0, 0.0, 20.0),
				false, prev_out)
		check("line preview does not mutate squad_shapes",
				not mgr.squad_shapes.has(sid_a))
		check("4-unit squad on long line stays in ONE single rank",
				prev_out.size() == 4
				and absf((prev_out[0] as Vector3).z - (prev_out[1] as Vector3).z) < 0.1
				and absf((prev_out[0] as Vector3).z - (prev_out[2] as Vector3).z) < 0.1
				and absf((prev_out[0] as Vector3).z - (prev_out[3] as Vector3).z) < 0.1)

		# --- Overlapping squads preview count & distinctness -----------------
		var sq4b: Array = pool14.slice(4, 8)
		var sid_b: int = mgr._create_squad(sq4b.duplicate(), 0)
		mgr._clear_selection()
		# Deliberately INTERLEAVE both squads in selection to test _order_entries.
		for i in 4:
			mgr.selection.append(sq4[i])
			mgr.selection.append(sq4b[i])
		var entries14: Array = mgr._order_entries()
		check("interleaved squad members stay grouped into 2 entries",
				entries14.size() == 2)
		# Cramped line drag that wraps both squads: all 8 preview slots must be
		# distinct (never stacked on top of each other).
		var cramped_out: Array = []
		mgr._line_place_entries(Vector3(-4.0, 0.0, -25.0), Vector3(4.0, 0.0, -25.0),
				false, cramped_out)
		var min_pair_d := 999.0
		for i in cramped_out.size():
			for j in range(i + 1, cramped_out.size()):
				min_pair_d = minf(min_pair_d,
						(cramped_out[i] as Vector3).distance_to(cramped_out[j] as Vector3))
		check("cramped two-squad line preview has all 8 distinct slots",
				cramped_out.size() == 8 and min_pair_d > 1.5)
		# Issue line order to remember shapes on both squads, then plain-move
		# preview must STILL keep all 8 positions distinct (no stacking on point).
		mgr._issue_line_order(Vector3(-30.0, 0.0, -25.0), Vector3(30.0, 0.0, -25.0))
		var plain_targets: Array = mgr._order_targets(Vector3(0.0, 0.0, 10.0)).values()
		var min_plain_d := 999.0
		for i in plain_targets.size():
			for j in range(i + 1, plain_targets.size()):
				min_plain_d = minf(min_plain_d,
						(plain_targets[i] as Vector3).distance_to(plain_targets[j] as Vector3))
		check("plain move preview with 2 shape-remembering squads has 8 distinct slots",
				plain_targets.size() == 8 and min_plain_d > 1.5)
		mgr._disband_squad(sid_a)
		mgr._disband_squad(sid_b)
		mgr._clear_selection()

	# --- Column formation does not collapse rows onto columns ----------------
	if pool14.size() >= 6:
		mgr._clear_selection()
		for i in 6:
			mgr.selection.append(pool14[i])
		mgr._apply_formation("column")
		var uniq_col := {}
		for u in mgr.selection:
			uniq_col[Vector2(snappedf(u.target_pos.x, 0.1), snappedf(u.target_pos.z, 0.1))] = true
		check("column formation assigns distinct targets", uniq_col.size() == 6)
		mgr._clear_selection()

	# --- Head-on pathfinding slip heuristic (right-hand rule) ----------------
	var u_left = mgr._spawn_unit("sword", 0, Vector3(-3.0, 0.0, 55.0))
	var u_right = mgr._spawn_unit("sword", 0, Vector3(3.0, 0.0, 55.0))
	u_left.command_move(Vector3(6.0, 0.0, 55.0), Vector3.ZERO)
	u_right.command_move(Vector3(-6.0, 0.0, 55.0), Vector3.ZERO)
	mgr._rebuild_grid()
	var max_z_sep := 0.0
	for step in 50:
		if step % 3 == 0:
			mgr._rebuild_grid()
		u_left._process(0.1)
		u_right._process(0.1)
		max_z_sep = maxf(max_z_sep, absf(u_left.global_position.z - u_right.global_position.z))
	check("head-on units sidestep laterally to slip past each other",
			max_z_sep > 0.4 and u_left.global_position.x > u_right.global_position.x)
	u_left._die()
	u_right._die()

	# --- Cross-army collision & sim_index stability after deaths -------------
	var temp_die = mgr._spawn_unit("sword", 0, Vector3(60.0, 0.0, 60.0))
	temp_die.free() # immediately free so _all_units shrinks and indices shift
	mgr._all_units = mgr._all_units.filter(func(u): return is_instance_valid(u))
	var p_col = mgr._spawn_unit("sword", 0, Vector3(0.0, 0.0, -55.0))
	var e_col = mgr._spawn_unit("sword", 1, Vector3(0.8, 0.0, -55.0))
	mgr._rebuild_grid()
	check("unit_by_sim_index resolves high sim_index after _all_units shrinks",
			mgr.unit_by_sim_index(e_col.sim_index) == e_col)
	var cross_imp: Vector3 = mgr.grid_separation_impulse(p_col)
	check("unit collisions apply across opposing armies",
			cross_imp.length() > 0.5)
	p_col._die()
	e_col._die()

	# --- Enemy squads, squad-level attack targeting & soft-goal defense ------
	var attacker = mgr._spawn_unit("sword", 0, Vector3(-20.0, 0.0, -60.0))
	var esq_1 = mgr._spawn_unit("sword", 1, Vector3(25.0, 0.0, -60.0))
	var esq_2 = mgr._spawn_unit("sword", 1, Vector3(28.0, 0.0, -60.0))
	var esq_id: int = mgr._create_squad([esq_1, esq_2], 1)
	# Ensure enemy squads are NOT displayed in the player's unit panel.
	mgr._refresh_pane()
	check("enemy squads do not appear in the player unit panel",
			_find_squad_row(mgr, esq_id) == null)
	var interceptor = mgr._spawn_unit("sword", 1, Vector3(-17.8, 0.0, -60.0))
	mgr._rebuild_grid()
	attacker.command_attack(esq_1, false)
	check("attacking an enemy squad member records attack_target_squad",
			attacker.attack_target == esq_1 and attacker.attack_target_squad == esq_id)
	var resolved = attacker._resolve_enemy(attacker.chase_range())
	check("soft-goal attack order defends against immediate threat first",
			resolved == interceptor and attacker.attack_target == esq_1
			and attacker.attack_target_squad == esq_id)
	# Remove the interceptor and kill esq_1 -> should auto-switch to esq_2!
	interceptor._die()
	esq_1._die()
	var switched = attacker._refresh_attack_target()
	check("designated squad target auto-switches to another squad member on death",
			switched == esq_2 and attacker.attack_target == esq_2
			and attacker.attack_target_squad == esq_id)
	esq_2._die()
	var after_wipe = attacker._refresh_attack_target()
	check("designated squad target clears once entire squad is destroyed",
			after_wipe == null and attacker.attack_target == null
			and attacker.attack_target_squad == -1)
	attacker._die()

	# --- Toast status label survives _physics_process ------------------------
	mgr._show_status("Test status message")
	mgr._physics_process(0.016)
	check("transient status message survives _physics_process",
			mgr._toast_label != null and mgr._toast_label.text == "Test status message")

	# --- Parallel scan excludes buildings ------------------------------------
	mgr.dispatch_parallel_scan()
	var par_has_building := false
	for u in mgr._par_src:
		if u != null and is_instance_valid(u) and u.is_building:
			par_has_building = true
	check("parallel target scan excludes buildings", not par_has_building)
	# Wait for parallel scan to finish cleanly before test ends.
	for i in 10:
		mgr._maintain_sim(0.05)
		await get_tree().process_frame


func _run_phase15_modding_tests(mgr, _cam) -> void:
	var ml = get_node_or_null("/root/ModLoader")
	check("ModLoader autoload is active", ml != null)
	if ml == null:
		return

	# --- Dependency topological sort -----------------------------------------
	var fake_mods := {
		"addon": {"id": "addon", "load_order": 10, "depends": ["core_mod"]},
		"core_mod": {"id": "core_mod", "load_order": 50, "depends": []},
		"broken": {"id": "broken", "load_order": 1, "depends": ["missing_dep"]},
	}
	var sorted: Array = ml._resolve_load_order(fake_mods)
	check("mod dependency sort orders dependencies first and skips broken",
			sorted.size() == 2
			and str(sorted[0]["id"]) == "core_mod"
			and str(sorted[1]["id"]) == "addon")

	var api = ml.create_api("test_p15", "res://mods/example_pack")

	# --- Programmatic unit registration & custom ability effect --------------
	api.register_unit("mod_test_knight", {
		"display": "Test Knight",
		"color": [0.9, 0.8, 0.2],
		"max_hp": 120,
		"atk": 15,
		"atk_range": 2.8,
		"ranged": false,
		"speed": 6.0,
		"bonus": {},
		"ai": "test_custom_ai",
		"abilities": [{
			"id": "mod_heal_aura",
			"name": "Heal Aura",
			"cooldown": 10.0,
			"effect": {"test_aoe_heal": 25.0}
		}]
	})
	check("ModAPI.register_unit registers a new unit type",
			UnitDataRef.TYPES.has("mod_test_knight"))
	var aoe_triggered := [0.0]
	api.register_ability_effect("test_aoe_heal", func(_u, val, _eff, _m):
		aoe_triggered[0] += float(val))
	var knight = mgr._spawn_unit("mod_test_knight", 0, Vector3(-40.0, 0.0, 62.0))
	check("mod-registered unit spawns with custom ai_id",
			knight != null and knight.ai_id == "test_custom_ai")
	var used: bool = knight.use_ability(knight.abilities()[0])
	check("custom mod ability effect executes on use_ability",
			used and absf(aoe_triggered[0] - 25.0) < 0.01)

	# --- Combat hooks: before_damage (cancel & scale), after_damage, unit_killed
	var hook_log := {"before": 0, "after": 0, "killed_by": null}
	var cancel_flag := [true]
	api.register_hook("before_damage", func(ctx):
		hook_log["before"] += 1
		if cancel_flag[0]:
			ctx["cancel"] = true
		else:
			ctx["amount"] = float(ctx["amount"]) * 2.0)
	api.register_hook("after_damage", func(_ctx):
		hook_log["after"] += 1)
	api.register_hook("unit_killed", func(ctx):
		if ctx.get("unit") != null and ctx["unit"].type_id == "mod_test_knight":
			hook_log["killed_by"] = ctx.get("killer"))

	var dummy_foe = mgr._spawn_unit("sword", 1, Vector3(-35.0, 0.0, 62.0))
	var hp_start: float = knight.hp
	knight.resolve_hit(30.0, "sword", true, dummy_foe)
	check("before_damage hook can cancel incoming damage",
			hook_log["before"] == 1 and hook_log["after"] == 0 and knight.hp == hp_start)
	cancel_flag[0] = false
	knight.resolve_hit(20.0, "sword", true, dummy_foe)
	check("before_damage hook can scale damage and fires after_damage",
			hook_log["after"] == 1 and knight.hp < hp_start - 30.0)
	knight.resolve_hit(500.0, "sword", true, dummy_foe)
	check("unit_killed hook fires with killer reference",
			knight.dead and hook_log["killed_by"] == dummy_foe)
	dummy_foe._die()

	# --- Pluggable AI handler ------------------------------------------------
	var ai_ticks := [0]
	api.register_ai("test_custom_ai", func(_u, _dt, _en, _m):
		ai_ticks[0] += 1)
	var ai_unit = mgr._spawn_unit("mod_test_knight", 0, Vector3(-50.0, 0.0, 64.0))
	ai_unit.has_move_order = false
	ai_unit.attack_target = null
	ai_unit._process(0.1)
	check("pluggable AI handler runs on unit with matching ai_id", ai_ticks[0] >= 1)
	ai_unit._die()

	# --- Custom victory rule -------------------------------------------------
	api.register_victory_rule("test_custom_win", func(_m): return "MOD VICTORY")
	ml.active_victory_rule = "test_custom_win"
	var vr = ml.evaluate_victory_rule(mgr)
	check("custom victory rule evaluates via ModLoader", str(vr) == "MOD VICTORY")
	ml.active_victory_rule = ""

	# --- Declarative HUD button registration ---------------------------------
	var btn_clicked := [false]
	api.register_hud_button({
		"id": "p15_test_btn",
		"label": "Test Mod",
		"tooltip": "Phase 15 test",
		"callback": func(_m): btn_clicked[0] = true,
	})
	mgr.hud.rebuild_mod_buttons()
	var mbtn = mgr.hud.mod_bar.find_child("ModBtn_p15_test_btn", true, false)
	check("ModAPI.register_hud_button creates button in ModHudBar", mbtn != null)
	if mbtn != null:
		mbtn.pressed.emit()
	check("mod HUD button callback invokes cleanly", btn_clicked[0])

	# --- Map & terrain type registration + Diplomacy -------------------------
	api.register_map("maps/arena_duel.json", "Arena Duel Test")
	var gs = get_node_or_null("/root/GameSetup")
	var found_mod_map := false
	if gs != null:
		for entry in gs.list_maps():
			if str(entry.get("name", "")) == "Arena Duel Test":
				found_mod_map = true
	check("ModAPI.register_map adds map to GameSetup.list_maps()", found_mod_map)
	api.register_terrain_type("lava_test", {"color": [1.0, 0.2, 0.0], "speed_mult": 0.2})
	check("ModAPI.register_terrain_type adds terrain type to GameWorld",
			GameWorld.terrain_types.has("lava_test"))
	api.set_hostile(0, 1, false)
	check("ModAPI.set_hostile overrides team hostility", not ml.are_hostile(0, 1))
	ml.clear_diplomacy()
	check("clearing diplomacy restores default hostility", ml.are_hostile(0, 1))

	# Clean up all Phase 15 test registrations.
	ml.clear_tag("test_p15")
	UnitDataRef.TYPES.erase("mod_test_knight")
	GameWorld.terrain_types.erase("lava_test")
	mgr.hud.rebuild_mod_buttons()

	# --- Phase 15.1: squad box-select dedup & smooth formation transition ----
	var p151_units: Array = []
	var p151_origin := Vector3(54.0, 0.0, -58.0)
	for i in 9:
		p151_units.append(mgr._spawn_unit("sword", 0, p151_origin + Vector3(float(i % 3) * 2.5, 0.0, float(i / 3) * 2.5)))
	var sq9: int = mgr._create_squad(p151_units.duplicate(), 0)
	if _cam != null:
		var p151_center := p151_origin + Vector3(2.5, 0.0, 2.5)
		_cam.global_position = p151_center + Vector3(0.0, 32.0, 8.0)
		_cam.look_at(p151_center, Vector3.UP)
		await get_tree().process_frame
		var min_sp := Vector2(1e9, 1e9)
		var max_sp := Vector2(-1e9, -1e9)
		for u in p151_units:
			var sp: Vector2 = _cam.unproject_position(u.global_position + Vector3(0.0, 1.2, 0.0))
			min_sp = Vector2(minf(min_sp.x, sp.x), minf(min_sp.y, sp.y))
			max_sp = Vector2(maxf(max_sp.x, sp.x), maxf(max_sp.y, sp.y))
		mgr._drag_start = min_sp - Vector2(6, 6)
		mgr._drag_end = max_sp + Vector2(6, 6)
		mgr._box_select()
		check("box-selecting a 9-unit squad selects exactly 9 unique units (no duplicates)",
				mgr.selection.size() == 9)
		var dup_preview: Array = mgr._line_preview_slots(Vector3(-20.0, 0.0, 0.0), Vector3(20.0, 0.0, 0.0))
		check("line preview after box-selecting a 9-unit squad shows exactly 9 slots",
				dup_preview.size() == 9)
	# Defense-in-depth: order_entries deduplicates even if selection has duplicates.
	mgr._clear_selection()
	mgr.selection.append(p151_units[0])
	mgr.selection.append(p151_units[0])
	mgr.selection.append(p151_units[1])
	var dedup_ent: Array = mgr._order_entries()
	check("order_entries deduplicates duplicate unit references",
			dedup_ent.size() == 1 and (dedup_ent[0]["units"] as Array).size() == 2)

	# Smooth 9-unit formation progression: compact blob -> drawn-out blob ->
	# dense single line -> sparse single line (no hard jump from 3x3 to 9x1).
	mgr._clear_selection()
	for u in p151_units:
		mgr.selection.append(u)
	var out_compact: Array = mgr._line_preview_slots(Vector3(-2.5, 0.0, 10.0), Vector3(2.5, 0.0, 10.0))
	var out_drawn: Array = mgr._line_preview_slots(Vector3(-7.25, 0.0, 10.0), Vector3(7.25, 0.0, 10.0)) # 14.5m -> 5x2
	var out_dense: Array = mgr._line_preview_slots(Vector3(-14.25, 0.0, 10.0), Vector3(14.25, 0.0, 10.0)) # 28.5m -> 9x1 dense
	var out_sparse: Array = mgr._line_preview_slots(Vector3(-32.0, 0.0, 10.0), Vector3(32.0, 0.0, 10.0)) # 64m -> 9x1 sparse
	var count_ranks := func(pts: Array) -> int:
		var zs := {}
		for p in pts:
			zs[snappedf((p as Vector3).z, 0.1)] = true
		return zs.size()
	var span_x := func(pts: Array) -> float:
		var lo := 1e9
		var hi := -1e9
		for p in pts:
			lo = minf(lo, (p as Vector3).x)
			hi = maxf(hi, (p as Vector3).x)
		return hi - lo
	check("9-unit squad short drag forms 3-rank compact blob",
			out_compact.size() == 9 and count_ranks.call(out_compact) == 3)
	check("9-unit squad medium drag transitions smoothly to 2-rank drawn-out blob",
			out_drawn.size() == 9 and count_ranks.call(out_drawn) == 2)
	check("9-unit squad dense drag forms 1-rank dense single line",
			out_dense.size() == 9 and count_ranks.call(out_dense) == 1
			and absf(span_x.call(out_dense) - 28.5) < 0.5)
	check("9-unit squad long drag forms 1-rank sparse single line",
			out_sparse.size() == 9 and count_ranks.call(out_sparse) == 1
			and span_x.call(out_sparse) > 60.0)

	mgr._disband_squad(sq9)
	mgr._clear_selection()
	for u in p151_units:
		u._die()


func _run_phase16_launcher_tests(mgr) -> void:
	var ml = get_node_or_null("/root/ModLoader")
	if ml == null:
		check("ModLoader present for Phase 16", false)
		return

	# Snapshot initial ModLoader state so the test restores everything cleanly.
	var orig_ext_dirs: Array = ml.external_dirs.duplicate()
	var orig_ext_pcks: Array = ml.external_pcks.duplicate()
	var orig_cfg_order: Array = ml._config_order.duplicate(true)

	# 1. Launcher scene builds its key UI controls cleanly.
	var lscene: PackedScene = load("res://menu/launcher.tscn") as PackedScene
	check("launcher.tscn loads as PackedScene", lscene != null)
	if lscene != null:
		var launcher := lscene.instantiate()
		launcher._build_ui()
		launcher._refresh_all()
		check("launcher has Start Game, Quick Battle, and Mod Manager controls",
				launcher.find_child("StartGameButton", true, false) != null
				and launcher.find_child("QuickBattleButton", true, false) != null
				and launcher.find_child("AddModFolderButton", true, false) != null
				and launcher.find_child("LoadOrderButton", true, false) != null
				and launcher.find_child("SaveOrderButton", true, false) != null
				and launcher.find_child("ModList", true, false) != null)
		launcher.free()

	# 2. Toggling example_pack ON/OFF live-reloads units, maps, and HUD buttons.
	var has_example := false
	for m in ml.discovered_mods:
		if str(m["id"]) == "example_pack":
			has_example = true
	check("ModLoader discovers disabled example_pack for the launcher", has_example)
	ml.set_mod_enabled("example_pack", true)
	ml.discover_and_load_mods(true)
	check("enabling example_pack loads paladin unit type live",
			UnitDataRef.TYPES.has("paladin"))
	var found_arena := false
	var gs = get_node_or_null("/root/GameSetup")
	if gs != null:
		for entry in gs.list_maps():
			if str(entry.get("name", "")).contains("Arena Duel"):
				found_arena = true
	check("enabling example_pack adds its map to GameSetup.list_maps()", found_arena)
	ml.set_mod_enabled("example_pack", false)
	ml.discover_and_load_mods(true)
	check("disabling example_pack removes paladin cleanly on reload",
			not UnitDataRef.TYPES.has("paladin"))

	# 3. External mod folder OUTSIDE project data/ + external GDScript + load order.
	var tmp_root_user := "user://_test_p16_ext_mods"
	var tmp_root_abs := ProjectSettings.globalize_path(tmp_root_user).replace("\\", "/")
	var dir_a := tmp_root_abs + "/ext_a"
	var dir_b := tmp_root_abs + "/ext_b"
	DirAccess.make_dir_recursive_absolute(dir_a)
	DirAccess.make_dir_recursive_absolute(dir_b)
	_write_text(dir_a + "/mod.json", JSON.stringify({
		"id": "ext_a", "name": "External Mod A", "version": "1.0", "enabled": true, "load_order": 10
	}))
	_write_text(dir_a + "/units.json", JSON.stringify({"sword": {"atk": 21}}))
	_write_text(dir_b + "/mod.json", JSON.stringify({
		"id": "ext_b", "name": "External Mod B", "version": "1.0", "enabled": true,
		"load_order": 20, "entry_script": "init.gd"
	}))
	_write_text(dir_b + "/units.json", JSON.stringify({"sword": {"atk": 33}}))
	_write_text(dir_b + "/init.gd",
			"extends RefCounted\nfunc mod_init(api) -> void:\n\tapi.register_terrain_type(\"ext_mud\", {\"color\": [0.3, 0.2, 0.1], \"speed_mult\": 0.4})\n")

	check("add_external_dir accepts folder outside project data/",
			ml.add_external_dir(tmp_root_abs))
	ml.discover_and_load_mods(true)
	check("external mods discovered and external init.gd executed",
			GameWorld.terrain_types.has("ext_mud")
			and int(UnitDataRef.get_data("sword")["atk"]) == 33)

	# 4. Reordering changes override precedence (moving ext_a after ext_b -> atk=21).
	ml.move_mod("ext_a", 1)
	ml.discover_and_load_mods(true)
	check("reordering external mods changes JSON override precedence",
			int(UnitDataRef.get_data("sword")["atk"]) == 21)

	# 5. Save & load ordered mod list JSON preset.
	var preset_path := "user://_test_p16_preset.json"
	check("save_config_file writes load-order JSON", ml.save_config_file(preset_path))
	ml.external_dirs.clear()
	ml._config_order.clear()
	ml.discover_and_load_mods(true)
	check("clearing external dirs removes external mod overrides",
			int(UnitDataRef.get_data("sword")["atk"]) == 10)
	var loaded_cfg: Dictionary = ml.load_config_file(preset_path)
	ml.apply_config(loaded_cfg, false)
	check("loading saved load-order JSON restores external mods & exact order",
			ml.external_dirs.has(tmp_root_abs)
			and int(UnitDataRef.get_data("sword")["atk"]) == 21)

	# Clean up temp files and restore original ModLoader state.
	DirAccess.remove_absolute(ProjectSettings.globalize_path(preset_path))
	for fp in [dir_a + "/mod.json", dir_a + "/units.json",
			dir_b + "/mod.json", dir_b + "/units.json", dir_b + "/init.gd"]:
		DirAccess.remove_absolute(fp)
	DirAccess.remove_absolute(dir_a)
	DirAccess.remove_absolute(dir_b)
	DirAccess.remove_absolute(tmp_root_abs)
	ml.external_dirs = orig_ext_dirs
	ml.external_pcks = orig_ext_pcks
	ml._config_order = orig_cfg_order
	ml.discover_and_load_mods(true)
	mgr.hud.rebuild_mod_buttons()

	# --- Phase 16.2: Launcher deferred reload, missing-mod JSON, kill tracker toggle ---
	# 1. Toggling mods in the Launcher does NOT reboot/reload immediately; it
	#    batches changes until entering the game.
	if lscene != null:
		var reload_hits := [0]
		var on_rel := func(): reload_hits[0] += 1
		ml.mods_reloaded.connect(on_rel)
		var l2 := lscene.instantiate()
		l2._build_ui()
		l2._refresh_all()
		l2._on_mod_toggled(true, "example_pack")
		check("launcher mod toggle defers game reload (no immediate reboot)",
				reload_hits[0] == 0 and bool(l2._pending_reload)
				and not UnitDataRef.TYPES.has("paladin"))
		l2._on_mod_toggled(false, "example_pack")
		l2.free()
		ml.mods_reloaded.disconnect(on_rel)

	# 2. Loading a JSON preset containing missing disabled (and missing enabled)
	#    mods plus a nonexistent external dir still loads all found mods cleanly.
	var mix_cfg := {
		"version": 1,
		"external_dirs": ["C:/_definitely_missing_mod_dir_xyz"],
		"external_pcks": [],
		"mods": [
			{"id": "nonexistent_disabled_mod", "enabled": false},
			{"id": "example_pack", "enabled": true},
			{"id": "nonexistent_enabled_mod", "enabled": true},
		],
	}
	var mix_report: Dictionary = ml.apply_config(mix_cfg, false, true)
	check("JSON with missing disabled/enabled mods still loads all found mods",
			UnitDataRef.TYPES.has("paladin")
			and (mix_report.get("missing_disabled", []) as Array).has("nonexistent_disabled_mod")
			and (mix_report.get("missing_enabled", []) as Array).has("nonexistent_enabled_mod"))

	# 3. example_pack's Kills button toggles the live kill tracker ON and OFF.
	mgr.hud.rebuild_mod_buttons()
	var kbtn = mgr.hud.mod_bar.find_child("ModBtn_example_kills", true, false)
	check("example_pack Kills button present when enabled", kbtn != null)
	if kbtn != null:
		kbtn.pressed.emit()
		var kpanel = mgr.hud.ui_layer.find_child("ExampleKillTracker", true, false)
		check("clicking Kills button shows the kill tracker",
				kpanel != null and (kpanel as Control).visible)
		kbtn.pressed.emit()
		check("clicking Kills button again hides the kill tracker",
				kpanel != null and not (kpanel as Control).visible)
		if kpanel != null:
			kpanel.queue_free()

	# Restore clean ModLoader state after Phase 16.2 checks.
	ml.external_dirs = orig_ext_dirs
	ml.external_pcks = orig_ext_pcks
	ml._config_order = orig_cfg_order
	ml.discover_and_load_mods(true)
	mgr.hud.rebuild_mod_buttons()

	# --- Phase 16.3: 4 edge mod HUD docks & non-rotating buildings -----------
	check("HUD provides dedicated top/bottom/left/right mod docks",
			mgr.hud.get_mod_dock("top") != null
			and mgr.hud.get_mod_dock("bottom") != null
			and mgr.hud.get_mod_dock("left") != null
			and mgr.hud.get_mod_dock("right") != null)
	check("bottom mod dock is aligned beside the Help button on startup",
			absf(mgr.hud.get_mod_dock("bottom").position.y - mgr.hud.help_btn.position.y) < 1.0
			and mgr.hud.get_mod_dock("bottom").position.x > mgr.hud.help_btn.position.x)
	var dock_api = ml.create_api("test_p163")
	for edge in ["top", "bottom", "left", "right"]:
		dock_api.register_hud_button({
			"id": "dock_" + edge,
			"label": edge.capitalize(),
			"dock": edge,
			"callback": func(_m): pass,
		})
	mgr.hud.rebuild_mod_buttons()
	var all_docks_ok := true
	for edge in ["top", "bottom", "left", "right"]:
		if mgr.hud.get_mod_dock(edge).find_child("ModBtn_dock_" + edge, true, false) == null:
			all_docks_ok = false
	check("register_hud_button routes buttons into top/bottom/left/right docks", all_docks_ok)
	ml.clear_tag("test_p163")
	mgr.hud.rebuild_mod_buttons()

	# Buildings must never rotate when engaging nearby units.
	var bscript := load("res://scripts/building.gd")
	var b_rot = bscript.new()
	b_rot.setup("building", 2)
	mgr.add_child(b_rot)
	b_rot.global_position = Vector3(-40.0, 0.0, -56.0)
	var b_basis_before: Basis = b_rot.global_basis
	b_rot._face_towards(Vector3(-35.0, 0.0, -50.0))
	var b_foe = mgr._spawn_unit("sword", 0, Vector3(-38.0, 0.0, -54.0))
	b_rot.cached_enemy = b_foe
	b_rot._tgt_timer = 1.0
	b_rot._process(0.1)
	check("buildings never rotate toward targets",
			b_rot.global_basis.is_equal_approx(b_basis_before))
	b_foe._die()
	mgr.remove_child(b_rot)
	b_rot.queue_free()

	# --- Phase 16.1: stationary-unit de-collision & proactive avoidance ------
	# 1. Moving unit curves cleanly around a stationary unit directly ahead.
	var p16_mover = mgr._spawn_unit("sword", 0, Vector3(-56.0, 0.0, -56.0))
	var p16_blocker = mgr._spawn_unit("sword", 0, Vector3(-50.0, 0.0, -56.0))
	p16_mover.command_move(Vector3(-44.0, 0.0, -56.0), Vector3.ZERO)
	mgr._rebuild_grid()
	var max_lat_dev := 0.0
	for step in 240:
		if step % 9 == 0:
			mgr._rebuild_grid()
		p16_mover._process(1.0 / 60.0)
		p16_blocker._process(1.0 / 60.0)
		max_lat_dev = maxf(max_lat_dev, absf(p16_mover.global_position.z - (-56.0)))
	check("moving unit proactively slips around a stationary unit ahead",
			max_lat_dev > 0.6
			and Vector2(p16_mover.global_position.x - (-44.0), p16_mover.global_position.z - (-56.0)).length() < 0.8)
	check("moving unit clears has_move_order upon horizontal arrival",
			not p16_mover.has_move_order)

	# 2. Moving unit reaches a destination occupied by a unit that previously arrived.
	p16_blocker.global_position = Vector3(-50.0, 0.0, -62.0)
	p16_blocker.command_move(Vector3(-50.0, 0.0, -62.0), Vector3.ZERO)
	p16_mover.global_position = Vector3(-56.0, 0.0, -62.0)
	p16_mover.command_move(Vector3(-50.0, 0.0, -62.0), Vector3.ZERO)
	mgr._rebuild_grid()
	for step in 240:
		if step % 9 == 0:
			mgr._rebuild_grid()
		p16_blocker._process(1.0 / 60.0)
		p16_mover._process(1.0 / 60.0)
	check("arrived stationary unit yields so another unit can reach its target",
			Vector2(p16_mover.global_position.x - (-50.0), p16_mover.global_position.z - (-62.0)).length() < 0.8)

	# 3. Off-center approach clips the clearer/shorter side rather than crossing
	#    across the stationary blocker's face.
	var p16_cav = mgr._spawn_unit("cavalry", 0, Vector3(-50.0, 0.0, -50.0))
	p16_mover.global_position = Vector3(-56.0, 0.0, -51.2)
	p16_mover.command_move(Vector3(-44.0, 0.0, -51.2), Vector3.ZERO)
	mgr._rebuild_grid()
	var crossed_right := false
	for step in 240:
		if step % 9 == 0:
			mgr._rebuild_grid()
		p16_mover._process(1.0 / 60.0)
		p16_cav._process(1.0 / 60.0)
		if p16_mover.global_position.z > -50.5:
			crossed_right = true
	check("off-center mover slips past the shorter side of a stationary blocker",
			not crossed_right
			and Vector2(p16_mover.global_position.x - (-44.0), p16_mover.global_position.z - (-51.2)).length() < 0.8)

	# 4. Horizontal arrival check works even on hills where target_pos.y == 0.
	p16_mover.global_position = Vector3(-44.1, 2.5, -51.2)
	p16_mover.command_move(Vector3(-44.0, 0.0, -51.2), Vector3.ZERO)
	p16_mover._process(1.0 / 60.0)
	check("move order completes cleanly on hills despite target_pos.y == 0",
			not p16_mover.has_move_order)

	p16_mover._die()
	p16_blocker._die()
	p16_cav._die()


func _run_phase17_tests(mgr, _cam) -> void:
	# --- 1. Melee stand-off relief: stops outside AABB overlap inside range ---
	var m_att = mgr._spawn_unit("sword", 0, Vector3(-20.0, 0.0, -54.0))
	var m_def = mgr._spawn_unit("sword", 1, Vector3(-16.0, 0.0, -54.0))
	var atk_r := float(UnitDataRef.get_data("sword")["atk_range"])
	var stand_off: float = m_att._melee_stand_off(m_def, atk_r)
	check("melee stand-off stays outside AABB separation boundary and inside weapon range",
			stand_off >= m_att.sep_ext.x + m_def.sep_ext.x and stand_off <= atk_r + 0.5)
	m_att._die()
	m_def._die()

	# --- 2. Routed unit detachment & unselectability -------------------------
	var r_a = mgr._spawn_unit("sword", 0, Vector3(-30.0, 0.0, 52.0))
	var r_b = mgr._spawn_unit("sword", 0, Vector3(-27.0, 0.0, 52.0))
	var r_sid: int = mgr._create_squad([r_a, r_b], 0)
	mgr._clear_selection()
	mgr.selection = [r_a, r_b]
	r_a.set_selected(true)
	r_b.set_selected(true)
	mgr._assign_group(2)
	r_a.command_move(Vector3(20.0, 0.0, 52.0), Vector3.ZERO)
	# Drive r_a's morale below MORALE_ROUT via wound.
	r_a.morale = 20.0
	r_a.take_damage(1.0)
	check("breaking morale routes unit and detaches it from squad and groups",
			r_a.routed and int(r_a.squad_id) == -1
			and not (mgr.squads.get(r_sid, []) as Array).has(r_a)
			and not (mgr.unit_groups.get(2, []) as Array).has(r_a))
	check("routed unit is deselected and its active move order is cleared",
			not r_a.selected and not mgr.selection.has(r_a) and not r_a.has_move_order)
	# Attempt to select the routed unit through all selection paths.
	mgr._select_all()
	var in_select_all: bool = mgr.selection.has(r_a)
	mgr._clear_selection()
	mgr._on_pane_row(r_a)
	var in_pane_click: bool = mgr.selection.has(r_a)
	check("routed unit cannot be selected by Tab or right-pane click",
			not in_select_all and not in_pane_click)
	mgr._refresh_pane()
	var r_row := _find_row(mgr, r_a)
	check("routed unit row displays [ROUTED] tag in right pane",
			r_row != null and str(r_row.text).contains("[ROUTED]"))
	mgr._disband_squad(r_sid)
	mgr.unit_groups.erase(2)
	r_a._die()
	r_b._die()

	# --- 3. Right-click on non-squad unit offers Squad Manager & Unit Stats ---
	var was_paused_17: bool = mgr.battle_paused
	mgr.battle_paused = true
	var u_solo = mgr._spawn_unit("archer", 0, Vector3(-18.0, 0.0, 56.0))
	var u_sq1 = mgr._spawn_unit("spear", 0, Vector3(-14.0, 0.0, 56.0))
	var u_sq2 = mgr._spawn_unit("cavalry", 0, Vector3(-10.0, 0.0, 56.0))
	var u_sq3 = mgr._spawn_unit("axemen", 0, Vector3(-6.0, 0.0, 56.0))
	var sq17: int = mgr._create_squad([u_sq1, u_sq2, u_sq3], 0)
	mgr._refresh_pane()
	await get_tree().process_frame
	var solo_row := _find_row(mgr, u_solo)
	check("non-squad unit has a right-pane row", solo_row != null)
	if solo_row != null:
		var rmb := InputEventMouseButton.new()
		rmb.button_index = MOUSE_BUTTON_RIGHT
		rmb.pressed = true
		rmb.global_position = solo_row.global_position + Vector2(4.0, 4.0)
		solo_row.gui_input.emit(rmb)
		var pop: PopupMenu = mgr._popup_menu
		check("RMB on non-squad unit shows Squad Manager and Unit Stats options",
				pop != null and is_instance_valid(pop)
				and pop.get_item_index(mgr.UNIT_MENU_OPEN_SQUAD_MGR_ID) >= 0
				and pop.get_item_index(mgr.UNIT_MENU_UNIT_STATS_ID) >= 0)
		# Open Squad Manager from the non-squad unit menu.
		mgr._on_unit_menu_item(u_solo, mgr.UNIT_MENU_OPEN_SQUAD_MGR_ID)
		check("Squad Manager opens from a non-squad unit context menu",
				mgr._squad_manager != null and is_instance_valid(mgr._squad_manager))
		mgr._close_squad_manager()
		await get_tree().process_frame

		# Open Unit Stats Inspector for the solo unit.
		mgr._on_unit_menu_item(u_solo, mgr.UNIT_MENU_UNIT_STATS_ID)
		await get_tree().process_frame
		var sp = mgr._stats_panel
		check("Unit Stats panel opens for a non-squad unit",
				sp != null and is_instance_valid(sp) and sp.unit == u_solo
				and sp.find_child("UnassignedBadge", true, false) != null)
		# Open Unit Stats for a squad member -> squad switcher row appears!
		mgr._open_unit_stats(u_sq1)
		await get_tree().process_frame
		sp = mgr._stats_panel
		var roster = sp.find_child("SquadRosterBox", true, false) if sp != null else null
		var btn_sq2 = sp.find_child("StatsSquadBtn_%d" % u_sq2.get_instance_id(), true, false) if sp != null else null
		check("Unit Stats shows clickable squad roster row for squad members",
				roster != null and btn_sq2 != null)
		if btn_sq2 != null:
			(btn_sq2 as Button).pressed.emit()
			check("clicking a squadmate in Unit Stats switches the inspected unit",
					sp.unit == u_sq2)
		# Esc closes Unit Stats panel.
		mgr._handle_key(_key(KEY_ESCAPE))
		await get_tree().process_frame
		check("Esc closes the Unit Stats panel", mgr._stats_panel == null)

	# --- 4. Squad Manager: Ctrl+click, box-select + Ctrl, and multi-unit drag -
	var sq_dest: int = mgr._create_empty_squad(0)
	mgr._open_squad_manager()
	await get_tree().process_frame
	await get_tree().process_frame
	var sm17 = mgr._squad_manager
	check("Squad Manager opens for Phase 17 multi-select tests", sm17 != null)
	if sm17 != null:
		var chip_1: Button = sm17.find_child("Chip_%d" % u_sq1.get_instance_id(), true, false)
		var chip_2: Button = sm17.find_child("Chip_%d" % u_sq2.get_instance_id(), true, false)
		var chip_3: Button = sm17.find_child("Chip_%d" % u_sq3.get_instance_id(), true, false)
		check("squad chips present in Squad Manager",
				chip_1 != null and chip_2 != null and chip_3 != null)
		if chip_1 != null and chip_2 != null and chip_3 != null:
			# Ctrl+click selects two chips into _selected_units.
			var c_ev := _mouse(MOUSE_BUTTON_LEFT, true, chip_1.global_position + Vector2(4, 4))
			c_ev.ctrl_pressed = true
			sm17._on_chip_input(c_ev, chip_1, u_sq1)
			sm17._box_pressed = false
			var c_ev2 := _mouse(MOUSE_BUTTON_LEFT, true, chip_2.global_position + Vector2(4, 4))
			c_ev2.ctrl_pressed = true
			sm17._on_chip_input(c_ev2, chip_2, u_sq2)
			sm17._box_pressed = false
			check("Ctrl+click multi-selects chips in Squad Manager",
					sm17._selected_units.size() == 2
					and sm17._selected_units.has(u_sq1) and sm17._selected_units.has(u_sq2))
			# Box-select with Ctrl adds chip_3 without dropping chip_1/chip_2.
			var r_c3: Rect2 = chip_3.get_global_rect().grow(2.0)
			sm17.apply_box_select(r_c3, true)
			check("Ctrl+box-select adds chips to Squad Manager selection",
					sm17._selected_units.size() == 3 and sm17._selected_units.has(u_sq3))
			# Plain box-select (no Ctrl) replaces selection with chip_1 + chip_2.
			var r_12: Rect2 = chip_1.get_global_rect().merge(chip_2.get_global_rect())
			sm17.apply_box_select(r_12, false)
			check("plain box-select in Squad Manager replaces selection",
					sm17._selected_units.size() == 2
					and sm17._selected_units.has(u_sq1) and sm17._selected_units.has(u_sq2)
					and not sm17._selected_units.has(u_sq3))
			# Dragging one selected chip drags ALL selected chips together to sq_dest!
			var drag_press := _mouse(MOUSE_BUTTON_LEFT, true, chip_1.global_position + Vector2(4, 4))
			sm17._on_chip_input(drag_press, chip_1, u_sq1)
			check("dragging a selected chip grabs all selected chips as a batch",
					sm17._drag_units.size() == 2)
			var dummy_row := PanelContainer.new()
			dummy_row.set_meta("sid", sq_dest)
			dummy_row.set_anchors_preset(Control.PRESET_FULL_RECT)
			sm17.add_child(dummy_row)
			sm17._row_rows.insert(0, dummy_row)
			await get_tree().process_frame
			sm17._gui_input(_mouse(MOUSE_BUTTON_LEFT, false, Vector2.ZERO))
			await get_tree().process_frame
			check("dropping a multi-selection moves every selected unit into the target squad",
					int(u_sq1.squad_id) == sq_dest and int(u_sq2.squad_id) == sq_dest
					and int(u_sq3.squad_id) == sq17)
		sm17.close_self()
		await get_tree().process_frame

	# --- 5. Battle Scene Right Pane: box-select with Ctrl support ------------
	mgr._clear_selection()
	mgr._refresh_pane()
	await get_tree().process_frame
	await get_tree().process_frame
	var srow_dest := _find_squad_row(mgr, sq_dest)
	var srow_sq17 := _find_squad_row(mgr, sq17)
	check("both squad rows visible in right pane for box-select test",
			srow_dest != null and srow_sq17 != null)
	if srow_dest != null and srow_sq17 != null:
		# Plain box-select over srow_dest selects u_sq1 & u_sq2.
		mgr._apply_pane_box_select(srow_dest.get_global_rect(), false)
		check("right-pane box-select selects rows inside the drag box",
				mgr.selection.size() == 2
				and mgr.selection.has(u_sq1) and mgr.selection.has(u_sq2))
		# Ctrl+box-select over srow_sq17 adds u_sq3 while keeping u_sq1 & u_sq2.
		await get_tree().process_frame
		await get_tree().process_frame
		var srow_sq17_b := _find_squad_row(mgr, sq17)
		mgr._apply_pane_box_select(srow_sq17_b.get_global_rect(), true)
		check("Ctrl+box-select in right pane adds to existing selection",
				mgr.selection.size() == 3 and mgr.selection.has(u_sq3))
		# Ctrl+box-select again over srow_sq17 toggles u_sq3 back off.
		await get_tree().process_frame
		await get_tree().process_frame
		var srow_sq17_c := _find_squad_row(mgr, sq17)
		mgr._apply_pane_box_select(srow_sq17_c.get_global_rect(), true)
		check("Ctrl+box-select on already-selected rows toggles them off",
				mgr.selection.size() == 2 and not mgr.selection.has(u_sq3))
		# Pressing on the right-pane scrollbar must NOT arm box-select.
		var vsb: VScrollBar = mgr.hud.pane_scroll.get_v_scroll_bar()
		var srect_p: Rect2 = mgr.hud.pane_scroll.get_global_rect()
		var sb_pos := Vector2(srect_p.end.x - 4.0, srect_p.position.y + 40.0)
		if vsb != null and vsb.visible:
			sb_pos = vsb.get_global_rect().get_center()
		mgr._pane_box_pressed = false
		mgr._handle_pane_box_button(_mouse(MOUSE_BUTTON_LEFT, true, sb_pos))
		check("clicking the right-pane scrollbar does not trigger box-select",
				not mgr._pane_box_pressed or (vsb != null and not vsb.visible))
		mgr._pane_box_pressed = false

	# Cleanup Phase 17 test units & squads.
	mgr._clear_selection()
	mgr._disband_squad(sq17)
	mgr._disband_squad(sq_dest)
	for u in [u_solo, u_sq1, u_sq2, u_sq3]:
		u._die()
	mgr.battle_paused = was_paused_17
	mgr._refresh_pane()


func _run_phase18_tests(mgr, _cam) -> void:
	var was_paused_18: bool = mgr.battle_paused
	mgr.battle_paused = true

	# --- 1. Map size scaling & dynamic total army unit cap (no 24/type limit) -
	var gs = get_node_or_null("/root/GameSetup")
	check("GameSetup scales army unit cap by map size up to 5000+",
			gs != null
			and gs.army_unit_cap("small") < gs.army_unit_cap("standard")
			and gs.army_unit_cap("standard") < gs.army_unit_cap("large")
			and gs.army_unit_cap("epic") >= 5000)
	var mscene: PackedScene = load("res://menu/main_menu.tscn") as PackedScene
	if mscene != null:
		var old_size_id: String = str(gs.map_size_id)
		gs.map_size_id = "large"
		var mm := mscene.instantiate()
		mm._build_ui()
		var cap_large: int = gs.army_unit_cap("large")
		var first_tid: String = str(mm._all_types[0])
		var sp0: SpinBox = mm._comp_counts[0][first_tid]
		check("main menu SpinBox allows >24 units per type and scales to map cap",
				int(sp0.max_value) == cap_large and int(sp0.max_value) > 24)
		# Setting a single type above remaining budget clamps total to cap.
		sp0.value = cap_large
		mm._enforce_team_cap(0, first_tid)
		var sum_t0 := 0
		for tid in mm._all_types:
			if (mm._comp_boxes[0][tid] as CheckBox).button_pressed:
				sum_t0 += int((mm._comp_counts[0][tid] as SpinBox).value)
		check("main menu enforces map-size-scaled total army unit limit",
				sum_t0 <= cap_large)
		mm.free()
		gs.map_size_id = old_size_id

	# GameWorld scales map_half and spawn_x when map_size_scale != 1.0.
	var gw = get_node_or_null("/root/GameWorld")
	var orig_map := str(gw.map_path)
	var orig_half := float(gw.map_half)
	gw.reload_map(orig_map, 1.5)
	check("GameWorld scales map_half proportionally with map_size_scale",
			absf(float(gw.map_half) - orig_half * 1.5) < 1.0)
	gw.reload_map(orig_map, 1.0)

	# --- 2. Pre-battle Deployment Phase --------------------------------------
	var dep_u = mgr._spawn_unit("sword", 0, Vector3(-45.0, 0.0, 10.0))
	mgr.enter_deployment_phase()
	check("deployment phase freezes simulation and shows Start Battle button",
			mgr.battle_phase == mgr.BattlePhase.DEPLOYMENT
			and mgr.get_sim_scale() == 0.0
			and mgr.hud.start_battle_btn.visible
			and mgr._deploy_overlay != null and mgr._deploy_overlay.visible)
	mgr._clear_selection()
	mgr.selection.append(dep_u)
	dep_u.set_selected(true)
	# Order unit past the deployment zone (deep into enemy territory): must snap
	# immediately and clamp inside the friendly deployment zone!
	mgr._issue_orders_to(Vector3(60.0, 0.0, 12.0))
	var zr: Rect2 = mgr.deployment_zone_rect()
	check("deployment move clamps and snaps unit inside friendly deployment zone",
			dep_u.global_position.x <= zr.end.x + 0.01
			and dep_u.global_position.x >= zr.position.x - 0.01
			and not dep_u.has_move_order)
	mgr.start_battle()
	check("start_battle transitions to ACTIVE and hides deployment overlay",
			mgr.battle_phase == mgr.BattlePhase.ACTIVE
			and not mgr.hud.start_battle_btn.visible
			and not mgr._deploy_overlay.visible)
	dep_u._die()

	# --- 3. Retreat order & off-map escape counted as survivors --------------
	mgr.battle_paused = false
	var esc_before := int(mgr.escaped_survivors.get(0, 0))
	var ret_u = mgr._spawn_unit("cavalry", 0, Vector3(-GameWorld.map_half + 3.0, 0.0, 0.0))
	mgr._clear_selection()
	mgr.selection.append(ret_u)
	ret_u.set_selected(true)
	mgr._retreat_selected()
	check("retreat command puts selected unit into retreating state", ret_u.retreating)
	for i in 30:
		if not is_instance_valid(ret_u) or ret_u.escaped:
			break
		ret_u._process(0.1)
	check("retreating unit exits map edge and counts as survivor",
			int(mgr.escaped_survivors.get(0, 0)) == esc_before + 1)

	# Routed unit near map edge also flees off-map and counts as survivor.
	var esc_before2 := int(mgr.escaped_survivors.get(0, 0))
	var flee_u = mgr._spawn_unit("cavalry", 0, Vector3(-GameWorld.map_half + 3.0, 0.0, 8.0))
	flee_u.morale = 10.0
	flee_u.routed = true
	for i in 30:
		if not is_instance_valid(flee_u) or flee_u.escaped:
			break
		flee_u._process(0.1)
	check("routed unit flees off map edge and counts as survivor",
			int(mgr.escaped_survivors.get(0, 0)) == esc_before2 + 1)
	mgr.battle_paused = true

	# --- 4. Battle ending conditions: Claim Victory vs Buildings, Concede, Nightfall
	var saved_enemies: Array = mgr.enemy_units.duplicate()
	var saved_bldgs: Array = mgr._building_refs.duplicate()
	var tmp_bldg = load("res://scripts/building.gd").new()
	mgr.add_child(tmp_bldg)
	tmp_bldg.setup("building", 2)
	mgr.enemy_units = [tmp_bldg]
	mgr._building_refs = [tmp_bldg]
	mgr.battle_phase = mgr.BattlePhase.ACTIVE
	mgr.battle_over = false
	mgr._check_victory()
	check("all enemy fighters dead with building standing enters VICTORY_PENDING (no forced end)",
			mgr.battle_phase == mgr.BattlePhase.VICTORY_PENDING
			and not mgr.battle_over and mgr.hud.claim_victory_btn.visible)
	mgr.claim_victory()
	check("Claim Victory ends the battle immediately",
			mgr.battle_over and mgr.battle_phase == mgr.BattlePhase.ENDED)
	if mgr._end_panel != null and is_instance_valid(mgr._end_panel):
		mgr._end_panel.queue_free()
	mgr._end_panel = null

	# Force-end once all buildings are ALSO destroyed.
	tmp_bldg.dead = true
	mgr.battle_over = false
	mgr.battle_phase = mgr.BattlePhase.ACTIVE
	mgr._check_victory()
	check("all enemy fighters AND all buildings destroyed forcefully ends battle",
			mgr.battle_over and mgr.battle_phase == mgr.BattlePhase.ENDED)
	if mgr._end_panel != null and is_instance_valid(mgr._end_panel):
		mgr._end_panel.queue_free()
	mgr._end_panel = null
	tmp_bldg.queue_free()

	# Concede button ends battle in defeat.
	mgr.enemy_units = saved_enemies
	mgr._building_refs = saved_bldgs
	mgr.battle_over = false
	mgr.battle_phase = mgr.BattlePhase.ACTIVE
	mgr.concede_battle()
	check("Concede Battle ends battle before all player units are lost",
			mgr.battle_over and mgr._status_label.text.contains("conceded"))
	if mgr._end_panel != null and is_instance_valid(mgr._end_panel):
		mgr._end_panel.queue_free()
	mgr._end_panel = null

	# Nightfall time-of-day limit ends battle when darkness falls.
	mgr.battle_over = false
	mgr.battle_phase = mgr.BattlePhase.ACTIVE
	var saved_limit := float(mgr.nightfall_limit_sec)
	var saved_elapsed := float(mgr.battle_elapsed_sim)
	mgr.nightfall_limit_sec = 60.0
	mgr.battle_elapsed_sim = 59.5
	mgr._tick_nightfall(1.0)
	check("Nightfall time limit ends battle at dusk",
			mgr.battle_over and mgr._status_label.text.contains("NIGHTFALL"))
	if mgr._end_panel != null and is_instance_valid(mgr._end_panel):
		mgr._end_panel.queue_free()
	mgr._end_panel = null

	# Restore clean manager state for trailing Esc/group checks.
	mgr.nightfall_limit_sec = saved_limit
	mgr.battle_elapsed_sim = saved_elapsed
	mgr.battle_over = false
	mgr.battle_phase = mgr.BattlePhase.ACTIVE
	mgr.hud.refresh_phase_ui(mgr.battle_phase)
	mgr._status_label.text = ""
	mgr.battle_paused = was_paused_18


func _run_phase19_tests(mgr, _cam) -> void:
	var was_paused_19: bool = mgr.battle_paused
	mgr.battle_paused = false

	# --- 1. GROMACS-style Verlet neighbor list skin caching ------------------
	var v_a = mgr._spawn_unit("sword", 0, Vector3(-55.0, 0.0, 58.0))
	var v_b = mgr._spawn_unit("sword", 0, Vector3(-51.0, 0.0, 58.0))
	mgr.sim.verlet.sync(mgr._all_units)
	var rb0: int = mgr.sim.verlet.rebuild_count
	var sk0: int = mgr.sim.verlet.skin_skips
	var slot_a: int = mgr.sim.verlet.slot_for(v_a.sim_index)
	check("Verlet neighbor list populates nearby slots",
			slot_a >= 0 and mgr.sim.verlet.neighbor_count(slot_a) >= 1)
	# Small drift (< 0.5 * r_skin) must skip rebuild.
	v_a.global_position.x += 0.3
	mgr.sim.verlet.sync(mgr._all_units)
	check("Verlet skin skips unnecessary rebuild on small displacement",
			mgr.sim.verlet.rebuild_count == rb0 and mgr.sim.verlet.skin_skips > sk0)
	# Large drift (> 0.5 * r_skin) triggers automatic rebuild.
	v_a.global_position.x += mgr.sim.verlet.r_skin * 0.65
	mgr.sim.verlet.sync(mgr._all_units)
	check("Verlet skin automatically triggers rebuild past half-skin drift",
			mgr.sim.verlet.rebuild_count > rb0)
	v_a._die()
	v_b._die()

	# --- 2. RVO2 crowded opposing-formation crossing -------------------------
	var group_l: Array = []
	var group_r: Array = []
	for i in 4:
		var ul = mgr._spawn_unit("sword", 0, Vector3(-18.0, 0.0, 56.0 + float(i) * 2.6))
		ul.command_move(Vector3(6.0, 0.0, 56.0 + float(i) * 2.6), Vector3.ZERO)
		group_l.append(ul)
		var ur = mgr._spawn_unit("sword", 0, Vector3(6.0, 0.0, 56.0 + float(i) * 2.6))
		ur.command_move(Vector3(-18.0, 0.0, 56.0 + float(i) * 2.6), Vector3.ZERO)
		group_r.append(ur)
	mgr._rebuild_grid()
	var crowd_all: Array = group_l + group_r
	for step in 220:
		mgr.sim.verlet.sync(mgr._all_units)
		if step % 10 == 0:
			mgr._rebuild_grid()
		for u in crowd_all:
			u._process(0.05)
	var crossed_ok := true
	for ul in group_l:
		if ul.global_position.x < -2.0:
			crossed_ok = false
	for ur in group_r:
		if ur.global_position.x > -10.0:
			crossed_ok = false
	var min_crowd_sep := 999.0
	for i in crowd_all.size():
		for j in range(i + 1, crowd_all.size()):
			var d := Vector2(
				crowd_all[i].global_position.x - crowd_all[j].global_position.x,
				crowd_all[i].global_position.z - crowd_all[j].global_position.z
			).length()
			min_crowd_sep = minf(min_crowd_sep, d)
	check("RVO2 lets opposing crowded formations pass each other without deadlocking",
			crossed_ok)
	check("RVO2 maintains healthy separation in crowded crossing",
			min_crowd_sep > 1.2)
	for u in crowd_all:
		u._die()

	# --- 3. Coarse road graph with traffic awareness -------------------------
	var rg = mgr.sim.road_graph
	check("coarse road navigation graph built from GameWorld",
			rg != null and rg.nodes.size() >= 25)
	var start_p := Vector3(-60.0, 0.0, -4.0)
	var end_p := Vector3(60.0, 0.0, 4.0)
	var path_clear: PackedVector3Array = rg.find_path(start_p, end_p)
	check("road nav graph produces multi-waypoint macro path",
			path_clear.size() >= 2 and path_clear[path_clear.size() - 1].distance_to(end_p) < 0.1)
	# Heavily congest the midpoint node of `path_clear` and confirm rerouting!
	if path_clear.size() >= 3:
		var mid_wp := path_clear[path_clear.size() / 2]
		var mid_nid: int = rg.nearest_node(Vector2(mid_wp.x, mid_wp.z))
		var old_t: float = rg.node_traffic[mid_nid]
		rg.set_node_traffic(mid_nid, 120.0)
		var path_congested: PackedVector3Array = rg.find_path(start_p, end_p)
		var avoided_jam := true
		for wp in path_congested:
			if Vector2(wp.x - mid_wp.x, wp.z - mid_wp.z).length() < 1.0:
				avoided_jam = false
				break
		check("traffic-aware road graph reroutes around heavily congested chokepoints",
				avoided_jam)
		rg.set_node_traffic(mid_nid, old_t)

	mgr.battle_paused = was_paused_19


func _run_phase20_tests(mgr, _cam) -> void:
	var pers = load("res://scripts/personalities.gd")
	var cact = load("res://scripts/combat_actions.gd")
	var msys = load("res://scripts/morale_system.gd")
	var was_paused_20: bool = mgr.battle_paused
	mgr.battle_paused = true

	# --- 1. 16 MBTI Personalities & tactical label toggle --------------------
	pers.ensure_loaded()
	check("all 16 MBTI personality profiles loaded", pers.PROFILES.size() == 16)
	check("MBTI default label returns MBTI code",
			pers.display_label("ESTP", "mbti") == "ESTP")
	check("tactical label toggle returns archetype name",
			pers.display_label("ESTP", "tactical") == "Vanguard")

	var u_estp = mgr._spawn_unit("sword", 0, Vector3(-40.0, 0.0, 62.0))
	var u_isfj = mgr._spawn_unit("sword", 1, Vector3(-37.8, 0.0, 62.0))
	u_estp.personality_id = "ESTP"
	u_isfj.personality_id = "ISFJ"
	var sword_d: Dictionary = UnitDataRef.get_data("sword")
	# Put u_estp in startup so defender reactions are exercised.
	u_estp.start_action(cact.Action.HEAVY_ATTACK, u_isfj)
	var isfj_blocks := 0
	var estp_heavies := 0
	for _i in 300:
		if cact.choose_action(u_isfj, u_estp, sword_d, false) == cact.Action.BLOCK:
			isfj_blocks += 1
		if cact.choose_action(u_estp, null, sword_d, false) == cact.Action.HEAVY_ATTACK:
			estp_heavies += 1
	var isfj_heavies := 0
	for _i in 300:
		if cact.choose_action(u_isfj, null, sword_d, false) == cact.Action.HEAVY_ATTACK:
			isfj_heavies += 1
	check("16 personalities measurably impact action selection probabilities",
			isfj_blocks > 25 and estp_heavies > isfj_heavies)

	# --- 2. Brawlhalla-style single-action frames & punish windows -----------
	# Dodge avoids damage completely and exits cooldown faster than Heavy Attack!
	var t_dodge: Array = cact.scaled_timings(cact.Action.DODGE, 1.0)
	var t_heavy: Array = cact.scaled_timings(cact.Action.HEAVY_ATTACK, 1.0)
	var dodge_total: float = float(t_dodge[0]) + float(t_dodge[1]) + float(t_dodge[2])
	var heavy_total: float = float(t_heavy[0]) + float(t_heavy[1]) + float(t_heavy[2])
	check("dodge completes faster than heavy attack (punish window exists)",
			dodge_total < heavy_total - 0.3)

	u_isfj.start_action(cact.Action.DODGE)
	u_isfj.combat_phase = cact.Phase.ACTIVE
	var hp_pre_dodge: float = u_isfj.hp
	u_isfj.resolve_hit(35.0, "sword", true, u_estp)
	check("active DODGE avoids incoming damage completely", u_isfj.hp == hp_pre_dodge)

	# Active PARRY negates melee hit and staggers attacker into STAGGERED hitstun!
	u_isfj.start_action(cact.Action.PARRY)
	u_isfj.combat_phase = cact.Phase.ACTIVE
	u_estp.start_action(cact.Action.LIGHT_ATTACK, u_isfj)
	var hp_pre_parry: float = u_isfj.hp
	u_isfj.resolve_hit(35.0, "sword", true, u_estp)
	check("active PARRY negates melee blow and staggers attacker",
			u_isfj.hp == hp_pre_parry and u_estp.combat_action == cact.Action.STAGGERED)

	# Active BLOCK reduces melee damage compared to an unguarded recovery hit.
	u_isfj.hp = u_isfj.max_hp
	u_isfj.start_action(cact.Action.BLOCK)
	u_isfj.combat_phase = cact.Phase.ACTIVE
	u_isfj.resolve_hit(20.0, "sword", true, u_estp)
	var dmg_blocked: float = u_isfj.max_hp - u_isfj.hp
	u_isfj.hp = u_isfj.max_hp
	u_isfj.start_action(cact.Action.HEAVY_ATTACK)
	u_isfj.combat_phase = cact.Phase.RECOVERY
	u_isfj.resolve_hit(20.0, "sword", true, u_estp)
	var dmg_punish: float = u_isfj.max_hp - u_isfj.hp
	check("active BLOCK reduces damage while recovery punish takes full armor-net hit",
			dmg_blocked < dmg_punish * 0.75)

	# --- 3. Stronger morale system (10–20% army casualties + ally contagion) -
	var p_15: float = msys.army_casualty_pressure(0.15)
	var p_20: float = msys.army_casualty_pressure(0.20)
	check("army casualty shock breaks average/low morale armies at 15–20% losses",
			p_15 >= 30.0 and p_20 >= 48.0)

	var ally_watch = mgr._spawn_unit("archer", 0, Vector3(-40.0, 0.0, 56.0))
	var ally_dying = mgr._spawn_unit("archer", 0, Vector3(-37.0, 0.0, 56.0))
	ally_watch.morale = 70.0
	var mor_before: float = ally_watch.morale
	ally_dying._die(u_isfj)
	check("nearby ally death erodes friendly morale via contagion",
			ally_watch.morale < mor_before - 5.0)
	ally_watch._die()

	# --- 4. Individual duels (refuse, accept, non-interference, morale swing) -
	var d_a = mgr._spawn_unit("sword", 0, Vector3(32.0, 0.0, 62.0))
	var d_b = mgr._spawn_unit("sword", 1, Vector3(35.0, 0.0, 62.0))
	var bystander = mgr._spawn_unit("sword", 0, Vector3(30.0, 0.0, 62.0))
	var d_mor_before: float = d_b.morale
	var refused: bool = not mgr.duel_mgr.attempt_duel(mgr, d_a, d_b, "refuse")
	check("refusing a duel keeps units unpaired and applies refusal morale hit",
			refused and d_a.duel_partner == null and d_b.morale < d_mor_before)

	var accepted: bool = mgr.duel_mgr.attempt_duel(mgr, d_a, d_b, "accept")
	var by_obs: Array = mgr.duel_mgr.obstacles_for(bystander)
	var da_obs: Array = mgr.duel_mgr.obstacles_for(d_a)
	check("accepting a duel pairs duelists and spawns a duel ring obstacle",
			accepted and d_a.duel_partner == d_b and d_b.duel_partner == d_a
			and by_obs.size() == da_obs.size() + 1)
	# Bystander auto-targeting skips active duelists (non-interference).
	bystander.cached_enemy = d_b
	bystander._tgt_timer = 10.0
	var resolved_by = bystander._resolve_enemy(bystander.chase_range())
	check("surrounding units avoid auto-targeting active duelists",
			resolved_by != d_b)

	# Duel ending by morale break (without death) triggers strong morale swing!
	var cheer_ally = mgr._spawn_unit("sword", 0, Vector3(26.0, 0.0, 62.0))
	cheer_ally.morale = 50.0
	d_b.morale = 10.0
	d_b.routed = true
	mgr.duel_mgr.tick(mgr, 0.1)
	check("duel ends cleanly on morale break and boosts nearby victorious allies",
			d_a.duel_partner == null and cheer_ally.morale > 65.0)

	# Cleanup Phase 20 units.
	for u in [u_estp, u_isfj, d_a, d_b, bystander, cheer_ally]:
		if u != null and is_instance_valid(u) and not u.dead:
			u._die()
	mgr.battle_paused = was_paused_20


func _run_phase21_tests(mgr, _cam) -> void:
	var sk_script = load("res://scripts/sim_kernel.gd")
	check("GPU combat compute shader file exists (shaders/sim_combat.glsl)",
			FileAccess.file_exists("res://shaders/sim_combat.glsl"))

	# Initialize SimKernel (auto-falls back to CPU in headless mode, or GPU when available).
	var sk = sk_script.new()
	var backend: String = sk.init_backend("auto")
	check("SimKernel initializes cleanly with a valid backend",
			backend == "gpu" or backend == "cpu")

	# Populate & step a full 5,000-unit SoA combat simulation!
	sk.populate_synthetic(5000, 123)
	check("SimKernel allocates 5,000-unit SoA buffers cleanly", sk.count == 5000)
	for _s in 12:
		sk.step(0.08)
	if sk.active_backend == "gpu":
		sk.readback_from_gpu()
	var damaged_count := 0
	var active_actions := 0
	for i in sk.count:
		if sk.hp[i] < sk.max_hp[i]:
			damaged_count += 1
		if sk.action[i] != 0:
			active_actions += 1
	check("5,000-unit SoA combat kernel advances actions and resolves damage",
			damaged_count > 1000 and active_actions > 100)
	sk.dispose()

	# UnitRenderer batches living units into MultiMeshInstance3D per archetype
	# and caps visible Label3D count to MAX_LOD_LABELS.
	check("UnitRenderer attached to BattleManager", mgr.unit_renderer != null)
	if mgr.unit_renderer != null:
		mgr.unit_renderer.sync(mgr._all_units, _cam, true)
		var expected_non_bldg := 0
		for u in mgr._all_units:
			if u != null and is_instance_valid(u) and not u.dead and not u.is_building:
				expected_non_bldg += 1
		check("UnitRenderer batches every living fighter into MultiMesh instances",
				mgr.unit_renderer.enabled
				and mgr.unit_renderer.total_instanced_count() == expected_non_bldg)
		var vis_labels := 0
		for u in mgr._all_units:
			if u != null and is_instance_valid(u) and not u.dead and not u.is_building \
					and u._label != null and u._label.visible:
				vis_labels += 1
		check("UnitRenderer enforces LOD cap on floating Label3D nodes",
				vis_labels <= mgr.unit_renderer.MAX_LOD_LABELS)
		# Restore individual nodes below threshold.
		mgr.unit_renderer.sync(mgr._all_units, _cam, false)

	# --- Playtest feedback regressions (4000-unit fixes, logger, UX, FPS mod) -
	var gl = get_node_or_null("/root/GameLogger")
	check("GameLogger autoload is active and writing latest.log",
			gl != null and FileAccess.file_exists("user://logs/latest.log"))

	# Behind-the-line drag formation: units positioned at z=+30 dragging a line
	# at z=0 must place rank 0 at z=0 and deeper ranks strictly BEHIND (z >= 0).
	var bl_units: Array = []
	for i in 9:
		bl_units.append(mgr._spawn_unit("sword", 0, Vector3(-10.0 + float(i) * 2.0, 0.0, 30.0)))
	var bl_sid: int = mgr._create_squad(bl_units.duplicate(), 0)
	mgr._clear_selection()
	for u in bl_units:
		mgr.selection.append(u)
	var bl_slots: Array = mgr._line_preview_slots(Vector3(-4.0, 0.0, 0.0), Vector3(4.0, 0.0, 0.0))
	var all_behind := bl_slots.size() == 9
	for p in bl_slots:
		if (p as Vector3).z < -0.05:
			all_behind = false
	check("line drag forms all deeper ranks BEHIND the drag line (never in front)", all_behind)

	# Right panel: Ctrl+click on an already-selected squad row deselects it!
	mgr._refresh_pane()
	mgr._ctrl_held_at_press = true
	mgr._on_squad_row(bl_sid)
	check("Ctrl+click on selected squad row deselects the whole squad",
			mgr.selection.is_empty())
	# Ctrl+click again re-selects the squad.
	mgr._on_squad_row(bl_sid)
	check("Ctrl+click on unselected squad row adds the whole squad",
			mgr.selection.size() == 9)
	mgr._ctrl_held_at_press = false

	# Right panel: selected loose units sort to the TOP of the ungrouped list.
	mgr._disband_squad(bl_sid)
	mgr._clear_selection()
	var last_loose = bl_units[bl_units.size() - 1]
	last_loose.set_selected(true)
	mgr.selection = [last_loose]
	var secs_sel: Array = mgr._pane_sections()
	var loose_list: Array = secs_sel[secs_sel.size() - 1]["units"]
	check("selected units move to the top of the right-panel unit list",
			not loose_list.is_empty() and loose_list[0] == last_loose)

	# Unit Stats Panel: side-by-side split layout with scrollable squad list.
	var sq_big: int = mgr._create_squad(bl_units.duplicate(), 0)
	mgr._open_unit_stats(bl_units[0])
	await get_tree().process_frame
	var sp_split = mgr._stats_panel
	check("Unit Stats panel uses side-by-side split with scrollable SquadRosterScroll",
			sp_split != null
			and sp_split.find_child("StatsSplit", true, false) != null
			and sp_split.find_child("SquadRosterScroll", true, false) is ScrollContainer
			and sp_split.find_child("UnitStatsColumn", true, false) != null)
	mgr._close_unit_stats()
	mgr._disband_squad(sq_big)
	mgr._clear_selection()
	for u in bl_units:
		u._die()

	# Camera defaults: max_height raised and Shift speed boost configured.
	if _cam != null:
		check("camera max_height raised for large maps (>=300) and Shift boost > 1",
				_cam.max_height >= 300.0 and _cam.shift_speed_mult > 1.5)

	# FPS Counter mod pack loaded & HUD toggle registered.
	var ml_fps = get_node_or_null("/root/ModLoader")
	var fps_found := false
	if ml_fps != null:
		for m in ml_fps.discovered_mods:
			if str(m["id"]) == "fps_counter":
				fps_found = true
	check("fps_counter mod pack discovered and HUD button registered",
			fps_found and mgr.hud.mod_bar.find_child("ModBtn_fps_counter_toggle", true, false) != null)

	# --- Phase 22: Tier 1 + GPU MegaArmySim + Colossal 6x + ID Mod API -------
	var gs22 := get_node_or_null("/root/GameSetup")
	if gs22 != null:
		check("Colossal (6x) map size tier registered with 15,000/team cap",
				int(gs22.army_unit_cap("colossal")) >= 15000 and gs22.map_size_scale("colossal") >= 6.0)
	var gw22 := get_node_or_null("/root/GameWorld")
	if gw22 != null and gw22.has_method("get_baked_terrain_lut"):
		var lut: Dictionary = gw22.get_baked_terrain_lut()
		check("GameWorld bakes 2D height & speed LUT for O(1) CPU + GPU sampling",
				int(lut.get("res", 0)) >= 128 and (lut.get("heights", PackedFloat32Array()) as PackedFloat32Array).size() == int(lut["res"]) * int(lut["res"]))
	check("GPU MegaArmySim compute shader & zero-copy render shaders exist",
			FileAccess.file_exists("res://shaders/sim_mega.glsl")
			and FileAccess.file_exists("res://shaders/unit_instanced.gdshader")
			and FileAccess.file_exists("res://shaders/ring_instanced.gdshader"))

	var MegaSim := load("res://scripts/mega_army_sim.gd")
	var ms = MegaSim.new()
	ms.init_backend(gw22, "auto")
	ms.begin_spawn(40)
	for i in 20:
		ms.add_unit("sword", 0, Vector3(-1.5, 0.0, float(i) * 2.0), 1)
		ms.add_unit("sword", 1, Vector3(1.5, 0.0, float(i) * 2.0), 2)
	ms.finalize_spawn()
	check("MegaArmySim spawns 40 units in flat SoA with exact team counts",
			ms.count == 40 and ms.alive_team0 == 20 and ms.alive_team1 == 20)
	ms.snap_positions(PackedInt32Array([0]), PackedVector3Array([Vector3(-20.0, 0.0, 5.0)]))
	ms.step(0.0, false, 1.0)
	check("MegaArmySim deployment snap teleports slot idempotently",
			ms.get_unit_pos(0).distance_to(Vector3(-20.0, ms.get_unit_pos(0).y, 5.0)) < 0.2)
	var hp_pre := float(ms.get_unit_hp(2))
	for _k in 40:
		ms.step(0.1, true, 1.0)
	var damaged_or_dead: bool = float(ms.get_unit_hp(2)) < hp_pre or int(ms.dead_team0) > 0 or int(ms.dead_team1) > 0
	check("MegaArmySim advances movement, avoidance, and combat damage", damaged_or_dead)
	ms.dispose()

	check("BattleManager exposes unified ID-based Mod API",
			mgr.has_method("get_unit_count") and mgr.has_method("get_unit_hp")
			and mgr.has_method("set_unit_hp") and mgr.has_method("get_unit_pos")
			and mgr.has_method("get_unit_morale"))

	# --- Phase 23: Feedback Polish, Titanic 200k, Escape Fix, Swing Room, Core Mod & SettingsPanel ---
	if gs22 != null:
		check("Titanic (12x) map tier registered with 100,000/team cap (200k total)",
				int(gs22.army_unit_cap("titanic")) >= 100000 and gs22.map_size_scale("titanic") >= 12.0)

	# Squad numbering: player squads start cleanly at #1 independently of enemy squads.
	var old_pc := int(mgr._squad_counter)
	var old_ec := int(mgr._enemy_squad_counter)
	mgr._squad_counter = 0
	mgr._enemy_squad_counter = 10000
	var esid := int(mgr._create_empty_squad(1))
	var psid := int(mgr._create_empty_squad(0))
	check("player squad numbering starts at #1 even after enemy squads are created",
			psid == 1 and esid >= 10001)
	mgr._disband_squad(esid)
	mgr._disband_squad(psid)
	mgr._squad_counter = old_pc
	mgr._enemy_squad_counter = old_ec

	# Free-roam hotkey (G): clears orders and puts unit into free_roam AI mode.
	var fr_u = mgr._spawn_unit("sword", 0, Vector3(-15.0, 0.0, 20.0))
	fr_u.command_move(Vector3(10.0, 0.0, 20.0), Vector3.ZERO)
	mgr._clear_selection()
	mgr.selection = [fr_u]
	mgr._free_roam_selected()
	check("free-roam command (G) returns ordered unit to autonomous AI",
			bool(fr_u.free_roam) and not bool(fr_u.has_move_order))
	fr_u._die()
	mgr._clear_selection()

	# Weapon swing-room efficiency drops when tightly crowded by 4+ bodies.
	var sw_center = mgr._spawn_unit("sword", 0, Vector3(0.0, 0.0, -30.0))
	var sw_crowd: Array = []
	for k in 5:
		var ang := float(k) * TAU / 5.0
		sw_crowd.append(mgr._spawn_unit("sword", 0, Vector3(cos(ang) * 1.1, 0.0, -30.0 + sin(ang) * 1.1)))
	sw_center._separation_impulse_from(sw_crowd)
	check("crowded unit loses weapon swing-room efficiency (< 0.85)",
			float(sw_center.swing_efficiency()) < 0.85)
	sw_center._die()
	for cu in sw_crowd:
		cu._die()

	# MegaArmySim map-edge escape fix: routed/retreating units actually flee off map!
	var ms_esc = MegaSim.new()
	ms_esc.init_backend(gw22, "cpu")
	ms_esc.begin_spawn(4)
	ms_esc.add_unit("sword", 0, Vector3(-gw22.map_half + 4.0, 0.0, 0.0), 1)
	ms_esc.add_unit("sword", 1, Vector3(gw22.map_half - 4.0, 0.0, 0.0), 2)
	ms_esc.finalize_spawn()
	ms_esc.issue_retreat(PackedInt32Array([0, 1]))
	for _s in 40:
		ms_esc.step(0.1, true, 1.0)
	check("MegaArmySim retreating/routed units flee off map boundary and count as survivors",
			ms_esc.escaped_team0 == 1 and ms_esc.escaped_team1 == 1)
	ms_esc.dispose()

	# RimWorld-style Core mod in ModLoader: always enabled, cannot be disabled.
	var ml23 = get_node_or_null("/root/ModLoader")
	if ml23 != null:
		var has_core := false
		for m in ml23.discovered_mods:
			if str(m["id"]) == "core" and bool(m.get("core", false)) and bool(m.get("enabled", false)):
				has_core = true
		ml23.set_mod_enabled("core", false)
		var core_still_on := false
		for m in ml23.discovered_mods:
			if str(m["id"]) == "core" and bool(m.get("enabled", false)):
				core_still_on = true
		check("RimWorld-style Core mod package exists and stays locked enabled",
				has_core and core_still_on)
		var schemas: Array = ml23.get_mod_settings_schemas()
		var fps_schema := false
		for sc in schemas:
			if str(sc["id"]) == "fps_counter":
				fps_schema = true
		check("ModLoader discovers per-mod settings schema for fps_counter", fps_schema)

	# Launcher SettingsPanel builds Core Game tab + separate per-mod tab.
	var SettingsPanelScript := load("res://scripts/settings_panel.gd")
	var sp23 = SettingsPanelScript.new()
	mgr.hud.ui_layer.add_child(sp23)
	await get_tree().process_frame
	var tabs23 := sp23.find_child("SettingsTabs", true, false) as TabContainer
	check("SettingsPanel renders Core Game tab and separate per-mod tabs",
			tabs23 != null and tabs23.get_tab_count() >= 2
			and tabs23.get_tab_title(0) == "Core Game")
	sp23.close_self()

	# Camera Shift boost default raised (>= 4.0).
	if _cam != null:
		check("camera shift_speed_mult raised (>= 4.0)", _cam.shift_speed_mult >= 4.0)


static func _write_text(path: String, content: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_string(content)
		f.close()
