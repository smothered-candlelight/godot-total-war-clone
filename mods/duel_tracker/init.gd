extends RefCounted

# ---------------------------------------------------------------------------
# Duel Notifier & Camera Jump Mod (`mods/duel_tracker/`).
#
# Hooks into `duel_started` & `duel_ended` (both Standard & Mega-Sim battles):
#   * Pops a gold top-center notification banner with a one-click Jump button
#     whenever a duel begins, and announces duel outcomes when resolved.
#   * Displays a compact collapsible top-left "⚔ Duels" panel listing every
#     active 1v1 duel with live HP% and one-click camera focus.
#   * Press `U` (or click "Next (U)") to cycle the camera across active duels.
#   * Optional smooth camera follow cancels automatically on any manual WASD/ZX
#     camera input so it never fights the player.
# ---------------------------------------------------------------------------

var _show_panel := true
var _show_toasts := true
var _cam_dist := 11.5
var _cam_height := 5.5
var _follow_enabled := true

var _mgr = null
var _panel: PanelContainer = null
var _hdr_lbl: Label = null
var _rows_vb: VBoxContainer = null
var _last_lbl: Label = null
var _follow_btn: Button = null
var _toast_panel: PanelContainer = null
var _toast_lbl: Label = null
var _toast_jump_btn: Button = null
var _toast_timer := 0.0
var _toast_duel_id := -1

var _cycle_idx := 0
var _following_duel_id := -1
var _last_outcome_text := ""
var _duels_seen := 0
var _cached_duels: Array = []


func mod_init(api) -> void:
	_reload_settings(api)
	api.register_hook("battle_init", func(ctx):
		_reload_settings(api)
		_mgr = ctx.get("mgr", null)
		_reset_ui_refs()
		if _mgr != null:
			_ensure_ui(_mgr)
	)
	api.register_hook("duel_started", func(ctx):
		_duels_seen += 1
		var did := int(ctx.get("duel_id", -1))
		var na := str(ctx.get("name_a", "Ally"))
		var nb := str(ctx.get("name_b", "Enemy"))
		if _show_toasts:
			_show_banner("⚔ DUEL: %s  vs  %s" % [na, nb], did, Color(1.0, 0.88, 0.42), 4.5)
		_refresh_panel()
	)
	api.register_hook("duel_ended", func(ctx):
		var did := int(ctx.get("duel_id", -1))
		if did == _following_duel_id:
			_following_duel_id = -1
		var wn := str(ctx.get("winner_name", ""))
		var ln := str(ctx.get("loser_name", ""))
		var out := str(ctx.get("outcome", "ended"))
		if not wn.is_empty() and not ln.is_empty():
			_last_outcome_text = "%s beat %s (%s)" % [wn, ln, out]
			if _show_toasts:
				_show_banner("🏆 Duel Ended: %s defeated %s (%s)" % [wn, ln, out], -1, Color(0.75, 0.96, 0.78), 3.0)
		elif out == "disengaged":
			_last_outcome_text = "Duel disengaged"
		else:
			_last_outcome_text = "Mutual fall (%s)" % out
		_refresh_panel()
	)
	api.register_hud_button({
		"id": "duel_tracker_toggle",
		"label": "⚔ Duels",
		"dock": "bottom",
		"tooltip": "Show / hide Active Duels panel (Press U to jump camera to an ongoing duel)",
		"callback": func(mgr):
			_show_panel = not _show_panel
			_ensure_ui(mgr)
			if _panel != null and is_instance_valid(_panel):
				_panel.visible = _show_panel
	})


func _reload_settings(api) -> void:
	_show_panel = bool(api.get_setting("mods.duel_tracker.show_panel", true))
	_show_toasts = bool(api.get_setting("mods.duel_tracker.show_toasts", true))
	_cam_dist = clampf(float(api.get_setting("mods.duel_tracker.camera_dist", 11.5)), 5.0, 30.0)
	_cam_height = clampf(float(api.get_setting("mods.duel_tracker.camera_height", 5.5)), 2.0, 18.0)
	_follow_enabled = bool(api.get_setting("mods.duel_tracker.follow_on_jump", true))


