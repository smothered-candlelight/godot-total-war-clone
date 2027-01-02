class_name SquadManager
extends Control

# ---------------------------------------------------------------------------
# Full-screen squad manager (Phase 11, expanded Phase 14).
#
# Right-clicking a squad row opens this overlay:
#   * "+ New squad" creates a new squad directly inside the manager (draft
#     empty squads stay visible while the manager is open so units can be
#     dragged in or added via "+ Add unit", and still-empty squads are pruned
#     when the overlay closes);
#   * one row per player squad, each with "✖ Disband" and "+ Add unit";
#   * every unit appears as a draggable chip — drag chips between rows (or into
#     Unassigned) to reorganise squads;
#   * "+ Add unit" opens a searchable popup (filters hundreds of units cleanly);
#   * the right-hand unit pane stays visible — the overlay is inset by its
#     width so it never covers it.
#
# The manager talks back to BattleManager through `mgr` (duck-typed):
# _squad_assign, _squad_unassign, _create_empty_squad, _disband_squad,
# squad_team, squads, refresh helpers.
# ---------------------------------------------------------------------------

const Loc := preload("res://scripts/loc.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")

var mgr = null # BattleManager (set by whoever spawns this overlay)

signal opened
signal closed

var _scroll: ScrollContainer
var _rows_vbox: VBoxContainer
var _row_rows: Array = [] # PanelContainer rows, each carrying meta "sid"
var _selected_units: Array = [] # Units currently multi-selected in SquadManager
var _dragging = null # Primary Unit currently being dragged (or null)
var _drag_units: Array = [] # All Units being dragged together
var _hover_row = null # squad row highlighted as the current drop target
var _ghost: Label # floating label following the cursor during a drag
var _box_pressed := false # LMB held on background or Ctrl+chip awaiting box-drag
var _box_active := false # box-select rectangle currently visible
var _box_ctrl := false
var _box_start := Vector2.ZERO
var _box_end := Vector2.ZERO
var _ctrl_toggle_unit = null # if Ctrl+click turned into a box-drag, revert single toggle
var _ctrl_toggle_was_selected := false
var _box_fill: Polygon2D
var _box_border: Line2D
var _add_popup = null # Control overlay for the searchable add-unit popup
var _add_target := -1 # squad id the open add popup belongs to (-1 = ungrouped)


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_STOP
	# A Control that is a direct child of a CanvasLayer does NOT inherit the
	# viewport rect from PRESET_FULL_RECT anchors alone (observed: root stuck at
	# 0x0, ScrollContainer height 0 -> every squad row clipped to invisible).
	# Set an explicit pixel size instead and re-pin on window resize — the same
	# pattern the unit pane uses successfully.
	_apply_full_rect()
	if get_viewport() != null:
		get_viewport().size_changed.connect(_apply_full_rect)
	_build()
	rebuild()
	opened.emit()


func _apply_full_rect() -> void:
	var vp := get_viewport()
	if vp == null:
		return
	var r: Rect2 = vp.get_visible_rect()
	anchor_left = 0.0
	anchor_top = 0.0
	anchor_right = 0.0
	anchor_bottom = 0.0
	position = Vector2.ZERO
	size = r.size


# ---------------------------------------------------------------------------
# UI construction
# ---------------------------------------------------------------------------

