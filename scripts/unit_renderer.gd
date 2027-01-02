class_name UnitRenderer
extends Node3D

# ---------------------------------------------------------------------------
# Unified Purely Distance-Based 4-Tier Character & Army Renderer
# (Milestone 2: Battle-Wide Modular LOD 2/3 + GPU Bone-Matrix Skinning;
#  Milestone 3 hook: HeroRigPool for LOD 0 / LOD 1 spatial promotion).
#
# Architectural invariants:
#   * LOD 0 (0-18 m ±2 m) & LOD 1 (18-45 m ±3 m): Delegated to `HeroRigPool`
#     via O(k) `SimGrid` / `MegaArmySim` spatial queries around `battle_camera.gd`
#     + active duels (never scanning the full army).
#   * LOD 2 (45-160 m ±8 m): **Battle-Wide Modular Outfit Buckets** — 1
#     `MultiMeshInstance3D` per unique `(slot, outfit_id)` (plus base body and
#     bespoke `lod2_mesh_override`) across the ENTIRE battlefield, never
#     per-regiment, so scavenged mismatched veteran armor adds ZERO extra draw
#     calls! Driven by the shared `RGBA16F` GPU Bone-Matrix Texture in
#     `shaders/unit_instanced.gdshader`.
#   * LOD 3 (160 m+): Ultra-low-poly (~120-320 tri) weapon-class silhouettes
#     tinted to unit colors, cheap vertex march bobbing, NO bone texture
#     lookups, and NO shadow casting.
#   * Coarse frustum culling over `SimGrid` cells / squad chunks before
#     appending instance buffers via `RenderingServer.multimesh_set_buffer`.
# ---------------------------------------------------------------------------

const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")
const CharacterDNA := preload("res://scripts/character/character_dna.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")
const BoneTextureBaker := preload("res://scripts/character/bone_texture_baker.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")
const GNMAssetLoader := preload("res://scripts/character/gnm_asset_loader.gd")
const HeroRigPoolScript := preload("res://scripts/character/hero_rig_pool.gd")

const UNIT_SHADER := preload("res://shaders/unit_instanced.gdshader")
const RING_SHADER := preload("res://shaders/ring_instanced.gdshader")

const DEFAULT_THRESHOLD := 120
const MAX_LOD_LABELS := 36
const LABEL_LOD_INTERVAL := 0.25

var enabled := false
var mega_mode := false
var instanced_threshold := DEFAULT_THRESHOLD
var distance_lod_enabled := true

# Configurable distance thresholds & hysteresis margins
var lod2_dist := 160.0
var lod2_hysteresis := 8.0

# External references injected by BattleManager
var appearance_store = null # AppearanceStore
var hero_rig_pool = null    # HeroRigPool (Milestone 3)

# Battle-wide LOD 2 modular buckets (Standard mode):
#   bucket_key ("body" | "outfit:<id>" | "override:<path>") -> MultiMeshInstance3D
var _lod2_buckets := {}
var _lod2_bufs := {} # bucket_key -> reusable PackedFloat32Array (zero per-frame alloc!)
# Battle-wide LOD 3 silhouette buckets (Standard mode):
#   weapon_class -> MultiMeshInstance3D (no shadows, no bone texture)
var _lod3_buckets := {}
var _lod3_bufs := {} # weapon_class -> reusable PackedFloat32Array
var _ring_mm: MultiMeshInstance3D = null
var _ring_buf := PackedFloat32Array()

var _dirty := true
var _mega_buckets_dirty := false
var _label_lod_timer := 0.0

# Per-unit LOD 2 vs LOD 3 hysteresis memory (unit_id -> 2 or 3)
var _far_tier_by_id := {}

# Reusable per-frame stats
var _last_rendered_units := 0
var _last_lod_counts := {0: 0, 1: 0, 2: 0, 3: 0}
var _last_frustum_culled := 0

# Shared GPU Bone-Matrix Texture & clip table
var _bone_tex: ImageTexture = null
var _clip_table: Array[Vector4] = []

# Zero-copy GPU Mega-Sim resources (battle-wide modular outfit buckets!)
var _mega_tex: ImageTexture = null
var _mega_img: Image = null
var _mega_lod2_buckets := {} # bucket_key -> MultiMeshInstance3D
var _mega_lod3_buckets := {} # weapon_class -> MultiMeshInstance3D
var _mega_ring_mm: MultiMeshInstance3D = null
var _mega_mats: Array[ShaderMaterial] = []
var _mega_cull_mats: Array[ShaderMaterial] = []
var _mega_prev_promoted := PackedInt32Array()
var _mega_map_half := 80.0
var _mega_sim_ref = null


func mark_dirty() -> void:
	_dirty = true


func reload_settings() -> void:
	lod2_dist = maxf(Settings.getf("character.lod2_dist", 160.0), 60.0)
	lod2_hysteresis = clampf(Settings.getf("character.lod2_hysteresis", 8.0), 1.0, 30.0)
	if hero_rig_pool != null and hero_rig_pool.has_method("reload_settings"):
		hero_rig_pool.reload_settings()


