extends Control

# Main menu (Phase 12): choose the battle map and the army composition for
# BOTH teams, then start. Choices are stored on the GameSetup autoload and
# main.tscn (the battle scene) reads them at startup.
#
# Headless self-tests set TW_SELFTEST=1; the menu then auto-starts the battle
# immediately so the existing test harness keeps working unchanged.

const Loc := preload("res://scripts/loc.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")

const TEAMS := [0, 1]
const TEAM_LABEL_KEYS := ["menu_team_player", "menu_team_enemy"]

var _map_option: OptionButton
var _size_option: OptionButton
var _duration_option: OptionButton
var _team_headers := {} # team -> Label
var _commander_opts := {} # team -> OptionButton
var _comp_boxes := {} # team -> {type_id -> CheckBox}
var _comp_counts := {} # team -> {type_id -> SpinBox}
var _all_types := []
var _clamping := false


func _ready() -> void:
	_build_ui()
	if OS.get_environment("TW_MENU_SHOT") != "":
		# Dev hook: save the menu itself for visual verification, then keep
		# running (the user closes the window manually).
		call_deferred("_save_menu_shot")
	if OS.get_environment("TW_SELFTEST") != "" \
			or OS.get_environment("TW_AUTOSTART") != "":
		# Headless CI / automated screenshot path: skip the UI and start the
		# battle immediately with default compositions (or TW_MAP terrain).
		call_deferred("_start_battle")


