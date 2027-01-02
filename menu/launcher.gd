extends Control

# ---------------------------------------------------------------------------
# Game Launcher & Mod Manager (Phase 16).
#
# Entry scene (`project.godot` -> `res://menu/launcher.tscn`):
#   1. Toggle discovered mod packs on/off and adjust their load order (▲ / ▼).
#   2. Persist the active ordered mod list to `user://mod_load_order.json`,
#      and Save / Load named JSON load-order presets anywhere on disk.
#   3. Add external mod folders (a single mod folder with `mod.json` or a
#      parent directory of mods) and `.pck`/`.zip` packs from outside `data/`.
#   4. Start Game -> applies the active mod load order and launches
#      `START_SCENE_PATH` (currently Battle Setup -> battle scene; easy single-
#      constant swap when a campaign/title hub is added later), plus a direct
#      Quick Battle shortcut.
#
# Headless/automated runs (`TW_SELFTEST`, `TW_AUTOSTART`, `TW_MENU_SHOT`) bypass
# the launcher cleanly so CI and existing test hooks work unchanged.
# ---------------------------------------------------------------------------

const Loc := preload("res://scripts/loc.gd")
const SettingsPanel := preload("res://scripts/settings_panel.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")

const START_SCENE_PATH := "res://menu/main_menu.tscn"
const QUICK_BATTLE_SCENE_PATH := "res://main.tscn"
const CHARACTER_CREATOR_SCENE_PATH := "res://menu/character_creator.tscn"


# Draggable mod load-order row (supports drag-and-drop reordering across any distance).
class ModOrderRow extends PanelContainer:
	var mod_id: String = ""
	var row_index: int = 0
	var display_label: String = ""
	var on_drop_reorder: Callable

	func _get_drag_data(_at_position: Vector2) -> Variant:
		var preview := Label.new()
		preview.text = "⠿  " + display_label
		preview.add_theme_font_size_override("font_size", 14)
		preview.add_theme_color_override("font_color", Color(0.95, 0.96, 1.0))
		set_drag_preview(preview)
		return {"type": "mod_order_row", "mod_id": mod_id, "from_index": row_index}

	func _can_drop_data(_at_position: Vector2, data: Variant) -> bool:
		return data is Dictionary and str((data as Dictionary).get("type", "")) == "mod_order_row" \
				and str((data as Dictionary).get("mod_id", "")) != mod_id

	func _drop_data(_at_position: Vector2, data: Variant) -> void:
		if not _can_drop_data(Vector2.ZERO, data):
			return
		var dragged_id := str((data as Dictionary)["mod_id"])
		if on_drop_reorder.is_valid():
			on_drop_reorder.call(dragged_id, row_index)

var _summary_lbl: Label
var _mod_list_vbox: VBoxContainer
var _details_lbl: Label
var _sources_vbox: VBoxContainer
var _chars_hdr_lbl: Label
var _chars_vbox: VBoxContainer
var _status_lbl: Label
var _selected_mod_id: String = ""
var _move_step: int = 5
var _move_step_spin: SpinBox = null
var _file_dialog: FileDialog
var _dialog_action: String = ""
var _pending_reload := false


func _ready() -> void:
	if OS.get_environment("TW_SELFTEST") != "" \
			or OS.get_environment("TW_AUTOSTART") != "" \
			or OS.get_environment("TW_MENU_SHOT") != "":
		call_deferred("_forward_to_menu")
		return
	var ml := _mod_loader()
	if ml != null:
		ml.ensure_initialized()
	_build_ui()
	_refresh_all()
	if OS.get_environment("TW_LAUNCHER_SHOT") != "":
		call_deferred("_save_launcher_shot")


func _mod_loader() -> Node:
	if is_inside_tree():
		return get_node_or_null("/root/ModLoader")
	var loop := Engine.get_main_loop()
	if loop is SceneTree:
		return (loop as SceneTree).root.get_node_or_null("ModLoader")
	return null


func _forward_to_menu() -> void:
	get_tree().change_scene_to_file(START_SCENE_PATH)


# ---------------------------------------------------------------------------
# UI Construction
# ---------------------------------------------------------------------------

