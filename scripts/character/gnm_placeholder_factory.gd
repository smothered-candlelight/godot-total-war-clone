class_name GNMPlaceholderFactory
extends RefCounted

# ---------------------------------------------------------------------------
# Canonical 64-Joint GNM v4 Skeleton, Animations & Modular Outfit Factory.
#
# Joint rest positions & handedness match Google GNM v4 (`v4_0/gnm_body.npz`)
# EXACTLY:
#   +X = Character LEFT   |  -X = Character RIGHT
#   +Y = UP (feet ~0.0 m) |  +Z = FORWARD
#   Rest pose = GNM v4 A-pose
#
# Because every real GNM v4 `.glb` mesh, modular outfit mesh, AnimationLibrary
# clip, SkeletonModifier3D target, and RGBA16F GPU Bone-Matrix Texture shares
# this exact rest hierarchy, zero bind-pose drift or limb flying can occur.
# ---------------------------------------------------------------------------

const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")

const BONE_COUNT := 64
const QUATERNIUS_ANIMS_PATH := "res://assets/animations/quaternius_gnm_anims.json"

# Exact 64-joint GNM-aligned hierarchy: [name, parent_name, rest_local_pos]
# Derived directly from `gnm_body.npz -> template_joint_positions` (Y-up, +X=Left, +Z=Fwd).
# Includes all 24 `*_twist_1..3` deformation helper bones.
const SKELETON_SPEC: Array = [
	# Trunk & head (9)
	["root",               "",             Vector3(0.0, 0.0, 0.0)],
	["pelvis",             "root",         Vector3(0.0, 0.89733, 0.01258)],
	["spine_01",           "pelvis",       Vector3(0.0, 0.09722, 0.01072)],
	["spine_02",           "spine_01",     Vector3(0.0, 0.11102, -0.01351)],
	["spine_03",           "spine_02",     Vector3(0.0, 0.09525, 0.00034)],
	["neck_01",            "spine_03",     Vector3(0.0, 0.19625, -0.01538)],
	["head",               "neck_01",      Vector3(-0.00003, 0.13547, 0.03517)],
	["eye_l",              "head",         Vector3(0.03111, 0.07186, 0.08260)],
	["eye_r",              "head",         Vector3(-0.03060, 0.07181, 0.08269)],

	# Left arm (+X) + 6 twist helpers (11)
	["clavicle_l",         "spine_03",     Vector3(0.01472, 0.17621, -0.00489)],
	["upperarm_l",         "clavicle_l",   Vector3(0.16082, -0.00589, -0.01816)],
	["upperarm_l_twist_1", "upperarm_l",   Vector3(0.04514, -0.04610, -0.00344)],
	["upperarm_l_twist_2", "upperarm_l",   Vector3(0.09029, -0.09221, -0.00688)],
	["upperarm_l_twist_3", "upperarm_l",   Vector3(0.13543, -0.13831, -0.01032)],
	["lowerarm_l",         "upperarm_l",   Vector3(0.18057, -0.18441, -0.01376)],
	["lowerarm_l_twist_1", "lowerarm_l",   Vector3(0.04390, -0.04228, 0.01531)],
	["lowerarm_l_twist_2", "lowerarm_l",   Vector3(0.08781, -0.08456, 0.03061)],
	["lowerarm_l_twist_3", "lowerarm_l",   Vector3(0.13171, -0.12684, 0.04592)],
	["hand_l",             "lowerarm_l",   Vector3(0.17561, -0.16912, 0.06122)],
	["weapon_l",           "hand_l",       Vector3(0.03, -0.03, 0.04)],

	# Right arm (-X) + 6 twist helpers (11)
	["clavicle_r",         "spine_03",     Vector3(-0.01464, 0.17522, -0.00486)],
	["upperarm_r",         "clavicle_r",   Vector3(-0.16139, -0.00591, -0.01823)],
	["upperarm_r_twist_1", "upperarm_r",   Vector3(-0.04512, -0.04608, -0.00344)],
	["upperarm_r_twist_2", "upperarm_r",   Vector3(-0.09025, -0.09217, -0.00688)],
	["upperarm_r_twist_3", "upperarm_r",   Vector3(-0.13537, -0.13825, -0.01031)],
	["lowerarm_r",         "upperarm_r",   Vector3(-0.18049, -0.18433, -0.01375)],
	["lowerarm_r_twist_1", "lowerarm_r",   Vector3(-0.04436, -0.04271, 0.01546)],
	["lowerarm_r_twist_2", "lowerarm_r",   Vector3(-0.08871, -0.08543, 0.03092)],
	["lowerarm_r_twist_3", "lowerarm_r",   Vector3(-0.13307, -0.12814, 0.04638)],
	["hand_r",             "lowerarm_r",   Vector3(-0.17742, -0.17085, 0.06184)],
	["weapon_r",           "hand_r",       Vector3(-0.03, -0.03, 0.04)],

	# Left leg (+X) + 6 twist helpers (11)
	["thigh_l",            "pelvis",       Vector3(0.09616, -0.02468, 0.01062)],
	["thigh_l_twist_1",    "thigh_l",      Vector3(0.00982, -0.10170, -0.00784)],
	["thigh_l_twist_2",    "thigh_l",      Vector3(0.01965, -0.20341, -0.01568)],
	["thigh_l_twist_3",    "thigh_l",      Vector3(0.02947, -0.30511, -0.02352)],
	["calf_l",             "thigh_l",      Vector3(0.03929, -0.40681, -0.03136)],
	["calf_l_twist_1",     "calf_l",       Vector3(0.00911, -0.09651, -0.01012)],
	["calf_l_twist_2",     "calf_l",       Vector3(0.01822, -0.19301, -0.02025)],
	["calf_l_twist_3",     "calf_l",       Vector3(0.02733, -0.28952, -0.03037)],
	["foot_l",             "calf_l",       Vector3(0.03644, -0.38602, -0.04049)],
	["toe_l",              "foot_l",       Vector3(0.01706, -0.06362, 0.13259)],
	["knee_ik_l",          "root",         Vector3(0.14, 0.48, 0.35)],

	# Right leg (-X) + 6 twist helpers (11)
	["thigh_r",            "pelvis",       Vector3(-0.09678, -0.02484, 0.01069)],
	["thigh_r_twist_1",    "thigh_r",      Vector3(-0.00986, -0.10202, -0.00787)],
	["thigh_r_twist_2",    "thigh_r",      Vector3(-0.01971, -0.20403, -0.01573)],
	["thigh_r_twist_3",    "thigh_r",      Vector3(-0.02957, -0.30605, -0.02360)],
	["calf_r",             "thigh_r",      Vector3(-0.03942, -0.40806, -0.03146)],
	["calf_r_twist_1",     "calf_r",       Vector3(-0.00911, -0.09652, -0.01012)],
	["calf_r_twist_2",     "calf_r",       Vector3(-0.01822, -0.19303, -0.02025)],
	["calf_r_twist_3",     "calf_r",       Vector3(-0.02732, -0.28955, -0.03037)],
	["foot_r",             "calf_r",       Vector3(-0.03643, -0.38606, -0.04049)],
	["toe_r",              "foot_r",       Vector3(-0.01722, -0.06420, 0.13380)],
	["knee_ik_r",          "root",         Vector3(-0.14, 0.48, 0.35)],

	# Secondary spring chains (11): capes, plumes, beards, hair
	["cape_01",            "spine_03",     Vector3(0.0, 0.14, -0.14)],
	["cape_02",            "cape_01",      Vector3(0.0, -0.28, -0.04)],
	["cape_03",            "cape_02",      Vector3(0.0, -0.28, -0.03)],
	["cape_04",            "cape_03",      Vector3(0.0, -0.28, -0.02)],
	["plume_01",           "head",         Vector3(0.0, 0.20, -0.02)],
	["plume_02",           "plume_01",     Vector3(0.0, 0.12, -0.08)],
	["plume_03",           "plume_02",     Vector3(0.0, 0.08, -0.12)],
	["beard_01",           "head",         Vector3(0.0, -0.03, 0.11)],
	["beard_02",           "beard_01",     Vector3(0.0, -0.18, 0.02)],
	["hair_01",            "head",         Vector3(0.0, 0.14, -0.06)],
	["hair_02",            "hair_01",      Vector3(0.0, -0.14, -0.06)],
]

