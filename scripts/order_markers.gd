extends Node3D

# Ground markers for the current selection (Phase 8):
#   * a flat arrow drawn from every selected unit toward its active order —
#     cyan for a move order, red for a focused attack order;
#   * a translucent range disc under ranged units when they are selected, so the
#     player can see how far they can shoot before firing.
#
# Everything is pooled: one ArrayMesh per arrow and one per ring size (a unit
# radius-1 disc scaled up), so selecting 60 units costs no mesh building.

const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")

const ARROW_COLOR_MOVE := Color(0.25, 0.9, 1.0, 1.0)
const ARROW_COLOR_ATTACK := Color(1.0, 0.35, 0.25, 1.0)
const RING_COLOR := Color(0.6, 0.9, 1.0, 0.28)

const ARROW_LENGTH := 12.0 # metres
const ARROW_WIDTH := 3.4
const ARROW_HEAD := 3.6 # length of the arrowhead triangle
const ARROW_LIFT := 0.35 # metres above the unit, to sit clear of the ground
const OUTLINE_SCALE := 1.45 # dark backing arrow that makes it legible anywhere
const OUTLINE_COLOR := Color(0.05, 0.07, 0.12, 0.9)
const RING_SEGMENTS := 64
const RING_MAX_BAND := 2.0 # a ring band is drawn at full opacity, so keep it slim
const ONE_XZ := Vector3(1.0, 0.0, 1.0)
# Cap simultaneous pooled ground markers so selecting 2,000+ units never spawns
# 6,000 MeshInstance3D nodes and stalls/crashes rendering.
const MAX_MARKERS := 160

var _arrow_pool: Array = []
var _ring_pool: Array = []
var _arrow_mesh: ArrayMesh
var _ring_meshes: Dictionary = {} # radius -> ArrayMesh (one per distinct range)
var _mat_move: StandardMaterial3D
var _mat_attack: StandardMaterial3D
var _mat_ring: StandardMaterial3D
var _mat_outline: StandardMaterial3D

var enabled := true
var arrow_scale := 1.0
var show_range_rings := true
var ring_alpha := 0.28


func _ready() -> void:
	_load_settings()
	_arrow_mesh = _build_arrow_mesh()
	_mat_move = _unshaded(ARROW_COLOR_MOVE)
	_mat_attack = _unshaded(ARROW_COLOR_ATTACK)
	_mat_ring = _unshaded(Color(RING_COLOR.r, RING_COLOR.g, RING_COLOR.b, ring_alpha), true)
	_mat_outline = _unshaded(OUTLINE_COLOR)


func _load_settings() -> void:
	Settings.ensure_loaded()
	enabled = Settings.getb("markers.enabled", true)
	arrow_scale = maxf(Settings.getf("markers.arrow_scale", 1.0), 0.1)
	show_range_rings = Settings.getb("markers.show_range_rings", true)
	ring_alpha = clampf(Settings.getf("markers.range_ring_alpha", 0.28), 0.0, 1.0)


# Arrows are drawn opaque so they sort deterministically against their outline;
# rings stay alpha-blended because they lie flat on the terrain.
static func _unshaded(color: Color, transparent: bool = false) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	if transparent and color.a < 1.0:
		m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		m.albedo_color = color
	else:
		m.albedo_color = Color(color.r, color.g, color.b, 1.0)
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.cull_mode = BaseMaterial3D.CULL_DISABLED
	return m


# ---------------------------------------------------------------------------
# Per-frame refresh. `units` is the BattleManager's selection array.
# ---------------------------------------------------------------------------

func refresh(units: Array) -> void:
	if not visible or not enabled:
		_release_all()
		return
	var a := 0
	var r := 0
	var total := units.size()
	var stride := maxi(total / MAX_MARKERS, 1)
	var idx := 0
	while idx < total:
		var u = units[idx]
		idx += stride
		if u == null or not is_instance_valid(u) or u.dead or u.routed:
			continue
		var pos: Vector3 = u.global_position
		var target: Vector3 = _order_target(u)
		if a < MAX_MARKERS and not target.is_zero_approx() and pos.distance_to(target) > 0.8:
			_draw_arrow(a, pos, target, bool(u.attack_target != null
					and is_instance_valid(u.attack_target)))
			a += 1
		if r < MAX_MARKERS and show_range_rings and bool(UnitData.get_data(u.type_id)["ranged"]):
			var radius := float(UnitData.get_data(u.type_id)["atk_range"])
			if radius > 0.5:
				_draw_ring(r, pos, radius)
				r += 1
	_release_from(a, r)


func _order_target(u):
	if u.has_move_order:
		return u.target_pos
	var at = u.attack_target
	if at != null and is_instance_valid(at) and not at.dead:
		return at.global_position
	return Vector3.ZERO


# ---------------------------------------------------------------------------
# Drawing / pooling
# ---------------------------------------------------------------------------

func _draw_arrow(idx: int, pos: Vector3, target: Vector3, attack: bool) -> void:
	var node := _arrow_node(idx)
	if node == null:
		return
	node.visible = true
	var flat := target - pos
	flat.y = 0.0
	if flat.length_squared() < 0.01:
		node.visible = false
		return
	node.global_position = pos + Vector3(0.0, ARROW_LIFT, 0.0)
	# look_at points the node's -Z at the target, which is the arrow's direction.
	node.look_at_from_position(node.global_position,
			node.global_position + flat.normalized(), Vector3.UP)
	node.scale = Vector3.ONE * arrow_scale
	# Child 0 is the dark outline (kept in step with the selection scale),
	# child 1 is the coloured arrow.
	var outline := node.get_child(0) as MeshInstance3D
	if outline != null:
		outline.scale = Vector3(OUTLINE_SCALE, 1.0, OUTLINE_SCALE)
	var mi := node.get_child(1) as MeshInstance3D
	if mi != null:
		mi.material_override = _mat_attack if attack else _mat_move


