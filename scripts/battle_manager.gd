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
const UnitStatsPanelScript := preload("res://scripts/unit_stats_panel.gd")
const SimScheduler := preload("res://scripts/sim_scheduler.gd")
const FormationLayout := preload("res://scripts/formation_layout.gd")
const BattleHud := preload("res://scripts/battle_hud.gd")
const MoraleSystem := preload("res://scripts/morale_system.gd")
const DuelManager := preload("res://scripts/duel_manager.gd")
const SimKernel := preload("res://scripts/sim_kernel.gd")
const UnitRenderer := preload("res://scripts/unit_renderer.gd")
const MegaArmySim := preload("res://scripts/mega_army_sim.gd")
const MegaUnitProxy := preload("res://scripts/mega_unit_proxy.gd")
const AppearanceStore := preload("res://scripts/character/appearance_store.gd")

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
const UNIT_MENU_OPEN_SQUAD_MGR_ID := 900100
const UNIT_MENU_NEW_SQUAD_ID := 900101
const UNIT_MENU_UNIT_STATS_ID := 900102
const POPUP_CLOSE_ID := 900201
const FORMATION_POPUP_NAME := "FormationMenu"
const PANE_SELECTED_PREFIX := BattleHud.PANE_SELECTED_PREFIX

enum BattlePhase { DEPLOYMENT, ACTIVE, VICTORY_PENDING, ENDED }

# Core subsystems
var sim := SimScheduler.new()
var hud := BattleHud.new()
var morale_sys := MoraleSystem.new()
var duel_mgr := DuelManager.new()
var sim_kernel := SimKernel.new()
var appearance_store := AppearanceStore.new()
var mega_sim: MegaArmySim = null
var mega_sim_active := false
var mega_sim_threshold := 600
var mega_selection := PackedInt32Array()
var mega_squads := {} # sid -> PackedInt32Array (slots)
var mega_groups := {} # group_num -> PackedInt32Array (slots)
var _mega_proxies := {} # slot -> MegaUnitProxy (lazy UI cache)
var _mega_selected_set := {}
var _mega_sim_accum := 0.0
var _mega_sim_dt_accum := 0.0 # slot -> true (O(1) lookup)
var unit_renderer: UnitRenderer = null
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
var deployment_enabled := true
var nightfall_limit_sec := 720.0

# Battle state
var battle_phase: int = BattlePhase.ACTIVE
var _all_units: Array = []
var player_units: Array = []
var enemy_units: Array = []
var selection: Array = []
var _building_refs: Array = []
var unit_groups := {}
var squads := {}
var squad_teams := {} # sid -> int team (0 = player, 1 = enemy)
var squad_shapes := {} # sid -> {Unit: Vector3 offset}
var _squad_counter := 0        # Player squads ALWAYS start at #1, #2, #3...
var _enemy_squad_counter := 10000 # Enemy squads use separate namespace so player starts at #1
var battle_over := false
var _spawn_layout_clean := false
var _battle_start_msec := 0
var battle_elapsed_sim := 0.0
var _initial_fighters := {0: 0, 1: 0}
var escaped_survivors := {0: 0, 1: 0}
var _deploy_overlay: MeshInstance3D = null
var _sun_light: DirectionalLight3D = null
var _sun_base_rot := Vector3.ZERO
var _sun_base_color := Color.WHITE
var _sun_base_energy := 1.0
var _pane_dirty := true
var _roster_dirty := true
var _batch_mode_active := false
var _batch_slice_cursor := 0
var _slice_accum_dt := PackedFloat32Array()
var _render_frame_skip := 0
var _lightweight_spawn := false
var _perf_log_timer := 10.0
const BATCH_UNIT_THRESHOLD := 250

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
var _stats_panel = null
var _pane_box_pressed := false
var _pane_box_dragging := false
var _pane_box_ctrl := false
var _pane_box_start := Vector2.ZERO
var _pane_box_end := Vector2.ZERO
var _suppress_pane_click := false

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
	if battle_over or battle_paused or battle_phase == BattlePhase.DEPLOYMENT:
		return 0.0
	return battle_speed


func _ready() -> void:
	Settings.ensure_loaded()
	Settings.apply_camera_bindings()
	_load_settings()
	UnitData.ensure_overlays()
	var setup_node := get_node_or_null("/root/GameSetup")
	if setup_node != null:
		var want_scale := float(setup_node.map_size_scale()) if setup_node.has_method("map_size_scale") else 1.0
		if str(setup_node.map_path) != GameWorld.map_path or absf(want_scale - GameWorld.map_scale) > 0.001:
			GameWorld.reload_map(str(setup_node.map_path), want_scale)
		if setup_node.get("nightfall_minutes") != null:
			nightfall_limit_sec = maxf(float(setup_node.nightfall_minutes), 0.0) * 60.0
	GameWorld.build_terrain_mesh(self)
	sim.build_road_graph(GameWorld)
	if not GameWorld.terrain_changed.is_connected(_on_terrain_changed):
		GameWorld.terrain_changed.connect(_on_terrain_changed)
	var old_ground := get_node_or_null("../Ground/MeshInstance3D")
	if old_ground != null:
		old_ground.visible = false
	_sun_light = get_node_or_null("../DirectionalLight3D") as DirectionalLight3D
	if _sun_light != null:
		_sun_base_rot = _sun_light.rotation_degrees
		_sun_base_color = _sun_light.light_color
		_sun_base_energy = _sun_light.light_energy
	hud.build(self)
	_markers = OrderMarkers.new()
	_markers.name = "OrderMarkers"
	add_child(_markers)
	unit_renderer = UnitRenderer.new()
	unit_renderer.name = "UnitRenderer"
	unit_renderer.instanced_threshold = maxi(Settings.geti("sim.instanced_min_units", 120), 20)
	unit_renderer.appearance_store = appearance_store
	add_child(unit_renderer)
	sim_kernel.init_backend(Settings.gets("sim.combat_backend", "auto"))
	_spawn_armies()
	var skip_deploy := OS.get_environment("TW_SELFTEST") != "" \
			or OS.get_environment("TW_AUTOSTART") != "" \
			or OS.get_environment("TW_DRAGTEST") != "" \
			or OS.get_environment("TW_MARKER_SHOT") != "" \
			or OS.get_environment("TW_END_SHOT") != ""
	if deployment_enabled and not skip_deploy:
		enter_deployment_phase()
	else:
		battle_phase = BattlePhase.ACTIVE
		hud.refresh_phase_ui(battle_phase)
	hud.refresh_time_ui(battle_elapsed_sim, nightfall_limit_sec)
	var gl := get_node_or_null("/root/GameLogger")
	if gl != null:
		gl.info("BattleManager", "Battle ready | map=%s (scale=%.2f) | units=%d | backend=%s | phase=%d" % [
			GameWorld.map_path, GameWorld.map_scale,
			mega_sim.count if mega_sim_active else _all_units.size(),
			mega_sim.status_message() if mega_sim_active else sim_kernel.gpu_status_message(),
			battle_phase
		])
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


func _exit_tree() -> void:
	if sim_kernel != null:
		sim_kernel.dispose()
	if mega_sim != null:
		mega_sim.dispose()
		mega_sim = null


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
	mega_sim_threshold = maxi(Settings.geti("sim.mega_sim_threshold", 600), 60)
	speed_min = clampf(Settings.getf("battle.speed_min", speed_min), 0.05, 1.0)
	speed_max = maxf(Settings.getf("battle.speed_max", speed_max), speed_min * 2.0)
	speed_step = clampf(Settings.getf("battle.speed_step", speed_step), 0.05, speed_max)
	click_pick_radius_px = maxf(Settings.getf("ui.click_pick_radius_px", click_pick_radius_px), 8.0)
	drag_click_threshold_px = maxf(Settings.getf("ui.drag_click_threshold_px", drag_click_threshold_px), 1.0)
	formation_spacing = maxf(Settings.getf("ui.formation_spacing", formation_spacing), 0.5)
	deployment_enabled = Settings.getb("battle.deployment_enabled", deployment_enabled)
	nightfall_limit_sec = maxf(Settings.getf("battle.nightfall_minutes", 12.0), 0.0) * 60.0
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
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()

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
		var team_totals := {0: 0, 1: 0}
		for team in [0, 1]:
			for entry in menu_comps[team]:
				team_totals[team] += maxi(int(entry.get("count", 0)), 0)
		var total_requested := int(team_totals[0]) + int(team_totals[1])
		var force_nodes := OS.get_environment("TW_SELFTEST") != ""
		if total_requested >= mega_sim_threshold and not force_nodes:
			_spawn_mega_armies(ordered, menu_comps, team_totals)
			return
		var inst_thresh := unit_renderer.instanced_threshold if unit_renderer != null else 120
		_lightweight_spawn = total_requested >= inst_thresh
		var team_cursor := {0: 0, 1: 0}
		for type_id in ordered:
			for team in [0, 1]:
				var cnt := 0
				for entry in menu_comps[team]:
					if str(entry.get("type", "")) == type_id:
						cnt = maxi(int(entry.get("count", 0)), 0)
				var sx := player_x if team == 0 else enemy_x
				var spawned_col: Array = []
				var large_army: bool = int(team_totals[team]) > 60
				if large_army:
					# Non-overlapping multi-rank deployment block across the team's
					# half of the battlefield so 1,000–5,000 units never stack at spawn.
					var spacing := maxf(column_gap * 0.85, 2.8)
					var z_span := maxf((GameWorld.map_half - 6.0) * 2.0, 20.0)
					var rows_z := maxi(int(floorf(z_span / spacing)), 8)
					var x_dir := -1.0 if team == 0 else 1.0
					var x_front := -GameWorld.map_half * 0.28 if team == 0 else GameWorld.map_half * 0.28
					for i in cnt:
						var idx_t: int = int(team_cursor[team])
						team_cursor[team] = idx_t + 1
						var col_z := idx_t % rows_z
						var rank_x := idx_t / rows_z
						var px := clampf(x_front + float(rank_x) * spacing * x_dir,
								-GameWorld.map_half + 4.0, GameWorld.map_half - 4.0)
						var pz := clampf(-z_span * 0.5 + float(col_z) * spacing,
								-GameWorld.map_half + 4.0, GameWorld.map_half - 4.0)
						spawned_col.append(_spawn_unit(type_id, team, Vector3(px, 0.0, pz)))
				else:
					for i in cnt:
						var z := float(layout[type_id]) + (i - 1) * column_gap
						spawned_col.append(_spawn_unit(type_id, team, Vector3(sx, 0.0, z)))
				if team == 1 and not spawned_col.is_empty():
					_create_squad(spawned_col, 1)
	_spawn_commanders(setup_node, player_x, enemy_x)
	_spawn_buildings()
	_resolve_overlaps()
	_battle_start_msec = Time.get_ticks_msec()
	_initial_fighters[0] = _count_fighters(player_units)
	_initial_fighters[1] = _count_fighters(enemy_units)


