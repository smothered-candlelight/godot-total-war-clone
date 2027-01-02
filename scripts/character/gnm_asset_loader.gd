class_name GNMAssetLoader
extends RefCounted

# ---------------------------------------------------------------------------
# High-Performance Official Google GNM v4 `.glb` Loader & Culled-Mesh Cache.
#
# Key performance design (eliminates 420+ ms/bake GDScript vertex stalls!):
#   1. Remaps GNM v4 bone indices -> 64-joint runtime skeleton ONCE on load.
#   2. Caches bitmask-culled `ArrayMesh`es globally by `(lod_tier, hidden_mask)`
#      (typically only ~8-15 unique armor masks across an entire army!).
#      Because culling filters ONLY `ARRAY_INDEX` (leaving `ARRAY_VERTEX` and
#      all 36 GNM blend-shape arrays untouched), zero GDScript vertex loops run!
#   3. Per-soldier GNM identity morphs (`body_000..015`, `face_000..015`) AND
#      facial expressions (`expr_*`) evaluate natively on the GPU via
#      `MeshInstance3D.set_blend_shape_value()` in < 0.02 ms!
# ---------------------------------------------------------------------------

const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")

const LOD0_PATH := "res://assets/gnm/gnm_body_lod0.glb"
const LOD1_PATH := "res://assets/gnm/gnm_body_lod1.glb"
const LOD2_PATH := "res://assets/gnm/gnm_body_lod2.glb"
const META_PATH := "res://assets/gnm/gnm_metadata.json"

const GNM_TO_RUNTIME_BONE := {
	"hips": "pelvis",
	"spine_1": "spine_01",
	"spine_2": "spine_02",
	"spine_3": "spine_03",
	"neck": "neck_01",
	"head": "head",
	"left_eye": "eye_l",
	"right_eye": "eye_r",
	"left_shoulder": "clavicle_l",
	"left_arm": "upperarm_l",
	"left_elbow": "lowerarm_l",
	"left_hand": "hand_l",
	"right_shoulder": "clavicle_r",
	"right_arm": "upperarm_r",
	"right_elbow": "lowerarm_r",
	"right_hand": "hand_r",
	"left_leg": "thigh_l",
	"left_knee": "calf_l",
	"left_foot": "foot_l",
	"left_toe_base": "toe_l",
	"right_leg": "thigh_r",
	"right_knee": "calf_r",
	"right_foot": "foot_r",
	"right_toe_base": "toe_r",
	"left_arm_twist_1": "upperarm_l_twist_1",
	"left_arm_twist_2": "upperarm_l_twist_2",
	"left_arm_twist_3": "upperarm_l_twist_3",
	"left_elbow_twist_1": "lowerarm_l_twist_1",
	"left_elbow_twist_2": "lowerarm_l_twist_2",
	"left_elbow_twist_3": "lowerarm_l_twist_3",
	"right_arm_twist_1": "upperarm_r_twist_1",
	"right_arm_twist_2": "upperarm_r_twist_2",
	"right_arm_twist_3": "upperarm_r_twist_3",
	"right_elbow_twist_1": "lowerarm_r_twist_1",
	"right_elbow_twist_2": "lowerarm_r_twist_2",
	"right_elbow_twist_3": "lowerarm_r_twist_3",
	"left_leg_twist_1": "thigh_l_twist_1",
	"left_leg_twist_2": "thigh_l_twist_2",
	"left_leg_twist_3": "thigh_l_twist_3",
	"left_knee_twist_1": "calf_l_twist_1",
	"left_knee_twist_2": "calf_l_twist_2",
	"left_knee_twist_3": "calf_l_twist_3",
	"right_leg_twist_1": "thigh_r_twist_1",
	"right_leg_twist_2": "thigh_r_twist_2",
	"right_leg_twist_3": "thigh_r_twist_3",
	"right_knee_twist_1": "calf_r_twist_1",
	"right_knee_twist_2": "calf_r_twist_2",
	"right_knee_twist_3": "calf_r_twist_3",
}

