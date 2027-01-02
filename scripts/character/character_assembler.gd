class_name CharacterAssembler
extends RefCounted

# ---------------------------------------------------------------------------
# GNM v4 Character Assembler, Morph Baker & Bitmask Body-Triangle Culler
# (Milestone 3).
#
# Produces a cached `BakeResult` Dictionary for a given `(dna_seed, preset_id,
# outfit_slots, colors, lod_tier)`:
#   * Applies 28 curated GNM morph weights directly into vertex positions
#     and computes matching `Skeleton3D` rest-pose offsets.
#   * Performs **bitmask body-triangle culling** over `hidden_body_mask`
#     vertex groups so skin underneath armor/robes/greaves is stripped out
#     of the baked `ArrayMesh` (preventing poke-through & cutting GPU shading).
#   * At LOD 0: keeps 6 split UDIM `[0,1]` surfaces + GNM facial expression
#     blend shapes (`brow_furrow`, `jaw_shout`, `eye_squint`) on the head.
#   * At LOD 1: bakes a single decimated body surface with zero facial morphs.
#   * Supports bespoke sculpted `custom_mesh_override` presets skinned to the
#     same 64-joint GNM skeleton.
#   * Separates skinned soft outfits from rigid `BoneAttachment3D` gear.
# ---------------------------------------------------------------------------

const CharacterDNA := preload("res://scripts/character/character_dna.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")
const GNMAssetLoader := preload("res://scripts/character/gnm_asset_loader.gd")
const GNMFullBackend := preload("res://scripts/character/gnm_full_backend.gd")
const Settings := preload("res://scripts/settings.gd")
const SKIN_SHADER := preload("res://shaders/skin_character.gdshader")

const SKIN_TEX_PATH := "res://assets/textures/gnm_skin_albedo.png"
const EYE_TEX_PATH := "res://assets/textures/gnm_eye_albedo.png"

static var _skin_tex_cache: Texture2D = null
static var _eye_tex_cache: Texture2D = null
static var _eye_mat_cache: StandardMaterial3D = null
static var _teeth_mat_cache: StandardMaterial3D = null
static var _tongue_mat_cache: StandardMaterial3D = null