static var _bone_idx_cache := {}
static var _canonical_rests_cache: Array[Transform3D] = []
static var _anim_lib_cache: AnimationLibrary = null
static var _lod2_body_cache: ArrayMesh = null
static var _lod3_cache := {} # weapon_class -> ArrayMesh


static func get_canonical_rest_transforms() -> Array[Transform3D]:
	if _canonical_rests_cache.is_empty():
		for entry in SKELETON_SPEC:
			_canonical_rests_cache.append(Transform3D(Basis.IDENTITY, entry[2] as Vector3))
	return _canonical_rests_cache


static func bone_index(bone_name: String) -> int:
	if _bone_idx_cache.is_empty():
		for i in SKELETON_SPEC.size():
			_bone_idx_cache[str(SKELETON_SPEC[i][0])] = i
	return int(_bone_idx_cache.get(bone_name, 0))


static func create_skeleton() -> Skeleton3D:
	var skel := Skeleton3D.new()
	skel.name = "GNMSkeleton"
	for i in SKELETON_SPEC.size():
		var spec: Array = SKELETON_SPEC[i]
		skel.add_bone(str(spec[0]))
	for i in SKELETON_SPEC.size():
		var spec: Array = SKELETON_SPEC[i]
		var pname := str(spec[1])
		if not pname.is_empty():
			var pidx := bone_index(pname)
			skel.set_bone_parent(i, pidx)
		var rest := Transform3D(Basis.IDENTITY, spec[2] as Vector3)
		skel.set_bone_rest(i, rest)
		skel.set_bone_pose_position(i, spec[2] as Vector3)
		skel.set_bone_pose_rotation(i, Quaternion.IDENTITY)
		skel.set_bone_pose_scale(i, Vector3.ONE)
	skel.reset_bone_poses()
	return skel


# Build a shared AnimationLibrary matching every clip in `animations.json`.
# Automatically loads real retargeted Quaternius UAL1/UAL2 clips from
# `res://assets/animations/quaternius_gnm_anims.json` when present (shared
# identically by LOD 0 AnimationTree, LOD 1 AnimationPlayer, and LOD 2 GPU
# BoneTextureBaker!), with procedural clips as a clean fallback.
static func get_animation_library() -> AnimationLibrary:
	if _anim_lib_cache != null:
		return _anim_lib_cache
	AnimationRegistry.ensure_loaded()
	var lib := AnimationLibrary.new()
	var q_clips := _load_quaternius_clips()

	# First add all retargeted Quaternius clips (12 core + bonus variations)
	var built_by_key := {}
	for clip_key in q_clips.keys():
		var cdict: Dictionary = q_clips[clip_key]
		var anim := _build_retargeted_animation(cdict)
		if anim != null:
			built_by_key[str(clip_key)] = anim
			if not lib.has_animation(StringName(str(clip_key))):
				lib.add_animation(StringName(str(clip_key)), anim)

	# Ensure every state in `data/animations.json` is bound under both its
	# `clip` alias and `state_name` (preferring retargeted Quaternius clips).
	for st_name in AnimationRegistry.STATES.keys():
		var st: Dictionary = AnimationRegistry.STATES[st_name]
		var clip := str(st.get("clip", st_name))
		var anim_name := clip.replace("/", "_")
		var anim: Animation = built_by_key.get(str(st_name), null) as Animation
		if anim == null:
			var n_frames := maxi(int(st["end_frame"]) - int(st["start_frame"]) + 1, 2)
			var fps := maxf(float(st.get("fps", 24.0)), 1.0)
			var length := float(n_frames) / fps
			var loop := bool(st.get("loop", false))
			anim = _build_clip_animation(str(st_name), length, loop)
		else:
			# Respect loop flag from animations.json
			anim.loop_mode = Animation.LOOP_LINEAR if bool(st.get("loop", anim.loop_mode == Animation.LOOP_LINEAR)) else Animation.LOOP_NONE
		if not lib.has_animation(StringName(anim_name)):
			lib.add_animation(StringName(anim_name), anim)
		if anim_name != str(st_name) and not lib.has_animation(StringName(str(st_name))):
			lib.add_animation(StringName(str(st_name)), anim)

	# Static reference inspection poses for the Character Creator (GNM A-Pose & T-Pose)
	if not lib.has_animation(&"a_pose"):
		lib.add_animation(&"a_pose", _build_reference_pose_animation(false))
	if not lib.has_animation(&"t_pose"):
		lib.add_animation(&"t_pose", _build_reference_pose_animation(true))

	_anim_lib_cache = lib
	return lib


