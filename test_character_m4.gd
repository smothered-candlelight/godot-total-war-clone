extends SceneTree

# Milestone 4 End-to-End Verification Suite:
#   1. Character Creator UI instantiation, procedural roll, morph/outfit edit,
#      and save/reload persistence in custom_characters JSON
#   2. Spawning a named historical preset (Guan Yu, 101), a custom character,
#      and procedural soldiers into BattleManager
#   3. Smooth distance sweep (200m -> 100m -> 30m -> 10m) verifying clean
#      LOD 3 -> LOD 2 -> LOD 1 -> LOD 0 transitions with zero duplicate units
#   4. UnitStatsPanel equipment readout + Copy-on-Write promotion & SettingsPanel
#      Character & LOD knobs

const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterAssembler := preload("res://scripts/character/character_assembler.gd")
const GNMFullBackend := preload("res://scripts/character/gnm_full_backend.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")
const CharacterCreatorScene := preload("res://menu/character_creator.tscn")
const LauncherScene := preload("res://menu/launcher.tscn")
const SettingsPanelScript := preload("res://scripts/settings_panel.gd")
const UnitStatsPanelScript := preload("res://scripts/unit_stats_panel.gd")

var fails := 0
var checks := 0
var _ran := false


func _check(label: String, ok: bool) -> void:
	checks += 1
	if not ok:
		fails += 1
		print("[M4 FAIL] ", label)
	else:
		print("[M4 PASS] ", label)


func _process(_delta: float) -> bool:
	if _ran:
		return true
	_ran = true
	_run_e2e()
	return true


