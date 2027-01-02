class_name AppearanceStore
extends RefCounted

# ---------------------------------------------------------------------------
# Cold Sidecar Per-Battle Appearance Storage (Milestone 1).
#
# Indexed by `unit_id` (`Unit.sim_index` in Standard mode, `slot` in MegaSim).
# Completely decoupled from hot movement/combat loops in `unit.gd`,
# `sim_kernel.gd`, and `sim_mega.glsl`.
#
# Stores:
#   * `preset_id: PackedInt32Array`   (-1 = procedural, >= 0 = CharacterPreset)
#   * `dna_seed: PackedInt32Array`    (immutable biology seed)
#   * `outfit_slots: PackedInt64Array`(8 packed 1-byte per-slot outfit IDs)
#   * `color_packed: PackedInt32Array`(stride 4: skin, hair, primary, sec_wear)
#   * `scale_packed: PackedInt32Array`(packed height & build scales)
#   * `body_cull_mask: PackedInt32Array` (32-bit hidden GNM body region mask)
#   * `appearance_version: PackedInt32Array` (monotonically incremented on edits)
# ---------------------------------------------------------------------------

const CharacterDNA := preload("res://scripts/character/character_dna.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const UnitData := preload("res://scripts/unit_data.gd")

const COLOR_STRIDE := 4 # [0]=skin, [1]=hair, [2]=faction_primary, [3]=faction_secondary_wear
const ARMOR_VALUE_SCALE := 200.0 # 200 armor points == 1.0 (clamped to 0.90)

signal item_scavenged(unit_id: int, slot_idx: int, old_outfit_id: String, new_outfit_id: String, armor_delta: float)
signal appearance_changed(unit_id: int)

var capacity := 0
var preset_id := PackedInt32Array()
var dna_seed := PackedInt32Array()
var outfit_slots := PackedInt64Array()
var color_packed := PackedInt32Array()
var scale_packed := PackedInt32Array()
var body_cull_mask := PackedInt32Array()
var initial_gear_armor := PackedFloat32Array()
var current_gear_armor := PackedFloat32Array()
var base_unit_armor := PackedFloat32Array()
var appearance_version := PackedInt32Array()

# Default fallback outfit profiles for unit types that don't define an
# explicit `appearance_profile` block in `data/units.json` (preserves full
# backward compatibility with legacy & modded units).
const DEFAULT_PROFILES := {
	"archer": {
		"hair": ["hair_topknot_soldier", "hair_tied_back", "hair_short_crop"],
		"beard": ["", "", "beard_short_stubble"],
		"helmet": ["", "helmet_han_conical"],
		"torso": ["tunic_militia_cloth", "armor_leather_brigandine"],
		"legs": ["trousers_cloth", "greaves_leather"],
		"cloak": ["", "cloak_soldier_short"],
		"main_weapon": ["weapon_recurve_bow"],
		"offhand_shield": ["quiver_back"],
	},
	"sword": {
		"hair": ["hair_topknot_soldier", "hair_topknot_officer"],
		"beard": ["", "beard_short_stubble", "beard_full_veteran"],
		"helmet": ["helmet_han_iron_cap", "helmet_han_conical"],
		"torso": ["armor_leather_brigandine", "armor_han_lamellar"],
		"legs": ["greaves_leather", "greaves_heavy_han"],
		"cloak": ["", "cloak_soldier_short"],
		"main_weapon": ["weapon_jian_sword", "weapon_dao_saber"],
		"offhand_shield": ["shield_han_kite", "shield_buckler_wood"],
	},
	"spear": {
		"hair": ["hair_topknot_soldier", "hair_short_crop"],
		"beard": ["", "beard_short_stubble"],
		"helmet": ["helmet_han_conical", "helmet_han_iron_cap"],
		"torso": ["armor_leather_brigandine", "armor_han_lamellar"],
		"legs": ["greaves_leather", "trousers_cloth"],
		"cloak": [""],
		"main_weapon": ["weapon_han_spear"],
		"offhand_shield": ["shield_han_kite"],
	},
	"pike": {
		"hair": ["hair_topknot_soldier", "hair_short_crop"],
		"beard": ["", "beard_short_stubble", "beard_full_veteran"],
		"helmet": ["helmet_han_iron_cap", "helmet_heavy_lamellar"],
		"torso": ["armor_han_lamellar", "armor_heavy_iron_scale"],
		"legs": ["greaves_heavy_han", "greaves_leather"],
		"cloak": [""],
		"main_weapon": ["weapon_han_pike"],
		"offhand_shield": [""],
	},
	"cavalry": {
		"hair": ["hair_topknot_officer", "hair_tied_back"],
		"beard": ["", "beard_short_stubble", "beard_imperial_goatee"],
		"helmet": ["helmet_cavalry_plumed", "helmet_heavy_lamellar"],
		"torso": ["armor_han_lamellar", "armor_heavy_iron_scale"],
		"legs": ["riding_boots_cavalry"],
		"cloak": ["cloak_soldier_short", ""],
		"main_weapon": ["weapon_cavalry_lance", "weapon_dao_saber"],
		"offhand_shield": ["shield_buckler_wood", ""],
	},
	"javelin": {
		"hair": ["hair_tied_back", "hair_short_crop"],
		"beard": ["", "beard_short_stubble"],
		"helmet": ["", "helmet_han_conical"],
		"torso": ["tunic_militia_cloth", "armor_leather_brigandine"],
		"legs": ["trousers_cloth", "greaves_leather"],
		"cloak": [""],
		"main_weapon": ["weapon_javelin_bundle"],
		"offhand_shield": ["shield_buckler_wood"],
	},
	"axemen": {
		"hair": ["hair_tied_back", "hair_topknot_soldier"],
		"beard": ["beard_full_veteran", "beard_short_stubble"],
		"helmet": ["helmet_heavy_lamellar", "helmet_han_iron_cap"],
		"torso": ["armor_han_lamellar", "armor_heavy_iron_scale"],
		"legs": ["greaves_heavy_han", "greaves_leather"],
		"cloak": ["", "cloak_soldier_short"],
		"main_weapon": ["weapon_war_axe"],
		"offhand_shield": ["", "shield_heavy_iron"],
	},
}

const TEAM_COLORS := {
	0: {"primary": Color(0.18, 0.42, 0.78), "secondary": Color(0.84, 0.70, 0.28)},
	1: {"primary": Color(0.72, 0.18, 0.18), "secondary": Color(0.78, 0.64, 0.28)},
	2: {"primary": Color(0.55, 0.48, 0.38), "secondary": Color(0.35, 0.30, 0.24)},
}


func clear() -> void:
	capacity = 0
	preset_id.resize(0)
	dna_seed.resize(0)
	outfit_slots.resize(0)
	color_packed.resize(0)
	scale_packed.resize(0)
	body_cull_mask.resize(0)
	initial_gear_armor.resize(0)
	current_gear_armor.resize(0)
	base_unit_armor.resize(0)
	appearance_version.resize(0)


func ensure_capacity(unit_id: int) -> void:
	if unit_id < capacity:
		return
	var new_cap := maxi(maxi(capacity * 2, unit_id + 1), 64)
	var old_cap := capacity
	capacity = new_cap
	preset_id.resize(new_cap)
	dna_seed.resize(new_cap)
	outfit_slots.resize(new_cap)
	color_packed.resize(new_cap * COLOR_STRIDE)
	scale_packed.resize(new_cap)
	body_cull_mask.resize(new_cap)
	initial_gear_armor.resize(new_cap)
	current_gear_armor.resize(new_cap)
	base_unit_armor.resize(new_cap)
	appearance_version.resize(new_cap)
	for i in range(old_cap, new_cap):
		preset_id[i] = -1
		dna_seed[i] = 0
		outfit_slots[i] = 0
		scale_packed[i] = CharacterDNA.pack_scale(1.0, 1.0)
		body_cull_mask[i] = 0
		initial_gear_armor[i] = 0.0
		current_gear_armor[i] = 0.0
		base_unit_armor[i] = 0.0
		appearance_version[i] = 0
		var c0 := i * COLOR_STRIDE
		color_packed[c0 + 0] = CharacterDNA.pack_rgba8(Color(0.84, 0.67, 0.53))
		color_packed[c0 + 1] = CharacterDNA.pack_rgba8(Color(0.12, 0.10, 0.09))
		color_packed[c0 + 2] = CharacterDNA.pack_rgba8(Color(0.4, 0.5, 0.7))
		color_packed[c0 + 3] = CharacterDNA.pack_rgba8(Color(0.8, 0.7, 0.3, 0.15))


# Initialize a single unit's cold sidecar entry (procedural or named preset).
func init_unit(unit_id: int, type_id: String, team: int,
		explicit_seed: int = -1, explicit_preset_id: int = -1) -> void:
	if unit_id < 0:
		return
	OutfitRegistry.ensure_loaded()
	CharacterRegistry.ensure_loaded()
	ensure_capacity(unit_id)

	var d: Dictionary = UnitData.get_data(type_id)
	var base_arm := clampf(float(d.get("armor", 0.0)), 0.0, 0.9)
	base_unit_armor[unit_id] = base_arm

	var seed_v := explicit_seed if explicit_seed > 0 else CharacterDNA.make_seed(unit_id)
	dna_seed[unit_id] = seed_v

	# Check whether unit archetype itself references a named preset.
	var pid := explicit_preset_id
	if pid < 0 and d.has("preset_id"):
		pid = int(d["preset_id"])
	elif pid < 0 and d.has("character_preset"):
		var p_by_key := CharacterRegistry.get_by_key(str(d["character_preset"]))
		if not p_by_key.is_empty():
			pid = int(p_by_key.get("preset_id", -1))

	var tc: Dictionary = TEAM_COLORS.get(team, TEAM_COLORS[0])
	var type_col: Color = d.get("color", tc["primary"]) as Color
	var prim_c: Color = (tc["primary"] as Color).lerp(type_col, 0.45)
	if team == 1:
		prim_c = prim_c.darkened(0.18)
	var sec_c: Color = tc["secondary"] as Color

	if pid >= 0:
		var preset := CharacterRegistry.get_by_id(pid)
		if not preset.is_empty():
			_apply_preset_to_slot(unit_id, preset, prim_c, sec_c)
			return

	# Procedural soldier path
	preset_id[unit_id] = -1
	var dna := CharacterDNA.generate(seed_v)
	var scales := Vector2(float(dna["height_scale"]), float(dna["build_scale"]))
	scale_packed[unit_id] = CharacterDNA.pack_scale(scales.x, scales.y)

	var wear := CharacterDNA._unit_float(seed_v, 305) * 0.45
	var sec_wear := Color(sec_c.r, sec_c.g, sec_c.b, wear)
	var c0 := unit_id * COLOR_STRIDE
	color_packed[c0 + 0] = CharacterDNA.pack_rgba8(dna["skin_tone"] as Color)
	color_packed[c0 + 1] = CharacterDNA.pack_rgba8(dna["hair_color"] as Color)
	color_packed[c0 + 2] = CharacterDNA.pack_rgba8(prim_c)
	color_packed[c0 + 3] = CharacterDNA.pack_rgba8(sec_wear)

	var packed := _roll_outfits_for_type(type_id, d, seed_v)
	outfit_slots[unit_id] = packed
	body_cull_mask[unit_id] = OutfitRegistry.compute_hidden_body_mask(packed)
	var gear_arm := OutfitRegistry.compute_total_armor(packed)
	initial_gear_armor[unit_id] = gear_arm
	current_gear_armor[unit_id] = gear_arm
	appearance_version[unit_id] += 1


# Fast bulk initializer for MegaArmySim blocks (avoids per-unit dictionary lookups).
func init_unit_block(slots: PackedInt32Array, type_id: String, team: int) -> void:
	if slots.is_empty():
		return
	OutfitRegistry.ensure_loaded()
	CharacterRegistry.ensure_loaded()
	var max_id := 0
	for s in slots:
		if s > max_id:
			max_id = s
	ensure_capacity(max_id)

	var d: Dictionary = UnitData.get_data(type_id)
	var base_arm := clampf(float(d.get("armor", 0.0)), 0.0, 0.9)
	var tc: Dictionary = TEAM_COLORS.get(team, TEAM_COLORS[0])
	var type_col: Color = d.get("color", tc["primary"]) as Color
	var prim_c: Color = (tc["primary"] as Color).lerp(type_col, 0.45)
	if team == 1:
		prim_c = prim_c.darkened(0.18)
	var sec_c: Color = tc["secondary"] as Color
	var prim_p := CharacterDNA.pack_rgba8(prim_c)
	var profile: Dictionary = _resolve_profile(type_id, d)

	# Pre-resolve byte arrays per slot so inner loop is pure integer math.
	var slot_byte_pools: Array = []
	for si in OutfitRegistry.SLOTS.size():
		var sname := OutfitRegistry.SLOTS[si]
		var pool_raw = profile.get(sname, [])
		var bytes := PackedInt32Array()
		if pool_raw is Array:
			for item in pool_raw:
				var oid := str(item).strip_edges()
				bytes.append(0 if oid.is_empty() else OutfitRegistry.slot_byte_for_outfit(oid))
		if bytes.is_empty():
			bytes.append(0)
		slot_byte_pools.append(bytes)

	for s in slots:
		var seed_v := CharacterDNA.make_seed(s)
		preset_id[s] = -1
		dna_seed[s] = seed_v
		base_unit_armor[s] = base_arm
		var scales := CharacterDNA.derive_scales(seed_v)
		scale_packed[s] = CharacterDNA.pack_scale(scales.x, scales.y)

		var packed := 0
		for si in OutfitRegistry.SLOTS.size():
			var pool: PackedInt32Array = slot_byte_pools[si]
			var pick := pool[0] if pool.size() == 1 else pool[CharacterDNA._mix_u32(seed_v ^ ((si + 71) * 0x45D9F3B)) % pool.size()]
			packed = OutfitRegistry.set_slot_byte(packed, si, pick)
		outfit_slots[s] = packed
		body_cull_mask[s] = OutfitRegistry.compute_hidden_body_mask(packed)
		var g_arm := OutfitRegistry.compute_total_armor(packed)
		initial_gear_armor[s] = g_arm
		current_gear_armor[s] = g_arm

		var skin_idx := CharacterDNA._mix_u32(seed_v ^ 0x1234567) % CharacterDNA.SKIN_PALETTE.size()
		var hair_idx := CharacterDNA._mix_u32(seed_v ^ 0x7654321) % CharacterDNA.HAIR_PALETTE.size()
		var wear := CharacterDNA._unit_float(seed_v, 305) * 0.45
		var c0 := s * COLOR_STRIDE
		color_packed[c0 + 0] = CharacterDNA.pack_rgba8(CharacterDNA.SKIN_PALETTE[skin_idx])
		color_packed[c0 + 1] = CharacterDNA.pack_rgba8(CharacterDNA.HAIR_PALETTE[hair_idx])
		color_packed[c0 + 2] = prim_p
		color_packed[c0 + 3] = CharacterDNA.pack_rgba8(Color(sec_c.r, sec_c.g, sec_c.b, wear))
		appearance_version[s] += 1


func _apply_preset_to_slot(unit_id: int, preset: Dictionary,
		fallback_prim: Color, fallback_sec: Color) -> void:
	preset_id[unit_id] = int(preset["preset_id"])
	if preset.has("dna_seed") and int(preset["dna_seed"]) > 0:
		dna_seed[unit_id] = int(preset["dna_seed"])
	var hs := float(preset.get("height_scale", 1.0))
	var bs := float(preset.get("build_scale", 1.0))
	scale_packed[unit_id] = CharacterDNA.pack_scale(hs, bs)

	var skin_c := CharacterDNA.parse_hex_color(str(preset.get("skin_tint", "")), Color(0.82, 0.65, 0.52))
	var hair_c := CharacterDNA.parse_hex_color(str(preset.get("hair_tint", "")), Color(0.11, 0.10, 0.09))
	var prim_c := CharacterDNA.parse_hex_color(str(preset.get("faction_primary", "")), fallback_prim)
	var sec_c := CharacterDNA.parse_hex_color(str(preset.get("faction_secondary", "")), fallback_sec)
	var scar_a := clampf(float(preset.get("scar_intensity", 0.0)), 0.0, 1.0)
	var c0 := unit_id * COLOR_STRIDE
	color_packed[c0 + 0] = CharacterDNA.pack_rgba8(skin_c)
	color_packed[c0 + 1] = CharacterDNA.pack_rgba8(hair_c)
	color_packed[c0 + 2] = CharacterDNA.pack_rgba8(prim_c)
	color_packed[c0 + 3] = CharacterDNA.pack_rgba8(Color(sec_c.r, sec_c.g, sec_c.b, scar_a))

	var packed := int(preset.get("packed_outfits", 0))
	if packed == 0 and preset.get("outfit_slots") is Dictionary:
		packed = OutfitRegistry.pack_slots(preset["outfit_slots"] as Dictionary)
	outfit_slots[unit_id] = packed
	body_cull_mask[unit_id] = OutfitRegistry.compute_hidden_body_mask(packed)
	var gear_arm := OutfitRegistry.compute_total_armor(packed)
	initial_gear_armor[unit_id] = gear_arm
	current_gear_armor[unit_id] = gear_arm
	appearance_version[unit_id] += 1


func _resolve_profile(type_id: String, unit_def: Dictionary) -> Dictionary:
	var prof = unit_def.get("appearance_profile", null)
	if prof is Dictionary and not (prof as Dictionary).is_empty():
		return prof as Dictionary
	if DEFAULT_PROFILES.has(type_id):
		return DEFAULT_PROFILES[type_id] as Dictionary
	return DEFAULT_PROFILES["sword"] as Dictionary


func _roll_outfits_for_type(type_id: String, unit_def: Dictionary, seed_v: int) -> int:
	var profile := _resolve_profile(type_id, unit_def)
	var packed := 0
	for si in OutfitRegistry.SLOTS.size():
		var sname := OutfitRegistry.SLOTS[si]
		var pool = profile.get(sname, [])
		if not (pool is Array) or (pool as Array).is_empty():
			continue
		var idx := CharacterDNA._mix_u32(seed_v ^ ((si + 71) * 0x45D9F3B)) % (pool as Array).size()
		var oid := str((pool as Array)[idx]).strip_edges()
		if not oid.is_empty():
			packed = OutfitRegistry.set_slot_byte(packed, si, OutfitRegistry.slot_byte_for_outfit(oid))
	return packed


# ---------------------------------------------------------------------------
# Live Scavenging & Mutable Inventory Hook
# ---------------------------------------------------------------------------

# Mutates ONLY the target slot byte in `outfit_slots[unit_id]` (preserving
# `dna_seed` biology), recomputes `body_cull_mask` and derived `armor_rating`,
# increments `appearance_version`, and emits `item_scavenged`.
func equip_scavenged_item(unit_id: int, slot: Variant, outfit_id: String) -> Dictionary:
	if unit_id < 0 or unit_id >= capacity:
		return {"ok": false, "reason": "invalid_unit_id"}
	OutfitRegistry.ensure_loaded()
	var s_idx := OutfitRegistry.slot_index_of(slot)
	if s_idx < 0:
		return {"ok": false, "reason": "invalid_slot"}

	var oid := outfit_id.strip_edges()
	var new_byte := 0
	if not oid.is_empty():
		var def := OutfitRegistry.get_outfit(oid)
		if def.is_empty():
			return {"ok": false, "reason": "unknown_outfit"}
		if int(def.get("slot_index", -1)) != s_idx:
			return {"ok": false, "reason": "slot_mismatch"}
		new_byte = OutfitRegistry.slot_byte_for_outfit(oid)

	var old_packed := outfit_slots[unit_id]
	var old_byte := OutfitRegistry.get_slot_byte(old_packed, s_idx)
	var old_oid := OutfitRegistry.outfit_id_for_slot_byte(s_idx, old_byte)
	var new_packed := OutfitRegistry.set_slot_byte(old_packed, s_idx, new_byte)
	outfit_slots[unit_id] = new_packed
	body_cull_mask[unit_id] = OutfitRegistry.compute_hidden_body_mask(new_packed)
	current_gear_armor[unit_id] = OutfitRegistry.compute_total_armor(new_packed)
	appearance_version[unit_id] += 1

	var armor_delta := get_armor_delta(unit_id)
	var armor_rating := get_armor_rating(unit_id)
	item_scavenged.emit(unit_id, s_idx, old_oid, oid, armor_delta)
	appearance_changed.emit(unit_id)
	return {
		"ok": true,
		"unit_id": unit_id,
		"slot_index": s_idx,
		"slot_name": OutfitRegistry.SLOTS[s_idx],
		"old_outfit_id": old_oid,
		"new_outfit_id": oid,
		"gear_armor_value": current_gear_armor[unit_id],
		"armor_delta": armor_delta,
		"armor_rating": armor_rating,
		"body_cull_mask": body_cull_mask[unit_id],
	}


# Copy-on-Write promotion of a live procedural soldier to a CharacterPreset.
func promote_to_custom_preset(unit_id: int, unit_type: String = "sword",
		display_name: String = "", persist: bool = false) -> Dictionary:
	if unit_id < 0 or unit_id >= capacity:
		return {}
	if preset_id[unit_id] >= 0:
		var existing := CharacterRegistry.get_by_id(preset_id[unit_id])
		if not existing.is_empty():
			return existing
	var c0 := unit_id * COLOR_STRIDE
	var preset := CharacterRegistry.fork_from_soldier(
		dna_seed[unit_id],
		outfit_slots[unit_id],
		CharacterDNA.unpack_rgba8(color_packed[c0 + 0]),
		CharacterDNA.unpack_rgba8(color_packed[c0 + 1]),
		CharacterDNA.unpack_rgba8(color_packed[c0 + 2]),
		CharacterDNA.unpack_rgba8(color_packed[c0 + 3]),
		unit_type,
		display_name,
		persist
	)
	preset_id[unit_id] = int(preset.get("preset_id", -1))
	appearance_version[unit_id] += 1
	appearance_changed.emit(unit_id)
	return preset


# ---------------------------------------------------------------------------
# Fast Read Accessors
# ---------------------------------------------------------------------------

func has_unit(unit_id: int) -> bool:
	return unit_id >= 0 and unit_id < capacity and appearance_version[unit_id] > 0


func get_slot_outfit_id(unit_id: int, slot: Variant) -> String:
	if unit_id < 0 or unit_id >= capacity:
		return ""
	var s_idx := OutfitRegistry.slot_index_of(slot)
	if s_idx < 0:
		return ""
	return OutfitRegistry.outfit_id_for_slot_byte(s_idx, OutfitRegistry.get_slot_byte(outfit_slots[unit_id], s_idx))


func get_equipped_outfits(unit_id: int) -> Dictionary:
	if unit_id < 0 or unit_id >= capacity:
		return {}
	return OutfitRegistry.unpack_slots(outfit_slots[unit_id])


func get_armor_delta(unit_id: int) -> float:
	if unit_id < 0 or unit_id >= capacity:
		return 0.0
	return (current_gear_armor[unit_id] - initial_gear_armor[unit_id]) / ARMOR_VALUE_SCALE


# Derived combat armor fraction [0.0..0.9] fed into hot combat without storing
# outfit strings on Unit or MegaArmySim.
func get_armor_rating(unit_id: int) -> float:
	if unit_id < 0 or unit_id >= capacity:
		return 0.0
	return clampf(base_unit_armor[unit_id] + get_armor_delta(unit_id), 0.0, 0.9)


func get_scales(unit_id: int) -> Vector2:
	if unit_id < 0 or unit_id >= capacity:
		return Vector2.ONE
	return CharacterDNA.unpack_scale(scale_packed[unit_id])


func get_colors(unit_id: int) -> Dictionary:
	if unit_id < 0 or unit_id >= capacity:
		return {
			"skin": Color(0.84, 0.67, 0.53),
			"hair": Color(0.12, 0.10, 0.09),
			"primary": Color(0.3, 0.5, 0.8),
			"secondary": Color(0.8, 0.7, 0.3),
			"wear": 0.1,
		}
	var c0 := unit_id * COLOR_STRIDE
	var sw := CharacterDNA.unpack_rgba8(color_packed[c0 + 3])
	return {
		"skin": CharacterDNA.unpack_rgba8(color_packed[c0 + 0]),
		"hair": CharacterDNA.unpack_rgba8(color_packed[c0 + 1]),
		"primary": CharacterDNA.unpack_rgba8(color_packed[c0 + 2]),
		"secondary": Color(sw.r, sw.g, sw.b, 1.0),
		"wear": sw.a,
	}


func get_display_name(unit_id: int, fallback_display: String = "") -> String:
	if unit_id >= 0 and unit_id < capacity and preset_id[unit_id] >= 0:
		var p := CharacterRegistry.get_by_id(preset_id[unit_id])
		if not p.is_empty():
			return str(p.get("display_name", fallback_display))
	return fallback_display