func _ready() -> void:
	reload_settings()
	_ensure_bone_resources()
	_build_ring_batch()
	if hero_rig_pool == null:
		hero_rig_pool = HeroRigPoolScript.new()
		hero_rig_pool.name = "HeroRigPool"
		add_child(hero_rig_pool)


func _ensure_bone_resources() -> void:
	if _bone_tex == null:
		_bone_tex = BoneTextureBaker.get_shared_bone_texture()
	if _clip_table.is_empty():
		_clip_table = AnimationRegistry.gpu_clip_table()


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


# Called by BattleManager.equip_scavenged_item() whenever a soldier swaps gear.
func on_unit_scavenged(unit_id: int, _slot_idx: int, _old_outfit: String, _new_outfit: String) -> void:
	_dirty = true
	if mega_mode:
		_mega_buckets_dirty = true
	if hero_rig_pool != null and hero_rig_pool.has_method("invalidate_unit"):
		hero_rig_pool.invalidate_unit(unit_id)


# ---------------------------------------------------------------------------
# Battle-Wide Bucket Creation Helpers (LOD 2 & LOD 3)
# ---------------------------------------------------------------------------

func _make_lod2_material(is_mega: bool, roughness: float = 0.72, metallic: float = 0.14) -> ShaderMaterial:
	_ensure_bone_resources()
	var smat := ShaderMaterial.new()
	smat.shader = UNIT_SHADER
	smat.set_shader_parameter("u_render_mode", 1 if is_mega else 0)
	smat.set_shader_parameter("u_use_state_tex", is_mega)
	smat.set_shader_parameter("u_bone_tex", _bone_tex)
	smat.set_shader_parameter("u_anim_clips", _clip_table)
	smat.set_shader_parameter("u_roughness", roughness)
	smat.set_shader_parameter("u_metallic", metallic)
	if is_mega and _mega_tex != null:
		smat.set_shader_parameter("u_state_tex", _mega_tex)
	return smat


func _make_lod3_material(is_mega: bool) -> ShaderMaterial:
	var smat := ShaderMaterial.new()
	smat.shader = UNIT_SHADER
	smat.set_shader_parameter("u_render_mode", 2)
	smat.set_shader_parameter("u_use_state_tex", is_mega)
	smat.set_shader_parameter("u_roughness", 0.85)
	smat.set_shader_parameter("u_metallic", 0.05)
	if is_mega and _mega_tex != null:
		smat.set_shader_parameter("u_state_tex", _mega_tex)
	return smat


func _mesh_for_lod2_bucket(bucket_key: String) -> Mesh:
	if bucket_key == "body":
		if GNMAssetLoader.has_real_gnm_assets():
			var real_m := GNMAssetLoader.get_lod2_gpu_body_mesh()
			if real_m != null:
				return real_m
		return GNMPlaceholderFactory.get_lod2_body_mesh()
	if bucket_key.begins_with("outfit:"):
		var oid := bucket_key.substr(7)
		var m := OutfitRegistry.get_mesh(oid, 2)
		if m != null:
			return m
		return GNMPlaceholderFactory.get_lod2_body_mesh()
	if bucket_key.begins_with("override:"):
		var path := bucket_key.substr(9)
		if not path.is_empty() and ResourceLoader.exists(path):
			var res = load(path)
			if res is Mesh:
				return res as Mesh
		return GNMPlaceholderFactory.get_lod2_body_mesh()
	return GNMPlaceholderFactory.get_lod2_body_mesh()


func _ensure_lod2_bucket(bucket_key: String) -> MultiMeshInstance3D:
	if _lod2_buckets.has(bucket_key):
		return _lod2_buckets[bucket_key] as MultiMeshInstance3D
	var mesh := _mesh_for_lod2_bucket(bucket_key)
	var is_metal := bucket_key.contains("armor_") or bucket_key.contains("helmet_") \
			or bucket_key.contains("weapon_") or bucket_key.contains("shield_") or bucket_key.contains("greaves_heavy")
	var smat := _make_lod2_material(false, 0.45 if is_metal else 0.78, 0.55 if is_metal else 0.06)
	var mm := MultiMesh.new()
	mm.mesh = mesh
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.use_custom_data = true
	mm.instance_count = 0
	var mmi := MultiMeshInstance3D.new()
	mmi.name = "LOD2_%s" % bucket_key.validate_node_name()
	mmi.multimesh = mm
	mmi.material_override = smat
	mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	add_child(mmi)
	_lod2_buckets[bucket_key] = mmi
	return mmi


func _ensure_lod3_bucket(weapon_class: String) -> MultiMeshInstance3D:
	if _lod3_buckets.has(weapon_class):
		return _lod3_buckets[weapon_class] as MultiMeshInstance3D
	var mesh := GNMPlaceholderFactory.get_lod3_silhouette(weapon_class)
	var smat := _make_lod3_material(false)
	var mm := MultiMesh.new()
	mm.mesh = mesh
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.use_custom_data = true
	mm.instance_count = 0
	var mmi := MultiMeshInstance3D.new()
	mmi.name = "LOD3_%s" % weapon_class.validate_node_name()
	mmi.multimesh = mm
	mmi.material_override = smat
	# Constraint: LOD 3 silhouettes never cast shadows.
	mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mmi)
	_lod3_buckets[weapon_class] = mmi
	return mmi


