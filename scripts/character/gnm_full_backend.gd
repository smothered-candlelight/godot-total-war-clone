class_name GNMFullBackend
extends RefCounted

# ---------------------------------------------------------------------------
# Full Google GNM v4.0 Pure-Godot Parametric Modeling & Linear Blend Skinning
# Backend (ZERO Python at runtime!).
#
# Loads `res://assets/gnm/gnm_full_basis.bin` (compact zlib-compressed sparse
# delta pack generated once from official `gnm_body.npz`), exposing:
#   * ALL 352 official Google GNM v4 identity modes:
#       - skel_*        (61 skeletal proportion modes)
#       - body_000..099 (100 body shape PCA modes)
#       - face_000..099 (100 facial identity PCA modes)
#       - hand_000..007 (8 hand shape modes)
#       - eyes_000..002 (3 eye geometry modes)
#       - teeth_000..079(80 teeth geometry modes)
#   * Exact 64-joint parametric rest-pose computation:
#       J_morphed[j] = J_template[j] + sum_m (w_m * joint_identity_basis[m, j])
#   * Bitmask under-armor triangle culling + smooth vertex-normal recomputation
#   * True Linear Blend Skinning (LBS) directly in Godot:
#       v'_i = sum_{k=0..3} weight_{i,k} * (G_pose[b_{i,k}] * G_bind_inv[b_{i,k}]) * v_i
#     driving both real-time Godot `Skeleton3D` skinning (with updated morphed
#     joint rest poses!) and direct software LBS mesh evaluation (`evaluate_lbs_pose`).
# ---------------------------------------------------------------------------

const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const GNMAssetLoader := preload("res://scripts/character/gnm_asset_loader.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")

const BASIS_BIN_PATH := "res://assets/gnm/gnm_full_basis.bin"

const CATEGORY_ORDER: Array[String] = [
	"Skeleton",
	"Body",
	"Face",
	"Hands",
	"Eyes",
	"Teeth",
]

static var _loaded := false
static var _available := false
static var _n_verts := 0
static var _n_joints := 0
static var _n_modes := 0
static var _base_verts := PackedVector3Array()
static var _template_joints := PackedVector3Array()
static var _joint_parents := PackedInt32Array()
static var _mode_names: Array[String] = []
static var _mode_descriptions := {}  # mode_name -> human anatomical annotation
static var _joint_names: Array[String] = []
static var _mode_index_of := {}      # mode_name -> int
static var _modes_by_category := {}  # category -> Array[String]
static var _joint_basis := PackedFloat32Array() # 352 * 64 * 3

# Raw payload + per-mode byte offsets for ultra-fast on-demand sparse decoding
static var _raw_payload := PackedByteArray()
static var _mode_scales := PackedFloat32Array()
static var _mode_counts := PackedInt32Array()
static var _mode_offsets := PackedInt32Array() # byte offset of u16 indices in _raw_payload

# One-time surface vertex -> basis vertex index mapping for LOD 0 `gnm_body_lod0.glb`
static var _surf_vmap: Array = [] # Array[PackedInt32Array]
static var _skin_basis_indices := PackedInt32Array()
static var _skin_coarse_indices := PackedInt32Array()
static var _head_basis_indices := PackedInt32Array()
static var _head_joint_idx := -1
static var _base_head_extents := Vector3(0.08, 0.12, 0.10)
static var _skin_grid := {}       # Vector3i -> PackedInt32Array (0.08m spatial hash of exterior skin)
static var _outfit_bind_cache := {} # outfit_cache_key -> Array of per-surface {idx: PackedInt32Array (3*N), w: PackedFloat32Array (3*N)}


static func is_available() -> bool:
	if not _loaded:
		ensure_loaded()
	return _available