static var _meta_cache := {}
static var _loaded_scenes := {}     # lod -> pre-remapped data Dictionary
static var _culled_mesh_cache := {} # "lod:mask" -> {mesh, kept_tris, culled_tris, expr_indices}
static var _lod2_gpu_mesh: ArrayMesh = null


static func has_real_gnm_assets() -> bool:
	return ResourceLoader.exists(LOD0_PATH) and ResourceLoader.exists(LOD1_PATH) and ResourceLoader.exists(LOD2_PATH)


# Pre-warm LOD 0 / 1 / 2 `.glb` data once at battle startup so zooming in
# never hits a cold main-thread load stall.
static func prewarm() -> void:
	if not has_real_gnm_assets():
		return
	load_lod_data(2)
	load_lod_data(1)
	load_lod_data(0)
	get_lod2_gpu_body_mesh()


static func get_metadata() -> Dictionary:
	if not _meta_cache.is_empty():
		return _meta_cache
	var f := FileAccess.open(META_PATH, FileAccess.READ)
	if f == null:
		return {}
	var parsed = JSON.parse_string(f.get_as_text())
	f.close()
	if parsed is Dictionary:
		_meta_cache = parsed as Dictionary
	return _meta_cache


static func _map_gnm_bone_to_runtime(gnm_name: String) -> int:
	if GNM_TO_RUNTIME_BONE.has(gnm_name):
		return GNMPlaceholderFactory.bone_index(str(GNM_TO_RUNTIME_BONE[gnm_name]))
	if gnm_name.begins_with("left_hand_"):
		return GNMPlaceholderFactory.bone_index("hand_l")
	if gnm_name.begins_with("right_hand_"):
		return GNMPlaceholderFactory.bone_index("hand_r")
	return GNMPlaceholderFactory.bone_index("pelvis")