func _build() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.03, 0.05, 0.08, 0.92)
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)
	# Reserve the right-hand unit pane so it stays visible (Phase 11 design).
	var margin := MarginContainer.new()
	margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	margin.add_theme_constant_override("margin_right", _pane_reserve())
	margin.add_theme_constant_override("margin_left", 16)
	margin.add_theme_constant_override("margin_top", 12)
	margin.add_theme_constant_override("margin_bottom", 12)
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(margin)

	var col := VBoxContainer.new()
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_theme_constant_override("separation", 6)
	margin.add_child(col)

	var header := HBoxContainer.new()
	header.mouse_filter = Control.MOUSE_FILTER_IGNORE
	header.add_theme_constant_override("separation", 10)
	col.add_child(header)

	var title := Label.new()
	title.name = "Title"
	title.text = Loc.t("squad_manager_title")
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.add_theme_font_size_override("font_size", 18)
	title.add_theme_color_override("font_color", Color(0.75, 0.85, 1.0))
	header.add_child(title)

	var new_btn := Button.new()
	new_btn.name = "NewSquadButton"
	new_btn.text = Loc.t("squad_manager_new")
	new_btn.focus_mode = Control.FOCUS_NONE
	new_btn.pressed.connect(_on_new_squad)
	header.add_child(new_btn)

	_scroll = ScrollContainer.new()
	_scroll.mouse_filter = Control.MOUSE_FILTER_PASS
	_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(_scroll)
	_rows_vbox = VBoxContainer.new()
	_rows_vbox.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_rows_vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_rows_vbox.add_theme_constant_override("separation", 8)
	_scroll.add_child(_rows_vbox)

	var footer := HBoxContainer.new()
	footer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	footer.alignment = BoxContainer.ALIGNMENT_END
	footer.add_theme_constant_override("separation", 8)
	col.add_child(footer)
	var close := Button.new()
	close.name = "CloseButton"
	close.text = Loc.t("squad_manager_close")
	close.focus_mode = Control.FOCUS_NONE
	close.pressed.connect(close_self)
	footer.add_child(close)

	# Selection box visuals for box-selecting unit chips inside Squad Manager.
	_box_fill = Polygon2D.new()
	_box_fill.name = "SquadBoxFill"
	_box_fill.color = Color(0.3, 0.85, 1.0, 0.22)
	_box_fill.visible = false
	_box_fill.z_index = 10
	add_child(_box_fill)
	_box_border = Line2D.new()
	_box_border.name = "SquadBoxBorder"
	_box_border.width = 2.0
	_box_border.default_color = Color(0.4, 0.9, 1.0, 0.95)
	_box_border.visible = false
	_box_border.z_index = 10
	add_child(_box_border)

	# Floating ghost label used while dragging one or more unit chips.
	_ghost = Label.new()
	_ghost.add_theme_font_size_override("font_size", 13)
	_ghost.add_theme_color_override("font_color", Color(0.5, 1.0, 0.6))
	_ghost.visible = false
	_ghost.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_ghost.z_index = 12
	add_child(_ghost)


func _pane_reserve() -> int:
	# Keep the right-hand unit pane visible: inset by its width plus margin.
	return 40 + int(Settings.getf("ui.pane_width", 236))


# ---------------------------------------------------------------------------
# Row rebuilding — the manager reflects whatever membership the data holds, so
# it stays correct after any drag-drop, add, create or disband.
# ---------------------------------------------------------------------------

func rebuild() -> void:
	if _rows_vbox == null:
		return
	for c in _rows_vbox.get_children():
		_rows_vbox.remove_child(c)
		c.free()
	_row_rows.clear()

	if mgr == null or not is_instance_valid(mgr):
		return

	_prune_selected()

	# One row per existing player squad (sorted), including newly created empty
	# draft squads so the user can drag chips or "+ Add unit" into them.
	var sids: Array = mgr.squads.keys()
	sids.sort()
	for sid in sids:
		if mgr.has_method("squad_team") and int(mgr.squad_team(int(sid))) != 0:
			continue # never expose enemy squads in the player's squad manager
		var members: Array = []
		for u in mgr.squads[sid]:
			if u != null and is_instance_valid(u) and not u.dead and not u.routed:
				members.append(u)
		mgr.squads[int(sid)] = members
		var row := _make_row(int(sid), members)
		row.set_meta("sid", int(sid))
		_row_rows.append(row)
		_rows_vbox.add_child(row)

	var ungrouped := _make_ungrouped_row()
	ungrouped.set_meta("sid", -1)
	_row_rows.append(ungrouped)
	_rows_vbox.add_child(ungrouped)


