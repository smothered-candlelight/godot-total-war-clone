extends Node3D

const UnitScript := preload("res://scripts/unit.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const SimGrid := preload("res://scripts/sim_grid.gd")
const Settings := preload("res://scripts/settings.gd")
const OrderMarkers := preload("res://scripts/order_markers.gd")
const Loc := preload("res://scripts/loc.gd")
const BuildingScript := preload("res://scripts/building.gd")
const SquadManagerScript := preload("res://scripts/squad_manager.gd")

var _building_refs: Array = [] # every spawned building, kept for tests/diagnostics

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

# Squads (Phase 9, expanded Phase 14): squad number -> Array of Unit. Unlike
# groups, a unit belongs to AT MOST ONE squad; squads are commanded as a single
# unit on the map (clicking any member selects all members) and shown as one
# summary row in the player's pane. `squad_teams` records which team (0 = player,
# 1 = enemy) owns each squad so enemy armies can use squads for persistent
# squad-level attack targeting without leaking into the player HUD.
var squads := {}
var squad_teams := {} # sid -> int team
var _squad_counter := 0

# --- Simulation performance (MD-inspired) ---------------------------------
# A linked-cell grid (scripts/sim_grid.gd) replaces per-unit O(n^2) scans
# with local cutoff-radius queries. The grid is rebuilt on an interval, not
# every frame — MD "skin" logic: units cannot drift further than the skin
# between rebuilds, so cached queries stay valid in between.
var grid_rebuild_interval := 0.15 # seconds of real time
var sim_grid = null # SimGrid instance
var _all_units: Array = [] # living/dying units; compacted as units free
var _units_by_id := {} # stable sim_index -> Unit (immune to _all_units compaction)
var _next_sim_index := 0
var _grid_timer := 0.0

# Parallel enemy-target scans on WorkerThreadPool for large battles.
# "Parallel compute, serial apply": workers read the grid and write disjoint
# index ranges; results are applied on the main thread in index order.
var par_interval := 0.5 # seconds between parallel scan passes
var par_min_units := 40 # below this size, direct grid queries are cheaper
var _par_running := false
var _par_flags: Array = [] # SimFlag refs, one per worker chunk
var _par_out := PackedInt32Array()
# Parallel-scan snapshots contain LIVING units only, so the workers' slots do
# not line up with _all_units indices once anything has died (dead units are
# freed after their death tween and filtered out of _all_units). _par_src holds
# direct unit REFERENCES per slot (immune to index drift); _par_slot_of maps
# sim_index -> slot for staggered single-unit queries.
var _par_src: Array = []
var _par_slot_of := {}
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
var _toast_label: Label # transient feedback (halt, squads, abilities)
var _toast_timer := 0.0
const TOAST_DURATION := 3.5
var _help_panel: PanelContainer # control explanation overlay (F8 toggles it)
var _help_btn: Button # persistent visible fallback for the F8 toggle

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
# Ground point where the current right-drag started; a long right-drag becomes
# a LINE order (units form up along the dragged line) instead of a move order.
var _line_start := Vector3.ZERO
# Right button doubles as the camera-pan button when settings say so; then a
# right-drag pans instead of issuing an order.
var _right_is_pan_button := false
# Modifier state captured at mouse-press time, used by pane rows to decide
# click-vs-ctrl+click selection semantics.
var _ctrl_held_at_press := false

# Screenshot support: F12 captures manually; autoshots are opt-in via
# TW_AUTOSHOT=1 or ui.autoshot_enabled so normal play avoids GPU readback stalls.
const AUTOSHOT_INTERVAL := 5.0
const MAX_AUTOSHOOTS := 12
var _autoshot_enabled := false
var _shot_dir := ""
var _shot_timer := 0.0
var _shot_count := 0

# Selection pane
var _pane: VBoxContainer
var _pane_panel: PanelContainer
var _markers = null # OrderMarkers: order arrows + range rings
var _ranged_toggle: Button # permanent pane control: melee charge vs volley
var _snipe_toggle: Button # permanent pane control: fire at will vs snipe
var _ability_bar: VBoxContainer # special-ability buttons for the selection
var ranged_order_mode := "range" # battle-wide default order mode for new units
var default_snipe := false # battle-wide default snipe mode for new units
var _ui_layer: CanvasLayer # popup menus live here (screen-space coordinates)
var _popup_menu = null # currently open membership/formation popup (or null)
var _popup_units: Array = [] # unit/squad-id entries backing the open popup
var _popup_reposition := Rect2i() # where to (re-)open the membership popup
# Full-screen squad manager (drag & drop rows, Phase 11). Opened by right-click
# on a squad row; closed with Esc or its Close button.
var _squad_manager = null # SquadManager Control (or null)

# Squad shape memory (Phase 9 bonus): sid -> {unit: offset-from-squad-anchor}.
# A squad remembers the shape a line-formation order put it in and keeps that
# shape on later plain move orders; an attack order makes it forget (so its
# units can reposition freely to fight).
var squad_shapes := {}
var _pane_refresh_interval := 0.3
var _pane_refresh := 0.3
var click_pick_radius_px := 48.0
var drag_click_threshold_px := 8.0
var formation_spacing := 3.5
# Direct positional push for idle (non-moving) units so stationary blobs never
# stack on top of each other (see Unit._process anti-stacking block).
var separation_push := 2.5

func get_separation_push() -> float:
	return separation_push
const PANE_TITLE_NAME := "PaneTitle"
const PANE_TOGGLE_NAME := "RangedOrderToggle"
const PANE_SNIPE_TOGGLE_NAME := "SnipeToggle"
const PANE_ABILITY_NAME := "AbilityBar"
# Popup-menu item ids that are not row indices.
const UNIT_MENU_NEW_SQUAD_ID := 900101
const POPUP_CLOSE_ID := 900201

# Pane visuals: selected rows get a filled accent background, a bright border
# and white text (the old "slightly darker text" cue was nearly invisible).
const PANE_SELECTED_PREFIX := "\u25b6 " # ▶
const PANE_GROUP_COLOR := Color(0.55, 0.75, 1.0)
const PANE_SQUAD_COLOR := Color(0.95, 0.8, 0.4)
const PANE_PLAIN_TEXT := Color(0.86, 0.88, 0.92)


func _ready() -> void:
	Settings.ensure_loaded()
	Settings.apply_camera_bindings()
	_load_settings()
	UnitData.ensure_overlays()
	# Phase 12: load the battlefield chosen on the main menu (GameSetup holds
	# the selection; terrain.json is the fallback default).
	var setup_node := get_node_or_null("/root/GameSetup")
	if setup_node != null and str(setup_node.map_path) != GameWorld.map_path:
		GameWorld.reload_map(str(setup_node.map_path))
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
	if OS.get_environment("TW_END_SHOT") != "":
		# Dev hook: end the battle shortly after start so the summary overlay can
		# be screenshotted without playing a whole battle first.
		get_tree().create_timer(0.5).timeout.connect(
				func(): _end_battle(Loc.t("status_victory")))


# Pulls every tunable out of data/settings.json (mods/ overlay wins). Missing
# keys keep the built-in defaults, so a partial file is safe.
func _load_settings() -> void:
	separation_push = maxf(Settings.getf("battle.separation_push", separation_push), 0.0)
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
	default_snipe = Settings.getb("battle.default_snipe", default_snipe)
	_pane_refresh_interval = maxf(Settings.getf("ui.pane_refresh", _pane_refresh_interval), 0.05)
	_pane_refresh = _pane_refresh_interval
	_autoshot_enabled = Settings.getb("ui.autoshot_enabled", false) \
			or OS.get_environment("TW_AUTOSHOT") != ""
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
	_ui_layer = layer

	_status_label = Label.new()
	_status_label.position = Vector2(16, 12)
	_status_label.add_theme_font_size_override("font_size", 18)
	_status_label.text = ""
	layer.add_child(_status_label)

	# Transient status notifications (halt, squad changes, abilities, formations)
	# live on their own label so _physics_process's army counter never wipes them.
	_toast_label = Label.new()
	_toast_label.name = "ToastLabel"
	_toast_label.position = Vector2(16, 36)
	_toast_label.add_theme_font_size_override("font_size", 14)
	_toast_label.add_theme_color_override("font_color", Color(0.95, 0.9, 0.55))
	_toast_label.text = ""
	layer.add_child(_toast_label)

	# Control explanation overlay (Phase 11): a dark background panel so the
	# text stays readable over bright terrain, toggled with the F8 command.
	# The text itself lives in data/strings.json and can be translated.
	var help_style := StyleBoxFlat.new()
	help_style.bg_color = Color(0.04, 0.06, 0.10, 0.85)
	help_style.border_color = Color(0.35, 0.45, 0.6, 0.9)
	help_style.set_border_width_all(1)
	help_style.set_content_margin_all(8.0)
	var help_panel := PanelContainer.new()
	help_panel.name = "HelpOverlay"
	help_panel.add_theme_stylebox_override("panel", help_style)
	# Click-through: the overlay must never eat a selection click, drag box or
	# right-click command aimed at the battlefield underneath it.
	help_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.add_child(help_panel)
	_help_panel = help_panel
	var help := Label.new()
	help.add_theme_font_size_override("font_size", 13)
	help.modulate = Color(1, 1, 1, 0.9)
	help.text = Loc.t("help_text")
	help_panel.add_child(help)
	_help_panel.position = Vector2(16, 60)
	# Persistent toggle button: F8 is keyboard-only, so players on laptops or
	# with no function-key row need an always-visible control for the same job.
	var help_btn := Button.new()
	help_btn.name = "HelpToggleButton"
	help_btn.text = Loc.t("help_button_label")
	help_btn.add_theme_font_size_override("font_size", 13)
	help_btn.tooltip_text = Loc.t("help_button_tooltip")
	help_btn.pressed.connect(_toggle_help)
	layer.add_child(help_btn)
	_help_btn = help_btn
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
	pane_title.text = Loc.t("pane_title")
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
	# Snipe mode (Phase 9): ranged units fire only on an explicit attack order
	# instead of firing at anything that enters weapon range. Same selection
	# semantics as the volley/charge toggle above.
	_snipe_toggle = Button.new()
	_snipe_toggle.name = PANE_SNIPE_TOGGLE_NAME
	_snipe_toggle.focus_mode = Control.FOCUS_NONE
	_snipe_toggle.add_theme_font_size_override("font_size",
			Settings.geti("ui.pane_row_font", 12))
	_snipe_toggle.tooltip_text = "Ranged fire mode for the current selection:\n" \
			+ "AT WILL = fires at anything in weapon range\n" \
			+ "SNIPE = fires only on an explicit attack order"
	_snipe_toggle.pressed.connect(_on_snipe_toggle)
	pane_body.add_child(_snipe_toggle)
	# Special abilities (Phase 12): one button per distinct ability the current
	# selection possesses; rebuilt by _refresh_abilities() on every pane tick.
	_ability_bar = VBoxContainer.new()
	_ability_bar.name = PANE_ABILITY_NAME
	_ability_bar.add_theme_constant_override("separation", 3)
	_ability_bar.visible = false
	pane_body.add_child(_ability_bar)
	_update_ranged_toggle()
	_update_snipe_toggle()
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
	_pause_btn.text = Loc.t("speed_pause")
	_pause_btn.add_theme_font_size_override("font_size", 13)
	_pause_btn.tooltip_text = Loc.t("speed_pause_tooltip")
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
	_speed_slider.tooltip_text = Loc.t("speed_slider_tooltip")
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


func _toggle_help() -> void:
	if _help_panel != null:
		_help_panel.visible = not _help_panel.visible


func _show_status(msg: String) -> void:
	if _toast_label != null:
		_toast_label.text = msg
		_toast_timer = TOAST_DURATION


func _refresh_speed_ui() -> void:
	if _speed_slider != null:
		_speed_slider.value = battle_speed
	if _speed_lbl != null:
		_speed_lbl.text = Loc.t("speed_paused_lbl") if battle_paused else _fmt_speed(battle_speed)
	if _pause_btn != null:
		_pause_btn.text = Loc.t("speed_play") if battle_paused else Loc.t("speed_pause")
	if _speed_bar != null:
		var sz: Vector2 = get_viewport().get_visible_rect().size
		_speed_bar.position = Vector2(16, maxf(sz.y - 52.0, 8.0))
	if _help_btn != null:
		# Park the button directly above the speed bar so it is always visible.
		var sz: Vector2 = get_viewport().get_visible_rect().size
		_help_btn.position = Vector2(16, maxf(sz.y - 92.0, 8.0))


func _spawn_armies() -> void:
	var player_x := -GameWorld.spawn_x
	var enemy_x := GameWorld.spawn_x
	# Auto-column any modded unit types missing from the layout. "building" is
	# spawned separately by _spawn_buildings(), not as an army column.
	var layout := ARMY_LAYOUT.duplicate()
	var extra_z := 22.0
	for type_id in UnitData.TYPES.keys():
		if type_id == "building":
			continue
		if not layout.has(type_id):
			layout[type_id] = extra_z
			extra_z += column_gap
	# Phase 12: army composition comes from the pre-battle menu (GameSetup).
	# With no menu selection this is exactly the legacy behaviour: every type
	# in ARMY_LAYOUT (plus auto-columned mod types) at units_per_column, both
	# teams. The iteration order matches the old loop so _resolve_overlaps()
	# scatters units identically to the historical layout.
	var setup_node := get_node_or_null("/root/GameSetup")
	var counts := [0, 0] # per team, indexed by position in type list
	var menu_comps := [[], []]
	for team in [0, 1]:
		if setup_node != null and setup_node.has_method("comp_for"):
			var comps: Array = setup_node.comp_for(team, units_per_column)
			for entry in comps:
				if entry is Dictionary:
					menu_comps[team].append(entry)
	if menu_comps[0].is_empty() and menu_comps[1].is_empty():
		# Legacy path: identical to the pre-Phase-12 spawn loop, with enemy
		# columns grouped into enemy squads (Phase 14) so squad-level attack
		# targeting persists until the whole enemy squad is destroyed.
		for type_id in layout:
			var enemy_col: Array = []
			for i in units_per_column:
				var z := float(layout[type_id]) + (i - 1) * column_gap
				_spawn_unit(type_id, 0, Vector3(player_x, 0, z))
				enemy_col.append(_spawn_unit(type_id, 1, Vector3(enemy_x, 0, z)))
			if not enemy_col.is_empty():
				_create_squad(enemy_col, 1)
	else:
		# Menu path: spawn each requested type as its own column. Type order
		# follows ARMY_LAYOUT first (then any extra types from EITHER team), so
		# the layout is deterministic and both armies stay mirrored when comps match.
		var ordered: Array = []
		for type_id in layout:
			ordered.append(str(type_id))
		for team in [0, 1]:
			for entry in menu_comps[team]:
				var tid := str(entry.get("type", ""))
				if tid != "" and not ordered.has(tid):
					ordered.append(tid)
					if not layout.has(tid):
						layout[tid] = extra_z
						extra_z += column_gap
		for type_id in ordered:
			for team in [0, 1]:
				var cnt := 0
				for entry in menu_comps[team]:
					if str(entry.get("type", "")) == type_id:
						cnt = maxi(int(entry.get("count", 0)), 0)
				var spawn_x := player_x if team == 0 else enemy_x
				var spawned_col: Array = []
				for i in cnt:
					var z := float(layout[type_id]) + (i - 1) * column_gap
					spawned_col.append(_spawn_unit(type_id, team, Vector3(spawn_x, 0.0, z)))
				if team == 1 and not spawned_col.is_empty():
					_create_squad(spawned_col, 1)
	_spawn_buildings()
	# Guarantee the starting scenario has no overlapping units even with exotic
	# mod layouts: iteratively push anything closer than MIN_START_SPACING apart.
	_resolve_overlaps()
	# Battle-summary bookkeeping (Phase 13): capture the starting roster sizes
	# and the clock so _end_battle can report duration, survivors and losses.
	_battle_start_msec = Time.get_ticks_msec()
	_initial_fighters[0] = _count_fighters(player_units)
	_initial_fighters[1] = _count_fighters(enemy_units)


const MIN_START_SPACING := 2.6 # units may never start closer than this (m)

func _resolve_overlaps(iterations: int = 12) -> void:
	for it in iterations:
		var moved := false
		for iu in range(_all_units.size()):
			var u = _all_units[iu]
			if u == null or not is_instance_valid(u) or u.dead or u.is_building:
				continue
			for ju in range(iu + 1, _all_units.size()):
				var v = _all_units[ju]
				if v == null or not is_instance_valid(v) or v.dead:
					continue
				var d: Vector3 = u.global_position - v.global_position
				d.y = 0.0
				var dist := d.length()
				# Per-type spacing (Phase 13): a cavalry mount keeps more room
				# than a foot archer, matching their body_size footprints.
				var need := maxf(MIN_START_SPACING,
						u.sep_radius + v.sep_radius - 0.6)
				if dist >= need:
					continue # far enough apart already
				if dist < 0.01:
					d = Vector3(1.0, 0.0, 0.0) # perfectly stacked: pick a side
				else:
					d /= dist
				var push := (need - dist) * 0.5 + 0.05
				u.global_position += d * push
				if v.is_building:
					continue # buildings stay put; the unit yields instead
				v.global_position -= d * push
				moved = true
		if not moved:
			break
	# Snap everything onto the 3D heightfield after the separation pass.
	for u in _all_units:
		if u != null and is_instance_valid(u) and GameWorld.has_method("height_at"):
			u.global_position.y = float(GameWorld.height_at(
					u.global_position.x, u.global_position.z))
	_spawn_layout_clean = _check_spawn_layout()

var _spawn_layout_clean := false # set by _resolve_overlaps; read by self-tests

func _check_spawn_layout() -> bool:
	for i in range(_all_units.size()):
		var a = _all_units[i]
		if a == null or not is_instance_valid(a) or a.dead:
			continue
		for j in range(i + 1, _all_units.size()):
			var c = _all_units[j]
			if c == null or not is_instance_valid(c) or c.dead:
				continue
			var d: Vector3 = a.global_position - c.global_position
			d.y = 0.0
			if d.length() < MIN_START_SPACING - 0.01:
				return false
	return true


func _spawn_buildings() -> void:
	for spec in GameWorld.buildings:
		var p: Vector3 = spec["pos"]
		var b = BuildingScript.new()
		b.name = "building_%d" % _next_sim_index
		add_child(b)
		b.sim_index = _next_sim_index
		_next_sim_index += 1
		_all_units.append(b)
		_units_by_id[b.sim_index] = b
		b.setup("building", 2)
		var hp := float(spec.get("hp", b.max_hp))
		b.max_hp = hp
		b.hp = hp
		b.sep_ext = Vector2(2.4, 2.4) # wall box + unit half-width clearance
		b.sep_radius = 2.4
		p.y = float(GameWorld.height_at(p.x, p.z)) if GameWorld.has_method("height_at") else 0.0
		b.global_position = p
		b.add_to_group("units")
		enemy_units.append(b)
		_building_refs.append(b)


func _spawn_unit(type_id: String, team: int, pos: Vector3) -> Node3D:
	var u := UnitScript.new()
	u.name = "%s_%d" % [type_id, get_tree().get_node_count()]
	add_child(u)
	# Stable simulation index (never reused) for the spatial grid and the
	# parallel target scans. Resolved via `_units_by_id`, never `_all_units[id]`.
	u.sim_index = _next_sim_index
	_next_sim_index += 1
	_all_units.append(u)
	_units_by_id[u.sim_index] = u
	u.setup(type_id, team)
	u.global_position = pos
	u.add_to_group("units")
	_apply_ranged_defaults(u)
	if team == 0:
		player_units.append(u)
	else:
		enemy_units.append(u)
	return u


func unit_by_sim_index(id: int):
	var u = _units_by_id.get(id, null)
	if u != null and is_instance_valid(u):
		return u
	return null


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
	# While a LineEdit (e.g. the squad manager's unit search box) has focus,
	# keys belong to it: no hotkeys, no camera polling conflicts.
	var focus = get_viewport().gui_get_focus_owner()
	if focus is LineEdit:
		return

	var commands: Dictionary = Settings.section("input").get("commands", {})
	# Screenshots stay available even after the battle ends.
	if Settings.command_matches(event, str(commands.get("screenshot", "f12"))):
		_capture_screenshot("manual")
		return
	# The help overlay toggles even after the battle ends (it is pure UI).
	if Settings.command_matches(event, str(commands.get("toggle_help", "f8"))):
		_toggle_help()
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
	elif Settings.command_matches(event, str(commands.get("halt", "h"))):
		_halt_selected()
	elif Settings.command_matches(event, str(commands.get("formation", "o"))):
		_open_formation_popup()
	elif Settings.command_matches(event, str(commands.get("deselect", "escape"))):
		if _squad_manager != null and is_instance_valid(_squad_manager) \
				and _squad_manager.visible:
			_close_squad_manager() # Esc closes the squad manager first
		elif _popup_menu != null and is_instance_valid(_popup_menu) \
				and (_popup_menu as PopupMenu).visible:
			_close_popup() # Esc closes an open membership popup first
		else:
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
			# Clicking anywhere outside an open membership popup closes it.
			if _popup_menu != null and is_instance_valid(_popup_menu) \
					and (_popup_menu as PopupMenu).visible:
				_close_popup()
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
			_line_start = _ground_point_from_screen(mb.position)
			_update_order_preview()
		elif not mb.pressed and mb.button_index == MOUSE_BUTTON_RIGHT and _rmb_dragging:
			_rmb_dragging = false
			_clear_order_preview()
			# If the right button is configured as the camera-pan button, a
			# right-drag is a pan gesture, not an order.
			var was_pan := _right_is_pan_button \
					and mb.position.distance_to(_drag_start) > drag_click_threshold_px
			if selection.size() > 0 and not was_pan:
				# A long right-drag is a LINE order: the selection forms up along
				# the dragged line instead of converging on a single point.
				var line_min_px := Settings.getf("ui.line_drag_min_px", 48.0)
				if mb.position.distance_to(_drag_start) > line_min_px \
						and selection.size() > 1:
					_issue_line_order(_line_start,
							_ground_point_from_screen(mb.position))
				else:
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
		# Squads act as a single unit: clicking any member selects them all.
		_select_squad_members(best)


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
			_select_squad_members(u)


func _select_all() -> void:
	_clear_selection()
	for u in player_units:
		if _alive(u):
			u.set_selected(true)
			selection.append(u)


func _assign_group(n: int) -> void:
	if selection.is_empty():
		_show_status(Loc.t("status_nothing_selected"))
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
		_show_status(Loc.t("status_ungrouped", [n]))
	else:
		for u in selection:
			if _alive(u) and not g.has(u):
				g.append(u)
		_show_status(Loc.t("status_grouped", [g.size(), n]))


func _select_group(n: int) -> void:
	_clear_selection()
	if unit_groups.has(n):
		for u in unit_groups[n]:
			if _alive(u):
				u.set_selected(true)
				selection.append(u)


# ---------------------------------------------------------------------------
# Squads (Phase 9)
# ---------------------------------------------------------------------------

func _squad_alive(sid: int) -> Array:
	var out: Array = []
	if squads.has(sid):
		for u in squads[sid]:
			if _alive(u):
				out.append(u)
	return out

func squad_team(sid: int) -> int:
	if squad_teams.has(sid):
		return int(squad_teams[sid])
	if squads.has(sid):
		for u in squads[sid]:
			if _alive(u):
				return int(u.team)
	return 0

func _create_empty_squad(p_team: int = 0) -> int:
	_squad_counter += 1
	var sid := _squad_counter
	squads[sid] = []
	squad_teams[sid] = p_team
	return sid

func _create_squad(members: Array, p_team: int = -1) -> int:
	var resolved_team := p_team
	if resolved_team < 0:
		resolved_team = 0
		for m in members:
			if _alive(m):
				resolved_team = int(m.team)
				break
	var sid := _create_empty_squad(resolved_team)
	for m in members:
		if _alive(m):
			_squad_assign(sid, m)
	return sid

# Adds `u` to a squad. Single-squad rule (unlike groups): the unit is first
# removed from whatever squad it already belonged to.
func _squad_assign(sid: int, u) -> void:
	if not _alive(u):
		return
	_squad_unassign(u)
	if not squads.has(sid):
		squads[sid] = []
		squad_teams[sid] = int(u.team)
	var g: Array = squads[sid]
	if not g.has(u):
		g.append(u)
	u.squad_id = sid

func _squad_unassign(u) -> void:
	var old := int(u.squad_id)
	if old >= 0 and squads.has(old):
		squads[old].erase(u)
		var keep_empty := squad_team(old) == 0 \
				and _squad_manager != null and is_instance_valid(_squad_manager)
		if (squads[old] as Array).is_empty() and not keep_empty:
			squads.erase(old)
			squad_teams.erase(old)
			squad_shapes.erase(old)
	u.squad_id = -1

func _disband_squad(sid: int) -> void:
	if not squads.has(sid):
		return
	for u in squads[sid]:
		if is_instance_valid(u):
			u.squad_id = -1
	squads.erase(sid)
	squad_teams.erase(sid)
	squad_shapes.erase(sid)

# Returns the closest living non-building member of squad `sid` (optionally
# excluding `exclude_team`). Used by Unit._refresh_attack_target() so a
# squad-level attack order persists until the entire designated squad dies.
func nearest_squad_member(sid: int, from: Vector3, exclude_team: int = -1):
	var best = null
	var best_d := INF
	for u in _squad_alive(sid):
		if u.is_building or (exclude_team >= 0 and int(u.team) == exclude_team):
			continue
		var d: float = from.distance_to(u.global_position)
		if d < best_d:
			best_d = d
			best = u
	return best

func _prune_squads() -> void:
	var sm_open := _squad_manager != null and is_instance_valid(_squad_manager)
	for sid in squads.keys():
		var g: Array = squads[sid]
		var keep: Array = []
		for u in g:
			if is_instance_valid(u) and not u.dead:
				keep.append(u)
		if keep.is_empty():
			# Keep newly created empty player draft squads alive while the
			# Squad Manager overlay is open so the player can drop units in.
			if sm_open and squad_team(int(sid)) == 0:
				squads[sid] = keep
				squad_shapes.erase(sid)
				continue
			squads.erase(sid)
			squad_teams.erase(sid)
			squad_shapes.erase(sid)
		elif keep.size() != g.size():
			squads[sid] = keep
		# Drop remembered-shape entries for members that died.
		if squad_shapes.has(sid):
			var sh: Dictionary = squad_shapes[sid]
			for u in sh.keys():
				if not is_instance_valid(u) or u.dead:
					sh.erase(u)
			if sh.is_empty():
				squad_shapes.erase(sid)

# Squads act as a single unit on the map: selecting any member (click or box)
# pulls the whole squad into the selection.
func _select_squad_members(u) -> void:
	if u == null or not _alive(u) or int(u.squad_id) < 0:
		return
	for m in _squad_alive(int(u.squad_id)):
		if not selection.has(m):
			m.set_selected(true)
			selection.append(m)

# Ranged units inside the current selection. Squads are covered automatically
# because selecting any member selects them all.
func _selection_ranged() -> Array:
	var out: Array = []
	for u in selection:
		if _alive(u) and bool(UnitData.get_data(u.type_id)["ranged"]):
			out.append(u)
	return out

# Per-unit ranged defaults for a freshly spawned unit: the type's own
# default_volley/default_snipe (units.json) win, otherwise the battle-wide
# settings values.
func _apply_ranged_defaults(u) -> void:
	var d: Dictionary = UnitData.get_data(str(u.type_id))
	if not bool(d.get("ranged", false)):
		return
	u.volley_mode = bool(d.get("default_volley", ranged_order_mode != "melee"))
	u.snipe_mode = bool(d.get("default_snipe", default_snipe))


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
	# Squad members fold into ONE summary row each, so a big battle stays
	# navigable; they are skipped by the group/ungrouped listings below.
	var in_squad := {} # unit instance id -> true
	var sids: Array = squads.keys()
	sids.sort()
	for sid in sids:
		if squad_team(int(sid)) != 0:
			continue # only player squads belong in the player's unit panel
		var smembers: Array = _squad_alive(int(sid))
		if smembers.is_empty():
			continue
		squads[int(sid)] = smembers
		for u in smembers:
			in_squad[u.get_instance_id()] = true
		# Show which group(s) the squad's units are assigned to ("Squad 2 [G4]"
		# or "Squad 2 [G1+3]") so it is visible what each squad joins — squads
		# and groups are independent membership systems.
		var gs := {}
		for u in smembers:
			for g in unit_groups:
				if (unit_groups[g] as Array).has(u):
					gs[int(g)] = true
		var gtag := ""
		if not gs.is_empty():
			var gkeys := gs.keys()
			gkeys.sort()
			gtag = "  [%s]" % (str(int(gkeys[0])) + ("+%d" % (gkeys.size() - 1) if gkeys.size() > 1 else ""))
		sections.append({"header": "Squad %d%s" % [int(sid), gtag],
				"squad": int(sid), "units": smembers})
	var lowest_group := {} # unit instance id -> smallest group number it belongs to
	for g in unit_groups:
		var gi: int = int(g)
		for u in unit_groups[g]:
			if not _alive(u) or in_squad.has(u.get_instance_id()):
				continue
			var key: int = u.get_instance_id()
			if not lowest_group.has(key) or int(lowest_group[key]) > gi:
				lowest_group[key] = gi
	var sorted_keys := unit_groups.keys()
	sorted_keys.sort()
	for g in sorted_keys:
		var members: Array = []
		for u in unit_groups[g]:
			if _alive(u) and not in_squad.has(u.get_instance_id()) \
					and int(lowest_group.get(u.get_instance_id(), -1)) == int(g):
				members.append(u)
		if not members.is_empty():
			sections.append({"header": "Group %d" % int(g), "units": members})
	var loose: Array = []
	for u in player_units:
		if _alive(u) and not lowest_group.has(u.get_instance_id()) \
				and not in_squad.has(u.get_instance_id()):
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
			hdr.add_theme_color_override("font_color",
					PANE_SQUAD_COLOR if sec.has("squad") else PANE_GROUP_COLOR)
			_pane.add_child(hdr)
			var box := PanelContainer.new()
			box.name = "GroupBox_%s" % header.validate_node_name().to_lower()
			box.add_theme_stylebox_override("panel", _group_box_style())
			var inner := VBoxContainer.new()
			inner.add_theme_constant_override("separation", 1)
			box.add_child(inner)
			if sec.has("squad"):
				# One summary row stands in for the whole squad.
				inner.add_child(_make_squad_row(int(sec["squad"]), sec["units"]))
			else:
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
	_update_ranged_toggle()
	_update_snipe_toggle()
	_refresh_abilities()


# ---------------------------------------------------------------------------
# Selection-scoped order toggles (Phase 9)
#
# Both toggles act on the CURRENT SELECTION, never globally per press:
#   * select one unit (pane row click)            -> flips just that unit
#   * select a group/squad/boxful of units        -> applies to them all
#   * nothing selected                            -> flips the battle-wide
#     default used for newly spawned units
# When the selection is MIXED (units do not all share a value) the press does
# not flip each unit individually — it unifies everyone to the configured
# result: battle.mixed_ranged_default ("volley"/"charge") and
# battle.mixed_snipe_default ("snipe"/"will") in settings.json.
# ---------------------------------------------------------------------------

# What pressing the ranged toggle would set RIGHT NOW (true => volley).
func _ranged_will_apply() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		# No selection: a press flips the battle-wide default, so the value
		# it would apply is the OPPOSITE of the current default.
		return ranged_order_mode == "melee"
	var first := bool(ts[0].volley_mode)
	var all_same := true
	for t in ts:
		if bool(t.volley_mode) != first:
			all_same = false
			break
	if all_same:
		return not first
	return str(Settings.gets("battle.mixed_ranged_default", "volley")).to_lower() == "volley"

func _on_ranged_toggle() -> void:
	var v := _ranged_will_apply()
	for t in _selection_ranged():
		t.volley_mode = v
	if _selection_ranged().is_empty():
		# No selection: flip the battle-wide default for new units.
		ranged_order_mode = "range" if v else "melee"
	_update_ranged_toggle()

func _update_ranged_toggle() -> void:
	if _ranged_toggle == null:
		return
	# Kept short: the panel column is a fixed width, and a wide label would push
	# the whole panel past the right edge of the screen.
	# The label shows the CURRENT state of the selection (what its units are
	# set to right now), not what the next press would change them to.
	var volley := _ranged_state_now()
	_ranged_toggle.text = Loc.t("toggle_volley") if volley else Loc.t("toggle_charge")
	_ranged_toggle.tooltip_text = "Right-click attack orders for the current selection:\n" \
			+ "VOLLEY = hold at weapon range and fire\n" \
			+ "CHARGE  = close in to melee"
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.12, 0.34, 0.22, 0.9) if volley else Color(0.34, 0.2, 0.12, 0.9)
	sb.border_color = Color(0.5, 0.8, 0.6) if volley else Color(0.8, 0.6, 0.45)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(4.0)
	_ranged_toggle.add_theme_stylebox_override("normal", sb)
	_ranged_toggle.add_theme_color_override("font_color", Color.WHITE)