# ---------------------------------------------------------------------------
# Zero-Copy GPU Mega-Sim Mode (Battle-Wide Modular LOD 2 Buckets + LOD 0/1)
# ---------------------------------------------------------------------------

func setup_mega_sim(mega_sim, map_half: float) -> void:
	_clear_mega_batches()
	mega_mode = true
	enabled = true
	_mega_sim_ref = mega_sim
	_mega_map_half = map_half
	if _ring_mm != null:
		_ring_mm.multimesh.instance_count = 0
	_zero_standard_buckets()

	var tex_w: int = mega_sim.RENDER_TEX_WIDTH
	var tex_h: int = mega_sim.render_tex_height
	_mega_img = Image.create_from_data(tex_w, tex_h, false, Image.FORMAT_RGBAF, mega_sim.render_bytes)
	_mega_tex = ImageTexture.create_from_image(_mega_img)
	_rebuild_mega_modular_buckets(mega_sim, map_half)
	_build_mega_ring_batch(mega_sim, map_half)
	_tune_mega_directional_light(mega_sim.count)


func _tune_mega_directional_light(unit_count: int) -> void:
	# Keep DirectionalLight3D shadow cascades focused on the LOD 0/1/2 combat zone
	# instead of re-rasterizing 10,000+ units across 4 far cascades every frame!
	if unit_count < 1500:
		return
	var root := get_tree().root if get_tree() != null else null
	if root == null:
		return
	var sun := root.find_child("DirectionalLight3D", true, false) as DirectionalLight3D
	if sun != null:
		if unit_count >= 6000:
			sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
			sun.directional_shadow_max_distance = 95.0
		else:
			sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
			sun.directional_shadow_max_distance = 110.0
		sun.directional_shadow_fade_start = 0.78