func _make_row(sid: int, members: Array) -> PanelContainer:
	var panel := PanelContainer.new()
	panel.name = "SquadRow_%d" % sid
	panel.mouse_filter = Control.MOUSE_FILTER_PASS
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.08, 0.11, 0.17, 0.95)
	style.set_content_margin_all(6.0)
	panel.add_theme_stylebox_override("panel", style)

	var v := VBoxContainer.new()
	v.mouse_filter = Control.MOUSE_FILTER_IGNORE
	v.add_theme_constant_override("separation", 4)
	panel.add_child(v)

	var h := HBoxContainer.new()
	h.mouse_filter = Control.MOUSE_FILTER_IGNORE
	h.add_theme_constant_override("separation", 6)
	v.add_child(h)

	var lbl := Label.new()
	lbl.name = "SquadLabel"
	lbl.text = Loc.t("squad_manager_row_fmt", [sid, members.size()]) + _group_tag(members)
	lbl.add_theme_font_size_override("font_size", 14)
	lbl.add_theme_color_override("font_color", Color(0.85, 0.9, 1.0))
	h.add_child(lbl)

	var disband := Button.new()
	disband.name = "DisbandButton"
	disband.text = Loc.t("squad_manager_disband")
	disband.focus_mode = Control.FOCUS_NONE
	disband.pressed.connect(_on_disband.bind(sid))
	h.add_child(disband)

	var add := Button.new()
	add.name = "AddButton"
	add.text = Loc.t("squad_manager_add")
	add.focus_mode = Control.FOCUS_NONE
	add.pressed.connect(_on_add_unit.bind(sid))
	h.add_child(add)

	if members.is_empty():
		var hint := Label.new()
		hint.name = "EmptyHint"
		hint.text = Loc.t("squad_manager_empty_hint")
		hint.add_theme_font_size_override("font_size", 12)
		hint.add_theme_color_override("font_color", Color(0.55, 0.62, 0.72))
		v.add_child(hint)
	else:
		_add_chips_wrapped(v, members)
	return panel


# Chips wrap into rows of `SM_CHIPS_PER_ROW` so a squad with many members stays
# fully visible inside the pane-width-limited overlay (a single HBox would run
# off the right edge and clip most chips).
const SM_CHIPS_PER_ROW := 7
const SM_MAX_CHIPS_PER_GROUP := 56


func _add_chips_wrapped(parent: Node, units: Array) -> void:
	var shown := mini(units.size(), SM_MAX_CHIPS_PER_GROUP)
	var line: HBoxContainer = null
	for i in shown:
		if i % SM_CHIPS_PER_ROW == 0:
			line = HBoxContainer.new()
			line.mouse_filter = Control.MOUSE_FILTER_IGNORE
			line.add_theme_constant_override("separation", 4)
			parent.add_child(line)
		line.add_child(_make_chip(units[i]))
	if units.size() > shown:
		var rem_counts := {}
		for i in range(shown, units.size()):
			var u = units[i]
			var tid := str(u.type_id) if u != null and is_instance_valid(u) else "unit"
			rem_counts[tid] = int(rem_counts.get(tid, 0)) + 1
		var parts: Array = []
		for tid in rem_counts:
			parts.append("%s ×%d" % [str(UnitData.get_data(tid).get("display", tid)), int(rem_counts[tid])])
		var more := Label.new()
		more.name = "MoreUnitsHint"
		more.text = "+ %d more (%s)" % [units.size() - shown, ", ".join(parts)]
		more.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		more.add_theme_font_size_override("font_size", 12)
		more.add_theme_color_override("font_color", Color(0.68, 0.78, 0.90))
		parent.add_child(more)


func _make_ungrouped_row() -> PanelContainer:
	var panel := PanelContainer.new()
	panel.name = "UngroupedRow"
	panel.mouse_filter = Control.MOUSE_FILTER_PASS
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.10, 0.09, 0.06, 0.95)
	style.set_content_margin_all(6.0)
	panel.add_theme_stylebox_override("panel", style)

	var v := VBoxContainer.new()
	v.mouse_filter = Control.MOUSE_FILTER_IGNORE
	v.add_theme_constant_override("separation", 4)
	panel.add_child(v)

	var h := HBoxContainer.new()
	h.mouse_filter = Control.MOUSE_FILTER_IGNORE
	h.add_theme_constant_override("separation", 6)
	v.add_child(h)

	var lbl := Label.new()
	lbl.name = "UngroupedLabel"
	lbl.text = Loc.t("squad_manager_unassigned")
	lbl.add_theme_font_size_override("font_size", 14)
	lbl.add_theme_color_override("font_color", Color(1.0, 0.95, 0.7))
	h.add_child(lbl)

	var add := Button.new()
	add.name = "AddButton"
	add.text = Loc.t("squad_manager_add")
	add.focus_mode = Control.FOCUS_NONE
	add.pressed.connect(_on_add_unit.bind(-1))
	h.add_child(add)

	var loose: Array = []
	for u in mgr.player_units:
		if u == null or not is_instance_valid(u) or u.dead or u.routed \
				or int(u.squad_id) >= 0:
			continue
		loose.append(u)
	_add_chips_wrapped(v, loose)
	return panel