# What pressing the snipe toggle would set RIGHT NOW (true => snipe mode).
func _snipe_will_apply() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		return not default_snipe
	var first := bool(ts[0].snipe_mode)
	var all_same := true
	for t in ts:
		if bool(t.snipe_mode) != first:
			all_same = false
			break
	if all_same:
		return not first
	return str(Settings.gets("battle.mixed_snipe_default", "snipe")).to_lower() == "snipe"

# Current snipe state for the LABEL (true => snipe). Mixed selections display
# the configured unification target.
func _snipe_state_now() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		return default_snipe
	var first := bool(ts[0].snipe_mode)
	var mixed := false
	for t in ts:
		if bool(t.snipe_mode) != first:
			mixed = true
			break
	if not mixed:
		return first
	return str(Settings.gets("battle.mixed_snipe_default", "snipe")).to_lower() == "snipe"

# Current volley/charge state for the LABEL (true => volleying). Mixed
# selections display the configured unification target.
func _ranged_state_now() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		return ranged_order_mode != "melee"
	var first := bool(ts[0].volley_mode)
	var mixed := false
	for t in ts:
		if bool(t.volley_mode) != first:
			mixed = true
			break
	if not mixed:
		return first
	return str(Settings.gets("battle.mixed_ranged_default", "volley")).to_lower() == "volley"