func _rebuild_mega_modular_buckets(mega_sim, map_half: float) -> void:
	for mmi in _mega_lod2_buckets.values():
		if is_instance_valid(mmi):
			(mmi as Node).queue_free()
	_mega_lod2_buckets.clear()
	for mmi in _mega_lod3_buckets.values():
		if is_instance_valid(mmi):
			(mmi as Node).queue_free()
	_mega_lod3_buckets.clear()
	_mega_mats.clear()
	_mega_cull_mats.clear()

	var cull_box := AABB(
		Vector3(-map_half - 64.0, -64.0, -map_half - 64.0),
		Vector3((map_half + 64.0) * 2.0, 256.0, (map_half + 64.0) * 2.0)
	)

	# Group ALL non-building units battle-wide by unique modular outfit_id
	# (plus shared base body & bespoke lod2_mesh_override) — NEVER per-regiment!
	# Simultaneously collect LOD 3 silhouette buckets by weapon_class for GPU LOD switching!
	var by_bucket := {} # bucket_key -> Array[int] (slots)
	var by_lod3 := {}   # weapon_class -> Array[int] (slots)
	var live_total := 0
	for s in mega_sim.count:
		if mega_sim.is_bldg[s] != 0:
			continue
		live_total += 1
		var wc := _weapon_class_for_unit(s, mega_sim.get_unit_type_id(s))
		if not by_lod3.has(wc):
			by_lod3[wc] = []
		(by_lod3[wc] as Array).append(s)

		if appearance_store != null and appearance_store.has_unit(s):
			var pid: int = appearance_store.preset_id[s]
			var lod2_ov := ""
			if pid >= 0:
				var pdict := CharacterRegistry.get_by_id(pid)
				lod2_ov = str(pdict.get("lod2_mesh_override", ""))
			if not lod2_ov.is_empty():
				var ovk := "override:" + lod2_ov
				if not by_bucket.has(ovk): by_bucket[ovk] = []
				(by_bucket[ovk] as Array).append(s)
				continue
			if not by_bucket.has("body"): by_bucket["body"] = []
			(by_bucket["body"] as Array).append(s)
			var packed: int = appearance_store.outfit_slots[s]
			var skip_micro_slots := int(mega_sim.count) >= 4000
			for si in OutfitRegistry.SLOTS.size():
				# In 4,000+ unit battles, skip 2-pixel hair/beard buckets at LOD 2
				# (they still render in full detail whenever promoted to LOD 0/1!).
				if skip_micro_slots and (si == 0 or si == 1):
					continue
				var b := OutfitRegistry.get_slot_byte(packed, si)
				if b <= 0:
					continue
				var oid := OutfitRegistry.outfit_id_for_slot_byte(si, b)
				if oid.is_empty():
					continue
				var bk := "outfit:" + oid
				if not by_bucket.has(bk): by_bucket[bk] = []
				(by_bucket[bk] as Array).append(s)
		else:
			if not by_bucket.has("body"): by_bucket["body"] = []
			(by_bucket["body"] as Array).append(s)

	_last_rendered_units = live_total
	_last_lod_counts = {0: 0, 1: 0, 2: live_total, 3: 0}

	for bk in by_bucket.keys():
		var slots: Array = by_bucket[bk]
		if slots.is_empty():
			continue
		var bk_str := str(bk)
		var mesh := _mesh_for_lod2_bucket(bk_str)
		var is_metal := bk_str.contains("armor_") or bk_str.contains("helmet_") \
				or bk_str.contains("weapon_") or bk_str.contains("shield_")
		var smat := _make_lod2_material(true, 0.45 if is_metal else 0.78, 0.55 if is_metal else 0.06)
		if live_total >= 4000:
			smat.set_shader_parameter("u_fast_1bone_skin", true)
		_mega_mats.append(smat)
		_mega_cull_mats.append(smat)

		var mm := MultiMesh.new()
		mm.mesh = mesh
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_colors = true
		mm.use_custom_data = true
		mm.instance_count = slots.size()
		# Stride = 20 floats/instance: 12 transform + 4 RGBA color + 4 custom_data
		var buf := PackedFloat32Array()
		buf.resize(slots.size() * 20)
		var is_body := bk_str == "body"
		var is_hair := bk_str.contains("hair_") or bk_str.contains("beard_")
		for i in slots.size():
			var s := int(slots[i])
			var o := i * 20
			buf[o + 0] = 1.0; buf[o + 5] = 1.0; buf[o + 10] = 1.0
			var col := _bucket_color_for_unit(s, bk_str, is_body, is_hair,
					mega_sim.get_unit_type_id(s), mega_sim.team[s], false)
			buf[o + 12] = col.r; buf[o + 13] = col.g; buf[o + 14] = col.b; buf[o + 15] = col.a
			var scales: Vector2 = appearance_store.get_scales(s) if (appearance_store != null and appearance_store.has_unit(s)) else Vector2.ONE
			buf[o + 16] = float(s)
			buf[o + 17] = CharacterDNA.pack_scale_gpu(scales.x, scales.y)
			buf[o + 18] = 0.0
			buf[o + 19] = 0.0
		RenderingServer.multimesh_set_buffer(mm.get_rid(), buf)

		var mmi := MultiMeshInstance3D.new()
		mmi.name = "MegaLOD2_%s" % bk_str.validate_node_name()
		mmi.multimesh = mm
		mmi.material_override = smat
		mmi.custom_aabb = cull_box
		# Only the base body / bespoke override casts shadows at LOD 2 in Mega-Sim —
		# cuts shadow-pass triangles by ~80% while keeping full soldier shadows!
		if is_body or bk_str.begins_with("override:"):
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		else:
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mmi)
		_mega_lod2_buckets[bk] = mmi

	# Build battle-wide Mega-Sim LOD 3 far silhouette buckets (NO shadows, ZERO bone fetches!)
	for wc in by_lod3.keys():
		var slots3: Array = by_lod3[wc]
		if slots3.is_empty():
			continue
		var wc_str := str(wc)
		var mesh3 := GNMPlaceholderFactory.get_lod3_silhouette(wc_str)
		var smat3 := _make_lod3_material(true)
		_mega_mats.append(smat3)
		_mega_cull_mats.append(smat3)

		var mm3 := MultiMesh.new()
		mm3.mesh = mesh3
		mm3.transform_format = MultiMesh.TRANSFORM_3D
		mm3.use_colors = true
		mm3.use_custom_data = true
		mm3.instance_count = slots3.size()
		var buf3 := PackedFloat32Array()
		buf3.resize(slots3.size() * 20)
		for i in slots3.size():
			var s := int(slots3[i])
			var o := i * 20
			buf3[o + 0] = 1.0; buf3[o + 5] = 1.0; buf3[o + 10] = 1.0
			var col3 := _bucket_color_for_unit(s, "lod3", false, false,
					mega_sim.get_unit_type_id(s), mega_sim.team[s], false)
			buf3[o + 12] = col3.r; buf3[o + 13] = col3.g; buf3[o + 14] = col3.b; buf3[o + 15] = col3.a
			buf3[o + 16] = float(s)
			buf3[o + 17] = 0.0; buf3[o + 18] = 0.0; buf3[o + 19] = 0.0
		RenderingServer.multimesh_set_buffer(mm3.get_rid(), buf3)

		var mmi3 := MultiMeshInstance3D.new()
		mmi3.name = "MegaLOD3_%s" % wc_str.validate_node_name()
		mmi3.multimesh = mm3
		mmi3.material_override = smat3
		mmi3.custom_aabb = cull_box
		mmi3.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mmi3)
		_mega_lod3_buckets[wc_str] = mmi3

	_mega_buckets_dirty = false


func _build_mega_ring_batch(mega_sim, map_half: float) -> void:
	var cull_box := AABB(
		Vector3(-map_half - 64.0, -64.0, -map_half - 64.0),
		Vector3((map_half + 64.0) * 2.0, 256.0, (map_half + 64.0) * 2.0)
	)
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
	_mega_ring_mm.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_mega_ring_mm.visible = false
	add_child(_mega_ring_mm)


func set_mega_rings_visible(has_selection: bool) -> void:
	if _mega_ring_mm != null and is_instance_valid(_mega_ring_mm):
		_mega_ring_mm.visible = has_selection