static func ensure_loaded() -> bool:
	if _loaded:
		return _available
	_loaded = true
	_available = false
	if not FileAccess.file_exists(BASIS_BIN_PATH):
		return false
	var f := FileAccess.open(BASIS_BIN_PATH, FileAccess.READ)
	if f == null:
		return false
	var header := f.get_buffer(12)
	if header.size() < 12 or header.slice(0, 4).get_string_from_ascii() != "GNM4":
		f.close()
		return false
	var _ver := header.decode_u32(4)
	var raw_len := header.decode_u32(8)
	var comp := f.get_buffer(f.get_length() - 12)
	f.close()

	var raw := comp.decompress(raw_len, FileAccess.COMPRESSION_DEFLATE)
	if raw.size() != raw_len:
		push_warning("[GNMFullBackend] Failed to decompress %s (got %d / %d)" % [BASIS_BIN_PATH, raw.size(), raw_len])
		return false
	_raw_payload = raw

	var off := 0
	_n_verts = raw.decode_u32(off); off += 4
	_n_joints = raw.decode_u32(off); off += 4
	_n_modes = raw.decode_u32(off); off += 4

	_base_verts.resize(_n_verts)
	for i in _n_verts:
		_base_verts[i] = Vector3(raw.decode_float(off), raw.decode_float(off + 4), raw.decode_float(off + 8))
		off += 12

	_template_joints.resize(_n_joints)
	for j in _n_joints:
		_template_joints[j] = Vector3(raw.decode_float(off), raw.decode_float(off + 4), raw.decode_float(off + 8))
		off += 12

	_joint_parents.resize(_n_joints)
	for j in _n_joints:
		_joint_parents[j] = raw.decode_s32(off)
		off += 4

	var names_len := raw.decode_u32(off); off += 4
	var names_str := raw.slice(off, off + names_len).get_string_from_utf8()
	off += names_len
	var parsed = JSON.parse_string(names_str)
	if not (parsed is Dictionary):
		return false
	_mode_names.clear()
	_mode_descriptions.clear()
	_mode_index_of.clear()
	_modes_by_category.clear()
	for cat in CATEGORY_ORDER:
		_modes_by_category[cat] = []
	var m_arr: Array = parsed.get("modes", [])
	var d_arr: Array = parsed.get("descriptions", [])
	for i in m_arr.size():
		var mn := str(m_arr[i])
		_mode_names.append(mn)
		_mode_index_of[mn] = i
		_mode_descriptions[mn] = str(d_arr[i]) if i < d_arr.size() else mn
		var cat := _category_for_mode(mn)
		(_modes_by_category[cat] as Array).append(mn)
	_joint_names.clear()
	_head_joint_idx = -1
	for jn_i in (parsed.get("joints", []) as Array).size():
		var jn := str((parsed.get("joints", []) as Array)[jn_i])
		_joint_names.append(jn)
		if jn == "head":
			_head_joint_idx = jn_i

	var jb_floats := _n_modes * _n_joints * 3
	var jb_bytes := jb_floats * 4
	_joint_basis = raw.slice(off, off + jb_bytes).to_float32_array()
	off += jb_bytes

	_mode_scales.resize(_n_modes)
	_mode_counts.resize(_n_modes)
	_mode_offsets.resize(_n_modes)
	for m in _n_modes:
		var sc := raw.decode_float(off); off += 4
		var cnt := raw.decode_u32(off); off += 4
		_mode_scales[m] = sc
		_mode_counts[m] = cnt
		_mode_offsets[m] = off
		off += cnt * 8 # u16 idx (2B) + 3x i16 delta (6B)

	_build_surface_vertex_map()
	_available = true
	return true


static func _category_for_mode(mode_name: String) -> String:
	if mode_name.begins_with("skel_"):
		return "Skeleton"
	if mode_name.begins_with("body_"):
		return "Body"
	if mode_name.begins_with("face_"):
		return "Face"
	if mode_name.begins_with("hand_"):
		return "Hands"
	if mode_name.begins_with("eyes_"):
		return "Eyes"
	return "Teeth"


static func get_mode_count() -> int:
	ensure_loaded()
	return _n_modes


static func get_all_mode_names() -> Array[String]:
	ensure_loaded()
	return _mode_names


static func get_modes_for_category(cat: String) -> Array:
	ensure_loaded()
	return _modes_by_category.get(cat, []) as Array


static func get_mode_description(mode_name: String) -> String:
	ensure_loaded()
	return str(_mode_descriptions.get(mode_name, mode_name))