func _on_snipe_toggle() -> void:
	var v := _snipe_will_apply()
	for t in _selection_ranged():
		t.snipe_mode = v
	if _selection_ranged().is_empty():
		default_snipe = v
	_update_snipe_toggle()

func _update_snipe_toggle() -> void:
	if _snipe_toggle == null:
		return
	var snipe := _snipe_state_now()
	_snipe_toggle.text = Loc.t("toggle_snipe") if snipe else Loc.t("toggle_will")
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.14, 0.26, 0.42, 0.9) if snipe else Color(0.3, 0.24, 0.12, 0.9)
	sb.border_color = Color(0.55, 0.75, 1.0) if snipe else Color(0.85, 0.7, 0.45)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(4.0)
	_snipe_toggle.add_theme_stylebox_override("normal", sb)
	_snipe_toggle.add_theme_color_override("font_color", Color.WHITE)

# ---------------------------------------------------------------------------
# Special abilities (Phase 12)
#
# One button per DISTINCT ability held by the current selection, so a squad of
# twenty spears shows a single "Brace Shields" button that braces all of them.
# The bar is rebuilt on every pane tick (0.3 s), which doubles as the cooldown
# countdown: buttons are disabled and show the remaining seconds until the
# ability comes back off cooldown.
# ---------------------------------------------------------------------------
func _selection_alive_units() -> Array:
	var ts: Array = []
	for u in selection:
		if _alive(u):
			ts.append(u)
	return ts