func update_mega_camera_cull(cam: Camera3D) -> void:
	if not mega_mode or cam == null or _mega_cull_mats.is_empty():
		return
	var cpos := cam.global_position
	var eff_d := minf(lod2_dist, 115.0) if _last_rendered_units >= 4000 else lod2_dist
	var eff_d2 := eff_d * eff_d
	var fplanes := cam.get_frustum()
	var pvecs: Array[Vector4] = []
	if fplanes.size() >= 6:
		for i in 6:
			var pl := fplanes[i]
			pvecs.append(Vector4(pl.normal.x, pl.normal.y, pl.normal.z, pl.d))
	var use_cull := pvecs.size() == 6 and not _is_headless()
	for smat in _mega_cull_mats:
		smat.set_shader_parameter("u_cam_pos", cpos)
		smat.set_shader_parameter("u_lod2_dist_sq", eff_d2)
		smat.set_shader_parameter("u_use_gpu_cull", use_cull)
		if use_cull:
			smat.set_shader_parameter("u_frustum_planes", pvecs)


# Single-call texture upload (~0.15-0.25 ms for 10,000-30,000 units) + O(k) HeroRigPool sync
# + GPU-driven LOD 2 <-> LOD 3 distance switching & frustum culling uniforms.
func sync_mega_sim(mega_sim, cam: Camera3D = null, delta: float = 0.016, active_duels: Array = []) -> void:
	if not mega_mode or _mega_tex == null or mega_sim == null:
		return
	if _mega_buckets_dirty:
		_rebuild_mega_modular_buckets(mega_sim, _mega_map_half)
	# Update GPU LOD 2 <-> LOD 3 cutoff & frustum planes once per frame on all Mega-Sim materials!
	update_mega_camera_cull(cam)
	# Milestone 3 hook: spatial LOD 0/1 promotion via MegaArmySim.query_nearby_slots()
	if hero_rig_pool != null and cam != null and hero_rig_pool.has_method("sync_mega_sim"):
		var promoted: PackedInt32Array = hero_rig_pool.sync_mega_sim(mega_sim, appearance_store, cam, delta, active_duels)
		# Patch VIS_PROMOTED bit directly into `render_bytes` on the EXACT SAME FRAME
		# so promoted LOD 2 meshes vanish and demoted LOD 2 meshes reappear with ZERO 1-frame flicker!
		if mega_sim.has_method("patch_promoted_in_render_bytes"):
			mega_sim.patch_promoted_in_render_bytes(_mega_prev_promoted, promoted)
		_mega_prev_promoted = promoted.duplicate()
		mega_sim.set_promoted_slots(promoted)
		var l0 := int(hero_rig_pool.active_lod0_count())
		var l1 := int(hero_rig_pool.active_lod1_count())
		_last_lod_counts = {0: l0, 1: l1, 2: maxi(_last_rendered_units - l0 - l1, 0), 3: 0}
	if _mega_img == null:
		_mega_img = Image.create_from_data(
			mega_sim.RENDER_TEX_WIDTH,
			mega_sim.render_tex_height,
			false,
			Image.FORMAT_RGBAF,
			mega_sim.render_bytes
		)
	else:
		_mega_img.set_data(
			mega_sim.RENDER_TEX_WIDTH,
			mega_sim.render_tex_height,
			false,
			Image.FORMAT_RGBAF,
			mega_sim.render_bytes
		)
	_mega_tex.update(_mega_img)


func _clear_mega_batches() -> void:
	for mmi in _mega_lod2_buckets.values():
		if is_instance_valid(mmi):
			(mmi as Node).queue_free()
	_mega_lod2_buckets.clear()
	for mmi in _mega_lod3_buckets.values():
		if is_instance_valid(mmi):
			(mmi as Node).queue_free()
	_mega_lod3_buckets.clear()
	if _mega_ring_mm != null and is_instance_valid(_mega_ring_mm):
		_mega_ring_mm.queue_free()
	_mega_ring_mm = null
	_mega_mats.clear()
	_mega_cull_mats.clear()
	_mega_prev_promoted = PackedInt32Array()
	_mega_tex = null
	_mega_img = null
	_mega_sim_ref = null
	mega_mode = false


# ---------------------------------------------------------------------------
# Standard Node3D Mode — Purely Distance-Based LOD 0/1/2/3 + Coarse Culling
# ---------------------------------------------------------------------------