# Spatial-hash O(N) overlap resolution (replaces O(N^2 * 12) loop that took
# 24M iterations at 2,000 units). Produces identical clean overlap-free starts.
func _resolve_overlaps(iterations: int = 8) -> void:
	var cell_sz := 6.0
	var inv_cell := 1.0 / cell_sz
	var bound := GameWorld.map_half - 4.0
	for _it in iterations:
		var cells := {}
		for u in _all_units:
			if u == null or not is_instance_valid(u) or u.dead:
				continue
			var ck := Vector2i(int(floori(u.global_position.x * inv_cell)),
					int(floori(u.global_position.z * inv_cell)))
			if not cells.has(ck):
				cells[ck] = []
			(cells[ck] as Array).append(u)
		var moved := false
		for u in _all_units:
			if u == null or not is_instance_valid(u) or u.dead or u.is_building:
				continue
			var cx := int(floori(u.global_position.x * inv_cell))
			var cz := int(floori(u.global_position.z * inv_cell))
			for dx_c in range(-1, 2):
				for dz_c in range(-1, 2):
					var bucket: Array = cells.get(Vector2i(cx + dx_c, cz + dz_c), [])
					for v in bucket:
						if v == u or v.sim_index <= u.sim_index:
							continue
						var d: Vector3 = u.global_position - v.global_position
						d.y = 0.0
						var dist_sq := d.length_squared()
						var need := maxf(MIN_START_SPACING, u.sep_radius + v.sep_radius - 0.6)
						if dist_sq >= need * need:
							continue
						var dist := sqrt(dist_sq)
						d = Vector3(1.0, 0.0, 0.0) if dist < 0.01 else d / dist
						var push := (need - dist) * 0.5 + 0.05
						u.global_position.x = clampf(u.global_position.x + d.x * push, -bound, bound)
						u.global_position.z = clampf(u.global_position.z + d.z * push, -bound, bound)
						if not v.is_building:
							v.global_position.x = clampf(v.global_position.x - d.x * push, -bound, bound)
							v.global_position.z = clampf(v.global_position.z - d.z * push, -bound, bound)
						moved = true
		if not moved:
			break
	for u in _all_units:
		if u != null and is_instance_valid(u) and GameWorld.has_method("height_at"):
			u.global_position.y = float(GameWorld.height_at(
					u.global_position.x, u.global_position.z))
	_spawn_layout_clean = _check_spawn_layout()
	if unit_renderer != null:
		unit_renderer.mark_dirty()


func _check_spawn_layout() -> bool:
	var cell_sz := 6.0
	var inv_cell := 1.0 / cell_sz
	var cells := {}
	for u in _all_units:
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		var ck := Vector2i(int(floori(u.global_position.x * inv_cell)),
				int(floori(u.global_position.z * inv_cell)))
		if not cells.has(ck):
			cells[ck] = []
		(cells[ck] as Array).append(u)
	var min_d2 := (MIN_START_SPACING - 0.01) * (MIN_START_SPACING - 0.01)
	for a in _all_units:
		if a == null or not is_instance_valid(a) or a.dead:
			continue
		var cx := int(floori(a.global_position.x * inv_cell))
		var cz := int(floori(a.global_position.z * inv_cell))
		for dx_c in range(-1, 2):
			for dz_c in range(-1, 2):
				var bucket: Array = cells.get(Vector2i(cx + dx_c, cz + dz_c), [])
				for c in bucket:
					if c == a or c.sim_index <= a.sim_index:
						continue
					var dx: float = a.global_position.x - c.global_position.x
					var dz: float = a.global_position.z - c.global_position.z
					if dx * dx + dz * dz < min_d2:
						return false
	return true


func _spawn_commanders(setup_node, player_x: float, enemy_x: float) -> void:
	if setup_node == null or not ("team_commanders" in setup_node):
		return
	var CharReg := preload("res://scripts/character/character_registry.gd")
	for team in [0, 1]:
		var cpid := int(setup_node.team_commanders.get(team, -1))
		if cpid < 0:
			continue
		var preset := CharReg.get_by_id(cpid)
		if preset.is_empty():
			continue
		var ctype := str(preset.get("unit_type", "sword"))
		var sx := (player_x + 4.0) if team == 0 else (enemy_x - 4.0)
		var sy := float(GameWorld.height_at(sx, 0.0)) if GameWorld.has_method("height_at") else 0.0
		_spawn_unit(ctype, team, Vector3(sx, sy, 0.0), cpid)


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


func _spawn_unit(type_id: String, team: int, pos: Vector3, preset_id: int = -1) -> Node3D:
	var u := UnitScript.new()
	var sid := sim.register_unit(u)
	u.name = "%s_%d" % [type_id, sid]
	add_child(u)
	_all_units.append(u)
	_roster_dirty = true
	u.setup(type_id, team, _lightweight_spawn)
	u.global_position = pos
	if not u.is_building:
		var init_dir := Vector3.RIGHT if team == 0 else Vector3.LEFT
		u.global_basis = Basis.looking_at(init_dir, Vector3.UP)
	u.add_to_group("units")
	_apply_ranged_defaults(u)
	if not u.is_building:
		appearance_store.init_unit(sid, type_id, team, -1, preset_id)
		u.armor_bonus_from_gear = appearance_store.get_armor_delta(sid)
		if preset_id >= 0:
			var cname := Loc.t(appearance_store.get_display_name(sid, ""))
			if not cname.is_empty():
				u.custom_display_name = cname
				u._refresh_label()
	if team == 0:
		player_units.append(u)
	else:
		enemy_units.append(u)
	if _batch_mode_active:
		u.batch_managed = true
		u.set_process(false)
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
	elif event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.pressed:
			_ctrl_held_at_press = mb.ctrl_pressed or mb.meta_pressed
		_handle_pane_box_button(mb)
	elif event is InputEventMouseMotion:
		_handle_pane_box_motion(event as InputEventMouseMotion)


func _pane_box_allowed() -> bool:
	if battle_over or hud.pane_scroll == null or not hud.pane_scroll.is_visible_in_tree():
		return false
	if _squad_manager != null and is_instance_valid(_squad_manager) and _squad_manager.visible:
		return false
	if _stats_panel != null and is_instance_valid(_stats_panel) and _stats_panel.visible:
		return false
	if _popup_menu != null and is_instance_valid(_popup_menu) and (_popup_menu as PopupMenu).visible:
		return false
	return true


func _handle_pane_box_button(mb: InputEventMouseButton) -> void:
	if hud.pane_scroll != null and hud.pane_scroll.is_visible_in_tree():
		var srect_w: Rect2 = hud.pane_scroll.get_global_rect()
		if (mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN) \
				and mb.pressed and srect_w.has_point(mb.global_position):
			# Scroll the unit pane directly and consume the wheel so it never
			# zooms/moves the 3D camera while hovering over the right column.
			var step_px := 48
			var dir := -1 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else 1
			hud.pane_scroll.scroll_vertical = maxi(hud.pane_scroll.scroll_vertical + dir * step_px, 0)
			get_viewport().set_input_as_handled()
			return
	if mb.button_index != MOUSE_BUTTON_LEFT:
		return
	if mb.pressed:
		if not _pane_box_allowed():
			return
		var srect: Rect2 = hud.pane_scroll.get_global_rect()
		if not srect.has_point(mb.global_position):
			return
		# Never steal drags on the vertical scrollbar so the user can grab and
		# scroll the right column freely.
		var vsb := hud.pane_scroll.get_v_scroll_bar()
		if vsb != null and vsb.visible:
			if vsb.get_global_rect().grow(4.0).has_point(mb.global_position) \
					or mb.global_position.x >= srect.end.x - maxf(vsb.size.x, 16.0) - 4.0:
				return
		_pane_box_pressed = true
		_pane_box_dragging = false
		_pane_box_ctrl = mb.ctrl_pressed or mb.meta_pressed or Input.is_key_pressed(KEY_CTRL)
		_pane_box_start = mb.global_position
		_pane_box_end = mb.global_position
	elif _pane_box_pressed:
		var was_dragging := _pane_box_dragging
		_pane_box_pressed = false
		_pane_box_dragging = false
		hud.hide_pane_drag_rect()
		if was_dragging:
			_suppress_pane_click = true
			call_deferred("_clear_pane_click_suppress")
			var rect := Rect2(
				Vector2(minf(_pane_box_start.x, _pane_box_end.x), minf(_pane_box_start.y, _pane_box_end.y)),
				(_pane_box_end - _pane_box_start).abs()
			)
			_apply_pane_box_select(rect, _pane_box_ctrl)
			get_viewport().set_input_as_handled()


func _handle_pane_box_motion(mm: InputEventMouseMotion) -> void:
	if not _pane_box_pressed:
		return
	_pane_box_end = mm.global_position
	if not _pane_box_dragging and _pane_box_start.distance_to(_pane_box_end) > drag_click_threshold_px:
		_pane_box_dragging = true
	if _pane_box_dragging:
		hud.set_pane_drag_rect(_pane_box_start, _pane_box_end)
		get_viewport().set_input_as_handled()


func _clear_pane_click_suppress() -> void:
	_suppress_pane_click = false