func _refresh_abilities() -> void:
	if _ability_bar == null:
		return
	for i in range(_ability_bar.get_child_count() - 1, -1, -1):
		var c := _ability_bar.get_child(i)
		_ability_bar.remove_child(c)
		c.free()
	var units := _selection_alive_units()
	if units.is_empty():
		_ability_bar.visible = false
		return
	# First-seen order keeps the buttons stable across rebuilds.
	var seen: Array = []
	for u in units:
		for ab in u.abilities():
			if ab is Dictionary and not seen.has(str(ab.get("id", ""))):
				seen.append(str(ab.get("id", "")))
	for aid in seen:
		var ready_units: Array = []
		for u in units:
			for ab in u.abilities():
				if ab is Dictionary and str(ab.get("id", "")) == aid \
						and u.can_use_ability(ab):
					ready_units.append(u)
		var any_def: Dictionary = {}
		for u in units:
			for ab in u.abilities():
				if ab is Dictionary and str(ab.get("id", "")) == aid:
					any_def = ab
					break
			if any_def != {}: break
		var btn := Button.new()
		btn.name = "Ability_%s" % aid
		btn.focus_mode = Control.FOCUS_NONE
		btn.add_theme_font_size_override("font_size",
				Settings.geti("ui.pane_row_font", 12))
		var base_name := str(any_def.get("name", aid))
		if ready_units.is_empty():
			var longest := 0.0
			for u in units:
				for ab in u.abilities():
					if ab is Dictionary and str(ab.get("id", "")) == aid:
						longest = maxf(longest, u.ability_cooldown_left(ab))
			btn.text = "%s (%d s)" % [base_name, int(ceil(longest))]
			btn.disabled = true
		else:
			btn.text = base_name
			btn.pressed.connect(_on_ability_pressed.bind(aid))
		var sb := StyleBoxFlat.new()
		sb.bg_color = Color(0.28, 0.2, 0.42, 0.9) if not btn.disabled else Color(0.16, 0.15, 0.2, 0.9)
		sb.border_color = Color(0.65, 0.55, 0.95) if not btn.disabled else Color(0.35, 0.33, 0.42)
		sb.set_border_width_all(1)
		sb.set_content_margin_all(3.0)
		btn.add_theme_stylebox_override("normal", sb)
		btn.add_theme_color_override("font_color", Color.WHITE)
		btn.tooltip_text = str(any_def.get("effect", {}))
		_ability_bar.add_child(btn)
	_ability_bar.visible = true

func _on_ability_pressed(aid: String) -> void:
	var fired := 0
	for u in _selection_alive_units():
		for ab in u.abilities():
			if ab is Dictionary and str(ab.get("id", "")) == aid \
					and u.use_ability(ab):
				fired += 1
				break
	_show_status(Loc.t("status_ability_used", [aid, fired]))

# ---------------------------------------------------------------------------
# Squad membership popups (right-click a pane row)
# ---------------------------------------------------------------------------