func sync(all_units: Array, cam: Camera3D = null, force_enable: bool = false,
		sim_active: bool = true, delta: float = 0.016,
		sim_grid = null, active_duels: Array = []) -> void:
	if mega_mode:
		return
	if not sim_active and not _dirty and not force_enable and hero_rig_pool == null:
		return
	_dirty = false

	# Count living non-building fighters (excluding custom PackedScene models).
	var fighters: Array = []
	var selected_units: Array = []
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		if u.get_node_or_null("CustomModel") != null:
			continue
		fighters.append(u)
		if u.selected:
			selected_units.append(u)

	var should_enable := force_enable or distance_lod_enabled or fighters.size() >= instanced_threshold
	if not should_enable:
		if enabled:
			_restore_individual_nodes(all_units)
			enabled = false
		return

	var just_enabled := not enabled
	enabled = true

	# Hide legacy per-unit boxes & rings so only the unified 4-tier renderer draws fighters.
	for u in fighters:
		if u._blob != null and u._blob.visible:
			u._blob.visible = false
		if u._ring != null and u._ring.visible:
			u._ring.visible = false

	# 1. Milestone 3: O(k) Spatial LOD 0/1 Promotion via sim_grid + active duels.
	var promoted_ids := {}
	var lod0_n := 0
	var lod1_n := 0
	if hero_rig_pool != null and cam != null and not force_enable \
			and hero_rig_pool.has_method("sync_standard"):
		promoted_ids = hero_rig_pool.sync_standard(sim_grid, all_units, appearance_store, cam, delta, active_duels)
		lod0_n = int(hero_rig_pool.active_lod0_count())
		lod1_n = int(hero_rig_pool.active_lod1_count())
	elif hero_rig_pool != null and hero_rig_pool.has_method("release_all"):
		hero_rig_pool.release_all()

	# 2. Coarse frustum planes (skip culling when `force_enable` or headless/no camera).
	var frustum_planes: Array[Plane] = []
	var use_frustum := (cam != null) and (not force_enable) and (not _is_headless())
	if use_frustum:
		frustum_planes = cam.get_frustum()
	var cam_pos := cam.global_position if cam != null else Vector3(0.0, 50.0, 50.0)
	var enter_lod3_d2 := (lod2_dist + lod2_hysteresis) * (lod2_dist + lod2_hysteresis)
	var exit_lod3_d2 := maxf(lod2_dist - lod2_hysteresis, 10.0) * maxf(lod2_dist - lod2_hysteresis, 10.0)

	# Coarse squad / spatial-cell frustum cache so we test AABBs per chunk instead of per unit.
	var cell_vis_cache := {} # Vector2i(cx,cz) -> bool
	var inv_chunk := 1.0 / 16.0

	var lod2_lists := {} # bucket_key -> Array[Unit]
	var lod3_lists := {} # weapon_class -> Array[Unit]
	var lod2_units := 0
	var lod3_units := 0
	var culled := 0

	for u in fighters:
		var uid: int = int(u.sim_index)
		if promoted_ids.has(uid):
			continue
		var p: Vector3 = u.global_position
		if use_frustum:
			var ck := Vector2i(int(floori(p.x * inv_chunk)), int(floori(p.z * inv_chunk)))
			var vis: bool
			if cell_vis_cache.has(ck):
				vis = bool(cell_vis_cache[ck])
			else:
				var c_center := Vector3((float(ck.x) + 0.5) * 16.0, p.y + 1.2, (float(ck.y) + 0.5) * 16.0)
				vis = _sphere_in_frustum(frustum_planes, c_center, 14.5)
				cell_vis_cache[ck] = vis
			if not vis:
				culled += 1
				continue

		# Determine LOD 2 vs LOD 3 with hysteresis.
		var d2 := cam_pos.distance_squared_to(p)
		var prev_tier := int(_far_tier_by_id.get(uid, 2))
		var tier := prev_tier
		if prev_tier == 3:
			if d2 < exit_lod3_d2:
				tier = 2
		else:
			if cam != null and not force_enable and d2 > enter_lod3_d2:
				tier = 3
		_far_tier_by_id[uid] = tier

		if tier == 3:
			lod3_units += 1
			var wc := _weapon_class_for_unit(uid, str(u.type_id))
			if not lod3_lists.has(wc):
				lod3_lists[wc] = []
			(lod3_lists[wc] as Array).append(u)
		else:
			lod2_units += 1
			_assign_unit_to_lod2_buckets(u, uid, lod2_lists)

	# 3. Upload battle-wide LOD 2 modular MultiMesh buffers (stride 20: 12 xform + 4 color + 4 custom)
	for bk in _lod2_buckets.keys():
		if not lod2_lists.has(bk):
			(_lod2_buckets[bk] as MultiMeshInstance3D).multimesh.visible_instance_count = 0

	for bk in lod2_lists.keys():
		var list: Array = lod2_lists[bk]
		var cnt := list.size()
		var mmi := _ensure_lod2_bucket(str(bk))
		var mm := mmi.multimesh
		if mm.instance_count < cnt:
			mm.instance_count = maxi(cnt, mm.instance_count * 2)
		mm.visible_instance_count = cnt
		var is_body := str(bk) == "body"
		var is_hair := str(bk).contains("hair_") or str(bk).contains("beard_")
		var buf: PackedFloat32Array
		if _lod2_bufs.has(bk):
			buf = _lod2_bufs[bk] as PackedFloat32Array
		else:
			buf = PackedFloat32Array()
		var need := mm.instance_count * 20
		if buf.size() != need:
			buf.resize(need)
			_lod2_bufs[bk] = buf
		for i in cnt:
			var u = list[i]
			var uid: int = int(u.sim_index)
			var b: Basis = u.global_basis
			var p: Vector3 = u.global_position
			var o := i * 20
			# Flip X & Z columns (180 deg Y) so +Z GNM meshes align with Unit's -Z looking_at basis
			buf[o + 0] = -b.x.x; buf[o + 1] = b.y.x; buf[o + 2]  = -b.z.x; buf[o + 3]  = p.x
			buf[o + 4] = -b.x.y; buf[o + 5] = b.y.y; buf[o + 6]  = -b.z.y; buf[o + 7]  = p.y
			buf[o + 8] = -b.x.z; buf[o + 9] = b.y.z; buf[o + 10] = -b.z.z; buf[o + 11] = p.z
			var col := _bucket_color_for_unit(uid, str(bk), is_body, is_hair,
					str(u.type_id), int(u.team), bool(u.routed))
			buf[o + 12] = col.r; buf[o + 13] = col.g; buf[o + 14] = col.b; buf[o + 15] = col.a
			var st_id: int = u.anim_state_id() if u.has_method("anim_state_id") else 0
			var clip := AnimationRegistry.get_state(st_id)
			var phase: float = u.anim_phase_norm() if u.has_method("anim_phase_norm") else 0.0
			var scales: Vector2 = appearance_store.get_scales(uid) if (appearance_store != null and appearance_store.has_unit(uid)) else Vector2.ONE
			buf[o + 16] = float(clip["start_frame"])
			buf[o + 17] = float(clip["end_frame"])
			buf[o + 18] = phase
			buf[o + 19] = CharacterDNA.pack_scale_gpu(scales.x, scales.y)
		RenderingServer.multimesh_set_buffer(mm.get_rid(), buf)

	# 4. Upload LOD 3 far silhouette buffers (no bone texture fetches, no shadows)
	for wc in _lod3_buckets.keys():
		if not lod3_lists.has(wc):
			(_lod3_buckets[wc] as MultiMeshInstance3D).multimesh.visible_instance_count = 0

	for wc in lod3_lists.keys():
		var list: Array = lod3_lists[wc]
		var cnt := list.size()
		var mmi := _ensure_lod3_bucket(str(wc))
		var mm := mmi.multimesh
		if mm.instance_count < cnt:
			mm.instance_count = maxi(cnt, mm.instance_count * 2)
		mm.visible_instance_count = cnt
		var buf: PackedFloat32Array
		if _lod3_bufs.has(wc):
			buf = _lod3_bufs[wc] as PackedFloat32Array
		else:
			buf = PackedFloat32Array()
		var need3 := mm.instance_count * 20
		if buf.size() != need3:
			buf.resize(need3)
			_lod3_bufs[wc] = buf
		for i in cnt:
			var u = list[i]
			var uid: int = int(u.sim_index)
			var b: Basis = u.global_basis
			var p: Vector3 = u.global_position
			var o := i * 20
			buf[o + 0] = -b.x.x; buf[o + 1] = b.y.x; buf[o + 2]  = -b.z.x; buf[o + 3]  = p.x
			buf[o + 4] = -b.x.y; buf[o + 5] = b.y.y; buf[o + 6]  = -b.z.y; buf[o + 7]  = p.y
			buf[o + 8] = -b.x.z; buf[o + 9] = b.y.z; buf[o + 10] = -b.z.z; buf[o + 11] = p.z
			var col := _bucket_color_for_unit(uid, "lod3", false, false,
					str(u.type_id), int(u.team), bool(u.routed))
			buf[o + 12] = col.r; buf[o + 13] = col.g; buf[o + 14] = col.b; buf[o + 15] = col.a
			var phase: float = u.anim_phase_norm() if u.has_method("anim_phase_norm") else 0.0
			buf[o + 16] = 0.0; buf[o + 17] = 0.0; buf[o + 18] = phase; buf[o + 19] = 0.0
		RenderingServer.multimesh_set_buffer(mm.get_rid(), buf)

	_last_rendered_units = lod0_n + lod1_n + lod2_units + lod3_units
	_last_lod_counts = {0: lod0_n, 1: lod1_n, 2: lod2_units, 3: lod3_units}
	_last_frustum_culled = culled

	# 5. Instanced selection rings
	if _ring_mm != null:
		var rmm := _ring_mm.multimesh
		var rcnt := selected_units.size()
		if rmm.instance_count != rcnt:
			rmm.instance_count = rcnt
		if rcnt > 0:
			var rneed := rcnt * 12
			if _ring_buf.size() != rneed:
				_ring_buf.resize(rneed)
			var rbuf := _ring_buf
			for i in rcnt:
				var u = selected_units[i]
				var s := (maxf(u.sep_ext.x, u.sep_ext.y) + 0.25) / 1.25
				var p: Vector3 = u.global_position
				var o := i * 12
				rbuf[o + 0] = s;   rbuf[o + 3] = p.x
				rbuf[o + 5] = 1.0; rbuf[o + 7] = p.y + 0.06
				rbuf[o + 10] = s;  rbuf[o + 11] = p.z
			RenderingServer.multimesh_set_buffer(rmm.get_rid(), rbuf)

	# 6. Floating Label3D LOD cap
	_label_lod_timer -= delta
	if just_enabled or force_enable or _label_lod_timer <= 0.0:
		_label_lod_timer = LABEL_LOD_INTERVAL
		_update_label_lod(all_units, cam)