# Return the left/right symmetric counterpart of a GNM mode if one exists
# (e.g. `skel_left_arm` <-> `skel_right_arm`, `skel_right_hand_index_2` <-> `skel_left_hand_index_2`).
static func get_mirror_mode(mode_name: String) -> String:
	ensure_loaded()
	var candidate := ""
	if mode_name.contains("_left_"):
		candidate = mode_name.replace("_left_", "_right_")
	elif mode_name.contains("_right_"):
		candidate = mode_name.replace("_right_", "_left_")
	if not candidate.is_empty() and candidate != mode_name and _mode_index_of.has(candidate):
		return candidate
	return ""


static func _build_surface_vertex_map() -> void:
	_surf_vmap.clear()
	var data := GNMAssetLoader.load_lod_data(0)
	if data.is_empty():
		return
	# Quantized 0.5mm spatial hash from basis vertex positions
	var hash_map := {} # Vector3i -> int
	for bi in _n_verts:
		var p := _base_verts[bi]
		var k := Vector3i(int(roundf(p.x * 2000.0)), int(roundf(p.y * 2000.0)), int(roundf(p.z * 2000.0)))
		if not hash_map.has(k):
			hash_map[k] = bi

	for surf in data["remapped_surfaces"]:
		var verts: PackedVector3Array = surf["arrays"][Mesh.ARRAY_VERTEX]
		var vn := verts.size()
		var vmap := PackedInt32Array()
		vmap.resize(vn)
		for vi in vn:
			var p := verts[vi]
			var k := Vector3i(int(roundf(p.x * 2000.0)), int(roundf(p.y * 2000.0)), int(roundf(p.z * 2000.0)))
			if hash_map.has(k):
				vmap[vi] = int(hash_map[k])
			else:
				# Rare boundary rounding fallback: exact nearest neighbor in _base_verts
				var best := 0
				var best_d2 := 1e9
				for bi in _n_verts:
					var d2 := p.distance_squared_to(_base_verts[bi])
					if d2 < best_d2:
						best_d2 = d2
						best = bi
				vmap[vi] = best
		_surf_vmap.append(vmap)

	# Build exterior-skin basis index list, 8cm spatial hash (for fast outfit binding),
	# coarse ~400-vert fallback list, and cranium basis indices (for helmet/hair scaling).
	_skin_basis_indices = PackedInt32Array()
	_skin_coarse_indices = PackedInt32Array()
	_head_basis_indices = PackedInt32Array()
	_skin_grid.clear()
	if not _surf_vmap.is_empty():
		var seen := {}
		var s0_map: PackedInt32Array = _surf_vmap[0]
		for vi in s0_map.size():
			var bi := s0_map[vi]
			if seen.has(bi):
				continue
			seen[bi] = true
			if (_skin_basis_indices.size() & 15) == 0:
				_skin_coarse_indices.append(bi)
			_skin_basis_indices.append(bi)
			var p := _base_verts[bi]
			if p.y >= 1.50:
				_head_basis_indices.append(bi)
			var cell := Vector3i(int(floorf(p.x * 12.5)), int(floorf(p.y * 12.5)), int(floorf(p.z * 12.5)))
			var arr: PackedInt32Array = _skin_grid.get(cell, PackedInt32Array())
			arr.append(bi)
			_skin_grid[cell] = arr

	if _head_joint_idx >= 0 and not _head_basis_indices.is_empty():
		_base_head_extents = _measure_head_extents(_base_verts, _template_joints[_head_joint_idx])


static func _measure_head_extents(verts: PackedVector3Array, head_origin: Vector3) -> Vector3:
	var sx := 0.0; var sy := 0.0; var sz := 0.0
	var cnt := _head_basis_indices.size()
	if cnt == 0:
		return Vector3(0.08, 0.12, 0.10)
	for i in cnt:
		var d := verts[_head_basis_indices[i]] - head_origin
		sx += d.x * d.x
		sy += d.y * d.y
		sz += d.z * d.z
	var inv := 1.0 / float(cnt)
	return Vector3(maxf(sqrt(sx * inv), 0.02), maxf(sqrt(sy * inv), 0.02), maxf(sqrt(sz * inv), 0.02))


