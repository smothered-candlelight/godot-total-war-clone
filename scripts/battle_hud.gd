class_name BattleHud
extends RefCounted

# ---------------------------------------------------------------------------
# Battle HUD & overlay builder (extracted from BattleManager in Phase 14.1).
#
# Owns all screen-space UI construction, layout, and refreshing for a battle:
#   * top-left army counter (`status_label`) + transient toast (`toast_label`)
#   * F8 help overlay & toggle button
#   * bottom-left battle speed bar (pause, presets, slider)
#   * selection drag rectangle + RMB move/line preview lines
#   * top-right unit/squad panel, volley/snipe toggles, and active ability bar
#   * optional mod-registered HUD buttons bar (Phase 15)
#   * battle-end summary overlay
#
# All interactive callbacks delegate back to `mgr` (BattleManager).
# ---------------------------------------------------------------------------

const Loc := preload("res://scripts/loc.gd")
const Settings := preload("res://scripts/settings.gd")
const UnitData := preload("res://scripts/unit_data.gd")

const PANE_TITLE_NAME := "PaneTitle"
const PANE_TOGGLE_NAME := "RangedOrderToggle"
const PANE_SNIPE_TOGGLE_NAME := "SnipeToggle"
const PANE_ABILITY_NAME := "AbilityBar"
const PANE_MOD_BAR_NAME := "ModHudBar"

const PANE_SELECTED_PREFIX := "\u25b6 " # ▶
const PANE_GROUP_COLOR := Color(0.55, 0.75, 1.0)
const PANE_SQUAD_COLOR := Color(0.95, 0.8, 0.4)
const PANE_PLAIN_TEXT := Color(0.86, 0.88, 0.92)
const TOAST_DURATION := 3.5
# Cap loose ungrouped rows in the right pane so 1,000+ ungrouped units never
# choke Godot's VBoxContainer layout (squads always show as 1 compact row each).
const MAX_LOOSE_ROWS := 150

static var _style_cache := {} # String key -> [normal StyleBoxFlat, hover StyleBoxFlat]
var _last_pane_sig := ""
var _unit_rows_map := {} # instance_id -> Button
var _squad_rows_map := {} # sid -> Button

var mgr = null
var ui_layer: CanvasLayer
var status_label: Label
var toast_label: Label
var toast_timer := 0.0
var help_panel: PanelContainer
var help_btn: Button
var speed_bar: HBoxContainer
var pause_btn: Button
var speed_slider: HSlider
var speed_lbl: Label
var time_label: Label
var phase_bar: HBoxContainer
var start_battle_btn: Button
var claim_victory_btn: Button
var retreat_btn: Button
var concede_btn: Button
var concede_dialog: ConfirmationDialog
var drag_fill: Polygon2D
var drag_border: Line2D
var preview_root: Node2D
var pane_panel: PanelContainer
var pane_scroll: ScrollContainer
var pane: VBoxContainer
var pane_drag_fill: Polygon2D
var pane_drag_border: Line2D
var ranged_toggle: Button
var snipe_toggle: Button
var ability_bar: VBoxContainer
var mod_bar: HBoxContainer
var mod_docks := {} # "top" | "bottom" | "left" | "right" -> BoxContainer
var end_panel = null


func build(p_mgr) -> void:
	mgr = p_mgr
	ui_layer = CanvasLayer.new()
	mgr.add_child(ui_layer)

	status_label = Label.new()
	status_label.position = Vector2(16, 12)
	status_label.add_theme_font_size_override("font_size", 18)
	status_label.text = ""
	ui_layer.add_child(status_label)

	# Transient notifications live on their own label so _physics_process never
	# wipes them out.
	toast_label = Label.new()
	toast_label.name = "ToastLabel"
	toast_label.position = Vector2(16, 36)
	toast_label.add_theme_font_size_override("font_size", 14)
	toast_label.add_theme_color_override("font_color", Color(0.95, 0.9, 0.55))
	toast_label.text = ""
	ui_layer.add_child(toast_label)

	var help_style := StyleBoxFlat.new()
	help_style.bg_color = Color(0.04, 0.06, 0.10, 0.85)
	help_style.border_color = Color(0.35, 0.45, 0.6, 0.9)
	help_style.set_border_width_all(1)
	help_style.set_content_margin_all(8.0)
	help_panel = PanelContainer.new()
	help_panel.name = "HelpOverlay"
	help_panel.add_theme_stylebox_override("panel", help_style)
	help_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	ui_layer.add_child(help_panel)
	var help := Label.new()
	help.add_theme_font_size_override("font_size", 13)
	help.modulate = Color(1, 1, 1, 0.9)
	help.text = Loc.t("help_text")
	help_panel.add_child(help)
	help_panel.position = Vector2(16, 60)

	help_btn = Button.new()
	help_btn.name = "HelpToggleButton"
	help_btn.text = Loc.t("help_button_label")
	help_btn.add_theme_font_size_override("font_size", 13)
	help_btn.tooltip_text = Loc.t("help_button_tooltip")
	help_btn.pressed.connect(toggle_help)
	ui_layer.add_child(help_btn)

	_build_speed_bar()
	_build_phase_and_action_bars()
	_build_mod_docks()
	refresh_speed_ui()

	drag_fill = Polygon2D.new()
	drag_fill.color = Color(0.3, 0.8, 1.0, 0.22)
	drag_fill.visible = false
	ui_layer.add_child(drag_fill)
	drag_border = Line2D.new()
	drag_border.width = 2.0
	drag_border.default_color = Color(0.35, 0.85, 1.0, 0.95)
	drag_border.visible = false
	ui_layer.add_child(drag_border)

	preview_root = Node2D.new()
	ui_layer.add_child(preview_root)

	_build_unit_pane()

	pane_drag_fill = Polygon2D.new()
	pane_drag_fill.name = "PaneDragFill"
	pane_drag_fill.color = Color(0.3, 0.85, 1.0, 0.24)
	pane_drag_fill.visible = false
	pane_drag_fill.z_index = 20
	ui_layer.add_child(pane_drag_fill)
	pane_drag_border = Line2D.new()
	pane_drag_border.name = "PaneDragBorder"
	pane_drag_border.width = 2.0
	pane_drag_border.default_color = Color(0.4, 0.9, 1.0, 0.95)
	pane_drag_border.visible = false
	pane_drag_border.z_index = 20
	ui_layer.add_child(pane_drag_border)

	set_focus_free(ui_layer)