func _close_popup() -> void:
	if _popup_menu != null and is_instance_valid(_popup_menu):
		# Hide IMMEDIATELY: a popup Window that is merely queued for deletion
		# still swallows Esc (ui_cancel) before it propagates to _input().
		_popup_menu.hide()
		_popup_menu.queue_free()
	_popup_menu = null
	_popup_units.clear()

# Right-click on ANY unit row opens the membership menu for it; right-click on
# a squad row opens the full-screen squad manager (drag & drop rows).
# Connected via .bind(button): gui_input passes the event first and the bound
# row is appended AFTER it.
func _on_row_gui_input(event: InputEvent, row: Button) -> void:
	var mb := event as InputEventMouseButton
	if mb == null or not mb.pressed or mb.button_index != MOUSE_BUTTON_RIGHT:
		return
	get_viewport().set_input_as_handled() # never fall through to a move order
	if row.has_meta("squad_id"):
		_open_squad_manager()
	elif row.has_meta("row_unit"):
		var u = row.get_meta("row_unit")
		if u != null and is_instance_valid(u):
			_open_unit_squad_menu(u, mb.global_position)

func _new_popup(menu_name: String) -> PopupMenu:
	_close_popup()
	var menu := PopupMenu.new()
	menu.name = menu_name
	_ui_layer.add_child(menu)
	_popup_menu = menu
	return menu

func _open_unit_squad_menu(u, pos: Vector2) -> void:
	var menu := _new_popup("UnitMenu")
	var sids: Array = squads.keys()
	sids.sort()
	for sid in sids:
		if squad_team(int(sid)) != 0 or int(sid) == int(u.squad_id):
			continue # skip enemy squads and the squad this unit is already in
		var idx := menu.item_count
		_popup_units.append(int(sid))
		menu.add_item(Loc.t("unit_menu_join", [int(sid)]), idx)
	if int(u.squad_id) >= 0:
		var idx := menu.item_count
		_popup_units.append(-1) # -1 marker: leave the current squad
		menu.add_item(Loc.t("unit_menu_leave", [int(u.squad_id)]), idx)
	menu.add_separator()
	# Creating from the whole selection is the common flow (select units, then
	# right-click any of them); falls back to just this unit.
	var live_sel: Array = []
	for su in selection:
		if _alive(su):
			live_sel.append(su)
	var new_lbl := Loc.t("unit_menu_new_selection", [live_sel.size()]) \
			if not live_sel.is_empty() else Loc.t("unit_menu_new_single")
	menu.add_item(new_lbl, UNIT_MENU_NEW_SQUAD_ID)
	menu.add_item(Loc.t("unit_menu_close"), POPUP_CLOSE_ID)
	menu.id_pressed.connect(func(idx): _on_unit_menu_item(u, idx))
	_popup_reposition = Rect2i(Vector2i(pos), Vector2i(280, 360))
	menu.popup(_popup_reposition)

func _on_unit_menu_item(u, idx: int) -> void:
	if idx == POPUP_CLOSE_ID:
		_close_popup()
		return
	if idx == UNIT_MENU_NEW_SQUAD_ID:
		var members: Array = []
		for su in selection:
			if _alive(su):
				members.append(su)
		if members.is_empty() or not members.has(u):
			members.append(u)
		var sid := _create_squad(members, 0)
		_show_status(Loc.t("status_created_squad", [sid, members.size()]))
		_close_popup()
		_refresh_pane()
		return
	if idx < 0 or idx >= _popup_units.size():
		return
	var entry := int(_popup_units[idx])
	if entry == -1:
		_squad_unassign(u)
		_show_status(Loc.t("status_removed_generic"))
	else:
		_squad_assign(entry, u)
		_show_status(Loc.t("status_joined", [entry]))
	_close_popup()
	_refresh_pane()

# ---------------------------------------------------------------------------
# Squad manager (Phase 11, expanded Phase 14): full-screen overlay
# (scripts/squad_manager.gd) with "+ New squad", drag & drop between rows, and
# a searchable add-unit popup per row. The right-hand unit pane stays visible.
# ---------------------------------------------------------------------------

func _open_squad_manager() -> void:
	_close_squad_manager()
	var sm = SquadManagerScript.new()
	sm.name = "SquadManager"
	sm.mgr = self
	_ui_layer.add_child(sm)
	_squad_manager = sm
	sm.opened.connect(func(): _refresh_pane())
	sm.closed.connect(func():
			_squad_manager = null
			_prune_squads()
			_refresh_pane())

func _close_squad_manager() -> void:
	if _squad_manager != null and is_instance_valid(_squad_manager):
		_squad_manager.queue_free()
	_squad_manager = null
	_prune_squads()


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
	b.set_meta("row_unit", u)
	b.gui_input.connect(_on_row_gui_input.bind(b))
	b.pressed.connect(_on_pane_row.bind(u))
	return b


# One summary row standing in for a whole squad: name, member count, average
# HP and the ranged orders state ([V/C/?] volley-charge, [S/W/?] snipe-will,
# ? = mixed). Click selects every member; RMB manages membership.
func _make_squad_row(sid: int, members: Array) -> Button:
	var b := Button.new()
	b.name = "SquadRow_%d" % sid
	b.focus_mode = Control.FOCUS_NONE
	b.add_theme_font_size_override("font_size", Settings.geti("ui.pane_row_font", 12))
	b.set_meta("squad_id", sid)
	var hp_sum := 0.0
	var any_ranged := false
	var volley_base := true
	var volley_same := true
	var snipe_base := true
	var snipe_same := true
	for m in members:
		hp_sum += clampf(float(m.hp) / float(m.max_hp), 0.0, 1.0)
		if not bool(UnitData.get_data(m.type_id)["ranged"]):
			continue
		var v := bool(m.volley_mode)
		var s := bool(m.snipe_mode)
		if not any_ranged:
			# The first ranged member seeds the comparison.
			any_ranged = true
			volley_base = v
			snipe_base = s
		else:
			if volley_same and v != volley_base:
				volley_same = false
			if snipe_same and s != snipe_base:
				snipe_same = false
	var avg := int(roundf(hp_sum / maxf(float(members.size()), 1.0) * 100.0))
	b.text = "Squad %d  (%d)  %d%%" % [sid, members.size(), avg]
	if any_ranged:
		var tag := ("V" if volley_base else "C") if volley_same else "?"
		tag += "/" + (("S" if snipe_base else "W") if snipe_same else "?")
		b.text += "  [%s]" % tag
	var accent: Color = Color(0.6, 0.72, 0.9)
	if not members.is_empty():
		accent = UnitData.get_data(members[0].type_id)["color"]
		accent.a = 1.0
	var sel := false
	for m in members:
		if m.selected:
			sel = true
	if sel:
		b.text = PANE_SELECTED_PREFIX + b.text
	_apply_row_style(b, accent, font_color_for(sel), sel)
	b.tooltip_text = ("Squad %d — click: select all members   RMB: manage members\n" \
			+ "[V/C/?] volley-charge  [S/W/?] snipe-will  ? = mixed") % sid
	b.gui_input.connect(_on_row_gui_input.bind(b))
	b.pressed.connect(_on_squad_row.bind(sid))
	return b

func _on_squad_row(sid: int) -> void:
	var members := _squad_alive(sid)
	if members.is_empty():
		return
	var ctrl := _ctrl_held_at_press or Input.is_key_pressed(KEY_CTRL)
	if not ctrl:
		_clear_selection()
	for m in members:
		if not selection.has(m):
			m.set_selected(true)
			selection.append(m)
	_update_ranged_toggle()
	_update_snipe_toggle()
	_refresh_abilities()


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
	_update_ranged_toggle()
	_update_snipe_toggle()


func _clear_selection() -> void:
	for u in selection:
		if is_instance_valid(u):
			u.set_selected(false)
	selection.clear()
	_update_ranged_toggle()
	_update_snipe_toggle()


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
				# according to the unit's OWN per-unit mode (Phase 9: set by the
				# pane toggles per unit / per selection / per squad).
				u.command_attack(target, bool(u.volley_mode))
		# Attack orders make squads forget their remembered shape so its units
		# can reposition freely to fight (the shape returns on the next
		# line-formation order).
		for u in selection:
			if _alive(u) and int(u.squad_id) >= 0:
				squad_shapes.erase(int(u.squad_id))
		return

	# Arrange selected units around the click point via the SAME per-unit target
	# computation the live drag preview draws (_order_targets), so what the
	# player saw while dragging is exactly where the units are ordered to go —
	# including squads that remember a formation shape.
	var targets := _order_targets(point)
	for u in selection:
		if not _alive(u):
			continue
		var id: int = u.get_instance_id()
		if not targets.has(id):
			continue
		u.command_move(point, targets[id] - point)


# Per-unit move targets for a plain move order to `point` (unit instance id ->
# world target). Squads that remember a formation shape place their members at
# their saved offsets around their own entry anchor — so selecting multiple
# shape-remembering squads arranges them side-by-side instead of stacking every
# squad on top of the exact same `point` (Phase 14 fix).
func _order_targets(point: Vector3) -> Dictionary:
	var out := {}
	var entries := _order_entries()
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
		var slots0 := _formation_slots(point)
		var i0 := 0
		for u in units0:
			if i0 < slots0.size():
				out[u.get_instance_id()] = slots0[i0]
			i0 += 1
		return out

	# Multiple entries: check if any squad has a remembered shape. If none do,
	# preserve the compact default grid across the whole selection.
	var any_saved := false
	for e in entries:
		var sid := int(e["squad"])
		if sid >= 0 and squad_shapes.has(sid):
			any_saved = true
			break
	if not any_saved:
		var slots := _formation_slots(point)
		var idx := 0
		for u in selection:
			if not _alive(u):
				continue
			if idx < slots.size():
				out[u.get_instance_id()] = slots[idx]
			idx += 1
		return out

	# At least one squad has a remembered shape: compute each entry's local
	# offsets and footprint extents, then lay out entry anchors on a non-
	# overlapping grid around `point`.
	var entry_offs: Array = []
	var max_w := formation_spacing
	var max_d := formation_spacing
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
			var boffs := _block_offsets(units.size(), formation_spacing)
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
		max_w = maxf(max_w, (max_x - min_x) + formation_spacing)
		max_d = maxf(max_d, (max_z - min_z) + formation_spacing)
		entry_offs.append({"units": units, "offs": offs_map})

	var n_ent := entry_offs.size()
	var cols := int(ceil(sqrt(float(n_ent))))
	var rows := int(ceil(float(n_ent) / float(cols)))
	var bound := GameWorld.map_half - 4.0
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