# Build a clean static reference pose clip for Character Creator inspection:
#   * `is_t_pose == false`: GNM v4 neutral A-Pose (all bone rotations Identity)
#   * `is_t_pose == true`:  Standard T-Pose (arms horizontal ±45.6 deg, straight vertical legs)
static func _build_reference_pose_animation(is_t_pose: bool) -> Animation:
	var anim := Animation.new()
	anim.length = 0.5
	anim.loop_mode = Animation.LOOP_LINEAR
	var pose_eulers := {}
	if is_t_pose:
		pose_eulers = {
			"upperarm_l": Vector3(0.0, 0.0, 0.796),  # raise +X/-Y left arm to horizontal +X
			"lowerarm_l": Vector3(0.0, 0.0, 0.0),
			"upperarm_r": Vector3(0.0, 0.0, -0.796), # raise -X/-Y right arm to horizontal -X
			"lowerarm_r": Vector3(0.0, 0.0, 0.0),
			"thigh_l":    Vector3(0.0, 0.0, -0.095), # straighten A-stance legs vertically
			"thigh_r":    Vector3(0.0, 0.0, 0.095),
		}
	var bones := ["pelvis", "spine_01", "spine_02", "spine_03", "neck_01", "head",
			"clavicle_l", "upperarm_l", "lowerarm_l", "hand_l",
			"clavicle_r", "upperarm_r", "lowerarm_r", "hand_r",
			"thigh_l", "calf_l", "foot_l", "toe_l",
			"thigh_r", "calf_r", "foot_r", "toe_r", "cape_01"]
	for bn in bones:
		var t_rot := anim.add_track(Animation.TYPE_ROTATION_3D)
		anim.track_set_path(t_rot, NodePath("GNMSkeleton:" + bn))
		var q := Quaternion.from_euler(pose_eulers.get(bn, Vector3.ZERO) as Vector3)
		anim.rotation_track_insert_key(t_rot, 0.0, q)
		anim.rotation_track_insert_key(t_rot, 0.5, q)
	var t_pos := anim.add_track(Animation.TYPE_POSITION_3D)
	anim.track_set_path(t_pos, NodePath("GNMSkeleton:pelvis"))
	var rest_p: Vector3 = SKELETON_SPEC[bone_index("pelvis")][2]
	anim.position_track_insert_key(t_pos, 0.0, rest_p)
	anim.position_track_insert_key(t_pos, 0.5, rest_p)
	return anim


static func _load_quaternius_clips() -> Dictionary:
	if not FileAccess.file_exists(QUATERNIUS_ANIMS_PATH):
		return {}
	var f := FileAccess.open(QUATERNIUS_ANIMS_PATH, FileAccess.READ)
	if f == null:
		return {}
	var parsed = JSON.parse_string(f.get_as_text())
	f.close()
	if parsed is Dictionary and (parsed as Dictionary).get("clips") is Dictionary:
		return (parsed as Dictionary)["clips"] as Dictionary
	return {}


static func _build_retargeted_animation(cdict: Dictionary) -> Animation:
	var rots = cdict.get("rotations", null)
	if not (rots is Dictionary) or (rots as Dictionary).is_empty():
		return null
	var length := maxf(float(cdict.get("length", 1.0)), 0.20)
	var loop := bool(cdict.get("loop", false))
	var samples := maxi(int(cdict.get("samples", 2)), 2)

	var anim := Animation.new()
	anim.length = length
	anim.loop_mode = Animation.LOOP_LINEAR if loop else Animation.LOOP_NONE

	for bname in (rots as Dictionary).keys():
		var arr = (rots as Dictionary)[bname]
		if not (arr is Array) or (arr as Array).is_empty():
			continue
		var bn_str := str(bname)
		var t_rot := anim.add_track(Animation.TYPE_ROTATION_3D)
		anim.track_set_path(t_rot, NodePath("GNMSkeleton:" + bn_str))
		var n := (arr as Array).size()
		for si in n:
			var tm := (float(si) / float(maxi(n - 1, 1))) * length
			var qv: Array = (arr as Array)[si]
			var q := Quaternion(float(qv[0]), float(qv[1]), float(qv[2]), float(qv[3])).normalized()
			anim.rotation_track_insert_key(t_rot, tm, q)

	var ppos = cdict.get("pelvis_pos", null)
	if ppos is Array and not (ppos as Array).is_empty():
		var t_pos := anim.add_track(Animation.TYPE_POSITION_3D)
		anim.track_set_path(t_pos, NodePath("GNMSkeleton:pelvis"))
		var pn := (ppos as Array).size()
		for si in pn:
			var tm := (float(si) / float(maxi(pn - 1, 1))) * length
			var pv: Array = (ppos as Array)[si]
			anim.position_track_insert_key(t_pos, tm, Vector3(float(pv[0]), float(pv[1]), float(pv[2])))

	# Gentle procedural cape follow-through driven by clip loop/action
	var t_cape := anim.add_track(Animation.TYPE_ROTATION_3D)
	anim.track_set_path(t_cape, NodePath("GNMSkeleton:cape_01"))
	for si in samples:
		var u := float(si) / float(samples - 1)
		var pitch := 0.14 + sin(u * TAU) * 0.08
		anim.rotation_track_insert_key(t_cape, u * length, Quaternion.from_euler(Vector3(pitch, 0.0, 0.0)))

	return anim