func _build_ui() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.05, 0.07, 0.11)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)

	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 32)
	margin.add_theme_constant_override("margin_top", 20)
	margin.add_theme_constant_override("margin_right", 32)
	margin.add_theme_constant_override("margin_bottom", 20)
	add_child(margin)

	var root := VBoxContainer.new()
	root.add_theme_constant_override("separation", 10)
	margin.add_child(root)

	# --- Header --------------------------------------------------------------
	var header := HBoxContainer.new()
	header.add_theme_constant_override("separation", 12)
	root.add_child(header)

	var title := Label.new()
	title.text = Loc.t("launcher_title")
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.add_theme_font_size_override("font_size", 26)
	header.add_child(title)

	_summary_lbl = Label.new()
	_summary_lbl.name = "ModSummaryLabel"
	_summary_lbl.add_theme_font_size_override("font_size", 14)
	_summary_lbl.add_theme_color_override("font_color", Color(0.75, 0.85, 1.0))
	header.add_child(_summary_lbl)

	# --- Toolbar -------------------------------------------------------------
	var toolbar := HBoxContainer.new()
	toolbar.add_theme_constant_override("separation", 8)
	root.add_child(toolbar)

	var add_dir_btn := Button.new()
	add_dir_btn.name = "AddModFolderButton"
	add_dir_btn.text = Loc.t("launcher_add_folder")
	add_dir_btn.pressed.connect(_open_add_folder_dialog)
	toolbar.add_child(add_dir_btn)

	var add_pck_btn := Button.new()
	add_pck_btn.name = "AddModPackButton"
	add_pck_btn.text = Loc.t("launcher_add_pck")
	add_pck_btn.pressed.connect(_open_add_pck_dialog)
	toolbar.add_child(add_pck_btn)

	var load_btn := Button.new()
	load_btn.name = "LoadOrderButton"
	load_btn.text = Loc.t("launcher_load_json")
	load_btn.pressed.connect(_open_load_json_dialog)
	toolbar.add_child(load_btn)

	var save_btn := Button.new()
	save_btn.name = "SaveOrderButton"
	save_btn.text = Loc.t("launcher_save_json")
	save_btn.pressed.connect(_open_save_json_dialog)
	toolbar.add_child(save_btn)

	var rescan_btn := Button.new()
	rescan_btn.name = "RescanButton"
	rescan_btn.text = Loc.t("launcher_rescan")
	rescan_btn.pressed.connect(_on_rescan)
	toolbar.add_child(rescan_btn)

	var settings_btn := Button.new()
	settings_btn.name = "LauncherSettingsButton"
	settings_btn.text = "⚙ Settings"
	settings_btn.pressed.connect(_open_settings_panel)
	toolbar.add_child(settings_btn)

	var creator_btn := Button.new()
	creator_btn.name = "LauncherCharacterCreatorButton"
	creator_btn.text = Loc.t("launcher_character_creator")
	creator_btn.pressed.connect(func(): _open_character_creator(-1))
	toolbar.add_child(creator_btn)

	# --- Main body: left = ordered mod list, right = details + sources -------
	var body := HBoxContainer.new()
	body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	body.add_theme_constant_override("separation", 14)
	root.add_child(body)

	# Left column: mod load order
	var left_panel := _make_section_panel()
	left_panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	left_panel.size_flags_stretch_ratio = 1.7
	body.add_child(left_panel)

	var left_col := VBoxContainer.new()
	left_col.add_theme_constant_override("separation", 6)
	left_panel.add_child(left_col)

	var list_hdr_row := HBoxContainer.new()
	list_hdr_row.add_theme_constant_override("separation", 8)
	left_col.add_child(list_hdr_row)

	var list_hdr := Label.new()
	list_hdr.text = Loc.t("launcher_mod_order_header")
	list_hdr.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	list_hdr.clip_text = true
	list_hdr.add_theme_font_size_override("font_size", 15)
	list_hdr.add_theme_color_override("font_color", Color(0.8, 0.88, 1.0))
	list_hdr_row.add_child(list_hdr)

	var step_lbl := Label.new()
	step_lbl.text = "Move Step:"
	step_lbl.add_theme_font_size_override("font_size", 13)
	step_lbl.add_theme_color_override("font_color", Color(0.75, 0.84, 0.96))
	list_hdr_row.add_child(step_lbl)

	_move_step_spin = SpinBox.new()
	_move_step_spin.name = "MoveStepSpin"
	_move_step_spin.min_value = 1
	_move_step_spin.max_value = 50
	_move_step_spin.step = 1
	_move_step_spin.value = _move_step
	_move_step_spin.custom_minimum_size = Vector2(72, 0)
	_move_step_spin.tooltip_text = "Number of positions moved by the ▲N / ▼N buttons"
	_move_step_spin.value_changed.connect(func(v: float):
		_move_step = clampi(int(roundf(v)), 1, 50)
		_refresh_all()
	)
	list_hdr_row.add_child(_move_step_spin)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	left_col.add_child(scroll)

	_mod_list_vbox = VBoxContainer.new()
	_mod_list_vbox.name = "ModList"
	_mod_list_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_mod_list_vbox.add_theme_constant_override("separation", 6)
	scroll.add_child(_mod_list_vbox)

	# Right column: mod details + external sources
	var right_col := VBoxContainer.new()
	right_col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_col.size_flags_stretch_ratio = 1.0
	right_col.add_theme_constant_override("separation", 10)
	body.add_child(right_col)

	var detail_panel := _make_section_panel()
	detail_panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	right_col.add_child(detail_panel)

	var detail_box := VBoxContainer.new()
	detail_box.add_theme_constant_override("separation", 6)
	detail_panel.add_child(detail_box)

	var detail_hdr := Label.new()
	detail_hdr.text = Loc.t("launcher_details_header")
	detail_hdr.add_theme_font_size_override("font_size", 15)
	detail_hdr.add_theme_color_override("font_color", Color(0.8, 0.88, 1.0))
	detail_box.add_child(detail_hdr)

	var detail_scroll := ScrollContainer.new()
	detail_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	detail_box.add_child(detail_scroll)

	_details_lbl = Label.new()
	_details_lbl.name = "ModDetailsLabel"
	_details_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_details_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_details_lbl.add_theme_font_size_override("font_size", 13)
	detail_scroll.add_child(_details_lbl)

	var src_panel := _make_section_panel()
	src_panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	src_panel.size_flags_stretch_ratio = 0.75
	right_col.add_child(src_panel)

	var src_box := VBoxContainer.new()
	src_box.add_theme_constant_override("separation", 4)
	src_panel.add_child(src_box)

	var src_hdr := Label.new()
	src_hdr.text = Loc.t("launcher_sources_header")
	src_hdr.add_theme_font_size_override("font_size", 15)
	src_hdr.add_theme_color_override("font_color", Color(0.8, 0.88, 1.0))
	src_box.add_child(src_hdr)

	var user_mods_hint := Label.new()
	user_mods_hint.text = "user://mods → %s" % ProjectSettings.globalize_path("user://mods")
	user_mods_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	user_mods_hint.add_theme_font_size_override("font_size", 11)
	user_mods_hint.add_theme_color_override("font_color", Color(0.6, 0.68, 0.78))
	src_box.add_child(user_mods_hint)

	var src_scroll := ScrollContainer.new()
	src_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	src_box.add_child(src_scroll)

	_sources_vbox = VBoxContainer.new()
	_sources_vbox.name = "ExternalSourcesList"
	_sources_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_sources_vbox.add_theme_constant_override("separation", 4)
	src_scroll.add_child(_sources_vbox)

	# Unique Characters panel (historical + player-created custom characters)
	var chars_panel := _make_section_panel()
	chars_panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	chars_panel.size_flags_stretch_ratio = 0.85
	right_col.add_child(chars_panel)

	var chars_box := VBoxContainer.new()
	chars_box.add_theme_constant_override("separation", 4)
	chars_panel.add_child(chars_box)

	var chars_top := HBoxContainer.new()
	chars_top.add_theme_constant_override("separation", 6)
	chars_box.add_child(chars_top)

	_chars_hdr_lbl = Label.new()
	_chars_hdr_lbl.name = "UniqueCharactersHeader"
	_chars_hdr_lbl.text = Loc.t("launcher_unique_characters_header", [0])
	_chars_hdr_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_chars_hdr_lbl.add_theme_font_size_override("font_size", 15)
	_chars_hdr_lbl.add_theme_color_override("font_color", Color(0.95, 0.84, 0.52))
	chars_top.add_child(_chars_hdr_lbl)

	var new_char_btn := Button.new()
	new_char_btn.name = "LauncherNewCharacterButton"
	new_char_btn.text = "+ Create"
	new_char_btn.pressed.connect(func(): _open_character_creator(-2))
	chars_top.add_child(new_char_btn)

	var chars_scroll := ScrollContainer.new()
	chars_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	chars_box.add_child(chars_scroll)

	_chars_vbox = VBoxContainer.new()
	_chars_vbox.name = "UniqueCharactersList"
	_chars_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_chars_vbox.add_theme_constant_override("separation", 3)
	chars_scroll.add_child(_chars_vbox)

	# --- Footer --------------------------------------------------------------
	var footer := HBoxContainer.new()
	footer.add_theme_constant_override("separation", 10)
	root.add_child(footer)

	_status_lbl = Label.new()
	_status_lbl.name = "LauncherStatusLabel"
	_status_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status_lbl.add_theme_font_size_override("font_size", 13)
	_status_lbl.add_theme_color_override("font_color", Color(0.95, 0.88, 0.55))
	footer.add_child(_status_lbl)

	var quick_btn := Button.new()
	quick_btn.name = "QuickBattleButton"
	quick_btn.text = Loc.t("launcher_quick_battle")
	quick_btn.custom_minimum_size = Vector2(180, 44)
	quick_btn.add_theme_font_size_override("font_size", 16)
	quick_btn.pressed.connect(_on_quick_battle)
	footer.add_child(quick_btn)

	var start_btn := Button.new()
	start_btn.name = "StartGameButton"
	start_btn.text = Loc.t("launcher_start_game")
	start_btn.custom_minimum_size = Vector2(220, 44)
	start_btn.add_theme_font_size_override("font_size", 18)
	start_btn.pressed.connect(_on_start_game)
	footer.add_child(start_btn)

	# Shared filesystem FileDialog (supports adding external folders/packs &
	# saving/loading mod load-order JSON presets anywhere on disk).
	_file_dialog = FileDialog.new()
	_file_dialog.access = FileDialog.ACCESS_FILESYSTEM
	_file_dialog.size = Vector2i(760, 500)
	_file_dialog.dir_selected.connect(_on_dialog_dir_selected)
	_file_dialog.file_selected.connect(_on_dialog_file_selected)
	add_child(_file_dialog)