# Build a complete baked character appearance bundle for LOD 0 or LOD 1.
# Pure CPU geometry build (no SceneTree required) so HeroRigPool can throttle
# bakes to 1-2/frame and cache results in its LRU cache.
static func bake_character(dna_seed: int, preset_id: int, packed_outfits: int,
		colors: Dictionary, lod_tier: int, preset_override: Dictionary = {}) -> Dictionary:
	OutfitRegistry.ensure_loaded()
	CharacterRegistry.ensure_loaded()

	var tier := clampi(lod_tier, 0, 1)
	var preset: Dictionary = preset_override if not preset_override.is_empty() \
			else (CharacterRegistry.get_by_id(preset_id) if preset_id >= 0 else {})
	var overrides: Dictionary = preset.get("gnm_weights", {}) if preset.get("gnm_weights") is Dictionary else {}
	var dna := CharacterDNA.generate(dna_seed, overrides)
	if not preset.is_empty():
		dna["height_scale"] = float(preset.get("height_scale", dna["height_scale"]))
		dna["build_scale"] = float(preset.get("build_scale", dna["build_scale"]))

	var weights: Dictionary = dna["gnm_weights"] as Dictionary
	var h_scale := lerpf(0.84, 1.20, float(weights.get("height", 0.5)))
	var b_scale := lerpf(0.80, 1.24, float(weights.get("build", 0.5)))
	if not preset.is_empty():
		if preset.has("height_scale"):
			h_scale = clampf(float(preset["height_scale"]), 0.75, 1.35)
		if preset.has("build_scale"):
			b_scale = clampf(float(preset["build_scale"]), 0.72, 1.35)
	var gender := str(preset.get("gender", "neutral")).strip_edges().to_lower() if not preset.is_empty() else "neutral"
	var sh_w := float(weights.get("shoulder_width", 0.5))
	var ch_d := float(weights.get("chest_depth", 0.5))
	var scale_x := clampf(b_scale * lerpf(0.90, 1.12, sh_w), 0.72, 1.36)
	var scale_z := clampf(b_scale * lerpf(0.90, 1.12, ch_d), 0.72, 1.36)
	var bone_scales := _compute_bone_scales(weights)
	var hidden_mask := OutfitRegistry.compute_hidden_body_mask(packed_outfits)
	var scar_val := float(preset.get("scar_intensity", 0.0)) if not preset.is_empty() else 0.0

	var body_mesh: ArrayMesh = null
	var kept_tris := 0
	var culled_tris := 0
	var used_override := false
	var blend_shape_weights := {}
	var expr_indices: Array = []
	var runtime_joint_deltas := {}
	var full_vertex_deltas := PackedVector3Array()
	var full_head_scale := Vector3.ONE
	var used_full_gnm := false

	# 1. Bespoke sculpted override mesh check (if provided and exists on disk)
	var override_path := str(preset.get("custom_mesh_override", "")).strip_edges() if not preset.is_empty() else ""
	if not override_path.is_empty() and ResourceLoader.exists(override_path):
		var res = load(override_path)
		if res is ArrayMesh:
			body_mesh = res as ArrayMesh
			used_override = true
		elif res is PackedScene:
			var extracted := OutfitRegistry._extract_first_mesh_from_scene(res as PackedScene)
			if extracted is ArrayMesh:
				body_mesh = extracted as ArrayMesh
				used_override = true

	# 2a. Optional Full Google GNM v4 (352-Morph + 64-Joint Rest + Pure-Godot LBS) Backend!
	var full_gnm_w: Dictionary = preset.get("gnm_full_weights", {}) if (not preset.is_empty() and preset.get("gnm_full_weights") is Dictionary) else {}
	var preset_backend := str(preset.get("morph_backend", "")).strip_edges().to_lower() if not preset.is_empty() else ""
	var global_backend := str(Settings.gets("character.morph_backend", "fast_curated")).strip_edges().to_lower()
	var want_full_gnm := false
	if tier == 0:
		if preset_backend == "full_gnm_godot":
			want_full_gnm = true
		elif preset_backend == "fast_curated":
			want_full_gnm = false
		else:
			want_full_gnm = (global_backend == "full_gnm_godot") or (not full_gnm_w.is_empty())
	var uses_real_gnm := false
	if body_mesh == null and want_full_gnm and GNMFullBackend.is_available():
		var full_built := GNMFullBackend.bake_full_gnm_body(full_gnm_w, weights, hidden_mask, gender)
		if not full_built.is_empty():
			body_mesh = full_built["mesh"] as ArrayMesh
			kept_tris = int(full_built["kept_tris"])
			culled_tris = int(full_built["culled_tris"])
			runtime_joint_deltas = full_built.get("runtime_joint_deltas", {})
			full_vertex_deltas = full_built.get("vertex_deltas", PackedVector3Array())
			full_head_scale = full_built.get("head_scale_vec", Vector3.ONE) as Vector3
			uses_real_gnm = true
			used_full_gnm = true

	# 2b. Fast Curated Google GNM v4 `.glb` GPU-morphed + bitmask-culled body mesh
	#     (shared culled ArrayMesh per mask + GPU set_blend_shape_value -> <0.05 ms!).
	if body_mesh == null and GNMAssetLoader.has_real_gnm_assets():
		var gnm_built := GNMAssetLoader.bake_real_gnm_body(weights, h_scale, b_scale, hidden_mask, tier, gender)
		if not gnm_built.is_empty():
			body_mesh = gnm_built["mesh"] as ArrayMesh
			kept_tris = int(gnm_built["kept_tris"])
			culled_tris = int(gnm_built["culled_tris"])
			blend_shape_weights = gnm_built.get("blend_shape_weights", {})
			expr_indices = gnm_built.get("expr_indices", [])
			uses_real_gnm = true
	if body_mesh == null:
		var built := _build_morphed_culled_body(weights, h_scale, b_scale, hidden_mask, tier)
		body_mesh = built["mesh"] as ArrayMesh
		kept_tris = int(built["kept_tris"])
		culled_tris = int(built["culled_tris"])

	# 3. Materials for body & outfits
	var skin_col: Color = colors.get("skin", dna["skin_tone"]) as Color
	var hair_col: Color = colors.get("hair", dna["hair_color"]) as Color
	var prim_col: Color = colors.get("primary", Color(0.24, 0.46, 0.78)) as Color
	var sec_col: Color = colors.get("secondary", Color(0.82, 0.68, 0.28)) as Color
	var wear_amt := float(colors.get("wear", 0.12))

	var body_mat := _make_character_material(0, skin_col, prim_col, sec_col, wear_amt, scar_val)
	var cloth_mat := _make_character_material(1, skin_col, prim_col, sec_col, wear_amt, 0.0)
	var metal_mat := _make_character_material(2, skin_col, prim_col, sec_col, wear_amt, 0.0)
	var hair_mat := _make_character_material(3, skin_col, hair_col, sec_col, 0.0, 0.0)

	# 4. Separate skinned soft outfits vs rigid BoneAttachment3D gear
	var soft_outfits: Array = []   # [{outfit_id, slot, mesh, material}]
	var rigid_attachments: Array = [] # [{outfit_id, slot, bone_name, mesh, material}]
	if not used_override:
		for si in OutfitRegistry.SLOTS.size():
			var b := OutfitRegistry.get_slot_byte(packed_outfits, si)
			if b <= 0:
				continue
			var oid := OutfitRegistry.outfit_id_for_slot_byte(si, b)
			if oid.is_empty():
				continue
			var def := OutfitRegistry.get_outfit(oid)
			var omesh := OutfitRegistry.get_mesh(oid, tier)
			if omesh == null:
				continue
			var omat := _material_for_outfit(oid, str(def.get("slot", "")), cloth_mat, metal_mat, hair_mat)
			var att_bone := str(def.get("attachment_bone", ""))
			if not att_bone.is_empty():
				rigid_attachments.append({
					"outfit_id": oid,
					"slot": str(def.get("slot", "")),
					"bone_name": att_bone,
					"mesh": omesh,
					"material": omat,
				})
			else:
				var final_soft_mesh: Mesh = omesh
				if used_full_gnm and not full_vertex_deltas.is_empty():
					final_soft_mesh = GNMFullBackend.deform_soft_outfit_mesh(oid, omesh, full_vertex_deltas)
				soft_outfits.append({
					"outfit_id": oid,
					"slot": str(def.get("slot", "")),
					"mesh": final_soft_mesh,
					"material": omat,
				})

	# 5. Compute Skeleton3D rest offsets reflecting GNM proportions
	var bone_offsets := compute_skeleton_rest_offsets(weights, h_scale, b_scale)

	return {
		"lod_tier": tier,
		"body_mesh": body_mesh,
		"body_material": body_mat,
		"cloth_material": cloth_mat,
		"soft_outfits": soft_outfits,
		"rigid_attachments": rigid_attachments,
		"bone_offsets": bone_offsets,
		"blend_shape_weights": blend_shape_weights,
		"expr_indices": expr_indices,
		"uses_real_gnm": uses_real_gnm,
		"used_full_gnm": used_full_gnm,
		"runtime_joint_deltas": runtime_joint_deltas,
		"full_head_scale": full_head_scale,
		"height_scale": h_scale,
		"build_scale": b_scale,
		"scale_vec": Vector3(h_scale, h_scale, h_scale) if used_full_gnm else Vector3(scale_x, h_scale, scale_z),
		"bone_scales": {} if used_full_gnm else bone_scales,
		"gender": gender,
		"hidden_body_mask": hidden_mask,
		"kept_triangles": kept_tris,
		"culled_triangles": culled_tris,
		"used_override": used_override,
	}