static func _get_or_build_outfit_binding(cache_key: String, base_mesh: Mesh) -> Array:
	if _outfit_bind_cache.has(cache_key):
		return _outfit_bind_cache[cache_key] as Array
	var surf_binds: Array = []
	for s in base_mesh.get_surface_count():
		var arrs := base_mesh.surface_get_arrays(s)
		var sv: PackedVector3Array = arrs[Mesh.ARRAY_VERTEX]
		var vn := sv.size()
		var idx3 := PackedInt32Array(); idx3.resize(vn * 3)
		var w3 := PackedFloat32Array(); w3.resize(vn * 3)
		for vi in vn:
			var p := sv[vi]
			var cx := int(floorf(p.x * 12.5))
			var cy := int(floorf(p.y * 12.5))
			var cz := int(floorf(p.z * 12.5))
			var b0 := 0; var b1 := 0; var b2 := 0
			var d0 := 1e9; var d1 := 1e9; var d2 := 1e9
			var found_cnt := 0
			# Fast 3x3x3 (+-8cm) spatial hash lookup
			for dx in range(-1, 2):
				for dy in range(-1, 2):
					for dz in range(-1, 2):
						var cell := Vector3i(cx + dx, cy + dy, cz + dz)
						if not _skin_grid.has(cell):
							continue
						var bucket: PackedInt32Array = _skin_grid[cell]
						for k in bucket.size():
							var bi := bucket[k]
							var dd := p.distance_squared_to(_base_verts[bi])
							if dd < d0:
								d2 = d1; b2 = b1; d1 = d0; b1 = b0; d0 = dd; b0 = bi
								found_cnt += 1
							elif dd < d1:
								d2 = d1; b2 = b1; d1 = dd; b1 = bi
								found_cnt += 1
							elif dd < d2:
								d2 = dd; b2 = bi
								found_cnt += 1
			# Rare distant skirt/cape hem fallback over ~400 coarse skin anchors
			if found_cnt < 3:
				for ki in _skin_coarse_indices.size():
					var bi := _skin_coarse_indices[ki]
					var dd := p.distance_squared_to(_base_verts[bi])
					if dd < d0:
						d2 = d1; b2 = b1; d1 = d0; b1 = b0; d0 = dd; b0 = bi
					elif dd < d1:
						d2 = d1; b2 = b1; d1 = dd; b1 = bi
					elif dd < d2:
						d2 = dd; b2 = bi
			var rw0 := 1.0 / maxf(sqrt(d0) + 0.006, 0.006)
			var rw1 := 1.0 / maxf(sqrt(d1) + 0.006, 0.006)
			var rw2 := 1.0 / maxf(sqrt(d2) + 0.006, 0.006)
			var inv_s := 1.0 / (rw0 + rw1 + rw2)
			var o := vi * 3
			idx3[o] = b0; idx3[o + 1] = b1; idx3[o + 2] = b2
			w3[o] = rw0 * inv_s; w3[o + 1] = rw1 * inv_s; w3[o + 2] = rw2 * inv_s
		surf_binds.append({"idx": idx3, "w": w3})
	_outfit_bind_cache[cache_key] = surf_binds
	return surf_binds


# Deform any soft outfit mesh (`ArrayMesh`) to follow the exact 352-mode GNM
# body displacement field (`vertex_deltas`) so clothing scales & conforms with
# every skeletal, body, and facial morph!
static func deform_soft_outfit_mesh(outfit_id: String, base_mesh: Mesh,
		vertex_deltas: PackedVector3Array) -> Mesh:
	if base_mesh == null or vertex_deltas.size() != _n_verts or not ensure_loaded():
		return base_mesh
	var cache_key := "%s:%d" % [outfit_id, base_mesh.get_rid().get_id()]
	var binds := _get_or_build_outfit_binding(cache_key, base_mesh)
	var out := ArrayMesh.new()
	for s in base_mesh.get_surface_count():
		var src_arrs := base_mesh.surface_get_arrays(s)
		var sv: PackedVector3Array = src_arrs[Mesh.ARRAY_VERTEX]
		var vn := sv.size()
		var b: Dictionary = binds[s]
		var idx3: PackedInt32Array = b["idx"]
		var w3: PackedFloat32Array = b["w"]
		var out_v := PackedVector3Array(); out_v.resize(vn)
		for vi in vn:
			var o := vi * 3
			var disp := vertex_deltas[idx3[o]] * w3[o] \
					+ vertex_deltas[idx3[o + 1]] * w3[o + 1] \
					+ vertex_deltas[idx3[o + 2]] * w3[o + 2]
			out_v[vi] = sv[vi] + disp
		var next_arrs := src_arrs.duplicate()
		next_arrs[Mesh.ARRAY_VERTEX] = out_v
		var sidx: PackedInt32Array = src_arrs[Mesh.ARRAY_INDEX]
		if not sidx.is_empty():
			next_arrs[Mesh.ARRAY_NORMAL] = _recompute_normals(out_v, sidx)
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, next_arrs)
		var smat := base_mesh.surface_get_material(s)
		if smat != null:
			out.surface_set_material(s, smat)
	return out