static func _build_clip_animation(state_name: String, length: float, loop: bool) -> Animation:
	var anim := Animation.new()
	anim.length = maxf(length, 0.25)
	anim.loop_mode = Animation.LOOP_LINEAR if loop else Animation.LOOP_NONE
	var samples := 9
	var bones := ["pelvis", "spine_02", "head", "clavicle_l", "upperarm_l", "lowerarm_l",
			"clavicle_r", "upperarm_r", "lowerarm_r", "thigh_l", "calf_l", "thigh_r", "calf_r", "cape_01"]

	for bname in bones:
		var t_rot := anim.add_track(Animation.TYPE_ROTATION_3D)
		anim.track_set_path(t_rot, NodePath("GNMSkeleton:" + bname))
		var t_pos := -1
		if bname == "pelvis":
			t_pos = anim.add_track(Animation.TYPE_POSITION_3D)
			anim.track_set_path(t_pos, NodePath("GNMSkeleton:pelvis"))
		var rest_pos: Vector3 = SKELETON_SPEC[bone_index(bname)][2]
		for s in samples:
			var u := float(s) / float(samples - 1)
			var tm := u * anim.length
			var eul := _pose_euler_for(state_name, bname, u)
			var q := Quaternion.from_euler(eul)
			anim.rotation_track_insert_key(t_rot, tm, q)
			if t_pos >= 0:
				var bob := _pelvis_offset_for(state_name, u)
				anim.position_track_insert_key(t_pos, tm, rest_pos + bob)
	return anim


static func _pelvis_offset_for(state_name: String, u: float) -> Vector3:
	match state_name:
		"walk":
			return Vector3(0.0, absf(sin(u * TAU)) * 0.035, 0.0)
		"run", "rout_flee":
			return Vector3(0.0, absf(sin(u * TAU)) * 0.065 - 0.02, 0.02)
		"dodge":
			return Vector3(sin(u * PI) * 0.22, -sin(u * PI) * 0.10, 0.0)
		"heavy_attack":
			return Vector3(0.0, -sin(u * PI) * 0.05, sin(u * PI) * 0.08)
		"death":
			return Vector3(0.0, -0.74 * clampf(u * 1.25, 0.0, 1.0), -0.22 * u)
		_:
			return Vector3(0.0, sin(u * TAU) * 0.010, 0.0)