func _assign_unit_to_lod2_buckets(u, uid: int, lod2_lists: Dictionary) -> void:
	if appearance_store == null or not appearance_store.has_unit(uid):
		if not lod2_lists.has("body"):
			lod2_lists["body"] = []
		(lod2_lists["body"] as Array).append(u)
		return
	var pid: int = appearance_store.preset_id[uid]
	if pid >= 0:
		var pdict := CharacterRegistry.get_by_id(pid)
		var ov := str(pdict.get("lod2_mesh_override", ""))
		if not ov.is_empty():
			var ovk := "override:" + ov
			if not lod2_lists.has(ovk):
				lod2_lists[ovk] = []
			(lod2_lists[ovk] as Array).append(u)
			return
	if not lod2_lists.has("body"):
		lod2_lists["body"] = []
	(lod2_lists["body"] as Array).append(u)
	var packed: int = appearance_store.outfit_slots[uid]
	for si in OutfitRegistry.SLOTS.size():
		var b := OutfitRegistry.get_slot_byte(packed, si)
		if b <= 0:
			continue
		var oid := OutfitRegistry.outfit_id_for_slot_byte(si, b)
		if oid.is_empty():
			continue
		var bk := "outfit:" + oid
		if not lod2_lists.has(bk):
			lod2_lists[bk] = []
		(lod2_lists[bk] as Array).append(u)


