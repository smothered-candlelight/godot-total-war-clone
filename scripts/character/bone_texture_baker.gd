@tool
class_name BoneTextureBaker
extends RefCounted

# ---------------------------------------------------------------------------
# GPU Bone-Matrix Texture Baker (`RGBA16F`, Milestone 2).
#
# Samples a 64-joint GNM `Skeleton3D` + `AnimationLibrary` across every state
# slice declared in `data/animations.json`, computes skinning matrices
# (`global_pose * inverse_global_rest`), and packs each 3x4 affine matrix into
# 3 `RGBA16F` texels:
#   Width  = 64 bones * 3 texels/bone = 192 px
#   Height = AnimationRegistry.total_frames (~230 rows -> ~350 KB VRAM!)
#
# Can be invoked offline as an editor `@tool` script to save `.res`/`.exr`
# assets or lazily baked once in-memory at runtime when pre-baked textures are
# not yet present on disk.
# ---------------------------------------------------------------------------

const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")

const BONE_COUNT := 64
const TEXELS_PER_BONE := 3
const TEX_WIDTH := BONE_COUNT * TEXELS_PER_BONE # 192 px
const DEFAULT_BAKED_PATH := "res://assets/animations/gnm_bone_tex.res"

static var _shared_tex: ImageTexture = null
static var _shared_img: Image = null


static func get_shared_bone_texture() -> ImageTexture:
	if _shared_tex != null:
		return _shared_tex
	if ResourceLoader.exists(DEFAULT_BAKED_PATH):
		var loaded = load(DEFAULT_BAKED_PATH)
		if loaded is ImageTexture:
			_shared_tex = loaded as ImageTexture
			return _shared_tex
		elif loaded is Texture2D:
			var img := (loaded as Texture2D).get_image()
			if img != null and not img.is_empty():
				_shared_img = img
				_shared_tex = ImageTexture.create_from_image(img)
				return _shared_tex
	var skel := GNMPlaceholderFactory.create_skeleton()
	var lib := GNMPlaceholderFactory.get_animation_library()
	var img := bake_image(skel, lib)
	skel.free()
	_shared_img = img
	_shared_tex = ImageTexture.create_from_image(img)
	return _shared_tex


static func get_shared_bone_image() -> Image:
	if _shared_img == null:
		get_shared_bone_texture()
	return _shared_img


static func clear_cache() -> void:
	_shared_tex = null
	_shared_img = null


