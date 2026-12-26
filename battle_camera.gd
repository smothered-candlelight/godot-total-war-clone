extends Camera3D

# Total War style RTS camera.
#
# Input model — every gesture is configurable in data/settings.json -> "camera",
# and ALL of them can be used at the same time / interleaved (keyboard state is
# polled each frame while drag gestures accumulate separately, so nothing waits
# for anything else):
#   WASD            move along the yaw plane (screen-relative, pitch independent)
#   Z / X           raise / lower camera height
#   Q / E           rotate yaw, R / F pitch
#   Mouse wheel     scroll the camera UP / DOWN ("wheel_mode": "vertical"), or
#                   dolly along the view direction ("dolly_zoom")
#   Middle-drag     ORBIT: spin the view around world-up (yaw) and pitch
#                   ("rotate_button", default "middle")
#   Pan button drag translate the camera in screen space ("pan_button",
#                   default "none"; e.g. set it to "right" or "shift+middle")
#
# The wheel is handled event-driven rather than action-driven: a wheel notch is
# a single press+release inside one frame, so an `Input.is_action_pressed()`
# poll in _process() never observes it (this was the original dead-wheel bug).
# Each notch adds to a smoothed accumulator instead, which both fixes that bug
# and gives scroll a fluid, non-jerky feel.

const Settings := preload("res://scripts/settings.gd")

@export var move_speed: float = 50.0
@export var rotation_speed: float = 90.0 # degrees per second (keys)
@export var zoom_speed: float = 30.0 # metres/sec along the view direction

var min_height := 2.0
var max_height := 120.0

# Smoothed input accumulators: metres of vertical/dolly travel, pixels of
# rotation-drag or pan-drag.
var _wheel_target := 0.0
var _drag_target := Vector2.ZERO
var _drag_active := false
var _drag_mode := "" # "rotate" | "pan" | ""
var _drag_smoothing := 12.0

# Configured buttons (see _button_from_token) plus the modifier each requires.
var _rotate_button_index: int = MOUSE_BUTTON_MIDDLE
var _rotate_mod: int = 0
var _rotate_enabled := true
var _pan_button_index: int = MOUSE_BUTTON_NONE
var _pan_mod: int = 0
var _pan_enabled := true
var _rotate_sens := 0.2 # degrees of view rotation per pixel of drag

# Orbit cursor-lock (Phase 11): while a rotate-drag is held, the OS cursor is
# warped back to the screen centre whenever it drifts past `_orbit_recenter_px`
# from the centre. Long orbits then never run out of mouse travel — the cursor
# is temporarily "locked" to the middle and keeps orbiting infinitely.
var _orbit_warp := true
var _orbit_recenter_px := 240.0
var _warp_echo := false # swallow the synthetic motion our own warp generates
var _warp_echo_rel := Vector2.ZERO
var _pitch_min_deg := -85.0
var _pitch_max_deg := 25.0

var _wheel_mode_vertical := true
var _wheel_step := 6.0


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
	_wheel_step = maxf(absf(Settings.getf("camera.wheel_step", 6.0)), 0.1)
	_drag_smoothing = maxf(Settings.getf("camera.drag_smoothing", 12.0), 1.0)
	_rotate_enabled = bool(Settings.getf("camera.rotate_enabled", 1.0) != 0.0)
	_pan_enabled = bool(Settings.getf("camera.pan_enabled", 1.0) != 0.0)
	_rotate_sens = absf(Settings.getf("camera.drag_rotate_sensitivity", 0.2))
	_pitch_min_deg = Settings.getf("camera.pitch_min_deg", -85.0)
	_pitch_max_deg = Settings.getf("camera.pitch_max_deg", 25.0)
	var rb: Dictionary = Settings.parse_button(
			str(Settings.gets("camera.rotate_button", "middle")))
	_rotate_button_index = int(rb.get("button", MOUSE_BUTTON_MIDDLE))
	_rotate_mod = int(rb.get("mask", 0))
	var pb: Dictionary = Settings.parse_button(
			str(Settings.gets("camera.pan_button", "none")))
	_pan_button_index = int(pb.get("button", MOUSE_BUTTON_NONE))
	_pan_mod = int(pb.get("mask", 0))
	_orbit_warp = bool(Settings.getf("camera.orbit_warp_enabled", true))
	_orbit_recenter_px = maxf(Settings.getf("camera.orbit_recenter_px", 240.0), 32.0)


# ---------------------------------------------------------------------------
# Input
# ---------------------------------------------------------------------------

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.pressed:
			if mb.button_index == MOUSE_BUTTON_WHEEL_UP:
				_wheel_target += _wheel_step
			elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
				_wheel_target -= _wheel_step
			elif not _drag_active:
				# First matching button press owns the drag. Keyboard state is
				# unaffected, so keys keep working mid-drag (and vice versa).
				if _rotate_enabled and _button_matches(mb, _rotate_button_index, _rotate_mod):
					_begin_drag("rotate")
				elif _pan_enabled and _button_matches(mb, _pan_button_index, _pan_mod):
					_begin_drag("pan")
		else:
			if mb.button_index == _rotate_button_index \
					and _drag_active and _drag_mode == "rotate":
				_end_drag()
			elif mb.button_index == _pan_button_index \
					and _drag_active and _drag_mode == "pan":
				_end_drag()
	elif event is InputEventMouseMotion and _drag_active:
		_feed_drag_motion(event)


