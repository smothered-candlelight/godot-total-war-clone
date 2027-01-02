class_name SettingsPanel
extends Control

# ---------------------------------------------------------------------------
# Unified Settings Panel with Per-Mod Tabs (Phase 23).
#
# Opened from the Mod Launcher ("⚙ Settings") and cleanly separates:
#   * Tab 1: Core Game (Camera, Battle, Simulation)
#   * Additional Tabs: one dedicated tab per mod that declares settings in
#     `mod.json` -> `"settings"` or via `api.register_setting(...)`.
# Persists changes to `user://settings.json` via `Settings.save_user_settings()`.
# ---------------------------------------------------------------------------

const Settings := preload("res://scripts/settings.gd")

signal closed
signal settings_saved

var _tabs: TabContainer
var _widgets := {} # dot-path key -> {type, control, options?}
var _status_lbl: Label

const CORE_SECTIONS := [
	{
		"section": "Camera",
		"items": [
			{"key": "camera.move_speed", "label": "Camera Move Speed (m/s)", "type": "float", "min": 10.0, "max": 250.0, "step": 5.0, "default": 50.0},
			{"key": "camera.shift_speed_mult", "label": "Shift Speed Boost Multiplier (×)", "type": "float", "min": 1.0, "max": 12.0, "step": 0.5, "default": 4.5},
			{"key": "camera.ctrl_speed_mult", "label": "Ctrl Precision Slow Multiplier (×)", "type": "float", "min": 0.05, "max": 0.80, "step": 0.05, "default": 0.22},
			{"key": "camera.max_height", "label": "Base Max Camera Height (m)", "type": "float", "min": 80.0, "max": 2400.0, "step": 20.0, "default": 360.0},
			{"key": "camera.wheel_step", "label": "Scroll Wheel Zoom Step (m)", "type": "float", "min": 1.0, "max": 40.0, "step": 1.0, "default": 6.0},
			{"key": "camera.rotate_enabled", "label": "Enable Middle-Drag Orbit", "type": "bool", "default": true},
		],
	},
	{
		"section": "Battle & Gameplay",
		"items": [
			{"key": "battle.deployment_enabled", "label": "Enable Pre-Battle Deployment Phase", "type": "bool", "default": true},
			{"key": "battle.nightfall_minutes", "label": "Default Battle Length (minutes, 0 = unlimited)", "type": "float", "min": 0.0, "max": 60.0, "step": 1.0, "default": 12.0},
			{"key": "battle.personality_labels", "label": "Personality Labels Style", "type": "enum", "options": ["mbti", "tactical"], "default": "mbti"},
			{"key": "battle.separation_push", "label": "Unit Separation Push Strength", "type": "float", "min": 0.5, "max": 6.0, "step": 0.25, "default": 2.5},
		],
	},
	{
		"section": "Simulation & Performance",
		"items": [
			{"key": "sim.combat_backend", "label": "Compute Backend", "type": "enum", "options": ["auto", "gpu", "cpu"], "default": "auto"},
			{"key": "sim.mega_sim_threshold", "label": "GPU Mega-Sim Unit Threshold", "type": "int", "min": 60, "max": 5000, "step": 50, "default": 600},
		],
	},
	{
		"section": "Character & LOD",
		"items": [
			{"key": "character.morph_backend", "label": "GNM Character Morph & LBS Backend", "type": "enum", "options": ["fast_curated", "full_gnm_godot"], "default": "fast_curated", "description": "fast_curated: GPU blend shapes (35 semantic sliders). full_gnm_godot: All 352 official Google GNM v4 modes + 64-joint rest computation & Linear Blend Skinning directly in Godot."},
			{"key": "character.lod0_dist", "label": "LOD 0 Hero Rig Distance (m)", "type": "float", "min": 8.0, "max": 40.0, "step": 1.0, "default": 18.0},
			{"key": "character.lod0_max_rigs", "label": "LOD 0 Max Pooled Rigs", "type": "int", "min": 2, "max": 32, "step": 2, "default": 8},
			{"key": "character.lod1_dist", "label": "LOD 1 Skinned Rig Distance (m)", "type": "float", "min": 20.0, "max": 90.0, "step": 5.0, "default": 45.0},
			{"key": "character.lod1_max_rigs", "label": "LOD 1 Max Pooled Rigs", "type": "int", "min": 4, "max": 120, "step": 4, "default": 24},
			{"key": "character.lod2_dist", "label": "LOD 2 Modular Instanced Distance (m)", "type": "float", "min": 80.0, "max": 400.0, "step": 10.0, "default": 160.0},
			{"key": "character.bakes_per_frame", "label": "Max Character Morph Bakes / Frame", "type": "int", "min": 1, "max": 4, "step": 1, "default": 2},
			{"key": "character.lru_cache_size", "label": "LRU Baked Mesh Cache Size", "type": "int", "min": 16, "max": 128, "step": 8, "default": 48},
			{"key": "character.portrait_3d_enabled", "label": "Enable 3D LOD 0 Portrait in Unit Stats", "type": "bool", "default": true},
			{"key": "character.enable_scavenging", "label": "Enable Live Battlefield Armor Scavenging", "type": "bool", "default": true},
		],
	},
]


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_STOP
	_apply_full_rect()
	if get_viewport() != null:
		get_viewport().size_changed.connect(_apply_full_rect)
	Settings.ensure_loaded()
	_build_ui()


