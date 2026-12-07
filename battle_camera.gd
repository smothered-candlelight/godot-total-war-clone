extends Camera3D

# Total War style RTS camera (Phase 7 rework).
#
# Input model (all of it configurable in data/settings.json -> "camera"):
#   WASD          move along the yaw plane (screen-relative, pitch independent)
#   Z / X         raise / lower camera height
#   Q / E         rotate yaw, R / F pitch
#   Mouse wheel   scroll the camera UP / DOWN ("wheel_mode": "vertical"), or
#                 dolly along the view direction ("dolly_zoom")
#   Middle-drag   pan (hold the pan button and move the mouse)
#
# Wheel handling is deliberately event-driven rather than action-driven: a
# wheel notch is a single press+release inside one frame, so an
# `Input.is_action_pressed()` poll in _process() could easily miss it (or,
# worse, latch "pressed" forever because no release ever arrives). Each notch
# adds to a smoothed accumulator instead, which both fixes the dead-wheel bug
# and gives scroll a fluid, non-jerky feel.

const Settings := preload("res://scripts/settings.gd")

@export var move_speed: float = 50.0
@export var rotation_speed: float = 90.0 # degrees
@export var zoom_speed: float = 30.0 # metres/sec along the view direction

var min_height := 2.0
var max_height := 120.0

# Smoothed input accumulators (metres of vertical/dolly travel, pixels of pan).
var _wheel_target := 0.0
var _pan_target := Vector2.ZERO
var _pan_active := false
var _pan_button_index: int = MOUSE_BUTTON_MIDDLE
var _wheel_mode_vertical := true
var _pan_enabled := true
var _wheel_smoothing := 12.0


func _ready() -> void:
	Settings.ensure_loaded()
	Settings.apply_camera_bindings()
	_apply_settings()


func _apply_settings() -> void:
	move_speed = Settings.getf("camera.move_speed", move_speed)
	rotation_speed = Settings.getf("camera.rotation_speed", rotation_speed)
	zoom_speed = Settings.getf("camera.zoom_speed", zoom_speed)
	min_height = Settings.getf("camera.min_height", min_height)
	max_height = Settings.getf("camera.max_height", max_height)
	_wheel_mode_vertical = str(Settings.gets("camera.wheel_mode", "vertical")) != "dolly_zoom"
	_pan_button_index = _button_from_name(str(Settings.gets("camera.pan_button", "middle")))
	_pan_enabled = bool(Settings.getf("camera.pan_enabled", 1.0) != 0.0)
	_wheel_smoothing = maxf(Settings.getf("camera.wheel_smoothing", 12.0), 1.0)


static func _button_from_name(name: String) -> int:
	match name.strip_edges().to_lower():
		"right":
			return MOUSE_BUTTON_RIGHT
		"left":
			return MOUSE_BUTTON_LEFT
		"middle":
			return MOUSE_BUTTON_MIDDLE
	return MOUSE_BUTTON_MIDDLE


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.pressed:
			if mb.button_index == MOUSE_BUTTON_WHEEL_UP:
				_wheel_target += _wheel_step()
			elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
				_wheel_target -= _wheel_step()
			elif mb.button_index == _pan_button_index and _pan_enabled:
				_pan_active = true
				_pan_target = Vector2.ZERO
		else:
			if mb.button_index == _pan_button_index:
				_pan_active = false
	elif event is InputEventMouseMotion and _pan_active:
		# Accumulate screen-space travel; applied smoothly in _process().
		_pan_target += event.relative


func _wheel_step() -> float:
	var s := Settings.getf("camera.wheel_step", 6.0)
	return maxf(absf(s), 0.1)


func _pan_world_per_pixel() -> float:
	var vp := get_viewport()
	var h_px := 720.0
	if vp != null:
		h_px = maxf(float(vp.get_visible_rect().size.y), 1.0)
	var fwd := -global_basis.z
	var t := 100.0
	if absf(fwd.y) > 0.01:
		t = -global_position.y / fwd.y
	t = clampf(absf(t), 10.0, 600.0)
	return 2.0 * tan(deg_to_rad(fov * 0.5)) * t / h_px