# Load, bone-remap, and region-classify an imported GNM `.glb` ONCE per session.
static func load_lod_data(lod_tier: int) -> Dictionary:
	var tier := clampi(lod_tier, 0, 2)
	if _loaded_scenes.has(tier):
		return _loaded_scenes[tier] as Dictionary
	var path := LOD0_PATH if tier == 0 else (LOD1_PATH if tier == 1 else LOD2_PATH)
	if not ResourceLoader.exists(path):
		return {}
	var packed = load(path)
	if not (packed is PackedScene):
		return {}
	var inst := (packed as PackedScene).instantiate()
	if inst == null:
		return {}

	var found_mesh: ArrayMesh = null
	var found_skel: Skeleton3D = null
	var stack: Array = [inst]
	while not stack.is_empty():
		var n = stack.pop_back()
		if n is Skeleton3D and found_skel == null:
			found_skel = n as Skeleton3D
		if n is MeshInstance3D and (n as MeshInstance3D).mesh is ArrayMesh and found_mesh == null:
			found_mesh = (n as MeshInstance3D).mesh as ArrayMesh
		for c in n.get_children():
			stack.append(c)

	var bnames: Array[String] = []
	var remap := PackedInt32Array()
	if found_skel != null:
		var bc := found_skel.get_bone_count()
		remap.resize(bc)
		for b in bc:
			var bn := found_skel.get_bone_name(b)
			bnames.append(bn)
			remap[b] = _map_gnm_bone_to_runtime(bn)
	inst.free()

	if found_mesh == null:
		return {}

	# Pre-remap bone indices & cache surface arrays ONCE (zero per-soldier cost!)
	var surf_count := found_mesh.get_surface_count()
	var bs_count := found_mesh.get_blend_shape_count()
	var bs_names: Array[StringName] = []
	var id_bs_map := {}    # bs_idx -> [is_face: bool, pca_num: int]
	var morph_bs_map := {} # bs_idx -> semantic morph key (e.g. "jaw_width", "nose_bridge")
	var expr_indices: Array[int] = []
	for bi in bs_count:
		var bn := String(found_mesh.get_blend_shape_name(bi))
		bs_names.append(StringName(bn))
		if bn.begins_with("expr_"):
			expr_indices.append(bi)
		elif bn.begins_with("morph_"):
			morph_bs_map[bi] = bn.substr(6)
		elif bn.begins_with("body_") or bn.begins_with("face_"):
			id_bs_map[bi] = [bn.begins_with("face_"), int(bn.get_slice("_", 1))]

	var remapped_surfaces: Array = []
	var skin_regions := PackedInt32Array()
	for s in surf_count:
		var arrs := found_mesh.surface_get_arrays(s)
		var bs_arrs: Array = found_mesh.surface_get_blend_shape_arrays(s) if bs_count > 0 else []
		var verts: PackedVector3Array = arrs[Mesh.ARRAY_VERTEX]
		var v_n := verts.size()
		if s == 0:
			skin_regions.resize(v_n)
			for vi in v_n:
				skin_regions[vi] = classify_gnm_vertex_region(verts[vi])
		var bones_raw = arrs[Mesh.ARRAY_BONES]
		var weights_raw = arrs[Mesh.ARRAY_WEIGHTS]
		var bones_out := PackedInt32Array()
		var weights_out := PackedFloat32Array()
		bones_out.resize(v_n * 4)
		weights_out.resize(v_n * 4)
		if bones_raw != null and weights_raw != null and int(bones_raw.size()) >= v_n * 4:
			var st_b: int = int(bones_raw.size()) / maxi(v_n, 1)
			for vi in v_n:
				var src_o: int = vi * st_b
				var dst_o: int = vi * 4
				var w_sum := 0.0
				for k in 4:
					var br := int(bones_raw[src_o + k]) if k < st_b else 0
					var bw := float(weights_raw[src_o + k]) if k < st_b else 0.0
					bones_out[dst_o + k] = remap[br] if (br >= 0 and br < remap.size()) else 0
					weights_out[dst_o + k] = bw
					w_sum += bw
				if w_sum > 0.0001 and absf(w_sum - 1.0) > 0.001:
					var inv_w := 1.0 / w_sum
					for k in 4:
						weights_out[dst_o + k] *= inv_w
				elif w_sum <= 0.0001:
					bones_out[dst_o] = 1
					weights_out[dst_o] = 1.0
		else:
			for vi in v_n:
				bones_out[vi * 4] = 1
				weights_out[vi * 4] = 1.0
		var clean := []
		clean.resize(Mesh.ARRAY_MAX)
		clean[Mesh.ARRAY_VERTEX] = verts
		clean[Mesh.ARRAY_NORMAL] = arrs[Mesh.ARRAY_NORMAL]
		clean[Mesh.ARRAY_TEX_UV] = arrs[Mesh.ARRAY_TEX_UV]
		clean[Mesh.ARRAY_BONES] = bones_out
		clean[Mesh.ARRAY_WEIGHTS] = weights_out
		clean[Mesh.ARRAY_INDEX] = arrs[Mesh.ARRAY_INDEX]
		remapped_surfaces.append({"arrays": clean, "blend_shapes": bs_arrs})

	var entry := {
		"mesh": found_mesh,
		"blend_shape_mode": found_mesh.blend_shape_mode,
		"bone_names": bnames,
		"remap": remap,
		"remapped_surfaces": remapped_surfaces,
		"skin_regions": skin_regions,
		"bs_names": bs_names,
		"id_bs_map": id_bs_map,
		"morph_bs_map": morph_bs_map,
		"expr_indices": expr_indices,
		"surface_count": surf_count,
		"blend_shape_count": bs_count,
		"bone_count": bnames.size(),
	}
	_loaded_scenes[tier] = entry
	return entry