func _build_unit_pane() -> void:
	var pane_w := Settings.getf("ui.pane_width", 236.0)
	var pane_h := Settings.getf("ui.pane_height", 620.0)
	var pane_margin := Settings.getf("ui.pane_margin", 16.0)
	pane_panel = PanelContainer.new()
	ui_layer.add_child(pane_panel)
	pane_panel.anchor_left = 1.0
	pane_panel.anchor_right = 1.0
	pane_panel.anchor_top = 0.0
	pane_panel.anchor_bottom = 0.0
	pane_panel.offset_left = -(pane_w + pane_margin)
	pane_panel.offset_right = -pane_margin
	pane_panel.offset_top = pane_margin
	pane_panel.offset_bottom = pane_margin + pane_h
	var pane_style := StyleBoxFlat.new()
	pane_style.bg_color = Color(0.07, 0.09, 0.13, 0.82)
	pane_style.border_color = Color(0.35, 0.45, 0.6, 0.9)
	pane_style.set_border_width_all(1)
	pane_style.set_content_margin_all(6.0)
	pane_panel.add_theme_stylebox_override("panel", pane_style)
	pane_panel.clip_contents = true
	mgr.get_viewport().size_changed.connect(layout_pane)

	var pane_body := VBoxContainer.new()
	pane_body.name = "PaneBody"
	pane_panel.add_child(pane_body)

	var pane_title := Label.new()
	pane_title.name = PANE_TITLE_NAME
	pane_title.text = Loc.t("pane_title")
	pane_title.add_theme_font_size_override("font_size", 11)
	pane_title.add_theme_color_override("font_color", Color(0.7, 0.78, 0.9))
	pane_body.add_child(pane_title)

	ranged_toggle = Button.new()
	ranged_toggle.name = PANE_TOGGLE_NAME
	ranged_toggle.focus_mode = Control.FOCUS_NONE
	ranged_toggle.add_theme_font_size_override("font_size",
			Settings.geti("ui.pane_row_font", 12))
	ranged_toggle.pressed.connect(mgr._on_ranged_toggle)
	pane_body.add_child(ranged_toggle)

	snipe_toggle = Button.new()
	snipe_toggle.name = PANE_SNIPE_TOGGLE_NAME
	snipe_toggle.focus_mode = Control.FOCUS_NONE
	snipe_toggle.add_theme_font_size_override("font_size",
			Settings.geti("ui.pane_row_font", 12))
	snipe_toggle.tooltip_text = Loc.t("toggle_snipe_tooltip")
	snipe_toggle.pressed.connect(mgr._on_snipe_toggle)
	pane_body.add_child(snipe_toggle)

	ability_bar = VBoxContainer.new()
	ability_bar.name = PANE_ABILITY_NAME
	ability_bar.add_theme_constant_override("separation", 3)
	ability_bar.visible = false
	pane_body.add_child(ability_bar)

	update_ranged_toggle()
	update_snipe_toggle()

	pane_scroll = ScrollContainer.new()
	pane_scroll.name = "PaneScroll"
	pane_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	pane_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	var vsb := pane_scroll.get_v_scroll_bar()
	if vsb != null:
		vsb.custom_minimum_size = Vector2(14.0, 0.0)
	pane_body.add_child(pane_scroll)
	pane = VBoxContainer.new()
	pane.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	pane_scroll.add_child(pane)


func layout_pane() -> void:
	if pane_panel == null:
		return
	var pane_w := Settings.getf("ui.pane_width", 236.0)
	var pane_h := Settings.getf("ui.pane_height", 620.0)
	var pane_margin := Settings.getf("ui.pane_margin", 16.0)
	pane_panel.offset_left = -(pane_w + pane_margin)
	pane_panel.offset_right = -pane_margin
	pane_panel.offset_top = pane_margin
	pane_panel.offset_bottom = pane_margin + pane_h
	pane_panel.custom_minimum_size = Vector2(pane_w, pane_h)
	refresh_speed_ui()


static func set_focus_free(node: Node) -> void:
	for c in node.get_children():
		if c is Control:
			(c as Control).focus_mode = Control.FOCUS_NONE
		set_focus_free(c)