func _draw_ring(idx: int, pos: Vector3, radius: float) -> void:
	var node := _ring_node(idx)
	if node == null:
		return
	var r := maxf(radius, 0.5)
	var ring: ArrayMesh = _ring_mesh(r)
	var mi := node.get_child(0) as MeshInstance3D
	if mi != null:
		mi.mesh = ring
		mi.material_override = _mat_ring
	node.visible = true
	node.global_position = pos + Vector3(0.0, 0.12, 0.0)


# A slim band marking `radius` on the ground. Bands are built per distinct range
# (there is one per unit type) so they stay a constant thickness instead of
# ballooning with the radius, and the geometry is shared between units.
func _ring_mesh(radius: float) -> ArrayMesh:
	var key := snappedf(radius, 0.25)
	if _ring_meshes.has(key):
		return _ring_meshes[key] as ArrayMesh
	var band := clampf(maxf(radius * 0.08, 1.2), 1.2, RING_MAX_BAND * 3.0)
	var inner := maxf(radius - band, 0.0)
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in range(RING_SEGMENTS):
		var a0 := TAU * float(i) / float(RING_SEGMENTS)
		var a1 := TAU * float(i + 1) / float(RING_SEGMENTS)
		var p0: Vector3 = Vector3(cos(a0), 0.0, sin(a0)) * radius
		var p1: Vector3 = Vector3(cos(a1), 0.0, sin(a1)) * radius
		var q0: Vector3 = Vector3(cos(a0), 0.0, sin(a0)) * inner
		var q1: Vector3 = Vector3(cos(a1), 0.0, sin(a1)) * inner
		st.add_vertex(p0)
		st.add_vertex(p1)
		st.add_vertex(q1)
		st.add_vertex(p0)
		st.add_vertex(q1)
		st.add_vertex(q0)
	st.generate_normals()
	var built: ArrayMesh = st.commit() as ArrayMesh
	_ring_meshes[key] = built
	return built


func _release_from(count_arrows: int, count_rings: int) -> void:
	for i in range(_arrow_pool.size()):
		if i >= count_arrows and i < _arrow_pool.size():
			var n := _arrow_pool[i] as Node3D
			if n != null:
				n.visible = false
	for i in range(_ring_pool.size()):
		if i >= count_rings:
			var n := _ring_pool[i] as Node3D
			if n != null:
				n.visible = false


func _release_all() -> void:
	for n in _arrow_pool:
		var nn := n as Node3D
		if nn != null:
			nn.visible = false
	for n in _ring_pool:
		var nn := n as Node3D
		if nn != null:
			nn.visible = false


func _arrow_node(idx: int) -> Node3D:
	while _arrow_pool.size() <= idx:
		var holder := Node3D.new()
		holder.name = "Arrow_%d" % _arrow_pool.size()
		# Dark backing arrow first (rendered under), bright arrow on top.
		var outline := MeshInstance3D.new()
		outline.mesh = _arrow_mesh
		outline.name = "Outline"
		outline.material_override = _mat_outline
		outline.scale = Vector3(OUTLINE_SCALE, 1.0, OUTLINE_SCALE)
		outline.position = Vector3(0.0, -0.2, 0.0)
		holder.add_child(outline)
		var mi := MeshInstance3D.new()
		mi.mesh = _arrow_mesh
		mi.name = "Mesh"
		holder.add_child(mi)
		add_child(holder)
		_arrow_pool.append(holder)
	return _arrow_pool[idx] as Node3D


func _ring_node(idx: int) -> Node3D:
	while _ring_pool.size() <= idx:
		var holder := Node3D.new()
		holder.name = "Ring_%d" % _ring_pool.size()
		var mi := MeshInstance3D.new()
		mi.name = "Mesh" # the per-radius band mesh is assigned when drawn
		holder.add_child(mi)
		add_child(holder)
		_ring_pool.append(holder)
	return _ring_pool[idx] as Node3D


# ---------------------------------------------------------------------------
# Geometry
# ---------------------------------------------------------------------------

# A flat arrow lying in the XZ plane, pointing along local -Z (the direction
# Node3D.look_at_from_position aims at), centred on the unit.
func _build_arrow_mesh() -> ArrayMesh:
	var l := ARROW_LENGTH * 0.5
	var w := ARROW_WIDTH * 0.5
	var nw := w * 0.45
	var head_z := -(l - ARROW_HEAD)
	var v := PackedVector3Array([
		Vector3(-nw, 0.0, 0.0), Vector3(nw, 0.0, 0.0), # shaft tail
		Vector3(-nw, 0.0, head_z), Vector3(nw, 0.0, head_z), # shaft neck
		Vector3(0.0, 0.0, -l), # tip
	])
	var f := PackedInt32Array([0, 1, 3, 0, 3, 2, 2, 3, 4])
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in f:
		st.add_vertex(v[i])
	st.generate_normals()
	return st.commit()


# Rings are built per distinct range by _ring_mesh(); nothing here is shared.