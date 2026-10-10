extends Camera3D

@export var speed = 1

var target_velocity = Vector3.ZERO

# Called when the node enters the scene tree for the first time.
func _ready() -> void:
	pass # Replace with function body.


# Called every frame. 'delta' is the elapsed time since the previous frame.
func _process(delta: float) -> void:
	var current_direction = Vector3(0, 0, 1)
	current_direction = current_direction.rotated(Vector3(1, 0, 0), self.rotation[0])
	current_direction = current_direction.rotated(Vector3(0, 1, 0), self.rotation[1])
	current_direction = current_direction.rotated(Vector3(0, 0, 1), self.rotation[2])
	#print(current_direction)
	var cross_direction = current_direction.rotated(Vector3(0, 1, 0), PI/2)
	#print(cross_direction)
	var top_direction = current_direction.rotated(Vector3(1, 0, 0), PI/2)
	#print(top_direction)
	
	var direction = Vector3.ZERO
	# take inputs
	if Input.is_action_pressed("camera_backward"):
		direction += current_direction
	if Input.is_action_pressed("camera_forward"):
		direction -= current_direction
	if Input.is_action_pressed("camera_left"):
		direction -= cross_direction
	if Input.is_action_pressed("camera_right"):
		direction += cross_direction
	if Input.is_action_pressed("camera_down"):
		direction += top_direction
	if Input.is_action_pressed("camera_up"):
		direction -= top_direction

	if direction != Vector3.ZERO:
		direction = direction.normalized()
	
	var rotation_amounts = Vector3.ZERO
	if Input.is_action_pressed("camera_rotate_up"):
		rotation_amounts.x += 1
	if Input.is_action_pressed("camera_rotate_down"):
		rotation_amounts.x -= 1
	if Input.is_action_pressed("camera_rotate_left"):
		rotation_amounts.y -= 1
	if Input.is_action_pressed("camera_rotate_right"):
		rotation_amounts.y += 1
	
	if rotation_amounts != Vector3.ZERO:
		rotation_amounts = rotation_amounts.normalized() * PI/180 * speed
	
	self.translate(direction * speed)
	self.rotate(Vector3(1, 0, 0), rotation_amounts.x)
	self.rotate(Vector3(0, 1, 0), rotation_amounts.y)
	self.rotate(Vector3(0, 0, 1), rotation_amounts.z)	
