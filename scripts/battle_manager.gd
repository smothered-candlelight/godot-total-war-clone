extends Node3D

const UnitScript := preload("res://scripts/unit.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const SimGrid := preload("res://scripts/sim_grid.gd")
const Settings := preload("res://scripts/settings.gd")
const OrderMarkers := preload("res://scripts/order_markers.gd")

const ARMY_LAYOUT := {
	# type_id -> column offset from army center (z axis)
	"pike": -6.0,
	"spear": -2.0,
	"sword": 2.0,
	"archer": 6.0,
	"cavalry": 10.0,
}
# Tunables below are loaded from data/settings.json (see scripts/settings.gd)
# so they can be modded without touching this script.
var units_per_column := 3
var column_gap := 4.0
var spawn_types: Array = ["archer", "sword", "spear", "pike", "cavalry"]

# Unit groups: group number (1-9) -> Array of Unit.
# 1-9 recalls a group, Ctrl+1-9 assigns/ungroups the current selection.
var unit_groups := {}

# --- Simulation performance (MD-inspired) ---------------------------------
# A linked-cell grid (scripts/sim_grid.gd) replaces per-unit O(n^2) scans
# with local cutoff-radius queries. The grid is rebuilt on an interval, not
# every frame — MD "skin" logic: units cannot drift further than the skin
# between rebuilds, so cached queries stay valid in between.
var grid_rebuild_interval := 0.15 # seconds of real time
var sim_grid = null # SimGrid instance
var _all_units: Array = [] # spawn-ordered; sim_index is a stable id into it
var _grid_timer := 0.0

# Parallel enemy-target scans on WorkerThreadPool for large battles.
# "Parallel compute, serial apply": workers read the grid and write disjoint
# index ranges; results are applied on the main thread in index order.
var par_interval := 0.5 # seconds between parallel scan passes
var par_min_units := 40 # below this size, direct grid queries are cheaper
var _par_running := false
var _par_flags: Array = [] # SimFlag refs, one per worker chunk
var _par_out := PackedInt32Array()
var _par_timer := 0.0
var par_applies := 0 # completed parallel passes (bench/self-test hook)

var player_units: Array = [] # of Unit
var enemy_units: Array = [] # of Unit
var selection: Array = [] # of Unit
var battle_over := false

var _drag_active := false
var _drag_start := Vector2.ZERO
var _drag_end := Vector2.ZERO
var _drag_fill: Polygon2D
var _drag_border: Line2D
var _status_label: Label

# Battle speed control (bottom bar): pause toggle, 0.5x/1x/2x presets and a
# fine slider. `get_sim_scale()` is read by every Unit each frame.
var battle_speed := 1.0
var battle_paused := false
var speed_min := 0.25
var speed_max := 4.0
var speed_step := 0.25
var _speed_bar: HBoxContainer
var _pause_btn: Button
var _speed_slider: HSlider
var _speed_lbl: Label

# RMB drag + move-order destination preview.
var _rmb_dragging := false
var _last_mouse_pos := Vector2.ZERO
var _preview_root: Node2D
# Right button doubles as the camera-pan button when settings say so; then a
# right-drag pans instead of issuing an order.
var _right_is_pan_button := false
# Modifier state captured at mouse-press time, used by pane rows to decide
# click-vs-ctrl+click selection semantics.
var _ctrl_held_at_press := false

# Screenshot support: F12 captures manually; autoshots help remote testing.
const AUTOSHOT_INTERVAL := 5.0
const MAX_AUTOSHOOTS := 12
var _shot_dir := ""
var _shot_timer := 0.0
var _shot_count := 0

# Selection pane
var _pane: VBoxContainer
var _pane_panel: PanelContainer
var _markers = null # OrderMarkers: order arrows + range rings
var _ranged_toggle: Button # permanent pane control: melee charge vs volley
var ranged_order_mode := "range" # what a right-click attack order means
var _pane_refresh := 0.3
var click_pick_radius_px := 48.0
var drag_click_threshold_px := 8.0
var formation_spacing := 3.5
const PANE_TITLE_NAME := "PaneTitle"
const PANE_TOGGLE_NAME := "RangedOrderToggle"

# Pane visuals: selected rows get a filled accent background, a bright border
# and white text (the old "slightly darker text" cue was nearly invisible).
const PANE_SELECTED_PREFIX := "\u25b6 " # ▶
const PANE_GROUP_COLOR := Color(0.55, 0.75, 1.0)
const PANE_PLAIN_TEXT := Color(0.86, 0.88, 0.92)


func _ready() -> void:
	Settings.ensure_loaded()
	Settings.apply_camera_bindings()
	_load_settings()
	UnitData.ensure_overlays()
	GameWorld.build_terrain_mesh(self)
	var old_ground := get_node_or_null("../Ground/MeshInstance3D")
	if old_ground != null:
		old_ground.visible = false
	_build_ui()
	_spawn_armies()
	_shot_dir = OS.get_user_data_dir() + "/screenshots"
	DirAccess.make_dir_recursive_absolute(_shot_dir)
	print("[BattleManager] screenshot dir: ", _shot_dir)
	if OS.get_environment("TW_PROJ_DEBUG") != "":
		call_deferred("_debug_projection")
	if OS.get_environment("TW_SELFTEST") != "":
		var t = load("res://test_phase2.gd").new()
		t.name = "SelfTest"
		add_child(t)
	if OS.get_environment("TW_DRAGTEST") != "":
		call_deferred("_run_dragtest")
	if OS.get_environment("TW_MARKER_SHOT") != "":
		call_deferred("_run_marker_shot")


# Pulls every tunable out of data/settings.json (mods/ overlay wins). Missing
# keys keep the built-in defaults, so a partial file is safe.
func _load_settings() -> void:
	units_per_column = maxi(Settings.geti("battle.units_per_column", units_per_column), 1)
	column_gap = Settings.getf("battle.column_gap", column_gap)
	var st: Array = Settings.getarr("battle.spawn_types", spawn_types)
	if not st.is_empty():
		spawn_types = st
	grid_rebuild_interval = maxf(Settings.getf("sim.grid_rebuild_interval", grid_rebuild_interval), 0.01)
	par_interval = maxf(Settings.getf("sim.parallel_scan_interval", par_interval), 0.05)
	par_min_units = maxi(Settings.geti("sim.parallel_min_units", par_min_units), 1)
	speed_min = clampf(Settings.getf("battle.speed_min", speed_min), 0.05, 1.0)
	speed_max = maxf(Settings.getf("battle.speed_max", speed_max), speed_min * 2.0)
	speed_step = clampf(Settings.getf("battle.speed_step", speed_step), 0.05, speed_max)
	click_pick_radius_px = maxf(Settings.getf("ui.click_pick_radius_px", click_pick_radius_px), 8.0)
	drag_click_threshold_px = maxf(Settings.getf("ui.drag_click_threshold_px", drag_click_threshold_px), 1.0)
	formation_spacing = maxf(Settings.getf("ui.formation_spacing", formation_spacing), 0.5)
	var rom := str(Settings.gets("battle.ranged_order_mode", "range")).to_lower()
	ranged_order_mode = "melee" if rom == "melee" else "range"
	_pane_refresh = maxf(Settings.getf("ui.pane_refresh", _pane_refresh), 0.05)
	battle_speed = clampf(battle_speed, speed_min, speed_max)
	# If the configured pan gesture uses the right button, a right-drag pans
	# instead of issuing an order (handled in _unhandled_input).
	var pb = Settings.parse_button(str(Settings.gets("camera.pan_button", "none")))
	_right_is_pan_button = pb != null and int(pb["button"]) == MOUSE_BUTTON_RIGHT


# ---------------------------------------------------------------------------
# Drag-box visual regression test (TW_DRAGTEST=1): drives a scripted LMB drag
# at several camera angles and screenshots mid-drag.
# ---------------------------------------------------------------------------
const DRAGTEST_SHOTS := [
	{"dist": 60.0, "height": 50.0},  # default angled view
	{"dist": 95.0, "height": 14.0},  # low grazing angle
	{"dist": 25.0, "height": 100.0}, # near top-down
	{"dist": 40.0, "height": 6.0},   # very low, almost horizontal
]

func _run_dragtest() -> void:
	var vp := get_viewport()
	var sz: Vector2 = vp.get_visible_rect().size
	for cfg in DRAGTEST_SHOTS:
		var cam := vp.get_camera_3d()
		if cam != null:
			cam.global_position = Vector3(0.0, float(cfg["height"]), float(cfg["dist"]))
			cam.look_at(Vector3.ZERO, Vector3.UP)
		await get_tree().create_timer(0.7).timeout
		var start := Vector2(sz.x * 0.35, sz.y * 0.35)
		var endp := Vector2(sz.x * 0.65, sz.y * 0.65)
		vp.push_input(_mk_mouse_btn(MOUSE_BUTTON_LEFT, true, start))
		for s in range(1, 9):
			vp.push_input(_mk_mouse_motion(start.lerp(endp, float(s) / 8.0)))
			await get_tree().process_frame
		_capture_screenshot("drag_h%d_d%d" % [int(cfg["height"]), int(cfg["dist"])] )
		await get_tree().create_timer(0.25).timeout
		vp.push_input(_mk_mouse_btn(MOUSE_BUTTON_LEFT, false, endp))
		await get_tree().create_timer(0.35).timeout
		print("[DRAGTEST] h=%d d=%d selected=%d/%d" % [
			int(cfg["height"]), int(cfg["dist"]), selection.size(), player_units.size()])
	print("[DRAGTEST] done")
	get_tree().quit()

# ---------------------------------------------------------------------------
# Order-marker visual check (TW_MARKER_SHOT=1): selects a mixed group, issues
# move orders, then an attack order, screenshotting each state so the arrow /
# range-ring rendering can be eyeballed without playing by hand.
# ---------------------------------------------------------------------------

func _run_marker_shot() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam != null:
		cam.global_position = Vector3(0.0, 26.0, 42.0)
		cam.look_at(Vector3.ZERO, Vector3.UP)
	await get_tree().create_timer(1.0).timeout

	# Mixed selection including ranged units: move orders (arrows) plus the
	# range rings that should appear under archers/cavalry support.
	_clear_selection()
	var took := 0
	for u in player_units:
		if not _alive(u):
			continue
		if str(u.type_id) == "archer" or str(u.type_id) == "cavalry" or took < 3:
			selection.append(u)
		took += 1
		if selection.size() >= 8:
			break
	_issue_orders_to(Vector3(6.0, 0.0, -14.0))
	await get_tree().create_timer(0.8).timeout
	print("[MARKER] sel=%d arrows=%d rings=%d enabled=%s vis=%s" % [
		selection.size(), _markers._arrow_pool.size(), _markers._ring_pool.size(),
		str(_markers.enabled), str(_markers.visible)])

	# Attack orders on an enemy: arrows should switch to the attack colour.
	var foe = null
	for e in enemy_units:
		if is_instance_valid(e) and not e.dead:
			foe = e
			break
	if foe != null:
		_clear_selection()
		took = 0
		for u in player_units:
			if took >= 9 or not _alive(u):
				continue
			selection.append(u)
			took += 1
		_issue_orders_to(foe.global_position)
		await get_tree().create_timer(0.8).timeout
	_capture_screenshot("markers_attack")
	print("[MARKER] done: markers=%s" % ("ok" if _markers != null else "MISSING"))
	get_tree().quit()


func _mk_mouse_btn(button: int, pressed: bool, pos: Vector2) -> InputEventMouseButton:
	var e := InputEventMouseButton.new()
	e.button_index = button
	e.pressed = pressed
	e.position = pos
	e.global_position = pos
	return e

func _mk_mouse_motion(pos: Vector2) -> InputEventMouseMotion:
	var e := InputEventMouseMotion.new()
	e.position = pos
	e.global_position = pos
	return e


func _debug_projection() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		print("[PROJ] no camera")
		return
	print("[PROJ] viewport size: ", get_viewport().get_visible_rect().size)
	for u in player_units:
		var sp := cam.unproject_position(u.global_position + Vector3(0, 1.2, 0))
		print("[PROJ] %s world=%s screen=%s" % [u.name, u.global_position, sp])


# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

func _build_ui() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)

	_status_label = Label.new()
	_status_label.position = Vector2(16, 12)
	_status_label.add_theme_font_size_override("font_size", 18)
	_status_label.text = ""
	layer.add_child(_status_label)

	var help := Label.new()
	help.position = Vector2(16, 40)
	help.add_theme_font_size_override("font_size", 13)
	help.modulate = Color(1, 1, 1, 0.75)
	help.text = "LMB: select   Drag LMB: box select\n" \
		+ "Drag RMB: move order (formation preview)\n" \
		+ "Click RMB on enemy: attack order   Tab: all\n" \
		+ "1-9: recall group   Ctrl+1-9: group/ungroup\n" \
		+ "Shift+1-5: spawn unit   F12: screenshot\n" \
		+ "Space: pause   , / .: battle speed -/+\n" \
		+ "Pane row: click = only this, Ctrl+click = add\n" \
		+ "WASD: move   Z/X: height   QEF/R: rotate\n" \
		+ "Wheel: scroll up/down   MMB-drag: orbit view\n" \
		+ "Arrows: orders   Rings: ranged range\n" \
		+ "Units panel: toggle volley/charge, ammo shown"
	layer.add_child(help)
	_build_speed_bar(layer)

	# Selection drag box: a translucent filled rectangle plus an outline.
	# (It used to be a Line2D with only start+end points, which drew a lone
	# diagonal line that read as "no box" at most camera angles.)
	_drag_fill = Polygon2D.new()
	_drag_fill.color = Color(0.3, 0.8, 1.0, 0.22)
	_drag_fill.visible = false
	layer.add_child(_drag_fill)
	_drag_border = Line2D.new()
	_drag_border.width = 2.0
	_drag_border.default_color = Color(0.35, 0.85, 1.0, 0.95)
	_drag_border.visible = false
	layer.add_child(_drag_border)

	_preview_root = Node2D.new()
	layer.add_child(_preview_root)

	# Selection pane (top-right): click a row to toggle that unit's selection.
	# (speed bar built by _build_speed_bar, called above)

	var pane_w := Settings.getf("ui.pane_width", 236.0)
	var pane_h := Settings.getf("ui.pane_height", 620.0)
	var pane_margin := Settings.getf("ui.pane_margin", 16.0)
	# The panel is pinned to the TOP-RIGHT corner. With those anchors set, `posi-
	# tion`/offsets are measured from the RIGHT edge, so a positive x (the old
	# `vp_sz.x - pane_w - 16`) pushed the whole panel off-screen — which is why
	# the unit panel appeared to be missing entirely. Set offsets explicitly and
	# re-pin on resize.
	var pane_panel := PanelContainer.new()
	layer.add_child(pane_panel)
	pane_panel.anchor_left = 1.0
	pane_panel.anchor_right = 1.0
	pane_panel.anchor_top = 0.0
	pane_panel.anchor_bottom = 0.0
	pane_panel.offset_left = -(pane_w + pane_margin)
	pane_panel.offset_right = -pane_margin
	pane_panel.offset_top = pane_margin
	pane_panel.offset_bottom = pane_margin + pane_h
	# Give the panel a visible background so it reads as a panel.
	var pane_style := StyleBoxFlat.new()
	pane_style.bg_color = Color(0.07, 0.09, 0.13, 0.82)
	pane_style.border_color = Color(0.35, 0.45, 0.6, 0.9)
	pane_style.set_border_width_all(1)
	pane_style.set_content_margin_all(6.0)
	pane_panel.add_theme_stylebox_override("panel", pane_style)
	_pane_panel = pane_panel
	# CanvasLayer has no resize signal; the viewport reports window resizes.
	get_viewport().size_changed.connect(_layout_pane)
	# Fixed-size inner column: title, the ranged-orders toggle, then a scrolling
	# row list. Without this the panel grew past its configured height whenever
	# the army was large enough to need more room than fits on screen.
	var pane_body := VBoxContainer.new()
	pane_body.name = "PaneBody"
	pane_panel.add_child(pane_body)
	_pane_panel.clip_contents = true
	var pane_title := Label.new()
	pane_title.name = PANE_TITLE_NAME
	pane_title.text = "Units\nrow: click = only this unit\n" \
			+ "Ctrl+click = add to selection\n" \
			+ "Groups: 1-9 recall, Ctrl+1-9 assign\n" \
			+ "Toggle below: volley or charge"
	pane_title.add_theme_font_size_override("font_size", 11)
	pane_title.add_theme_color_override("font_color", Color(0.7, 0.78, 0.9))
	pane_body.add_child(pane_title)
	# A ranged orders: right-click on an enemy either makes ranged units volley
	# from their own range or charge in to melee. Lives outside the row list so
	# it survives pane refreshes.
	_ranged_toggle = Button.new()
	_ranged_toggle.name = PANE_TOGGLE_NAME
	_ranged_toggle.focus_mode = Control.FOCUS_NONE
	_ranged_toggle.add_theme_font_size_override("font_size",
			Settings.geti("ui.pane_row_font", 12))
	_ranged_toggle.pressed.connect(_on_ranged_toggle)
	pane_body.add_child(_ranged_toggle)
	_update_ranged_toggle()
	# Row list scrolls when the army outgrows the panel; the title and toggle
	# stay pinned above it.
	var pane_scroll := ScrollContainer.new()
	pane_scroll.name = "PaneScroll"
	pane_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	pane_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	pane_body.add_child(pane_scroll)
	_pane = VBoxContainer.new()
	_pane.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	pane_scroll.add_child(_pane)
	# Nothing in the UI may take keyboard focus: a focused Button would swallow
	# Space/Enter (the old double-toggle bug) and eat Tab (select-all regression).
	_markers = OrderMarkers.new()
	_markers.name = "OrderMarkers"
	add_child(_markers)
	_set_focus_free(layer)