# --- Line-formation orders (long right-drag) -------------------------------
#
# A long right-drag draws a line; on release the selection forms up ALONG that
# line (multiple parallel lines when space runs out). Squads keep their shape:
# each squad is placed as one rigid block at its own anchor and the block's
# member offsets are remembered in `squad_shapes`, so later plain move orders
# reproduce the same shape. Attack orders forget it (see _issue_orders_to).

func _halt_selected() -> void:
	var n := 0
	for u in selection:
		if _alive(u):
			u.command_halt()
			n += 1
	_show_status(Loc.t("status_halted", [n]) \
			if n > 0 else Loc.t("status_halt_none"))


# Split the current selection into movable entries, preserving first-seen order.
# ALL selected members of the same squad are grouped into ONE rigid entry even
# if they are not contiguous in `selection` (Phase 14 fix: previously non-
# adjacent squad members split into fragments and corrupted `squad_shapes`).
func _order_entries() -> Array:
	var entries: Array = []
	var by_squad := {} # sid -> Dictionary entry
	for u in selection:
		if not _alive(u):
			continue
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


# Squad block stretched to fill `span_along` metres along `dir` (Phase 13/14):
# computes how many units fit in a SINGLE rank along `span_along` at
# `formation_spacing` so a squad of 3+ units forms ONE clean line whenever
# dragged wide enough, and only wraps into 2+ ranks when the span is cramped.
func _stretched_block_offsets(k: int, span_along: float, dir: Vector3,
		side: Vector3) -> Array:
	if k <= 0:
		return []
	# Reserve breathing room so adjacent squads never touch.
	var target := span_along - minf(formation_spacing, span_along * 0.25)
	if target <= 0.0:
		return []
	var max_cols := maxi(1, int(floor(target / maxf(formation_spacing, 0.5))) + 1)
	var cols := mini(k, max_cols)
	var rows := int(ceil(float(k) / float(cols)))
	var col_sp := target / float(cols) if cols > 1 else 0.0
	var row_sp := formation_spacing
	var offs: Array = []
	var idx := 0
	for r in rows:
		var row_count := mini(cols, k - idx)
		for c in row_count:
			offs.append(dir * ((float(c) - float(row_count - 1) * 0.5) * col_sp)
					+ side * ((float(r) - float(rows - 1) * 0.5) * row_sp))
			idx += 1
	return offs


# Centered grid of k offsets (the default squad block shape), spaced by s.
func _block_offsets(k: int, s: float) -> Array:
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


# Block of k offsets aligned to `dir` (columns) and `side` (rows) with an
# explicit column count `cols` and spacing `s`. Used for cramped wrapped rows
# so squads align cleanly with the dragged line and never overlap adjacent rows.
func _block_offsets_aligned(k: int, cols: int, s: float,
		dir: Vector3, side: Vector3) -> Array:
	cols = clampi(cols, 1, maxi(k, 1))
	var rows := int(ceil(float(k) / float(cols)))
	var offs: Array = []
	var idx := 0
	for r in rows:
		var row_count := mini(cols, k - idx)
		for c in row_count:
			offs.append(dir * ((float(c) - float(row_count - 1) * 0.5) * s)
					+ side * ((float(r) - float(rows - 1) * 0.5) * s))
			idx += 1
	return offs


# How many line slots an entry occupies in single-rank (un-cramped) mode.
func _entry_single_rank_slots(e: Dictionary) -> int:
	var k := (e["units"] as Array).size()
	if int(e["squad"]) < 0:
		return 1
	# Reserve k slots for all members in one rank + 1 slot gap between squads.
	return k + 1


# Compact block width (columns) and depth (rows) when cramped to `max_cols`.
func _entry_cramped_dims(e: Dictionary, max_cols: int) -> Vector2i:
	var k := (e["units"] as Array).size()
	if int(e["squad"]) < 0 or k <= 1:
		return Vector2i(1, 1)
	var cols := mini(k, maxi(1, mini(max_cols, int(ceil(sqrt(float(k)))))))
	var rows := int(ceil(float(k) / float(cols)))
	return Vector2i(cols, rows)


# Place one entry at its line anchor. issue=false collects the per-unit target
# positions into `out` WITHOUT mutating `squad_shapes` (Phase 14 fix: preview
# drags must never overwrite remembered squad shapes).
func _place_line_entry(e: Dictionary, anchor: Vector3, issue: bool,
		out: Array, dir: Vector3 = Vector3.ZERO, side: Vector3 = Vector3.ZERO,
		span_along: float = 0.0, cramped_cols: int = 0) -> void:
	var units: Array = e["units"]
	var sid := int(e["squad"])
	var bound := GameWorld.map_half - 4.0
	if sid < 0 or units.size() == 1:
		for u in units:
			var p := _clamp_map_point(anchor)
			out.append(p)
			if issue:
				u.command_move(p, Vector3.ZERO)
		return
	var offs: Array = []
	if span_along > 0.0 and not dir.is_zero_approx():
		offs = _stretched_block_offsets(units.size(), span_along, dir, side)
	elif cramped_cols > 0 and not dir.is_zero_approx():
		offs = _block_offsets_aligned(units.size(), cramped_cols,
				formation_spacing, dir, side)
	if offs.is_empty():
		offs = _block_offsets(units.size(), formation_spacing)
	var new_shape := {}
	for i in units.size():
		var target_p := _clamp_map_point(anchor + (offs[i] as Vector3))
		new_shape[units[i]] = target_p - anchor
		out.append(target_p)
		if issue:
			units[i].command_move(target_p, Vector3.ZERO)
	# Only persist the new shape when the order is actually ISSUED, never on preview.
	if issue:
		squad_shapes[sid] = new_shape


# Shared layout: place every selected entry along the a->b line, wrapping to a
# new parallel line when the current one runs out of room ("multiple lines may
# form if space is cramped"). Squads stay rigid blocks and remember their shape.
#
# Phase 11 fixes:
#   * entries are sorted by their projection on the drawn line, so units fill
#     the line starting at the drag origin — a coherent line along the drag
#     instead of an unsorted clump that reads as "perpendicular";
#   * both endpoints are clamped to the battlefield and capacity is measured
#     along the FULL map chord through the line, so lines drawn near a map edge
#     work in every orientation instead of degenerating/converging early;
#   * wrapped rows come from precomputed lateral offsets that all fit inside
#     the map (line first, then alternating toward whichever side has more
#     room), so parallel rows never clamp onto each other into a pile.
func _clamp_map_point(p: Vector3) -> Vector3:
	var bound := GameWorld.map_half - 4.0
	p.x = clampf(p.x, -bound, bound)
	p.z = clampf(p.z, -bound, bound)
	return p

# Ray length from `a` along unit `dir` until it leaves the [-bound, bound]^2 map.
func _chord_length(a: Vector3, dir: Vector3, bound: float) -> float:
	var tmax := 1000.0
	for axis in [0, 2]: # x and z
		var d := dir[axis]
		if absf(d) < 0.0001:
			continue
		var edge := bound if d > 0.0 else -bound
		var t := (edge - float(a[axis])) / d
		if t > 0.0:
			tmax = minf(tmax, t)
	return maxf(tmax, 0.0)

# Candidate lateral row offsets for a wrapped line formation: 0 is the drawn
# line itself; further rows alternate to whichever side has more room. Every
# offset keeps its row inside the map, so wrapping never clamps into a pile.
func _lateral_offsets(a: Vector3, side: Vector3, bound: float, s: float) -> Array:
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

func _entry_center(e: Dictionary) -> Vector3:
	var c := Vector3.ZERO
	var n := 0
	for u in e["units"]:
		if u != null and is_instance_valid(u):
			c += u.global_position
			n += 1
	return c / float(maxi(n, 1))