func _group_tag(members: Array) -> String:
	var gs := {}
	for u in members:
		for g in mgr.unit_groups:
			if (mgr.unit_groups[g] as Array).has(u):
				gs[int(g)] = true
	if gs.is_empty():
		return ""
	var keys := gs.keys()
	keys.sort()
	return "  [%s]" % (str(int(keys[0])) + ("+%d" % (keys.size() - 1) if keys.size() > 1 else ""))


func _make_chip(u) -> Button:
	var chip := Button.new()
	chip.name = "Chip_%d" % u.get_instance_id()
	chip.focus_mode = Control.FOCUS_NONE
	chip.add_theme_font_size_override("font_size", 12)
	chip.set_meta("chip_unit", u)
	_apply_chip_style(chip, u)
	chip.gui_input.connect(_on_chip_input.bind(chip, u))
	return chip


func _apply_chip_style(chip: Button, u) -> void:
	if chip == null or not is_instance_valid(chip) or u == null or not is_instance_valid(u):
		return
	var d: Dictionary = UnitData.get_data(u.type_id)
	var sel: bool = _selected_units.has(u)
	var u_name := str(u.get_display_name()) if u.has_method("get_display_name") else str(d["display"])
	chip.text = "%s (%d%%)" % [u_name, int(round(100.0 * u.hp / u.max_hp))]
	var accent: Color = d["color"]
	accent.a = 1.0
	var normal := StyleBoxFlat.new()
	normal.bg_color = accent.lerp(Color.WHITE, 0.25) if sel else Color(0.14, 0.17, 0.24, 0.92)
	normal.border_color = Color(1.0, 0.9, 0.35) if sel else Color(0.32, 0.38, 0.5, 0.85)
	normal.set_border_width_all(2 if sel else 1)
	normal.set_content_margin_all(4.0)
	var hover := StyleBoxFlat.new()
	hover.bg_color = accent.lerp(Color.WHITE, 0.4) if sel else Color(0.22, 0.26, 0.36, 0.95)
	hover.border_color = Color(1.0, 0.95, 0.55) if sel else Color(0.5, 0.6, 0.78, 0.95)
	hover.set_border_width_all(2 if sel else 1)
	hover.set_content_margin_all(4.0)
	for st in ["normal", "hover", "pressed", "disabled", "focus"]:
		chip.add_theme_stylebox_override(st, normal if st == "normal" else hover)
	chip.add_theme_color_override("font_color", Color.WHITE if sel else Color(0.88, 0.9, 0.95))


func _refresh_chip_styles() -> void:
	_prune_selected()
	for b in find_children("*", "Button", true, false):
		if b is Button and b.has_meta("chip_unit"):
			_apply_chip_style(b as Button, b.get_meta("chip_unit"))


func _prune_selected() -> void:
	_selected_units = _selected_units.filter(func(u):
			return u != null and is_instance_valid(u) and not u.dead and not u.routed)


# ---------------------------------------------------------------------------
# Multi-select (Ctrl+click, box select + Ctrl) & drag & drop (single or batch).
# ---------------------------------------------------------------------------

func _drag_threshold() -> float:
	return maxf(Settings.getf("ui.drag_click_threshold_px", 8.0), 1.0)