func _apply_full_rect() -> void:
	anchor_left = 0.0
	anchor_top = 0.0
	anchor_right = 0.0
	anchor_bottom = 0.0
	var vp := get_viewport()
	if vp != null:
		var r: Rect2 = vp.get_visible_rect()
		if r.size.x > 0.0 and r.size.y > 0.0:
			position = Vector2.ZERO
			size = r.size


func _unhandled_input(event: InputEvent) -> void:
	var k := event as InputEventKey
	if k != null and k.pressed and not k.echo and k.keycode == KEY_ESCAPE:
		get_viewport().set_input_as_handled()
		close_self()


func _build_ui() -> void:
	var dim := ColorRect.new()
	dim.color = Color(0.02, 0.04, 0.07, 0.78)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(dim)

	var center := MarginContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	center.add_theme_constant_override("margin_left", 72)
	center.add_theme_constant_override("margin_right", 72)
	center.add_theme_constant_override("margin_top", 44)
	center.add_theme_constant_override("margin_bottom", 44)
	add_child(center)

	var panel := PanelContainer.new()
	panel.name = "SettingsCard"
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.07, 0.10, 0.15, 0.98)
	sb.border_color = Color(0.45, 0.65, 0.92, 0.95)
	sb.set_border_width_all(2)
	sb.set_content_margin_all(14.0)
	panel.add_theme_stylebox_override("panel", sb)
	center.add_child(panel)

	var root := VBoxContainer.new()
	root.add_theme_constant_override("separation", 10)
	panel.add_child(root)

	var title := Label.new()
	title.name = "SettingsTitle"
	title.text = "⚙  Game & Mod Settings"
	title.add_theme_font_size_override("font_size", 22)
	title.add_theme_color_override("font_color", Color(0.92, 0.96, 1.0))
	root.add_child(title)

	_tabs = TabContainer.new()
	_tabs.name = "SettingsTabs"
	_tabs.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_tabs.custom_minimum_size = Vector2(420, 320)
	root.add_child(_tabs)

	_build_core_tab()
	_build_mod_tabs()

	var footer := HBoxContainer.new()
	footer.add_theme_constant_override("separation", 10)
	root.add_child(footer)

	_status_lbl = Label.new()
	_status_lbl.name = "SettingsStatusLabel"
	_status_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status_lbl.add_theme_font_size_override("font_size", 13)
	_status_lbl.add_theme_color_override("font_color", Color(0.65, 0.95, 0.72))
	footer.add_child(_status_lbl)

	var reset_btn := Button.new()
	reset_btn.name = "ResetSettingsButton"
	reset_btn.text = "Reset to Defaults"
	reset_btn.pressed.connect(_on_reset)
	footer.add_child(reset_btn)

	var save_btn := Button.new()
	save_btn.name = "SaveSettingsButton"
	save_btn.text = "Save & Apply"
	save_btn.custom_minimum_size = Vector2(140, 36)
	save_btn.pressed.connect(_on_save)
	footer.add_child(save_btn)

	var close_btn := Button.new()
	close_btn.name = "CloseSettingsButton"
	close_btn.text = "Close (Esc)"
	close_btn.custom_minimum_size = Vector2(110, 36)
	close_btn.pressed.connect(close_self)
	footer.add_child(close_btn)


func _make_tab_vbox(tab_title: String) -> VBoxContainer:
	var scroll := ScrollContainer.new()
	scroll.name = tab_title
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.custom_minimum_size = Vector2(0, 260)
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_tabs.add_child(scroll)

	var margin := MarginContainer.new()
	margin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_top", 10)
	margin.add_theme_constant_override("margin_bottom", 10)
	scroll.add_child(margin)

	var vb := VBoxContainer.new()
	vb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vb.add_theme_constant_override("separation", 8)
	margin.add_child(vb)
	return vb


func _build_core_tab() -> void:
	var vb := _make_tab_vbox("Core Game")
	for sec in CORE_SECTIONS:
		var hdr := Label.new()
		hdr.text = "— %s —" % str(sec["section"])
		hdr.add_theme_font_size_override("font_size", 15)
		hdr.add_theme_color_override("font_color", Color(0.75, 0.86, 1.0))
		vb.add_child(hdr)
		for item in sec["items"]:
			vb.add_child(_make_setting_row(item))