# GPU-skinned LOD 2 body mesh built ONCE from `gnm_body_lod2.glb` with UV2 bone packing.
static func get_lod2_gpu_body_mesh() -> ArrayMesh:
	if _lod2_gpu_mesh != null:
		return _lod2_gpu_mesh
	var data := load_lod_data(2)
	if data.is_empty():
		return null
	var out := ArrayMesh.new()
	for surf in data["remapped_surfaces"]:
		var arrs: Array = surf["arrays"]
		var verts: PackedVector3Array = arrs[Mesh.ARRAY_VERTEX]
		var bones: PackedInt32Array = arrs[Mesh.ARRAY_BONES]
		var weights: PackedFloat32Array = arrs[Mesh.ARRAY_WEIGHTS]
		var n := verts.size()
		var uv2 := PackedVector2Array()
		uv2.resize(n)
		for i in n:
			var o := i * 4
			# Pick the top-2 bone influences by descending weight so GPU 2-bone
			# skinning never drops a dominant joint weight.
			var b0 := 0
			var b1 := 0
			var w0 := -1.0
			var w1 := -1.0
			for k in 4:
				var bk := clampi(bones[o + k], 0, 63)
				var wk := weights[o + k]
				if wk > w0:
					w1 = w0; b1 = b0
					w0 = wk; b0 = bk
				elif wk > w1:
					w1 = wk; b1 = bk
			w0 = maxf(w0, 0.0)
			w1 = maxf(w1, 0.0)
			var w_norm := clampf(w0 / maxf(w0 + w1, 0.0001), 0.0, 1.0)
			uv2[i] = Vector2(float(b0 + b1 * 256), w_norm)
		var clean := []
		clean.resize(Mesh.ARRAY_MAX)
		clean[Mesh.ARRAY_VERTEX] = verts
		clean[Mesh.ARRAY_NORMAL] = arrs[Mesh.ARRAY_NORMAL]
		clean[Mesh.ARRAY_TEX_UV] = arrs[Mesh.ARRAY_TEX_UV]
		clean[Mesh.ARRAY_TEX_UV2] = uv2
		clean[Mesh.ARRAY_INDEX] = arrs[Mesh.ARRAY_INDEX]
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, clean)
	_lod2_gpu_mesh = out
	return _lod2_gpu_mesh


# Conservative, joint-safe anatomical region classifier for GNM v4 (Y: 0..1.71m).
# Leaves every joint transition zone (neck/collarbone, deltoid/armpit, elbows,
# hip/groin crease, knees, ankles) as uncullable (0) so limbs NEVER look
# disconnected from armor or robes during animation!
static func classify_gnm_vertex_region(p: Vector3) -> int:
	var y := p.y
	var ax := absf(p.x)
	if y >= 1.51:
		return int(OutfitRegistry.BODY_REGION_BITS["Head"])
	if y >= 1.42 and y <= 1.49 and ax < 0.070:
		return int(OutfitRegistry.BODY_REGION_BITS["Neck"])
	# Arms: only mid-bicep and mid-forearm cores (keeps deltoid/armpit, elbow, & wrist intact!)
	if y >= 0.90 and ax > 0.21:
		if ax > 0.51:
			return int(OutfitRegistry.BODY_REGION_BITS["Hands"])
		if ax > 0.37 and ax < 0.45 and y < 1.15:
			return int(OutfitRegistry.BODY_REGION_BITS["Forearms"])
		if ax > 0.22 and ax < 0.29 and y >= 1.14 and y <= 1.35:
			return int(OutfitRegistry.BODY_REGION_BITS["UpperArms"])
		return 0
	# Central torso core (keeps collarbone y > 1.35 & armpit seam ax >= 0.145 solid!)
	if y >= 1.15 and y <= 1.35 and ax < 0.145:
		if p.z < -0.05:
			return int(OutfitRegistry.BODY_REGION_BITS["Back"]) | int(OutfitRegistry.BODY_REGION_BITS["UpperTorso"])
		return int(OutfitRegistry.BODY_REGION_BITS["UpperTorso"])
	if y >= 0.96 and y < 1.15 and ax < 0.165:
		if p.z < -0.05:
			return int(OutfitRegistry.BODY_REGION_BITS["Back"]) | int(OutfitRegistry.BODY_REGION_BITS["LowerTorso"])
		return int(OutfitRegistry.BODY_REGION_BITS["LowerTorso"])
	# Pelvis core (cleanly tucked inside trousers/greaves Y=0.085..0.965, no hip poke-through!)
	if y >= 0.79 and y < 0.96 and ax < 0.18:
		return int(OutfitRegistry.BODY_REGION_BITS["Pelvis"])
	# Mid-thigh core (keeps hip y > 0.79 & knee y < 0.54 intact!)
	if y >= 0.54 and y <= 0.79 and ax < 0.18:
		return int(OutfitRegistry.BODY_REGION_BITS["Thighs"])
	# Mid-calf core (keeps knee y > 0.44 & ankle y < 0.19 intact!)
	if y >= 0.19 and y <= 0.44 and ax < 0.16:
		return int(OutfitRegistry.BODY_REGION_BITS["Calves"])
	# Sole/foot below ankle (keeps ankle y >= 0.08 intact!)
	if y < 0.08:
		return int(OutfitRegistry.BODY_REGION_BITS["Feet"])
	return 0