static func _make_section_panel() -> PanelContainer:
	var p := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.08, 0.11, 0.16, 0.92)
	sb.border_color = Color(0.28, 0.36, 0.5, 0.9)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(10.0)
	p.add_theme_stylebox_override("panel", sb)
	return p


# ---------------------------------------------------------------------------
# Refresh UI from ModLoader
# ---------------------------------------------------------------------------

func _refresh_all() -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	var mods: Array = ml.discovered_mods
	var enabled_count := 0
	for m in mods:
		if bool(m.get("enabled", false)):
			enabled_count += 1
	if _summary_lbl != null:
		var base_txt := Loc.t("launcher_summary_fmt", [enabled_count, mods.size()])
		_summary_lbl.text = (base_txt + "  •  " + Loc.t("launcher_pending_changes")) \
				if _pending_reload else base_txt
	_rebuild_mod_list(mods)
	_rebuild_sources(ml)
	_rebuild_unique_characters()
	_refresh_details(mods)


func _rebuild_unique_characters() -> void:
	if _chars_vbox == null:
		return
	CharacterRegistry.ensure_loaded()
	for c in _chars_vbox.get_children():
		_chars_vbox.remove_child(c)
		c.free()
	var presets := CharacterRegistry.list_presets(true)
	if _chars_hdr_lbl != null:
		_chars_hdr_lbl.text = Loc.t("launcher_unique_characters_header", [presets.size()])
	for p in presets:
		var pid := int(p["preset_id"])
		var disp := Loc.t(str(p.get("display_name", p.get("key", ""))))
		var is_cust := bool(p.get("is_custom", false))
		var ut := str(p.get("unit_type", "sword")).capitalize()
		var btn := Button.new()
		btn.name = "UniqueChar_%d" % pid
		btn.flat = true
		btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		btn.text = "%s%s  (%s)" % [disp, " [Custom]" if is_cust else "", ut]
		btn.add_theme_font_size_override("font_size", 12)
		if is_cust:
			btn.add_theme_color_override("font_color", Color(0.72, 0.94, 0.78))
		btn.pressed.connect(func(): _open_character_creator(pid))
		_chars_vbox.add_child(btn)


