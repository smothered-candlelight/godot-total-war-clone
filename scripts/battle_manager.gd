extends Node3D

# ---------------------------------------------------------------------------
# BattleManager — central battle orchestrator (modularized in Phase 14.1).
#
# Delegates focused subsystems to dedicated scripts:
#   * `scripts/sim_scheduler.gd`    — spatial-hash grid, stable sim_index map,
#                                     WorkerThreadPool parallel target scans
#   * `scripts/formation_layout.gd` — line/block/preset formation geometry
#   * `scripts/battle_hud.gd`       — HUD, unit/squad pane, abilities, summary
#   * `scripts/order_markers.gd`    — 3D ground arrows & weapon range bands
#   * `scripts/squad_manager.gd`    — full-screen drag & drop squad organiser
# ---------------------------------------------------------------------------

const UnitScript := preload("res://scripts/unit.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")
const OrderMarkers := preload("res://scripts/order_markers.gd")
const Loc := preload("res://scripts/loc.gd")
const BuildingScript := preload("res://scripts/building.gd")
const SquadManagerScript := preload("res://scripts/squad_manager.gd")
const SimScheduler := preload("res://scripts/sim_scheduler.gd")
const FormationLayout := preload("res://scripts/formation_layout.gd")
const BattleHud := preload("res://scripts/battle_hud.gd")

const ARMY_LAYOUT := {
	"pike": -6.0,
	"spear": -2.0,
	"sword": 2.0,
	"archer": 6.0,
	"cavalry": 10.0,
}

const MIN_START_SPACING := 2.6
const AUTOSHOT_INTERVAL := 5.0
const MAX_AUTOSHOOTS := 12
const UNIT_MENU_NEW_SQUAD_ID := 900101
const POPUP_CLOSE_ID := 900201
const FORMATION_POPUP_NAME := "FormationMenu"
const PANE_SELECTED_PREFIX := BattleHud.PANE_SELECTED_PREFIX

# Core subsystems
var sim := SimScheduler.new()
var hud := BattleHud.new()
var _markers = null # OrderMarkers

# Settings-backed tunables
var units_per_column := 3
var column_gap := 4.0
var spawn_types: Array = ["archer", "sword", "spear", "pike", "cavalry", "javelin", "axemen"]
var battle_speed := 1.0
var battle_paused := false
var speed_min := 0.25
var speed_max := 4.0
var speed_step := 0.25
var ranged_order_mode := "range"
var default_snipe := false
var _pane_refresh_interval := 0.3
var _pane_refresh := 0.3
var click_pick_radius_px := 48.0
var drag_click_threshold_px := 8.0
var formation_spacing := 3.5
var separation_push := 2.5

# Battle state
var _all_units: Array = []
var player_units: Array = []
var enemy_units: Array = []
var selection: Array = []
var _building_refs: Array = []
var unit_groups := {}
var squads := {}
var squad_teams := {} # sid -> int team (0 = player, 1 = enemy)
var squad_shapes := {} # sid -> {Unit: Vector3 offset}
var _squad_counter := 0
var battle_over := false
var _spawn_layout_clean := false
var _battle_start_msec := 0
var _initial_fighters := {0: 0, 1: 0}

# Input & popup state
var _drag_active := false
var _drag_start := Vector2.ZERO
var _drag_end := Vector2.ZERO
var _rmb_dragging := false
var _last_mouse_pos := Vector2.ZERO
var _line_start := Vector3.ZERO
var _right_is_pan_button := false
var _ctrl_held_at_press := false
var _popup_menu = null
var _popup_units: Array = []
var _popup_reposition := Rect2i()
var _squad_manager = null

# Screenshot state (opt-in autoshot)
var _autoshot_enabled := false
var _shot_dir := ""
var _shot_timer := 0.0
var _shot_count := 0
var _headless_probe := false

# --- Compatibility property proxies (SimScheduler & BattleHud) --------------
var sim_grid:
	get: return sim.sim_grid
	set(v): sim.sim_grid = v
var grid_rebuild_interval: float:
	get: return sim.grid_rebuild_interval
	set(v): sim.grid_rebuild_interval = v
var par_interval: float:
	get: return sim.par_interval
	set(v): sim.par_interval = v
var par_min_units: int:
	get: return sim.par_min_units
	set(v): sim.par_min_units = v
var par_applies: int:
	get: return sim.par_applies
	set(v): sim.par_applies = v
var _par_src: Array:
	get: return sim._par_src