func _apply_pane_box_select(rect: Rect2, ctrl: bool) -> void:
	if hud.pane == null or hud.pane_scroll == null:
		return
	var clip_rect: Rect2 = hud.pane_scroll.get_global_rect()
	if mega_sim_active:
		var hit_sids: Array = []
		for b in hud.pane.find_children("*", "Button", true, false):
			if not (b is Button) or not (b as Button).is_visible_in_tree():
				continue
			var br: Rect2 = (b as Button).get_global_rect()
			if not br.intersects(clip_rect) or not br.intersects(rect):
				continue
			if b.has_meta("squad_id"):
				var sid := int(b.get_meta("squad_id"))
				if not hit_sids.has(sid):
					hit_sids.append(sid)
		if not hit_sids.is_empty():
			_mega_apply_squad_box_select(hit_sids, ctrl)
		return
	var hits: Array = []
	for b in hud.pane.find_children("*", "Button", true, false):
		if not (b is Button) or not (b as Button).is_visible_in_tree():
			continue
		var br: Rect2 = (b as Button).get_global_rect()
		if not br.intersects(clip_rect) or not br.intersects(rect):
			continue
		if b.has_meta("squad_id"):
			var sid := int(b.get_meta("squad_id"))
			for m in _squad_alive(sid):
				if _selectable(m) and not hits.has(m):
					hits.append(m)
		elif b.has_meta("row_unit"):
			var u = b.get_meta("row_unit")
			if _selectable(u) and not hits.has(u):
				hits.append(u)
	if not ctrl:
		_clear_selection()
		for u in hits:
			u.set_selected(true)
			selection.append(u)
	elif not hits.is_empty():
		var all_already := true
		for u in hits:
			if not selection.has(u):
				all_already = false
				break
		if all_already:
			for u in hits:
				selection.erase(u)
				u.set_selected(false)
		else:
			for u in hits:
				if not selection.has(u):
					u.set_selected(true)
					selection.append(u)
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()
	_refresh_pane()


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
	elif Settings.command_matches(event, str(commands.get("free_roam", "g"))):
		_free_roam_selected()
	elif Settings.command_matches(event, str(commands.get("retreat", "k"))):
		_retreat_selected()
	elif Settings.command_matches(event, str(commands.get("formation", "o"))):
		_open_formation_popup()
	elif Settings.command_matches(event, str(commands.get("deselect", "escape"))):
		if _stats_panel != null and is_instance_valid(_stats_panel) \
				and _stats_panel.visible:
			_close_unit_stats()
		elif _squad_manager != null and is_instance_valid(_squad_manager) \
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
			var sel_sz := mega_selection.size() if mega_sim_active else selection.size()
			if sel_sz > 0 and not was_pan:
				var line_min_px := Settings.getf("ui.line_drag_min_px", 48.0)
				if mb.position.distance_to(_drag_start) > line_min_px and sel_sz > 1:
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


func _selectable(u) -> bool:
	return _alive(u) and not bool(u.routed)


func on_unit_routed(u) -> void:
	if u == null or not is_instance_valid(u):
		return
	selection.erase(u)
	u.set_selected(false)
	if int(u.squad_id) >= 0:
		_squad_unassign(u)
	for g in unit_groups.keys():
		var arr: Array = unit_groups[g]
		if arr.has(u):
			arr.erase(u)
			if arr.is_empty():
				unit_groups.erase(g)
	if _rmb_dragging:
		_update_order_preview()
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()
	morale_sys.on_unit_routed(self, u)


func on_unit_killed(u) -> void:
	_roster_dirty = true
	_pane_dirty = true
	morale_sys.on_unit_killed(self, u)


func on_duel_resolved(winner, loser, center: Vector3, outcome: String) -> void:
	morale_sys.on_duel_resolved(self, winner, loser, center, outcome)
	# Optional live mid-battle scavenging on lethal duel victory (upgrades strictly better armor).
	if outcome == "death" and Settings.getb("character.enable_scavenging", true) \
			and winner != null and loser != null and is_instance_valid(winner) \
			and not winner.dead and not winner.is_building and not loser.is_building:
		_try_scavenge_from_fallen(int(winner.sim_index), int(loser.sim_index))


func on_mega_duel_resolved(winner_slot: int, loser_slot: int, _center: Vector3, outcome: String) -> void:
	if outcome == "death" and Settings.getb("character.enable_scavenging", true) \
			and winner_slot >= 0 and loser_slot >= 0:
		_try_scavenge_from_fallen(winner_slot, loser_slot)


func get_active_duels_info() -> Array:
	return duel_mgr.get_active_duels_info(self)


func focus_camera_on_world(target_pos: Vector3, dist: float = 11.5, height: float = 5.5) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	# Keep current camera horizontal yaw direction so the jump feels natural and disorientation-free!
	var back := cam.global_basis.z
	back.y = 0.0
	back = back.normalized() if back.length_squared() > 0.001 else Vector3(0.0, 0.0, 1.0)
	var dest := target_pos + back * clampf(dist, 4.5, 45.0) + Vector3(0.0, clampf(height, 1.5, 30.0), 0.0)
	var gw := get_node_or_null("/root/GameWorld")
	if gw != null and gw.has_method("height_at"):
		dest.y = maxf(dest.y, float(gw.height_at(dest.x, dest.z)) + 1.4)
	cam.look_at_from_position(dest, target_pos + Vector3(0.0, 1.1, 0.0), Vector3.UP)
	if "_wheel_target" in cam:
		cam._wheel_target = 0.0
	if "_drag_target" in cam:
		cam._drag_target = Vector2.ZERO


func _try_scavenge_from_fallen(looter_id: int, fallen_id: int) -> void:
	if not appearance_store.has_unit(looter_id) or not appearance_store.has_unit(fallen_id):
		return
	var OutfitReg := preload("res://scripts/character/outfit_registry.gd")
	for slot_name in ["torso", "helmet", "legs", "cloak"]:
		var fallen_oid := appearance_store.get_slot_outfit_id(fallen_id, slot_name)
		if fallen_oid.is_empty():
			continue
		var cur_oid := appearance_store.get_slot_outfit_id(looter_id, slot_name)
		var f_arm := float(OutfitReg.get_outfit(fallen_oid).get("armor_value", 0.0))
		var c_arm := float(OutfitReg.get_outfit(cur_oid).get("armor_value", 0.0)) if not cur_oid.is_empty() else 0.0
		if f_arm > c_arm + 4.0:
			equip_scavenged_item(looter_id, slot_name, fallen_oid)
			break


func on_unit_escaped(u) -> void:
	if u == null or not is_instance_valid(u):
		return
	_roster_dirty = true
	_pane_dirty = true
	var t := int(u.team)
	if not u.is_building:
		escaped_survivors[t] = int(escaped_survivors.get(t, 0)) + 1
	selection.erase(u)
	if int(u.squad_id) >= 0:
		_squad_unassign(u)
	for g in unit_groups.keys():
		var arr: Array = unit_groups[g]
		if arr.has(u):
			arr.erase(u)
			if arr.is_empty():
				unit_groups.erase(g)
	if _rmb_dragging:
		_update_order_preview()
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()


# ---------------------------------------------------------------------------
# Deployment phase (Phase 18)
# ---------------------------------------------------------------------------

func deployment_zone_rect() -> Rect2:
	var mh: float = GameWorld.map_half
	var x_min := -mh + 4.0
	var x_max := -mh * 0.25
	var z_min := -mh + 4.0
	var z_max := mh - 4.0
	return Rect2(Vector2(x_min, z_min), Vector2(maxf(x_max - x_min, 8.0), maxf(z_max - z_min, 8.0)))


func clamp_to_deployment_zone(p: Vector3) -> Vector3:
	var zr := deployment_zone_rect()
	var x := clampf(p.x, zr.position.x, zr.end.x)
	var z := clampf(p.z, zr.position.y, zr.end.y)
	var y := float(GameWorld.height_at(x, z)) if GameWorld.has_method("height_at") else 0.0
	return Vector3(x, y, z)


func enter_deployment_phase() -> void:
	battle_phase = BattlePhase.DEPLOYMENT
	_build_deployment_overlay()
	hud.refresh_phase_ui(battle_phase)
	_show_status(Loc.t("status_deployment_hint"))


func start_battle() -> void:
	if battle_phase != BattlePhase.DEPLOYMENT:
		return
	battle_phase = BattlePhase.ACTIVE
	_battle_start_msec = Time.get_ticks_msec()
	if _deploy_overlay != null and is_instance_valid(_deploy_overlay):
		_deploy_overlay.visible = false
	hud.refresh_phase_ui(battle_phase)
	_show_status(Loc.t("status_battle_started"))


func _build_deployment_overlay() -> void:
	if _deploy_overlay != null and is_instance_valid(_deploy_overlay):
		_deploy_overlay.visible = true
		return
	var zr := deployment_zone_rect()
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var steps_x := 8
	var steps_z := 16
	for ix in steps_x:
		for iz in steps_z:
			var x0 := lerpf(zr.position.x, zr.end.x, float(ix) / float(steps_x))
			var x1 := lerpf(zr.position.x, zr.end.x, float(ix + 1) / float(steps_x))
			var z0 := lerpf(zr.position.y, zr.end.y, float(iz) / float(steps_z))
			var z1 := lerpf(zr.position.y, zr.end.y, float(iz + 1) / float(steps_z))
			var p00 := Vector3(x0, float(GameWorld.height_at(x0, z0)) + 0.14, z0)
			var p10 := Vector3(x1, float(GameWorld.height_at(x1, z0)) + 0.14, z0)
			var p11 := Vector3(x1, float(GameWorld.height_at(x1, z1)) + 0.14, z1)
			var p01 := Vector3(x0, float(GameWorld.height_at(x0, z1)) + 0.14, z1)
			st.add_vertex(p00); st.add_vertex(p10); st.add_vertex(p11)
			st.add_vertex(p00); st.add_vertex(p11); st.add_vertex(p01)
	var mi := MeshInstance3D.new()
	mi.name = "DeploymentZoneOverlay"
	mi.mesh = st.commit()
	var mat := StandardMaterial3D.new()
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = Color(0.2, 0.65, 1.0, 0.22)
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	mi.material_override = mat
	add_child(mi)
	_deploy_overlay = mi


func _deploy_snap_units(targets: Dictionary) -> void:
	for u in selection:
		if not _selectable(u):
			continue
		var id: int = u.get_instance_id()
		if targets.has(id):
			u.global_position = clamp_to_deployment_zone(targets[id] as Vector3)
			u.command_halt()
	_rebuild_grid()
	if unit_renderer != null:
		unit_renderer.mark_dirty()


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
	if mega_sim_active:
		_mega_click_select(screen_pos)
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var best = null
	var best_dist := click_pick_radius_px
	for u in player_units:
		if not _selectable(u):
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
	if mega_sim_active:
		_mega_box_select()
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var rect := Rect2(
		Vector2(minf(_drag_start.x, _drag_end.x), minf(_drag_start.y, _drag_end.y)),
		(_drag_end - _drag_start).abs()
	)
	_clear_selection()
	for u in player_units:
		if not _selectable(u):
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
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()


func _select_all() -> void:
	if mega_sim_active:
		_mega_select_all()
		return
	_clear_selection()
	for u in player_units:
		if _selectable(u):
			u.set_selected(true)
			selection.append(u)


