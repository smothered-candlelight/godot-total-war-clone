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

const TEAMS := [0, 1]
const TEAM_LABEL_KEYS := ["menu_team_player", "menu_team_enemy"]

var _map_option: OptionButton
var _comp_boxes := {} # team -> {type_id -> CheckBox}
var _comp_counts := {} # team -> {type_id -> SpinBox}
var _all_types := []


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

	# --- army composition per team -------------------------------------------
	_all_types.clear()
	for type_id in UnitData.TYPES.keys():
		if type_id != "building":
			_all_types.append(str(type_id))
	var default_count := maxi(int(Settings.geti("battle.units_per_column", 3)), 1)

	for team in TEAMS:
		var header := Label.new()
		header.text = Loc.t(TEAM_LABEL_KEYS[team])
		header.add_theme_font_size_override("font_size", 17)
		root.add_child(header)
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
			grid.add_child(cb)
			var sp := SpinBox.new()
			sp.min_value = 0
			sp.max_value = 24
			sp.value = default_count
			sp.custom_minimum_size = Vector2(70, 0)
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
	if OS.get_environment("TW_MAP") != "":
		return
	GameSetup.map_path = str(_map_option.get_item_metadata(_map_option.selected))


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