func _build_ui() -> void:
	# Load the unit database overlays FIRST so the composition list matches
	# what the battle will actually spawn (data/units.json + mods/units.json).
	UnitData.ensure_overlays()
	Settings.ensure_loaded()
	var bg := ColorRect.new()
	bg.color = Color(0.05, 0.07, 0.11)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)

	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 40)
	margin.add_theme_constant_override("margin_top", 24)
	margin.add_theme_constant_override("margin_right", 40)
	margin.add_theme_constant_override("margin_bottom", 24)
	add_child(margin)

	var root := VBoxContainer.new()
	root.add_theme_constant_override("separation", 10)
	margin.add_child(root)

	var top_bar := HBoxContainer.new()
	top_bar.add_theme_constant_override("separation", 12)
	root.add_child(top_bar)

	var back_btn := Button.new()
	back_btn.name = "BackToLauncherButton"
	back_btn.text = Loc.t("menu_back_launcher")
	back_btn.pressed.connect(func(): get_tree().change_scene_to_file("res://menu/launcher.tscn"))
	top_bar.add_child(back_btn)

	var title := Label.new()
	title.text = Loc.t("menu_title")
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.add_theme_font_size_override("font_size", 30)
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	top_bar.add_child(title)

	var creator_btn := Button.new()
	creator_btn.name = "CharacterCreatorButton"
	creator_btn.text = Loc.t("menu_character_creator")
	creator_btn.pressed.connect(func():
		GameSetup.creator_return_scene = "res://menu/main_menu.tscn"
		GameSetup.creator_initial_preset_id = -1
		get_tree().change_scene_to_file("res://menu/character_creator.tscn")
	)
	top_bar.add_child(creator_btn)

	# --- battlefield selection ------------------------------------------------
	var map_h := HBoxContainer.new()
	map_h.add_theme_constant_override("separation", 8)
	root.add_child(map_h)
	var map_lbl := Label.new()
	map_lbl.text = Loc.t("menu_battlefield")
	map_lbl.add_theme_font_size_override("font_size", 15)
	map_h.add_child(map_lbl)
	_map_option = OptionButton.new()
	for entry in GameSetup.list_maps():
		_map_option.add_item(str(entry["name"]), -1)
		_map_option.set_item_metadata(_map_option.item_count - 1, str(entry["path"]))
	_map_option.item_selected.connect(_on_map_selected)
	map_h.add_child(_map_option)
	if _map_option.item_count > 0:
		_map_option.selected = 0

	var size_lbl := Label.new()
	size_lbl.text = "   " + Loc.t("menu_map_size")
	size_lbl.add_theme_font_size_override("font_size", 15)
	map_h.add_child(size_lbl)
	_size_option = OptionButton.new()
	_size_option.name = "MapSizeOption"
	var sel_size_idx := 1
	for i in GameSetup.MAP_SIZES.size():
		var entry: Dictionary = GameSetup.MAP_SIZES[i]
		_size_option.add_item(str(entry["label"]), i)
		_size_option.set_item_metadata(i, str(entry["id"]))
		if str(entry["id"]) == str(GameSetup.map_size_id):
			sel_size_idx = i
	_size_option.selected = sel_size_idx
	_size_option.item_selected.connect(_on_size_selected)
	map_h.add_child(_size_option)

	var dur_lbl := Label.new()
	dur_lbl.text = "   " + Loc.t("menu_duration")
	dur_lbl.add_theme_font_size_override("font_size", 15)
	map_h.add_child(dur_lbl)
	_duration_option = OptionButton.new()
	_duration_option.name = "DurationOption"
	var default_min := Settings.getf("battle.nightfall_minutes", 12.0)
	GameSetup.nightfall_minutes = default_min
	var sel_dur_idx := 1
	for i in GameSetup.DURATION_PRESETS.size():
		var dp: Dictionary = GameSetup.DURATION_PRESETS[i]
		_duration_option.add_item(str(dp["label"]), i)
		_duration_option.set_item_metadata(i, float(dp["minutes"]))
		if absf(float(dp["minutes"]) - default_min) < 0.01:
			sel_dur_idx = i
	_duration_option.selected = sel_dur_idx
	_duration_option.item_selected.connect(_on_duration_selected)
	map_h.add_child(_duration_option)

	# --- army composition per team -------------------------------------------
	_all_types.clear()
	for type_id in UnitData.TYPES.keys():
		if type_id != "building":
			_all_types.append(str(type_id))
	var default_count := maxi(int(Settings.geti("battle.units_per_column", 3)), 1)
	var cap: int = GameSetup.army_unit_cap()

	for team in TEAMS:
		var hdr_row := HBoxContainer.new()
		hdr_row.add_theme_constant_override("separation", 8)
		root.add_child(hdr_row)
		var header := Label.new()
		header.name = "TeamHeader_%d" % team
		header.text = Loc.t(TEAM_LABEL_KEYS[team])
		header.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		header.add_theme_font_size_override("font_size", 17)
		hdr_row.add_child(header)
		_team_headers[team] = header
		var cmd_lbl := Label.new()
		cmd_lbl.text = Loc.t("menu_commander_label")
		cmd_lbl.add_theme_font_size_override("font_size", 12)
		hdr_row.add_child(cmd_lbl)
		var cmd_opt := OptionButton.new()
		cmd_opt.name = "CommanderOption_%d" % team
		cmd_opt.focus_mode = Control.FOCUS_NONE
		cmd_opt.add_item("(None)", 0)
		cmd_opt.set_item_metadata(0, -1)
		var saved_cmd := int(GameSetup.team_commanders.get(team, -1))
		var sel_cmd := 0
		for p in CharacterRegistry.list_presets(true):
			var pid := int(p["preset_id"])
			cmd_opt.add_item(Loc.t(str(p.get("display_name", p.get("key", "")))))
			cmd_opt.set_item_metadata(cmd_opt.item_count - 1, pid)
			if pid == saved_cmd:
				sel_cmd = cmd_opt.item_count - 1
		cmd_opt.selected = sel_cmd
		var tm_copy: int = int(team)
		cmd_opt.item_selected.connect(func(i):
			GameSetup.team_commanders[tm_copy] = int(cmd_opt.get_item_metadata(i)))
		hdr_row.add_child(cmd_opt)
		_commander_opts[team] = cmd_opt
		var fill_half := Button.new()
		fill_half.name = "FillHalf_%d" % team
		fill_half.text = "50% Balanced"
		fill_half.focus_mode = Control.FOCUS_NONE
		fill_half.add_theme_font_size_override("font_size", 12)
		fill_half.pressed.connect(func(): _fill_team_balanced(team, 0.5))
		hdr_row.add_child(fill_half)
		var fill_max := Button.new()
		fill_max.name = "FillMax_%d" % team
		fill_max.text = "Max Balanced"
		fill_max.focus_mode = Control.FOCUS_NONE
		fill_max.add_theme_font_size_override("font_size", 12)
		fill_max.pressed.connect(func(): _fill_team_balanced(team, 1.0))
		hdr_row.add_child(fill_max)
		var grid := GridContainer.new()
		grid.columns = 4
		grid.add_theme_constant_override("h_separation", 6)
		grid.add_theme_constant_override("v_separation", 2)
		root.add_child(grid)
		var boxes := {}
		var counts := {}
		for type_id in _all_types:
			var display := str(UnitData.get_data(type_id).get("display", type_id))
			var cb := CheckBox.new()
			cb.text = display
			cb.button_pressed = true
			cb.toggled.connect(func(_on): _enforce_team_cap(team, type_id))
			grid.add_child(cb)
			var sp := SpinBox.new()
			sp.min_value = 0
			sp.max_value = cap
			sp.value = default_count
			sp.custom_minimum_size = Vector2(78, 0)
			sp.value_changed.connect(func(_v): _enforce_team_cap(team, type_id))
			grid.add_child(sp)
			boxes[type_id] = cb
			counts[type_id] = sp
		_comp_boxes[team] = boxes
		_comp_counts[team] = counts

	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_child(spacer)

	var start_btn := Button.new()
	start_btn.name = "StartButton"
	start_btn.text = Loc.t("menu_start_battle")
	start_btn.add_theme_font_size_override("font_size", 20)
	start_btn.custom_minimum_size = Vector2(260, 48)
	start_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	start_btn.pressed.connect(_start_battle)
	root.add_child(start_btn)

	_on_map_selected(0)