func _on_chip_input(event: InputEvent, chip: Button, u) -> void:
	var mb := event as InputEventMouseButton
	if mb == null or not mb.pressed or mb.button_index != MOUSE_BUTTON_LEFT:
		return
	chip.accept_event()
	mgr.get_viewport().set_input_as_handled()
	var ctrl := mb.ctrl_pressed or mb.meta_pressed or Input.is_key_pressed(KEY_CTRL)
	_prune_selected()
	if ctrl:
		# Ctrl+click toggles the chip in the multi-selection; if the user drags
		# past the click threshold while holding Ctrl, transition into box-select.
		_ctrl_toggle_unit = u
		_ctrl_toggle_was_selected = _selected_units.has(u)
		if _ctrl_toggle_was_selected:
			_selected_units.erase(u)
		else:
			_selected_units.append(u)
		_refresh_chip_styles()
		_box_pressed = true
		_box_active = false
		_box_ctrl = true
		_box_start = mb.global_position
		_box_end = mb.global_position
		return

	if not _selected_units.has(u):
		_selected_units = [u]
		_refresh_chip_styles()
	_dragging = u
	_drag_units = _selected_units.duplicate()
	if not _drag_units.has(u):
		_drag_units.append(u)
	# Phase 13 fix: while units are in the air, every chip/row Button must stop
	# swallowing mouse events — otherwise releasing over the target row's chips
	# or its "Disband"/"Add unit" buttons never reaches this control's _gui_input
	# and the drop silently fails.
	_set_drag_input(true)
	_ghost.text = str(chip.text) if _drag_units.size() <= 1 \
			else Loc.t("squad_manager_dragging_multi", [_drag_units.size()])
	_ghost.position = get_global_mouse_position() + Vector2(12, 12)
	_ghost.visible = true


func _gui_input(event: InputEvent) -> void:
	if _dragging != null:
		var mm := event as InputEventMouseMotion
		if mm != null:
			_ghost.global_position = get_global_mouse_position() + Vector2(12, 12)
			# Highlight the row currently under the cursor as the drop target.
			var row = _row_under_mouse()
			if row != _hover_row:
				_set_row_hover(_hover_row, false)
				_hover_row = row
				_set_row_hover(row, true)
		elif event is InputEventMouseButton \
				and (event as InputEventMouseButton).button_index == MOUSE_BUTTON_LEFT:
			# Drop on release (Phase 13).
			accept_event()
			_finish_drag()
		return

	# Empty-area press inside Squad Manager starts box-select (or clears
	# selection on a plain click without Ctrl).
	if _add_popup != null and is_instance_valid(_add_popup):
		return
	var mb := event as InputEventMouseButton
	if mb != null and mb.button_index == MOUSE_BUTTON_LEFT and mb.pressed:
		accept_event()
		_ctrl_toggle_unit = null
		_box_pressed = true
		_box_active = false
		_box_ctrl = mb.ctrl_pressed or mb.meta_pressed or Input.is_key_pressed(KEY_CTRL)
		_box_start = mb.global_position
		_box_end = mb.global_position


# Handle drag release & box-select motion/release anywhere in the viewport.
func _input(event: InputEvent) -> void:
	if _dragging != null:
		if event is InputEventMouseButton \
				and (event as InputEventMouseButton).button_index == MOUSE_BUTTON_LEFT \
				and not (event as InputEventMouseButton).pressed:
			_finish_drag()
		return
	if not _box_pressed:
		return
	if event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		_box_end = mm.global_position
		if not _box_active and _box_start.distance_to(_box_end) > _drag_threshold():
			_box_active = true
			# If this drag began with Ctrl+press on a chip, undo the immediate
			# single-chip toggle so box-select operates cleanly on the prior set.
			if _ctrl_toggle_unit != null:
				if _ctrl_toggle_was_selected and not _selected_units.has(_ctrl_toggle_unit):
					_selected_units.append(_ctrl_toggle_unit)
				elif not _ctrl_toggle_was_selected:
					_selected_units.erase(_ctrl_toggle_unit)
				_ctrl_toggle_unit = null
				_refresh_chip_styles()
		if _box_active:
			_set_box_rect(_box_start, _box_end)
	elif event is InputEventMouseButton \
			and (event as InputEventMouseButton).button_index == MOUSE_BUTTON_LEFT \
			and not (event as InputEventMouseButton).pressed:
		var was_box := _box_active
		var had_ctrl_chip := _ctrl_toggle_unit != null
		_box_pressed = false
		_box_active = false
		_ctrl_toggle_unit = null
		_hide_box_rect()
		if was_box:
			var rect := Rect2(
				Vector2(minf(_box_start.x, _box_end.x), minf(_box_start.y, _box_end.y)),
				(_box_end - _box_start).abs()
			)
			apply_box_select(rect, _box_ctrl)
		elif not had_ctrl_chip and not _box_ctrl:
			_selected_units.clear()
			_refresh_chip_styles()