# Anatomically bounded rotations calibrated specifically for GNM v4 A-pose
# (+X = Left, -X = Right, +Y = Up, +Z = Forward):
#   * Negative rot_z lowers LEFT arm (+X,-Y) naturally toward torso;
#     Positive rot_z lowers RIGHT arm (-X,-Y) naturally toward torso.
#   * Negative rot_x raises downward arms/legs FORWARD (+Z);
#     Positive rot_x swings arms/legs BACKWARD (-Z) and bends knees backward.
static func _pose_euler_for(state_name: String, bname: String, u: float) -> Vector3:
	var s1 := sin(u * TAU)
	var c1 := cos(u * TAU)
	var swing := sin(u * PI)
	# Base relaxation from GNM A-pose (~45 deg out) down into natural combat stance
	var relax_l := -0.46
	var relax_r := 0.46
	match state_name:
		"walk":
			match bname:
				"spine_02":   return Vector3(0.05, s1 * 0.07, 0.0)
				"thigh_l":    return Vector3(-s1 * 0.40, 0.0, -0.05)
				"thigh_r":    return Vector3(s1 * 0.40, 0.0, 0.05)
				"calf_l":     return Vector3(maxf(s1, 0.0) * 0.48, 0.0, 0.0)
				"calf_r":     return Vector3(maxf(-s1, 0.0) * 0.48, 0.0, 0.0)
				"upperarm_l": return Vector3(s1 * 0.30 - 0.15, 0.0, relax_l)
				"upperarm_r": return Vector3(-s1 * 0.30 - 0.15, 0.0, relax_r)
				"lowerarm_l": return Vector3(-0.35, 0.0, 0.0)
				"lowerarm_r": return Vector3(-0.35, 0.0, 0.0)
				"cape_01":    return Vector3(0.16 + absf(s1) * 0.10, 0.0, 0.0)
		"run", "rout_flee":
			match bname:
				"spine_02":   return Vector3(0.18, s1 * 0.12, 0.0)
				"thigh_l":    return Vector3(-s1 * 0.68, 0.0, -0.05)
				"thigh_r":    return Vector3(s1 * 0.68, 0.0, 0.05)
				"calf_l":     return Vector3(maxf(s1, 0.0) * 0.85, 0.0, 0.0)
				"calf_r":     return Vector3(maxf(-s1, 0.0) * 0.85, 0.0, 0.0)
				"upperarm_l": return Vector3(s1 * 0.55 - 0.25, 0.0, relax_l)
				"upperarm_r": return Vector3(-s1 * 0.55 - 0.25, 0.0, relax_r)
				"lowerarm_l": return Vector3(-0.65, 0.0, 0.0)
				"lowerarm_r": return Vector3(-0.65, 0.0, 0.0)
				"cape_01":    return Vector3(0.38 + absf(c1) * 0.15, 0.0, 0.0)
		"light_attack":
			var slash := sin(clampf((u - 0.12) / 0.58, 0.0, 1.0) * PI)
			match bname:
				"spine_02":   return Vector3(0.08 * slash, 0.28 * slash, 0.0)
				"clavicle_r": return Vector3(-0.18 * slash, 0.12 * slash, 0.08 * slash)
				"upperarm_r": return Vector3(-0.28 - 0.65 * slash, 0.24 * slash, relax_r - 0.16 * slash)
				"lowerarm_r": return Vector3(-0.55 + 0.30 * slash, 0.0, 0.0)
				"clavicle_l": return Vector3(-0.10, -0.08, -0.06)
				"upperarm_l": return Vector3(-0.38, -0.20, relax_l)
				"lowerarm_l": return Vector3(-0.55, 0.0, 0.0)
				"thigh_l":    return Vector3(-0.18 * slash, 0.0, -0.05)
				"thigh_r":    return Vector3(0.14 * slash, 0.0, 0.05)
		"heavy_attack":
			var wind := sin(clampf(u / 0.45, 0.0, 1.0) * PI * 0.5) * (1.0 - clampf((u - 0.40) / 0.25, 0.0, 1.0))
			var strike := sin(clampf((u - 0.35) / 0.45, 0.0, 1.0) * PI)
			match bname:
				"spine_02":   return Vector3(-0.14 * wind + 0.24 * strike, -0.30 * wind + 0.42 * strike, 0.0)
				"clavicle_r": return Vector3(-0.26 * wind - 0.16 * strike, -0.10 * wind + 0.14 * strike, -0.12 * wind + 0.08 * strike)
				"upperarm_r": return Vector3(-0.85 * wind - 0.45 * strike, -0.18 * wind + 0.30 * strike, relax_r - 0.18 * wind)
				"lowerarm_r": return Vector3(-0.60 * wind - 0.25 * strike, 0.0, 0.0)
				"clavicle_l": return Vector3(-0.10, -0.08, -0.06)
				"upperarm_l": return Vector3(-0.42, -0.18, relax_l)
				"lowerarm_l": return Vector3(-0.58, 0.0, 0.0)
				"thigh_l":    return Vector3(-0.22 * strike, 0.0, -0.05)
				"thigh_r":    return Vector3(0.18 * strike, 0.0, 0.05)
		"ranged_shot":
			var draw := sin(clampf(u / 0.7, 0.0, 1.0) * PI)
			match bname:
				"spine_02":   return Vector3(0.03, -0.36 * draw, 0.0)
				"clavicle_l": return Vector3(-0.22, -0.08, 0.05)
				"upperarm_l": return Vector3(-0.86, -0.12, relax_l + 0.18)
				"lowerarm_l": return Vector3(-0.20, 0.0, 0.0)
				"clavicle_r": return Vector3(-0.22, 0.12 * draw, -0.05)
				"upperarm_r": return Vector3(-0.82, 0.26 * draw, relax_r)
				"lowerarm_r": return Vector3(-0.90 * draw, 0.0, 0.0)
		"block":
			match bname:
				"spine_02":   return Vector3(0.10 * swing, -0.18 * swing, 0.0)
				"upperarm_l": return Vector3(-0.85 * swing, -0.42 * swing, relax_l)
				"lowerarm_l": return Vector3(-0.75 * swing, 0.0, 0.0)
				"upperarm_r": return Vector3(-0.35, 0.0, relax_r)
				"lowerarm_r": return Vector3(-0.45, 0.0, 0.0)
		"parry":
			match bname:
				"spine_02":   return Vector3(-0.06 * swing, 0.28 * swing, 0.0)
				"upperarm_r": return Vector3(-0.95 * swing, 0.35 * swing, relax_r - 0.15 * swing)
				"lowerarm_r": return Vector3(-0.55 * swing, 0.0, 0.0)
				"upperarm_l": return Vector3(-0.40, -0.20, relax_l)
		"dodge":
			match bname:
				"pelvis":     return Vector3(0.14 * swing, 0.0, -0.18 * swing)
				"thigh_l":    return Vector3(-0.32 * swing, 0.0, -0.05)
				"thigh_r":    return Vector3(-0.32 * swing, 0.0, 0.05)
				"upperarm_l": return Vector3(-0.35, 0.0, relax_l)
				"upperarm_r": return Vector3(-0.35, 0.0, relax_r)
		"staggered":
			match bname:
				"spine_02":   return Vector3(-0.30 * swing, 0.10 * s1, 0.0)
				"head":       return Vector3(-0.25 * swing, 0.0, 0.0)
				"upperarm_l": return Vector3(-0.25, 0.0, relax_l + 0.30 * swing)
				"upperarm_r": return Vector3(-0.25, 0.0, relax_r - 0.30 * swing)
		"death":
			var fall := clampf(u * 1.25, 0.0, 1.0)
			match bname:
				"pelvis":     return Vector3(-1.35 * fall, 0.0, 0.14 * fall)
				"upperarm_l": return Vector3(-0.20, 0.0, relax_l + 0.35 * fall)
				"upperarm_r": return Vector3(-0.20, 0.0, relax_r - 0.35 * fall)
		_: # idle combat ready stance
			match bname:
				"spine_02":   return Vector3(0.03 + s1 * 0.02, 0.0, 0.0)
				"upperarm_l": return Vector3(-0.22, -0.12, relax_l)
				"lowerarm_l": return Vector3(-0.42, 0.0, 0.0)
				"upperarm_r": return Vector3(-0.24, 0.12, relax_r)
				"lowerarm_r": return Vector3(-0.44, 0.0, 0.0)
				"thigh_l":    return Vector3(0.0, 0.0, -0.05)
				"thigh_r":    return Vector3(0.0, 0.0, 0.05)
				"cape_01":    return Vector3(0.08 + s1 * 0.03, 0.0, 0.0)
	return Vector3.ZERO


# ---------------------------------------------------------------------------
# Procedural Skinned Box Primitive Builder (Aligned to GNM +X=Left, -X=Right)
# ---------------------------------------------------------------------------