# ---------------------------------------------------------------------------
# Battle speed control bar
# ---------------------------------------------------------------------------

# Keeps every Control in a subtree out of the keyboard-focus chain (see the
# note on _input() above for why this matters).
# Re-pin the unit panel to the top-right corner when the window is resized.
func _layout_pane() -> void:
	if _pane_panel == null:
		return
	var pane_w := Settings.getf("ui.pane_width", 236.0)
	var pane_h := Settings.getf("ui.pane_height", 620.0)
	var pane_margin := Settings.getf("ui.pane_margin", 16.0)
	_pane_panel.offset_left = -(pane_w + pane_margin)
	_pane_panel.offset_right = -pane_margin
	_pane_panel.offset_top = pane_margin
	_pane_panel.offset_bottom = pane_margin + pane_h
	# A PanelContainer is itself a Container: give it an explicit size so content
	# growth cannot push it past the bottom edge (the row list scrolls instead).
	_pane_panel.custom_minimum_size = Vector2(pane_w, pane_h)


# Keeps every Control in a subtree out of the keyboard-focus chain (see the
# note on _input() above for why this matters).
func _set_focus_free(node: Node) -> void:
	for c in node.get_children():
		if c is Control:
			(c as Control).focus_mode = Control.FOCUS_NONE
		_set_focus_free(c)