func _clear_selection() -> void:
	if mega_sim_active:
		_mega_clear_selection()
		return
	for u in selection:
		if is_instance_valid(u):
			u.set_selected(false)
	selection.clear()
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()


func _assign_group(n: int) -> void:
	if mega_sim_active:
		_mega_assign_group(n)
		return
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
	if mega_sim_active:
		_mega_select_group(n)
		return
	_clear_selection()
	if unit_groups.has(n):
		for u in unit_groups[n]:
			if _selectable(u):
				if not selection.has(u):
					u.set_selected(true)
					selection.append(u)
				_select_squad_members(u)
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()


func _squad_alive(sid: int) -> Array:
	if mega_sim_active:
		return _mega_squad_proxies(sid, 120)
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
	var sid: int
	if p_team == 0:
		_squad_counter += 1
		sid = _squad_counter
	else:
		_enemy_squad_counter += 1
		sid = _enemy_squad_counter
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
	if not _selectable(u):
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
			if is_instance_valid(u) and not u.dead and not u.routed:
				keep.append(u)
			elif is_instance_valid(u) and u.routed:
				u.squad_id = -1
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
	if u == null or not _selectable(u) or int(u.squad_id) < 0:
		return
	for m in _squad_alive(int(u.squad_id)):
		if _selectable(m) and not selection.has(m):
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
	if mega_sim_active:
		return _mega_pane_sections()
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
			members = _sort_selected_first(members)
			sections.append({"header": Loc.t("pane_group_header", [int(g)]), "units": members})
	var loose: Array = []
	for u in player_units:
		if _alive(u) and not lowest_group.has(u.get_instance_id()) \
				and not in_squad.has(u.get_instance_id()):
			loose.append(u)
	loose = _sort_selected_first(loose)
	sections.append({"header": "", "units": loose})
	return sections


# Put currently selected units at the top of a section list (preserving relative
# order) so truncated large-army lists always keep selected units visible!
static func _sort_selected_first(list: Array) -> Array:
	if list.size() <= 1:
		return list
	var sel: Array = []
	var unsel: Array = []
	for u in list:
		if bool(u.selected):
			sel.append(u)
		else:
			unsel.append(u)
	if sel.is_empty() or unsel.is_empty():
		return list
	sel.append_array(unsel)
	return sel


func _refresh_pane() -> void:
	_pane_dirty = false
	hud.refresh_pane(_pane_sections())
	if unit_renderer != null:
		unit_renderer.mark_dirty()


func _ranged_will_apply() -> bool:
	if mega_sim_active:
		return not _ranged_state_now()
	var ts := _selection_ranged()
	if ts.is_empty():
		return ranged_order_mode == "melee"
	var first := bool(ts[0].volley_mode)
	for t in ts:
		if bool(t.volley_mode) != first:
			return str(Settings.gets("battle.mixed_ranged_default", "volley")).to_lower() == "volley"
	return not first


func _ranged_state_now() -> bool:
	if mega_sim_active:
		if mega_sim != null and not mega_selection.is_empty():
			for s in mega_selection:
				if bool(UnitData.get_data(mega_sim.get_unit_type_id(s)).get("ranged", false)):
					return mega_sim.is_unit_volley(s)
		return ranged_order_mode != "melee"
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
	if mega_sim_active:
		if mega_sim != null and not mega_selection.is_empty():
			mega_sim.set_volley(mega_selection, v)
		else:
			ranged_order_mode = "range" if v else "melee"
		hud.update_ranged_toggle()
		_pane_dirty = true
		return
	var ts := _selection_ranged()
	for t in ts:
		t.volley_mode = v
	if ts.is_empty():
		ranged_order_mode = "range" if v else "melee"
	hud.update_ranged_toggle()


func _snipe_will_apply() -> bool:
	if mega_sim_active:
		return not _snipe_state_now()
	var ts := _selection_ranged()
	if ts.is_empty():
		return not default_snipe
	var first := bool(ts[0].snipe_mode)
	for t in ts:
		if bool(t.snipe_mode) != first:
			return str(Settings.gets("battle.mixed_snipe_default", "snipe")).to_lower() == "snipe"
	return not first


func _snipe_state_now() -> bool:
	if mega_sim_active:
		if mega_sim != null and not mega_selection.is_empty():
			for s in mega_selection:
				if bool(UnitData.get_data(mega_sim.get_unit_type_id(s)).get("ranged", false)):
					return mega_sim.is_unit_snipe(s)
		return default_snipe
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
	if mega_sim_active:
		if mega_sim != null and not mega_selection.is_empty():
			mega_sim.set_snipe(mega_selection, v)
		else:
			default_snipe = v
		hud.update_snipe_toggle()
		_pane_dirty = true
		return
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
	if _suppress_pane_click or not _selectable(u):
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
	hud.refresh_abilities()
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()


func _on_squad_row(sid: int) -> void:
	if _suppress_pane_click:
		return
	if mega_sim_active:
		_mega_on_squad_row(sid)
		return
	var members := _squad_alive(sid)
	if members.is_empty():
		return
	var ctrl := _ctrl_held_at_press or Input.is_key_pressed(KEY_CTRL)
	if not ctrl:
		_clear_selection()
		for m in members:
			if _selectable(m) and not selection.has(m):
				m.set_selected(true)
				selection.append(m)
	else:
		# Ctrl+click toggles the whole squad: if all selectable members are
		# already selected, deselect the squad; otherwise add all members.
		var selectable_members: Array = []
		var all_selected := true
		for m in members:
			if _selectable(m):
				selectable_members.append(m)
				if not selection.has(m):
					all_selected = false
		if all_selected and not selectable_members.is_empty():
			for m in selectable_members:
				selection.erase(m)
				m.set_selected(false)
		else:
			for m in selectable_members:
				if not selection.has(m):
					m.set_selected(true)
					selection.append(m)
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()
	_pane_dirty = true
	if unit_renderer != null:
		unit_renderer.mark_dirty()
	_refresh_pane()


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
		_open_squad_context_menu(int(row.get_meta("squad_id")), mb.global_position)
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


func _open_squad_context_menu(sid: int, pos: Vector2) -> void:
	var menu := _new_popup("SquadRowMenu")
	menu.add_item(Loc.t("unit_menu_squad_manager"), UNIT_MENU_OPEN_SQUAD_MGR_ID)
	menu.add_item(Loc.t("unit_menu_stats"), UNIT_MENU_UNIT_STATS_ID)
	menu.add_separator()
	menu.add_item(Loc.t("unit_menu_close"), POPUP_CLOSE_ID)
	menu.id_pressed.connect(func(idx): _on_squad_context_item(sid, idx))
	_popup_reposition = Rect2i(Vector2i(pos), Vector2i(240, 150))
	menu.popup(_popup_reposition)


func _on_squad_context_item(sid: int, idx: int) -> void:
	_close_popup()
	if idx == UNIT_MENU_OPEN_SQUAD_MGR_ID:
		_open_squad_manager()
	elif idx == UNIT_MENU_UNIT_STATS_ID:
		var members := _squad_alive(sid)
		if not members.is_empty():
			_open_unit_stats(members[0])


func _open_unit_squad_menu(u, pos: Vector2) -> void:
	var menu := _new_popup("UnitMenu")
	menu.add_item(Loc.t("unit_menu_squad_manager"), UNIT_MENU_OPEN_SQUAD_MGR_ID)
	menu.add_item(Loc.t("unit_menu_stats"), UNIT_MENU_UNIT_STATS_ID)
	if not bool(u.routed):
		menu.add_separator()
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
	else:
		menu.add_separator()
	menu.add_item(Loc.t("unit_menu_close"), POPUP_CLOSE_ID)
	menu.id_pressed.connect(func(idx): _on_unit_menu_item(u, idx))
	_popup_reposition = Rect2i(Vector2i(pos), Vector2i(280, 400))
	menu.popup(_popup_reposition)


func _on_unit_menu_item(u, idx: int) -> void:
	if idx == POPUP_CLOSE_ID:
		_close_popup()
		return
	if idx == UNIT_MENU_OPEN_SQUAD_MGR_ID:
		_close_popup()
		_open_squad_manager()
		return
	if idx == UNIT_MENU_UNIT_STATS_ID:
		_close_popup()
		_open_unit_stats(u)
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
	# Offset by the 3 leading items (Squad Manager, Unit Stats, separator).
	var list_idx := idx - 3
	if list_idx < 0 or list_idx >= _popup_units.size():
		return
	var entry := int(_popup_units[list_idx])
	if entry == -1:
		_squad_unassign(u)
		_show_status(Loc.t("status_removed_generic"))
	else:
		_squad_assign(entry, u)
		_show_status(Loc.t("status_joined", [entry]))
	_close_popup()
	_refresh_pane()


func _open_unit_stats(u) -> void:
	if u == null or not is_instance_valid(u):
		return
	_close_squad_manager()
	if _stats_panel != null and is_instance_valid(_stats_panel):
		_stats_panel.inspect(u)
		return
	var sp = UnitStatsPanelScript.new()
	sp.name = "UnitStatsPanel"
	sp.mgr = self
	sp.unit = u
	hud.ui_layer.add_child(sp)
	_stats_panel = sp
	sp.closed.connect(func(): _stats_panel = null)


func _close_unit_stats() -> void:
	if _stats_panel != null and is_instance_valid(_stats_panel):
		_stats_panel.queue_free()
	_stats_panel = null


func _open_squad_manager() -> void:
	_close_unit_stats()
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
	if mega_sim_active:
		_mega_issue_orders_to(point)
		return
	if selection.is_empty():
		return
	if battle_phase == BattlePhase.DEPLOYMENT:
		point = clamp_to_deployment_zone(point)
		_deploy_snap_units(_order_targets(point))
		return
	point = _clamp_map_point(point)
	var target = _enemy_near(point, 3.0)
	if target != null:
		for u in selection:
			if _selectable(u):
				u.command_attack(target, bool(u.volley_mode))
		for u in selection:
			if _alive(u) and int(u.squad_id) >= 0:
				squad_shapes.erase(int(u.squad_id))
		return
	var targets := _order_targets(point)
	for u in selection:
		if not _selectable(u):
			continue
		var id: int = u.get_instance_id()
		if targets.has(id):
			u.command_move(point, targets[id] - point)