const BODY_PARTS: Array = [
	# Surface 0: Head & Neck (UDIM 1001)
	[0, "Head",       "head",       Vector3(0.0, 1.60, 0.03),   Vector3(0.20, 0.24, 0.22), ["head"]],
	[0, "Neck",       "neck_01",    Vector3(0.0, 1.44, 0.00),   Vector3(0.11, 0.12, 0.11), ["neck"]],
	# Surface 1: Upper & Lower Torso (UDIM 1002)
	[1, "UpperTorso", "spine_03",   Vector3(0.0, 1.26, 0.01),   Vector3(0.38, 0.28, 0.23), ["chest", "shoulders"]],
	[1, "LowerTorso", "spine_01",   Vector3(0.0, 1.03, 0.02),   Vector3(0.34, 0.20, 0.21), ["waist"]],
	[1, "Back",       "spine_02",   Vector3(0.0, 1.20, -0.10),  Vector3(0.32, 0.30, 0.06), ["chest"]],
	# Surface 2: Pelvis & Upper Legs (UDIM 1003)
	[2, "Pelvis",     "pelvis",     Vector3(0.0, 0.89, 0.01),   Vector3(0.35, 0.16, 0.22), ["hips"]],
	[2, "Thighs",     "thigh_l",    Vector3(0.12, 0.67, 0.01),  Vector3(0.15, 0.38, 0.16), ["legs"]],
	[2, "Thighs",     "thigh_r",    Vector3(-0.12, 0.67, 0.01), Vector3(0.15, 0.38, 0.16), ["legs"]],
	# Surface 3: Arms (+X = Left, -X = Right, A-pose aligned)
	[3, "UpperArms",  "upperarm_l", Vector3(0.26, 1.28, -0.02), Vector3(0.18, 0.18, 0.12), ["arms"]],
	[3, "UpperArms",  "upperarm_r", Vector3(-0.26, 1.28, -0.02),Vector3(0.18, 0.18, 0.12), ["arms"]],
	[3, "Forearms",   "lowerarm_l", Vector3(0.44, 1.10, 0.00),  Vector3(0.16, 0.16, 0.10), ["arms"]],
	[3, "Forearms",   "lowerarm_r", Vector3(-0.44, 1.10, 0.00), Vector3(0.16, 0.16, 0.10), ["arms"]],
	# Surface 4: Hands (UDIM 1005)
	[4, "Hands",      "hand_l",     Vector3(0.55, 0.99, 0.04),  Vector3(0.09, 0.10, 0.09), ["arms"]],
	[4, "Hands",      "hand_r",     Vector3(-0.55, 0.99, 0.04), Vector3(0.09, 0.10, 0.09), ["arms"]],
	# Surface 5: Lower Legs & Feet (UDIM 1006)
	[5, "Calves",     "calf_l",     Vector3(0.15, 0.28, -0.02), Vector3(0.13, 0.38, 0.14), ["legs"]],
	[5, "Calves",     "calf_r",     Vector3(-0.15, 0.28, -0.02),Vector3(0.13, 0.38, 0.14), ["legs"]],
	[5, "Feet",       "foot_l",     Vector3(0.18, 0.05, 0.01),  Vector3(0.11, 0.09, 0.22), ["legs"]],
	[5, "Feet",       "foot_r",     Vector3(-0.18, 0.05, 0.01), Vector3(0.11, 0.09, 0.22), ["legs"]],
]


static func get_lod2_body_mesh() -> ArrayMesh:
	if _lod2_body_cache != null:
		return _lod2_body_cache
	var parts: Array = []
	for p in BODY_PARTS:
		parts.append({"bone": str(p[2]), "center": p[3], "size": p[4]})
	_lod2_body_cache = _build_skinned_array_mesh(parts, 2, 1)
	return _lod2_body_cache


static func build_outfit_mesh(outfit_id: String, def: Dictionary, lod_tier: int) -> ArrayMesh:
	var slot := str(def.get("slot", "torso"))
	var att_bone := str(def.get("attachment_bone", ""))
	var is_rigid := (not att_bone.is_empty()) and lod_tier < 2
	var parts := _outfit_box_parts(outfit_id, slot, att_bone, is_rigid)
	var subdiv := 2 if lod_tier == 0 else 1
	return _build_skinned_array_mesh(parts, lod_tier, subdiv, is_rigid)


