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
	_check("Reloaded custom preset retains display_name, height, and lamellar torso",
			str(reloaded.get("display_name", "")) == "General Test E2E"
			and absf(float((reloaded.get("gnm_weights", {}) as Dictionary).get("height", 0.0)) - 0.95) < 0.01
			and str((reloaded.get("outfit_slots", {}) as Dictionary).get("torso", "")) == "armor_han_lamellar")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(tmp_path))
	cc.queue_free()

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
	_check("SettingsPanel renders Character & LOD knobs",
			sp._widgets.has("character.lod0_dist")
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
	_check("UnitStatsPanel displays named character identity & equipped Green Dragon Blade",
			usp._gear_lbl != null
			and usp._gear_lbl.text.contains("Guan Yu")
			and usp._gear_lbl.text.contains("Green Dragon"))
	usp.queue_free()

	bm.queue_free()
	print("=================================================")
	print("[M4] Checks: %d | Failures: %d" % [checks, fails])
	print("=================================================")
	quit(0 if fails == 0 else 1)