func _rebuild_mod_list(mods: Array) -> void:
	if _mod_list_vbox == null:
		return
	for c in _mod_list_vbox.get_children():
		_mod_list_vbox.remove_child(c)
		c.free()
	if mods.is_empty():
		var empty := Label.new()
		empty.text = Loc.t("launcher_no_mods")
		empty.add_theme_color_override("font_color", Color(0.65, 0.7, 0.78))
		_mod_list_vbox.add_child(empty)
		return
	for i in mods.size():
		_mod_list_vbox.add_child(_make_mod_row(mods[i], i, mods.size()))


func _make_mod_row(m: Dictionary, idx: int, total: int) -> PanelContainer:
	var mid := str(m["id"])
	var is_core := bool(m.get("core", false))
	var enabled := true if is_core else bool(m.get("enabled", false))
	var missing: Array = m.get("missing_deps", [])
	var is_selected := (mid == _selected_mod_id)

	var panel := ModOrderRow.new()
	panel.name = "ModRow_%s" % mid.validate_node_name()
	panel.mod_id = mid
	panel.row_index = idx
	panel.display_label = str(m.get("name", mid))
	panel.on_drop_reorder = _on_drop_mod_to
	panel.tooltip_text = "Drag and drop onto another mod row to reorder"
	var sb := StyleBoxFlat.new()
	if is_core:
		sb.bg_color = Color(0.16, 0.22, 0.30, 0.96) if is_selected else Color(0.12, 0.16, 0.23, 0.94)
		sb.border_color = Color(0.95, 0.80, 0.38)
	else:
		sb.bg_color = Color(0.14, 0.21, 0.32, 0.95) if is_selected \
				else (Color(0.10, 0.14, 0.20, 0.92) if enabled else Color(0.08, 0.09, 0.12, 0.85))
		sb.border_color = Color(0.55, 0.75, 1.0) if is_selected else Color(0.22, 0.28, 0.38)
	sb.set_border_width_all(2 if (is_selected or is_core) else 1)
	sb.set_content_margin_all(6.0)
	panel.add_theme_stylebox_override("panel", sb)

	var h := HBoxContainer.new()
	h.add_theme_constant_override("separation", 6)
	panel.add_child(h)

	var handle := Label.new()
	handle.text = "⠿"
	handle.tooltip_text = "Drag to reorder"
	handle.mouse_filter = Control.MOUSE_FILTER_PASS
	handle.add_theme_color_override("font_color", Color(0.55, 0.65, 0.78))
	h.add_child(handle)

	var rank := Label.new()
	rank.text = "#%d" % (idx + 1)
	rank.custom_minimum_size = Vector2(28, 0)
	rank.add_theme_color_override("font_color", Color(0.95, 0.85, 0.45) if is_core else Color(0.65, 0.72, 0.82))
	h.add_child(rank)

	var cb := CheckBox.new()
	cb.name = "Toggle_%s" % mid.validate_node_name()
	cb.button_pressed = enabled
	if is_core:
		cb.disabled = true
		cb.tooltip_text = "Core base game is always enabled; drag or use reorder buttons to place pre-core framework mods above it."
	else:
		cb.toggled.connect(_on_mod_toggled.bind(mid))
	h.add_child(cb)

	var info_btn := Button.new()
	info_btn.flat = true
	info_btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
	info_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	info_btn.mouse_filter = Control.MOUSE_FILTER_PASS
	var ver := str(m.get("version", ""))
	var src := str(m.get("source", "built-in"))
	var label_txt := "%s%s  [%s]  (%s)" % [
		str(m.get("name", mid)),
		(" v" + ver) if not ver.is_empty() else "",
		mid,
		src,
	]
	if enabled and not missing.is_empty():
		label_txt += "  ⚠ missing dep: %s" % ", ".join(missing)
		info_btn.add_theme_color_override("font_color", Color(1.0, 0.55, 0.35))
	elif not enabled:
		info_btn.add_theme_color_override("font_color", Color(0.65, 0.68, 0.74))
	info_btn.text = label_txt
	info_btn.pressed.connect(_on_select_mod.bind(mid))
	h.add_child(info_btn)

	var top_btn := Button.new()
	top_btn.name = "Top_%s" % mid.validate_node_name()
	top_btn.text = "⤒"
	top_btn.tooltip_text = "Move to Top"
	top_btn.disabled = (idx == 0)
	top_btn.custom_minimum_size = Vector2(28, 0)
	top_btn.pressed.connect(_on_drop_mod_to.bind(mid, 0))
	h.add_child(top_btn)

	var up5 := Button.new()
	up5.name = "Up5_%s" % mid.validate_node_name()
	up5.text = "▲%d" % _move_step
	up5.tooltip_text = "Move Up %d" % _move_step
	up5.disabled = (idx == 0)
	up5.custom_minimum_size = Vector2(38, 0)
	up5.pressed.connect(_on_move_mod.bind(mid, -_move_step))
	h.add_child(up5)

	var up := Button.new()
	up.name = "Up_%s" % mid.validate_node_name()
	up.text = "▲"
	up.tooltip_text = "Move Up 1"
	up.disabled = (idx == 0)
	up.custom_minimum_size = Vector2(28, 0)
	up.pressed.connect(_on_move_mod.bind(mid, -1))
	h.add_child(up)

	var down := Button.new()
	down.name = "Down_%s" % mid.validate_node_name()
	down.text = "▼"
	down.tooltip_text = "Move Down 1"
	down.disabled = (idx >= total - 1)
	down.custom_minimum_size = Vector2(28, 0)
	down.pressed.connect(_on_move_mod.bind(mid, 1))
	h.add_child(down)

	var dn5 := Button.new()
	dn5.name = "Down5_%s" % mid.validate_node_name()
	dn5.text = "▼%d" % _move_step
	dn5.tooltip_text = "Move Down %d" % _move_step
	dn5.disabled = (idx >= total - 1)
	dn5.custom_minimum_size = Vector2(38, 0)
	dn5.pressed.connect(_on_move_mod.bind(mid, _move_step))
	h.add_child(dn5)

	var bot_btn := Button.new()
	bot_btn.name = "Bottom_%s" % mid.validate_node_name()
	bot_btn.text = "⤓"
	bot_btn.tooltip_text = "Move to Bottom"
	bot_btn.disabled = (idx >= total - 1)
	bot_btn.custom_minimum_size = Vector2(28, 0)
	bot_btn.pressed.connect(_on_drop_mod_to.bind(mid, total - 1))
	h.add_child(bot_btn)

	return panel