func _retreat_selected() -> void:
	if battle_phase == BattlePhase.DEPLOYMENT or battle_over:
		return
	if mega_sim_active:
		_mega_retreat_selected()
		return
	var n := 0
	for u in selection:
		if _selectable(u):
			var exit_x := -GameWorld.map_half - 2.0 if int(u.team) == 0 else GameWorld.map_half + 2.0
			var exit_z := clampf(u.global_position.z, -GameWorld.map_half + 4.0, GameWorld.map_half - 4.0)
			u.command_retreat(Vector3(exit_x, 0.0, exit_z))
			n += 1
	_show_status(Loc.t("status_retreat_ordered", [n]) if n > 0 else Loc.t("status_nothing_selected"))


func _halt_selected() -> void:
	if mega_sim_active:
		_mega_halt_selected()
		return
	var n := 0
	for u in selection:
		if _selectable(u):
			u.command_halt()
			n += 1
	_show_status(Loc.t("status_halted", [n]) if n > 0 else Loc.t("status_halt_none"))


func _free_roam_selected() -> void:
	if battle_phase == BattlePhase.DEPLOYMENT or battle_over:
		return
	if mega_sim_active:
		_mega_free_roam_selected()
		return
	var n := 0
	for u in selection:
		if _selectable(u):
			u.command_free_roam()
			n += 1
	_show_status(Loc.t("status_free_roam", [n]) if n > 0 else Loc.t("status_free_roam_none"))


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
	if mega_sim_active:
		_mega_issue_line_order(a, b)
		return
	var out: Array = []
	if battle_phase == BattlePhase.DEPLOYMENT:
		var ca := clamp_to_deployment_zone(a)
		var cb := clamp_to_deployment_zone(b)
		_line_place_entries(ca, cb, true, out)
		for u in selection:
			if _selectable(u):
				u.global_position = clamp_to_deployment_zone(u.target_pos)
				u.command_halt()
		_rebuild_grid()
		if unit_renderer != null:
			unit_renderer.mark_dirty()
			unit_renderer.sync(_all_units, get_viewport().get_camera_3d(), false, false, 0.0)
		_show_status(Loc.t("status_line_up", [out.size()]))
		return
	_line_place_entries(a, b, true, out)
	_show_status(Loc.t("status_line_up", [out.size()]))


func _open_formation_popup() -> void:
	if (mega_selection.is_empty() if mega_sim_active else selection.is_empty()):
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
	if mega_sim_active:
		_mega_apply_formation(kind)
		return
	var n := FormationLayout.apply_formation(selection, squad_shapes, kind,
			get_viewport().get_camera_3d(), formation_spacing, GameWorld.map_half)
	if battle_phase == BattlePhase.DEPLOYMENT:
		for u in selection:
			if _selectable(u):
				u.global_position = clamp_to_deployment_zone(u.target_pos)
				u.command_halt()
		_rebuild_grid()
		if unit_renderer != null:
			unit_renderer.mark_dirty()
			unit_renderer.sync(_all_units, get_viewport().get_camera_3d(), false, false, 0.0)
	if n > 0:
		_show_status(Loc.t("status_formation", [kind.capitalize(), n]))


func _update_order_preview() -> void:
	hud.clear_order_preview()
	if mega_sim_active:
		_mega_update_order_preview()
		return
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
	var sim_scale := get_sim_scale()
	var sim_delta := delta * sim_scale
	var sim_active := not battle_over and sim_delta > 0.0

	if mega_sim_active:
		_mega_process(delta, sim_delta, sim_active)
		return

	# Only run O(N) array compaction & squad pruning when units were spawned/killed/escaped,
	# or in small battles (<250 units) where external test code may free nodes directly.
	var large_n := _all_units.size() >= BATCH_UNIT_THRESHOLD
	if _roster_dirty or not large_n:
		_roster_dirty = false
		player_units = player_units.filter(func(u): return is_instance_valid(u) and not u.dead)
		enemy_units = enemy_units.filter(func(u): return is_instance_valid(u) and not u.dead)
		var prev_sel_count := selection.size()
		selection = selection.filter(func(u): return is_instance_valid(u) and not u.dead and not u.routed)
		if _rmb_dragging and selection.size() != prev_sel_count:
			_update_order_preview()
		_all_units = _all_units.filter(func(u): return is_instance_valid(u))
		if sim_active:
			sim.prune()
			_prune_squads()

	# Large-battle mode (>= 250 units): toggle per-unit _process() ONLY on
	# mode transitions (not looping 2,000 units every frame!).
	var use_batch := _all_units.size() >= BATCH_UNIT_THRESHOLD
	if use_batch != _batch_mode_active:
		_batch_mode_active = use_batch
		if use_batch:
			sim.verlet.configure(5.5, 4.0)
			sim.grid_rebuild_interval = maxf(sim.grid_rebuild_interval, 0.35)
		for u in _all_units:
			if u != null and is_instance_valid(u):
				u.batch_managed = use_batch
				u.set_process(not use_batch)

	if sim_active:
		_maintain_sim(delta)
		if use_batch:
			_step_batched_units(sim_delta)
		_tick_nightfall(sim_delta)
		morale_sys.tick(self, sim_delta)
		duel_mgr.tick(self, sim_delta)
		_emit_mod_hook("battle_tick", {"delta": delta, "sim_delta": sim_delta, "mgr": self})
		_perf_log_timer -= delta
		if _perf_log_timer <= 0.0:
			_perf_log_timer = 10.0
			var gl_p := get_node_or_null("/root/GameLogger")
			if gl_p != null:
				gl_p.perf("BattleTick", {
					"units": _all_units.size(),
					"p_alive": player_units.size(),
					"e_alive": enemy_units.size(),
					"duels": duel_mgr.active_duels.size(),
				})
	elif sim.sim_grid == null and not _all_units.is_empty():
		_rebuild_grid()

	hud.tick_toast(delta)

	if _autoshot_enabled and _shot_count < MAX_AUTOSHOOTS:
		_shot_timer += delta
		if _shot_timer >= AUTOSHOT_INTERVAL:
			_shot_timer = 0.0
			_capture_screenshot("auto")

	if _markers != null:
		_markers.refresh(selection)
	if unit_renderer != null:
		_render_frame_skip = (_render_frame_skip + 1) % 3
		if not use_batch or not sim_active or _render_frame_skip == 0:
			unit_renderer.sync(_all_units, get_viewport().get_camera_3d(), false, sim_active, delta,
					sim.sim_grid, duel_mgr.active_duels)

	_pane_refresh -= delta
	if _pane_refresh <= 0.0:
		_pane_refresh = _pane_refresh_interval * (2.5 if use_batch else 1.0)
		if not _pane_box_dragging and (sim_active or _pane_dirty):
			_refresh_pane()

	if battle_over:
		return
	_check_victory()


# Time-sliced unit stepping for large battles (250–5,000+ units): tracks delta
# per slice (O(1)) and steps ONLY the active slice `range(cur_slice, n, slices)`
# each frame so 2,000+ units stay smooth and responsive.
func _step_batched_units(sim_delta: float) -> void:
	var n := _all_units.size()
	if n == 0:
		return
	var slices := clampi(n / 200, 2, 10)
	if _slice_accum_dt.size() != slices:
		_slice_accum_dt.resize(slices)
		_slice_accum_dt.fill(0.0)
	for s in slices:
		_slice_accum_dt[s] += sim_delta
	var cur_slice := _batch_slice_cursor % slices
	_batch_slice_cursor += 1
	var step_dt: float = _slice_accum_dt[cur_slice]
	_slice_accum_dt[cur_slice] = 0.0
	var i := cur_slice
	while i < n:
		var u = _all_units[i]
		if u != null and is_instance_valid(u) and not u.dead:
			u.step_sim(step_dt, step_dt)
		i += slices


func _count_living_buildings() -> int:
	if mega_sim_active and mega_sim != null:
		return mega_sim.alive_buildings
	var n := 0
	for b in _building_refs:
		if b != null and is_instance_valid(b) and not b.dead:
			n += 1
	return n


func _tick_nightfall(sim_delta: float) -> void:
	battle_elapsed_sim += sim_delta
	hud.refresh_time_ui(battle_elapsed_sim, nightfall_limit_sec)
	if nightfall_limit_sec <= 0.0:
		return
	var t := clampf(battle_elapsed_sim / nightfall_limit_sec, 0.0, 1.0)
	if _sun_light != null and is_instance_valid(_sun_light):
		# Lower sun pitch from midday toward dusk horizon and warm/dim the light.
		var pitch := lerpf(-85.0, -12.0, t)
		_sun_light.rotation_degrees = Vector3(pitch, _sun_base_rot.y + t * 25.0, _sun_base_rot.z)
		var dusk_col := Color(1.0, 0.62, 0.38)
		var night_col := Color(0.28, 0.34, 0.55)
		_sun_light.light_color = _sun_base_color.lerp(dusk_col, minf(t * 1.4, 1.0)).lerp(night_col, maxf((t - 0.7) / 0.3, 0.0))
		_sun_light.light_energy = lerpf(_sun_base_energy, _sun_base_energy * 0.25, t * t)
	if battle_elapsed_sim >= nightfall_limit_sec:
		var p_left := _count_fighters(player_units)
		var e_left := _count_fighters(enemy_units)
		if p_left > e_left:
			_end_battle(Loc.t("status_nightfall_victory"))
		elif e_left > p_left:
			_end_battle(Loc.t("status_nightfall_defeat"))
		else:
			_end_battle(Loc.t("status_nightfall_draw"))


func claim_victory() -> void:
	if battle_over:
		return
	if battle_phase == BattlePhase.VICTORY_PENDING or _count_fighters(enemy_units) == 0:
		_end_battle(Loc.t("status_victory"))


func concede_battle() -> void:
	if battle_over:
		return
	_end_battle(Loc.t("status_conceded"))


func _check_victory() -> void:
	if battle_phase == BattlePhase.DEPLOYMENT or battle_over:
		return
	# Allow mods or maps to plug in a custom victory rule via ModLoader.
	var ml := get_node_or_null("/root/ModLoader")
	if ml != null and ml.has_method("evaluate_victory_rule"):
		var custom_res: Variant = ml.evaluate_victory_rule(self)
		if custom_res is String and not (custom_res as String).is_empty():
			_end_battle(str(custom_res))
			return
		if custom_res is bool and custom_res == false:
			return # custom rule explicitly reports battle still ongoing
	# Default victory rule:
	#   * All player fighters gone -> Defeat immediately.
	#   * All enemy fighters gone AND all buildings destroyed -> forced Victory.
	#   * All enemy fighters gone BUT buildings still stand -> VICTORY_PENDING
	#     (player can click Claim Victory or finish destroying buildings).
	var fighters_left := _count_fighters(enemy_units)
	var players_left := _count_fighters(player_units)
	if players_left == 0:
		_end_battle(Loc.t("status_defeat"))
	elif fighters_left == 0:
		if _count_living_buildings() > 0:
			if battle_phase != BattlePhase.VICTORY_PENDING:
				battle_phase = BattlePhase.VICTORY_PENDING
				hud.refresh_phase_ui(battle_phase)
				_show_status(Loc.t("status_victory_pending"))
		else:
			_end_battle(Loc.t("status_victory"))