func _set_box_rect(a: Vector2, b: Vector2) -> void:
	if _box_fill == null or _box_border == null:
		return
	var p1 := Vector2(minf(a.x, b.x), minf(a.y, b.y))
	var p2 := Vector2(maxf(a.x, b.x), maxf(a.y, b.y))
	var pts := PackedVector2Array([
		p1, Vector2(p2.x, p1.y), p2, Vector2(p1.x, p2.y)])
	_box_fill.polygon = pts
	pts.append(pts[0])
	_box_border.points = pts
	_box_fill.visible = true
	_box_border.visible = true


func _hide_box_rect() -> void:
	if _box_fill != null:
		_box_fill.visible = false
	if _box_border != null:
		_box_border.visible = false


func apply_box_select(rect: Rect2, ctrl: bool) -> void:
	var hits: Array = []
	var clip_rect: Rect2 = _scroll.get_global_rect() if _scroll != null else get_global_rect()
	for b in find_children("*", "Button", true, false):
		if not (b is Button) or not b.has_meta("chip_unit"):
			continue
		var chip := b as Button
		if not chip.is_visible_in_tree():
			continue
		var crect := chip.get_global_rect()
		if not crect.intersects(clip_rect) or not crect.intersects(rect):
			continue
		var u = chip.get_meta("chip_unit")
		if u != null and is_instance_valid(u) and not u.dead and not u.routed and not hits.has(u):
			hits.append(u)
	if not ctrl:
		_selected_units = hits
	else:
		_prune_selected()
		if not hits.is_empty():
			var all_already := true
			for u in hits:
				if not _selected_units.has(u):
					all_already = false
					break
			if all_already:
				for u in hits:
					_selected_units.erase(u)
			else:
				for u in hits:
					if not _selected_units.has(u):
						_selected_units.append(u)
	_refresh_chip_styles()


func _finish_drag() -> void:
	var units_to_move: Array = _drag_units.duplicate()
	if units_to_move.is_empty() and _dragging != null:
		units_to_move.append(_dragging)
	_dragging = null
	_drag_units.clear()
	_ghost.visible = false
	_set_drag_input(false)
	_set_row_hover(_hover_row, false)
	_hover_row = null
	var drop = _row_under_mouse()
	if drop != null:
		_drop_units(units_to_move, int(drop.get_meta("sid", -1)))


# Toggle every Button inside the rows between STOP and IGNORE (Phase 13).
func _set_drag_input(pass_through: bool) -> void:
	for b in find_children("*", "Button", true, false):
		if is_instance_valid(b):
			b.mouse_filter = Control.MOUSE_FILTER_IGNORE \
					if pass_through else Control.MOUSE_FILTER_STOP


# Border highlight for the hovered drop-target row; remembers each row's own
# border style so it can be restored exactly.
func _set_row_hover(panel, on: bool) -> void:
	if panel == null or not is_instance_valid(panel):
		return
	var sb := panel.get_theme_stylebox("panel") as StyleBoxFlat
	if sb == null:
		return
	if not panel.has_meta("sm_orig_border"):
		panel.set_meta("sm_orig_border", {
				"color": sb.border_color,
				"w": [sb.border_width_left, sb.border_width_top,
						sb.border_width_right, sb.border_width_bottom],
			})
	var orig: Dictionary = panel.get_meta("sm_orig_border")
	if on:
		sb.border_color = Color(1.0, 0.85, 0.2)
		sb.border_width_all = 3
	else:
		sb.border_color = orig["color"]
		var w: Array = orig["w"]
		sb.border_width_left = int(w[0])
		sb.border_width_top = int(w[1])
		sb.border_width_right = int(w[2])
		sb.border_width_bottom = int(w[3])


# Returns the squad-row panel under the mouse (UngroupedRow => sid -1).
func _row_under_mouse():
	var pos := get_global_mouse_position()
	for row in _row_rows:
		if is_instance_valid(row) and row.get_global_rect().has_point(pos):
			return row
	return null


func _drop_unit(u, sid: int) -> void:
	_drop_units([u], sid)


func _drop_units(units: Array, sid: int) -> void:
	var moved := false
	for u in units:
		if u == null or not is_instance_valid(u) or u.dead or u.routed:
			continue
		if sid >= 0:
			mgr._squad_assign(sid, u) # pulls the unit out of its old squad too
			moved = true
		else:
			if int(u.squad_id) >= 0:
				mgr._squad_unassign(u) # drop it out into the ungrouped section
				moved = true
	if moved:
		rebuild()
		mgr._refresh_pane()