var _par_out: PackedInt32Array:
	get: return sim._par_out
var _par_slot_of: Dictionary:
	get: return sim._par_slot_of

var _ui_layer: CanvasLayer:
	get: return hud.ui_layer
var _status_label: Label:
	get: return hud.status_label
var _toast_label: Label:
	get: return hud.toast_label
var _help_panel: PanelContainer:
	get: return hud.help_panel
var _help_btn: Button:
	get: return hud.help_btn
var _speed_bar: HBoxContainer:
	get: return hud.speed_bar
var _pause_btn: Button:
	get: return hud.pause_btn
var _speed_slider: HSlider:
	get: return hud.speed_slider
var _speed_lbl: Label:
	get: return hud.speed_lbl
var _drag_fill: Polygon2D:
	get: return hud.drag_fill
var _drag_border: Line2D:
	get: return hud.drag_border
var _preview_root: Node2D:
	get: return hud.preview_root
var _pane: VBoxContainer:
	get: return hud.pane
var _pane_panel: PanelContainer:
	get: return hud.pane_panel
var _ranged_toggle: Button:
	get: return hud.ranged_toggle
var _snipe_toggle: Button:
	get: return hud.snipe_toggle
var _ability_bar: VBoxContainer:
	get: return hud.ability_bar
var _end_panel:
	get: return hud.end_panel
	set(v): hud.end_panel = v


func get_separation_push() -> float:
	return separation_push


func get_sim_scale() -> float:
	return 0.0 if battle_paused else battle_speed


func _ready() -> void:
	Settings.ensure_loaded()
	Settings.apply_camera_bindings()
	_load_settings()
	UnitData.ensure_overlays()
	var setup_node := get_node_or_null("/root/GameSetup")
	if setup_node != null and str(setup_node.map_path) != GameWorld.map_path:
		GameWorld.reload_map(str(setup_node.map_path))
	GameWorld.build_terrain_mesh(self)
	var old_ground := get_node_or_null("../Ground/MeshInstance3D")
	if old_ground != null:
		old_ground.visible = false
	hud.build(self)
	_markers = OrderMarkers.new()
	_markers.name = "OrderMarkers"
	add_child(_markers)
	_spawn_armies()
	_emit_mod_hook("battle_init", {"mgr": self})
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
		get_tree().create_timer(0.5).timeout.connect(
				func(): _end_battle(Loc.t("status_victory")))


func _load_settings() -> void:
	separation_push = maxf(Settings.getf("battle.separation_push", separation_push), 0.0)
	units_per_column = maxi(Settings.geti("battle.units_per_column", units_per_column), 1)
	column_gap = Settings.getf("battle.column_gap", column_gap)
	var st: Array = Settings.getarr("battle.spawn_types", spawn_types)
	if not st.is_empty():
		spawn_types = st
	sim.grid_rebuild_interval = maxf(Settings.getf("sim.grid_rebuild_interval", sim.grid_rebuild_interval), 0.01)
	sim.par_interval = maxf(Settings.getf("sim.parallel_scan_interval", sim.par_interval), 0.05)
	sim.par_min_units = maxi(Settings.geti("sim.parallel_min_units", sim.par_min_units), 1)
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
	var pb = Settings.parse_button(str(Settings.gets("camera.pan_button", "none")))
	_right_is_pan_button = pb != null and int(pb["button"]) == MOUSE_BUTTON_RIGHT


# ---------------------------------------------------------------------------
# Speed, HUD & notification delegates
# ---------------------------------------------------------------------------

func _toggle_pause() -> void:
	battle_paused = not battle_paused
	hud.refresh_speed_ui()

func _set_speed(v: float) -> void:
	battle_paused = false
	battle_speed = clampf(v, speed_min, speed_max)
	hud.refresh_speed_ui()

func _on_speed_slider(v: float) -> void:
	battle_paused = false
	battle_speed = v
	hud.refresh_speed_ui()

func _change_speed(step: float) -> void:
	_set_speed(battle_speed + step)

func _toggle_help() -> void:
	hud.toggle_help()

func _show_status(msg: String) -> void:
	hud.show_status(msg)

func _layout_pane() -> void:
	hud.layout_pane()

func _refresh_speed_ui() -> void:
	hud.refresh_speed_ui()

func _set_drag_rect(a: Vector2, b: Vector2) -> void:
	hud.set_drag_rect(a, b)

func _clear_order_preview() -> void:
	hud.clear_order_preview()

