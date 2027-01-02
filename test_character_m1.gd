extends SceneTree

# Milestone 1 Verification Suite:
#   1. Deterministic CharacterDNA generation & JSON serialization
#   2. 64-bit outfit_slots packing/unpacking across all 8 slots
#   3. Historical CharacterRegistry presets (Guan Yu, Cao Cao, Zhuge Liang)
#   4. Copy-on-Write promotion of a procedural soldier to a custom CharacterPreset
#   5. Live scavenging (`equip_scavenged_item`) updating slot byte, body_cull_mask,
#      and derived armor_rating while preserving immutable `dna_seed`
#   6. Mod / programmatic outfit & character overrides

const CharacterDNA := preload("res://scripts/character/character_dna.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")
const AppearanceStore := preload("res://scripts/character/appearance_store.gd")

var fails := 0
var checks := 0


func _check(label: String, ok: bool) -> void:
	checks += 1
	if not ok:
		fails += 1
		print("[M1 FAIL] ", label)
	else:
		print("[M1 PASS] ", label)


func _initialize() -> void:
	OutfitRegistry.reload_overlays()
	CharacterRegistry.reload_overlays()
	AnimationRegistry.reload_overlays()

	# 1. Deterministic CharacterDNA
	var seed_a := CharacterDNA.make_seed(42)
	var dna_a1 := CharacterDNA.generate(seed_a)
	var dna_a2 := CharacterDNA.generate(seed_a)
	var dna_b := CharacterDNA.generate(CharacterDNA.make_seed(43))
	_check("dna_seed produces all curated GNM weights (%d)" % CharacterDNA.MORPH_KEYS.size(),
			(dna_a1["gnm_weights"] as Dictionary).size() == CharacterDNA.MORPH_KEYS.size() and CharacterDNA.MORPH_KEYS.size() >= 35)
	_check("dna_seed regeneration is bit-identical",
			is_equal_approx(float(dna_a1["height_scale"]), float(dna_a2["height_scale"]))
			and is_equal_approx(float(dna_a1["gnm_weights"]["jaw_width"]), float(dna_a2["gnm_weights"]["jaw_width"]))
			and (dna_a1["skin_tone"] as Color).is_equal_approx(dna_a2["skin_tone"] as Color))
	_check("distinct seeds produce distinct biology",
			not is_equal_approx(float(dna_a1["gnm_weights"]["jaw_width"]), float(dna_b["gnm_weights"]["jaw_width"])))
	var ser := CharacterDNA.to_dict(dna_a1)
	var deser := CharacterDNA.from_dict(ser)
	_check("CharacterDNA JSON round-trip preserves height_scale",
			absf(float(deser["height_scale"]) - float(dna_a1["height_scale"])) < 0.002)

	# 2. OutfitRegistry & 64-bit outfit_slots packing
	_check("outfits.json loaded armor_han_lamellar", OutfitRegistry.has_outfit("armor_han_lamellar"))
	var lamellar := OutfitRegistry.get_outfit("armor_han_lamellar")
	_check("armor_han_lamellar armor_value == 45.0", is_equal_approx(float(lamellar["armor_value"]), 45.0))
	var expected_mask := int(OutfitRegistry.BODY_REGION_BITS["UpperTorso"]) \
			| int(OutfitRegistry.BODY_REGION_BITS["LowerTorso"]) \
			| int(OutfitRegistry.BODY_REGION_BITS["Back"])
	_check("armor_han_lamellar hidden_body_bitmask matches", int(lamellar["hidden_body_bitmask"]) == expected_mask)

	var full_slots := {
		"hair": "hair_topknot_officer",
		"beard": "beard_guan_yu_long",
		"helmet": "headwrap_green_silk",
		"torso": "armor_guan_yu_green_robe",
		"legs": "greaves_heavy_han",
		"cloak": "cloak_han_general_green",
		"main_weapon": "weapon_guandao_green_dragon",
		"offhand_shield": "shield_han_kite",
	}
	var packed := OutfitRegistry.pack_slots(full_slots)
	var unpacked := OutfitRegistry.unpack_slots(packed)
	var all_match := true
	for k in full_slots:
		if str(unpacked.get(k, "")) != str(full_slots[k]):
			all_match = false
	_check("64-bit outfit_slots packs/unpacks all 8 slots cleanly", all_match)

	# 3. Historical presets
	var gy := CharacterRegistry.get_by_key("guan_yu")
	var cc := CharacterRegistry.get_by_key("cao_cao")
	var zl := CharacterRegistry.get_by_key("zhuge_liang")
	_check("historical presets loaded (Guan Yu, Cao Cao, Zhuge Liang)",
			int(gy.get("preset_id", -1)) == 101
			and int(cc.get("preset_id", -1)) == 102
			and int(zl.get("preset_id", -1)) == 103)
	_check("Guan Yu lookup by preset_id 101 matches",
			str(CharacterRegistry.get_by_id(101).get("key", "")) == "guan_yu")

	# 4. AppearanceStore procedural init, Copy-on-Write, and live scavenging
	var store := AppearanceStore.new()
	store.init_unit(0, "archer", 0, 123456, -1)
	store.init_unit(1, "sword", 0, 654321, 101) # Guan Yu
	_check("procedural unit preset_id == -1", store.preset_id[0] == -1)
	_check("historical unit preset_id == 101", store.preset_id[1] == 101)
	_check("historical unit equips Green Dragon Guandao",
			store.get_slot_outfit_id(1, "main_weapon") == "weapon_guandao_green_dragon")

	# Live scavenging on unit 0: swap light tunic for heavy iron scale cuirass
	var seed_before := store.dna_seed[0]
	var arm_before := store.get_armor_rating(0)
	var ver_before := store.appearance_version[0]
	var scav := store.equip_scavenged_item(0, "torso", "armor_heavy_iron_scale")
	_check("equip_scavenged_item succeeded", bool(scav.get("ok", false)))
	_check("scavenging preserves immutable dna_seed", store.dna_seed[0] == seed_before)
	_check("scavenging updates target slot byte", store.get_slot_outfit_id(0, "torso") == "armor_heavy_iron_scale")
	_check("scavenging recalculates derived armor_rating higher", store.get_armor_rating(0) > arm_before + 0.1)
	_check("scavenging updates body_cull_mask (includes Back)",
			(store.body_cull_mask[0] & int(OutfitRegistry.BODY_REGION_BITS["Back"])) != 0)
	_check("scavenging increments appearance_version", store.appearance_version[0] > ver_before)
	var bad_scav := store.equip_scavenged_item(0, "helmet", "armor_heavy_iron_scale")
	_check("scavenging rejects slot mismatch cleanly", not bool(bad_scav.get("ok", true)))

	# Copy-on-Write preset creation from procedural soldier 0
	var cow := store.promote_to_custom_preset(0, "archer", "Veteran Bowman", false)
	var cow_id := int(cow.get("preset_id", -1))
	_check("Copy-on-Write allocates custom preset_id >= 1000", cow_id >= 1000 and store.preset_id[0] == cow_id)
	_check("Copy-on-Write preserves scavenged torso in new preset",
			str((cow["outfit_slots"] as Dictionary).get("torso", "")) == "armor_heavy_iron_scale")
	_check("Copy-on-Write preset retrievable from CharacterRegistry",
			not CharacterRegistry.get_by_id(cow_id).is_empty())

	# 5. Mod / programmatic overrides
	OutfitRegistry.register_outfit("armor_mod_dragon", {
		"slot": "torso",
		"armor_value": 80.0,
		"hidden_body_mask": ["UpperTorso", "LowerTorso", "UpperArms", "Forearms"],
	})
	var mod_scav := store.equip_scavenged_item(0, "torso", "armor_mod_dragon")
	_check("programmatic mod outfit registered & equippable",
			bool(mod_scav.get("ok", false)) and store.get_slot_outfit_id(0, "torso") == "armor_mod_dragon")
	CharacterRegistry.register_character("guan_yu", {"skin_tint": "#C06050"})
	_check("character mod overlay merges without dropping outfit_slots",
			str(CharacterRegistry.get_by_key("guan_yu")["skin_tint"]) == "#C06050"
			and str((CharacterRegistry.get_by_key("guan_yu")["outfit_slots"] as Dictionary)["main_weapon"]) == "weapon_guandao_green_dragon")

	# 6. AnimationRegistry sanity
	var atk_st := AnimationRegistry.get_state(AnimationRegistry.AnimState.HEAVY_ATTACK)
	_check("AnimationRegistry loaded heavy_attack slice",
			int(atk_st["end_frame"]) > int(atk_st["start_frame"]) and str(atk_st["clip"]).contains("heavy_attack"))

	print("=================================================")
	print("[M1] Checks: %d | Failures: %d" % [checks, fails])
	print("=================================================")
	quit(0 if fails == 0 else 1)
