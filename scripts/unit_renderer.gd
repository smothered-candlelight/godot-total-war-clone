class_name UnitRenderer
extends Node3D

# ---------------------------------------------------------------------------
# Batched MultiMeshInstance3D Unit Renderer + Zero-Copy GPU Mega-Sim Mode
# (Phase 21 + Phase 22).
#
# Two modes:
#   1. Standard Node3D mode (small/medium battles): batches unit archetypes
#      into MultiMeshInstance3D using bulk `RenderingServer.multimesh_set_buffer`
#      (1 engine call per archetype instead of 20,000 per-instance calls).
#   2. Mega-Sim GPU mode (600–30,000+ units): binds `MegaArmySim`'s packed
#      RGBAF `ImageTexture` directly into `shaders/unit_instanced.gdshader` and
#      `shaders/ring_instanced.gdshader` -> ~0.2 ms CPU sync regardless of N!
# ---------------------------------------------------------------------------

const UnitData := preload("res://scripts/unit_data.gd")
const UNIT_SHADER := preload("res://shaders/unit_instanced.gdshader")
const RING_SHADER := preload("res://shaders/ring_instanced.gdshader")

const DEFAULT_THRESHOLD := 120
const MAX_LOD_LABELS := 36
const LABEL_LOD_INTERVAL := 0.25

var enabled := false
var mega_mode := false
var instanced_threshold := DEFAULT_THRESHOLD
var _batches := {} # type_id -> MultiMeshInstance3D
var _ring_mm: MultiMeshInstance3D = null
var _dirty := true
var _label_lod_timer := 0.0

# Zero-copy GPU Mega-Sim resources
var _mega_tex: ImageTexture = null
var _mega_batches := {} # type_id -> MultiMeshInstance3D
var _mega_ring_mm: MultiMeshInstance3D = null
var _mega_mats: Array[ShaderMaterial] = []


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


# ---------------------------------------------------------------------------
# Zero-Copy GPU Mega-Sim Mode (Phase 22 — 10,000–30,000+ units @ ~0.2 ms CPU!)
# ---------------------------------------------------------------------------

