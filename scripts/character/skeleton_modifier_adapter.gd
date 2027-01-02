class_name SkeletonModifierAdapter
extends RefCounted

# ---------------------------------------------------------------------------
# Godot 4.6+ / 4.8 `SkeletonModifier3D` Stack Adapter (Milestone 3).
#
# Installs the LOD 0 procedural animation modifiers onto a 64-joint GNM
# `Skeleton3D` in **strict execution order**:
#   1. `TwoBoneIK3D`          — feet terrain contact & off-hand grip IK
#   2. `LookAtModifier3D`     — head/eyes tracking active combat/duel target
#   3. `BoneTwistDisperser3D` — distributes twist across GNM's 24 `*_twist_1..3`
#   4. `SpringBoneSimulator3D`— secondary physics for capes, plumes, beards, hair
#
# Uses `ClassDB.class_exists()` + `ClassDB.instantiate()` so native Godot 4.8
# nodes run at full fidelity while staying compile-safe on older Godot versions.
# ---------------------------------------------------------------------------

const TWIST_CHAINS: Array = [
	["upperarm_l", "lowerarm_l", ["upperarm_l_twist_1", "upperarm_l_twist_2", "upperarm_l_twist_3"]],
	["lowerarm_l", "hand_l",     ["lowerarm_l_twist_1", "lowerarm_l_twist_2", "lowerarm_l_twist_3"]],
	["upperarm_r", "lowerarm_r", ["upperarm_r_twist_1", "upperarm_r_twist_2", "upperarm_r_twist_3"]],
	["lowerarm_r", "hand_r",     ["lowerarm_r_twist_1", "lowerarm_r_twist_2", "lowerarm_r_twist_3"]],
	["thigh_l",    "calf_l",     ["thigh_l_twist_1", "thigh_l_twist_2", "thigh_l_twist_3"]],
	["calf_l",     "foot_l",     ["calf_l_twist_1", "calf_l_twist_2", "calf_l_twist_3"]],
	["thigh_r",    "calf_r",     ["thigh_r_twist_1", "thigh_r_twist_2", "thigh_r_twist_3"]],
	["calf_r",     "foot_r",     ["calf_r_twist_1", "calf_r_twist_2", "calf_r_twist_3"]],
]

const SPRING_CHAINS: Array = [
	["cape_01",  "cape_04",  0.35, 0.25],
	["plume_01", "plume_03", 0.45, 0.22],
	["beard_01", "beard_02", 0.50, 0.30],
	["hair_01",  "hair_02",  0.42, 0.28],
]


# Attach all LOD 0 SkeletonModifier3D nodes to `skel` in strict order and
# return handles for live IK/LookAt target updates.
static func install_lod0_stack(skel: Skeleton3D, rig_root: Node3D) -> Dictionary:
	var handles := {
		"ik_left_foot_target": null,
		"ik_right_foot_target": null,
		"look_target": null,
		"modifiers": [],
		"order": [],
	}
	if skel == null or rig_root == null:
		return handles

	# Helper target Marker3Ds parented to rig_root (exact GNM v4 coordinates: +X = Left, -X = Right)
	var foot_l_tgt := Marker3D.new()
	foot_l_tgt.name = "IKFootLeftTarget"
	foot_l_tgt.position = Vector3(0.17189, 0.07982, -0.04865)
	rig_root.add_child(foot_l_tgt)
	handles["ik_left_foot_target"] = foot_l_tgt

	var foot_r_tgt := Marker3D.new()
	foot_r_tgt.name = "IKFootRightTarget"
	foot_r_tgt.position = Vector3(-0.17263, 0.07837, -0.04868)
	rig_root.add_child(foot_r_tgt)
	handles["ik_right_foot_target"] = foot_r_tgt

	var look_tgt := Marker3D.new()
	look_tgt.name = "LookAtTarget"
	look_tgt.position = Vector3(0.0, 1.56, 3.0)
	rig_root.add_child(look_tgt)
	handles["look_target"] = look_tgt

	# 1. TwoBoneIK3D (feet terrain grounding — gentle influence on slopes only)
	var ik_node := _create_two_bone_ik(skel, foot_l_tgt, foot_r_tgt)
	if ik_node != null:
		skel.add_child(ik_node)
		(handles["modifiers"] as Array).append(ik_node)
		(handles["order"] as Array).append("TwoBoneIK3D")
		handles["ik_node"] = ik_node

	# 2. LookAtModifier3D (head gaze tracking)
	var look_node := _create_look_at(skel, look_tgt)
	if look_node != null:
		skel.add_child(look_node)
		(handles["modifiers"] as Array).append(look_node)
		(handles["order"] as Array).append("LookAtModifier3D")

	# 3. BoneTwistDisperser3D (GNM's 24 *_twist_1..3 helpers)
	var twist_node := _create_twist_disperser(skel)
	if twist_node != null:
		skel.add_child(twist_node)
		(handles["modifiers"] as Array).append(twist_node)
		(handles["order"] as Array).append("BoneTwistDisperser3D")

	# 4. SpringBoneSimulator3D (capes, plumes, beards, hair)
	var spring_node := _create_spring_simulator(skel)
	if spring_node != null:
		skel.add_child(spring_node)
		(handles["modifiers"] as Array).append(spring_node)
		(handles["order"] as Array).append("SpringBoneSimulator3D")

	return handles