# Merge explicit 352-mode `full_weights` with baseline gender/build hints so
# switching from Curated (35) -> Full GNM (352) starts from a familiar silhouette.
static func resolve_weights(full_weights: Dictionary, curated_weights: Dictionary, gender: String) -> Dictionary:
	var out := {}
	var g := gender.strip_edges().to_lower()
	if g == "male":
		out["body_001"] = -2.2
	elif g == "female":
		out["body_001"] = 2.2
	if curated_weights.has("build"):
		var wb := (float(curated_weights["build"]) - 0.5) * 2.0
		if absf(wb) > 0.01:
			out["body_000"] = wb * 1.6
	for k in full_weights.keys():
		var ks := str(k)
		var val := clampf(float(full_weights[k]), -4.0, 4.0)
		if absf(val) > 0.0005:
			out[ks] = val
		else:
			out.erase(ks)
	return out


# Evaluate ALL active GNM v4 identity modes directly in Godot:
#   * Reconstructs exact morphed vertices (7,874 verts) across all 6 UDIM surfaces
#   * Recomputes exact 64-joint rest positions via `joint_identity_basis`
#   * Applies bitmask under-armor triangle culling & recomputes smooth normals
#   * Returns a skinned `ArrayMesh` ready for Godot `Skeleton3D` LBS or software LBS!
static func bake_full_gnm_body(full_weights: Dictionary, curated_weights: Dictionary,
		hidden_mask: int, gender: String = "neutral") -> Dictionary:
	if not ensure_loaded():
		return {}
	var data := GNMAssetLoader.load_lod_data(0)
	if data.is_empty() or _surf_vmap.is_empty():
		return {}

	var active_w := resolve_weights(full_weights, curated_weights, gender)

	# 1. Accumulate sparse vertex deltas & 64-joint rest deltas across all active modes
	var morphed_v := _base_verts.duplicate()
	var morphed_j := _template_joints.duplicate()
	var modes_applied := 0

	for mk in active_w.keys():
		if not _mode_index_of.has(mk):
			continue
		var m := int(_mode_index_of[mk])
		var w := float(active_w[mk])
		if absf(w) < 0.0005:
			continue
		modes_applied += 1

		# Vertex sparse deltas
		var cnt := _mode_counts[m]
		var sc := _mode_scales[m]
		if cnt > 0 and sc > 0.0:
			var idx_off := _mode_offsets[m]
			var q_off := idx_off + cnt * 2
			var mul := (w * sc) / 32767.0
			for k in cnt:
				var vi := _raw_payload.decode_u16(idx_off + k * 2)
				var qo := q_off + k * 6
				var dx := float(_raw_payload.decode_s16(qo)) * mul
				var dy := float(_raw_payload.decode_s16(qo + 2)) * mul
				var dz := float(_raw_payload.decode_s16(qo + 4)) * mul
				morphed_v[vi] += Vector3(dx, dy, dz)

		# Joint rest deltas (64 joints * 3 floats)
		var jb_base := m * _n_joints * 3
		for j in _n_joints:
			var jo := jb_base + j * 3
			morphed_j[j] += Vector3(
				_joint_basis[jo] * w,
				_joint_basis[jo + 1] * w,
				_joint_basis[jo + 2] * w
			)

	# 2. Compute per-bone rest position deltas, per-vertex displacement field
	#    (for soft outfit deformation), and head cranium scale (for helmets/hair)
	var runtime_joint_deltas := {} # runtime_bone_name -> Vector3 world delta
	for j in _n_joints:
		var gnm_jname := _joint_names[j]
		var rt_name := str(GNMAssetLoader.GNM_TO_RUNTIME_BONE.get(gnm_jname, ""))
		if not rt_name.is_empty():
			runtime_joint_deltas[rt_name] = morphed_j[j] - _template_joints[j]

	var vertex_deltas := PackedVector3Array()
	vertex_deltas.resize(_n_verts)
	for bi in _n_verts:
		vertex_deltas[bi] = morphed_v[bi] - _base_verts[bi]

	var head_scale_vec := Vector3.ONE
	if _head_joint_idx >= 0 and not _head_basis_indices.is_empty():
		var m_ext := _measure_head_extents(morphed_v, morphed_j[_head_joint_idx])
		head_scale_vec = Vector3(
			clampf(m_ext.x / _base_head_extents.x, 0.65, 1.55),
			clampf(m_ext.y / _base_head_extents.y, 0.65, 1.55),
			clampf(m_ext.z / _base_head_extents.z, 0.65, 1.55)
		)

	# 3. Build morphed + bitmask-culled 6-UDIM ArrayMesh with recomputed smooth normals
	#    + preserve GNM's 4 real-time combat facial expression blend shapes (`expr_*`)!
	var out_mesh := ArrayMesh.new()
	out_mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_RELATIVE
	var src_bs_mode: Mesh.BlendShapeMode = data.get("blend_shape_mode", Mesh.BLEND_SHAPE_MODE_RELATIVE)
	var src_bs_names: Array = data.get("bs_names", [])
	var src_expr_indices: Array = data.get("expr_indices", [])
	var out_expr_indices: Array = []
	for ei in src_expr_indices:
		var bi := int(ei)
		if bi >= 0 and bi < src_bs_names.size():
			out_mesh.add_blend_shape(src_bs_names[bi])
			out_expr_indices.append(out_expr_indices.size())

	var skin_regions: PackedInt32Array = data["skin_regions"]
	var surfs: Array = data["remapped_surfaces"]
	var kept_tris := 0
	var culled_tris := 0

	for s in surfs.size():
		var surf: Dictionary = surfs[s]
		var src_arrs: Array = surf["arrays"]
		var src_base_v: PackedVector3Array = src_arrs[Mesh.ARRAY_VERTEX]
		var src_bs_arrs: Array = surf.get("blend_shapes", [])
		var vmap: PackedInt32Array = _surf_vmap[s]
		var vn := vmap.size()
		var s_verts := PackedVector3Array()
		s_verts.resize(vn)
		for vi in vn:
			s_verts[vi] = morphed_v[vmap[vi]]

		var idx_in: PackedInt32Array = src_arrs[Mesh.ARRAY_INDEX]
		var idx_out := PackedInt32Array()
		if s == 0 and hidden_mask != 0 and not idx_in.is_empty():
			var v_masked := PackedByteArray()
			v_masked.resize(skin_regions.size())
			for vi in skin_regions.size():
				v_masked[vi] = 1 if (skin_regions[vi] & hidden_mask) != 0 else 0
			var ti := 0
			var ilen := idx_in.size()
			while ti + 2 < ilen:
				var i0 := idx_in[ti]; var i1 := idx_in[ti + 1]; var i2 := idx_in[ti + 2]
				if v_masked[i0] == 1 and v_masked[i1] == 1 and v_masked[i2] == 1:
					culled_tris += 1
				else:
					idx_out.append(i0); idx_out.append(i1); idx_out.append(i2)
					kept_tris += 1
				ti += 3
		else:
			idx_out = idx_in
			kept_tris += idx_in.size() / 3

		if idx_out.is_empty():
			continue

		var s_norms := _recompute_normals(s_verts, idx_out)
		var arrs := []
		arrs.resize(Mesh.ARRAY_MAX)
		arrs[Mesh.ARRAY_VERTEX] = s_verts
		arrs[Mesh.ARRAY_NORMAL] = s_norms
		arrs[Mesh.ARRAY_TEX_UV] = src_arrs[Mesh.ARRAY_TEX_UV]
		arrs[Mesh.ARRAY_BONES] = src_arrs[Mesh.ARRAY_BONES]
		arrs[Mesh.ARRAY_WEIGHTS] = src_arrs[Mesh.ARRAY_WEIGHTS]
		arrs[Mesh.ARRAY_INDEX] = idx_out

		var surf_bs: Array = []
		if not out_expr_indices.is_empty():
			for ei in src_expr_indices:
				var bi := int(ei)
				var b_arr := []
				b_arr.resize(Mesh.ARRAY_MAX)
				var bv := PackedVector3Array(); bv.resize(vn)
				if bi >= 0 and bi < src_bs_arrs.size() and src_bs_arrs[bi] is Array and (src_bs_arrs[bi] as Array)[Mesh.ARRAY_VERTEX] != null:
					var raw_bv: PackedVector3Array = (src_bs_arrs[bi] as Array)[Mesh.ARRAY_VERTEX]
					if src_bs_mode == Mesh.BLEND_SHAPE_MODE_NORMALIZED:
						for vi in mini(vn, raw_bv.size()):
							bv[vi] = raw_bv[vi] - src_base_v[vi]
					else:
						bv = raw_bv
				else:
					bv.fill(Vector3.ZERO)
				b_arr[Mesh.ARRAY_VERTEX] = bv
				b_arr[Mesh.ARRAY_NORMAL] = s_norms
				surf_bs.append(b_arr)
		out_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrs, surf_bs)

	return {
		"mesh": out_mesh,
		"kept_tris": kept_tris,
		"culled_tris": culled_tris,
		"morphed_joints": morphed_j,
		"runtime_joint_deltas": runtime_joint_deltas,
		"vertex_deltas": vertex_deltas,
		"head_scale_vec": head_scale_vec,
		"modes_applied": modes_applied,
		"blend_shape_weights": {},
		"expr_indices": out_expr_indices,
	}