func _build_speed_bar(layer: CanvasLayer) -> void:
	_speed_bar = HBoxContainer.new()
	_speed_bar.size = Vector2(420, 36)
	layer.add_child(_speed_bar)

	_pause_btn = Button.new()
	_pause_btn.text = "\u23f8 Pause"
	_pause_btn.add_theme_font_size_override("font_size", 13)
	_pause_btn.tooltip_text = "Pause/resume the battle simulation (Space)"
	_pause_btn.pressed.connect(_toggle_pause)
	_speed_bar.add_child(_pause_btn)

	for preset in [0.5, 1.0, 2.0]:
		var b := Button.new()
		b.text = _fmt_speed(float(preset))
		b.add_theme_font_size_override("font_size", 13)
		b.pressed.connect(_set_speed.bind(float(preset)))
		_speed_bar.add_child(b)

	_speed_slider = HSlider.new()
	_speed_slider.min_value = speed_min
	_speed_slider.max_value = speed_max
	_speed_slider.step = 0.25
	_speed_slider.value = battle_speed
	_speed_slider.custom_minimum_size = Vector2(140, 0)
	_speed_slider.tooltip_text = "Battle speed (fine control)"
	_speed_slider.value_changed.connect(_on_speed_slider)
	_speed_bar.add_child(_speed_slider)

	_speed_lbl = Label.new()
	_speed_lbl.text = "1\u00d7"
	_speed_lbl.add_theme_font_size_override("font_size", 14)
	_speed_lbl.custom_minimum_size = Vector2(44, 0)
	_speed_bar.add_child(_speed_lbl)
	_refresh_speed_ui()