func _build_speed_bar() -> void:
	speed_bar = HBoxContainer.new()
	speed_bar.size = Vector2(420, 36)
	ui_layer.add_child(speed_bar)

	pause_btn = Button.new()
	pause_btn.text = Loc.t("speed_pause")
	pause_btn.add_theme_font_size_override("font_size", 13)
	pause_btn.tooltip_text = Loc.t("speed_pause_tooltip")
	pause_btn.pressed.connect(mgr._toggle_pause)
	speed_bar.add_child(pause_btn)

	for preset in [0.5, 1.0, 2.0]:
		var b := Button.new()
		b.text = fmt_speed(float(preset))
		b.add_theme_font_size_override("font_size", 13)
		b.pressed.connect(mgr._set_speed.bind(float(preset)))
		speed_bar.add_child(b)

	speed_slider = HSlider.new()
	speed_slider.min_value = mgr.speed_min
	speed_slider.max_value = mgr.speed_max
	speed_slider.step = 0.25
	speed_slider.value = mgr.battle_speed
	speed_slider.custom_minimum_size = Vector2(140, 0)
	speed_slider.tooltip_text = Loc.t("speed_slider_tooltip")
	speed_slider.value_changed.connect(mgr._on_speed_slider)
	speed_bar.add_child(speed_slider)

	speed_lbl = Label.new()
	speed_lbl.text = "1\u00d7"
	speed_lbl.add_theme_font_size_override("font_size", 14)
	speed_lbl.custom_minimum_size = Vector2(44, 0)
	speed_bar.add_child(speed_lbl)
	refresh_speed_ui()


func _build_phase_and_action_bars() -> void:
	phase_bar = HBoxContainer.new()
	phase_bar.name = "BattlePhaseBar"
	phase_bar.add_theme_constant_override("separation", 10)
	ui_layer.add_child(phase_bar)

	time_label = Label.new()
	time_label.name = "TimeOfDayLabel"
	time_label.add_theme_font_size_override("font_size", 14)
	time_label.add_theme_color_override("font_color", Color(0.95, 0.92, 0.72))
	time_label.text = ""
	phase_bar.add_child(time_label)

	start_battle_btn = Button.new()
	start_battle_btn.name = "StartBattleButton"
	start_battle_btn.text = Loc.t("btn_start_battle")
	start_battle_btn.add_theme_font_size_override("font_size", 16)
	var ssb := StyleBoxFlat.new()
	ssb.bg_color = Color(0.14, 0.45, 0.22, 0.96)
	ssb.border_color = Color(0.55, 0.95, 0.65)
	ssb.set_border_width_all(2)
	ssb.set_content_margin_all(6.0)
	start_battle_btn.add_theme_stylebox_override("normal", ssb)
	start_battle_btn.add_theme_color_override("font_color", Color.WHITE)
	start_battle_btn.visible = false
	start_battle_btn.pressed.connect(mgr.start_battle)
	phase_bar.add_child(start_battle_btn)

	claim_victory_btn = Button.new()
	claim_victory_btn.name = "ClaimVictoryButton"
	claim_victory_btn.text = Loc.t("btn_claim_victory")
	claim_victory_btn.add_theme_font_size_override("font_size", 15)
	var csb := StyleBoxFlat.new()
	csb.bg_color = Color(0.52, 0.40, 0.08, 0.96)
	csb.border_color = Color(1.0, 0.88, 0.3)
	csb.set_border_width_all(2)
	csb.set_content_margin_all(6.0)
	claim_victory_btn.add_theme_stylebox_override("normal", csb)
	claim_victory_btn.add_theme_color_override("font_color", Color.WHITE)
	claim_victory_btn.visible = false
	claim_victory_btn.pressed.connect(mgr.claim_victory)
	phase_bar.add_child(claim_victory_btn)

	retreat_btn = Button.new()
	retreat_btn.name = "RetreatButton"
	retreat_btn.text = Loc.t("btn_retreat")
	retreat_btn.add_theme_font_size_override("font_size", 13)
	retreat_btn.pressed.connect(mgr._retreat_selected)
	speed_bar.add_child(retreat_btn)

	concede_btn = Button.new()
	concede_btn.name = "ConcedeButton"
	concede_btn.text = Loc.t("btn_concede")
	concede_btn.add_theme_font_size_override("font_size", 13)
	concede_btn.pressed.connect(show_concede_dialog)
	speed_bar.add_child(concede_btn)

	concede_dialog = ConfirmationDialog.new()
	concede_dialog.name = "ConcedeDialog"
	concede_dialog.title = Loc.t("concede_confirm_title")
	concede_dialog.dialog_text = Loc.t("concede_confirm_body")
	concede_dialog.ok_button_text = Loc.t("concede_confirm_yes")
	concede_dialog.cancel_button_text = Loc.t("concede_confirm_no")
	concede_dialog.confirmed.connect(mgr.concede_battle)
	ui_layer.add_child(concede_dialog)


func show_concede_dialog() -> void:
	if mgr == null or mgr.battle_over or concede_dialog == null:
		return
	concede_dialog.popup_centered()


func refresh_phase_ui(phase: int) -> void:
	var is_deploy: bool = phase == int(mgr.BattlePhase.DEPLOYMENT)
	var is_pending: bool = phase == int(mgr.BattlePhase.VICTORY_PENDING)
	var is_ended: bool = phase == int(mgr.BattlePhase.ENDED)
	if start_battle_btn != null:
		start_battle_btn.visible = is_deploy
	if claim_victory_btn != null:
		claim_victory_btn.visible = is_pending
	if retreat_btn != null:
		retreat_btn.visible = not is_deploy and not is_ended
	if concede_btn != null:
		concede_btn.visible = not is_ended