func _update_ranged_toggle() -> void:
	hud.update_ranged_toggle()

func _update_snipe_toggle() -> void:
	hud.update_snipe_toggle()

func _refresh_abilities() -> void:
	hud.refresh_abilities()

static func font_color_for(selected: bool) -> Color:
	return BattleHud.font_color_for(selected)


# ---------------------------------------------------------------------------
# Spawning & overlap resolution
# ---------------------------------------------------------------------------

func _spawn_armies() -> void:
	var player_x := -GameWorld.spawn_x
	var enemy_x := GameWorld.spawn_x
	var layout := ARMY_LAYOUT.duplicate()
	var extra_z := 22.0
	for type_id in UnitData.TYPES.keys():
		if type_id == "building":
			continue
		if not layout.has(type_id):
			layout[type_id] = extra_z
			extra_z += column_gap

	var setup_node := get_node_or_null("/root/GameSetup")
	var menu_comps := [[], []]
	for team in [0, 1]:
		if setup_node != null and setup_node.has_method("comp_for"):
			for entry in setup_node.comp_for(team, units_per_column):
				if entry is Dictionary:
					menu_comps[team].append(entry)

	if menu_comps[0].is_empty() and menu_comps[1].is_empty():
		for type_id in layout:
			var enemy_col: Array = []
			for i in units_per_column:
				var z := float(layout[type_id]) + (i - 1) * column_gap
				_spawn_unit(type_id, 0, Vector3(player_x, 0, z))
				enemy_col.append(_spawn_unit(type_id, 1, Vector3(enemy_x, 0, z)))
			if not enemy_col.is_empty():
				_create_squad(enemy_col, 1)
	else:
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
				var sx := player_x if team == 0 else enemy_x
				var spawned_col: Array = []
				for i in cnt:
					var z := float(layout[type_id]) + (i - 1) * column_gap
					spawned_col.append(_spawn_unit(type_id, team, Vector3(sx, 0.0, z)))
				if team == 1 and not spawned_col.is_empty():
					_create_squad(spawned_col, 1)
	_spawn_buildings()
	_resolve_overlaps()
	_battle_start_msec = Time.get_ticks_msec()
	_initial_fighters[0] = _count_fighters(player_units)
	_initial_fighters[1] = _count_fighters(enemy_units)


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
				var need := maxf(MIN_START_SPACING, u.sep_radius + v.sep_radius - 0.6)
				if dist >= need:
					continue
				d = Vector3(1.0, 0.0, 0.0) if dist < 0.01 else d / dist
				var push := (need - dist) * 0.5 + 0.05
				u.global_position += d * push
				if v.is_building:
					continue
				v.global_position -= d * push
				moved = true
		if not moved:
			break
	for u in _all_units:
		if u != null and is_instance_valid(u) and GameWorld.has_method("height_at"):
			u.global_position.y = float(GameWorld.height_at(
					u.global_position.x, u.global_position.z))
	_spawn_layout_clean = _check_spawn_layout()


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
		add_child(b)
		var sid := sim.register_unit(b)
		b.name = "building_%d" % sid
		_all_units.append(b)
		b.setup("building", 2)
		var hp := float(spec.get("hp", b.max_hp))
		b.max_hp = hp
		b.hp = hp
		b.sep_ext = Vector2(2.4, 2.4)
		b.sep_radius = 2.4
		p.y = float(GameWorld.height_at(p.x, p.z)) if GameWorld.has_method("height_at") else 0.0
		b.global_position = p
		b.add_to_group("units")
		enemy_units.append(b)
		_building_refs.append(b)
		_emit_mod_hook("unit_spawn", {"unit": b, "type_id": "building", "team": 2, "mgr": self})


func _spawn_unit(type_id: String, team: int, pos: Vector3) -> Node3D:
	var u := UnitScript.new()
	u.name = "%s_%d" % [type_id, get_tree().get_node_count()]
	add_child(u)
	sim.register_unit(u)
	_all_units.append(u)
	u.setup(type_id, team)
	u.global_position = pos
	u.add_to_group("units")
	_apply_ranged_defaults(u)
	if team == 0:
		player_units.append(u)
	else:
		enemy_units.append(u)
	_emit_mod_hook("unit_spawn", {"unit": u, "type_id": type_id, "team": team, "mgr": self})
	return u