func _reset_ui_refs() -> void:
	_panel = null
	_hdr_lbl = null
	_rows_vb = null
	_last_lbl = null
	_follow_btn = null
	_toast_panel = null
	_toast_lbl = null
	_toast_jump_btn = null
	_toast_timer = 0.0
	_toast_duel_id = -1
	_following_duel_id = -1
	_cycle_idx = 0
	_duels_seen = 0
	_last_outcome_text = ""
	_cached_duels = []


func _ensure_ui(mgr) -> void:
	if mgr == null or mgr.hud == null or mgr.hud.ui_layer == null:
		return
	if _panel != null and is_instance_valid(_panel):
		_panel.visible = _show_panel
		return

	# --- 1. Compact Active Duels Panel (top-right, beside Units/Squads pane — zero overlap!) ---
	var panel := PanelContainer.new()
	panel.name = "DuelTrackerPanel"
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.06, 0.08, 0.13, 0.90)
	sb.border_color = Color(0.88, 0.72, 0.28, 0.94)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(7.0)
	panel.add_theme_stylebox_override("panel", sb)
	panel.anchor_left = 1.0
	panel.anchor_right = 1.0
	panel.anchor_top = 0.0
	panel.anchor_bottom = 0.0
	panel.offset_left = -556.0
	panel.offset_right = -266.0
	panel.offset_top = 12.0
	panel.visible = _show_panel

	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 4)
	panel.add_child(vb)

	var top_row := HBoxContainer.new()
	top_row.add_theme_constant_override("separation", 6)
	vb.add_child(top_row)

	_hdr_lbl = Label.new()
	_hdr_lbl.name = "DuelHeaderLabel"
	_hdr_lbl.text = "⚔ Duels: 0"
	_hdr_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_hdr_lbl.add_theme_font_size_override("font_size", 13)
	_hdr_lbl.add_theme_color_override("font_color", Color(1.0, 0.88, 0.45))
	top_row.add_child(_hdr_lbl)

	var next_btn := Button.new()
	next_btn.name = "JumpNextDuelButton"
	next_btn.text = "Next (U)"
	next_btn.tooltip_text = "Jump camera to the next ongoing duel (Hotkey: U)"
	next_btn.add_theme_font_size_override("font_size", 11)
	next_btn.pressed.connect(jump_next_duel)
	top_row.add_child(next_btn)

	_follow_btn = Button.new()
	_follow_btn.name = "FollowDuelToggle"
	_follow_btn.text = "Follow"
	_follow_btn.toggle_mode = true
	_follow_btn.button_pressed = _follow_enabled
	_follow_btn.tooltip_text = "Smoothly track the watched duel until you move the camera manually"
	_follow_btn.add_theme_font_size_override("font_size", 11)
	_follow_btn.toggled.connect(func(on: bool):
		_follow_enabled = on
		if not on:
			_following_duel_id = -1
	)
	top_row.add_child(_follow_btn)

	_rows_vb = VBoxContainer.new()
	_rows_vb.name = "DuelRowsContainer"
	_rows_vb.add_theme_constant_override("separation", 3)
	vb.add_child(_rows_vb)

	_last_lbl = Label.new()
	_last_lbl.name = "DuelLastOutcomeLabel"
	_last_lbl.text = "No active duels yet — melee clashes trigger 1v1 duels."
	_last_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_last_lbl.add_theme_font_size_override("font_size", 11)
	_last_lbl.add_theme_color_override("font_color", Color(0.72, 0.78, 0.86))
	vb.add_child(_last_lbl)

	mgr.hud.ui_layer.add_child(panel)
	_panel = panel

	# --- 2. Top-Center Duel Notification Banner ---
	var toast := PanelContainer.new()
	toast.name = "DuelToastBanner"
	var tsb := StyleBoxFlat.new()
	tsb.bg_color = Color(0.11, 0.09, 0.04, 0.92)
	tsb.border_color = Color(1.0, 0.82, 0.25, 0.98)
	tsb.set_border_width_all(2)
	tsb.set_content_margin_all(8.0)
	toast.add_theme_stylebox_override("panel", tsb)
	toast.visible = false
	toast.anchor_left = 0.5
	toast.anchor_right = 0.5
	toast.anchor_top = 1.0
	toast.anchor_bottom = 1.0
	toast.offset_left = -240.0
	toast.offset_right = 240.0
	toast.offset_top = -106.0
	toast.offset_bottom = -62.0

	var thb := HBoxContainer.new()
	thb.add_theme_constant_override("separation", 10)
	toast.add_child(thb)

	_toast_lbl = Label.new()
	_toast_lbl.name = "DuelToastLabel"
	_toast_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_toast_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_toast_lbl.add_theme_font_size_override("font_size", 14)
	_toast_lbl.add_theme_color_override("font_color", Color(1.0, 0.92, 0.55))
	thb.add_child(_toast_lbl)

	_toast_jump_btn = Button.new()
	_toast_jump_btn.name = "DuelToastJumpButton"
	_toast_jump_btn.text = "👁 View (U)"
	_toast_jump_btn.pressed.connect(func():
		if _toast_duel_id >= 0:
			jump_to_duel_id(_toast_duel_id)
		else:
			jump_next_duel()
	)
	thb.add_child(_toast_jump_btn)

	mgr.hud.ui_layer.add_child(toast)
	_toast_panel = toast

	# --- 3. Lightweight Ticker + Hotkey `U` + Smooth Camera Follow ---
	var tick_script := GDScript.new()
	tick_script.source_code = """extends Node
var owner_mod = null
var _ui_t := 0.0
func _unhandled_input(event: InputEvent) -> void:
	if owner_mod == null:
		return
	var k := event as InputEventKey
	if k != null and k.pressed and not k.echo and k.keycode == KEY_U and not k.ctrl_pressed and not k.alt_pressed:
		owner_mod.jump_next_duel()
		get_viewport().set_input_as_handled()
func _process(delta: float) -> void:
	if owner_mod == null:
		return
	owner_mod._on_frame(delta)
	_ui_t -= delta
	if _ui_t <= 0.0:
		_ui_t = 0.25
		owner_mod._refresh_panel()
"""
	tick_script.reload()
	var ticker := Node.new()
	ticker.name = "DuelTrackerTicker"
	ticker.set_script(tick_script)
	ticker.owner_mod = self
	panel.add_child(ticker)
	_refresh_panel()