func _build_mod_tabs() -> void:
	var ml := get_node_or_null("/root/ModLoader")
	if ml == null or not ml.has_method("get_mod_settings_schemas"):
		return
	var schemas: Array = ml.get_mod_settings_schemas()
	for mod_entry in schemas:
		var mname := str(mod_entry.get("name", mod_entry.get("id", "Mod")))
		var enabled := bool(mod_entry.get("enabled", true))
		var tab_label := mname if enabled else ("%s (Disabled)" % mname)
		var vb := _make_tab_vbox(tab_label)
		var hdr := Label.new()
		hdr.text = "Mod Settings — %s [%s]" % [mname, str(mod_entry.get("id", ""))]
		hdr.add_theme_font_size_override("font_size", 15)
		hdr.add_theme_color_override("font_color", Color(0.95, 0.85, 0.55))
		vb.add_child(hdr)
		for item in mod_entry.get("settings", []):
			if item is Dictionary:
				vb.add_child(_make_setting_row(item))


func _make_setting_row(item: Dictionary) -> HBoxContainer:
	var key := str(item.get("key", ""))
	var stype := str(item.get("type", "string")).to_lower()
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 12)

	var lbl := Label.new()
	lbl.text = str(item.get("label", key))
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.add_theme_font_size_override("font_size", 14)
	if item.has("description"):
		lbl.tooltip_text = str(item["description"])
	row.add_child(lbl)

	if stype == "bool":
		var cb := CheckBox.new()
		cb.name = "Setting_%s" % key.validate_node_name()
		cb.button_pressed = Settings.getb(key, bool(item.get("default", false)))
		row.add_child(cb)
		_widgets[key] = {"type": "bool", "control": cb}
	elif stype == "float" or stype == "int":
		var sp := SpinBox.new()
		sp.name = "Setting_%s" % key.validate_node_name()
		sp.min_value = float(item.get("min", 0.0))
		sp.max_value = float(item.get("max", 10000.0))
		sp.step = float(item.get("step", 1.0 if stype == "int" else 0.25))
		sp.custom_minimum_size = Vector2(130, 0)
		sp.value = float(Settings.geti(key, int(item.get("default", 0)))) if stype == "int" \
				else Settings.getf(key, float(item.get("default", 0.0)))
		row.add_child(sp)
		_widgets[key] = {"type": stype, "control": sp}
	elif stype == "enum":
		var opt := OptionButton.new()
		opt.name = "Setting_%s" % key.validate_node_name()
		opt.custom_minimum_size = Vector2(150, 0)
		var opts: Array = item.get("options", [])
		var cur := Settings.gets(key, str(item.get("default", "")))
		var sel := 0
		for i in opts.size():
			var ov := str(opts[i])
			opt.add_item(ov, i)
			if ov == cur:
				sel = i
		if opt.item_count > 0:
			opt.selected = sel
		row.add_child(opt)
		_widgets[key] = {"type": "enum", "control": opt, "options": opts}
	else:
		var le := LineEdit.new()
		le.name = "Setting_%s" % key.validate_node_name()
		le.custom_minimum_size = Vector2(180, 0)
		le.text = Settings.gets(key, str(item.get("default", "")))
		row.add_child(le)
		_widgets[key] = {"type": "string", "control": le}

	return row


func _on_save() -> void:
	var overrides := {}
	for key in _widgets.keys():
		var w: Dictionary = _widgets[key]
		var stype := str(w["type"])
		var ctrl = w["control"]
		var val: Variant
		if stype == "bool":
			val = (ctrl as CheckBox).button_pressed
		elif stype == "int":
			val = int(roundf((ctrl as SpinBox).value))
		elif stype == "float":
			val = float((ctrl as SpinBox).value)
		elif stype == "enum":
			var opts: Array = w.get("options", [])
			var idx := (ctrl as OptionButton).selected
			val = str(opts[idx]) if (idx >= 0 and idx < opts.size()) else ""
		else:
			val = (ctrl as LineEdit).text
		Settings._set_nested(overrides, str(key), val)
	if Settings.save_user_settings(overrides):
		_status_lbl.text = "Settings saved to user://settings.json!"
		settings_saved.emit()
	else:
		_status_lbl.text = "Failed to save settings."


func _on_reset() -> void:
	Settings.reset_user_settings()
	for c in _tabs.get_children():
		_tabs.remove_child(c)
		c.queue_free()
	_widgets.clear()
	_build_core_tab()
	_build_mod_tabs()
	_status_lbl.text = "Reset all settings to defaults."
	settings_saved.emit()


func close_self() -> void:
	closed.emit()
	queue_free()