func _spawn_friendly_at_camera(type_id: String) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var fwd := -cam.global_basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var pos := cam.global_position + fwd * 25.0
	pos.y = 0.0
	var bound := GameWorld.map_half - 4.0
	pos.x = clampf(pos.x, -bound, bound)
	pos.z = clampf(pos.z, -bound, bound)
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
# Input: keyboard (_input runs before GUI focus) & mouse (_unhandled_input)
# ---------------------------------------------------------------------------

func _input(event: InputEvent) -> void:
	if event is InputEventKey:
		_handle_key(event)
	elif event is InputEventMouseButton and event.pressed:
		var mb := event as InputEventMouseButton
		_ctrl_held_at_press = mb.ctrl_pressed or mb.meta_pressed


func _handle_key(event: InputEventKey) -> void:
	if event.echo or not event.pressed:
		return
	var focus = get_viewport().gui_get_focus_owner()
	if focus is LineEdit:
		return
	var commands: Dictionary = Settings.section("input").get("commands", {})
	if Settings.command_matches(event, str(commands.get("screenshot", "f12"))):
		_capture_screenshot("manual")
		return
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
			_close_squad_manager()
		elif _popup_menu != null and is_instance_valid(_popup_menu) \
				and (_popup_menu as PopupMenu).visible:
			_close_popup()
		else:
			_clear_selection()
	else:
		_handle_group_key(event)


func _handle_group_key(event: InputEventKey) -> bool:
	var first_b = Settings.parse_binding(str(Settings.gets("input.group_first_key", "1")))
	if first_b == null:
		return false
	var first_kc: int = int((first_b as Dictionary)["keycode"])
	var count := Settings.geti("input.group_count", 9)
	var spawn_count := Settings.geti("input.spawn_count", spawn_types.size())
	var assign_mod := str(Settings.gets("input.group_assign_modifier", "ctrl"))
	var spawn_mod := str(Settings.gets("input.spawn_modifier", "shift"))
	for i in count:
		if event.keycode != first_kc + i and event.physical_keycode != first_kc + i:
			continue
		if assign_mod != "" and Settings.modifier_held(event, assign_mod):
			_assign_group(i + 1)
		elif spawn_mod != "" and i < spawn_count and i < spawn_types.size() \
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
			if _popup_menu != null and is_instance_valid(_popup_menu) \
					and (_popup_menu as PopupMenu).visible:
				_close_popup()
			_drag_active = true
			_drag_start = mb.position
			_drag_end = mb.position
			hud.set_drag_rect(_drag_start, _drag_end)
		elif not mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT and _drag_active:
			_drag_active = false
			hud.drag_fill.visible = false
			hud.drag_border.visible = false
			if mb.position.distance_to(_drag_start) > drag_click_threshold_px:
				_box_select()
			else:
				_click_select(mb.position)
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_RIGHT:
			_drag_start = mb.position
			_last_mouse_pos = mb.position
			_rmb_dragging = true
			_line_start = _ground_point_from_screen(mb.position)
			_update_order_preview()
		elif not mb.pressed and mb.button_index == MOUSE_BUTTON_RIGHT and _rmb_dragging:
			_rmb_dragging = false
			hud.clear_order_preview()
			var was_pan := _right_is_pan_button \
					and mb.position.distance_to(_drag_start) > drag_click_threshold_px
			if selection.size() > 0 and not was_pan:
				var line_min_px := Settings.getf("ui.line_drag_min_px", 48.0)
				if mb.position.distance_to(_drag_start) > line_min_px and selection.size() > 1:
					_issue_line_order(_line_start, _ground_point_from_screen(mb.position))
				else:
					_issue_move_order(mb.position)
	elif event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		_last_mouse_pos = mm.position
		if _drag_active:
			_drag_end = mm.position
			hud.set_drag_rect(_drag_start, mm.position)
			if _drag_start.distance_to(mm.position) > drag_click_threshold_px:
				hud.drag_fill.visible = true
				hud.drag_border.visible = true
		elif _rmb_dragging:
			_update_order_preview()


# ---------------------------------------------------------------------------
# Selection, groups & squads
# ---------------------------------------------------------------------------

func _alive(u) -> bool:
	return u != null and is_instance_valid(u) and not u.dead


func _ground_point_from_screen(screen_pos: Vector2) -> Vector3:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return Vector3.ZERO
	var from := cam.project_ray_origin(screen_pos)
	var dir := cam.project_ray_normal(screen_pos)
	if absf(dir.y) < 0.001:
		return from + dir * 200.0
	var t := -from.y / dir.y
	if t < 0.0:
		t = 200.0
	return from + dir * t