func get_sim_scale() -> float:
	# Authoritative simulation time scale read by every unit.
	return 0.0 if battle_paused else battle_speed


static func _fmt_speed(v: float) -> String:
	var s := str(snappedf(v, 0.25))
	return s + "\u00d7"


func _toggle_pause() -> void:
	battle_paused = not battle_paused
	_refresh_speed_ui()


func _set_speed(v: float) -> void:
	battle_paused = false
	battle_speed = clampf(v, speed_min, speed_max)
	_refresh_speed_ui()


func _on_speed_slider(v: float) -> void:
	battle_paused = false
	battle_speed = v
	_refresh_speed_ui()


func _change_speed(step: float) -> void:
	_set_speed(battle_speed + step)


func _refresh_speed_ui() -> void:
	if _speed_slider != null:
		_speed_slider.value = battle_speed
	if _speed_lbl != null:
		_speed_lbl.text = "\u23f8 PAUSED" if battle_paused else _fmt_speed(battle_speed)
	if _pause_btn != null:
		_pause_btn.text = "\u25b6 Play" if battle_paused else "\u23f8 Pause"
	if _speed_bar != null:
		var sz: Vector2 = get_viewport().get_visible_rect().size
		_speed_bar.position = Vector2(16, maxf(sz.y - 52.0, 8.0))


func _spawn_armies() -> void:
	var player_x := -GameWorld.spawn_x
	var enemy_x := GameWorld.spawn_x
	# Auto-column any modded unit types missing from the layout.
	var layout := ARMY_LAYOUT.duplicate()
	var extra_z := 22.0
	for type_id in UnitData.TYPES.keys():
		if not layout.has(type_id):
			layout[type_id] = extra_z
			extra_z += column_gap
	for type_id in layout:
		for i in units_per_column:
			var z := float(layout[type_id]) + (i - 1) * column_gap
			_spawn_unit(type_id, 0, Vector3(player_x, 0, z))
			_spawn_unit(type_id, 1, Vector3(enemy_x, 0, z))


func _spawn_unit(type_id: String, team: int, pos: Vector3) -> Node3D:
	var u := UnitScript.new()
	u.name = "%s_%d" % [type_id, get_tree().get_node_count() ]
	add_child(u)
	# Stable simulation index (never reused) for the spatial grid and the
	# parallel target scans.
	u.sim_index = _all_units.size()
	_all_units.append(u)
	u.setup(type_id, team)
	u.global_position = pos
	u.add_to_group("units")
	if team == 0:
		player_units.append(u)
	else:
		enemy_units.append(u)
	return u


# ---------------------------------------------------------------------------
# Input: selection and commands
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Keyboard is handled in _input(), NOT in _unhandled_input().
#
# Reason (this was the "Tab no longer selects all" regression): Godot's GUI
# focus-navigation pass runs between _input() and _unhandled_input(), and it
# CONSUMES Tab as soon as any focusable Control exists in the scene. Before
# phase 5 there were no Controls, so Tab fell through to _unhandled_input; the
# moment the selection pane added Buttons, Tab started getting eaten and never
# reached our handler. Handling keys in _input() runs before the GUI pass, so
# hotkeys work no matter which control has focus. (All UI buttons are also set
# to FOCUS_NONE for the same reason — see _build_ui.)
#
# Space double-toggling had the same root cause from the other side: clicking a
# Button gave it keyboard focus, so pressing Space fired BOTH the focused
# Button's activation and our hotkey -> two toggles per press (a no-op). With
# FOCUS_NONE buttons there is exactly one handler.
# ---------------------------------------------------------------------------
func _input(event: InputEvent) -> void:
	if event is InputEventKey:
		_handle_key(event)
	elif event is InputEventMouseButton and event.pressed:
		# Remember the modifier state at press time: pane rows use it to decide
		# click-vs-ctrl+click selection semantics.
		var mb := event as InputEventMouseButton
		_ctrl_held_at_press = mb.ctrl_pressed or mb.meta_pressed


func _handle_key(event: InputEventKey) -> void:
	if event.echo:
		return # key auto-repeat must not spam-toggle pause / speed etc.
	if not event.pressed:
		return

	var commands: Dictionary = Settings.section("input").get("commands", {})
	# Screenshots stay available even after the battle ends.
	if Settings.command_matches(event, str(commands.get("screenshot", "f12"))):
		_capture_screenshot("manual")
		return
	if battle_over:
		return

	if Settings.command_matches(event, str(commands.get("pause", "space"))):
		_toggle_pause()
	elif Settings.command_matches(event, str(commands.get("speed_down", "comma"))):
		_change_speed(-speed_step)
	elif Settings.command_matches(event, str(commands.get("speed_up", "period"))):
		_change_speed(speed_step)
	elif Settings.command_matches(event, str(commands.get("select_all", "tab"))):
		_select_all()
	elif Settings.command_matches(event, str(commands.get("deselect", "escape"))):
		_clear_selection()
	elif _handle_group_key(event):
		pass


