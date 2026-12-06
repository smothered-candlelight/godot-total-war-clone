class_name Unit
extends Node3D

const UnitData := preload("res://scripts/unit_data.gd")

const SEPARATION_RADIUS := 2.0
const ATTACK_TICK := 1.0 # seconds between attack ticks
const LABEL_UPDATE_INTERVAL := 0.25
const CHASE_RANGE_FACTOR := 1.5 # ranged units chase up to this x range

var type_id: String = "sword"
var team: int = 0 # 0 = player (blue-ish), 1 = enemy (red-ish)
var hp: float = 100.0
var max_hp: float = 100.0
var dead: bool = false

var target_pos: Vector3 = Vector3.ZERO
var has_move_order: bool = false
var attack_target = null # Unit; focused-fire order from the player
var selected: bool = false

var _attack_cd := 0.0
var _label_timer := 0.0
var _fighting := false

var _blob: MeshInstance3D
var _label: Label3D
var _ring: MeshInstance3D
var _base_material: StandardMaterial3D


func setup(p_type_id: String, p_team: int) -> void:
	type_id = p_type_id
	team = p_team
	var data: Dictionary = UnitData.get_data(type_id)
	max_hp = float(data["max_hp"])
	hp = max_hp
	_build_visuals(data)


func _build_visuals(data: Dictionary) -> void:
	# Blob body: a colored box standing on the ground.
	var mesh := BoxMesh.new()
	mesh.size = Vector3(1.6, 1.4, 1.6)
	_blob = MeshInstance3D.new()
	_blob.mesh = mesh
	_blob.position = Vector3(0, 0.7, 0)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = _team_tint(data["color"] as Color)
	_base_material = mat
	_blob.material_override = mat
	add_child(_blob)

	# Selection ring (hidden until selected).
	var ring_mesh := CylinderMesh.new()
	ring_mesh.top_radius = 1.3
	ring_mesh.bottom_radius = 1.3
	ring_mesh.height = 0.05
	_ring = MeshInstance3D.new()
	_ring.mesh = ring_mesh
	var ring_mat := StandardMaterial3D.new()
	ring_mat.albedo_color = Color(1.0, 0.9, 0.2)
	ring_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_ring.material_override = ring_mat
	_ring.position = Vector3(0, 0.05, 0)
	_ring.visible = false
	add_child(_ring)

	# Name + HP label floating above.
	_label = Label3D.new()
	_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_label.font_size = 40
	_label.position = Vector3(0, 2.4, 0)
	_label.modulate = Color(0.85, 0.85, 0.85) if team == 0 else Color(1.0, 0.7, 0.7)
	add_child(_label)
	_refresh_label()


func _team_tint(c: Color) -> Color:
	# Brighten for the player, darken for the enemy so teams read at a glance.
	return c if team == 0 else c.darkened(0.35)


func set_selected(v: bool) -> void:
	selected = v
	if _ring:
		_ring.visible = v


func command_move(p_target: Vector3, p_offset: Vector3) -> void:
	target_pos = p_target + p_offset
	has_move_order = true
	attack_target = null


func command_attack(target) -> void:
	attack_target = target
	has_move_order = false


func _resolve_enemy(chase_range: float):
	# A focused attack order overrides nearest-enemy targeting and lets the
	# unit pursue its target anywhere on the field.
	if attack_target != null:
		if is_instance_valid(attack_target) and not attack_target.dead:
			return attack_target
		attack_target = null
	return _nearest_enemy(chase_range)


func _nearest_enemy(max_range: float) -> Node3D:
	var best: Node3D = null
	var best_dist := max_range
	for u in get_tree().get_nodes_in_group("units"):
		var other := u as Unit
		if other == null or not is_instance_valid(other) or other.dead or other.team == team:
			continue
		var d := global_position.distance_to(other.global_position)
		if d < best_dist:
			best_dist = d
			best = other
	return best


func _refresh_label() -> void:
	if _label == null:
		return
	var data: Dictionary = UnitData.get_data(type_id)
	var pct := int(clamp(hp / max_hp, 0.0, 1.0) * 100.0)
	_label.text = "%s  %d%%" % [data["display"], pct]