func _process(delta: float) -> void:
	var direction := Vector3.ZERO
	# take inputs
	if Input.is_action_pressed("camera_backward"):
		direction.z += 1
	if Input.is_action_pressed("camera_forward"):
		direction.z -= 1
	if Input.is_action_pressed("camera_left"):
		direction.x -= 1
	if Input.is_action_pressed("camera_right"):
		direction.x += 1
	if Input.is_action_pressed("camera_down"):
		direction.y -= 1
	if Input.is_action_pressed("camera_up"):
		direction.y += 1

	if direction != Vector3.ZERO:
		direction = direction.normalized()

	# Total War-style movement: WASD stays aligned to the horizontal plane
	# based on camera yaw only, so pitching the camera up/down does not tilt
	# the movement direction. Project the camera basis onto XZ (zero out Y).
	var move_dir := Vector3.ZERO
	if direction.x != 0.0 or direction.z != 0.0:
		var cam_forward := -global_basis.z
		cam_forward.y = 0.0
		if cam_forward.length_squared() < 0.001:
			# Looking straight up or down: fall back to the projected right vector.
			cam_forward = global_basis.x
			cam_forward.y = 0.0
		var cam_right := global_basis.x
		cam_right.y = 0.0
		move_dir = cam_right * direction.x + cam_forward * (-direction.z)
		move_dir = move_dir.normalized()
		global_position += move_dir * move_speed * delta

	# Vertical movement stays world-aligned (independent of camera pitch).
	if direction.y != 0.0:
		global_position.y += direction.y * move_speed * delta

	_apply_wheel(delta)
	_apply_pan(delta)

	# Keep the camera within a sane height band.
	global_position.y = clampf(global_position.y, min_height, max_height)

	var rotation_amounts := Vector2.ZERO
	if Input.is_action_pressed("camera_rotate_up"):
		rotation_amounts.x += 1
	if Input.is_action_pressed("camera_rotate_down"):
		rotation_amounts.x -= 1
	if Input.is_action_pressed("camera_rotate_left"):
		rotation_amounts.y += 1
	if Input.is_action_pressed("camera_rotate_right"):
		rotation_amounts.y -= 1

	if rotation_amounts != Vector2.ZERO:
		rotation_amounts = rotation_amounts.normalized()

	var rotation_step := deg_to_rad(rotation_speed) * delta

	rotate_object_local(Vector3.RIGHT, rotation_amounts.x * rotation_step)
	global_rotate(Vector3.UP, rotation_amounts.y * rotation_step)


# Mouse wheel: smooth exponential approach toward the accumulated offset.
func _apply_wheel(delta: float) -> void:
	if is_zero_approx(_wheel_target):
		return
	var k := clampf(_wheel_smoothing * delta, 0.0, 1.0)
	var move := _wheel_target * k
	_wheel_target -= move
	if _wheel_mode_vertical:
		global_position.y += move
	else:
		# Dolly along the view direction (the old zoom behaviour), scaled by the
		# camera's own zoom speed so both modes feel comparable.
		global_position += (-global_basis.z) * move * clampf(
				zoom_speed / maxf(Settings.getf("camera.zoom_speed", 30.0), 0.1), 0.25, 4.0)


# Middle-drag pan: convert accumulated screen pixels into ground-plane travel.
func _apply_pan(delta: float) -> void:
	if not _pan_active or _pan_target.is_zero_approx():
		return
	var k := clampf(_wheel_smoothing * delta, 0.0, 1.0)
	var applied := _pan_target * k
	_pan_target -= applied
	var wpp := _pan_world_per_pixel() * Settings.getf("camera.pan_speed", 1.0)
	var cam_right := global_basis.x
	cam_right.y = 0.0
	if cam_right.length_squared() > 0.001:
		cam_right = cam_right.normalized()
	var cam_fwd := -global_basis.z
	cam_fwd.y = 0.0
	if cam_fwd.length_squared() > 0.001:
		cam_fwd = cam_fwd.normalized()
	global_position += (-cam_right * applied.x - cam_fwd * applied.y) * wpp