# Group keys are ranges (1-9 by default) with configurable modifiers, so a mod
# can rebind them in data/settings.json.
func _handle_group_key(event: InputEventKey) -> bool:
	var first_b = Settings.parse_binding(str(Settings.gets("input.group_first_key", "1")))
	if first_b == null:
		return false
	var first: Dictionary = first_b
	var first_kc: int = int(first["keycode"])
	var count := Settings.geti("input.group_count", 9)
	var spawn_count := Settings.geti("input.spawn_count", spawn_types.size())
	var assign_mod := str(Settings.gets("input.group_assign_modifier", "ctrl"))
	var spawn_mod := str(Settings.gets("input.spawn_modifier", "shift"))
	for i in count:
		if event.keycode != first_kc + i and event.physical_keycode != first_kc + i:
			continue
		if assign_mod != "" and Settings.modifier_held(event, assign_mod):
			_assign_group(i + 1)
		elif spawn_mod != "" and i < spawn_count \
				and Settings.modifier_held(event, spawn_mod):
			_spawn_friendly_at_camera(str(spawn_types[i]))
		else:
			_select_group(i + 1)
		return true
	return false


func _unhandled_input(event: InputEvent) -> void:
	if battle_over:
		return

	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if OS.get_environment("TW_INPUT_DEBUG") != "":
			print("[BH] mouse btn pressed=%s index=%d pos=%s" % [mb.pressed, mb.button_index, mb.position])
		if mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT:
			_drag_active = true
			_drag_start = mb.position
			_drag_end = mb.position
			_set_drag_rect(_drag_start, _drag_end)
		elif not mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT and _drag_active:
			_drag_active = false
			_drag_fill.visible = false
			_drag_border.visible = false
			if mb.position.distance_to(_drag_start) > drag_click_threshold_px:
				_box_select()
			else:
				_click_select(mb.position)
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_RIGHT:
			_drag_start = mb.position
			_rmb_dragging = true
			_update_order_preview()
		elif not mb.pressed and mb.button_index == MOUSE_BUTTON_RIGHT and _rmb_dragging:
			_rmb_dragging = false
			_clear_order_preview()
			# If the right button is configured as the camera-pan button, a
			# right-drag is a pan gesture, not an order.
			var was_pan := _right_is_pan_button \
					and mb.position.distance_to(_drag_start) > drag_click_threshold_px
			if selection.size() > 0 and not was_pan:
				_issue_move_order(mb.position)

	elif event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		_last_mouse_pos = mm.position
		if _drag_active:
			# Rebuild the whole rectangle each motion event (Line2D.points
			# returns a COPY, so element writes are lost otherwise).
			_drag_end = mm.position
			_set_drag_rect(_drag_start, mm.position)
			if _drag_start.distance_to(mm.position) > drag_click_threshold_px:
				_drag_fill.visible = true
				_drag_border.visible = true
		elif _rmb_dragging:
			_update_order_preview()

	# Key events are deliberately NOT handled here any more: they go through
	# _input()/_handle_key() instead (see above). Handling them in both passes
	# double-fired every hotkey, because a key event reached the node twice on
	# some paths and the GUI focus pass could consume it otherwise.


func _alive(u) -> bool:
	# queue_free() leaves "previously freed" references behind; property
	# access on those throws, so always validate before touching a unit.
	return is_instance_valid(u) and not u.dead


func _ground_point_from_screen(screen_pos: Vector2) -> Vector3:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return Vector3.ZERO
	var from := cam.project_ray_origin(screen_pos)
	var dir := cam.project_ray_normal(screen_pos)
	if absf(dir.y) < 0.001:
		return from + dir * 200.0
	var t := -from.y / dir.y # intersect y = 0 plane
	if t < 0.0:
		t = 200.0
	return from + dir * t


func _click_select(screen_pos: Vector2) -> void:
	# Screen-space picking: project each unit to the screen and select the
	# closest one within a pixel radius. Works at any camera zoom/angle,
	# unlike a ground-ray pick which fails near the horizon.
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var best = null
	var best_dist := click_pick_radius_px
	for u in player_units:
		if not _alive(u):
			continue
		var sp := cam.unproject_position(u.global_position + Vector3(0, 1.2, 0))
		var d := screen_pos.distance_to(sp)
		if d < best_dist:
			best_dist = d
			best = u
	_clear_selection()
	if best:
		best.set_selected(true)
		selection.append(best)


# Keeps the drag rectangle an axis-aligned, closed quad regardless of drag
# direction — correct at every camera angle because it works purely in
# screen space.
func _set_drag_rect(a: Vector2, b: Vector2) -> void:
	var p1 := Vector2(minf(a.x, b.x), minf(a.y, b.y))
	var p2 := Vector2(maxf(a.x, b.x), maxf(a.y, b.y))
	var pts := PackedVector2Array([
		p1, Vector2(p2.x, p1.y), p2, Vector2(p1.x, p2.y)])
	_drag_fill.polygon = pts
	pts.append(pts[0]) # close the outline
	_drag_border.points = pts


func _box_select() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var rect := Rect2(
		Vector2(minf(_drag_start.x, _drag_end.x), minf(_drag_start.y, _drag_end.y)),
		(_drag_end - _drag_start).abs()
	)
	_clear_selection()
	for u in player_units:
		if not _alive(u):
			continue
		# Ignore units behind the camera plane: unproject_position mirrors
		# their screen position otherwise, which mis-selects at low angles.
		var to_u = u.global_position - cam.global_position
		if to_u.dot(cam.global_basis.z) > 0.0:
			continue
		var sp := cam.unproject_position(u.global_position + Vector3(0, 1.2, 0))
		if rect.has_point(sp):
			u.set_selected(true)
			selection.append(u)


func _select_all() -> void:
	_clear_selection()
	for u in player_units:
		if _alive(u):
			u.set_selected(true)
			selection.append(u)


func _assign_group(n: int) -> void:
	if selection.is_empty():
		_status_label.text = "Nothing selected — select units first (LMB)"
		return
	if not unit_groups.has(n):
		unit_groups[n] = []
	var g: Array = unit_groups[n]
	var all_in := true
	for u in selection:
		if not _alive(u) or not g.has(u):
			all_in = false
			break
	if all_in:
		# Pressing the same key again ungroups the selection.
		for u in selection:
			g.erase(u)
		if g.is_empty():
			unit_groups.erase(n)
		_status_label.text = "Ungrouped selection from group %d" % n
	else:
		for u in selection:
			if _alive(u) and not g.has(u):
				g.append(u)
		_status_label.text = "Grouped %d units into group %d" % [g.size(), n]