func _weapon_class_for_unit(uid: int, type_id: String) -> String:
	if appearance_store != null and appearance_store.has_unit(uid):
		return OutfitRegistry.weapon_class_for(appearance_store.outfit_slots[uid], type_id)
	return OutfitRegistry.weapon_class_for(0, type_id)


func _bucket_color_for_unit(uid: int, bucket_key: String, is_body: bool, is_hair: bool,
		type_id: String, team: int, routed: bool) -> Color:
	var col: Color
	if appearance_store != null and appearance_store.has_unit(uid):
		var c: Dictionary = appearance_store.get_colors(uid)
		if is_body:
			col = c["skin"] as Color
		elif is_hair:
			col = c["hair"] as Color
		elif bucket_key.contains("weapon_"):
			col = Color(0.76, 0.78, 0.82).lerp(c["secondary"] as Color, 0.22)
		elif bucket_key.contains("armor_") or bucket_key.contains("helmet_") or bucket_key.contains("greaves_"):
			col = (c["primary"] as Color).lerp(Color(0.58, 0.60, 0.64), 0.42)
		else:
			col = c["primary"] as Color
		var wear := float(c.get("wear", 0.0))
		if wear > 0.01 and not is_body:
			col = col.lerp(Color(0.28, 0.24, 0.20), wear * 0.30)
	else:
		var d: Dictionary = UnitData.get_data(type_id)
		var base_c: Color = d["color"] as Color
		col = base_c if team == 0 else base_c.darkened(0.35)
	if routed:
		col = col.lerp(Color(0.85, 0.30, 0.30), 0.45)
	return col


static func _sphere_in_frustum(planes: Array[Plane], center: Vector3, radius: float) -> bool:
	for pl in planes:
		if pl.distance_to(center) > radius:
			return false
	return true


static func _is_headless() -> bool:
	var dn := DisplayServer.get_name().to_lower()
	return dn.contains("headless") or dn == ""


func _zero_standard_buckets() -> void:
	for mmi in _lod2_buckets.values():
		(mmi as MultiMeshInstance3D).multimesh.visible_instance_count = 0
	for mmi in _lod3_buckets.values():
		(mmi as MultiMeshInstance3D).multimesh.visible_instance_count = 0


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
	_zero_standard_buckets()
	if _ring_mm != null:
		_ring_mm.multimesh.instance_count = 0
	if hero_rig_pool != null and hero_rig_pool.has_method("release_all"):
		hero_rig_pool.release_all()
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		if u._blob != null:
			u._blob.visible = true
		if u._ring != null:
			u._ring.visible = bool(u.selected)
		if u._label != null:
			u._label.visible = true


# Returns the number of unique living fighter units currently rendered.
func total_instanced_count() -> int:
	return _last_rendered_units


func active_lod2_bucket_count() -> int:
	var n := 0
	if mega_mode:
		for mmi in _mega_lod2_buckets.values():
			if (mmi as MultiMeshInstance3D).multimesh.instance_count > 0:
				n += 1
		return n
	for mmi in _lod2_buckets.values():
		var mm := (mmi as MultiMeshInstance3D).multimesh
		var vis := mm.visible_instance_count if mm.visible_instance_count >= 0 else mm.instance_count
		if vis > 0:
			n += 1
	return n


func active_lod3_bucket_count() -> int:
	var n := 0
	for mmi in _lod3_buckets.values():
		var mm := (mmi as MultiMeshInstance3D).multimesh
		var vis := mm.visible_instance_count if mm.visible_instance_count >= 0 else mm.instance_count
		if vis > 0:
			n += 1
	return n


func get_lod_stats() -> Dictionary:
	return {
		"total_units": _last_rendered_units,
		"lod0": int(_last_lod_counts.get(0, 0)),
		"lod1": int(_last_lod_counts.get(1, 0)),
		"lod2": int(_last_lod_counts.get(2, 0)),
		"lod3": int(_last_lod_counts.get(3, 0)),
		"lod2_buckets": active_lod2_bucket_count(),
		"lod3_buckets": active_lod3_bucket_count(),
		"frustum_culled": _last_frustum_culled,
		"mega_mode": mega_mode,
	}