func refresh_time_ui(elapsed_sec: float, limit_sec: float) -> void:
	if time_label == null:
		return
	# Map battle progress onto a realistic afternoon -> nightfall clock (14:00 -> 20:00).
	var start_min := 14 * 60
	var cur_min := start_min + int(elapsed_sec / maxf(limit_sec, 60.0) * 360.0) if limit_sec > 0.0 \
			else start_min + int(elapsed_sec / 2.0)
	var hh := (cur_min / 60) % 24
	var mm := cur_min % 60
	if limit_sec > 0.0:
		var rem := maxf(limit_sec - elapsed_sec, 0.0)
		time_label.text = Loc.t("hud_time_fmt", [hh, mm, int(rem / 60.0), int(fmod(rem, 60.0))])
		if rem <= 60.0:
			time_label.add_theme_color_override("font_color", Color(1.0, 0.55, 0.35))
		else:
			time_label.add_theme_color_override("font_color", Color(0.95, 0.92, 0.72))
	else:
		time_label.text = Loc.t("hud_time_unlimited", [hh, mm])


static func fmt_speed(v: float) -> String:
	return str(snappedf(v, 0.25)) + "\u00d7"


func toggle_help() -> void:
	if help_panel != null:
		help_panel.visible = not help_panel.visible


func show_status(msg: String) -> void:
	if toast_label != null:
		toast_label.text = msg
		toast_timer = TOAST_DURATION


func tick_toast(delta: float) -> void:
	if toast_timer > 0.0:
		toast_timer -= delta
		if toast_timer <= 0.0 and toast_label != null:
			toast_label.text = ""


func refresh_speed_ui() -> void:
	if speed_slider != null:
		speed_slider.value = mgr.battle_speed
	if speed_lbl != null:
		speed_lbl.text = Loc.t("speed_paused_lbl") if mgr.battle_paused else fmt_speed(mgr.battle_speed)
	if pause_btn != null:
		pause_btn.text = Loc.t("speed_play") if mgr.battle_paused else Loc.t("speed_pause")
	var vp = mgr.get_viewport()
	if vp == null:
		return
	var sz: Vector2 = vp.get_visible_rect().size
	if speed_bar != null:
		speed_bar.position = Vector2(16, maxf(sz.y - 52.0, 8.0))
	if help_btn != null:
		help_btn.position = Vector2(16, maxf(sz.y - 92.0, 8.0))
	if phase_bar != null:
		var pw := maxf(phase_bar.get_combined_minimum_size().x, 260.0)
		var pane_w := Settings.getf("ui.pane_width", 236.0)
		var center_x := clampf((sz.x - pane_w - pw) * 0.5, 280.0, maxf(sz.x - pane_w - pw - 24.0, 280.0))
		phase_bar.position = Vector2(center_x, 12.0)
	layout_mod_docks()


func _build_mod_docks() -> void:
	# Dedicated screen-edge containers for mod-registered HUD buttons so mods
	# never have to guess arbitrary pixel coordinates:
	#   "bottom" (default, also aliased as `mod_bar`) -> beside Controls (F8)
	#   "top"    -> top edge bar (between army counts and unit panel)
	#   "left"   -> left edge vertical column
	#   "right"  -> right edge vertical column (just left of the unit panel)
	var bottom := HBoxContainer.new()
	bottom.name = PANE_MOD_BAR_NAME
	bottom.add_theme_constant_override("separation", 6)
	ui_layer.add_child(bottom)

	var top := HBoxContainer.new()
	top.name = "ModDockTop"
	top.add_theme_constant_override("separation", 6)
	ui_layer.add_child(top)

	var left := VBoxContainer.new()
	left.name = "ModDockLeft"
	left.add_theme_constant_override("separation", 6)
	ui_layer.add_child(left)

	var right := VBoxContainer.new()
	right.name = "ModDockRight"
	right.add_theme_constant_override("separation", 6)
	ui_layer.add_child(right)

	mod_docks = {
		"bottom": bottom,
		"top": top,
		"left": left,
		"right": right,
	}
	mod_bar = bottom
	rebuild_mod_buttons()


func get_mod_dock(edge: String = "bottom") -> BoxContainer:
	var key := edge.strip_edges().to_lower()
	if mod_docks.has(key):
		return mod_docks[key] as BoxContainer
	return mod_bar


func layout_mod_docks() -> void:
	if mgr == null or mod_docks.is_empty():
		return
	var vp = mgr.get_viewport()
	if vp == null:
		return
	var sz: Vector2 = vp.get_visible_rect().size
	var pane_w := Settings.getf("ui.pane_width", 236.0)
	var pane_margin := Settings.getf("ui.pane_margin", 16.0)
	var help_right := 152.0
	if help_btn != null:
		help_right = help_btn.position.x + maxf(help_btn.get_combined_minimum_size().x, 128.0) + 8.0
	if mod_docks.has("bottom"):
		(mod_docks["bottom"] as Control).position = Vector2(help_right, maxf(sz.y - 92.0, 8.0))
	if mod_docks.has("top"):
		(mod_docks["top"] as Control).position = Vector2(260.0, 12.0)
	if mod_docks.has("left"):
		(mod_docks["left"] as Control).position = Vector2(16.0, 140.0)
	if mod_docks.has("right"):
		var rctrl := mod_docks["right"] as Control
		var rw := maxf(rctrl.get_combined_minimum_size().x, 96.0)
		rctrl.position = Vector2(maxf(sz.x - pane_w - pane_margin - rw - 12.0, 260.0), pane_margin)