func _rebuild_sources(ml) -> void:
	if _sources_vbox == null:
		return
	for c in _sources_vbox.get_children():
		_sources_vbox.remove_child(c)
		c.free()
	var any := false
	for d in ml.external_dirs:
		any = true
		_sources_vbox.add_child(_make_source_row("📁 " + str(d),
				func(): _on_remove_external_dir(str(d))))
	for p in ml.external_pcks:
		any = true
		_sources_vbox.add_child(_make_source_row("📦 " + str(p),
				func(): _on_remove_external_pck(str(p))))
	if not any:
		var lbl := Label.new()
		lbl.text = Loc.t("launcher_no_external_sources")
		lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		lbl.add_theme_font_size_override("font_size", 12)
		lbl.add_theme_color_override("font_color", Color(0.55, 0.62, 0.72))
		_sources_vbox.add_child(lbl)


func _make_source_row(text: String, on_remove: Callable) -> HBoxContainer:
	var h := HBoxContainer.new()
	h.add_theme_constant_override("separation", 6)
	var lbl := Label.new()
	lbl.text = text
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.clip_text = true
	lbl.tooltip_text = text
	lbl.add_theme_font_size_override("font_size", 12)
	h.add_child(lbl)
	var rm := Button.new()
	rm.text = "✖"
	rm.custom_minimum_size = Vector2(28, 0)
	rm.pressed.connect(on_remove)
	h.add_child(rm)
	return h