static func _create_two_bone_ik(skel: Skeleton3D, foot_l: Node3D, foot_r: Node3D) -> Node:
	if not ClassDB.class_exists(&"TwoBoneIK3D"):
		return null
	var mod := ClassDB.instantiate(&"TwoBoneIK3D") as Node
	if mod == null:
		return null
	mod.name = "LOD0_TwoBoneIK3D"
	if "influence" in mod:
		mod.set("influence", 0.0) # ramped up smoothly only on uneven slopes in update_targets()
	if "setting_count" in mod:
		mod.set("setting_count", 2)
		_configure_ik_chain(mod, 0, skel, "thigh_l", "calf_l", "foot_l", foot_l)
		_configure_ik_chain(mod, 1, skel, "thigh_r", "calf_r", "foot_r", foot_r)
	return mod


static func _configure_ik_chain(mod: Object, idx: int, skel: Skeleton3D,
		root_b: String, mid_b: String, end_b: String, target: Node3D) -> void:
	if mod.has_method("set_root_bone_name"):
		mod.call("set_root_bone_name", idx, root_b)
	elif mod.has_method("set_root_bone"):
		mod.call("set_root_bone", idx, skel.find_bone(root_b))
	if mod.has_method("set_middle_bone_name"):
		mod.call("set_middle_bone_name", idx, mid_b)
	elif mod.has_method("set_middle_bone"):
		mod.call("set_middle_bone", idx, skel.find_bone(mid_b))
	if mod.has_method("set_end_bone_name"):
		mod.call("set_end_bone_name", idx, end_b)
	elif mod.has_method("set_end_bone"):
		mod.call("set_end_bone", idx, skel.find_bone(end_b))
	if mod.has_method("set_target_node"):
		mod.call("set_target_node", idx, NodePath("../../" + target.name))


static func _create_look_at(skel: Skeleton3D, target: Node3D) -> Node:
	if not ClassDB.class_exists(&"LookAtModifier3D"):
		return null
	var mod := ClassDB.instantiate(&"LookAtModifier3D") as Node
	if mod == null:
		return null
	mod.name = "LOD0_LookAtModifier3D"
	if "bone_name" in mod:
		mod.set("bone_name", "head")
	elif "bone" in mod:
		mod.set("bone", skel.find_bone("head"))
	if "target_node" in mod:
		mod.set("target_node", NodePath("../../" + target.name))
	if "influence" in mod:
		mod.set("influence", 0.40)
	if "use_angle_limitation" in mod:
		mod.set("use_angle_limitation", true)
	if "primary_limit_angle" in mod:
		mod.set("primary_limit_angle", deg_to_rad(55.0))
	if "secondary_limit_angle" in mod:
		mod.set("secondary_limit_angle", deg_to_rad(30.0))
	return mod