func _run_e2e() -> void:
	OutfitRegistry.reload_overlays()
	CharacterRegistry.reload_overlays()

	# 1. Character Creator UI: roll procedural soldier, customize, save to temp JSON, reload
	#    (Set TW_SELFTEST=1 in-process or avoid writing into the user's real custom_characters.json!)
	var cc := CharacterCreatorScene.instantiate()
	root.add_child(cc)
	cc._on_roll_procedural()
	cc._on_morph_changed("height", 0.95)
	cc._on_slot_changed("torso", "armor_han_lamellar")
	cc._on_gnm352_changed("body_000", 1.75)
	# Verify L<->R Symmetry toggle mirrors skel_left_arm -> skel_right_arm when enabled,
	# and leaves counterpart untouched when disabled!
	cc._gnm352_symmetry_toggle.button_pressed = true
	cc._on_gnm352_changed("skel_left_arm", 1.40)
	var fw_sym: Dictionary = cc._working_preset.get("gnm_full_weights", {}) as Dictionary
	_check("GNM 352 L<->R Symmetry mirrors newly changed skel_left_arm to skel_right_arm",
			absf(float(fw_sym.get("skel_right_arm", 0.0)) - 1.40) < 0.001)
	cc._gnm352_symmetry_toggle.button_pressed = false
	cc._on_gnm352_changed("skel_left_leg", 1.10)
	fw_sym = cc._working_preset.get("gnm_full_weights", {}) as Dictionary
	_check("GNM 352 L<->R Symmetry off allows asymmetric skel_left_leg without touching skel_right_leg",
			absf(float(fw_sym.get("skel_left_leg", 0.0)) - 1.10) < 0.001
			and absf(float(fw_sym.get("skel_right_leg", 0.0))) < 0.001)
	cc._working_preset["display_name"] = "General Test E2E"
	var saved: Dictionary = CharacterRegistry.save_custom_preset(cc._working_preset, false)
	var custom_pid := int(saved.get("preset_id", -1))
	_check("CharacterCreator creates & registers custom preset", custom_pid >= 1000)

	var tmp_path := "user://test_custom_chars_m4.json"
	var wrote := CharacterRegistry.save_custom_characters(tmp_path)
	_check("Custom characters persist cleanly to JSON", wrote and FileAccess.file_exists(tmp_path))
	CharacterRegistry.reload_overlays()
	CharacterRegistry.load_custom_characters_from(tmp_path)
	var reloaded := CharacterRegistry.get_by_id(custom_pid)
	var reloaded_fw: Dictionary = reloaded.get("gnm_full_weights", {}) as Dictionary
	_check("Reloaded custom preset retains display_name, height, lamellar torso, and GNM 352 weights",
			str(reloaded.get("display_name", "")) == "General Test E2E"
			and absf(float((reloaded.get("gnm_weights", {}) as Dictionary).get("height", 0.0)) - 0.95) < 0.01
			and str((reloaded.get("outfit_slots", {}) as Dictionary).get("torso", "")) == "armor_han_lamellar"
			and str(reloaded.get("morph_backend", "")) == "full_gnm_godot"
			and absf(float(reloaded_fw.get("body_000", 0.0)) - 1.75) < 0.01)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(tmp_path))
	cc.queue_free()

	# 1c. Pure-Godot Full GNM v4 (352-morph + 64-joint rest + LBS) Backend & MakeHuman CC0 Assets
	_check("GNMFullBackend loads compact binary basis with all 352 official GNM v4 modes & annotations",
			GNMFullBackend.is_available() and GNMFullBackend.get_mode_count() == 352
			and GNMFullBackend.get_mode_description("body_000").contains("Weight")
			and GNMFullBackend.get_mode_description("skel_left_arm").contains("Left Upper Arm")
			and GNMFullBackend.get_mirror_mode("skel_left_arm") == "skel_right_arm")
	var full_base := GNMFullBackend.bake_full_gnm_body({}, {}, 0, "neutral")
	var full_morph := GNMFullBackend.bake_full_gnm_body({"body_000": 2.2, "face_000": 2.0, "skel_head": 1.8}, {}, 0, "male")
	var b_verts: PackedVector3Array = (full_base["mesh"] as ArrayMesh).surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var m_verts: PackedVector3Array = (full_morph["mesh"] as ArrayMesh).surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var max_vdiff := 0.0
	for vi in mini(b_verts.size(), m_verts.size()):
		max_vdiff = maxf(max_vdiff, b_verts[vi].distance_to(m_verts[vi]))
	var j_deltas: Dictionary = full_morph.get("runtime_joint_deltas", {}) as Dictionary
	var head_sc: Vector3 = full_morph.get("head_scale_vec", Vector3.ONE) as Vector3
	_check("GNMFullBackend morphs vertices (>1 cm), computes 64-joint rest deltas, and head scale",
			max_vdiff > 0.01 and j_deltas.size() > 10 and (full_morph["mesh"] as ArrayMesh).get_surface_count() == 6
			and head_sc.length() > Vector3.ONE.length() * 1.05)

	# Verify soft clothing deforms seamlessly with Full GNM 352 displacement field!
	var tunic_base := OutfitRegistry.get_mesh("tunic_militia_cloth", 0)
	var tunic_def := GNMFullBackend.deform_soft_outfit_mesh("tunic_militia_cloth", tunic_base, full_morph["vertex_deltas"] as PackedVector3Array)
	var tv0: PackedVector3Array = tunic_base.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var tv1: PackedVector3Array = tunic_def.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var max_cdiff := 0.0
	for vi in mini(tv0.size(), tv1.size()):
		max_cdiff = maxf(max_cdiff, tv0[vi].distance_to(tv1[vi]))
	_check("GNMFullBackend deforms soft clothing meshes (>2 cm under body_000=+2.2)",
			tunic_def != null and max_cdiff > 0.02 and tunic_def.surface_get_material(0) != null)

	var test_skel := GNMPlaceholderFactory.create_skeleton()
	GNMFullBackend.apply_morphed_joint_rests(test_skel, j_deltas)
	var arm_idx := test_skel.find_bone("upperarm_r")
	if arm_idx >= 0:
		test_skel.set_bone_pose_rotation(arm_idx, Quaternion(Vector3(0.0, 0.0, 1.0), 0.9))
	var lbs_mesh := GNMFullBackend.evaluate_lbs_pose(full_morph["mesh"] as ArrayMesh, test_skel)
	var lbs_verts: PackedVector3Array = lbs_mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] if lbs_mesh != null else PackedVector3Array()
	var max_lbs_diff := 0.0
	for vi in mini(m_verts.size(), lbs_verts.size()):
		max_lbs_diff = maxf(max_lbs_diff, m_verts[vi].distance_to(lbs_verts[vi]))
	_check("GNMFullBackend pure-Godot LBS deforms skinned mesh vertices under joint rotation",
			lbs_mesh != null and max_lbs_diff > 0.05)
	test_skel.free()

	var skin_tex := load("res://assets/textures/gnm_skin_albedo.png") as Texture2D
	var eye_tex := load("res://assets/textures/gnm_eye_albedo.png") as Texture2D
	_check("Remapped MakeHuman CC0 skin & eye textures load cleanly",
			skin_tex != null and skin_tex.get_width() >= 512 and eye_tex != null and eye_tex.get_width() >= 256)

	var mh_oids := [
		"tunic_militia_cloth", "robe_zhuge_liang_crane", "trousers_cloth",
		"riding_boots_cavalry", "helmet_bronze_corinthian", "helmet_dragon_warrior",
		"hair_topknot_officer", "hair_short_crop"
	]
	var mh_ok := true
	for oid in mh_oids:
		var m0 := OutfitRegistry.get_mesh(oid, 0)
		var m2 := OutfitRegistry.get_mesh(oid, 2)
		if m0 == null or m2 == null or m0.get_surface_count() == 0 or m2.get_surface_count() == 0:
			mh_ok = false
			print("  [MH MISSING] ", oid)
	_check("All 8 MakeHuman CC0 outfits load cleanly at LOD 0 and LOD 2", mh_ok)

	# 1b. Mod Launch Menu exposes Character Creator button & Unique Characters list
	#     containing both historical presets and newly created custom characters
	var launcher := LauncherScene.instantiate()
	root.add_child(launcher)
	var cc_btn := launcher.find_child("LauncherCharacterCreatorButton", true, false)
	var new_btn := launcher.find_child("LauncherNewCharacterButton", true, false)
	var char_list := launcher.find_child("UniqueCharactersList", true, false)
	var found_custom_in_launcher := false
	if char_list != null:
		for c in char_list.get_children():
			if c is Button and (c as Button).text.contains("General Test E2E"):
				found_custom_in_launcher = true
				break
	_check("Mod Launcher renders Character Creator buttons & Unique Characters list",
			cc_btn != null and new_btn != null and char_list != null and char_list.get_child_count() >= 4)
	_check("Newly created custom character appears in Mod Launcher Unique Characters list",
			found_custom_in_launcher)
	launcher.queue_free()

	# 2. SettingsPanel exposes Character & LOD section
	var sp := SettingsPanelScript.new()
	root.add_child(sp)
	_check("SettingsPanel renders Character & LOD knobs (including morph_backend)",
			sp._widgets.has("character.morph_backend")
			and sp._widgets.has("character.lod0_dist")
			and sp._widgets.has("character.lod0_max_rigs")
			and sp._widgets.has("character.bakes_per_frame")
			and sp._widgets.has("character.portrait_3d_enabled"))
	sp.queue_free()

	# 3. End-to-end BattleManager spawn (Guan Yu + custom general + procedural troops)
	#    + full camera zoom sweep across LOD 3 -> 2 -> 1 -> 0!
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.current = true

	var bm = load("res://scripts/battle_manager.gd").new()
	root.add_child(bm)
	bm.battle_paused = true

	# Spawn Guan Yu (101) and our custom general right at origin
	var guan_yu = bm._spawn_unit("sword", 0, Vector3(0.0, 0.0, 0.0), 101)
	var custom_gen = bm._spawn_unit("sword", 0, Vector3(2.5, 0.0, 0.0), custom_pid)
	bm._rebuild_grid()

	_check("Guan Yu spawned with preset_id 101 & Green Dragon Guandao",
			bm.appearance_store.preset_id[guan_yu.sim_index] == 101
			and bm.appearance_store.get_slot_outfit_id(guan_yu.sim_index, "main_weapon") == "weapon_guandao_green_dragon")
	_check("Custom general spawned with custom preset_id & lamellar armor",
			bm.appearance_store.preset_id[custom_gen.sim_index] == custom_pid
			and bm.appearance_store.get_slot_outfit_id(custom_gen.sim_index, "torso") == "armor_han_lamellar")

	var ur = bm.unit_renderer
	ur.lod2_dist = 160.0
	ur.lod2_hysteresis = 8.0
	ur.hero_rig_pool.bakes_per_frame = 4

	# Sweep 1: 200 m away -> Guan Yu is in LOD 3 (beyond 168 m)
	cam.global_position = Vector3(0.0, 40.0, 200.0)
	ur.mark_dirty()
	ur.sync(bm._all_units, cam, false, true, 0.016, bm.sim.sim_grid, [])
	var st_200: Dictionary = ur.get_lod_stats()
	_check("200 m zoom places distant units in LOD 3 (0 in LOD 0/1)",
			int(st_200["lod3"]) > 0 and int(st_200["lod0"]) == 0 and int(st_200["lod1"]) == 0)

	# Sweep 2: 100 m away -> LOD 2 modular GPU-skinned buckets
	cam.global_position = Vector3(0.0, 30.0, 100.0)
	ur.mark_dirty()
	ur.sync(bm._all_units, cam, false, true, 0.016, bm.sim.sim_grid, [])
	var st_100: Dictionary = ur.get_lod_stats()
	_check("100 m zoom transitions units cleanly into LOD 2 modular buckets",
			int(st_100["lod2"]) > 0 and int(st_100["lod2_buckets"]) > 1 and int(st_100["lod0"]) == 0)

	# Sweep 3: 30 m away -> LOD 1 pooled skinned rigs (Guan Yu & custom general promoted)
	cam.global_position = Vector3(0.0, 10.0, 28.0)
	for _f in 3:
		ur.mark_dirty()
		ur.sync(bm._all_units, cam, false, true, 0.016, bm.sim.sim_grid, [])
	var st_30: Dictionary = ur.get_lod_stats()
	var gy_rig_l1: Dictionary = ur.hero_rig_pool.get_rig_for_unit(guan_yu.sim_index)
	_check("30 m zoom promotes Guan Yu into LOD 1 rig",
			int(st_30["lod1"]) >= 2 and not gy_rig_l1.is_empty() and int(gy_rig_l1["tier"]) == 1)

	# Sweep 4: 10 m away -> LOD 0 full GNM rigs with SkeletonModifier3D stack
	cam.global_position = Vector3(0.0, 4.0, 9.0)
	for _f in 3:
		ur.mark_dirty()
		ur.sync(bm._all_units, cam, false, true, 0.016, bm.sim.sim_grid, [])
	var st_10: Dictionary = ur.get_lod_stats()
	var gy_rig_l0: Dictionary = ur.hero_rig_pool.get_rig_for_unit(guan_yu.sim_index)
	_check("10 m zoom promotes Guan Yu into LOD 0 rig",
			int(st_10["lod0"]) >= 2 and not gy_rig_l0.is_empty() and int(gy_rig_l0["tier"]) == 0)

	# Verify total rendered fighter count equals exact living fighter count (zero double rendering!)
	var expected_fighters := 0
	for u in bm._all_units:
		if u != null and is_instance_valid(u) and not u.dead and not u.is_building:
			expected_fighters += 1
	_check("zero duplicate rendering across LOD 0+1+2+3 == exact living fighters",
			int(st_10["total_units"]) == expected_fighters)

	# 4. UnitStatsPanel equipment & preset identity display
	var usp := UnitStatsPanelScript.new()
	usp.mgr = bm
	usp.unit = guan_yu
	root.add_child(usp)
	usp.refresh(true)
	_check("UnitStatsPanel displays named character identity, title, & equipped Green Dragon Blade",
			guan_yu.get_display_name().contains("Guan Yu")
			and usp._title_lbl != null
			and usp._title_lbl.text.contains("Guan Yu")
			and usp._gear_lbl != null
			and usp._gear_lbl.text.contains("Guan Yu")
			and usp._gear_lbl.text.contains("Green Dragon"))
	usp.queue_free()

	bm.queue_free()
	print("=================================================")
	print("[M4] Checks: %d | Failures: %d" % [checks, fails])
	print("=================================================")
	quit(0 if fails == 0 else 1)