func _process(delta: float) -> void:
	if dead:
		return

	var data: Dictionary = UnitData.get_data(type_id)
	var atk_range := float(data["atk_range"])
	var chase_range := atk_range * CHASE_RANGE_FACTOR if data["ranged"] else atk_range + 2.0

	_attack_cd = maxf(_attack_cd - delta, 0.0)

	# --- Combat ---------------------------------------------------------
	# Shooting no longer blocks movement: units fight and march at once,
	# so an explicit move order always relocates the unit (this fixes
	# archers refusing to move while any enemy was alive).
	var enemy = _resolve_enemy(chase_range)
	var in_weapon_range := false
	if enemy != null:
		in_weapon_range = global_position.distance_to(enemy.global_position) <= float(data["atk_range"]) + 0.5
	_fighting = in_weapon_range
	if enemy != null and in_weapon_range and _attack_cd <= 0.0:
		_attack_cd = ATTACK_TICK
		var mult: float = UnitData.damage_multiplier(type_id, enemy.type_id)
		var variance := randf_range(0.9, 1.1)
		enemy.take_damage(float(data["atk"]) * mult * variance)
	if enemy != null and in_weapon_range and not has_move_order:
		_face_towards(enemy.global_position)

	# --- Movement -------------------------------------------------------
	if has_move_order and global_position.distance_to(target_pos) > 0.4:
		_move_towards(target_pos, float(data["speed"]), delta)
	elif attack_target != null and is_instance_valid(attack_target) and not attack_target.dead:
		# Pursue a focused attack order.
		_move_towards(attack_target.global_position, float(data["speed"]), delta)
	elif enemy != null and not in_weapon_range and not bool(data["ranged"]):
		# Chase a melee-band enemy that is out of weapon range.
		_move_towards(enemy.global_position, float(data["speed"]), delta)
	elif team == 1 and not has_move_order:
		# Simple enemy AI: advance toward the nearest player unit.
		var prey := _nearest_enemy(200.0)
		if prey:
			_move_towards(prey.global_position, float(data["speed"]) * 0.6, delta)

	_label_timer -= delta
	if _label_timer <= 0.0:
		_label_timer = LABEL_UPDATE_INTERVAL
		_refresh_label()


func _face_towards(p: Vector3) -> void:
	var dir := p - global_position
	dir.y = 0.0
	if dir.length_squared() > 0.01:
		var target := global_position + dir
		if target.is_zero_approx():
			target = global_position + dir.normalized()
		global_basis = global_basis.looking_at(target, Vector3.UP)


func _move_towards(p: Vector3, speed: float, delta: float) -> void:
	var dir := p - global_position
	dir.y = 0.0
	dir = dir.normalized()

	# Separation: push away from other units crowding this one.
	for u in get_tree().get_nodes_in_group("units"):
		var other := u as Unit
		if other == null or other == self or not is_instance_valid(other) or other.dead:
			continue
		var offset := global_position - other.global_position
		offset.y = 0.0
		var d := offset.length()
		if d < SEPARATION_RADIUS and d > 0.01:
			dir += (offset / d) * (SEPARATION_RADIUS - d)

	dir = dir.normalized()
	# Terrain matters: roads speed units up, forests/rivers slow them down.
	# Node lookup (not the autoload identifier) so headless -s test runs work too.
	var gw := get_node_or_null("/root/GameWorld")
	var terrain_mult := 1.0
	var bound := 76.0
	if gw != null:
		terrain_mult = float(gw.speed_mult_at(global_position))
		bound = float(gw.map_half) - 4.0
	global_position += dir * speed * terrain_mult * delta
	global_position.x = clampf(global_position.x, -bound, bound)
	global_position.z = clampf(global_position.z, -bound, bound)


func take_damage(amount: float) -> void:
	if dead:
		return
	hp -= amount
	if hp <= 0.0:
		_die()


func _die() -> void:
	dead = true
	set_selected(false)
	has_move_order = false
	var tween := create_tween()
	tween.tween_property(_blob, "scale", Vector3(0.1, 0.1, 0.1), 0.4)
	tween.tween_callback(queue_free)