func rebuild_mod_buttons() -> void:
	if mod_docks.is_empty() or mgr == null:
		return
	for dock in mod_docks.values():
		for c in (dock as Node).get_children():
			(dock as Node).remove_child(c)
			c.free()
	var ml = mgr.get_node_or_null("/root/ModLoader")
	if ml == null or not ml.has_method("get_hud_buttons"):
		return
	for spec in ml.get_hud_buttons():
		if not (spec is Dictionary):
			continue
		var dock_key := str(spec.get("dock", spec.get("edge", "bottom"))).strip_edges().to_lower()
		var target_dock := get_mod_dock(dock_key)
		if target_dock == null:
			continue
		var btn := Button.new()
		btn.name = "ModBtn_%s" % str(spec.get("id", "btn")).validate_node_name()
		btn.text = str(spec.get("label", spec.get("id", "Mod")))
		btn.tooltip_text = str(spec.get("tooltip", ""))
		btn.focus_mode = Control.FOCUS_NONE
		btn.add_theme_font_size_override("font_size", 13)
		var cb = spec.get("callback", null)
		if cb is Callable:
			btn.pressed.connect(func(): (cb as Callable).call(mgr))
		target_dock.add_child(btn)
	layout_mod_docks()


func set_drag_rect(a: Vector2, b: Vector2) -> void:
	var p1 := Vector2(minf(a.x, b.x), minf(a.y, b.y))
	var p2 := Vector2(maxf(a.x, b.x), maxf(a.y, b.y))
	var pts := PackedVector2Array([
		p1, Vector2(p2.x, p1.y), p2, Vector2(p1.x, p2.y)])
	drag_fill.polygon = pts
	pts.append(pts[0])
	drag_border.points = pts


func set_pane_drag_rect(a: Vector2, b: Vector2) -> void:
	if pane_drag_fill == null or pane_drag_border == null:
		return
	var p1 := Vector2(minf(a.x, b.x), minf(a.y, b.y))
	var p2 := Vector2(maxf(a.x, b.x), maxf(a.y, b.y))
	var pts := PackedVector2Array([
		p1, Vector2(p2.x, p1.y), p2, Vector2(p1.x, p2.y)])
	pane_drag_fill.polygon = pts
	pts.append(pts[0])
	pane_drag_border.points = pts
	pane_drag_fill.visible = true
	pane_drag_border.visible = true


func hide_pane_drag_rect() -> void:
	if pane_drag_fill != null:
		pane_drag_fill.visible = false
	if pane_drag_border != null:
		pane_drag_border.visible = false


func clear_order_preview() -> void:
	if preview_root == null:
		return
	for c in preview_root.get_children():
		preview_root.remove_child(c)
		c.queue_free()


func draw_order_preview(cam: Camera3D, col: Color, line_start: Vector3,
		point: Vector3, draw_line: bool, slots: Array) -> void:
	clear_order_preview()
	var gw = mgr.get_node_or_null("/root/GameWorld")
	var has_h: bool = gw != null and gw.has_method("height_at")
	if draw_line:
		var ls := line_start
		var lp := point
		if has_h:
			ls.y = float(gw.height_at(ls.x, ls.z)) + 0.15
			lp.y = float(gw.height_at(lp.x, lp.z)) + 0.15
		var pline := Line2D.new()
		pline.width = 3.0
		pline.default_color = col
		pline.add_point(cam.unproject_position(ls))
		pline.add_point(cam.unproject_position(lp))
		preview_root.add_child(pline)
	# Cap preview box draw nodes to 200 (strided across `slots`) so line-dragging
	# 2,000+ units stays responsive without allocating 2,000 Line2Ds per motion event.
	var total_slots := slots.size()
	var slot_stride := maxi(total_slots / 200, 1)
	var s_idx := 0
	while s_idx < total_slots:
		var slot: Vector3 = slots[s_idx]
		s_idx += slot_stride
		var s_pos := slot
		if has_h:
			s_pos.y = float(gw.height_at(s_pos.x, s_pos.z)) + 0.15
		if (s_pos - cam.global_position).dot(cam.global_basis.z) > 0.0:
			continue
		var line := Line2D.new()
		line.width = 2.0
		line.default_color = col
		for corner: Vector3 in [s_pos + Vector3(-0.9, 0, -0.9), s_pos + Vector3(0.9, 0, -0.9),
				s_pos + Vector3(0.9, 0, 0.9), s_pos + Vector3(-0.9, 0, 0.9)]:
			line.add_point(cam.unproject_position(corner))
		line.add_point(line.get_point_position(0))
		preview_root.add_child(line)


# ---------------------------------------------------------------------------
# Unit / Squad panel rendering
# ---------------------------------------------------------------------------