func _refresh_details(mods: Array) -> void:
	if _details_lbl == null:
		return
	var chosen: Dictionary = {}
	for m in mods:
		if str(m["id"]) == _selected_mod_id:
			chosen = m
			break
	if chosen.is_empty() and not mods.is_empty():
		chosen = mods[0]
		_selected_mod_id = str(chosen["id"])
	if chosen.is_empty():
		_details_lbl.text = Loc.t("launcher_details_empty")
		return
	var deps: Array = chosen.get("depends", [])
	var missing: Array = chosen.get("missing_deps", [])
	var lines: Array = [
		"%s  (v%s)" % [str(chosen.get("name", chosen["id"])), str(chosen.get("version", "0.0.0"))],
		"ID: %s" % str(chosen["id"]),
		"Author: %s" % str(chosen.get("author", "unknown")),
		"Source: %s" % str(chosen.get("source", "built-in")),
		"Path: %s" % str(chosen.get("dir", "")),
		"Depends: %s" % (", ".join(deps) if not deps.is_empty() else "none"),
		"Entry script: %s" % (str(chosen.get("entry_script", "")) if not str(chosen.get("entry_script", "")).is_empty() else "data-only"),
	]
	if not missing.is_empty():
		lines.append("⚠ Missing / disabled dependencies: %s" % ", ".join(missing))
	var desc := str(chosen.get("description", ""))
	if not desc.is_empty():
		lines.append("")
		lines.append(desc)
	_details_lbl.text = "\n".join(lines)