func _click_select(screen_pos: Vector2) -> void:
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
		_select_squad_members(best)
		hud.update_ranged_toggle()
		hud.update_snipe_toggle()
		hud.refresh_abilities()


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
		var to_u = u.global_position - cam.global_position
		if to_u.dot(cam.global_basis.z) > 0.0:
			continue
		var sp := cam.unproject_position(u.global_position + Vector3(0, 1.2, 0))
		if rect.has_point(sp):
			if not selection.has(u):
				u.set_selected(true)
				selection.append(u)
			_select_squad_members(u)
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()


func _select_all() -> void:
	_clear_selection()
	for u in player_units:
		if _alive(u):
			u.set_selected(true)
			selection.append(u)


func _clear_selection() -> void:
	for u in selection:
		if is_instance_valid(u):
			u.set_selected(false)
	selection.clear()
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()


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
				if not selection.has(u):
					u.set_selected(true)
					selection.append(u)
				_select_squad_members(u)
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()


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
			if sm_open and squad_team(int(sid)) == 0:
				squads[sid] = keep
				squad_shapes.erase(sid)
				continue
			squads.erase(sid)
			squad_teams.erase(sid)
			squad_shapes.erase(sid)
		elif keep.size() != g.size():
			squads[sid] = keep
		if squad_shapes.has(sid):
			var sh: Dictionary = squad_shapes[sid]
			for u in sh.keys():
				if not is_instance_valid(u) or u.dead:
					sh.erase(u)
			if sh.is_empty():
				squad_shapes.erase(sid)


func _select_squad_members(u) -> void:
	if u == null or not _alive(u) or int(u.squad_id) < 0:
		return
	for m in _squad_alive(int(u.squad_id)):
		if not selection.has(m):
			m.set_selected(true)
			selection.append(m)


func _selection_ranged() -> Array:
	var out: Array = []
	for u in selection:
		if _alive(u) and bool(UnitData.get_data(u.type_id)["ranged"]):
			out.append(u)
	return out


func _selection_alive_units() -> Array:
	var ts: Array = []
	for u in selection:
		if _alive(u):
			ts.append(u)
	return ts


func _apply_ranged_defaults(u) -> void:
	var d: Dictionary = UnitData.get_data(str(u.type_id))
	if not bool(d.get("ranged", false)):
		return
	u.volley_mode = bool(d.get("default_volley", ranged_order_mode != "melee"))
	u.snipe_mode = bool(d.get("default_snipe", default_snipe))


# ---------------------------------------------------------------------------
# Unit panel data, fire-mode toggles, abilities, popups & SquadManager
# ---------------------------------------------------------------------------

func _pane_sections() -> Array:
	var sections: Array = []
	var in_squad := {}
	var sids: Array = squads.keys()
	sids.sort()
	for sid in sids:
		if squad_team(int(sid)) != 0:
			continue
		var smembers: Array = _squad_alive(int(sid))
		if smembers.is_empty():
			continue
		squads[int(sid)] = smembers
		for u in smembers:
			in_squad[u.get_instance_id()] = true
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
		sections.append({"header": Loc.t("pane_squad_header", [int(sid), gtag]),
				"squad": int(sid), "units": smembers})

	var lowest_group := {}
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
			sections.append({"header": Loc.t("pane_group_header", [int(g)]), "units": members})
	var loose: Array = []
	for u in player_units:
		if _alive(u) and not lowest_group.has(u.get_instance_id()) \
				and not in_squad.has(u.get_instance_id()):
			loose.append(u)
	sections.append({"header": "", "units": loose})
	return sections


func _refresh_pane() -> void:
	hud.refresh_pane(_pane_sections())


func _ranged_will_apply() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		return ranged_order_mode == "melee"
	var first := bool(ts[0].volley_mode)
	for t in ts:
		if bool(t.volley_mode) != first:
			return str(Settings.gets("battle.mixed_ranged_default", "volley")).to_lower() == "volley"
	return not first


func _ranged_state_now() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		return ranged_order_mode != "melee"
	var first := bool(ts[0].volley_mode)
	for t in ts:
		if bool(t.volley_mode) != first:
			return str(Settings.gets("battle.mixed_ranged_default", "volley")).to_lower() == "volley"
	return first


func _on_ranged_toggle() -> void:
	var v := _ranged_will_apply()
	var ts := _selection_ranged()
	for t in ts:
		t.volley_mode = v
	if ts.is_empty():
		ranged_order_mode = "range" if v else "melee"
	hud.update_ranged_toggle()