func _physics_process(_delta: float) -> void:
	if battle_over:
		return
	var tag := ""
	if battle_phase == BattlePhase.DEPLOYMENT:
		tag = "   [DEPLOYMENT]"
	elif battle_paused:
		tag = Loc.t("status_paused_tag")
	var p_cnt := mega_sim.alive_team0 if (mega_sim_active and mega_sim != null) else player_units.size()
	hud.status_label.text = Loc.t("status_army_counts", [
		p_cnt, _count_fighters(enemy_units), tag])


func _count_fighters(list) -> int:
	if mega_sim_active and mega_sim != null:
		if list == player_units:
			return mega_sim.alive_team0
		if list == enemy_units:
			return mega_sim.alive_team1
	if _batch_mode_active:
		if list == player_units:
			return player_units.size()
		if list == enemy_units:
			return maxi(enemy_units.size() - _count_living_buildings(), 0)
	var n := 0
	for u in list:
		if u != null and is_instance_valid(u) and not u.dead and not u.is_building:
			n += 1
	return n


func _end_battle(message: String) -> void:
	battle_over = true
	battle_phase = BattlePhase.ENDED
	hud.refresh_phase_ui(battle_phase)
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
			_count_fighters(enemy_units), int(_initial_fighters.get(1, 0)),
			int(escaped_survivors.get(0, 0)), int(escaped_survivors.get(1, 0)))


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
	sim.rebuild_grid(_all_units, true)


func _on_terrain_changed() -> void:
	sim.build_road_graph(GameWorld)


func find_nav_path(from_pos: Vector3, to_pos: Vector3) -> PackedVector3Array:
	return sim.find_nav_path(from_pos, to_pos)


func get_active_duel_obstacles(u) -> Array:
	return duel_mgr.obstacles_for(u)


func rvo2_compute_velocity(u, pref_vel: Vector2, max_speed: float,
		goal_dist: float = 999.0, exclude_sim_id: int = -1) -> Vector2:
	var extra_obs: Array = get_active_duel_obstacles(u)
	return sim.rvo2_velocity(u, pref_vel, max_speed, goal_dist, exclude_sim_id, extra_obs)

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


# ---------------------------------------------------------------------------
# Node-less GPU-Resident Mega-Army Simulation Integration (Phase 22)
# ---------------------------------------------------------------------------

func _spawn_mega_armies(ordered: Array, menu_comps: Array, team_totals: Dictionary) -> void:
	mega_sim_active = true
	mega_sim = MegaArmySim.new()
	mega_sim.init_backend(GameWorld, Settings.gets("sim.combat_backend", "auto"))
	var total_n := int(team_totals[0]) + int(team_totals[1]) + GameWorld.buildings.size()
	mega_sim.begin_spawn(total_n)
	mega_squads.clear()
	mega_groups.clear()
	mega_selection = PackedInt32Array()
	_mega_selected_set.clear()
	_mega_proxies.clear()
	squads.clear()
	squad_teams.clear()

	var def_volley := ranged_order_mode != "melee"
	var z_span := maxf((GameWorld.map_half - 6.0) * 2.0, 24.0)
	var x_depth := maxf(GameWorld.map_half * 0.68, 24.0)
	var team_cursor := {0: 0, 1: 0}

	for team in [0, 1]:
		var tm_total := maxi(int(team_totals[team]), 1)
		var avail_area := z_span * x_depth
		var spacing := clampf(minf(column_gap * 0.85, sqrt(avail_area / float(tm_total)) * 0.84), 1.85, 3.2)
		var rows_z := maxi(int(floorf(z_span / spacing)), 8)
		var x_dir := -1.0 if team == 0 else 1.0
		var x_front := -GameWorld.map_half * 0.28 if team == 0 else GameWorld.map_half * 0.28

		for type_id_v in ordered:
			var type_id := str(type_id_v)
			var cnt := 0
			for entry in menu_comps[team]:
				if str(entry.get("type", "")) == type_id:
					cnt = maxi(int(entry.get("count", 0)), 0)
			if cnt <= 0:
				continue
			var sid: int
			if team == 0:
				_squad_counter += 1
				sid = _squad_counter
			else:
				_enemy_squad_counter += 1
				sid = _enemy_squad_counter
			squad_teams[sid] = team
			var d: Dictionary = UnitData.get_data(type_id)
			var v_flag := bool(d.get("default_volley", def_volley))
			var s_flag := bool(d.get("default_snipe", default_snipe))
			var positions := PackedVector3Array()
			positions.resize(cnt)
			var has_h := GameWorld.has_method("height_at")
			var bound := GameWorld.map_half - 4.0
			for i in cnt:
				var idx_t: int = int(team_cursor[team])
				team_cursor[team] = idx_t + 1
				var col_z: int = idx_t % rows_z
				var rank_x: int = idx_t / rows_z
				var px := clampf(x_front + float(rank_x) * spacing * x_dir, -bound, bound)
				var pz := clampf(-z_span * 0.5 + float(col_z) * spacing, -bound, bound)
				var py := float(GameWorld.height_at(px, pz)) if has_h else 0.0
				positions[i] = Vector3(px, py, pz)
			var added_slots := mega_sim.add_unit_block(type_id, team, positions, sid, v_flag, s_flag)
			mega_squads[sid] = added_slots
			appearance_store.init_unit_block(added_slots, type_id, team)

	# Spawn optional named historical / custom commanders in Mega-Sim mode.
	var setup_m := get_node_or_null("/root/GameSetup")
	if setup_m != null and "team_commanders" in setup_m:
		var CharReg := preload("res://scripts/character/character_registry.gd")
		for tm in [0, 1]:
			var cpid := int(setup_m.team_commanders.get(tm, -1))
			if cpid < 0:
				continue
			var preset := CharReg.get_by_id(cpid)
			if preset.is_empty():
				continue
			var ctype := str(preset.get("unit_type", "sword"))
			var cx := -GameWorld.map_half * 0.22 if tm == 0 else GameWorld.map_half * 0.22
			var cy := float(GameWorld.height_at(cx, 0.0)) if GameWorld.has_method("height_at") else 0.0
			var cslot := mega_sim.add_unit(ctype, tm, Vector3(cx, cy, 0.0), -1, false, null, def_volley, default_snipe)
			appearance_store.init_unit(cslot, ctype, tm, -1, cpid)
			mega_sim.set_unit_armor(cslot, appearance_store.get_armor_rating(cslot))

	# Spawn static destructible Building nodes and register them in MegaArmySim.
	_spawn_buildings()
	for b in _building_refs:
		if b != null and is_instance_valid(b):
			mega_sim.add_unit("building", 2, b.global_position, -1, true, b)

	mega_sim.finalize_spawn()
	if unit_renderer != null:
		unit_renderer.setup_mega_sim(mega_sim, GameWorld.map_half)

	_battle_start_msec = Time.get_ticks_msec()
	_initial_fighters[0] = mega_sim.initial_fighters_0
	_initial_fighters[1] = mega_sim.initial_fighters_1
	_spawn_layout_clean = true
	_pane_dirty = true
	_emit_mod_hook("unit_spawn_batch", {
		"mgr": self,
		"mega_sim": mega_sim,
		"count": mega_sim.count,
		"team0": mega_sim.initial_fighters_0,
		"team1": mega_sim.initial_fighters_1,
	})


func _mega_process(delta: float, sim_delta: float, sim_active: bool) -> void:
	if mega_sim == null:
		return
	var cam := get_viewport().get_camera_3d()
	if cam != null and mega_sim.has_method("set_camera_query"):
		var qr := 55.0
		if unit_renderer != null and unit_renderer.hero_rig_pool != null:
			qr = float(unit_renderer.hero_rig_pool.lod1_dist) + float(unit_renderer.hero_rig_pool.lod1_hysteresis) + 12.0
		mega_sim.set_camera_query(cam.global_position, qr)
	var need_step := sim_active or mega_sim._orders_dirty
	# For massive 4,000+ unit battles, pace the GPU compute + D3D12 sync pass to
	# ~30 Hz (accumulating exact sim_delta!) so camera orbit/zoom and rendering
	# stay silky-smooth at 60+ FPS without halving visual smoothness.
	if need_step and sim_active and not mega_sim._orders_dirty and mega_sim.count >= 4000:
		_mega_sim_accum += delta
		_mega_sim_dt_accum += sim_delta
		if _mega_sim_accum < 0.032:
			if unit_renderer != null and cam != null:
				unit_renderer.update_mega_camera_cull(cam)
			need_step = false
		else:
			sim_delta = _mega_sim_dt_accum
			_mega_sim_accum = 0.0
			_mega_sim_dt_accum = 0.0
	elif need_step:
		_mega_sim_accum = 0.0
		_mega_sim_dt_accum = 0.0
	if need_step:
		var step_res := mega_sim.step(sim_delta if sim_active else 0.0, sim_active, separation_push)
		if sim_active:
			duel_mgr.tick_mega(self, mega_sim, sim_delta)
		if unit_renderer != null:
			unit_renderer.sync_mega_sim(mega_sim, cam, delta, duel_mgr.active_duels)
		escaped_survivors[0] = mega_sim.escaped_team0
		escaped_survivors[1] = mega_sim.escaped_team1
		var d0 := int(step_res.get("deaths_0", 0))
		var d1 := int(step_res.get("deaths_1", 0))
		if d0 > 0 or d1 > 0:
			_emit_mod_hook("unit_death_batch", {
				"mgr": self, "mega_sim": mega_sim, "deaths_0": d0, "deaths_1": d1
			})
	elif unit_renderer != null and cam != null:
		unit_renderer.update_mega_camera_cull(cam)

	if sim_active:
		_tick_nightfall(sim_delta)
		_emit_mod_hook("battle_tick", {"delta": delta, "sim_delta": sim_delta, "mgr": self})
		_perf_log_timer -= delta
		if _perf_log_timer <= 0.0:
			_perf_log_timer = 10.0
			var gl_p := get_node_or_null("/root/GameLogger")
			if gl_p != null:
				gl_p.perf("MegaBattleTick", {
					"units": mega_sim.count,
					"p_alive": mega_sim.alive_team0,
					"e_alive": mega_sim.alive_team1,
					"sim_ms": snappedf(mega_sim.last_step_ms, 0.01),
					"backend": mega_sim.active_backend,
				})

	hud.tick_toast(delta)
	_pane_refresh -= delta
	if _pane_refresh <= 0.0:
		_pane_refresh = maxf(_pane_refresh_interval * 2.0, 0.45)
		if not _pane_box_dragging and (sim_active or _pane_dirty):
			_refresh_pane()

	if not battle_over:
		_check_victory()