# Apply a `BakeResult` dictionary onto a pooled rig (`Skeleton3D` + body mesh
# + soft outfit container + rigid BoneAttachment3D container).
static func apply_bake_to_rig(bake: Dictionary, skel: Skeleton3D,
		body_mi: MeshInstance3D, soft_root: Node3D, rigid_sockets: Dictionary) -> void:
	if skel == null or body_mi == null:
		return

	# Apply exact morphed 64-joint rest poses when using the Full GNM 352 Godot LBS backend,
	# or restore canonical factory rest poses cleanly for Fast Curated mode!
	if bool(bake.get("used_full_gnm", false)):
		GNMFullBackend.apply_morphed_joint_rests(skel, bake.get("runtime_joint_deltas", {}) as Dictionary)
	else:
		GNMFullBackend.apply_morphed_joint_rests(skel, {})

	# Keep Skeleton3D proportions uniformly applied to BOTH body AND soft clothing!
	var hs := float(bake.get("height_scale", 1.0))
	var bs := float(bake.get("build_scale", 1.0))
	var svec: Vector3 = bake.get("scale_vec", Vector3(bs, hs, bs)) as Vector3
	skel.scale = svec
	var avg_s := (svec.x + svec.y + svec.z) / 3.0
	var weapon_unscale := Vector3(
		avg_s / maxf(svec.x, 0.2),
		avg_s / maxf(svec.y, 0.2),
		avg_s / maxf(svec.z, 0.2)
	)
	for b in skel.get_bone_count():
		skel.set_bone_pose_scale(b, Vector3.ONE)
	var bscales: Dictionary = bake.get("bone_scales", {}) as Dictionary
	for bname in bscales.keys():
		var bi := skel.find_bone(str(bname))
		if bi >= 0:
			skel.set_bone_pose_scale(bi, bscales[bname] as Vector3)

	# 2. Body mesh + UDIM per-surface textured materials (skin, eyes, teeth, tongue) + GPU blend shapes
	var bmesh := bake.get("body_mesh", null) as ArrayMesh
	var bmat := bake.get("body_material", null) as Material
	var tier := int(bake.get("lod_tier", 0))
	var updated_skin: Skin = skel.create_skin_from_rest_transforms() if bool(bake.get("used_full_gnm", false)) else null
	body_mi.mesh = bmesh
	body_mi.skeleton = NodePath("..")
	body_mi.skin = updated_skin
	if bmesh != null and bool(bake.get("uses_real_gnm", false)) and bmesh.get_surface_count() >= 6:
		body_mi.material_override = null
		body_mi.set_surface_override_material(0, bmat)
		var emat := _get_eye_material()
		body_mi.set_surface_override_material(1, emat)
		body_mi.set_surface_override_material(2, emat)
		var tmat := _get_teeth_material()
		body_mi.set_surface_override_material(3, tmat)
		body_mi.set_surface_override_material(4, tmat)
		body_mi.set_surface_override_material(5, _get_tongue_material())
	else:
		body_mi.material_override = bmat
	if bmesh != null and bmesh.get_blend_shape_count() > 0:
		var bs_w: Dictionary = bake.get("blend_shape_weights", {})
		for bi in bmesh.get_blend_shape_count():
			body_mi.set_blend_shape_value(bi, float(bs_w.get(bi, 0.0)))

	# 3. Skinned soft outfits (soft_root is a child of skel -> skeleton path is "../..")
	if soft_root != null:
		for c in soft_root.get_children():
			soft_root.remove_child(c)
			c.queue_free()
		for item in bake.get("soft_outfits", []):
			var mi := MeshInstance3D.new()
			mi.name = "Soft_%s" % str(item["outfit_id"]).validate_node_name()
			var smesh := item["mesh"] as Mesh
			mi.mesh = smesh
			# Preserve embedded textured MakeHuman / Quaternius PBR materials when present!
			var keep_soft_embedded := smesh != null and smesh.get_surface_count() > 0 \
					and smesh.surface_get_material(0) != null
			if not keep_soft_embedded:
				mi.material_override = item["material"] as Material
			if tier >= 1:
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			soft_root.add_child(mi)
			mi.skeleton = mi.get_path_to(skel) if (mi.is_inside_tree() and skel.is_inside_tree()) else NodePath("../..")
			mi.skin = updated_skin

	# 4. Rigid BoneAttachment3D gear (add_child BEFORE setting bone_name so bone_idx resolves!)
	for bone_key in rigid_sockets.keys():
		var att := rigid_sockets[bone_key] as Node3D
		if att == null:
			continue
		for c in att.get_children():
			att.remove_child(c)
			c.queue_free()

	for item in bake.get("rigid_attachments", []):
		var bname := str(item["bone_name"])
		var att: BoneAttachment3D = rigid_sockets.get(bname, null) as BoneAttachment3D
		if att == null:
			att = BoneAttachment3D.new()
			att.name = "Attach_%s" % bname.validate_node_name()
			skel.add_child(att)
			att.bone_name = bname
			var bidx := skel.find_bone(bname)
			if bidx >= 0:
				att.bone_idx = bidx
			rigid_sockets[bname] = att
		var mi := MeshInstance3D.new()
		mi.name = "Rigid_%s" % str(item["outfit_id"]).validate_node_name()
		var rmesh := item["mesh"] as Mesh
		mi.mesh = rmesh
		var slot_s := str(item.get("slot", ""))
		# Keep weapons and shields undistorted (uniform average scale) when the
		# character has non-uniform height/build scaling, while helmets/hair scale
		# with the morphed head cranium in Full GNM mode.
		if slot_s == "main_weapon" or slot_s == "offhand_shield":
			mi.scale = weapon_unscale
		elif bool(bake.get("used_full_gnm", false)) and (slot_s == "helmet" or slot_s == "hair" or slot_s == "beard"):
			mi.scale = bake.get("full_head_scale", Vector3.ONE) as Vector3
		# Preserve multi-material glTF weapons/shields/crowns (blade/hilt/wood/gold),
		# applying procedural faction ShaderMaterial only to single-material/untextured meshes.
		var keep_embedded := rmesh != null and rmesh.get_surface_count() > 0 \
				and rmesh.surface_get_material(0) != null
		if not keep_embedded:
			mi.material_override = item["material"] as Material
		if tier >= 1:
			mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		att.add_child(mi)