func _snipe_will_apply() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		return not default_snipe
	var first := bool(ts[0].snipe_mode)
	for t in ts:
		if bool(t.snipe_mode) != first:
			return str(Settings.gets("battle.mixed_snipe_default", "snipe")).to_lower() == "snipe"
	return not first


func _snipe_state_now() -> bool:
	var ts := _selection_ranged()
	if ts.is_empty():
		return default_snipe
	var first := bool(ts[0].snipe_mode)
	for t in ts:
		if bool(t.snipe_mode) != first:
			return str(Settings.gets("battle.mixed_snipe_default", "snipe")).to_lower() == "snipe"
	return first


func _on_snipe_toggle() -> void:
	var v := _snipe_will_apply()
	var ts := _selection_ranged()
	for t in ts:
		t.snipe_mode = v
	if ts.is_empty():
		default_snipe = v
	hud.update_snipe_toggle()


func _on_ability_pressed(aid: String) -> void:
	var fired := 0
	for u in _selection_alive_units():
		for ab in u.abilities():
			if ab is Dictionary and str(ab.get("id", "")) == aid and u.use_ability(ab):
				fired += 1
				_emit_mod_hook("ability_used", {"unit": u, "ability": ab, "mgr": self})
				break
	_show_status(Loc.t("status_ability_used", [aid, fired]))


func _on_pane_row(u) -> void:
	if not _alive(u):
		return
	var ctrl := _ctrl_held_at_press or Input.is_key_pressed(KEY_CTRL)
	if ctrl:
		if selection.has(u):
			selection.erase(u)
			u.set_selected(false)
		else:
			u.set_selected(true)
			selection.append(u)
	else:
		_clear_selection()
		u.set_selected(true)
		selection.append(u)
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()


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
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()


func _close_popup() -> void:
	if _popup_menu != null and is_instance_valid(_popup_menu):
		_popup_menu.hide()
		_popup_menu.queue_free()
	_popup_menu = null
	_popup_units.clear()


func _on_row_gui_input(event: InputEvent, row: Button) -> void:
	var mb := event as InputEventMouseButton
	if mb == null or not mb.pressed or mb.button_index != MOUSE_BUTTON_RIGHT:
		return
	get_viewport().set_input_as_handled()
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
	hud.ui_layer.add_child(menu)
	_popup_menu = menu
	return menu


func _open_unit_squad_menu(u, pos: Vector2) -> void:
	var menu := _new_popup("UnitMenu")
	var sids: Array = squads.keys()
	sids.sort()
	for sid in sids:
		if squad_team(int(sid)) != 0 or int(sid) == int(u.squad_id):
			continue
		var idx := menu.item_count
		_popup_units.append(int(sid))
		menu.add_item(Loc.t("unit_menu_join", [int(sid)]), idx)
	if int(u.squad_id) >= 0:
		var idx := menu.item_count
		_popup_units.append(-1)
		menu.add_item(Loc.t("unit_menu_leave", [int(u.squad_id)]), idx)
	menu.add_separator()
	var live_sel := _selection_alive_units()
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
		var members := _selection_alive_units()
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


func _open_squad_manager() -> void:
	_close_squad_manager()
	var sm = SquadManagerScript.new()
	sm.name = "SquadManager"
	sm.mgr = self
	hud.ui_layer.add_child(sm)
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


# ---------------------------------------------------------------------------
# Orders & formations (delegating geometry to FormationLayout)
# ---------------------------------------------------------------------------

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
	point = _clamp_map_point(point)
	var target = _enemy_near(point, 3.0)
	if target != null:
		for u in selection:
			if _alive(u):
				u.command_attack(target, bool(u.volley_mode))
		for u in selection:
			if _alive(u) and int(u.squad_id) >= 0:
				squad_shapes.erase(int(u.squad_id))
		return
	var targets := _order_targets(point)
	for u in selection:
		if not _alive(u):
			continue
		var id: int = u.get_instance_id()
		if targets.has(id):
			u.command_move(point, targets[id] - point)


func _halt_selected() -> void:
	var n := 0
	for u in selection:
		if _alive(u):
			u.command_halt()
			n += 1
	_show_status(Loc.t("status_halted", [n]) if n > 0 else Loc.t("status_halt_none"))


func _clamp_map_point(p: Vector3) -> Vector3:
	return FormationLayout.clamp_map_point(p, GameWorld.map_half)