func _mega_set_selection(slots: PackedInt32Array) -> void:
	mega_selection = slots
	_mega_selected_set.clear()
	for s in slots:
		_mega_selected_set[s] = true
	if mega_sim != null:
		mega_sim.set_selection_slots(slots)
		if unit_renderer != null and unit_renderer.has_method("set_mega_rings_visible"):
			unit_renderer.set_mega_rings_visible(not slots.is_empty())
		if battle_phase == BattlePhase.DEPLOYMENT or battle_paused:
			mega_sim.step(0.0, false, separation_push)
			if unit_renderer != null:
				unit_renderer.sync_mega_sim(mega_sim)
	hud.update_ranged_toggle()
	hud.update_snipe_toggle()
	hud.refresh_abilities()
	_pane_dirty = true


func _mega_clear_selection() -> void:
	_mega_set_selection(PackedInt32Array())


func _mega_select_all() -> void:
	if mega_sim == null:
		return
	var out: Array[int] = []
	for i in mega_sim.count:
		if mega_sim.team[i] == 0 and mega_sim.is_bldg[i] == 0 \
				and not mega_sim.is_unit_dead(i) and not mega_sim.is_unit_routed(i):
			out.append(i)
	_mega_set_selection(PackedInt32Array(out))


func _mega_click_select(screen_pos: Vector2) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null or mega_sim == null:
		return
	var best := -1
	var best_d := click_pick_radius_px
	var rf := mega_sim.get_render_floats()
	var cam_pos := cam.global_position
	var cam_z := cam.global_basis.z
	for i in mega_sim.count:
		if mega_sim.team[i] != 0 or mega_sim.is_bldg[i] != 0:
			continue
		var o := i * 8
		var vf := int(roundf(rf[o + 5]))
		if (vf & (MegaArmySim.VIS_DEAD | MegaArmySim.VIS_ROUTED)) != 0:
			continue
		var wp := Vector3(rf[o], rf[o + 1] + 1.0, rf[o + 2])
		if (wp - cam_pos).dot(cam_z) > 0.0:
			continue
		var d := screen_pos.distance_to(cam.unproject_position(wp))
		if d < best_d:
			best_d = d
			best = i
	if best < 0:
		_mega_clear_selection()
		return
	var sid := mega_sim.squad_id[best]
	if sid >= 0 and mega_squads.has(sid):
		var out: Array[int] = []
		for s in (mega_squads[sid] as PackedInt32Array):
			if not mega_sim.is_unit_dead(s) and not mega_sim.is_unit_routed(s):
				out.append(s)
		_mega_set_selection(PackedInt32Array(out))
	else:
		_mega_set_selection(PackedInt32Array([best]))


func _mega_box_select() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null or mega_sim == null:
		return
	var rect := Rect2(
		Vector2(minf(_drag_start.x, _drag_end.x), minf(_drag_start.y, _drag_end.y)),
		(_drag_end - _drag_start).abs()
	)
	var out: Array[int] = []
	var rf := mega_sim.get_render_floats()
	var cam_pos := cam.global_position
	var cam_z := cam.global_basis.z
	for i in mega_sim.count:
		if mega_sim.team[i] != 0 or mega_sim.is_bldg[i] != 0:
			continue
		var o := i * 8
		var vf := int(roundf(rf[o + 5]))
		if (vf & (MegaArmySim.VIS_DEAD | MegaArmySim.VIS_ROUTED)) != 0:
			continue
		var wp := Vector3(rf[o], rf[o + 1] + 1.0, rf[o + 2])
		if (wp - cam_pos).dot(cam_z) > 0.0:
			continue
		if rect.has_point(cam.unproject_position(wp)):
			out.append(i)
	_mega_set_selection(PackedInt32Array(out))


func _mega_assign_group(n: int) -> void:
	if mega_selection.is_empty():
		_show_status(Loc.t("status_nothing_selected"))
		return
	mega_groups[n] = mega_selection.duplicate()
	_show_status(Loc.t("status_grouped", [mega_selection.size(), n]))


func _mega_select_group(n: int) -> void:
	if not mega_groups.has(n) or mega_sim == null:
		_mega_clear_selection()
		return
	var out: Array[int] = []
	for s in (mega_groups[n] as PackedInt32Array):
		if not mega_sim.is_unit_dead(s) and not mega_sim.is_unit_routed(s):
			out.append(s)
	_mega_set_selection(PackedInt32Array(out))


func _mega_proxy_for(slot: int):
	if _mega_proxies.has(slot):
		return _mega_proxies[slot]
	var p := MegaUnitProxy.new(mega_sim, slot)
	if appearance_store.has_unit(slot) and appearance_store.preset_id[slot] >= 0:
		var cname := Loc.t(appearance_store.get_display_name(slot, ""))
		if not cname.is_empty():
			p.custom_display_name = cname
	_mega_proxies[slot] = p
	return p


func _mega_squad_proxies(sid: int, max_count: int = 120) -> Array:
	var out: Array = []
	if mega_sim == null or not mega_squads.has(sid):
		return out
	for s in (mega_squads[sid] as PackedInt32Array):
		if not mega_sim.is_unit_dead(s) and not mega_sim.is_unit_routed(s):
			out.append(_mega_proxy_for(s))
			if out.size() >= max_count:
				break
	return out


func _mega_pane_sections() -> Array:
	var sections: Array = []
	if mega_sim == null:
		return sections
	var rf := mega_sim.get_render_floats()
	var sids := mega_squads.keys()
	sids.sort()
	var sel_secs: Array = []
	var unsel_secs: Array = []
	for sid_v in sids:
		var sid := int(sid_v)
		if int(squad_teams.get(sid, 0)) != 0:
			continue
		var slots: PackedInt32Array = mega_squads[sid]
		var alive_n := 0
		var hp_sum := 0.0
		var any_sel := false
		var first_slot := -1
		for s in slots:
			var o := s * 8
			var vf := int(roundf(rf[o + 5]))
			if (vf & (MegaArmySim.VIS_DEAD | MegaArmySim.VIS_ROUTED)) != 0:
				continue
			alive_n += 1
			hp_sum += rf[o + 6]
			if first_slot < 0:
				first_slot = s
			if _mega_selected_set.has(s):
				any_sel = true
		if alive_n == 0:
			continue
		var tid := mega_sim.get_unit_type_id(first_slot)
		var is_rng := bool(UnitData.get_data(tid).get("ranged", false))
		var sec := {
			"header": Loc.t("pane_squad_header", [sid, ""]),
			"squad": sid,
			"units": [],
			"mega_summary": {
				"count": alive_n,
				"avg_hp": int(roundf(hp_sum / float(alive_n) * 100.0)),
				"type_id": tid,
				"selected": any_sel,
				"any_ranged": is_rng,
				"volley": mega_sim.is_unit_volley(first_slot),
				"snipe": mega_sim.is_unit_snipe(first_slot),
			},
		}
		if any_sel:
			sel_secs.append(sec)
		else:
			unsel_secs.append(sec)
	sections.append_array(sel_secs)
	sections.append_array(unsel_secs)
	return sections


func _mega_on_squad_row(sid: int) -> void:
	if mega_sim == null or not mega_squads.has(sid):
		return
	var ctrl := _ctrl_held_at_press or Input.is_key_pressed(KEY_CTRL)
	var live_slots: Array[int] = []
	var all_sel := true
	for s in (mega_squads[sid] as PackedInt32Array):
		if not mega_sim.is_unit_dead(s) and not mega_sim.is_unit_routed(s):
			live_slots.append(s)
			if not _mega_selected_set.has(s):
				all_sel = false
	if not ctrl:
		_mega_set_selection(PackedInt32Array(live_slots))
	else:
		var next_set := _mega_selected_set.duplicate()
		if all_sel and not live_slots.is_empty():
			for s in live_slots:
				next_set.erase(s)
		else:
			for s in live_slots:
				next_set[s] = true
		var next_arr: Array[int] = []
		for k in next_set.keys():
			next_arr.append(int(k))
		_mega_set_selection(PackedInt32Array(next_arr))
	_refresh_pane()


func _mega_apply_squad_box_select(sids: Array, ctrl: bool) -> void:
	if mega_sim == null:
		return
	var hit_slots: Array[int] = []
	var all_sel := true
	for sid_v in sids:
		var sid := int(sid_v)
		if not mega_squads.has(sid):
			continue
		for s in (mega_squads[sid] as PackedInt32Array):
			if not mega_sim.is_unit_dead(s) and not mega_sim.is_unit_routed(s):
				hit_slots.append(s)
				if not _mega_selected_set.has(s):
					all_sel = false
	if not ctrl:
		_mega_set_selection(PackedInt32Array(hit_slots))
	else:
		var next_set := _mega_selected_set.duplicate()
		if all_sel and not hit_slots.is_empty():
			for s in hit_slots:
				next_set.erase(s)
		else:
			for s in hit_slots:
				next_set[s] = true
		var next_arr: Array[int] = []
		for k in next_set.keys():
			next_arr.append(int(k))
		_mega_set_selection(PackedInt32Array(next_arr))
	_refresh_pane()