static func _compute_bone_scales(weights: Dictionary) -> Dictionary:
	var hs := lerpf(0.80, 1.24, float(weights.get("head_scale", 0.5)))
	var nk := lerpf(0.78, 1.26, float(weights.get("neck_thickness", 0.5)))
	var sw := lerpf(0.84, 1.20, float(weights.get("shoulder_width", 0.5)))
	var cd := lerpf(0.82, 1.24, float(weights.get("chest_depth", 0.5)))
	var ww := lerpf(0.78, 1.24, float(weights.get("waist_width", 0.5)))
	var hw := lerpf(0.80, 1.24, float(weights.get("hip_width", 0.5)))
	var mt := lerpf(0.84, 1.22, float(weights.get("muscle_mass", 0.5)))
	var al := lerpf(0.82, 1.20, float(weights.get("arm_length", 0.5)))
	var ua := lerpf(0.78, 1.28, float(weights.get("upper_arm_bulk", 0.5))) * lerpf(0.92, 1.08, float(weights.get("muscle_mass", 0.5)))
	var fa := lerpf(0.78, 1.28, float(weights.get("forearm_bulk", 0.5))) * lerpf(0.94, 1.06, float(weights.get("muscle_mass", 0.5)))
	var hnd := lerpf(0.76, 1.28, float(weights.get("hand_size", 0.5)))
	var ll := lerpf(0.84, 1.18, float(weights.get("leg_length", 0.5)))
	var th := lerpf(0.78, 1.28, float(weights.get("thigh_bulk", 0.5))) * lerpf(0.92, 1.08, float(weights.get("muscle_mass", 0.5)))
	var cf := lerpf(0.78, 1.28, float(weights.get("calf_bulk", 0.5)))
	var ft := lerpf(0.78, 1.26, float(weights.get("foot_size", 0.5)))

	# Compensate child bone scales so parent bulk/length changes stay localized cleanly.
	var neck_inv_xz := 1.0 / maxf(nk, 0.2)
	var fa_rel_y := fa / maxf(ua, 0.2)
	var hnd_comp_x := hnd / maxf(al, 0.2)
	var hnd_comp_yz := hnd / maxf(fa, 0.2)
	var cf_rel_xz := cf / maxf(th, 0.2)
	var ft_comp_xz := ft / maxf(cf, 0.2)
	var ft_comp_y := ft / maxf(ll, 0.2)
	return {
		"pelvis":     Vector3(hw, 1.0, lerpf(1.0, hw, 0.55)),
		"spine_01":   Vector3(ww / maxf(hw, 0.2), 1.0, ww / maxf(lerpf(1.0, hw, 0.55), 0.2)),
		"spine_02":   Vector3(lerpf(ww, sw, 0.55) / maxf(ww, 0.2), 1.0, cd / maxf(ww, 0.2)),
		"spine_03":   Vector3(sw / maxf(lerpf(ww, sw, 0.55), 0.2), 1.0, 1.0),
		"neck_01":    Vector3(nk, 1.0, nk),
		"head":       Vector3(hs * neck_inv_xz, hs, hs * neck_inv_xz),
		"upperarm_l": Vector3(al, ua, ua),
		"lowerarm_l": Vector3(1.0, fa_rel_y, fa_rel_y),
		"hand_l":     Vector3(hnd_comp_x, hnd_comp_yz, hnd_comp_yz),
		"upperarm_r": Vector3(al, ua, ua),
		"lowerarm_r": Vector3(1.0, fa_rel_y, fa_rel_y),
		"hand_r":     Vector3(hnd_comp_x, hnd_comp_yz, hnd_comp_yz),
		"thigh_l":    Vector3(th, ll, th),
		"calf_l":     Vector3(cf_rel_xz, 1.0, cf_rel_xz),
		"foot_l":     Vector3(ft_comp_xz, ft_comp_y, ft_comp_xz),
		"thigh_r":    Vector3(th, ll, th),
		"calf_r":     Vector3(cf_rel_xz, 1.0, cf_rel_xz),
		"foot_r":     Vector3(ft_comp_xz, ft_comp_y, ft_comp_xz),
		"clavicle_l": Vector3(lerpf(1.0, sw, 0.4), lerpf(1.0, mt, 0.3), lerpf(1.0, cd, 0.3)),
		"clavicle_r": Vector3(lerpf(1.0, sw, 0.4), lerpf(1.0, mt, 0.3), lerpf(1.0, cd, 0.3)),
	}