func _select_group(n: int) -> void:
	_clear_selection()
	if unit_groups.has(n):
		for u in unit_groups[n]:
			if _alive(u):
				u.set_selected(true)
				selection.append(u)


# ---------------------------------------------------------------------------
# Selection pane
#
# Layout rules (phase 7):
#   * Units that belong to a group are sorted so all members of a group sit
#     ADJACENT, wrapped in a bordered box with a "Group N" header, in numeric
#     group order. Ungrouped units follow in spawn order.
#   * A unit that belongs to several groups is listed once, under its lowest
#     group number (no duplicate rows).
#   * Selected rows are unmistakable: filled accent background tinted with the
#     unit's own colour, a 2px bright border, white text and a "\u25b6" marker.
#     The old cue (slightly darker text) was nearly impossible to see.
# ---------------------------------------------------------------------------
func _pane_sections() -> Array:
	var sections: Array = []
	var lowest_group := {} # unit instance id -> smallest group number it belongs to
	for g in unit_groups:
		var gi: int = int(g)
		for u in unit_groups[g]:
			if not _alive(u):
				continue
			var key: int = u.get_instance_id()
			if not lowest_group.has(key) or int(lowest_group[key]) > gi:
				lowest_group[key] = gi
	var sorted_keys := unit_groups.keys()
	sorted_keys.sort()
	for g in sorted_keys:
		var members: Array = []
		for u in unit_groups[g]:
			if _alive(u) and int(lowest_group.get(u.get_instance_id(), -1)) == int(g):
				members.append(u)
		if not members.is_empty():
			sections.append({"header": "Group %d" % int(g), "units": members})
	var loose: Array = []
	for u in player_units:
		if _alive(u) and not lowest_group.has(u.get_instance_id()):
			loose.append(u)
	sections.append({"header": "", "units": loose})
	return sections


func _refresh_pane() -> void:
	if _pane == null:
		return
	for i in range(_pane.get_child_count() - 1, -1, -1):
		var c := _pane.get_child(i)
		if c.name == PANE_TITLE_NAME or c.name == PANE_TOGGLE_NAME:
			continue
		_pane.remove_child(c)
		c.free()
	var sections := _pane_sections()
	for sec in sections:
		var header: String = str(sec["header"])
		if header != "":
			var hdr := Label.new()
			hdr.name = "GroupHeader_%s" % header.validate_node_name().to_lower()
			hdr.text = "\u2014 %s \u2014" % header
			hdr.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
			hdr.add_theme_font_size_override("font_size", 10)
			hdr.add_theme_color_override("font_color", PANE_GROUP_COLOR)
			_pane.add_child(hdr)
			var box := PanelContainer.new()
			box.name = "GroupBox_%s" % header.validate_node_name().to_lower()
			box.add_theme_stylebox_override("panel", _group_box_style())
			var inner := VBoxContainer.new()
			inner.add_theme_constant_override("separation", 1)
			box.add_child(inner)
			for u in sec["units"]:
				inner.add_child(_make_row(u))
			_pane.add_child(box)
		else:
			if sections.size() > 1:
				var div := Label.new()
				div.name = "PaneDivider"
				div.text = "\u2014 ungrouped \u2014"
				div.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
				div.add_theme_font_size_override("font_size", 10)
				div.add_theme_color_override("font_color", Color(0.55, 0.58, 0.63))
				_pane.add_child(div)
			for u in sec["units"]:
				_pane.add_child(_make_row(u))


# Flips whether right-click attack orders make ranged units volley or charge.
func _on_ranged_toggle() -> void:
	ranged_order_mode = "melee" if ranged_order_mode == "range" else "range"
	_update_ranged_toggle()


func _update_ranged_toggle() -> void:
	if _ranged_toggle == null:
		return
	# Kept short: the panel column is a fixed width, and a wide label would push
	# the whole panel past the right edge of the screen.
	var volley := ranged_order_mode != "melee"
	_ranged_toggle.text = ("Ranged orders: VOLLEY" if volley else "Ranged orders: CHARGE")
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.12, 0.34, 0.22, 0.9) if volley else Color(0.34, 0.2, 0.12, 0.9)
	sb.border_color = Color(0.5, 0.8, 0.6) if volley else Color(0.8, 0.6, 0.45)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(4.0)
	_ranged_toggle.add_theme_stylebox_override("normal", sb)
	_ranged_toggle.add_theme_color_override("font_color", Color.WHITE)


func _group_box_style() -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.16, 0.22, 0.34, 0.35)
	sb.border_color = PANE_GROUP_COLOR
	sb.set_border_width_all(1)
	sb.set_content_margin_all(3.0)
	return sb


func _make_row(u) -> Button:
	var data: Dictionary = UnitData.get_data(u.type_id)
	var pct := int(clampf(u.hp / u.max_hp, 0.0, 1.0) * 100.0)
	var b := Button.new()
	b.name = "Row_%d" % u.get_instance_id()
	b.focus_mode = Control.FOCUS_NONE
	b.text = "%s  %d%%" % [str(data["display"]), pct]
	if u.ammo_left >= 0:
		b.text += "  (%d)" % u.ammo_left # arrows left, if the type has ammunition
	b.add_theme_font_size_override("font_size", Settings.geti("ui.pane_row_font", 12))
	var accent: Color = data["color"]
	accent.a = 1.0
	var sel: bool = u.selected
	if sel:
		b.text = PANE_SELECTED_PREFIX + b.text
	_apply_row_style(b, accent, font_color_for(sel), sel)
	b.pressed.connect(_on_pane_row.bind(u))
	return b


static func font_color_for(selected: bool) -> Color:
	return Color(1.0, 1.0, 1.0) if selected else PANE_PLAIN_TEXT