func _on_map_selected(_idx: int) -> void:
	if _map_option == null or _map_option.item_count == 0:
		return
	# TW_MAP (env override used by self-tests/dev) wins over menu selection.
	if OS.get_environment("TW_MAP") == "":
		GameSetup.map_path = str(_map_option.get_item_metadata(_map_option.selected))
	_refresh_army_caps()


func _on_size_selected(idx: int) -> void:
	if _size_option == null or idx < 0 or idx >= _size_option.item_count:
		return
	GameSetup.map_size_id = str(_size_option.get_item_metadata(idx))
	_refresh_army_caps()


func _on_duration_selected(idx: int) -> void:
	if _duration_option == null or idx < 0 or idx >= _duration_option.item_count:
		return
	GameSetup.nightfall_minutes = float(_duration_option.get_item_metadata(idx))


func _refresh_army_caps() -> void:
	var cap: int = GameSetup.army_unit_cap()
	for team in TEAMS:
		if _comp_counts.has(team):
			for type_id in _all_types:
				var sp: SpinBox = _comp_counts[team][type_id]
				sp.max_value = cap
		_enforce_team_cap(team, "")


func _fill_team_balanced(team: int, fraction: float) -> void:
	if not _comp_counts.has(team):
		return
	var cap: int = GameSetup.army_unit_cap()
	var target_total := maxi(int(roundf(float(cap) * clampf(fraction, 0.05, 1.0))), 1)
	var active_types: Array = []
	for tid in _all_types:
		var cb: CheckBox = _comp_boxes[team][tid]
		if cb.button_pressed:
			active_types.append(tid)
	if active_types.is_empty():
		active_types = _all_types.duplicate()
		for tid in active_types:
			(_comp_boxes[team][tid] as CheckBox).button_pressed = true
	var per_type := target_total / active_types.size()
	var rem := target_total % active_types.size()
	_clamping = true
	for i in active_types.size():
		var tid: String = active_types[i]
		var sp: SpinBox = _comp_counts[team][tid]
		sp.value = per_type + (1 if i < rem else 0)
	_clamping = false
	_enforce_team_cap(team, "")


func _enforce_team_cap(team: int, edited_type: String) -> void:
	if _clamping or not _comp_counts.has(team):
		return
	_clamping = true
	var cap: int = GameSetup.army_unit_cap()
	var total := 0
	for type_id in _all_types:
		var cb: CheckBox = _comp_boxes[team][type_id]
		var sp: SpinBox = _comp_counts[team][type_id]
		if cb.button_pressed:
			total += int(sp.value)
	if total > cap:
		var excess := total - cap
		if edited_type != "" and _comp_counts[team].has(edited_type) \
				and (_comp_boxes[team][edited_type] as CheckBox).button_pressed:
			var esp: SpinBox = _comp_counts[team][edited_type]
			var cut := mini(excess, int(esp.value))
			esp.value = maxf(esp.value - cut, 0.0)
			excess -= cut
			total -= cut
		for i in range(_all_types.size() - 1, -1, -1):
			if excess <= 0:
				break
			var tid: String = _all_types[i]
			var cb: CheckBox = _comp_boxes[team][tid]
			var sp: SpinBox = _comp_counts[team][tid]
			if cb.button_pressed and int(sp.value) > 0:
				var cut := mini(excess, int(sp.value))
				sp.value = maxf(sp.value - cut, 0.0)
				excess -= cut
				total -= cut
	if _team_headers.has(team):
		(_team_headers[team] as Label).text = Loc.t("menu_army_total_fmt", [
			Loc.t(TEAM_LABEL_KEYS[team]), total, cap
		])
	_clamping = false


func _save_menu_shot() -> void:
	for i in 10:
		await get_tree().process_frame
	var vp := get_viewport()
	if vp == null:
		return
	var img := vp.get_texture().get_image()
	if img != null and not img.is_empty():
		var dir := OS.get_user_data_dir() + "/screenshots"
		DirAccess.make_dir_recursive_absolute(dir)
		var path := dir + "/menu.png"
		img.save_png(path)
		print("[MainMenu] screenshot saved: ", path)


func _start_battle() -> void:
	for team in TEAMS:
		var comp: Array = []
		if _comp_boxes.has(team):
			for type_id in _all_types:
				var cb: CheckBox = _comp_boxes[team][type_id]
				var sp: SpinBox = _comp_counts[team][type_id]
				if cb.button_pressed and int(sp.value) > 0:
					comp.append({"type": type_id, "count": int(sp.value)})
		GameSetup.team_comps[team] = comp
	get_tree().change_scene_to_file("res://main.tscn")