static func compute_skeleton_rest_offsets(weights: Dictionary, h_scale: float, b_scale: float) -> Dictionary:
	var sh_w := (float(weights.get("shoulder_width", 0.5)) - 0.5) * 0.06
	var arm_l := (float(weights.get("arm_length", 0.5)) - 0.5) * 0.05
	var leg_l := (float(weights.get("leg_length", 0.5)) - 0.5) * 0.06
	var dh := (h_scale - 1.0) * 0.94
	return {
		"pelvis": Vector3(0.0, dh + leg_l, 0.0),
		"clavicle_l": Vector3(-sh_w * 0.6, 0.0, 0.0),
		"clavicle_r": Vector3(sh_w * 0.6, 0.0, 0.0),
		"upperarm_l": Vector3(-sh_w * 0.4, 0.0, 0.0),
		"upperarm_r": Vector3(sh_w * 0.4, 0.0, 0.0),
		"lowerarm_l": Vector3(0.0, -arm_l, 0.0),
		"lowerarm_r": Vector3(0.0, -arm_l, 0.0),
		"calf_l": Vector3(0.0, -leg_l * 0.5, 0.0),
		"calf_r": Vector3(0.0, -leg_l * 0.5, 0.0),
		"spine_03": Vector3(0.0, (b_scale - 1.0) * 0.03, 0.0),
	}