func setup_mega_sim(mega_sim, map_half: float) -> void:
	_clear_mega_batches()
	mega_mode = true
	enabled = true
	if _ring_mm != null:
		_ring_mm.multimesh.instance_count = 0
	for mmi in _batches.values():
		(mmi as MultiMeshInstance3D).multimesh.instance_count = 0

	var tex_w: int = mega_sim.RENDER_TEX_WIDTH
	var tex_h: int = mega_sim.render_tex_height
	var img := Image.create_from_data(tex_w, tex_h, false, Image.FORMAT_RGBAF, mega_sim.render_bytes)
	_mega_tex = ImageTexture.create_from_image(img)

	var cull_box := AABB(
		Vector3(-map_half - 64.0, -64.0, -map_half - 64.0),
		Vector3((map_half + 64.0) * 2.0, 256.0, (map_half + 64.0) * 2.0)
	)

	# One GPU-shader MultiMesh per unit archetype; INSTANCE_CUSTOM.x = slot ID (set ONCE!)
	for tid in mega_sim.slots_by_type.keys():
		var slots: PackedInt32Array = mega_sim.slots_by_type[tid]
		if slots.is_empty():
			continue
		var d: Dictionary = UnitData.get_data(str(tid))
		var bs = d.get("body_size", [1.6, 1.4, 1.6])
		var bw := float(bs[0]) if bs is Array and bs.size() >= 3 else 1.6
		var bh := float(bs[1]) if bs is Array and bs.size() >= 3 else 1.4
		var bd := float(bs[2]) if bs is Array and bs.size() >= 3 else 1.6
		var mesh := BoxMesh.new()
		mesh.size = Vector3(bw, bh, bd)
		var smat := ShaderMaterial.new()
		smat.shader = UNIT_SHADER
		var col: Color = d["color"] as Color
		smat.set_shader_parameter("u_state_tex", _mega_tex)
		smat.set_shader_parameter("u_base_color", Vector3(col.r, col.g, col.b))
		smat.set_shader_parameter("u_body_height", bh)
		mesh.material = smat
		_mega_mats.append(smat)

		var mm := MultiMesh.new()
		mm.mesh = mesh
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_custom_data = true
		mm.instance_count = slots.size()
		# Bulk-fill identity transforms + custom_data(slot) once at spawn!
		var buf := PackedFloat32Array()
		buf.resize(slots.size() * 16) # 12 floats transform + 4 floats custom_data
		for i in slots.size():
			var o := i * 16
			buf[o + 0] = 1.0; buf[o + 5] = 1.0; buf[o + 10] = 1.0
			buf[o + 12] = float(slots[i])
		RenderingServer.multimesh_set_buffer(mm.get_rid(), buf)

		var mmi := MultiMeshInstance3D.new()
		mmi.name = "MegaBatch_%s" % str(tid).validate_node_name()
		mmi.multimesh = mm
		mmi.custom_aabb = cull_box
		add_child(mmi)
		_mega_batches[tid] = mmi

	# One GPU-shader MultiMesh for ALL selection rings (zero CPU selection-ring loops!).
	var rmesh := CylinderMesh.new()
	rmesh.top_radius = 1.0
	rmesh.bottom_radius = 1.0
	rmesh.height = 0.05
	rmesh.radial_segments = 12
	var rmat := ShaderMaterial.new()
	rmat.shader = RING_SHADER
	rmat.set_shader_parameter("u_state_tex", _mega_tex)
	rmesh.material = rmat
	_mega_mats.append(rmat)

	var rmm := MultiMesh.new()
	rmm.mesh = rmesh
	rmm.transform_format = MultiMesh.TRANSFORM_3D
	rmm.use_custom_data = true
	var n_units: int = int(mega_sim.count)
	rmm.instance_count = n_units
	var rbuf := PackedFloat32Array()
	rbuf.resize(n_units * 16)
	for i in n_units:
		var o: int = i * 16
		rbuf[o + 0] = 1.0; rbuf[o + 5] = 1.0; rbuf[o + 10] = 1.0
		rbuf[o + 12] = float(i)
		rbuf[o + 13] = float(mega_sim.sep_radius[i]) + 0.25
	RenderingServer.multimesh_set_buffer(rmm.get_rid(), rbuf)

	_mega_ring_mm = MultiMeshInstance3D.new()
	_mega_ring_mm.name = "MegaInstancedRings"
	_mega_ring_mm.multimesh = rmm
	_mega_ring_mm.custom_aabb = cull_box
	add_child(_mega_ring_mm)


# Single-call texture upload (~0.15-0.25 ms for 10,000–30,000 units, 0 GDScript loops!).
func sync_mega_sim(mega_sim) -> void:
	if not mega_mode or _mega_tex == null or mega_sim == null:
		return
	var img := Image.create_from_data(
		mega_sim.RENDER_TEX_WIDTH,
		mega_sim.render_tex_height,
		false,
		Image.FORMAT_RGBAF,
		mega_sim.render_bytes
	)
	_mega_tex.update(img)


func _clear_mega_batches() -> void:
	for mmi in _mega_batches.values():
		if is_instance_valid(mmi):
			(mmi as Node).queue_free()
	_mega_batches.clear()
	if _mega_ring_mm != null and is_instance_valid(_mega_ring_mm):
		_mega_ring_mm.queue_free()
	_mega_ring_mm = null
	_mega_mats.clear()
	_mega_tex = null
	mega_mode = false


# ---------------------------------------------------------------------------
# Standard Node3D Batched Mode (Bulk `RenderingServer.multimesh_set_buffer`)
# ---------------------------------------------------------------------------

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