# ---------------------------------------------------------------------------
# Actions & FileDialog callbacks
# ---------------------------------------------------------------------------

func _set_status(msg: String) -> void:
	if _status_lbl != null:
		_status_lbl.text = msg


func _on_select_mod(mod_id: String) -> void:
	_selected_mod_id = mod_id
	_refresh_all()


func _on_mod_toggled(pressed: bool, mod_id: String) -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	ml.set_mod_enabled(mod_id, pressed)
	ml.save_config_file()
	_pending_reload = true
	_selected_mod_id = mod_id
	_refresh_all()
	_set_status(Loc.t("launcher_status_toggled", [mod_id, "ON" if pressed else "OFF"]))


func _on_move_mod(mod_id: String, delta: int) -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	if ml.move_mod(mod_id, delta):
		ml.save_config_file()
		_pending_reload = true
		_selected_mod_id = mod_id
		_refresh_all()
		_set_status(Loc.t("launcher_status_reordered", [mod_id]))


func _on_drop_mod_to(mod_id: String, target_index: int) -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	if ml.move_mod_to(mod_id, target_index):
		ml.save_config_file()
		_pending_reload = true
		_selected_mod_id = mod_id
		_refresh_all()
		_set_status(Loc.t("launcher_status_reordered", [mod_id]))


func _on_rescan() -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	ml.refresh_discovery()
	_pending_reload = true
	_refresh_all()
	_set_status(Loc.t("launcher_status_rescanned", [ml.discovered_mods.size()]))


func _on_remove_external_dir(dir_path: String) -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	ml.remove_external_dir(dir_path)
	ml.save_config_file()
	ml.refresh_discovery()
	_pending_reload = true
	_refresh_all()
	_set_status(Loc.t("launcher_status_removed_source", [dir_path]))


func _on_remove_external_pck(pck_path: String) -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	ml.remove_external_pck(pck_path)
	ml.save_config_file()
	ml.refresh_discovery()
	_pending_reload = true
	_refresh_all()
	_set_status(Loc.t("launcher_status_removed_source", [pck_path]))


func _open_add_folder_dialog() -> void:
	_dialog_action = "add_dir"
	_file_dialog.title = Loc.t("launcher_add_folder")
	_file_dialog.file_mode = FileDialog.FILE_MODE_OPEN_DIR
	_file_dialog.filters = PackedStringArray()
	_file_dialog.popup_centered()


func _open_add_pck_dialog() -> void:
	_dialog_action = "add_pck"
	_file_dialog.title = Loc.t("launcher_add_pck")
	_file_dialog.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	_file_dialog.filters = PackedStringArray(["*.pck, *.zip ; Godot Mod Packs"])
	_file_dialog.popup_centered()