# Build morphed & bitmask-culled GNM body ArrayMesh.
# LOD 0: 6 split UDIM [0,1] surfaces + facial blend shapes on Surface 0 (Head).
# LOD 1: single decimated surface, no facial morphs.
static func _build_morphed_culled_body(weights: Dictionary, h_scale: float, b_scale: float,
		hidden_mask: int, lod_tier: int) -> Dictionary:
	var subdiv := 2 if lod_tier == 0 else 1
	var kept_tris := 0
	var culled_tris := 0
	var tris_per_box := 6 * subdiv * subdiv * 2

	# Group unculled parts by UDIM surface index (0..5 at LOD 0, or 0 at LOD 1).
	var surfaces := {} # surf_idx -> Array of {bone, center, size, tags}
	for part in GNMPlaceholderFactory.BODY_PARTS:
		var s_idx := int(part[0]) if lod_tier == 0 else 0
		var region := str(part[1])
		var region_bit := int(OutfitRegistry.BODY_REGION_BITS.get(region, 0))
		if region_bit != 0 and (hidden_mask & region_bit) != 0:
			culled_tris += tris_per_box
			continue
		kept_tris += tris_per_box
		var morphed := _apply_gnm_morph_to_part(part[3] as Vector3, part[4] as Vector3,
				part[5] as Array, weights, h_scale, b_scale)
		if not surfaces.has(s_idx):
			surfaces[s_idx] = []
		(surfaces[s_idx] as Array).append({
			"bone": str(part[2]),
			"center": morphed["center"],
			"size": morphed["size"],
			"region": region,
		})

	var mesh := ArrayMesh.new()
	if lod_tier == 0:
		# Register 3 curated GNM facial expression blend shapes for LOD 0 head surface.
		mesh.add_blend_shape(&"brow_furrow")
		mesh.add_blend_shape(&"jaw_shout")
		mesh.add_blend_shape(&"eye_squint")

	var s_keys := surfaces.keys()
	s_keys.sort()
	for s_idx in s_keys:
		var parts: Array = surfaces[s_idx]
		var verts := PackedVector3Array()
		var norms := PackedVector3Array()
		var uvs := PackedVector2Array()
		var uv2s := PackedVector2Array()
		var bones := PackedInt32Array()
		var weights_arr := PackedFloat32Array()
		var indices := PackedInt32Array()
		var is_head_v := PackedByteArray()

		for p in parts:
			var before_v := verts.size()
			var b_idx := GNMPlaceholderFactory.bone_index(str(p["bone"]))
			GNMPlaceholderFactory._append_box(verts, norms, uvs, uv2s, bones, weights_arr, indices,
					p["center"] as Vector3, p["size"] as Vector3, b_idx, subdiv, true)
			var is_h := 1 if str(p["region"]) == "Head" else 0
			for _k in range(before_v, verts.size()):
				is_head_v.append(is_h)

		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = verts
		arrays[Mesh.ARRAY_NORMAL] = norms
		arrays[Mesh.ARRAY_TEX_UV] = uvs
		arrays[Mesh.ARRAY_BONES] = bones
		arrays[Mesh.ARRAY_WEIGHTS] = weights_arr
		arrays[Mesh.ARRAY_INDEX] = indices

		var blend_arrays: Array = []
		if lod_tier == 0:
			blend_arrays = _build_facial_blend_shapes(verts, norms, is_head_v)
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, blend_arrays)

	return {
		"mesh": mesh,
		"kept_tris": kept_tris,
		"culled_tris": culled_tris,
	}