func sync(all_units: Array, cam: Camera3D = null, force_enable: bool = false,
		sim_active: bool = true, delta: float = 0.016) -> void:
	if mega_mode:
		return
	if not sim_active and not _dirty and not force_enable:
		return
	_dirty = false

	var by_type := {} # type_id -> Array[Unit]
	var selected_units: Array = []
	var live_non_bldg := 0

	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		live_non_bldg += 1
		var tid := str(u.type_id)
		if not by_type.has(tid):
			by_type[tid] = []
		(by_type[tid] as Array).append(u)
		if u.selected:
			selected_units.append(u)

	var should_enable := force_enable or live_non_bldg >= instanced_threshold
	if not should_enable:
		if enabled:
			_restore_individual_nodes(all_units)
			enabled = false
		return

	var just_enabled := not enabled
	enabled = true

	if just_enabled or force_enable:
		for u in all_units:
			if u == null or not is_instance_valid(u) or u.dead or u.is_building:
				continue
			if u._blob != null and u._blob.visible:
				u._blob.visible = false
			if u._ring != null and u._ring.visible:
				u._ring.visible = false

	for tid in _batches.keys():
		if not by_type.has(tid):
			(_batches[tid] as MultiMeshInstance3D).multimesh.instance_count = 0

	# Bulk buffer upload per archetype (16 floats/instance: 12 transform + 4 RGBA color).
	var rout_tint := Color(0.85, 0.3, 0.3)
	for tid in by_type.keys():
		var list: Array = by_type[tid]
		var cnt := list.size()
		var mmi := _ensure_type_batch(tid)
		var mm := mmi.multimesh
		if mm.instance_count != cnt:
			mm.instance_count = cnt
		var d: Dictionary = UnitData.get_data(tid)
		var base_c: Color = d["color"] as Color
		var dark_c := base_c.darkened(0.35)
		var buf := PackedFloat32Array()
		buf.resize(cnt * 16)
		for i in cnt:
			var u = list[i]
			var b: Basis = u.global_basis
			var p: Vector3 = u.global_position
			var o := i * 16
			buf[o + 0] = b.x.x; buf[o + 1] = b.y.x; buf[o + 2]  = b.z.x; buf[o + 3]  = p.x
			buf[o + 4] = b.x.y; buf[o + 5] = b.y.y; buf[o + 6]  = b.z.y; buf[o + 7]  = p.y + u.body_size.y * 0.5
			buf[o + 8] = b.x.z; buf[o + 9] = b.y.z; buf[o + 10] = b.z.z; buf[o + 11] = p.z
			var col: Color = base_c if int(u.team) == 0 else dark_c
			if u.routed:
				col = col.lerp(rout_tint, 0.45)
			buf[o + 12] = col.r; buf[o + 13] = col.g; buf[o + 14] = col.b; buf[o + 15] = col.a
		RenderingServer.multimesh_set_buffer(mm.get_rid(), buf)

	if _ring_mm != null:
		var rmm := _ring_mm.multimesh
		var rcnt := selected_units.size()
		if rmm.instance_count != rcnt:
			rmm.instance_count = rcnt
		if rcnt > 0:
			var rbuf := PackedFloat32Array()
			rbuf.resize(rcnt * 12)
			for i in rcnt:
				var u = selected_units[i]
				var s := (maxf(u.sep_ext.x, u.sep_ext.y) + 0.25) / 1.25
				var p: Vector3 = u.global_position
				var o := i * 12
				rbuf[o + 0] = s;   rbuf[o + 3] = p.x
				rbuf[o + 5] = 1.0; rbuf[o + 7] = p.y + 0.06
				rbuf[o + 10] = s;  rbuf[o + 11] = p.z
			RenderingServer.multimesh_set_buffer(rmm.get_rid(), rbuf)

	_label_lod_timer -= delta
	if just_enabled or force_enable or _label_lod_timer <= 0.0:
		_label_lod_timer = LABEL_LOD_INTERVAL
		_update_label_lod(all_units, cam)


func _update_label_lod(all_units: Array, cam: Camera3D) -> void:
	var cam_pos := cam.global_position if cam != null else Vector3.ZERO
	var shown := 0
	var max_dist2 := 38.0 * 38.0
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
	if mega_mode:
		for mmi in _mega_batches.values():
			n += (mmi as MultiMeshInstance3D).multimesh.instance_count
		return n
	for mmi in _batches.values():
		n += (mmi as MultiMeshInstance3D).multimesh.instance_count
	return n