func _show_banner(msg: String, duel_id: int, col: Color, duration: float) -> void:
	if _toast_panel == null or not is_instance_valid(_toast_panel):
		return
	_toast_lbl.text = msg
	_toast_lbl.add_theme_color_override("font_color", col)
	_toast_duel_id = duel_id
	_toast_jump_btn.visible = (duel_id >= 0)
	_toast_timer = duration
	_toast_panel.visible = true


func _on_frame(delta: float) -> void:
	if _toast_timer > 0.0:
		_toast_timer -= delta
		if _toast_timer <= 0.0 and _toast_panel != null and is_instance_valid(_toast_panel):
			_toast_panel.visible = false

	# Smoothly track the followed duel until the user takes manual camera control.
	if _following_duel_id >= 0 and _follow_enabled and _mgr != null and is_instance_valid(_mgr):
		if Input.is_action_pressed("camera_forward") or Input.is_action_pressed("camera_backward") \
				or Input.is_action_pressed("camera_left") or Input.is_action_pressed("camera_right") \
				or Input.is_action_pressed("camera_up") or Input.is_action_pressed("camera_down"):
			_following_duel_id = -1
			return
		var info := _find_duel_by_id(_following_duel_id)
		if info.is_empty():
			_following_duel_id = -1
			return
		var cam: Camera3D = _mgr.get_viewport().get_camera_3d()
		if cam != null:
			var center: Vector3 = info["center"]
			var back := cam.global_basis.z
			back.y = 0.0
			back = back.normalized() if back.length_squared() > 0.001 else Vector3(0.0, 0.0, 1.0)
			var want := center + back * _cam_dist + Vector3(0.0, _cam_height, 0.0)
			var gw: Node = _mgr.get_node_or_null("/root/GameWorld")
			if gw != null and gw.has_method("height_at"):
				want.y = maxf(want.y, float(gw.height_at(want.x, want.z)) + 1.4)
			var k := clampf(delta * 5.0, 0.0, 1.0)
			cam.look_at_from_position(cam.global_position.lerp(want, k), center + Vector3(0.0, 1.1, 0.0), Vector3.UP)