static func _build_facial_blend_shapes(base_v: PackedVector3Array, base_n: PackedVector3Array,
		is_head_v: PackedByteArray) -> Array:
	var n := base_v.size()
	var shapes: Array = []
	for sh_i in 3:
		var sv := base_v.duplicate()
		for vi in n:
			if is_head_v[vi] == 0:
				continue
			var p := sv[vi]
			if sh_i == 0 and p.z > 0.05 and p.y > 1.70: # brow_furrow
				sv[vi] = p + Vector3(0.0, -0.012, 0.010)
			elif sh_i == 1 and p.z > 0.05 and p.y < 1.63: # jaw_shout
				sv[vi] = p + Vector3(0.0, -0.025, 0.012)
			elif sh_i == 2 and p.z > 0.05 and absf(p.y - 1.68) < 0.05: # eye_squint
				sv[vi] = p + Vector3(0.0, -0.006, -0.006)
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = sv
		arr[Mesh.ARRAY_NORMAL] = base_n
		shapes.append(arr)
	return shapes


static func _apply_gnm_morph_to_part(center: Vector3, size: Vector3, tags: Array,
		w: Dictionary, h_scale: float, b_scale: float) -> Dictionary:
	var c := Vector3(center.x * b_scale, center.y * h_scale, center.z * b_scale)
	var s := Vector3(size.x * b_scale, size.y * h_scale, size.z * b_scale)
	var muscle := lerpf(0.90, 1.15, float(w.get("muscle_mass", 0.5)))
	for t in tags:
		match str(t):
			"shoulders":
				var sw := lerpf(0.88, 1.18, float(w.get("shoulder_width", 0.5)))
				s.x *= sw
			"chest":
				var cd := lerpf(0.88, 1.18, float(w.get("chest_depth", 0.5)))
				s.z *= cd * muscle
			"waist":
				var ww := lerpf(0.86, 1.18, float(w.get("waist_width", 0.5)))
				s.x *= ww; s.z *= ww
			"hips":
				var hw := lerpf(0.90, 1.14, float(w.get("hip_width", 0.5)))
				s.x *= hw
			"arms":
				s.x *= muscle; s.z *= muscle
			"legs":
				var ll := lerpf(0.94, 1.08, float(w.get("leg_length", 0.5)))
				s.y *= ll; s.x *= muscle
			"head":
				var hs := lerpf(0.92, 1.10, float(w.get("head_scale", 0.5)))
				var jw := lerpf(0.92, 1.12, float(w.get("jaw_width", 0.5)))
				s *= Vector3(hs * jw, hs, hs)
			"neck":
				var nt := lerpf(0.88, 1.16, float(w.get("neck_thickness", 0.5)))
				s.x *= nt; s.z *= nt
	return {"center": c, "size": s}