func _apply_row_style(b: Button, accent: Color, font_color: Color,
		selected: bool = false) -> void:
	# Selected rows: filled tint of the unit's own colour + bright border.
	var normal := StyleBoxFlat.new()
	normal.bg_color = accent.lerp(Color.WHITE, 0.25) if selected \
			else Color(0.10, 0.12, 0.16, 0.72)
	normal.set_content_margin_all(4.0)
	normal.set_border_width_all(2 if selected else 0)
	normal.border_color = accent.lightened(0.4) if selected else Color(0, 0, 0, 0)
	var hover := StyleBoxFlat.new()
	hover.bg_color = (accent.lerp(Color.WHITE, 0.45) if selected \
			else Color(0.17, 0.20, 0.26, 0.85))
	hover.set_content_margin_all(4.0)
	hover.set_border_width_all(2 if selected else 0)
	hover.border_color = accent.lightened(0.5) if selected else Color(0, 0, 0, 0)
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		b.add_theme_stylebox_override(state, normal if state == "normal" else hover)
	b.add_theme_color_override("font_color", font_color)
	b.add_theme_color_override("font_hover_color", Color(1, 1, 1))
	b.add_theme_color_override("font_pressed_color", Color(1, 1, 1))


func _on_pane_row(u) -> void:
	if not _alive(u):
		return
	var ctrl := _ctrl_held_at_press or Input.is_key_pressed(KEY_CTRL)
	if ctrl:
		# Ctrl+click: add to / remove from the current selection (TW behaviour).
		if selection.has(u):
			selection.erase(u)
			u.set_selected(false)
		else:
			u.set_selected(true)
			selection.append(u)
	else:
		# Plain click: make this unit the ONLY selected unit.
		_clear_selection()
		u.set_selected(true)
		selection.append(u)


func _clear_selection() -> void:
	for u in selection:
		if is_instance_valid(u):
			u.set_selected(false)
	selection.clear()


func _enemy_near(point: Vector3, radius: float):
	var best = null
	var best_dist := radius
	for u in enemy_units:
		if not _alive(u):
			continue
		var d := Vector2(point.x - u.global_position.x, point.z - u.global_position.z).length()
		if d < best_dist:
			best_dist = d
			best = u
	return best


func _issue_move_order(screen_pos: Vector2) -> void:
	_issue_orders_to(_ground_point_from_screen(screen_pos))


func _issue_orders_to(point: Vector3) -> void:
	if selection.is_empty():
		return
	var bound := GameWorld.map_half - 4.0
	point.x = clampf(point.x, -bound, bound)
	point.z = clampf(point.z, -bound, bound)

	# Right-clicking an enemy issues a focused attack order instead.
	var target = _enemy_near(point, 3.0)
	if target != null:
		for u in selection:
			if _alive(u):
				# Ranged types either hold at weapon range and volley, or charge,
				# according to the mode selected in the Units panel.
				u.command_attack(target, ranged_order_mode == "range")
		return

	# Arrange selected units in a grid around the click point so they don't stack.
	var slots := _formation_slots(point)
	var idx := 0
	for u in selection:
		if not _alive(u):
			continue
		u.command_move(point, slots[idx] - point)
		idx += 1


# Grid formation slots around an origin. Shared by the live RMB drag preview
# and the issued orders so the preview always matches the real placement.
func _formation_slots(origin: Vector3) -> Array:
	var n := maxi(selection.size(), 1)
	var cols := int(ceil(sqrt(float(n))))
	var rows := int(ceil(float(n) / float(cols)))
	var spacing := formation_spacing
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


func _update_order_preview() -> void:
	_clear_order_preview()
	if not _rmb_dragging or selection.is_empty():
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var point := _ground_point_from_screen(_last_mouse_pos)
	var prev_clamp := Settings.getf("ui.order_preview_clamp", 46.0)
	point.x = clampf(point.x, -prev_clamp, prev_clamp)
	point.z = clampf(point.z, -prev_clamp, prev_clamp)
	point.x = clampf(point.x, -(GameWorld.map_half - 4.0), GameWorld.map_half - 4.0)
	point.z = clampf(point.z, -(GameWorld.map_half - 4.0), GameWorld.map_half - 4.0)
	var over_enemy := _enemy_near(point, 4.0) != null
	var col := Color(1.0, 0.45, 0.45, 0.9) if over_enemy else Color(0.6, 1.0, 0.7, 0.9)
	for slot: Vector3 in _formation_slots(point):
		var line := Line2D.new()
		line.width = 2.0
		line.default_color = col
		for corner: Vector3 in [slot + Vector3(-0.9, 0, -0.9), slot + Vector3(0.9, 0, -0.9),
				slot + Vector3(0.9, 0, 0.9), slot + Vector3(-0.9, 0, 0.9)]:
			line.add_point(cam.unproject_position(corner))
		line.add_point(line.get_point_position(0))
		_preview_root.add_child(line)


func _clear_order_preview() -> void:
	for c in _preview_root.get_children():
		c.queue_free()


func _spawn_friendly_at_camera(type_id: String) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var fwd := -cam.global_basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var pos := cam.global_position + fwd * 25.0
	var bound := GameWorld.map_half - 4.0
	pos.x = clampf(pos.x, -bound, bound)
	pos.z = clampf(pos.z, -bound, bound)
	pos.y = 0.0
	_spawn_unit(type_id, 0, pos)


# ---------------------------------------------------------------------------
# Game loop: win detection and status
# ---------------------------------------------------------------------------

func _process(delta: float) -> void:
	player_units = player_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	enemy_units = enemy_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	selection = selection.filter(func(u): return is_instance_valid(u) and not u.dead)
	_all_units = _all_units.filter(func(u): return is_instance_valid(u))

	_maintain_sim(delta)

	# Autoscreenshot support for remote/headless testing.
	if _shot_count < MAX_AUTOSHOOTS:
		_shot_timer += delta
		if _shot_timer >= AUTOSHOT_INTERVAL:
			_shot_timer = 0.0
			_capture_screenshot("auto")

	# Ground order markers (arrows + ranged range rings) for the selection.
	if _markers != null:
		_markers.refresh(selection)

	# Selection pane refresh (throttled).
	_pane_refresh -= delta
	if _pane_refresh <= 0.0:
		_pane_refresh = 0.3
		_refresh_pane()

	if battle_over:
		return

	if player_units.is_empty():
		_end_battle("DEFEAT — your army was wiped out")
	elif enemy_units.is_empty():
		_end_battle("VICTORY — the enemy army is destroyed")


var _headless_probe := false

func display_is_headless() -> bool:
	# The dummy renderer has no viewport texture; skip captures there.
	var dn := DisplayServer.get_name().to_lower()
	if not _headless_probe:
		_headless_probe = true
		print("[BattleManager] DisplayServer: ", dn)
	return dn.contains("headless") or dn == "" or get_viewport() == null


