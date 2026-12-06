extends Node3D

const UnitScript := preload("res://scripts/unit.gd")
const UnitData := preload("res://scripts/unit_data.gd")

const ARMY_LAYOUT := {
	# type_id -> column offset from army center (z axis)
	"pike": -6.0,
	"spear": -2.0,
	"sword": 2.0,
	"archer": 6.0,
	"cavalry": 10.0,
}
const UNITS_PER_COLUMN := 3
const COLUMN_GAP := 4.0
const SPAWN_TYPES := ["archer", "sword", "spear", "pike", "cavalry"]

# Unit groups: group number (1-9) -> Array of Unit.
# 1-9 recalls a group, Ctrl+1-9 assigns/ungroups the current selection.
var unit_groups := {}

var player_units: Array = [] # of Unit
var enemy_units: Array = [] # of Unit
var selection: Array = [] # of Unit
var battle_over := false

var _drag_active := false
var _drag_start := Vector2.ZERO
var _drag_end := Vector2.ZERO
var _drag_box: Line2D
var _status_label: Label

# RMB drag + move-order destination preview.
var _rmb_dragging := false
var _last_mouse_pos := Vector2.ZERO
var _preview_root: Node2D

# Screenshot support: F12 captures manually; autoshots help remote testing.
const AUTOSHOT_INTERVAL := 5.0
const MAX_AUTOSHOOTS := 12
var _shot_dir := ""
var _shot_timer := 0.0
var _shot_count := 0

# Selection pane
var _pane: VBoxContainer
var _pane_refresh := 0.0
const PANE_TITLE_NAME := "PaneTitle"


func _ready() -> void:
	UnitData.ensure_overlays()
	GameWorld.build_terrain_mesh(self)
	var old_ground := get_node_or_null("../Ground/MeshInstance3D")
	if old_ground != null:
		old_ground.visible = false
	_build_ui()
	_spawn_armies()
	_shot_dir = OS.get_user_data_dir() + "/screenshots"
	DirAccess.make_dir_recursive_absolute(_shot_dir)
	print("[BattleManager] screenshot dir: ", _shot_dir)
	if OS.get_environment("TW_PROJ_DEBUG") != "":
		call_deferred("_debug_projection")
	if OS.get_environment("TW_SELFTEST") != "":
		var t = load("res://test_phase2.gd").new()
		t.name = "SelfTest"
		add_child(t)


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
# Setup
# ---------------------------------------------------------------------------

func _build_ui() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)

	_status_label = Label.new()
	_status_label.position = Vector2(16, 12)
	_status_label.add_theme_font_size_override("font_size", 18)
	_status_label.text = ""
	layer.add_child(_status_label)

	var help := Label.new()
	help.position = Vector2(16, 40)
	help.add_theme_font_size_override("font_size", 13)
	help.modulate = Color(1, 1, 1, 0.75)
	help.text = "LMB: select   Drag LMB: box select\n" \
		+ "Drag RMB: move order (formation preview)\n" \
		+ "Click RMB on enemy: attack order   Tab: all\n" \
		+ "1-9: recall group   Ctrl+1-9: group/ungroup\n" \
		+ "Shift+1-5: spawn unit   F12: screenshot\n" \
		+ "WASD: move   Wheel: zoom   Z/X: height   QEF/R: rotate"
	layer.add_child(help)

	_drag_box = Line2D.new()
	_drag_box.width = 1.5
	_drag_box.default_color = Color(0.3, 0.8, 1.0, 0.9)
	_drag_box.visible = false
	_drag_box.add_point(Vector2.ZERO)
	_drag_box.add_point(Vector2.ZERO)
	layer.add_child(_drag_box)

	_preview_root = Node2D.new()
	layer.add_child(_preview_root)

	# Selection pane (top-right): click a row to toggle that unit's selection.
	var pane_panel := PanelContainer.new()
	pane_panel.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	pane_panel.position = Vector2(-244, 12)
	pane_panel.size = Vector2(228, 600)
	layer.add_child(pane_panel)
	_pane = VBoxContainer.new()
	var pane_title := Label.new()
	pane_title.name = PANE_TITLE_NAME
	pane_title.text = "Units — click to select\nGroups: 1-9 recall   Ctrl+1-9 assign"
	pane_title.add_theme_font_size_override("font_size", 12)
	_pane.add_child(pane_title)
	pane_panel.add_child(_pane)