static func _get_skin_texture() -> Texture2D:
	if _skin_tex_cache == null and ResourceLoader.exists(SKIN_TEX_PATH):
		_skin_tex_cache = load(SKIN_TEX_PATH) as Texture2D
	return _skin_tex_cache


static func _get_eye_material() -> StandardMaterial3D:
	if _eye_mat_cache == null:
		var m := StandardMaterial3D.new()
		m.roughness = 0.14
		m.metallic = 0.0
		if _eye_tex_cache == null and ResourceLoader.exists(EYE_TEX_PATH):
			_eye_tex_cache = load(EYE_TEX_PATH) as Texture2D
		if _eye_tex_cache != null:
			m.albedo_texture = _eye_tex_cache
		else:
			m.albedo_color = Color(0.92, 0.90, 0.88)
		_eye_mat_cache = m
	return _eye_mat_cache


static func _get_teeth_material() -> StandardMaterial3D:
	if _teeth_mat_cache == null:
		var m := StandardMaterial3D.new()
		m.albedo_color = Color(0.90, 0.87, 0.80)
		m.roughness = 0.35
		_teeth_mat_cache = m
	return _teeth_mat_cache


static func _get_tongue_material() -> StandardMaterial3D:
	if _tongue_mat_cache == null:
		var m := StandardMaterial3D.new()
		m.albedo_color = Color(0.52, 0.25, 0.24)
		m.roughness = 0.65
		_tongue_mat_cache = m
	return _tongue_mat_cache


static func _make_character_material(role: int, skin: Color, prim: Color, sec: Color,
		wear: float, scar: float) -> ShaderMaterial:
	var mat := ShaderMaterial.new()
	mat.shader = SKIN_SHADER
	mat.set_shader_parameter("u_surface_role", role)
	mat.set_shader_parameter("u_skin_tint", skin)
	mat.set_shader_parameter("u_primary_tint", prim)
	mat.set_shader_parameter("u_secondary_tint", sec)
	mat.set_shader_parameter("u_wear_amount", wear)
	mat.set_shader_parameter("u_scar_intensity", scar)
	mat.set_shader_parameter("u_wrinkle_strength", 0.0)
	if role == 0:
		var stex := _get_skin_texture()
		if stex != null:
			mat.set_shader_parameter("u_albedo_tex", stex)
	return mat


static func _material_for_outfit(oid: String, slot: String, cloth_mat: Material,
		metal_mat: Material, hair_mat: Material) -> Material:
	if slot == "hair" or slot == "beard":
		return hair_mat
	if slot == "main_weapon" or slot == "offhand_shield" or slot == "helmet" \
			or oid.contains("armor_") or oid.contains("greaves_heavy"):
		if not oid.contains("cloth") and not oid.contains("headwrap") and not oid.contains("hat_") \
				and not oid.contains("robe") and not oid.contains("fan"):
			return metal_mat
	return cloth_mat
