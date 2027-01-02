extends SceneTree

# Milestone 3 Verification Suite:
#   1. 64-joint GNM skeleton (with 24 *_twist_1..3 helpers) & strict
#      SkeletonModifier3D execution order on LOD 0
#   2. CharacterAssembler bitmask body-triangle culling (lamellar armor strips
#      UpperTorso/LowerTorso/UpperArms triangles while keeping head/legs intact)
#   3. LOD 0 (6 split UDIM surfaces + facial blend shapes) vs LOD 1 (decimated,
#      no facial morphs, no SkeletonModifier3D stack)
#   4. Distance-based HeroRigPool hysteresis (no thrashing across 18m / 45m)
#   5. Bake-budget throttling (<= bakes_per_frame per tick; pending units stay in LOD 2)
#   6. LRU bake cache eviction & live scavenging cache invalidation
#   7. Zero-pop animation phase synchronization across LOD handoffs

const CharacterDNA := preload("res://scripts/character/character_dna.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const AppearanceStore := preload("res://scripts/character/appearance_store.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")
const CharacterAssembler := preload("res://scripts/character/character_assembler.gd")
const SkeletonModifierAdapter := preload("res://scripts/character/skeleton_modifier_adapter.gd")
const HeroRigPool := preload("res://scripts/character/hero_rig_pool.gd")
const SimGrid := preload("res://scripts/sim_grid.gd")
const UnitScript := preload("res://scripts/unit.gd")

var fails := 0
var checks := 0
var _ran := false


func _check(label: String, ok: bool) -> void:
	checks += 1
	if not ok:
		fails += 1
		print("[M3 FAIL] ", label)
	else:
		print("[M3 PASS] ", label)


func _process(_delta: float) -> bool:
	if _ran:
		return true
	_ran = true
	_run_tests()
	return true


func _run_tests() -> void:
	OutfitRegistry.reload_overlays()
	CharacterRegistry.reload_overlays()

	# 1. 64-joint GNM skeleton + 24 twist helper bones + strict modifier order
	var skel := GNMPlaceholderFactory.create_skeleton()
	var twist_count := 0
	for b in skel.get_bone_count():
		if skel.get_bone_name(b).contains("_twist_"):
			twist_count += 1
	_check("GNM skeleton has exactly 64 joints", skel.get_bone_count() == 64)
	_check("GNM skeleton includes all 24 *_twist_1..3 helpers", twist_count == 24)

	var test_rig := Node3D.new()
	root.add_child(test_rig)
	test_rig.add_child(skel)
	var mod_h := SkeletonModifierAdapter.install_lod0_stack(skel, test_rig)
	var mod_order: Array = mod_h["order"]
	print("[M3] Installed LOD 0 SkeletonModifier3D stack: ", mod_order)
	_check("LOD 0 modifier stack installed in strict order (TwoBoneIK3D -> LookAt -> TwistDisperser -> SpringBone)",
			mod_order == ["TwoBoneIK3D", "LookAtModifier3D", "BoneTwistDisperser3D", "SpringBoneSimulator3D"])
	test_rig.queue_free()

	# 2. Bitmask body-triangle culling + LOD 0 vs LOD 1 surface/morph separation
	var cols := {
		"skin": Color(0.84, 0.67, 0.53),
		"hair": Color(0.12, 0.10, 0.09),
		"primary": Color(0.2, 0.5, 0.8),
		"secondary": Color(0.85, 0.72, 0.3),
		"wear": 0.1,
	}
	var naked_bake := CharacterAssembler.bake_character(777, -1, 0, cols, 0)
	var packed_arm := OutfitRegistry.pack_slots({
		"helmet": "helmet_han_iron_cap",
		"torso": "armor_han_lamellar",
		"legs": "greaves_heavy_han",
		"main_weapon": "weapon_jian_sword",
	})
	var armored_bake := CharacterAssembler.bake_character(777, -1, packed_arm, cols, 0)
	var lod1_bake := CharacterAssembler.bake_character(777, -1, packed_arm, cols, 1)

	var naked_mesh := naked_bake["body_mesh"] as ArrayMesh
	var arm_mesh := armored_bake["body_mesh"] as ArrayMesh
	var lod1_mesh := lod1_bake["body_mesh"] as ArrayMesh
	_check("unarmored LOD 0 body has 6 split UDIM surfaces", naked_mesh.get_surface_count() == 6)
	_check("LOD 0 body includes GNM facial expression blend shapes", naked_mesh.get_blend_shape_count() >= 3)
	print("[M3] Baked LOD0 tris: unarmored=%d | armored=%d (culled=%d) | LOD1=%d" % [
		int(naked_bake["kept_triangles"]), int(armored_bake["kept_triangles"]),
		int(armored_bake["culled_triangles"]), int(lod1_bake["kept_triangles"])
	])
	_check("bitmask culling strips covered triangles (kept_armored < kept_naked)",
			int(armored_bake["culled_triangles"]) > 0
			and int(armored_bake["kept_triangles"]) < int(naked_bake["kept_triangles"]))
	_check("LOD 1 body is decimated (single surface, 0 facial morphs)",
			lod1_mesh.get_surface_count() == 1 and lod1_mesh.get_blend_shape_count() == 0)
	_check("rigid helmet & sword routed to rigid_attachments; torso & legs routed to soft_outfits",
			(armored_bake["rigid_attachments"] as Array).size() == 2
			and (armored_bake["soft_outfits"] as Array).size() == 2)

	# 3. HeroRigPool: bake-budget throttling, hysteresis, LRU eviction & scavenging invalidation
	var pool := HeroRigPool.new()
	root.add_child(pool)
	pool.lod0_dist = 18.0
	pool.lod0_hysteresis = 2.0
	pool.lod0_max_rigs = 8
	pool.lod1_dist = 45.0
	pool.lod1_hysteresis = 3.0
	pool.lod1_max_rigs = 20
	pool.bakes_per_frame = 2
	pool.lru_cache_size = 6

	var cam := Camera3D.new()
	cam.position = Vector3(0.0, 0.0, 0.0)
	root.add_child(cam)

	var store := AppearanceStore.new()
	var units: Array = []
	var pos_arr := PackedVector3Array()
	var team_arr := PackedInt32Array()
	var id_arr := PackedInt32Array()
	for i in 12:
		var u := UnitScript.new()
		u.sim_index = i
		u.setup("sword", 0, true)
		root.add_child(u)
		u.global_position = Vector3(float(i + 1) * 1.2, 0.0, 0.0) # all within 15 m (LOD 0)
		store.init_unit(i, "sword", 0, CharacterDNA.make_seed(i + 100), -1)
		units.append(u)
		pos_arr.append(u.global_position)
		team_arr.append(0)
		id_arr.append(i)

	var grid := SimGrid.new()
	grid.build(pos_arr, team_arr, id_arr)

	# Frame 1: 12 units within 15 m, pool LOD 0 cap = 8, bake budget = 2/frame!
	var p1 := pool.sync_standard(grid, units, store, cam, 0.016)
	_check("bake budget caps new bakes to <= 2 on frame 1", pool.last_frame_bakes == 2)
	_check("only baked units promoted on frame 1 (unbaked stay in LOD 2)",
			p1.size() == 2 and pool.last_pending_bakes >= 6)

	# Step 5 more frames so all 12 candidates finish baking (and exercise LRU cache eviction!)
	for _f in 6:
		pool.sync_standard(grid, units, store, cam, 0.016)
	_check("LOD 0 pool cap respected (<= 8 LOD 0 rigs active)", pool.active_lod0_count() == 8)
	_check("overflow close units promoted to LOD 1 (4 rigs)", pool.active_lod1_count() == 4)
	_check("LRU bake cache bounded to lru_cache_size (6) with evictions",
			pool.cache_size() <= 6 and pool.cache_evictions > 0)

	# Hysteresis check on unit 0 (currently LOD 0):
	# Move camera to distance 19.2 m (between 18 m enter and 20 m exit) -> MUST stay LOD 0!
	var u0 = units[0]
	cam.global_position = u0.global_position + Vector3(0.0, 0.0, 19.2)
	pool.sync_standard(grid, units, store, cam, 0.016)
	var rig_hyst := pool.get_rig_for_unit(0)
	_check("LOD 0 hysteresis holds at 19.2 m (within 18+2 m exit band)",
			not rig_hyst.is_empty() and int(rig_hyst["tier"]) == 0)

	# Move camera to 21.5 m (> 20 m exit) -> demotes to LOD 1!
	cam.global_position = u0.global_position + Vector3(0.0, 0.0, 21.5)
	for _f in 3:
		pool.sync_standard(grid, units, store, cam, 0.016)
	var rig_l1 := pool.get_rig_for_unit(0)
	_check("demotes from LOD 0 to LOD 1 past 20 m exit threshold",
			not rig_l1.is_empty() and int(rig_l1["tier"]) == 1)

	# Move camera back to 19.0 m (> 18 m enter) -> MUST stay LOD 1 (no thrashing)!
	cam.global_position = u0.global_position + Vector3(0.0, 0.0, 19.0)
	pool.sync_standard(grid, units, store, cam, 0.016)
	var rig_l1_hold := pool.get_rig_for_unit(0)
	_check("LOD 1 hysteresis prevents thrashing back to LOD 0 at 19.0 m",
			not rig_l1_hold.is_empty() and int(rig_l1_hold["tier"]) == 1)

	# Move camera past 48 m exit threshold -> demotes completely out of HeroRigPool to LOD 2!
	cam.global_position = u0.global_position + Vector3(0.0, 0.0, 52.0)
	pool.sync_standard(grid, units, store, cam, 0.016)
	_check("demotes to LOD 2 beyond 48 m exit threshold", pool.get_rig_for_unit(0).is_empty())

	# Live scavenging invalidation while promoted to LOD 0
	cam.global_position = u0.global_position + Vector3(0.0, 0.0, 8.0)
	for _f in 4:
		pool.sync_standard(grid, units, store, cam, 0.016)
	var rig_before := pool.get_rig_for_unit(0)
	var ver_before := int(rig_before.get("applied_version", -1))
	var bakes_before := pool.total_bakes
	store.equip_scavenged_item(0, "torso", "armor_heavy_iron_scale")
	pool.invalidate_unit(0)
	pool.sync_standard(grid, units, store, cam, 0.016)
	var rig_after := pool.get_rig_for_unit(0)
	_check("live scavenging invalidates cache and re-bakes promoted hero rig",
			pool.total_bakes > bakes_before
			and int(rig_after.get("applied_version", -1)) > ver_before)

	# Zero-pop animation phase sync check
	u0.combat_action = 2 # HEAVY_ATTACK
	u0.combat_phase = 2  # ACTIVE
	u0._action_timings = [0.28, 0.12, 0.50, 1.48]
	u0.combat_phase_timer = 0.06
	pool.sync_standard(grid, units, store, cam, 0.016)
	var ap := rig_after["anim_player"] as AnimationPlayer
	var expected_phase: float = u0.anim_phase_norm()
	var anim_len := ap.get_animation(&"heavy_attack").length
	var actual_phase := ap.current_animation_position / maxf(anim_len, 0.001)
	_check("zero-pop anim_phase matches between Unit and LOD 0 AnimationPlayer",
			ap.current_animation == "heavy_attack"
			and absf(actual_phase - expected_phase) < 0.05)

	print("=================================================")
	print("[M3] Checks: %d | Failures: %d" % [checks, fails])
	print("=================================================")
	quit(0 if fails == 0 else 1)