func _spawn_armies() -> void:
	var player_x := -GameWorld.spawn_x
	var enemy_x := GameWorld.spawn_x
	# Auto-column any modded unit types missing from the layout.
	var layout := ARMY_LAYOUT.duplicate()
	var extra_z := 22.0
	for type_id in UnitData.TYPES.keys():
		if not layout.has(type_id):
			layout[type_id] = extra_z
			extra_z += COLUMN_GAP
	for type_id in layout:
		for i in UNITS_PER_COLUMN:
			var z := float(layout[type_id]) + (i - 1) * COLUMN_GAP
			_spawn_unit(type_id, 0, Vector3(player_x, 0, z))
			_spawn_unit(type_id, 1, Vector3(enemy_x, 0, z))


func _spawn_unit(type_id: String, team: int, pos: Vector3) -> Node3D:
	var u := UnitScript.new()
	u.name = "%s_%d" % [type_id, get_tree().get_node_count() ]
	add_child(u)
	u.setup(type_id, team)
	u.global_position = pos
	u.add_to_group("units")
	if team == 0:
		player_units.append(u)
	else:
		enemy_units.append(u)
	return u


# ---------------------------------------------------------------------------
# Input: selection and commands
# ---------------------------------------------------------------------------

func _unhandled_input(event: InputEvent) -> void:
	if battle_over:
		return

	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if OS.get_environment("TW_INPUT_DEBUG") != "":
			print("[BH] mouse btn pressed=%s index=%d pos=%s" % [mb.pressed, mb.button_index, mb.position])
		if mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT:
			_drag_active = true
			_drag_start = mb.position
			_drag_end = mb.position
			_drag_box.points = PackedVector2Array([mb.position, mb.position])
			_drag_box.visible = false
		elif not mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT and _drag_active:
			_drag_active = false
			if mb.position.distance_to(_drag_start) > 8.0:
				_box_select()
			else:
				_click_select(mb.position)
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_RIGHT:
			_drag_start = mb.position
			_rmb_dragging = true
			_update_order_preview()
		elif not mb.pressed and mb.button_index == MOUSE_BUTTON_RIGHT and _rmb_dragging:
			_rmb_dragging = false
			_clear_order_preview()
			if selection.size() > 0:
				_issue_move_order(mb.position)

	elif event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		_last_mouse_pos = mm.position
		if _drag_active:
			# Line2D.points returns a COPY, so element writes are lost —
			# rebuild the whole array and track the end separately.
			_drag_end = mm.position
			_drag_box.points = PackedVector2Array([_drag_start, mm.position])
			if _drag_start.distance_to(mm.position) > 8.0:
				_drag_box.visible = true
		elif _rmb_dragging:
			_update_order_preview()

	elif event is InputEventKey and event.pressed:
		var kc: int = event.keycode
		if event.ctrl_pressed and kc >= KEY_1 and kc <= KEY_9:
			_assign_group(kc - KEY_0)
		elif not event.shift_pressed and kc >= KEY_1 and kc <= KEY_9:
			_select_group(kc - KEY_0)
		elif event.shift_pressed and kc >= KEY_1 and kc <= KEY_5:
			_spawn_friendly_at_camera(SPAWN_TYPES[kc - KEY_1])
		elif kc == KEY_F12:
			_capture_screenshot("manual")
		elif kc == KEY_TAB:
			_select_all()
		elif kc == KEY_ESCAPE:
			_clear_selection()


func _alive(u) -> bool:
	# queue_free() leaves "previously freed" references behind; property
	# access on those throws, so always validate before touching a unit.
	return is_instance_valid(u) and not u.dead