static func _outfit_box_parts(outfit_id: String, slot: String, att_bone: String, is_rigid: bool) -> Array:
	var b := att_bone if not att_bone.is_empty() else "spine_02"
	var offset := Vector3.ZERO
	if not is_rigid and not att_bone.is_empty():
		offset = _bone_global_rest_pos(att_bone)

	match slot:
		"hair":
			var p := Vector3(0.0, 0.14, -0.01) + offset
			if outfit_id.contains("officer"):
				return [
					{"bone": "head", "center": p, "size": Vector3(0.22, 0.10, 0.23)},
					{"bone": "head", "center": p + Vector3(0.0, 0.10, -0.02), "size": Vector3(0.08, 0.12, 0.08)},
				]
			return [{"bone": "head", "center": p, "size": Vector3(0.22, 0.10, 0.23)}]
		"beard":
			if outfit_id.contains("guan_yu"):
				return [
					{"bone": "beard_01", "center": Vector3(0.0, 1.46, 0.13), "size": Vector3(0.13, 0.20, 0.06)},
					{"bone": "beard_02", "center": Vector3(0.0, 1.25, 0.14), "size": Vector3(0.10, 0.24, 0.05)},
				]
			return [{"bone": "head", "center": Vector3(0.0, -0.03, 0.11) + offset, "size": Vector3(0.12, 0.11, 0.06)}]
		"helmet":
			var hp := Vector3(0.0, 0.14, 0.0) + offset
			if outfit_id.contains("plumed"):
				return [
					{"bone": "head", "center": hp, "size": Vector3(0.24, 0.17, 0.25)},
					{"bone": "plume_01", "center": hp + Vector3(0.0, 0.17, -0.04), "size": Vector3(0.05, 0.20, 0.16)},
				]
			if outfit_id.contains("conical"):
				return [
					{"bone": "head", "center": hp, "size": Vector3(0.30, 0.09, 0.30)},
					{"bone": "head", "center": hp + Vector3(0.0, 0.08, 0.0), "size": Vector3(0.17, 0.09, 0.17)},
				]
			if outfit_id.contains("crown") or outfit_id.contains("hat"):
				return [{"bone": "head", "center": hp + Vector3(0.0, 0.06, 0.0), "size": Vector3(0.22, 0.17, 0.23)}]
			return [{"bone": "head", "center": hp, "size": Vector3(0.24, 0.16, 0.25)}]
		"torso":
			var bulk := 1.16 if (outfit_id.contains("heavy") or outfit_id.contains("lamellar") or outfit_id.contains("guan_yu")) else 1.07
			var out := [
				{"bone": "spine_03", "center": Vector3(0.0, 1.26, 0.01), "size": Vector3(0.41 * bulk, 0.32, 0.26 * bulk)},
				{"bone": "spine_01", "center": Vector3(0.0, 1.02, 0.02), "size": Vector3(0.38 * bulk, 0.24, 0.24 * bulk)},
				{"bone": "upperarm_l", "center": Vector3(0.24, 1.31, -0.01), "size": Vector3(0.18 * bulk, 0.18, 0.16 * bulk)},
				{"bone": "upperarm_r", "center": Vector3(-0.24, 1.31, -0.01), "size": Vector3(0.18 * bulk, 0.18, 0.16 * bulk)},
			]
			if outfit_id.contains("robe"):
				out.append({"bone": "pelvis", "center": Vector3(0.0, 0.78, 0.01), "size": Vector3(0.42, 0.34, 0.29)})
			return out
		"legs":
			var lw := 1.14 if outfit_id.contains("heavy") else 1.06
			return [
				{"bone": "pelvis",  "center": Vector3(0.0, 0.88, 0.01),   "size": Vector3(0.38 * lw, 0.17, 0.25 * lw)},
				{"bone": "thigh_l", "center": Vector3(0.12, 0.67, 0.01),  "size": Vector3(0.17 * lw, 0.39, 0.18 * lw)},
				{"bone": "thigh_r", "center": Vector3(-0.12, 0.67, 0.01), "size": Vector3(0.17 * lw, 0.39, 0.18 * lw)},
				{"bone": "calf_l",  "center": Vector3(0.15, 0.28, -0.02), "size": Vector3(0.15 * lw, 0.39, 0.16 * lw)},
				{"bone": "calf_r",  "center": Vector3(-0.15, 0.28, -0.02),"size": Vector3(0.15 * lw, 0.39, 0.16 * lw)},
			]
		"cloak":
			var long_c := outfit_id.contains("general") or outfit_id.contains("imperial") or outfit_id.contains("sage")
			var out_c := [
				{"bone": "cape_01", "center": Vector3(0.0, 1.26, -0.17), "size": Vector3(0.48, 0.32, 0.05)},
				{"bone": "cape_02", "center": Vector3(0.0, 0.94, -0.20), "size": Vector3(0.52, 0.36, 0.05)},
			]
			if long_c:
				out_c.append({"bone": "cape_03", "center": Vector3(0.0, 0.58, -0.22), "size": Vector3(0.56, 0.40, 0.05)})
			return out_c
		"main_weapon":
			if outfit_id.contains("guandao"):
				return [
					{"bone": b, "center": Vector3(0.0, 0.45, 0.12) + offset, "size": Vector3(0.05, 2.20, 0.05)},
					{"bone": b, "center": Vector3(0.0, 1.56, 0.20) + offset, "size": Vector3(0.04, 0.55, 0.22)},
				]
			if outfit_id.contains("pike") or outfit_id.contains("lance"):
				return [
					{"bone": b, "center": Vector3(0.0, 0.85, 0.12) + offset, "size": Vector3(0.045, 3.0, 0.045)},
					{"bone": b, "center": Vector3(0.0, 2.40, 0.12) + offset, "size": Vector3(0.08, 0.34, 0.08)},
				]
			if outfit_id.contains("spear") or outfit_id.contains("javelin"):
				return [
					{"bone": b, "center": Vector3(0.0, 0.50, 0.12) + offset, "size": Vector3(0.045, 2.0, 0.045)},
					{"bone": b, "center": Vector3(0.0, 1.55, 0.12) + offset, "size": Vector3(0.08, 0.28, 0.08)},
				]
			if outfit_id.contains("bow"):
				return [
					{"bone": b, "center": Vector3(0.0, 0.06, 0.16) + offset, "size": Vector3(0.05, 1.20, 0.14)},
				]
			if outfit_id.contains("axe"):
				return [
					{"bone": b, "center": Vector3(0.0, 0.28, 0.12) + offset, "size": Vector3(0.05, 1.10, 0.05)},
					{"bone": b, "center": Vector3(0.0, 0.76, 0.24) + offset, "size": Vector3(0.06, 0.30, 0.30)},
				]
			if outfit_id.contains("fan"):
				return [{"bone": b, "center": Vector3(0.0, 0.12, 0.20) + offset, "size": Vector3(0.04, 0.32, 0.28)}]
			return [
				{"bone": b, "center": Vector3(0.0, 0.38, 0.12) + offset, "size": Vector3(0.05, 1.00, 0.08)},
				{"bone": b, "center": Vector3(0.0, -0.04, 0.12) + offset, "size": Vector3(0.18, 0.06, 0.08)},
			]
		"offhand_shield":
			if outfit_id.contains("quiver"):
				return [{"bone": "spine_02", "center": Vector3(-0.10, 0.02, -0.17) + offset, "size": Vector3(0.14, 0.44, 0.14)}]
			var sh_h := 0.88 if outfit_id.contains("heavy") else (0.72 if outfit_id.contains("kite") else 0.46)
			return [{"bone": b, "center": Vector3(0.08, 0.04, 0.12) + offset, "size": Vector3(0.07, sh_h, 0.46)}]
	return [{"bone": b, "center": Vector3(0.0, 1.2, 0.0), "size": Vector3(0.3, 0.3, 0.3)}]


static func _bone_global_rest_pos(bone_name: String) -> Vector3:
	var idx := bone_index(bone_name)
	var pos := Vector3.ZERO
	var guard := 0
	while idx >= 0 and guard < 64:
		guard += 1
		var spec: Array = SKELETON_SPEC[idx]
		pos += spec[2] as Vector3
		var pname := str(spec[1])
		if pname.is_empty():
			break
		idx = bone_index(pname)
	return pos