# ---------------------------------------------------------------------------
# Row & toolbar buttons
# ---------------------------------------------------------------------------

func _on_new_squad() -> int:
	if mgr == null or not is_instance_valid(mgr):
		return -1
	var sid: int = mgr._create_empty_squad(0)
	rebuild()
	mgr._refresh_pane()
	return sid


func _on_disband(sid: int) -> void:
	mgr._disband_squad(sid)
	rebuild()
	mgr._refresh_pane()


func _on_add_unit(sid: int) -> void:
	if _add_popup != null and is_instance_valid(_add_popup):
		_add_popup.queue_free()
	_add_target = sid
	var popup := PanelContainer.new()
	popup.name = "AddUnitPopup"
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.05, 0.08, 0.13, 0.98)
	style.set_content_margin_all(8.0)
	style.set_border_width_all(2)
	style.border_color = Color(0.4, 0.6, 0.9, 1.0)
	popup.add_theme_stylebox_override("panel", style)
	add_child(popup)
	_add_popup = popup

	var col := VBoxContainer.new()
	col.custom_minimum_size = Vector2(320, 420)
	popup.add_child(col)

	var title := Label.new()
	title.text = Loc.t("squad_manager_add_title",
			[Loc.t("squad_manager_unassigned") if sid < 0 else "Squad %d" % sid])
	title.add_theme_font_size_override("font_size", 14)
	col.add_child(title)

	var search := LineEdit.new()
	search.name = "SearchBox"
	search.placeholder_text = Loc.t("squad_manager_search_placeholder")
	search.text_changed.connect(func(_t: String): _filter_add_list())
	col.add_child(search)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(scroll)
	var list := VBoxContainer.new()
	list.name = "UnitList"
	scroll.add_child(list)

	var close := Button.new()
	close.text = Loc.t("squad_manager_close")
	close.focus_mode = Control.FOCUS_NONE
	close.pressed.connect(func(): popup.queue_free(); _add_popup = null)
	col.add_child(close)

	popup.size = Vector2(340, 460)
	popup.position = (size - popup.size) * 0.5
	_filter_add_list()
	search.grab_focus()


func _filter_add_list() -> void:
	if _add_popup == null or not is_instance_valid(_add_popup):
		return
	var list = _add_popup.find_child("UnitList", true, false)
	if list == null:
		return
	var search = _add_popup.find_child("SearchBox", true, false)
	var q := ""
	if search != null:
		q = str(search.text).strip_edges().to_lower()
	for c in list.get_children():
		list.remove_child(c)
		c.free()
	if mgr == null or not is_instance_valid(mgr):
		return
	var unit_data = UnitData
	for u in mgr.player_units:
		if u == null or not is_instance_valid(u) or u.dead or u.routed:
			continue
		if _add_target >= 0 and int(u.squad_id) == _add_target:
			continue # already in that squad
		if _add_target < 0 and int(u.squad_id) < 0:
			continue # already unassigned
		var d: Dictionary = unit_data.get_data(u.type_id)
		var name_s := str(u.get_display_name()) if u.has_method("get_display_name") else str(d["display"])
		if not q.is_empty() and not name_s.to_lower().contains(q):
			continue
		var b := Button.new()
		b.text = "%s  (%d%%)" % [name_s, int(round(100.0 * u.hp / u.max_hp))]
		b.add_theme_font_size_override("font_size", 12)
		b.focus_mode = Control.FOCUS_NONE
		var uu = u
		b.pressed.connect(func():
				_on_add_pick(uu)
				if _add_popup != null and is_instance_valid(_add_popup):
					_add_popup.queue_free()
				_add_popup = null)
		list.add_child(b)


func _on_add_pick(u) -> void:
	if u == null or not is_instance_valid(u) or u.dead or u.routed:
		return
	if _add_target >= 0:
		mgr._squad_assign(_add_target, u)
	else:
		mgr._squad_unassign(u)
	rebuild()
	mgr._refresh_pane()


func close_self() -> void:
	if _add_popup != null and is_instance_valid(_add_popup):
		_add_popup.queue_free()
	closed.emit()
	queue_free()