func _open_load_json_dialog() -> void:
	_dialog_action = "load_json"
	_file_dialog.title = Loc.t("launcher_load_json")
	_file_dialog.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	_file_dialog.filters = PackedStringArray(["*.json ; Mod Load Order JSON"])
	_file_dialog.popup_centered()


func _open_save_json_dialog() -> void:
	_dialog_action = "save_json"
	_file_dialog.title = Loc.t("launcher_save_json")
	_file_dialog.file_mode = FileDialog.FILE_MODE_SAVE_FILE
	_file_dialog.filters = PackedStringArray(["*.json ; Mod Load Order JSON"])
	_file_dialog.current_file = "mod_load_order.json"
	_file_dialog.popup_centered()


func _on_dialog_dir_selected(dir_path: String) -> void:
	if _dialog_action != "add_dir":
		return
	var ml := _mod_loader()
	if ml == null:
		return
	if ml.add_external_dir(dir_path):
		ml.save_config_file()
		ml.refresh_discovery()
		_pending_reload = true
		_refresh_all()
		_set_status(Loc.t("launcher_status_added_source", [dir_path]))


func _on_dialog_file_selected(file_path: String) -> void:
	var ml := _mod_loader()
	if ml == null:
		return
	match _dialog_action:
		"add_pck":
			if ml.add_external_pck(file_path):
				ml.save_config_file()
				ml.refresh_discovery()
				_pending_reload = true
				_refresh_all()
				_set_status(Loc.t("launcher_status_added_source", [file_path]))
		"save_json":
			if ml.save_config_file(file_path):
				_set_status(Loc.t("launcher_status_saved_json", [file_path]))
		"load_json":
			var cfg: Dictionary = ml.load_config_file(file_path)
			if not cfg.is_empty():
				var report: Dictionary = ml.apply_config(cfg, true, false)
				_pending_reload = true
				_refresh_all()
				var miss_n: int = (report.get("missing_disabled", []) as Array).size() \
						+ (report.get("missing_enabled", []) as Array).size()
				if miss_n > 0:
					_set_status(Loc.t("launcher_status_loaded_json_missing", [file_path, miss_n]))
				else:
					_set_status(Loc.t("launcher_status_loaded_json", [file_path]))


func _apply_and_launch(scene_path: String) -> void:
	var ml := _mod_loader()
	if ml != null:
		ml.save_config_file()
		if _pending_reload:
			ml.discover_and_load_mods(true)
			_pending_reload = false
	get_tree().change_scene_to_file(scene_path)


func _on_start_game() -> void:
	_apply_and_launch(START_SCENE_PATH)


func _on_quick_battle() -> void:
	_apply_and_launch(QUICK_BATTLE_SCENE_PATH)


func _open_character_creator(initial_preset_id: int = -1) -> void:
	var ml := _mod_loader()
	if ml != null:
		ml.save_config_file()
		if _pending_reload:
			ml.discover_and_load_mods(true)
			OutfitRegistry.reload_overlays()
			CharacterRegistry.reload_overlays()
			_pending_reload = false
	var gs := get_node_or_null("/root/GameSetup")
	if gs != null:
		gs.creator_return_scene = "res://menu/launcher.tscn"
		gs.creator_initial_preset_id = initial_preset_id
	get_tree().change_scene_to_file(CHARACTER_CREATOR_SCENE_PATH)


func _open_settings_panel() -> void:
	var existing := get_node_or_null("SettingsPanel")
	if existing != null and is_instance_valid(existing):
		return
	var sp := SettingsPanel.new()
	sp.name = "SettingsPanel"
	sp.settings_saved.connect(func():
		_set_status("Settings saved & applied.")
	)
	add_child(sp)


func _save_launcher_shot() -> void:
	for i in 10:
		await get_tree().process_frame
	var vp := get_viewport()
	if vp == null:
		return
	var img := vp.get_texture().get_image()
	if img != null and not img.is_empty():
		var dir := OS.get_user_data_dir() + "/screenshots"
		DirAccess.make_dir_recursive_absolute(dir)
		var path := dir + "/launcher.png"
		img.save_png(path)
		print("[Launcher] screenshot saved: ", path)