func _capture_screenshot(tag: String) -> void:
	if display_is_headless():
		return
	var vp := get_viewport()
	if vp == null:
		return
	var img := vp.get_texture().get_image()
	if img == null or img.is_empty():
		print("[BattleManager] screenshot skipped: viewport not renderable")
		return
	_shot_count += 1
	var path := "%s/%s_%02d.png" % [_shot_dir, tag, _shot_count]
	var err := img.save_png(path)
	print("[BattleManager] screenshot saved (%d): %s (err=%d)" % [_shot_count, path, err])


func _end_battle(message: String) -> void:
	battle_over = true
	print("[BattleManager] Battle over: ", message)
	_status_label.text = message
	_status_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.2))
	_status_label.add_theme_font_size_override("font_size", 36)


func _physics_process(_delta: float) -> void:
	var paused_tag := "   [PAUSED]" if battle_paused else ""
	if battle_over:
		return
	_status_label.text = "Player: %d units    Enemy: %d units%s" % [
		player_units.size(), enemy_units.size(), paused_tag]


# ---------------------------------------------------------------------------
# Simulation maintenance: linked-cell grid + parallel target scans.
# This is the port of molecular-dynamics practice to RTS scale:
#   - cutoff radius + linked cells for neighbour queries (see sim_grid.gd)
#   - Verlet-style periodic list rebuilds instead of per-frame rebuilds
#   - parallel compute / serial apply via WorkerThreadPool for big battles
# ---------------------------------------------------------------------------

func _maintain_sim(delta: float) -> void:
	if battle_over:
		return
	_grid_timer -= delta
	if _grid_timer <= 0.0 or sim_grid == null:
		_grid_timer = grid_rebuild_interval
		_rebuild_grid()
	var n := _all_units.size()
	if n < par_min_units:
		return
	if _par_running:
		var all_done := true
		for f in _par_flags:
			all_done = all_done and f.done
		if all_done:
			_apply_parallel_results()
			_par_running = false
			_par_flags.clear()
			par_applies += 1
	else:
		_par_timer -= delta
		if _par_timer <= 0.0:
			_par_timer = par_interval
			dispatch_parallel_scan()


func _rebuild_grid() -> void:
	var p := PackedVector3Array()
	var t := PackedInt32Array()
	var ids := PackedInt32Array()
	for u in _all_units:
		if u.dead:
			continue
		p.append(u.global_position)
		t.append(u.team)
		ids.append(u.sim_index)
	if sim_grid == null:
		sim_grid = SimGrid.new()
	sim_grid.build(p, t, ids)


# Local O(k) separation impulse from the grid; units never see the full list.
func grid_separation_impulse(u) -> Vector3:
	var imp := Vector3.ZERO
	if sim_grid == null or sim_grid.count == 0 or u.sim_index < 0:
		return imp
	for id in sim_grid.nearby(u.global_position, UnitScript.SEPARATION_RADIUS * 1.6):
		if id == u.sim_index or id >= _all_units.size():
			continue
		var other = _all_units[id]
		if other == null or other == u or not is_instance_valid(other) or other.dead:
			continue
		var off = u.global_position - other.global_position
		off.y = 0.0
		var d = off.length()
		if d < UnitScript.SEPARATION_RADIUS and d > 0.01:
			imp += (off / d) * (UnitScript.SEPARATION_RADIUS - d)
	return imp


# Nearest enemy for one unit. Prefers fresh results from the parallel scan
# batch; otherwise answers directly from the grid (already O(n*k), but this
# avoids thread dispatch overhead when scans are staggered).
func scan_nearest_for(u, chase_range: float):
	if not _par_running and u.sim_index >= 0 and u.sim_index < _par_out.size():
		var id: int = _par_out[u.sim_index]
		if id >= 0 and id < _all_units.size():
			var t = _all_units[id]
			if t != null and is_instance_valid(t) and t != u \
					and not t.dead and t.team != u.team \
					and u.global_position.distance_to(t.global_position) <= chase_range:
				return t
	if sim_grid != null and sim_grid.count > 0 and u.sim_index >= 0:
		var id: int = sim_grid.nearest_enemy(u.global_position, u.team, chase_range)
		if id >= 0 and id < _all_units.size():
			var t = _all_units[id]
			if t != null and not t.dead and t != u:
				return t
	# Grid cold (first frames of a battle): brute force over living units.
	var best = null
	var best_d := chase_range
	for o in _all_units:
		if o == u or o.dead or o.team == u.team:
			continue
		var d = u.global_position.distance_to(o.global_position)
		if d < best_d:
			best_d = d
			best = o
	return best


# Dispatch a full parallel nearest-enemy pass over every living unit.
# Workers query an IMMUTABLE SNAPSHOT grid so the main thread's periodic
# rebuilds can never pull arrays out from under a running chunk (MD code
# does the same: neighbour-list builds happen on a fixed cadence).
func dispatch_parallel_scan() -> void:
	if _par_running:
		return
	var n := _all_units.size()
	if n == 0:
		return
	_par_out.resize(n)
	for i in n:
		_par_out[i] = -1
	var p := PackedVector3Array()
	var t := PackedInt32Array()
	var ids := PackedInt32Array()
	var ranges := PackedFloat32Array()
	for u in _all_units:
		if u.dead:
			continue
		p.append(u.global_position)
		t.append(u.team)
		ids.append(u.sim_index)
		ranges.append(float(u.chase_range()))
	var snap := SimGrid.new()
	snap.build(p, t, ids)
	var threads := clampi(OS.get_processor_count() - 1, 1, 4)
	_par_flags.clear()
	for c in threads:
		var lo := n * c / threads
		var hi := n * (c + 1) / threads
		if hi <= lo:
			continue
		var flag := SimFlag.new()
		_par_flags.append(flag)
		WorkerThreadPool.add_task(SimGrid.nearest_scan_chunk.bind(
				snap, _par_out, p, t, ranges, lo, hi, flag))
	_par_running = true


# Serial apply: results land in index order so thread scheduling never
# changes which unit fights which — deterministic behaviour.
func _apply_parallel_results() -> void:
	for i in min(_all_units.size(), _par_out.size()):
		var u = _all_units[i]
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		var id: int = _par_out[i]
		if id < 0 or id >= _all_units.size():
			continue
		var t = _all_units[id]
		if t == null or not is_instance_valid(t) or t == u or t.dead or t.team == u.team:
			continue
		u.set_cached_target(t)
		u._tgt_timer = 0.5 + randf() * 0.2 # next refresh cadence


class SimFlag extends RefCounted:
	var done := false