# Bake all animation slices defined in `AnimationRegistry` into an `RGBAH`
# (`RGBA16F`) Image of size `192 x total_frames`.
static func bake_image(skel: Skeleton3D, anim_lib: AnimationLibrary) -> Image:
	AnimationRegistry.ensure_loaded()
	var total_rows := maxi(AnimationRegistry.total_frames, 1)
	var img := Image.create(TEX_WIDTH, total_rows, false, Image.FORMAT_RGBAH)

	var bone_n := mini(skel.get_bone_count(), BONE_COUNT)
	var parents := PackedInt32Array()
	parents.resize(bone_n)
	var rest_local: Array[Transform3D] = []
	var rest_global: Array[Transform3D] = []
	var inv_rest: Array[Transform3D] = []
	rest_local.resize(bone_n)
	rest_global.resize(bone_n)
	inv_rest.resize(bone_n)

	var name_to_idx := {}
	for b in bone_n:
		name_to_idx[skel.get_bone_name(b)] = b
		parents[b] = skel.get_bone_parent(b)
		rest_local[b] = skel.get_bone_rest(b)
		if parents[b] >= 0 and parents[b] < b:
			rest_global[b] = rest_global[parents[b]] * rest_local[b]
		else:
			rest_global[b] = rest_local[b]
		inv_rest[b] = rest_global[b].affine_inverse()

	# Pre-fill every row with identity matrices so unused frames are valid.
	for row in total_rows:
		for b in BONE_COUNT:
			var px := b * TEXELS_PER_BONE
			img.set_pixel(px + 0, row, Color(1.0, 0.0, 0.0, 0.0))
			img.set_pixel(px + 1, row, Color(0.0, 1.0, 0.0, 0.0))
			img.set_pixel(px + 2, row, Color(0.0, 0.0, 1.0, 0.0))

	# Sample each animation state into its `[start_frame .. end_frame]` rows.
	var pose_local: Array[Transform3D] = []
	var pose_global: Array[Transform3D] = []
	pose_local.resize(bone_n)
	pose_global.resize(bone_n)

	for st_name in AnimationRegistry.STATES.keys():
		var st: Dictionary = AnimationRegistry.STATES[st_name]
		var sf := int(st.get("start_frame", 0))
		var ef := int(st.get("end_frame", sf))
		var anim := _find_animation(anim_lib, str(st.get("clip", "")), str(st_name))
		if anim == null:
			continue

		# Pre-map track indices -> bone index for O(T) sampling per frame.
		var rot_tracks: Array = [] # [track_idx, bone_idx]
		var pos_tracks: Array = [] # [track_idx, bone_idx]
		var scl_tracks: Array = [] # [track_idx, bone_idx]
		for ti in anim.get_track_count():
			var sub := String(anim.track_get_path(ti).get_concatenated_subnames())
			if not name_to_idx.has(sub):
				continue
			var bi := int(name_to_idx[sub])
			match anim.track_get_type(ti):
				Animation.TYPE_ROTATION_3D: rot_tracks.append([ti, bi])
				Animation.TYPE_POSITION_3D: pos_tracks.append([ti, bi])
				Animation.TYPE_SCALE_3D:    scl_tracks.append([ti, bi])

		var frame_span := maxi(ef - sf, 1)
		for f in range(sf, ef + 1):
			if f < 0 or f >= total_rows:
				continue
			var u := float(f - sf) / float(frame_span)
			var t := u * anim.length
			for b in bone_n:
				pose_local[b] = rest_local[b]
			for entry in rot_tracks:
				var q := anim.rotation_track_interpolate(int(entry[0]), t)
				var bi := int(entry[1])
				pose_local[bi].basis = Basis(q)
			for entry in pos_tracks:
				var p := anim.position_track_interpolate(int(entry[0]), t)
				var bi := int(entry[1])
				pose_local[bi].origin = p
			for entry in scl_tracks:
				var sc := anim.scale_track_interpolate(int(entry[0]), t)
				var bi := int(entry[1])
				pose_local[bi].basis = pose_local[bi].basis.scaled(sc)

			for b in bone_n:
				var p_idx := parents[b]
				if p_idx >= 0 and p_idx < b:
					pose_global[b] = pose_global[p_idx] * pose_local[b]
				else:
					pose_global[b] = pose_local[b]
				var m: Transform3D = pose_global[b] * inv_rest[b]
				var bs := m.basis
				var org := m.origin
				var px := b * TEXELS_PER_BONE
				img.set_pixel(px + 0, f, Color(bs.x.x, bs.y.x, bs.z.x, org.x))
				img.set_pixel(px + 1, f, Color(bs.x.y, bs.y.y, bs.z.y, org.y))
				img.set_pixel(px + 2, f, Color(bs.x.z, bs.y.z, bs.z.z, org.z))
	return img


static func bake_to_file(skel: Skeleton3D, anim_lib: AnimationLibrary,
		out_path: String = DEFAULT_BAKED_PATH) -> int:
	var img := bake_image(skel, anim_lib)
	var tex := ImageTexture.create_from_image(img)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(out_path.get_base_dir()))
	return ResourceSaver.save(tex, out_path)


static func _find_animation(lib: AnimationLibrary, clip: String, state_name: String) -> Animation:
	if lib == null:
		return null
	var candidates := [
		clip,
		clip.replace("/", "_"),
		state_name,
		clip.get_file(),
	]
	for c in candidates:
		if not c.is_empty() and lib.has_animation(StringName(c)):
			return lib.get_animation(StringName(c))
	return null
