extends Node3D

const UnitScript := preload("res://scripts/unit.gd")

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

var player_units: Array = [] # of Unit
var enemy_units: Array = [] # of Unit
var selection: Array = [] # of Unit
var battle_over := false

var _drag_active := false
var _drag_start := Vector2.ZERO
var _drag_box: Line2D
var _status_label: Label


func _ready() -> void:
	_build_ui()
	_spawn_armies()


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
	help.text = "LMB: select   Drag LMB: box select   RMB ground: move order\n" \
		+ "RMB on enemy: attack order   Tab: select all   Esc: deselect\n" \
		+ "1-5: spawn friendly unit\n" \
		+ "WASD: move   Wheel: zoom   Z/X: up/down   QEF R: rotate"
	layer.add_child(help)

	_drag_box = Line2D.new()
	_drag_box.width = 1.5
	_drag_box.default_color = Color(0.3, 0.8, 1.0, 0.9)
	_drag_box.visible = false
	_drag_box.add_point(Vector2.ZERO)
	_drag_box.add_point(Vector2.ZERO)
	layer.add_child(_drag_box)


func _spawn_armies() -> void:
	var player_x := -30.0
	var enemy_x := 30.0
	for type_id in ARMY_LAYOUT.keys():
		for i in UNITS_PER_COLUMN:
			var z := float(ARMY_LAYOUT[type_id]) + (i - 1) * COLUMN_GAP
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
		if mb.pressed:
			if mb.button_index == MOUSE_BUTTON_LEFT:
				_drag_active = true
				_drag_start = mb.position
				_drag_box.points = [mb.position, mb.position]
				_drag_box.visible = false
			elif mb.button_index == MOUSE_BUTTON_RIGHT:
				_issue_move_order(mb.position)
		elif mb.button_index == MOUSE_BUTTON_LEFT and _drag_active:
			_drag_active = false
			if mb.position.distance_to(_drag_start) > 8.0:
				_box_select()
			else:
				_click_select(mb.position)

	elif event is InputEventMouseMotion and _drag_active:
		var mm := event as InputEventMouseMotion
		_drag_box.points[1] = mm.position
		if _drag_start.distance_to(mm.position) > 8.0:
			_drag_box.visible = true

	elif event is InputEventKey and event.pressed:
		match event.keycode:
			KEY_TAB:
				_select_all()
			KEY_ESCAPE:
				_clear_selection()
			KEY_1, KEY_2, KEY_3, KEY_4, KEY_5:
				_spawn_friendly_at_camera(["archer", "sword", "spear", "pike", "cavalry"][event.keycode - KEY_1])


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


func _click_select(screen_pos: Vector2) -> void:
	var point := _ground_point_from_screen(screen_pos)
	var best = null
	var best_dist := 3.0
	for u in player_units:
		if not _alive(u):
			continue
		var d := Vector2(point.x - u.global_position.x, point.z - u.global_position.z).length()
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
	var rect := Rect2(_drag_start, Vector2.ZERO)
	rect = Rect2(
		Vector2(minf(_drag_start.x, _drag_box.points[1].x), minf(_drag_start.y, _drag_box.points[1].y)),
		(_drag_box.points[1] - _drag_start).abs()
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
	point.x = clampf(point.x, -46.0, 46.0)
	point.z = clampf(point.z, -46.0, 46.0)

	# Right-clicking an enemy issues a focused attack order instead.
	var target = _enemy_near(point, 3.0)
	if target != null:
		for u in selection:
			if _alive(u):
				u.command_attack(target)
		return

	# Arrange selected units in a grid around the click point so they don't stack.
	var cols := int(ceil(sqrt(float(selection.size()))))
	var rows := int(ceil(float(selection.size()) / float(cols)))
	var spacing := 3.5
	var idx := 0
	for u in selection:
		if not _alive(u):
			continue
		var col := idx % cols
		var row := idx / cols
		var offset := Vector3(
			(col - (cols - 1) * 0.5) * spacing,
			0.0,
			(row - (rows - 1) * 0.5) * spacing
		)
		u.command_move(point, offset)
		idx += 1


func _spawn_friendly_at_camera(type_id: String) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var fwd := -cam.global_basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var pos := cam.global_position + fwd * 25.0
	pos.x = clampf(pos.x, -46.0, 46.0)
	pos.z = clampf(pos.z, -46.0, 46.0)
	pos.y = 0.0
	_spawn_unit(type_id, 0, pos)


# ---------------------------------------------------------------------------
# Game loop: win detection and status
# ---------------------------------------------------------------------------

func _process(_delta: float) -> void:
	player_units = player_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	enemy_units = enemy_units.filter(func(u): return is_instance_valid(u) and not u.dead)
	selection = selection.filter(func(u): return is_instance_valid(u) and not u.dead)

	if battle_over:
		return

	if player_units.is_empty():
		_end_battle("DEFEAT — your army was wiped out")
	elif enemy_units.is_empty():
		_end_battle("VICTORY — the enemy army is destroyed")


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