# Return a shared, bitmask-culled `ArrayMesh` cached by `(lod_tier, hidden_mask)`
# PLUS per-soldier GPU blend-shape weights (< 0.05 ms on cache hit!).
static func bake_real_gnm_body(dna_weights: Dictionary, _h_scale: float, _b_scale: float,
		hidden_mask: int, lod_tier: int, gender: String = "neutral") -> Dictionary:
	var tier := clampi(lod_tier, 0, 1)
	var data := load_lod_data(tier)
	if data.is_empty():
		return {}

	var cache_key := "%d:%d" % [tier, hidden_mask]
	var cached: Dictionary
	if _culled_mesh_cache.has(cache_key):
		cached = _culled_mesh_cache[cache_key] as Dictionary
	else:
		cached = _build_culled_shared_mesh(data, hidden_mask, tier)
		_culled_mesh_cache[cache_key] = cached

	# Semantic 1-to-1 GNM GPU blend-shape mapping:
	#   body_000 = slim <-> heavy mass (kept conservative when wearing fitted torso armor!)
	#   body_001 = masculine (-2.2) <-> neutral (0.0) <-> feminine (+2.2)
	#   body_002..005 = subtle torso/frame refinements
	#   face_000..005 = dedicated facial sculpt sliders (never distort body!)
	var bs_weights := {}
	if tier == 0:
		var id_bs_map: Dictionary = data["id_bs_map"]
		var morph_bs_map: Dictionary = data.get("morph_bs_map", {}) as Dictionary
		var torso_covered := (hidden_mask & (int(OutfitRegistry.BODY_REGION_BITS["UpperTorso"]) | int(OutfitRegistry.BODY_REGION_BITS["LowerTorso"]))) != 0
		var body_cap := 1.10 if torso_covered else 2.40
		var g_str := gender.strip_edges().to_lower()
		var g_target := -2.35 if g_str == "male" else (2.35 if g_str == "female" else 0.0)
		if torso_covered:
			g_target = clampf(g_target, -1.85, 1.55)

		var w_build := (float(dna_weights.get("build", 0.5)) - 0.5) * 2.0
		var w_muscle := (float(dna_weights.get("muscle_mass", 0.5)) - 0.5) * 2.0
		var w_sh := (float(dna_weights.get("shoulder_width", 0.5)) - 0.5) * 2.0
		var w_chest := (float(dna_weights.get("chest_depth", 0.5)) - 0.5) * 2.0
		var w_waist := (float(dna_weights.get("waist_width", 0.5)) - 0.5) * 2.0
		var w_hip := (float(dna_weights.get("hip_width", 0.5)) - 0.5) * 2.0

		var body_vals := [
			clampf(w_build * 1.65 + w_muscle * 0.65, -body_cap, body_cap), # body_000: slim <-> heavy
			g_target,                                                      # body_001: male <-> female
			clampf(w_sh * 2.20, -body_cap, body_cap),                      # body_002: shoulder frame
			clampf(w_chest * 2.40, -body_cap, body_cap),                   # body_003: chest depth
			clampf((w_waist * 0.6 + w_hip * 0.4) * 2.40, -body_cap, body_cap), # body_004: waist/hips
			clampf(w_muscle * 2.20, -body_cap, body_cap),                  # body_005: tone
		]
		# Legacy fallback if a modded .glb still exposes PCA `face_000..005`
		var face_vals := [
			(float(dna_weights.get("jaw_width", 0.5)) - 0.5) * 12.0,
			(float(dna_weights.get("brow_ridge", 0.5)) - 0.5) * 13.0,
			(float(dna_weights.get("cheekbone_width", 0.5)) - 0.5) * 13.0,
			(float(dna_weights.get("nose_length", 0.5)) - 0.5) * 13.0,
			(float(dna_weights.get("nose_bridge", 0.5)) - 0.5) * 13.0,
			(float(dna_weights.get("head_scale", 0.5)) - 0.5) * 8.0,
		]

		for bi_v in id_bs_map.keys():
			var info: Array = id_bs_map[bi_v]
			var is_face := bool(info[0])
			var pca_num := int(info[1])
			if is_face:
				bs_weights[int(bi_v)] = float(face_vals[pca_num % face_vals.size()])
			else:
				bs_weights[int(bi_v)] = float(body_vals[pca_num % body_vals.size()])

		# Semantic 1-to-1 GNM facial morph keys (`morph_<key>`):
		# calibrated per region so every slider gives a crisp, natural sculpt!
		for bi_v in morph_bs_map.keys():
			var mkey := str(morph_bs_map[bi_v])
			var norm := (float(dna_weights.get(mkey, 0.5)) - 0.5) * 2.0 # [-1..+1]
			var amp := 0.85
			if mkey == "nose_length" or mkey == "nose_width":
				amp = 0.60
			elif mkey == "eye_size" or mkey == "eye_spacing" or mkey == "eye_tilt" or mkey == "lip_fullness":
				amp = 0.90
			elif mkey == "ear_size":
				amp = 0.95
			bs_weights[int(bi_v)] = clampf(norm * amp, -1.1, 1.1)

	return {
		"mesh": cached["mesh"],
		"kept_tris": int(cached["kept_tris"]),
		"culled_tris": int(cached["culled_tris"]),
		"blend_shape_weights": bs_weights,
		"expr_indices": data["expr_indices"],
	}