func _ground_point_from_screen(screen_pos: Vector2) -> Vector3:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return Vector3.ZERO
	var from := cam.project_ray_origin(screen_pos)
	var dir := cam.project_ray_normal(screen_pos)
	if absf(dir.y) < 0.001:
		return from + dir * 200.0
	var t := -from.y / dir.y # intersect y = 0 plane
	if t < 0.0:
		t = 200.0
	return from + dir * t


const CLICK_PICK_RADIUS_PX := 48.0

func _click_select(screen_pos: Vector2) -> void:
	# Screen-space picking: project each unit to the screen and select the
	# closest one within a pixel radius. Works at any camera zoom/angle,
	# unlike a ground-ray pick which fails near the horizon.
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var best = null
	var best_dist := CLICK_PICK_RADIUS_PX
	for u in player_units:
		if not _alive(u):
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


func _box_select() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var rect := Rect2(
		Vector2(minf(_drag_start.x, _drag_end.x), minf(_drag_start.y, _drag_end.y)),
		(_drag_end - _drag_start).abs()
	)
	_clear_selection()
	for u in player_units:
		if not _alive(u):
			continue
		var sp := cam.unproject_position(u.global_position + Vector3(0, 1.2, 0))
		if rect.has_point(sp):
			u.set_selected(true)
			selection.append(u)


func _select_all() -> void:
	_clear_selection()
	for u in player_units:
		if _alive(u):
			u.set_selected(true)
			selection.append(u)


func _assign_group(n: int) -> void:
	if selection.is_empty():
		_status_label.text = "Nothing selected — select units first (LMB)"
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
		# Pressing the same key again ungroups the selection.
		for u in selection:
			g.erase(u)
		if g.is_empty():
			unit_groups.erase(n)
		_status_label.text = "Ungrouped selection from group %d" % n
	else:
		for u in selection:
			if _alive(u) and not g.has(u):
				g.append(u)
		_status_label.text = "Grouped %d units into group %d" % [g.size(), n]


func _select_group(n: int) -> void:
	_clear_selection()
	if unit_groups.has(n):
		for u in unit_groups[n]:
			if _alive(u):
				u.set_selected(true)
				selection.append(u)


func _refresh_pane() -> void:
	if _pane == null:
		return
	for i in range(_pane.get_child_count() - 1, -1, -1):
		var c := _pane.get_child(i)
		if c.name == PANE_TITLE_NAME:
			continue
		_pane.remove_child(c)
		c.free()
	for u in player_units:
		if not _alive(u):
			continue
		var data: Dictionary = UnitData.get_data(u.type_id)
		var tag := ""
		for g in unit_groups:
			if unit_groups[g].has(u):
				tag = " G%d" % g
				break
		var b := Button.new()
		b.name = "Row_%d" % u.get_instance_id()
		b.text = "%s%s  %d%%" % [str(data["display"]), tag, int(clampf(u.hp / u.max_hp, 0.0, 1.0) * 100.0)]
		b.add_theme_font_size_override("font_size", 12)
		b.self_modulate = Color(0.5, 0.8, 1.0) if u.selected else Color(0.9, 0.92, 0.95)
		var col: Color = data["color"]
		col.a = 1.0
		b.add_theme_color_override("font_color", col.lerp(Color.WHITE, 0.5))
		b.pressed.connect(_on_pane_row.bind(u))
		_pane.add_child(b)


func _on_pane_row(u) -> void:
	if not _alive(u):
		return
	if selection.has(u):
		selection.erase(u)
		u.set_selected(false)
	else:
		u.set_selected(true)
		selection.append(u)


func _clear_selection() -> void:
	for u in selection:
		if is_instance_valid(u):
			u.set_selected(false)
	selection.clear()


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
	if selection.is_empty():
		return
	var point := _ground_point_from_screen(screen_pos)
	var bound := GameWorld.map_half - 4.0
	point.x = clampf(point.x, -bound, bound)
	point.z = clampf(point.z, -bound, bound)

	# Right-clicking an enemy issues a focused attack order instead.
	var target = _enemy_near(point, 3.0)
	if target != null:
		for u in selection:
			if _alive(u):
				u.command_attack(target)
		return

	# Arrange selected units in a grid around the click point so they don't stack.
	var slots := _formation_slots(point)
	var idx := 0
	for u in selection:
		if not _alive(u):
			continue
		u.command_move(point, slots[idx] - point)
		idx += 1