func _order_entries() -> Array:
	return FormationLayout.order_entries(selection)

func _formation_slots(origin: Vector3) -> Array:
	return FormationLayout.formation_slots(selection, origin, formation_spacing)

func _order_targets(point: Vector3) -> Dictionary:
	return FormationLayout.order_targets(selection, point, squad_shapes,
			formation_spacing, GameWorld.map_half)

func _line_place_entries(a: Vector3, b: Vector3, issue: bool, out: Array) -> void:
	FormationLayout.line_place_entries(selection, squad_shapes, a, b, issue, out,
			formation_spacing, GameWorld.map_half)

func _line_preview_slots(a: Vector3, b: Vector3) -> Array:
	var out: Array = []
	_line_place_entries(a, b, false, out)
	return out

func _issue_line_order(a: Vector3, b: Vector3) -> void:
	var out: Array = []
	_line_place_entries(a, b, true, out)
	_show_status(Loc.t("status_line_up", [out.size()]))


func _open_formation_popup() -> void:
	if selection.is_empty():
		_show_status(Loc.t("status_nothing_selected"))
		return
	var menu := _new_popup(FORMATION_POPUP_NAME)
	for i in FormationLayout.FORMATION_KINDS.size():
		menu.add_item(FormationLayout.FORMATION_KINDS[i].capitalize(), i)
	menu.id_pressed.connect(_on_formation_item)
	var pos := _last_mouse_pos if _last_mouse_pos != Vector2.ZERO else Vector2(60.0, 60.0)
	_popup_reposition = Rect2i(Vector2i(pos), Vector2i(190, 220))
	menu.popup(_popup_reposition)


func _on_formation_item(idx: int) -> void:
	var kind := "default"
	if idx >= 0 and idx < FormationLayout.FORMATION_KINDS.size():
		kind = str(FormationLayout.FORMATION_KINDS[idx])
	_apply_formation(kind)
	_close_popup()


func _apply_formation(kind: String) -> void:
	var n := FormationLayout.apply_formation(selection, squad_shapes, kind,
			get_viewport().get_camera_3d(), formation_spacing, GameWorld.map_half)
	if n > 0:
		_show_status(Loc.t("status_formation", [kind.capitalize(), n]))


func _update_order_preview() -> void:
	hud.clear_order_preview()
	if not _rmb_dragging or selection.is_empty():
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var point := _clamp_map_point(_ground_point_from_screen(_last_mouse_pos))
	var over_enemy := _enemy_near(point, 4.0) != null
	var col := Color(1.0, 0.45, 0.45, 0.9) if over_enemy else Color(0.6, 1.0, 0.7, 0.9)
	var line_min_px := Settings.getf("ui.line_drag_min_px", 48.0)
	var is_line := selection.size() > 1 and _last_mouse_pos.distance_to(_drag_start) > line_min_px
	var slots: Array = _line_preview_slots(_clamp_map_point(_line_start), point) \
			if is_line else _order_targets(point).values()
	hud.draw_order_preview(cam, col, _line_start, point, is_line, slots)


# ---------------------------------------------------------------------------
# Game loop, win detection & screenshots
# ---------------------------------------------------------------------------

func _process(delta: float) -> void:
	player_units = player_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	enemy_units = enemy_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	var prev_sel_count := selection.size()
	selection = selection.filter(func(u): return is_instance_valid(u) and not u.dead)
	if _rmb_dragging and selection.size() != prev_sel_count:
		_update_order_preview()
	_all_units = _all_units.filter(func(u): return is_instance_valid(u))
	sim.prune()
	_prune_squads()
	_maintain_sim(delta)
	hud.tick_toast(delta)

	var sim_delta := delta * get_sim_scale()
	if not battle_over and sim_delta > 0.0:
		_emit_mod_hook("battle_tick", {"delta": delta, "sim_delta": sim_delta, "mgr": self})

	if _autoshot_enabled and _shot_count < MAX_AUTOSHOOTS:
		_shot_timer += delta
		if _shot_timer >= AUTOSHOT_INTERVAL:
			_shot_timer = 0.0
			_capture_screenshot("auto")

	if _markers != null:
		_markers.refresh(selection)

	_pane_refresh -= delta
	if _pane_refresh <= 0.0:
		_pane_refresh = _pane_refresh_interval
		_refresh_pane()

	if battle_over:
		return
	_check_victory()


