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
var drag_fill: Polygon2D
var drag_border: Line2D
var preview_root: Node2D
var pane_panel: PanelContainer
var pane: VBoxContainer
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

	var pane_scroll := ScrollContainer.new()
	pane_scroll.name = "PaneScroll"
	pane_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	pane_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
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
	for slot: Vector3 in slots:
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
	for i in range(pane.get_child_count() - 1, -1, -1):
		var c := pane.get_child(i)
		if c.name == PANE_TITLE_NAME or c.name == PANE_TOGGLE_NAME:
			continue
		pane.remove_child(c)
		c.free()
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
				inner.add_child(_make_squad_row(int(sec["squad"]), sec["units"]))
			else:
				for u in sec["units"]:
					inner.add_child(_make_row(u))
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
			for u in sec["units"]:
				pane.add_child(_make_row(u))
	update_ranged_toggle()
	update_snipe_toggle()
	refresh_abilities()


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


func _make_row(u) -> Button:
	var data: Dictionary = UnitData.get_data(u.type_id)
	var pct := int(clampf(u.hp / u.max_hp, 0.0, 1.0) * 100.0)
	var b := Button.new()
	b.name = "Row_%d" % u.get_instance_id()
	b.focus_mode = Control.FOCUS_NONE
	b.text = Loc.t("unit_row_fmt", [str(data["display"]), pct])
	if u.ammo_left >= 0:
		b.text += "  (%d)" % u.ammo_left
	b.add_theme_font_size_override("font_size", Settings.geti("ui.pane_row_font", 12))
	var accent: Color = data["color"]
	accent.a = 1.0
	var sel: bool = u.selected
	if sel:
		b.text = PANE_SELECTED_PREFIX + b.text
	_apply_row_style(b, accent, font_color_for(sel), sel)
	b.set_meta("row_unit", u)
	b.gui_input.connect(mgr._on_row_gui_input.bind(b))
	b.pressed.connect(mgr._on_pane_row.bind(u))
	return b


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
			any_ranged = true
			volley_base = v
			snipe_base = s
		else:
			if volley_same and v != volley_base:
				volley_same = false
			if snipe_same and s != snipe_base:
				snipe_same = false
	var avg := int(roundf(hp_sum / maxf(float(members.size()), 1.0) * 100.0))
	b.text = Loc.t("pane_squad_row_fmt", [sid, members.size(), avg])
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
	b.tooltip_text = Loc.t("pane_squad_row_tooltip", [sid])
	b.gui_input.connect(mgr._on_row_gui_input.bind(b))
	b.pressed.connect(mgr._on_squad_row.bind(sid))
	return b


# ---------------------------------------------------------------------------
# Battle-end summary overlay
# ---------------------------------------------------------------------------

func show_battle_summary(message: String, duration_sec: float,
		p_alive: int, p_start: int, e_alive: int, e_start: int) -> Control:
	var t_txt := "%02d:%02d" % [int(duration_sec / 60.0), int(fmod(duration_sec, 60.0))]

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
			mgr.get_tree().change_scene_to_file("res://menu/main_menu.tscn"))
	vbox.add_child(btn)

	end_panel = root
	return root