# Feed one motion's relative travel into the drag accumulator, ignoring the
# single synthetic echo produced when we warp the cursor back to centre.
func _feed_drag_motion(event: InputEventMouseMotion) -> void:
	if _warp_echo and event.relative.length_squared() > 0.0 \
			and (event.relative - _warp_echo_rel).length() < 8.0:
		_warp_echo = false # our own warp's jump, not player motion
		return
	# Accumulate screen-space travel; applied smoothly in _process().
	_drag_target += event.relative


func _begin_drag(mode: String) -> void:
	_drag_active = true
	_drag_mode = mode
	_drag_target = Vector2.ZERO


func _end_drag() -> void:
	_drag_active = false
	_drag_mode = ""
	_drag_target = Vector2.ZERO


static func _button_matches(mb: InputEventMouseButton, button_index: int, mod_mask: int) -> bool:
	if button_index == MOUSE_BUTTON_NONE or mb.button_index != button_index:
		return false
	if mod_mask == 0:
		return true
	var mods := (mb as InputEventWithModifiers).get_modifiers_mask()
	return (mods & mod_mask) == mod_mask


# ---------------------------------------------------------------------------
# Per-frame application (smoothed, so gestures feel weighty rather than jumpy)
# ---------------------------------------------------------------------------

func _process(delta: float) -> void:
	var direction := Vector3.ZERO
	# Keyboard state is polled directly, independent of any drag gesture.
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

	_apply_orbit_warp()
	_apply_drag(delta)
	_apply_wheel(delta)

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
	_rotate_by(rotation_amounts.x * rotation_step, rotation_amounts.y * rotation_step)


# Temporarily lock the cursor to screen centre during a rotate-drag: whenever
# it drifts past the recenter radius, warp it straight back so the orbit keeps
# accumulating motion no matter how far the user sweeps.
func _apply_orbit_warp() -> void:
	if not _drag_active or _drag_mode != "rotate" or not _orbit_warp:
		return
	var vp := get_viewport()
	if vp == null:
		return
	var size := vp.get_visible_rect().size
	if size.x < 32.0 or size.y < 32.0:
		return # headless / tiny viewports: nothing to warp
	var center := size * 0.5
	var cursor := DisplayServer.mouse_get_position()
	if Vector2(cursor).distance_to(center) > _orbit_recenter_px:
		_warp_echo = true
		_warp_echo_rel = center - Vector2(cursor)
		DisplayServer.warp_mouse(Vector2i(roundi(center.x), roundi(center.y)))


func _apply_drag(delta: float) -> void:
	if not _drag_active or _drag_target.is_zero_approx():
		return
	var k := clampf(_drag_smoothing * delta, 0.0, 1.0)
	var applied := _drag_target * k
	_drag_target -= applied
	if _drag_mode == "rotate":
		# Dragging right spins the view right; dragging down tilts the camera
		# further down (clamped by pitch_min/max_deg so it can never flip).
		_rotate_by(-applied.y * deg_to_rad(_rotate_sens), -applied.x * deg_to_rad(_rotate_sens))
	elif _drag_mode == "pan":
		_apply_pan(applied)


# Rotates pitch (around the camera's local right axis) then yaw (around world
# up), keeping pitch inside [pitch_min_deg, pitch_max_deg].
func _rotate_by(pitch_rad: float, yaw_rad: float) -> void:
	if not is_zero_approx(pitch_rad):
		var fwd := -global_basis.z
		var cur := asin(clampf(fwd.y, -1.0, 1.0))
		var target := clampf(cur + pitch_rad, deg_to_rad(_pitch_min_deg), deg_to_rad(_pitch_max_deg))
		rotate_object_local(Vector3.RIGHT, target - cur)
	if not is_zero_approx(yaw_rad):
		global_rotate(Vector3.UP, yaw_rad)


# Mouse wheel: smooth exponential approach toward the accumulated offset.
func _apply_wheel(delta: float) -> void:
	if is_zero_approx(_wheel_target):
		return
	var k := clampf(Settings.getf("camera.wheel_smoothing", 12.0) * delta, 0.0, 1.0)
	var move := _wheel_target * k
	_wheel_target -= move
	if _wheel_mode_vertical:
		global_position.y += move
	else:
		# Dolly along the view direction (the old zoom behaviour), scaled by the
		# camera's own zoom speed so both modes feel comparable.
		global_position += (-global_basis.z) * move * clampf(
				zoom_speed / maxf(zoom_speed, 0.1), 0.25, 4.0)


# Drag-pan: convert accumulated screen pixels into ground-plane travel.
func _apply_pan(applied: Vector2) -> void:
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