func _mega_block_goals(point: Vector3, slots: PackedInt32Array, kind: String = "default") -> PackedVector3Array:
	var n := slots.size()
	var out := PackedVector3Array()
	out.resize(n)
	if n == 0:
		return out
	var sp := clampf(formation_spacing * 0.72, 2.0, 3.0)
	var cols := maxi(int(ceilf(sqrt(float(n) * 2.2))), 1)
	if kind == "line":
		cols = maxi(int(ceilf(sqrt(float(n) * 5.0))), 1)
	elif kind == "column":
		cols = maxi(int(ceilf(sqrt(float(n) * 0.35))), 1)
	elif kind == "skirmish":
		sp *= 1.55
	var rows := maxi(int(ceilf(float(n) / float(cols))), 1)
	var bound := GameWorld.map_half - 4.0
	for i in n:
		var c: int = i % cols
		var r: int = i / cols
		var ox := 0.0
		var oz := 0.0
		if kind == "circle":
			var ring := int(floorf(sqrt(float(i) / PI)))
			var ang := float(i) * 2.3999632
			var rad := sp * 0.75 * sqrt(float(i))
			ox = cos(ang) * rad
			oz = sin(ang) * rad
		elif kind == "wedge":
			var rw := int(floorf((sqrt(8.0 * float(i) + 1.0) - 1.0) * 0.5))
			var ci := i - (rw * (rw + 1)) / 2
			ox = -float(rw) * sp
			oz = (float(ci) - float(rw) * 0.5) * sp
		else:
			ox = -(float(r) - float(rows - 1) * 0.5) * sp
			oz = (float(c) - float(cols - 1) * 0.5) * sp
		var gx := clampf(point.x + ox, -bound, bound)
		var gz := clampf(point.z + oz, -bound, bound)
		var gy := float(GameWorld.height_at(gx, gz)) if GameWorld.has_method("height_at") else 0.0
		out[i] = Vector3(gx, gy, gz)
	return out


func _mega_line_goals(a: Vector3, b: Vector3, slots: PackedInt32Array) -> PackedVector3Array:
	var n := slots.size()
	var out := PackedVector3Array()
	out.resize(n)
	if n == 0:
		return out
	var span := Vector3(b.x - a.x, 0.0, b.z - a.z)
	var length := maxf(span.length(), 1.0)
	var dir := span / length
	# Behind-the-line depth vector (same convention as FormationLayout)
	var back := Vector3(-dir.z, 0.0, dir.x)
	var sp := clampf(formation_spacing * 0.72, 2.0, 3.0)
	var cols := maxi(int(floorf(length / sp)) + 1, 1)
	var bound := GameWorld.map_half - 4.0
	for i in n:
		var c: int = i % cols
		var r: int = i / cols
		var t := (float(c) / float(maxi(cols - 1, 1))) if cols > 1 else 0.5
		var base := a.lerp(b, t)
		var p := base + back * (float(r) * sp)
		var gx := clampf(p.x, -bound, bound)
		var gz := clampf(p.z, -bound, bound)
		var gy := float(GameWorld.height_at(gx, gz)) if GameWorld.has_method("height_at") else 0.0
		out[i] = Vector3(gx, gy, gz)
	return out


func _mega_issue_orders_to(point: Vector3) -> void:
	if mega_sim == null or mega_selection.is_empty():
		return
	if battle_phase == BattlePhase.DEPLOYMENT:
		var cp := clamp_to_deployment_zone(point)
		var goals := _mega_block_goals(cp, mega_selection)
		for i in goals.size():
			goals[i] = clamp_to_deployment_zone(goals[i])
		mega_sim.snap_positions(mega_selection, goals)
		mega_sim.step(0.0, false, separation_push)
		if unit_renderer != null:
			unit_renderer.sync_mega_sim(mega_sim)
		return
	point = _clamp_map_point(point)
	var foe_slot := mega_sim.find_nearest_enemy_slot(point, 5.0)
	if foe_slot >= 0:
		mega_sim.issue_attack_order(mega_selection, foe_slot)
		return
	var goals := _mega_block_goals(point, mega_selection)
	mega_sim.issue_move_orders(mega_selection, goals)


func _mega_issue_line_order(a: Vector3, b: Vector3) -> void:
	if mega_sim == null or mega_selection.is_empty():
		return
	if battle_phase == BattlePhase.DEPLOYMENT:
		var ca := clamp_to_deployment_zone(a)
		var cb := clamp_to_deployment_zone(b)
		var goals := _mega_line_goals(ca, cb, mega_selection)
		for i in goals.size():
			goals[i] = clamp_to_deployment_zone(goals[i])
		mega_sim.snap_positions(mega_selection, goals)
		mega_sim.step(0.0, false, separation_push)
		if unit_renderer != null:
			unit_renderer.sync_mega_sim(mega_sim)
		_show_status(Loc.t("status_line_up", [mega_selection.size()]))
		return
	var goals := _mega_line_goals(_clamp_map_point(a), _clamp_map_point(b), mega_selection)
	mega_sim.issue_move_orders(mega_selection, goals)
	_show_status(Loc.t("status_line_up", [mega_selection.size()]))


func _mega_apply_formation(kind: String) -> void:
	if mega_sim == null or mega_selection.is_empty():
		return
	var center := Vector3.ZERO
	var sample_n := mini(mega_selection.size(), 64)
	var stride := maxi(mega_selection.size() / sample_n, 1)
	var cnt := 0
	var k := 0
	while k < mega_selection.size():
		center += mega_sim.get_unit_pos(mega_selection[k])
		cnt += 1
		k += stride
	if cnt > 0:
		center /= float(cnt)
	var goals := _mega_block_goals(center, mega_selection, kind)
	if battle_phase == BattlePhase.DEPLOYMENT:
		for i in goals.size():
			goals[i] = clamp_to_deployment_zone(goals[i])
		mega_sim.snap_positions(mega_selection, goals)
		mega_sim.step(0.0, false, separation_push)
		if unit_renderer != null:
			unit_renderer.sync_mega_sim(mega_sim)
	else:
		mega_sim.issue_move_orders(mega_selection, goals)
	_show_status(Loc.t("status_formation", [kind.capitalize(), mega_selection.size()]))


func _mega_halt_selected() -> void:
	if mega_sim == null or mega_selection.is_empty():
		_show_status(Loc.t("status_halt_none"))
		return
	mega_sim.issue_halt(mega_selection)
	_show_status(Loc.t("status_halted", [mega_selection.size()]))


func _mega_free_roam_selected() -> void:
	if mega_sim == null or mega_selection.is_empty():
		_show_status(Loc.t("status_free_roam_none"))
		return
	mega_sim.issue_free_roam(mega_selection)
	_show_status(Loc.t("status_free_roam", [mega_selection.size()]))


func _mega_retreat_selected() -> void:
	if mega_sim == null or mega_selection.is_empty():
		_show_status(Loc.t("status_nothing_selected"))
		return
	mega_sim.issue_retreat(mega_selection)
	_show_status(Loc.t("status_retreat_ordered", [mega_selection.size()]))


func _mega_update_order_preview() -> void:
	if not _rmb_dragging or mega_selection.is_empty() or mega_sim == null:
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var point := _clamp_map_point(_ground_point_from_screen(_last_mouse_pos))
	var over_enemy := mega_sim.find_nearest_enemy_slot(point, 5.0) >= 0
	var col := Color(1.0, 0.45, 0.45, 0.9) if over_enemy else Color(0.6, 1.0, 0.7, 0.9)
	var line_min_px := Settings.getf("ui.line_drag_min_px", 48.0)
	var is_line := mega_selection.size() > 1 and _last_mouse_pos.distance_to(_drag_start) > line_min_px
	var goals := _mega_line_goals(_clamp_map_point(_line_start), point, mega_selection) \
			if is_line else _mega_block_goals(point, mega_selection)
	var arr: Array = []
	var stride := maxi(goals.size() / 160, 1)
	var i := 0
	while i < goals.size():
		arr.append(goals[i])
		i += stride
	hud.draw_order_preview(cam, col, _line_start, point, is_line, arr)


# ---------------------------------------------------------------------------
# Unified ID-Based Mod API (works identically in Mega-Sim & standard modes)
# ---------------------------------------------------------------------------

func get_unit_count() -> int:
	return mega_sim.count if (mega_sim_active and mega_sim != null) else _all_units.size()


func get_unit_hp(slot: int) -> float:
	if mega_sim_active and mega_sim != null:
		return mega_sim.get_unit_hp(slot)
	var u = sim.unit_by_sim_index(slot)
	return float(u.hp) if u != null else 0.0


func set_unit_hp(slot: int, value: float) -> void:
	if mega_sim_active and mega_sim != null:
		mega_sim.set_unit_hp(slot, value)
		return
	var u = sim.unit_by_sim_index(slot)
	if u != null and not u.dead:
		u.hp = clampf(value, 0.0, float(u.max_hp))


func get_unit_pos(slot: int) -> Vector3:
	if mega_sim_active and mega_sim != null:
		return mega_sim.get_unit_pos(slot)
	var u = sim.unit_by_sim_index(slot)
	return u.global_position if u != null else Vector3.ZERO


func get_unit_morale(slot: int) -> float:
	if mega_sim_active and mega_sim != null:
		return mega_sim.get_unit_morale(slot)
	var u = sim.unit_by_sim_index(slot)
	return float(u.morale) if u != null else 0.0


func get_unit_team(slot: int) -> int:
	if mega_sim_active and mega_sim != null:
		return mega_sim.get_unit_team(slot)
	var u = sim.unit_by_sim_index(slot)
	return int(u.team) if u != null else -1


# Live Scavenging Hook (Milestone 1+): mutates ONLY the unit's sidecar
# `outfit_slots` byte, recalculates derived `armor_rating` in hot combat,
# routes LOD 2 modular buckets on the next frame, and invalidates any cached
# LOD 0/1 hero rig without altering the soldier's immutable `dna_seed`.
func equip_scavenged_item(unit_id: int, slot: Variant, outfit_id: String) -> Dictionary:
	var res := appearance_store.equip_scavenged_item(unit_id, slot, outfit_id)
	if not bool(res.get("ok", false)):
		return res
	var armor_delta := float(res.get("armor_delta", 0.0))
	var armor_rating := float(res.get("armor_rating", 0.0))
	if mega_sim_active and mega_sim != null:
		mega_sim.set_unit_armor(unit_id, armor_rating)
	else:
		var u = sim.unit_by_sim_index(unit_id)
		if u != null and not u.dead:
			u.armor_bonus_from_gear = armor_delta
	if unit_renderer != null:
		if unit_renderer.has_method("on_unit_scavenged"):
			unit_renderer.on_unit_scavenged(unit_id, int(res["slot_index"]),
					str(res["old_outfit_id"]), str(res["new_outfit_id"]))
		unit_renderer.mark_dirty()
	_emit_mod_hook("item_scavenged", {
		"unit_id": unit_id,
		"slot": str(res["slot_name"]),
		"slot_index": int(res["slot_index"]),
		"old_outfit_id": str(res["old_outfit_id"]),
		"new_outfit_id": str(res["new_outfit_id"]),
		"armor_rating": armor_rating,
		"mgr": self,
	})
	return res