func refresh_pane(sections: Array) -> void:
	if pane == null:
		return
	var sig := _sections_signature(sections)
	if sig == _last_pane_sig and not _last_pane_sig.is_empty():
		_update_pane_rows_in_place(sections)
		update_ranged_toggle()
		update_snipe_toggle()
		refresh_abilities()
		return
	_last_pane_sig = sig
	_unit_rows_map.clear()
	_squad_rows_map.clear()
	var prev_scroll := pane_scroll.scroll_vertical if pane_scroll != null else 0
	for i in range(pane.get_child_count() - 1, -1, -1):
		var c := pane.get_child(i)
		if c.name == PANE_TITLE_NAME or c.name == PANE_TOGGLE_NAME:
			continue
		pane.remove_child(c)
		c.queue_free()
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
			pane.add_child(hdr)
			var box := PanelContainer.new()
			box.name = "GroupBox_%s" % header.validate_node_name().to_lower()
			box.add_theme_stylebox_override("panel", _group_box_style())
			var inner := VBoxContainer.new()
			inner.add_theme_constant_override("separation", 1)
			box.add_child(inner)
			if sec.has("squad"):
				var sb_row := _make_squad_row(int(sec["squad"]), sec["units"], sec.get("mega_summary", {}))
				_squad_rows_map[int(sec["squad"])] = sb_row
				inner.add_child(sb_row)
			else:
				var list_g: Array = sec["units"]
				var cap_g := mini(list_g.size(), MAX_LOOSE_ROWS)
				for idx_g in cap_g:
					var u = list_g[idx_g]
					var rb := _make_row(u)
					_unit_rows_map[u.get_instance_id()] = rb
					inner.add_child(rb)
				if list_g.size() > cap_g:
					var more := Label.new()
					more.text = "\u2026 +%d more units" % (list_g.size() - cap_g)
					more.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
					more.add_theme_font_size_override("font_size", 11)
					more.add_theme_color_override("font_color", Color(0.65, 0.7, 0.8))
					inner.add_child(more)
			pane.add_child(box)
		else:
			if sections.size() > 1:
				var div := Label.new()
				div.name = "PaneDivider"
				div.text = Loc.t("pane_ungrouped_divider")
				div.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
				div.add_theme_font_size_override("font_size", 10)
				div.add_theme_color_override("font_color", Color(0.55, 0.58, 0.63))
				pane.add_child(div)
			var list_l: Array = sec["units"]
			var cap_l := mini(list_l.size(), MAX_LOOSE_ROWS)
			for idx_l in cap_l:
				var u = list_l[idx_l]
				var rb := _make_row(u)
				_unit_rows_map[u.get_instance_id()] = rb
				pane.add_child(rb)
			if list_l.size() > cap_l:
				var more_l := Label.new()
				more_l.name = "OverflowUnitsLabel"
				more_l.text = "\u2026 +%d more units (use map box-select or Squad Manager)" % (list_l.size() - cap_l)
				more_l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
				more_l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
				more_l.add_theme_font_size_override("font_size", 11)
				more_l.add_theme_color_override("font_color", Color(0.7, 0.76, 0.88))
				pane.add_child(more_l)
	if pane_scroll != null:
		pane_scroll.scroll_vertical = prev_scroll
	update_ranged_toggle()
	update_snipe_toggle()
	refresh_abilities()


func _sections_signature(sections: Array) -> String:
	var parts: Array = []
	for sec in sections:
		var hdr: String = str(sec["header"])
		if sec.has("squad"):
			var ms: Dictionary = sec.get("mega_summary", {})
			var cnt := int(ms.get("count", (sec["units"] as Array).size()))
			parts.append("S:%d:%s:%d" % [int(sec["squad"]), hdr, cnt])
		else:
			var list: Array = sec["units"]
			var cap := mini(list.size(), MAX_LOOSE_ROWS)
			var ids: Array = [hdr, str(list.size())]
			for i in cap:
				ids.append(str(list[i].get_instance_id()))
			parts.append("U:" + ",".join(ids))
	return "|".join(parts)


func _update_pane_rows_in_place(sections: Array) -> void:
	for sec in sections:
		if sec.has("squad"):
			var sid := int(sec["squad"])
			var b: Button = _squad_rows_map.get(sid, null)
			if b != null and is_instance_valid(b):
				_populate_squad_row(b, sid, sec["units"], sec.get("mega_summary", {}))
		else:
			var list: Array = sec["units"]
			var cap := mini(list.size(), MAX_LOOSE_ROWS)
			for i in cap:
				var u = list[i]
				var b: Button = _unit_rows_map.get(u.get_instance_id(), null)
				if b != null and is_instance_valid(b):
					_populate_unit_row(b, u)


func update_ranged_toggle() -> void:
	if ranged_toggle == null:
		return
	var volley: bool = mgr._ranged_state_now()
	ranged_toggle.text = Loc.t("toggle_volley") if volley else Loc.t("toggle_charge")
	ranged_toggle.tooltip_text = Loc.t("toggle_ranged_tooltip")
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.12, 0.34, 0.22, 0.9) if volley else Color(0.34, 0.2, 0.12, 0.9)
	sb.border_color = Color(0.5, 0.8, 0.6) if volley else Color(0.8, 0.6, 0.45)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(4.0)
	ranged_toggle.add_theme_stylebox_override("normal", sb)
	ranged_toggle.add_theme_color_override("font_color", Color.WHITE)


func update_snipe_toggle() -> void:
	if snipe_toggle == null:
		return
	var snipe: bool = mgr._snipe_state_now()
	snipe_toggle.text = Loc.t("toggle_snipe") if snipe else Loc.t("toggle_will")
	snipe_toggle.tooltip_text = Loc.t("toggle_snipe_tooltip")
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.14, 0.26, 0.42, 0.9) if snipe else Color(0.3, 0.24, 0.12, 0.9)
	sb.border_color = Color(0.55, 0.75, 1.0) if snipe else Color(0.85, 0.7, 0.45)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(4.0)
	snipe_toggle.add_theme_stylebox_override("normal", sb)
	snipe_toggle.add_theme_color_override("font_color", Color.WHITE)