func _refresh_panel() -> void:
	if _mgr == null or not is_instance_valid(_mgr):
		return
	if _mgr.has_method("get_active_duels_info"):
		_cached_duels = _mgr.get_active_duels_info()
	else:
		_cached_duels = []
	if _hdr_lbl == null or not is_instance_valid(_hdr_lbl):
		return
	var total_started := int(_mgr.duel_mgr.duels_started) if ("duel_mgr" in _mgr and _mgr.duel_mgr != null) else _duels_seen
	_hdr_lbl.text = "⚔ Duels: %d  (Total: %d)" % [_cached_duels.size(), total_started]

	if _rows_vb != null and is_instance_valid(_rows_vb):
		for c in _rows_vb.get_children():
			_rows_vb.remove_child(c)
			c.queue_free()
		var shown := mini(_cached_duels.size(), 8)
		for i in shown:
			var d: Dictionary = _cached_duels[i]
			var did := int(d["id"])
			var row_btn := Button.new()
			row_btn.name = "DuelRow_%d" % did
			row_btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
			row_btn.add_theme_font_size_override("font_size", 11)
			var mark := "★ " if did == _following_duel_id else "👁 "
			row_btn.text = "%s%s (%d%%) vs %s (%d%%)" % [
				mark,
				str(d["name_a"]), int(roundf(float(d["hp_a"]) * 100.0)),
				str(d["name_b"]), int(roundf(float(d["hp_b"]) * 100.0)),
			]
			row_btn.tooltip_text = "Click to jump camera to this duel (%.0fs elapsed)" % float(d["elapsed"])
			row_btn.pressed.connect(func(): jump_to_duel_id(did))
			_rows_vb.add_child(row_btn)

	if _last_lbl != null and is_instance_valid(_last_lbl):
		if not _last_outcome_text.is_empty():
			_last_lbl.text = "Last: " + _last_outcome_text
		elif _cached_duels.is_empty():
			_last_lbl.text = "Waiting for melee clash (Press U to jump when active)"
		else:
			_last_lbl.text = "Click a duel or press U to jump & watch!"


func _find_duel_by_id(duel_id: int) -> Dictionary:
	if _mgr != null and is_instance_valid(_mgr) and _mgr.has_method("get_active_duels_info"):
		_cached_duels = _mgr.get_active_duels_info()
	for d in _cached_duels:
		if int(d.get("id", -1)) == duel_id:
			return d
	return {}


func jump_to_duel_id(duel_id: int) -> bool:
	if _mgr == null or not is_instance_valid(_mgr):
		return false
	var d := _find_duel_by_id(duel_id)
	if d.is_empty():
		return false
	if _mgr.has_method("focus_camera_on_world"):
		_mgr.focus_camera_on_world(d["center"] as Vector3, _cam_dist, _cam_height)
	_following_duel_id = duel_id if _follow_enabled else -1
	_refresh_panel()
	return true


func jump_next_duel() -> bool:
	if _mgr == null or not is_instance_valid(_mgr):
		return false
	if _mgr.has_method("get_active_duels_info"):
		_cached_duels = _mgr.get_active_duels_info()
	if _cached_duels.is_empty():
		if _show_toasts:
			_show_banner("No active duels right now", -1, Color(0.80, 0.85, 0.92), 1.8)
		return false
	_cycle_idx = _cycle_idx % _cached_duels.size()
	var target: Dictionary = _cached_duels[_cycle_idx]
	_cycle_idx = (_cycle_idx + 1) % _cached_duels.size()
	return jump_to_duel_id(int(target["id"]))