# Update a Skeleton3D's rest transforms directly from GNM's morphed joint offsets
# so Godot's hardware Linear Blend Skinning rotates around exact morphed joint pivots!
static func apply_morphed_joint_rests(skel: Skeleton3D, runtime_joint_deltas: Dictionary) -> void:
	if skel == null:
		return
	var bc := skel.get_bone_count()
	# Start from canonical factory rest transforms so repeated edits never drift!
	var canonical := GNMPlaceholderFactory.get_canonical_rest_transforms()
	for b in bc:
		if b < canonical.size():
			skel.set_bone_rest(b, canonical[b])
	if runtime_joint_deltas.is_empty():
		return
	# Apply local rest position deltas (world_delta[child] - world_delta[parent])
	# including smooth 25%/50%/75% interpolation for *_twist_1..3 helper bones!
	const TWIST_CHILD := {
		"upperarm_l": "lowerarm_l", "lowerarm_l": "hand_l",
		"upperarm_r": "lowerarm_r", "lowerarm_r": "hand_r",
		"thigh_l": "calf_l", "calf_l": "foot_l",
		"thigh_r": "calf_r", "calf_r": "foot_r",
	}
	for b in bc:
		var bn := skel.get_bone_name(b)
		var par := skel.get_bone_parent(b)
		var pbn := skel.get_bone_name(par) if par >= 0 else ""
		var local_d := Vector3.ZERO
		if runtime_joint_deltas.has(bn):
			var d_self: Vector3 = runtime_joint_deltas[bn]
			var d_par: Vector3 = runtime_joint_deltas.get(pbn, Vector3.ZERO) as Vector3
			local_d = d_self - d_par
		elif bn.contains("_twist_") and TWIST_CHILD.has(pbn):
			var frac := 0.25 if bn.ends_with("_1") else (0.50 if bn.ends_with("_2") else 0.75)
			var d_p: Vector3 = runtime_joint_deltas.get(pbn, Vector3.ZERO) as Vector3
			var d_c: Vector3 = runtime_joint_deltas.get(str(TWIST_CHILD[pbn]), d_p) as Vector3
			local_d = (d_c - d_p) * frac
		if local_d.length_squared() > 1e-10:
			var r := skel.get_bone_rest(b)
			r.origin += local_d
			skel.set_bone_rest(b, r)

	# CRITICAL: Sync all bone_pose_positions to the updated morphed rest origins so
	# Godot's GPU LBS matrix `G_pose * G_rest^-1` has zero phantom inverse-rest offset!
	skel.reset_bone_poses()