func refresh_abilities() -> void:
	if ability_bar == null:
		return
	for i in range(ability_bar.get_child_count() - 1, -1, -1):
		var c := ability_bar.get_child(i)
		ability_bar.remove_child(c)
		c.free()
	var units: Array = mgr._selection_alive_units()
	if units.is_empty():
		ability_bar.visible = false
		return
	var seen: Array = []
	for u in units:
		for ab in u.abilities():
			if ab is Dictionary and not seen.has(str(ab.get("id", ""))):
				seen.append(str(ab.get("id", "")))
	for aid in seen:
		var ready_units: Array = []
		var any_def: Dictionary = {}
		for u in units:
			for ab in u.abilities():
				if ab is Dictionary and str(ab.get("id", "")) == aid:
					if any_def.is_empty():
						any_def = ab
					if u.can_use_ability(ab):
						ready_units.append(u)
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
			btn.text = Loc.t("ability_cooldown_fmt", [base_name, int(ceil(longest))])
			btn.disabled = true
		else:
			btn.text = base_name
			btn.pressed.connect(mgr._on_ability_pressed.bind(aid))
		var sb := StyleBoxFlat.new()
		sb.bg_color = Color(0.28, 0.2, 0.42, 0.9) if not btn.disabled else Color(0.16, 0.15, 0.2, 0.9)
		sb.border_color = Color(0.65, 0.55, 0.95) if not btn.disabled else Color(0.35, 0.33, 0.42)
		sb.set_border_width_all(1)
		sb.set_content_margin_all(3.0)
		btn.add_theme_stylebox_override("normal", sb)
		btn.add_theme_color_override("font_color", Color.WHITE)
		btn.tooltip_text = format_ability_tooltip(any_def)
		ability_bar.add_child(btn)
	ability_bar.visible = not seen.is_empty()


static func format_ability_tooltip(ab: Dictionary) -> String:
	if ab.has("description"):
		return str(ab["description"])
	var eff = ab.get("effect", {})
	if not (eff is Dictionary) or (eff as Dictionary).is_empty():
		return str(ab.get("name", ab.get("id", "")))
	var d: Dictionary = eff
	var parts: Array = []
	if d.has("atk_mult"):
		parts.append(Loc.t("ability_eff_atk_mult", [float(d["atk_mult"])]))
	if d.has("speed_mult"):
		parts.append(Loc.t("ability_eff_speed_mult", [float(d["speed_mult"])]))
	if d.has("armor_add"):
		parts.append(Loc.t("ability_eff_armor_add", [int(round(float(d["armor_add"]) * 100.0))]))
	if d.has("morale_restore"):
		parts.append(Loc.t("ability_eff_morale_restore", [int(round(float(d["morale_restore"])))]))
	if d.has("heal"):
		parts.append(Loc.t("ability_eff_heal", [int(round(float(d["heal"])))]))
	# Include any custom mod-registered effect keys cleanly.
	for k in d.keys():
		if not (str(k) in ["atk_mult", "speed_mult", "armor_add", "morale_restore", "heal", "duration"]):
			parts.append("%s: %s" % [str(k).capitalize(), str(d[k])])
	var summary := ", ".join(parts)
	if float(d.get("duration", 0.0)) > 0.0:
		summary += " " + Loc.t("ability_eff_duration", [float(d["duration"])])
	return summary


static func _group_box_style() -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.16, 0.22, 0.34, 0.35)
	sb.border_color = PANE_GROUP_COLOR
	sb.set_border_width_all(1)
	sb.set_content_margin_all(3.0)
	return sb


static func font_color_for(selected: bool) -> Color:
	return Color(1.0, 1.0, 1.0) if selected else PANE_PLAIN_TEXT


static func _apply_row_style(b: Button, accent: Color, font_color: Color,
		selected: bool = false) -> void:
	var key := "%d_%d_%d_%d" % [
		int(roundf(accent.r * 255.0)), int(roundf(accent.g * 255.0)),
		int(roundf(accent.b * 255.0)), 1 if selected else 0]
	var pair: Array
	if _style_cache.has(key):
		pair = _style_cache[key]
	else:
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
		pair = [normal, hover]
		_style_cache[key] = pair
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		b.add_theme_stylebox_override(state, pair[0] if state == "normal" else pair[1])
	b.add_theme_color_override("font_color", font_color)
	b.add_theme_color_override("font_hover_color", Color(1, 1, 1))
	b.add_theme_color_override("font_pressed_color", Color(1, 1, 1))


func _make_row(u) -> Button:
	var b := Button.new()
	b.name = "Row_%d" % u.get_instance_id()
	b.focus_mode = Control.FOCUS_NONE
	b.add_theme_font_size_override("font_size", Settings.geti("ui.pane_row_font", 12))
	b.set_meta("row_unit", u)
	_populate_unit_row(b, u)
	b.gui_input.connect(mgr._on_row_gui_input.bind(b))
	b.pressed.connect(mgr._on_pane_row.bind(u))
	return b


func _populate_unit_row(b: Button, u) -> void:
	var data: Dictionary = UnitData.get_data(u.type_id)
	var pct := int(clampf(u.hp / u.max_hp, 0.0, 1.0) * 100.0)
	var u_name := str(u.get_display_name()) if u.has_method("get_display_name") else str(data["display"])
	var txt := Loc.t("unit_row_fmt", [u_name, pct])
	if u.ammo_left >= 0:
		txt += "  (%d)" % u.ammo_left
	var is_routed := bool(u.routed)
	if is_routed:
		txt += Loc.t("unit_row_routed_tag")
	var accent: Color = data["color"]
	accent.a = 1.0
	var sel: bool = bool(u.selected) and not is_routed
	if sel:
		txt = PANE_SELECTED_PREFIX + txt
	if b.text != txt:
		b.text = txt
	var state_tag := "%s:%d:%d" % [u.type_id, 1 if sel else 0, 1 if is_routed else 0]
	if str(b.get_meta("style_tag", "")) != state_tag:
		b.set_meta("style_tag", state_tag)
		if is_routed:
			_apply_row_style(b, Color(0.55, 0.22, 0.22), Color(0.85, 0.52, 0.48), false)
		else:
			_apply_row_style(b, accent, font_color_for(sel), sel)