static func _create_twist_disperser(skel: Skeleton3D) -> Node:
	if not ClassDB.class_exists(&"BoneTwistDisperser3D"):
		return null
	var mod := ClassDB.instantiate(&"BoneTwistDisperser3D") as Node
	if mod == null:
		return null
	mod.name = "LOD0_BoneTwistDisperser3D"
	if "influence" in mod:
		mod.set("influence", 0.35)
	if "setting_count" in mod:
		mod.set("setting_count", TWIST_CHAINS.size())
		for i in TWIST_CHAINS.size():
			var ch: Array = TWIST_CHAINS[i]
			var root_b := str(ch[0])
			var ref_b := str(ch[1])
			if mod.has_method("set_root_bone_name"):
				mod.call("set_root_bone_name", i, root_b)
			elif mod.has_method("set_root_bone"):
				mod.call("set_root_bone", i, skel.find_bone(root_b))
			if mod.has_method("set_reference_bone_name"):
				mod.call("set_reference_bone_name", i, ref_b)
			elif mod.has_method("set_reference_bone"):
				mod.call("set_reference_bone", i, skel.find_bone(ref_b))
	return mod


static func _create_spring_simulator(skel: Skeleton3D) -> Node:
	if not ClassDB.class_exists(&"SpringBoneSimulator3D"):
		return null
	var mod := ClassDB.instantiate(&"SpringBoneSimulator3D") as Node
	if mod == null:
		return null
	mod.name = "LOD0_SpringBoneSimulator3D"
	if "influence" in mod:
		mod.set("influence", 0.35)
	if "setting_count" in mod:
		mod.set("setting_count", SPRING_CHAINS.size())
		for i in SPRING_CHAINS.size():
			var ch: Array = SPRING_CHAINS[i]
			var rb := str(ch[0])
			var eb := str(ch[1])
			if mod.has_method("set_root_bone_name"):
				mod.call("set_root_bone_name", i, rb)
			elif mod.has_method("set_root_bone"):
				mod.call("set_root_bone", i, skel.find_bone(rb))
			if mod.has_method("set_end_bone_name"):
				mod.call("set_end_bone_name", i, eb)
			elif mod.has_method("set_end_bone"):
				mod.call("set_end_bone", i, skel.find_bone(eb))
			if mod.has_method("set_stiffness"):
				mod.call("set_stiffness", i, float(ch[2]))
			if mod.has_method("set_drag"):
				mod.call("set_drag", i, float(ch[3]))
	return mod


static func set_modifiers_active(handles: Dictionary, active: bool) -> void:
	for m in handles.get("modifiers", []):
		if m != null and is_instance_valid(m) and "active" in m:
			m.set("active", active)


# Update LOD 0 foot IK targets from 3D terrain heightfield & head gaze target.
static func update_targets(handles: Dictionary, rig_root: Node3D,
		look_world_pos: Variant, gw) -> void:
	if rig_root == null or not is_instance_valid(rig_root):
		return
	var fl: Marker3D = handles.get("ik_left_foot_target", null) as Marker3D
	var fr: Marker3D = handles.get("ik_right_foot_target", null) as Marker3D
	var ik_node: Object = handles.get("ik_node", null)
	if fl != null and fr != null and gw != null and gw.has_method("height_at"):
		var base_y := rig_root.global_position.y
		var wl := rig_root.to_global(Vector3(0.17189, 0.0, -0.04865))
		var wr := rig_root.to_global(Vector3(-0.17263, 0.0, -0.04868))
		var hl := clampf(float(gw.height_at(wl.x, wl.z)) - base_y, -0.25, 0.25)
		var hr := clampf(float(gw.height_at(wr.x, wr.z)) - base_y, -0.25, 0.25)
		fl.position = Vector3(0.17189, hl + 0.07982, -0.04865)
		fr.position = Vector3(-0.17263, hr + 0.07837, -0.04868)
		if ik_node != null and "influence" in ik_node:
			var slope := maxf(absf(hl), absf(hr))
			ik_node.set("influence", clampf(slope * 2.0, 0.0, 0.35) if slope > 0.025 else 0.0)
	var lt: Marker3D = handles.get("look_target", null) as Marker3D
	if lt != null:
		if look_world_pos is Vector3:
			lt.position = rig_root.to_local(look_world_pos as Vector3)
		else:
			lt.position = Vector3(0.0, 1.56, 3.0)