func _line_place_entries(a: Vector3, b: Vector3, issue: bool, out: Array) -> void:
	out.clear()
	var entries := _order_entries()
	if entries.is_empty():
		return
	var bound := GameWorld.map_half - 4.0
	a = _clamp_map_point(a)
	b = _clamp_map_point(b)
	var seg := b - a
	seg.y = 0.0
	if seg.length() < 1.5:
		# Degenerate "line": just converge on the point.
		for e in entries:
			for u in e["units"]:
				out.append(b)
				if issue:
					u.command_move(b, Vector3.ZERO)
		return
	var dir := seg.normalized()
	var side := Vector3(-dir.z, 0.0, dir.x) # left-hand perpendicular
	var s := formation_spacing

	# Sort entries by projection on the drawn line so the line fills from the
	# drag start (entries are already grouped by squad in _order_entries).
	var scored: Array = []
	for e in entries:
		scored.append({"e": e, "p": _entry_center(e).dot(dir)})
	scored.sort_custom(func(x, y): return float(x["p"]) < float(y["p"]))
	entries.clear()
	for item in scored:
		entries.append(item["e"])

	# Single-rank stretched placement (Phase 14): when the dragged line is long
	# enough to fit all entries side-by-side in a single rank (including squads
	# of 3+ units!), allocate each entry its proportional share of `seg.length()`
	# and stretch each squad across its share as ONE clean rank.
	var single_rank_need := 0.0
	for e in entries:
		single_rank_need += float(_entry_single_rank_slots(e))
	# Subtract trailing gap after the last squad so a single squad of k units
	# needs only k * s to form a single line.
	if entries.size() >= 1 and int(entries[entries.size() - 1]["squad"]) >= 0:
		single_rank_need = maxf(single_rank_need - 1.0, 1.0)

	if single_rank_need * s <= seg.length():
		var slot_len := seg.length() / maxf(single_rank_need, 1.0)
		var col := 0.0
		for i in entries.size():
			var e: Dictionary = entries[i]
			var need := float(_entry_single_rank_slots(e))
			if i == entries.size() - 1 and int(e["squad"]) >= 0:
				need = maxf(need - 1.0, 1.0)
			var center_slots := col + need * 0.5
			col += need
			var anchor := _clamp_map_point(a + dir * (center_slots * slot_len))
			_place_line_entry(e, anchor, issue, out, dir, side, need * slot_len)
		return

	# Cramped: wrap entries into parallel rows sized from the dragged segment
	# length (capped by the map chord). Track each row's maximum block depth so
	# wrapped rows NEVER overlap each other even when placing multi-row squads.
	var cap := maxi(2, int(floor(seg.length() / maxf(s, 0.5))) + 1)
	cap = mini(cap, maxi(int(floor(_chord_length(a, dir, bound) / maxf(s, 0.5))) + 1, 2))
	var row_offs := _lateral_offsets(a, side, bound, s)

	# Bucket entries into rows first so we know each row's exact depth.
	var rows_plan: Array = [] # Array of Array[{"e", "dims", "width"}]
	var cur_row: Array = []
	var col := 0
	for e in entries:
		var dims := _entry_cramped_dims(e, cap)
		var need := dims.x + (1 if int(e["squad"]) >= 0 else 0)
		if not cur_row.is_empty() and col + dims.x > cap:
			rows_plan.append(cur_row)
			cur_row = []
			col = 0
		cur_row.append({"e": e, "dims": dims, "col_start": col, "need": need})
		col += need
	if not cur_row.is_empty():
		rows_plan.append(cur_row)

	# Choose a consistent lateral direction with enough room so rows stack
	# monotonically behind the dragged line without jumping over earlier rows.
	var a_lat := a.dot(side)
	var pos_room := int(floor((bound - a_lat) / maxf(s, 0.5)))
	var neg_room := int(floor((bound + a_lat) / maxf(s, 0.5)))
	var lat_sign := 1.0 if pos_room >= neg_room else -1.0
	var max_lat_steps := maxi(pos_room, neg_room)

	var lat_cursor := 0.0
	for r_idx in rows_plan.size():
		var row_items: Array = rows_plan[r_idx]
		var max_depth := 1
		for it in row_items:
			max_depth = maxi(max_depth, (it["dims"] as Vector2i).y)
		# Center of this band along `side`: offset by half its depth from cursor.
		var band_center := lat_cursor + (float(max_depth - 1) * 0.5 if r_idx > 0 else 0.0)
		if band_center > float(max_lat_steps) and not row_offs.is_empty():
			band_center = float(abs(row_offs[mini(r_idx, row_offs.size() - 1)]))
		for it in row_items:
			var e: Dictionary = it["e"]
			var dims: Vector2i = it["dims"]
			var c_center := float(int(it["col_start"])) + float(dims.x) * 0.5
			var anchor := _clamp_map_point(a + side * (lat_sign * band_center * s) \
					+ dir * (c_center * s))
			_place_line_entry(e, anchor, issue, out, dir, side, 0.0, dims.x)
		# Advance lateral cursor past the full depth of this row (plus 1 gap for
		# multi-row squads so adjacent bands stay visually distinct).
		lat_cursor += float(max_depth) + (0.5 if max_depth > 1 else 0.0)


func _line_preview_slots(a: Vector3, b: Vector3) -> Array:
	var out: Array = []
	_line_place_entries(a, b, false, out)
	return out


func _issue_line_order(a: Vector3, b: Vector3) -> void:
	var out: Array = []
	_line_place_entries(a, b, true, out)
	_show_status(Loc.t("status_line_up", [out.size()]))


# --- Formation commands (O key popup) ---------------------------------------

const FORMATION_POPUP_NAME := "FormationMenu"
const FORMATION_KINDS := ["default", "line", "column", "square", "circle", "spread"]


func _open_formation_popup() -> void:
	if selection.is_empty():
		_show_status(Loc.t("status_nothing_selected"))
		return
	var menu := _new_popup(FORMATION_POPUP_NAME)
	for i in FORMATION_KINDS.size():
		menu.add_item(FORMATION_KINDS[i].capitalize(), i)
	menu.id_pressed.connect(_on_formation_item)
	var pos := _last_mouse_pos
	if pos == Vector2.ZERO:
		pos = Vector2(60.0, 60.0)
	_popup_reposition = Rect2i(Vector2i(pos), Vector2i(190, 220))
	menu.popup(_popup_reposition)


func _on_formation_item(idx: int) -> void:
	var kind := "default"
	if idx >= 0 and idx < FORMATION_KINDS.size():
		kind = str(FORMATION_KINDS[idx])
	_apply_formation(kind)
	_close_popup()


func _apply_formation(kind: String) -> void:
	var alive: Array = []
	for u in selection:
		if _alive(u):
			alive.append(u)
	if alive.is_empty():
		return
	var center := Vector3.ZERO
	for u in alive:
		center += u.global_position
	center /= float(alive.size())
	center.y = 0.0
	# Line/column formations face away from the camera (same convention as
	# spawning), so "forward" is the on-screen up direction.
	var cam := get_viewport().get_camera_3d()
	var fwd := Vector3(0.0, 0.0, -1.0)
	if cam != null:
		fwd = -cam.global_basis.z
		fwd.y = 0.0
		if fwd.length_squared() < 0.01:
			fwd = Vector3(0.0, 0.0, -1.0)
		fwd = fwd.normalized()
	var side := Vector3(-fwd.z, 0.0, fwd.x)
	var s := formation_spacing
	var n := alive.size()
	var rels: Array = []
	match kind:
		"line", "column":
			# "line" spreads horizontally across the camera view (side) and
			# wraps backward (-fwd); "column" stretches front-to-back (-fwd)
			# and wraps laterally (side).
			var along := side if kind == "line" else -fwd
			var across := -fwd if kind == "line" else side
			var cap := maxi(12, int((GameWorld.map_half * 2.0 - 8.0)
					/ maxf(s, 0.5)))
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
					# Stacked units get a deterministic outward nudge.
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
	var bound := GameWorld.map_half - 4.0
	# Shift the formation centre inward when near a map border so formations
	# like Line/Column/Square stay evenly spaced instead of piling onto the wall.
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
		var t: Vector3 = center + rels[i]
		t.x = clampf(t.x, -bound, bound)
		t.z = clampf(t.z, -bound, bound)
		targets.append(t)
		alive[i].command_move(alive[i].global_position,
				t - alive[i].global_position)
	# Squads remember the shape they were just formed into (same mechanism as
	# line orders): later move orders keep it, attack orders drop it.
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
	_show_status(Loc.t("status_formation", [kind.capitalize(), n]))


func _update_order_preview() -> void:
	_clear_order_preview()
	if not _rmb_dragging or selection.is_empty():
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	# Clamp exactly like the issued order does, so the prediction on screen and
	# the command on release always refer to the same ground point.
	var point := _clamp_map_point(_ground_point_from_screen(_last_mouse_pos))
	var over_enemy := _enemy_near(point, 4.0) != null
	var col := Color(1.0, 0.45, 0.45, 0.9) if over_enemy else Color(0.6, 1.0, 0.7, 0.9)
	# A long right-drag previews a LINE formation along the dragged line;
	# anything shorter previews the normal grid around the destination.
	var line_min_px := Settings.getf("ui.line_drag_min_px", 48.0)
	var slots: Array
	if selection.size() > 1 \
			and _last_mouse_pos.distance_to(_drag_start) > line_min_px:
		var pline := Line2D.new()
		pline.width = 3.0
		pline.default_color = col
		pline.add_point(cam.unproject_position(_line_start))
		pline.add_point(cam.unproject_position(point))
		_preview_root.add_child(pline)
		slots = _line_preview_slots(_clamp_map_point(_line_start), point)
	else:
		# Draw the EXACT targets a release would order — including squads that
		# remember a formation shape (fixes the misaligned green prediction).
		slots = _order_targets(point).values()
	for slot: Vector3 in slots:
		# Skip slots behind the camera plane so unproject_position never mirrors them.
		if (slot - cam.global_position).dot(cam.global_basis.z) > 0.0:
			continue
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
	pos.y = 0.0 # probe in XZ ground coordinates, not at camera altitude
	var bound := GameWorld.map_half - 4.0
	pos.x = clampf(pos.x, -bound, bound)
	pos.z = clampf(pos.z, -bound, bound)
	# Never spawn on top of an existing unit: probe candidate XZ offsets first.
	for off in [Vector3.ZERO, Vector3(3.0, 0, 0), Vector3(-3.0, 0, 0),
			Vector3(0, 0, 3.0), Vector3(0, 0, -3.0), Vector3(5.2, 0, 5.2),
			Vector3(-5.2, 0, 5.2), Vector3(5.2, 0, -5.2)]:
		var tp: Vector3 = pos + off
		tp.x = clampf(tp.x, -bound, bound)
		tp.z = clampf(tp.z, -bound, bound)
		var clear := true
		for o in _all_units:
			if o == null or not is_instance_valid(o) or o.dead:
				continue
			var min_sep := maxf(2.6, float(o.sep_radius) + 1.2)
			var dx: float = o.global_position.x - tp.x
			var dz: float = o.global_position.z - tp.z
			if dx * dx + dz * dz < min_sep * min_sep:
				clear = false
				break
		if clear:
			pos = tp
			break
	if GameWorld.has_method("height_at"):
		pos.y = float(GameWorld.height_at(pos.x, pos.z))
	_spawn_unit(type_id, 0, pos)