func _check_victory() -> void:
	# Allow mods or maps to plug in a custom victory rule via ModLoader.
	var ml := get_node_or_null("/root/ModLoader")
	if ml != null and ml.has_method("evaluate_victory_rule"):
		var custom_res: Variant = ml.evaluate_victory_rule(self)
		if custom_res is String and not (custom_res as String).is_empty():
			_end_battle(str(custom_res))
			return
		if custom_res is bool and custom_res == false:
			return # custom rule explicitly reports battle still ongoing
	# Default victory rule: last side with living non-building fighters wins.
	var fighters_left := _count_fighters(enemy_units)
	var players_left := _count_fighters(player_units)
	if players_left == 0:
		_end_battle(Loc.t("status_defeat"))
	elif fighters_left == 0:
		_end_battle(Loc.t("status_victory"))


func _physics_process(_delta: float) -> void:
	if battle_over:
		return
	var paused_tag := Loc.t("status_paused_tag") if battle_paused else ""
	hud.status_label.text = Loc.t("status_army_counts", [
		player_units.size(), _count_fighters(enemy_units), paused_tag])


func _count_fighters(list) -> int:
	var n := 0
	for u in list:
		if u != null and is_instance_valid(u) and not u.dead and not u.is_building:
			n += 1
	return n


func _end_battle(message: String) -> void:
	battle_over = true
	print("[BattleManager] Battle over: ", message)
	hud.status_label.text = message
	hud.status_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.2))
	hud.status_label.add_theme_font_size_override("font_size", 36)
	_emit_mod_hook("battle_end", {"message": message, "mgr": self})
	if hud.end_panel != null and is_instance_valid(hud.end_panel):
		return
	_show_battle_summary(message)


func _show_battle_summary(message: String) -> void:
	var duration := maxf(float(Time.get_ticks_msec() - _battle_start_msec) / 1000.0, 0.0)
	hud.show_battle_summary(message, duration,
			_count_fighters(player_units), int(_initial_fighters.get(0, 0)),
			_count_fighters(enemy_units), int(_initial_fighters.get(1, 0)))


func display_is_headless() -> bool:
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


# ---------------------------------------------------------------------------
# Simulation maintenance delegates (SimScheduler)
# ---------------------------------------------------------------------------

func unit_by_sim_index(id: int):
	return sim.unit_by_sim_index(id)

func _maintain_sim(delta: float) -> void:
	sim.maintain(delta, _all_units, battle_over)

func _rebuild_grid() -> void:
	sim.rebuild_grid(_all_units)

func grid_nearby_units(u) -> Array:
	return sim.grid_nearby_units(u)


func grid_separation_impulse(u) -> Vector3:
	return sim.grid_separation_impulse(u)

func scan_nearest_for(u, chase_range: float):
	return sim.scan_nearest_for(u, chase_range, _all_units)

func dispatch_parallel_scan() -> void:
	sim.dispatch_parallel_scan(_all_units)


# ---------------------------------------------------------------------------
# Mod hook helper (no-op when ModLoader autoload is absent in standalone tests)
# ---------------------------------------------------------------------------

func _emit_mod_hook(event_name: String, ctx: Dictionary) -> void:
	var ml := get_node_or_null("/root/ModLoader")
	if ml != null and ml.has_method("emit_hook"):
		ml.emit_hook(event_name, ctx)


# ---------------------------------------------------------------------------
# Visual regression / diagnostic hooks (env-gated)
# ---------------------------------------------------------------------------

const DRAGTEST_SHOTS := [
	{"dist": 60.0, "height": 50.0},
	{"dist": 95.0, "height": 14.0},
	{"dist": 25.0, "height": 100.0},
	{"dist": 40.0, "height": 6.0},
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
		_capture_screenshot("drag_h%d_d%d" % [int(cfg["height"]), int(cfg["dist"])])
		await get_tree().create_timer(0.25).timeout
		vp.push_input(_mk_mouse_btn(MOUSE_BUTTON_LEFT, false, endp))
		await get_tree().create_timer(0.35).timeout
		print("[DRAGTEST] h=%d d=%d selected=%d/%d" % [
			int(cfg["height"]), int(cfg["dist"]), selection.size(), player_units.size()])
	print("[DRAGTEST] done")
	get_tree().quit()


func _run_marker_shot() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam != null:
		cam.global_position = Vector3(0.0, 26.0, 42.0)
		cam.look_at(Vector3.ZERO, Vector3.UP)
	await get_tree().create_timer(1.0).timeout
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
