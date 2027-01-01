class_name UnitRenderer
extends Node3D

# ---------------------------------------------------------------------------
# Batched MultiMeshInstance3D Unit Renderer + LOD Labels (Phase 21).
#
# Individual MeshInstance3D + Label3D nodes cap out well below 5,000 units.
# When a battle reaches `instanced_threshold` living units (or when invoked
# directly), UnitRenderer batches every unit archetype into ONE
# MultiMeshInstance3D draw call (with per-instance team/status colors) and
# caps floating Label3D visibility to `max_lod_labels` nearest/selected units.
# ---------------------------------------------------------------------------

const UnitData := preload("res://scripts/unit_data.gd")

const DEFAULT_THRESHOLD := 120
const MAX_LOD_LABELS := 36
const LABEL_LOD_INTERVAL := 0.25

var enabled := false
var instanced_threshold := DEFAULT_THRESHOLD
var _batches := {} # type_id -> MultiMeshInstance3D
var _ring_mm: MultiMeshInstance3D = null
var _dirty := true
var _label_lod_timer := 0.0


func mark_dirty() -> void:
	_dirty = true


func _ready() -> void:
	_build_ring_batch()


func _build_ring_batch() -> void:
	var mesh := CylinderMesh.new()
	mesh.top_radius = 1.25
	mesh.bottom_radius = 1.25
	mesh.height = 0.05
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(1.0, 0.9, 0.2)
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mesh.material = mat
	var mm := MultiMesh.new()
	mm.mesh = mesh
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.instance_count = 0
	_ring_mm = MultiMeshInstance3D.new()
	_ring_mm.name = "InstancedRings"
	_ring_mm.multimesh = mm
	add_child(_ring_mm)


func _ensure_type_batch(type_id: String) -> MultiMeshInstance3D:
	if _batches.has(type_id):
		return _batches[type_id] as MultiMeshInstance3D
	var d: Dictionary = UnitData.get_data(type_id)
	var bs = d.get("body_size", [1.6, 1.4, 1.6])
	var mesh := BoxMesh.new()
	mesh.size = Vector3(float(bs[0]), float(bs[1]), float(bs[2]))
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mesh.material = mat
	var mm := MultiMesh.new()
	mm.mesh = mesh
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.instance_count = 0
	var mmi := MultiMeshInstance3D.new()
	mmi.name = "Batch_%s" % type_id.validate_node_name()
	mmi.multimesh = mm
	add_child(mmi)
	_batches[type_id] = mmi
	return mmi


# Refresh batched MultiMesh transforms/colors from living units.
# Automatically activates when `all_units.size() >= instanced_threshold` (or
# when `force_enable` is true). When `sim_active` is false and not `_dirty`
# (e.g., idle Deployment/Paused frames), exits immediately in O(1).
func sync(all_units: Array, cam: Camera3D = null, force_enable: bool = false,
		sim_active: bool = true, delta: float = 0.016) -> void:
	if not sim_active and not _dirty and not force_enable:
		return
	_dirty = false

	var live_non_bldg := 0
	for u in all_units:
		if u != null and is_instance_valid(u) and not u.dead and not u.is_building:
			live_non_bldg += 1

	var should_enable := force_enable or live_non_bldg >= instanced_threshold
	if not should_enable:
		if enabled:
			_restore_individual_nodes(all_units)
			enabled = false
		return

	var just_enabled := not enabled
	enabled = true
	var by_type := {} # type_id -> Array[Unit]
	var selected_units: Array = []

	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		var tid := str(u.type_id)
		if not by_type.has(tid):
			by_type[tid] = []
		(by_type[tid] as Array).append(u)
		if u._blob != null and u._blob.visible:
			u._blob.visible = false
		if u._ring != null and u._ring.visible:
			u._ring.visible = false
		if u.selected:
			selected_units.append(u)

	# Update one MultiMesh per unit archetype.
	for tid in _batches.keys():
		if not by_type.has(tid):
			(_batches[tid] as MultiMeshInstance3D).multimesh.instance_count = 0

	for tid in by_type.keys():
		var list: Array = by_type[tid]
		var mmi := _ensure_type_batch(tid)
		var mm := mmi.multimesh
		if mm.instance_count != list.size():
			mm.instance_count = list.size()
		var d: Dictionary = UnitData.get_data(tid)
		var base_c: Color = d["color"] as Color
		var dark_c := base_c.darkened(0.35)
		var rout_tint := Color(0.85, 0.3, 0.3)
		for i in list.size():
			var u = list[i]
			var xf := Transform3D(u.global_basis, u.global_position + Vector3(0.0, u.body_size.y * 0.5, 0.0))
			mm.set_instance_transform(i, xf)
			var col: Color = base_c if int(u.team) == 0 else dark_c
			if u.routed:
				col = col.lerp(rout_tint, 0.45)
			mm.set_instance_color(i, col)

	# Instanced selection rings.
	if _ring_mm != null:
		var rmm := _ring_mm.multimesh
		if rmm.instance_count != selected_units.size():
			rmm.instance_count = selected_units.size()
		for i in selected_units.size():
			var u = selected_units[i]
			var scale_r := maxf(u.sep_ext.x, u.sep_ext.y) + 0.25
			var basis := Basis.IDENTITY.scaled(Vector3(scale_r / 1.25, 1.0, scale_r / 1.25))
			rmm.set_instance_transform(i, Transform3D(basis, u.global_position + Vector3(0.0, 0.06, 0.0)))

	# Throttle Label3D LOD updates to 4 Hz (no per-frame 2,000-element sort!).
	_label_lod_timer -= delta
	if just_enabled or force_enable or _label_lod_timer <= 0.0:
		_label_lod_timer = LABEL_LOD_INTERVAL
		_update_label_lod(all_units, cam)


func _update_label_lod(all_units: Array, cam: Camera3D) -> void:
	var cam_pos := cam.global_position if cam != null else Vector3.ZERO
	var shown := 0
	var max_dist2 := 38.0 * 38.0
	# Pass 1: always show labels on selected units up to MAX_LOD_LABELS
	# (lazily instantiating Label3D for lightweight large-battle units!).
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		if u.selected and shown < MAX_LOD_LABELS:
			var lbl = u.ensure_label() if u._label == null else u._label
			if lbl != null:
				lbl.visible = true
			shown += 1
		elif u._label != null:
			u._label.visible = false
	if shown >= MAX_LOD_LABELS:
		return
	# Pass 2: show labels on close-to-camera units up to the remaining budget.
	for u in all_units:
		if shown >= MAX_LOD_LABELS:
			break
		if u == null or not is_instance_valid(u) or u.dead or u.is_building or u.selected:
			continue
		if cam_pos.distance_squared_to(u.global_position) <= max_dist2:
			var lbl = u.ensure_label() if u._label == null else u._label
			if lbl != null:
				lbl.visible = true
			shown += 1


func _restore_individual_nodes(all_units: Array) -> void:
	for tid in _batches.keys():
		(_batches[tid] as MultiMeshInstance3D).multimesh.instance_count = 0
	if _ring_mm != null:
		_ring_mm.multimesh.instance_count = 0
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		if u._blob != null:
			u._blob.visible = true
		if u._ring != null:
			u._ring.visible = bool(u.selected)
		if u._label != null:
			u._label.visible = true


func total_instanced_count() -> int:
	var n := 0
	for mmi in _batches.values():
		n += (mmi as MultiMeshInstance3D).multimesh.instance_count
	return n