# Grid formation slots around an origin. Shared by the live RMB drag preview
# and the issued orders so the preview always matches the real placement.
func _formation_slots(origin: Vector3) -> Array:
	var n := maxi(selection.size(), 1)
	var cols := int(ceil(sqrt(float(n))))
	var rows := int(ceil(float(n) / float(cols)))
	var spacing := 3.5
	var slots: Array = []
	var idx := 0
	for u in selection:
		if not _alive(u):
			continue
		var col := idx % cols
		var row := idx / cols
		slots.append(origin + Vector3(
			(col - (cols - 1) * 0.5) * spacing,
			0.0,
			(row - (rows - 1) * 0.5) * spacing))
		idx += 1
	return slots


func _update_order_preview() -> void:
	_clear_order_preview()
	if not _rmb_dragging or selection.is_empty():
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var point := _ground_point_from_screen(_last_mouse_pos)
	point.x = clampf(point.x, -46.0, 46.0)
	point.z = clampf(point.z, -46.0, 46.0)
	point.x = clampf(point.x, -(GameWorld.map_half - 4.0), GameWorld.map_half - 4.0)
	point.z = clampf(point.z, -(GameWorld.map_half - 4.0), GameWorld.map_half - 4.0)
	var over_enemy := _enemy_near(point, 4.0) != null
	var col := Color(1.0, 0.45, 0.45, 0.9) if over_enemy else Color(0.6, 1.0, 0.7, 0.9)
	for slot: Vector3 in _formation_slots(point):
		var line := Line2D.new()
		line.width = 2.0
		line.default_color = col
		for corner: Vector3 in [slot + Vector3(-0.9, 0, -0.9), slot + Vector3(0.9, 0, -0.9),
				slot + Vector3(0.9, 0, 0.9), slot + Vector3(-0.9, 0, 0.9)]:
			line.add_point(cam.unproject_position(corner))
		line.add_point(line.get_point_position(0))
		_preview_root.add_child(line)


func _clear_order_preview() -> void:
	for c in _preview_root.get_children():
		c.queue_free()


func _spawn_friendly_at_camera(type_id: String) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var fwd := -cam.global_basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var pos := cam.global_position + fwd * 25.0
	var bound := GameWorld.map_half - 4.0
	pos.x = clampf(pos.x, -bound, bound)
	pos.z = clampf(pos.z, -bound, bound)
	pos.y = 0.0
	_spawn_unit(type_id, 0, pos)


# ---------------------------------------------------------------------------
# Game loop: win detection and status
# ---------------------------------------------------------------------------

func _process(delta: float) -> void:
	player_units = player_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	enemy_units = enemy_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	selection = selection.filter(func(u): return is_instance_valid(u) and not u.dead)

	# Autoscreenshot support for remote/headless testing.
	if _shot_count < MAX_AUTOSHOOTS:
		_shot_timer += delta
		if _shot_timer >= AUTOSHOT_INTERVAL:
			_shot_timer = 0.0
			_capture_screenshot("auto")

	# Selection pane refresh (throttled).
	_pane_refresh -= delta
	if _pane_refresh <= 0.0:
		_pane_refresh = 0.3
		_refresh_pane()

	if battle_over:
		return

	if player_units.is_empty():
		_end_battle("DEFEAT — your army was wiped out")
	elif enemy_units.is_empty():
		_end_battle("VICTORY — the enemy army is destroyed")


func _capture_screenshot(tag: String) -> void:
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


func _end_battle(message: String) -> void:
	battle_over = true
	print("[BattleManager] Battle over: ", message)
	_status_label.text = message
	_status_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.2))
	_status_label.add_theme_font_size_override("font_size", 36)


func _physics_process(_delta: float) -> void:
	if battle_over:
		return
	_status_label.text = "Player: %d units    Enemy: %d units" % [player_units.size(), enemy_units.size()]