static func get_lod3_silhouette(weapon_class: String) -> ArrayMesh:
	var wc := weapon_class.strip_edges().to_lower()
	if wc.is_empty():
		wc = "sword"
	if _lod3_cache.has(wc):
		return _lod3_cache[wc] as ArrayMesh
	var parts: Array = [
		{"bone": "root", "center": Vector3(0.0, 1.60, 0.02), "size": Vector3(0.22, 0.24, 0.22)},
		{"bone": "root", "center": Vector3(0.0, 1.14, 0.01), "size": Vector3(0.44, 0.60, 0.26)},
		{"bone": "root", "center": Vector3(0.0, 0.44, 0.00), "size": Vector3(0.34, 0.84, 0.22)},
	]
	match wc:
		"pike":
			parts.append({"bone": "root", "center": Vector3(-0.34, 1.85, 0.14), "size": Vector3(0.06, 3.1, 0.06)})
		"spear", "polearm":
			parts.append({"bone": "root", "center": Vector3(-0.34, 1.50, 0.14), "size": Vector3(0.07, 2.3, 0.12)})
		"bow":
			parts.append({"bone": "root", "center": Vector3(0.34, 1.25, 0.18), "size": Vector3(0.07, 1.2, 0.16)})
		"javelin":
			parts.append({"bone": "root", "center": Vector3(-0.32, 1.38, 0.12), "size": Vector3(0.06, 1.85, 0.06)})
		"axe":
			parts.append({"bone": "root", "center": Vector3(-0.36, 1.32, 0.18), "size": Vector3(0.09, 1.1, 0.28)})
		"cavalry":
			parts.append({"bone": "root", "center": Vector3(0.0, 0.72, 0.0), "size": Vector3(0.75, 0.85, 1.85)})
			parts.append({"bone": "root", "center": Vector3(-0.44, 1.90, 0.20), "size": Vector3(0.07, 2.7, 0.07)})
		_:
			parts.append({"bone": "root", "center": Vector3(-0.35, 1.18, 0.18), "size": Vector3(0.06, 1.0, 0.10)})
			parts.append({"bone": "root", "center": Vector3(0.36, 1.12, 0.16), "size": Vector3(0.08, 0.72, 0.44)})
	var mesh := _build_skinned_array_mesh(parts, 3, 1, true)
	_lod3_cache[wc] = mesh
	return mesh


static func _build_skinned_array_mesh(parts: Array, lod_tier: int, subdiv: int = 1,
		skip_skin: bool = false) -> ArrayMesh:
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var uvs := PackedVector2Array()
	var uv2s := PackedVector2Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	var indices := PackedInt32Array()

	for part in parts:
		var b_idx := bone_index(str(part["bone"]))
		var c: Vector3 = part["center"]
		var sz: Vector3 = part["size"]
		_append_box(verts, norms, uvs, uv2s, bones, weights, indices,
				c, sz, b_idx, subdiv, not skip_skin)

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices

	if not skip_skin:
		if lod_tier < 2:
			arrays[Mesh.ARRAY_BONES] = bones
			arrays[Mesh.ARRAY_WEIGHTS] = weights
		else:
			arrays[Mesh.ARRAY_TEX_UV2] = uv2s

	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


static func _append_box(verts: PackedVector3Array, norms: PackedVector3Array,
		uvs: PackedVector2Array, uv2s: PackedVector2Array,
		bones: PackedInt32Array, weights: PackedFloat32Array,
		indices: PackedInt32Array,
		center: Vector3, size: Vector3, bone_idx: int, subdiv: int, include_skin: bool) -> void:
	var hx := size.x * 0.5
	var hy := size.y * 0.5
	var hz := size.z * 0.5
	var faces := [
		[Vector3(0, 0, 1),  Vector3(1, 0, 0),  Vector3(0, 1, 0),  Vector3(0, 0, hz),  hx, hy],
		[Vector3(0, 0, -1), Vector3(-1, 0, 0), Vector3(0, 1, 0),  Vector3(0, 0, -hz), hx, hy],
		[Vector3(1, 0, 0),  Vector3(0, 0, -1), Vector3(0, 1, 0),  Vector3(hx, 0, 0),  hz, hy],
		[Vector3(-1, 0, 0), Vector3(0, 0, 1),  Vector3(0, 1, 0),  Vector3(-hx, 0, 0), hz, hy],
		[Vector3(0, 1, 0),  Vector3(1, 0, 0),  Vector3(0, 0, -1), Vector3(0, hy, 0),  hx, hz],
		[Vector3(0, -1, 0), Vector3(1, 0, 0),  Vector3(0, 0, 1),  Vector3(0, -hy, 0), hx, hz],
	]
	var n := maxi(subdiv, 1)
	var b_clamped := clampi(bone_idx, 0, 63)
	for f in faces:
		var fn: Vector3 = f[0]
		var fu: Vector3 = f[1]
		var fv: Vector3 = f[2]
		var foff: Vector3 = f[3]
		var eu: float = f[4]
		var ev: float = f[5]
		var base_v := verts.size()
		for iy in range(n + 1):
			var ty := float(iy) / float(n)
			for ix in range(n + 1):
				var tx := float(ix) / float(n)
				var p := center + foff + fu * lerpf(-eu, eu, tx) + fv * lerpf(-ev, ev, ty)
				verts.append(p)
				norms.append(fn)
				uvs.append(Vector2(tx, ty))
				if include_skin:
					uv2s.append(Vector2(float(b_clamped), 1.0))
					bones.append(b_clamped); bones.append(0); bones.append(0); bones.append(0)
					weights.append(1.0); weights.append(0.0); weights.append(0.0); weights.append(0.0)
		for iy in n:
			for ix in n:
				var a := base_v + iy * (n + 1) + ix
				var b := a + 1
				var c := a + (n + 1)
				var d := c + 1
				# Godot 4 front-face winding is clockwise when viewed from +fn
				indices.append(a); indices.append(d); indices.append(b)
				indices.append(a); indices.append(c); indices.append(d)