func _make_squad_row(sid: int, members: Array, mega_summary: Dictionary = {}) -> Button:
	var b := Button.new()
	b.name = "SquadRow_%d" % sid
	b.focus_mode = Control.FOCUS_NONE
	b.add_theme_font_size_override("font_size", Settings.geti("ui.pane_row_font", 12))
	b.set_meta("squad_id", sid)
	b.tooltip_text = Loc.t("pane_squad_row_tooltip", [sid])
	_populate_squad_row(b, sid, members, mega_summary)
	b.gui_input.connect(mgr._on_row_gui_input.bind(b))
	b.pressed.connect(mgr._on_squad_row.bind(sid))
	return b


func _populate_squad_row(b: Button, sid: int, members: Array, mega_summary: Dictionary = {}) -> void:
	if not mega_summary.is_empty():
		var mcnt := int(mega_summary.get("count", 0))
		var mavg := int(mega_summary.get("avg_hp", 100))
		var mtid := str(mega_summary.get("type_id", "sword"))
		var msel := bool(mega_summary.get("selected", false))
		var mdisplay := str(UnitData.get_data(mtid).get("display", mtid))
		var mtxt := "Sq %d: %s \u00d7%d  %d%%" % [sid, mdisplay, mcnt, mavg]
		if bool(mega_summary.get("any_ranged", false)):
			var tag := ("V" if bool(mega_summary.get("volley", true)) else "C")
			tag += "/" + ("S" if bool(mega_summary.get("snipe", false)) else "W")
			mtxt += "  [%s]" % tag
		if msel:
			mtxt = PANE_SELECTED_PREFIX + mtxt
		if b.text != mtxt:
			b.text = mtxt
		var mtag := "M:%s:%d" % [mtid, 1 if msel else 0]
		if str(b.get_meta("style_tag", "")) != mtag:
			b.set_meta("style_tag", mtag)
			var maccent: Color = UnitData.get_data(mtid)["color"]
			maccent.a = 1.0
			_apply_row_style(b, maccent, font_color_for(msel), msel)
		return
	var hp_sum := 0.0
	var any_ranged := false
	var volley_base := true
	var volley_same := true
	var snipe_base := true
	var snipe_same := true
	var sel := false
	for m in members:
		hp_sum += clampf(float(m.hp) / float(m.max_hp), 0.0, 1.0)
		if m.selected:
			sel = true
		if not bool(UnitData.get_data(m.type_id)["ranged"]):
			continue
		var v := bool(m.volley_mode)
		var s := bool(m.snipe_mode)
		if not any_ranged:
			any_ranged = true
			volley_base = v
			snipe_base = s
		else:
			if volley_same and v != volley_base:
				volley_same = false
			if snipe_same and s != snipe_base:
				snipe_same = false
	var avg := int(roundf(hp_sum / maxf(float(members.size()), 1.0) * 100.0))
	var txt := Loc.t("pane_squad_row_fmt", [sid, members.size(), avg])
	if any_ranged:
		var tag := ("V" if volley_base else "C") if volley_same else "?"
		tag += "/" + (("S" if snipe_base else "W") if snipe_same else "?")
		txt += "  [%s]" % tag
	var accent: Color = Color(0.6, 0.72, 0.9)
	if not members.is_empty():
		accent = UnitData.get_data(members[0].type_id)["color"]
		accent.a = 1.0
	if sel:
		txt = PANE_SELECTED_PREFIX + txt
	if b.text != txt:
		b.text = txt
	var state_tag := "%s:%d" % [str(members[0].type_id) if not members.is_empty() else "", 1 if sel else 0]
	if str(b.get_meta("style_tag", "")) != state_tag:
		b.set_meta("style_tag", state_tag)
		_apply_row_style(b, accent, font_color_for(sel), sel)


# ---------------------------------------------------------------------------
# Battle-end summary overlay
# ---------------------------------------------------------------------------

func show_battle_summary(message: String, duration_sec: float,
		p_alive: int, p_start: int, e_alive: int, e_start: int,
		p_escaped: int = 0, e_escaped: int = 0) -> Control:
	var t_txt := "%02d:%02d" % [int(duration_sec / 60.0), int(fmod(duration_sec, 60.0))]
	var p_surv := p_alive + p_escaped
	var e_surv := e_alive + e_escaped

	var root := Control.new()
	root.name = "BattleSummary"
	ui_layer.add_child(root)
	mgr.get_viewport().size_changed.connect(func():
			if is_instance_valid(root):
				root.size = mgr.get_viewport().get_visible_rect().size)
	root.size = mgr.get_viewport().get_visible_rect().size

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
	var p_line := Loc.t("end_player_retreated", [p_surv, p_start, p_escaped, maxi(p_start - p_surv, 0)]) \
			if p_escaped > 0 else Loc.t("end_player", [p_surv, p_start, maxi(p_start - p_surv, 0)])
	var e_line := Loc.t("end_enemy_retreated", [e_surv, e_start, e_escaped, maxi(e_start - e_surv, 0)]) \
			if e_escaped > 0 else Loc.t("end_enemy", [e_surv, e_start, maxi(e_start - e_surv, 0)])
	stats.text = "\n".join([
			Loc.t("end_duration", [t_txt]),
			p_line,
			e_line,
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
			mgr.get_tree().change_scene_to_file("res://menu/main_menu.tscn"))
	vbox.add_child(btn)

	end_panel = root
	return root
