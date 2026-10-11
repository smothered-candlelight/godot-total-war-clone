extends Camera3D

@export var move_speed: float = 50.0
@export var rotation_speed: float = 90.0 #degrees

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
	
	global_position += global_basis * direction * move_speed * delta

	rotate_object_local(Vector3.RIGHT, rotation_amounts.x * rotation_step)
	global_rotate(Vector3.UP, rotation_amounts.y * rotation_step)