# ---------------------------------------------------------------------------
# Game loop: win detection and status
# ---------------------------------------------------------------------------

func _process(delta: float) -> void:
	player_units = player_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	enemy_units = enemy_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	selection = selection.filter(func(u): return is_instance_valid(u) and not u.dead)
	_all_units = _all_units.filter(func(u): return is_instance_valid(u))
	for sid_key in _units_by_id.keys():
		if not is_instance_valid(_units_by_id[sid_key]):
			_units_by_id.erase(sid_key)
	_prune_squads()

	_maintain_sim(delta)

	if _toast_timer > 0.0:
		_toast_timer -= delta
		if _toast_timer <= 0.0 and _toast_label != null:
			_toast_label.text = ""

	# Autoscreenshot support (opt-in via TW_AUTOSHOT=1 or ui.autoshot_enabled).
	if _autoshot_enabled and _shot_count < MAX_AUTOSHOOTS:
		_shot_timer += delta
		if _shot_timer >= AUTOSHOT_INTERVAL:
			_shot_timer = 0.0
			_capture_screenshot("auto")

	# Ground order markers (arrows + ranged range rings) for the selection.
	if _markers != null:
		_markers.refresh(selection)

	# Selection pane refresh (throttled by ui.pane_refresh).
	_pane_refresh -= delta
	if _pane_refresh <= 0.0:
		_pane_refresh = _pane_refresh_interval
		_refresh_pane()

	if battle_over:
		return

	# Buildings are static obstacles, not army: they never count toward the
	# win/loss check (a map with buildings must still be winnable).
	var fighters_left := _count_fighters(enemy_units)
	var players_left := _count_fighters(player_units)
	if players_left == 0:
		_end_battle(Loc.t("status_defeat"))
	elif fighters_left == 0:
		_end_battle(Loc.t("status_victory"))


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


var _battle_start_msec := 0
var _initial_fighters := {0: 0, 1: 0}
var _end_panel = null

func _count_fighters(list) -> int:
	var n := 0
	for u in list:
		if u != null and is_instance_valid(u) and not u.dead and not u.is_building:
			n += 1
	return n

func _end_battle(message: String) -> void:
	battle_over = true
	print("[BattleManager] Battle over: ", message)
	_status_label.text = message
	_status_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.2))
	_status_label.add_theme_font_size_override("font_size", 36)
	if _end_panel != null and is_instance_valid(_end_panel):
		return # already summarised
	_show_battle_summary(message)

# Full-screen summary overlay (Phase 13): battle result, duration, surviving
# and lost units per side, and a button back to the pre-battle menu.
func _show_battle_summary(message: String) -> void:
	var duration := maxf(float(Time.get_ticks_msec() - _battle_start_msec) / 1000.0, 0.0)
	var t_txt := "%02d:%02d" % [int(duration / 60.0), int(fmod(duration, 60.0))]
	var p_alive := _count_fighters(player_units)
	var e_alive := _count_fighters(enemy_units)
	var p_start := int(_initial_fighters.get(0, 0))
	var e_start := int(_initial_fighters.get(1, 0))

	var root := Control.new()
	root.name = "BattleSummary"
	_ui_layer.add_child(root)
	# A Control parented straight to a CanvasLayer does not inherit the viewport
	# rect, so pin it explicitly and re-pin on resize (same trick as the squad
	# manager overlay).
	get_viewport().size_changed.connect(func():
			if is_instance_valid(root):
				root.size = get_viewport().get_visible_rect().size)
	root.size = get_viewport().get_visible_rect().size

	var dim := ColorRect.new()
	dim.color = Color(0.0, 0.0, 0.0, 0.55)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.add_child(dim)

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.add_child(center)

	var panel := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.09, 0.1, 0.13, 0.96)
	sb.border_color = Color(1.0, 0.85, 0.2)
	sb.set_border_width_all(2)
	sb.set_content_margin_all(24.0)
	panel.add_theme_stylebox_override("panel", sb)
	center.add_child(panel)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 14)
	panel.add_child(vbox)

	var title := Label.new()
	title.text = Loc.t("battle_end_title") + "\n" + message
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 30)
	title.add_theme_color_override("font_color", Color(1.0, 0.85, 0.2))
	vbox.add_child(title)

	var stats := Label.new()
	stats.text = "\n".join([
			Loc.t("end_duration", [t_txt]),
			Loc.t("end_player", [p_alive, p_start, maxi(p_start - p_alive, 0)]),
			Loc.t("end_enemy", [e_alive, e_start, maxi(e_start - e_alive, 0)]),
		])
	stats.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	stats.add_theme_font_size_override("font_size", 20)
	vbox.add_child(stats)

	var spacer := Control.new()
	spacer.custom_minimum_size = Vector2(0, 8)
	vbox.add_child(spacer)

	var btn := Button.new()
	btn.text = Loc.t("end_return_menu")
	btn.custom_minimum_size = Vector2(300, 44)
	btn.pressed.connect(func():
			get_tree().change_scene_to_file("res://menu/main_menu.tscn"))
	vbox.add_child(btn)

	_end_panel = root


func _physics_process(_delta: float) -> void:
	if battle_over:
		return
	var paused_tag := Loc.t("status_paused_tag") if battle_paused else ""
	var ecount := _count_fighters(enemy_units)
	_status_label.text = Loc.t("status_army_counts", [
		player_units.size(), ecount, paused_tag])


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
# Applies across ALL armies (friendly, enemy, and buildings) using stable
# `unit_by_sim_index()` lookup so deaths never cause index drift or skipped foes.
func grid_separation_impulse(u) -> Vector3:
	var imp := Vector3.ZERO
	if sim_grid == null or sim_grid.count == 0 or u.sim_index < 0:
		return imp
	# Query with the unit's own footprint-scaled radius: big mounts and buildings
	# claim more room than the legacy fixed constant, so neighbours must be found
	# with a matching cutoff or they would slide straight through each other.
	for id in sim_grid.nearby(u.global_position, u.sep_query_radius()):
		if id == u.sim_index:
			continue
		var other = unit_by_sim_index(id)
		if other == null or other == u or other.dead:
			continue
		# Per-type AABB footprints (Phase 13): buildings have a wider collision
		# box, so marching troops slide around walls instead of through them.
		imp += u.separation_push_from(other)
	return imp


# Nearest enemy for one unit. Prefers fresh results from the parallel scan
# batch; otherwise answers directly from the grid (already O(n*k), but this
# avoids thread dispatch overhead when scans are staggered).
func scan_nearest_for(u, chase_range: float):
	if not _par_running:
		var slot: int = _par_slot_of.get(u.sim_index, -1)
		if slot >= 0 and slot < _par_out.size():
			var pid: int = _par_out[slot]
			var t = unit_by_sim_index(pid) if pid >= 0 else null
			if t != null and t != u \
					and not t.dead and t.team != u.team and not t.is_building \
					and u.global_position.distance_to(t.global_position) <= chase_range:
				return t
	if sim_grid != null and sim_grid.count > 0 and u.sim_index >= 0:
		var id: int = sim_grid.nearest_enemy(u.global_position, u.team, chase_range)
		var t = unit_by_sim_index(id) if id >= 0 else null
		# Buildings are grid obstacles for MOVEMENT but never auto-targets —
		# only an explicit right-click attack order engages one. If the nearest
		# entity is a building, fall through to the brute-force pass so the
		# NEXT nearest real unit is still found (hold fire only if nothing else).
		if t != null and not t.dead and t != u and not t.is_building:
			return t
	# Grid cold (first frames of a battle) or blocked by a building: brute force.
	var best = null
	var best_d := chase_range
	for o in _all_units:
		if o == null or not is_instance_valid(o) or o == u or o.dead \
				or o.team == u.team or o.is_building:
			continue
		var d = u.global_position.distance_to(o.global_position)
		if d < best_d:
			best_d = d
			best = o
	return best


# Dispatch a full parallel nearest-enemy pass over every living fighting unit.
# Workers query an IMMUTABLE SNAPSHOT grid (buildings excluded so they can
# never become auto-targets) so periodic rebuilds never mutate worker buffers.
func dispatch_parallel_scan() -> void:
	if _par_running:
		return
	_par_src.clear()
	_par_slot_of.clear()
	var p := PackedVector3Array()
	var t := PackedInt32Array()
	var ids := PackedInt32Array()
	var ranges := PackedFloat32Array()
	for u in _all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		# NOTE: sim_index is NOT the live array index — dead units are freed
		# after their death tween, so entries drop out and indices drift.
		# _par_src holds direct references and targets resolve via unit_by_sim_index().
		_par_src.append(u)
		_par_slot_of[u.sim_index] = p.size()
		p.append(u.global_position)
		t.append(u.team)
		ids.append(u.sim_index)
		ranges.append(float(u.chase_range()))
	var n := p.size()
	if n == 0:
		_par_src.clear()
		_par_slot_of.clear()
		return
	_par_out.resize(n)
	for i in n:
		_par_out[i] = -1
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
	for i in min(_par_src.size(), _par_out.size()):
		var u = _par_src[i]
		# The unit may have died (and been freed) between dispatch and apply;
		# its scan result is simply dropped.
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		var id: int = _par_out[i]
		if id < 0:
			continue
		var t = unit_by_sim_index(id)
		if t == null or t == u or t.dead or t.team == u.team or t.is_building:
			continue
		u.set_cached_target(t)
		u._tgt_timer = 0.5 + randf() * 0.2 # next refresh cadence


class SimFlag extends RefCounted:
	var done := false