# Pure-Godot Linear Blend Skinning (LBS) evaluator:
# Computes exact skinned vertex positions & normals directly on CPU from any
# `ArrayMesh` + `Skeleton3D` pose:
#   v'_i = sum_{k=0..3} w_{i,k} * (G_pose[b_{i,k}] * G_rest_inv[b_{i,k}]) * v_i
static func evaluate_lbs_pose(rest_mesh: ArrayMesh, skel: Skeleton3D) -> ArrayMesh:
	if rest_mesh == null or skel == null:
		return rest_mesh
	var bc := skel.get_bone_count()
	var skin_mats: Array[Transform3D] = []
	skin_mats.resize(bc)
	var rest_global: Array[Transform3D] = []
	rest_global.resize(bc)
	var pose_global: Array[Transform3D] = []
	pose_global.resize(bc)
	for b in bc:
		var par := skel.get_bone_parent(b)
		var lr := skel.get_bone_rest(b)
		var lp := skel.get_bone_pose(b)
		rest_global[b] = (rest_global[par] * lr) if par >= 0 else lr
		pose_global[b] = (pose_global[par] * lp) if par >= 0 else lp
		skin_mats[b] = pose_global[b] * rest_global[b].affine_inverse()

	var out := ArrayMesh.new()
	for s in rest_mesh.get_surface_count():
		var arrs := rest_mesh.surface_get_arrays(s)
		var verts: PackedVector3Array = arrs[Mesh.ARRAY_VERTEX]
		var norms: PackedVector3Array = arrs[Mesh.ARRAY_NORMAL]
		var bones: PackedInt32Array = arrs[Mesh.ARRAY_BONES]
		var weights: PackedFloat32Array = arrs[Mesh.ARRAY_WEIGHTS]
		var vn := verts.size()
		var out_v := PackedVector3Array(); out_v.resize(vn)
		var out_n := PackedVector3Array(); out_n.resize(vn)
		var st_b := bones.size() / maxi(vn, 1)
		for i in vn:
			var vp := verts[i]
			var np := norms[i] if i < norms.size() else Vector3.UP
			var acc_p := Vector3.ZERO
			var acc_n := Vector3.ZERO
			var o := i * st_b
			for k in mini(4, st_b):
				var w := weights[o + k]
				if w <= 0.0001:
					continue
				var bi := clampi(bones[o + k], 0, bc - 1)
				var m := skin_mats[bi]
				acc_p += (m * vp) * w
				acc_n += (m.basis * np) * w
			out_v[i] = acc_p
			out_n[i] = acc_n.normalized() if acc_n.length_squared() > 1e-8 else Vector3.UP
		var next_arrs := arrs.duplicate()
		next_arrs[Mesh.ARRAY_VERTEX] = out_v
		next_arrs[Mesh.ARRAY_NORMAL] = out_n
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, next_arrs)
	return out


static func _recompute_normals(verts: PackedVector3Array, indices: PackedInt32Array) -> PackedVector3Array:
	var vn := verts.size()
	var norms := PackedVector3Array()
	norms.resize(vn)
	norms.fill(Vector3.ZERO)
	var ti := 0
	var ilen := indices.size()
	while ti + 2 < ilen:
		var i0 := indices[ti]; var i1 := indices[ti + 1]; var i2 := indices[ti + 2]
		var e1 := verts[i1] - verts[i0]
		var e2 := verts[i2] - verts[i0]
		# Godot clockwise front-face winding -> e2.cross(e1) points outward
		var fn := e2.cross(e1)
		norms[i0] += fn
		norms[i1] += fn
		norms[i2] += fn
		ti += 3
	for i in vn:
		var n := norms[i]
		norms[i] = n.normalized() if n.length_squared() > 1e-10 else Vector3.UP
	return norms