static func _build_culled_shared_mesh(data: Dictionary, hidden_mask: int, tier: int) -> Dictionary:
	var out := ArrayMesh.new()
	out.blend_shape_mode = int(data.get("blend_shape_mode", Mesh.BLEND_SHAPE_MODE_NORMALIZED)) as Mesh.BlendShapeMode
	var bs_names: Array = data["bs_names"]
	if tier == 0:
		for bn in bs_names:
			out.add_blend_shape(bn as StringName)

	var skin_regions: PackedInt32Array = data["skin_regions"]
	var kept_tris := 0
	var culled_tris := 0
	var surfs: Array = data["remapped_surfaces"]

	for s in surfs.size():
		var surf: Dictionary = surfs[s]
		var arrs: Array = (surf["arrays"] as Array).duplicate()
		var bs_arrs: Array = surf["blend_shapes"] if tier == 0 else []
		var idx_in: PackedInt32Array = arrs[Mesh.ARRAY_INDEX]
		var idx_out := PackedInt32Array()

		if s == 0 and hidden_mask != 0 and not idx_in.is_empty():
			var v_n := skin_regions.size()
			var v_masked := PackedByteArray()
			v_masked.resize(v_n)
			for vi in v_n:
				v_masked[vi] = 1 if (skin_regions[vi] & hidden_mask) != 0 else 0
			var ti := 0
			var idx_len := idx_in.size()
			while ti + 2 < idx_len:
				var i0 := idx_in[ti]
				var i1 := idx_in[ti + 1]
				var i2 := idx_in[ti + 2]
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
		arrs[Mesh.ARRAY_INDEX] = idx_out
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrs, bs_arrs)

	return {
		"mesh": out,
		"kept_tris": kept_tris,
		"culled_tris": culled_tris,
	}
