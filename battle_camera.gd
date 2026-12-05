extends Camera3D

@export var move_speed: float = 50.0
@export var rotation_speed: float = 90.0 #degrees
@export var zoom_speed: float = 30.0 # meters/sec along the view direction

const MIN_HEIGHT := 2.0
const MAX_HEIGHT := 120.0

# Called when the node enters the scene tree for the first time.
func _ready() -> void:
	pass # Replace with function body.


# Called every frame. 'delta' is the elapsed time since the previous frame.
func _process(delta: float) -> void:
	
	var direction = Vector3.ZERO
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

	# Zoom: mouse wheel dollies the camera along its view direction.
	var zoom := 0.0
	if Input.is_action_pressed("camera_zoom_in"):
		zoom += 1.0
	if Input.is_action_pressed("camera_zoom_out"):
		zoom -= 1.0
	if zoom != 0.0:
		global_position += (-global_basis.z) * zoom * zoom_speed * delta

	# Keep the camera within a sane height band.
	global_position.y = clampf(global_position.y, MIN_HEIGHT, MAX_HEIGHT)
	
	var rotation_amounts = Vector2.ZERO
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
