extends RefCounted

# Live FPS & Performance Counter mod (Luanti-style scripted mod pack).
# Adds a toggleable "FPS" HUD button and an always-updating top-left/dock
# performance badge showing FPS, frame time (ms), living units, and RAM (MB).

var _visible := true
var _show_ram := true
var _panel: PanelContainer = null
var _label: Label = null
var _mgr = null
var _ticker: Node = null


func mod_init(api) -> void:
	_visible = bool(api.get_setting("mods.fps_counter.show_on_start", true))
	_show_ram = bool(api.get_setting("mods.fps_counter.show_ram", true))
	api.register_hook("battle_init", func(ctx):
		_mgr = ctx.get("mgr", null)
		_panel = null
		_label = null
		_ticker = null
		if _mgr != null:
			_ensure_ui(_mgr)
	)
	api.register_hud_button({
		"id": "fps_counter_toggle",
		"label": "FPS",
		"dock": "bottom",
		"tooltip": "Show / hide live FPS & performance counter",
		"callback": func(mgr):
			_visible = not _visible
			_ensure_ui(mgr)
			if _panel != null and is_instance_valid(_panel):
				_panel.visible = _visible
	})


func _ensure_ui(mgr) -> void:
	if mgr == null or mgr.hud == null or mgr.hud.ui_layer == null:
		return
	if _panel != null and is_instance_valid(_panel):
		_panel.visible = _visible
		return
	var panel := PanelContainer.new()
	panel.name = "FpsCounterOverlay"
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.04, 0.07, 0.11, 0.84)
	sb.border_color = Color(0.35, 0.82, 0.55, 0.9)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(6.0)
	panel.add_theme_stylebox_override("panel", sb)

	var lbl := Label.new()
	lbl.name = "FpsCounterLabel"
	lbl.add_theme_font_size_override("font_size", 13)
	lbl.add_theme_color_override("font_color", Color(0.65, 1.0, 0.72))
	lbl.text = "FPS: --"
	panel.add_child(lbl)

	mgr.hud.ui_layer.add_child(panel)
	panel.position = Vector2(16.0, 56.0)
	panel.visible = _visible
	_panel = panel
	_label = lbl

	# Attach a tiny lightweight Node so FPS still updates during Deployment/Pause!
	var tick_script := GDScript.new()
	tick_script.source_code = """extends Node
var owner_mod = null
var _t := 0.0
func _process(delta: float) -> void:
	_t -= delta
	if _t <= 0.0:
		_t = 0.25
		if owner_mod != null:
			owner_mod._refresh(delta)
"""
	tick_script.reload()
	var ticker := Node.new()
	ticker.name = "FpsCounterTicker"
	ticker.set_script(tick_script)
	ticker.owner_mod = self
	panel.add_child(ticker)
	_ticker = ticker
	_refresh(0.016)


func _refresh(delta: float) -> void:
	if _label == null or not is_instance_valid(_label) or not _visible:
		return
	var fps := int(Engine.get_frames_per_second())
	var frame_ms := Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
	if frame_ms <= 0.001:
		frame_ms = delta * 1000.0
	var mem_mb := float(OS.get_static_memory_usage()) / (1024.0 * 1024.0)
	var units_n := 0
	if _mgr != null and is_instance_valid(_mgr):
		units_n = _mgr.get_unit_count() if _mgr.has_method("get_unit_count") else _mgr._all_units.size()
	if _show_ram:
		_label.text = "FPS: %d  (%.1f ms) | Units: %d | Mem: %.0f MB" % [
			fps, frame_ms, units_n, mem_mb
		]
	else:
		_label.text = "FPS: %d  (%.1f ms) | Units: %d" % [fps, frame_ms, units_n]
	if fps < 25:
		_label.add_theme_color_override("font_color", Color(1.0, 0.45, 0.4))
	elif fps < 45:
		_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.4))
	else:
		_label.add_theme_color_override("font_color", Color(0.65, 1.0, 0.72))
