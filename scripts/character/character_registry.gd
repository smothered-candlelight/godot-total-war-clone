class_name CharacterRegistry
extends RefCounted

# ---------------------------------------------------------------------------
# Named Historical & Custom Character Preset Registry (Milestone 1).
#
# Merges:
#   1. `res://data/characters.json` + enabled mod pack `characters.json` overlays
#   2. Player-created / Copy-on-Write presets in `user://custom_characters.json`
#      (skipped under `TW_SELFTEST=1` so automated tests stay deterministic)
#
# Supports both:
#   * Parametric GNM presets (`gnm_weights`, `skin_tint`, `outfit_slots`, etc.)
#   * Bespoke sculpted overrides (`custom_mesh_override`, `lod2_mesh_override`)
#     skinned to the same 64-joint GNM humanoid skeleton.
# ---------------------------------------------------------------------------

const CharacterDNA := preload("res://scripts/character/character_dna.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")

const USER_CHARACTERS_PATH := "user://custom_characters.json"
const CUSTOM_PRESET_ID_START := 1000

static var PRESETS_BY_KEY := {} # char_key (String) -> normalized preset Dict
static var PRESETS_BY_ID := {}  # preset_id (int) -> normalized preset Dict
static var _custom_keys := {}   # char_key -> true (persisted to user://)
static var _next_custom_id := CUSTOM_PRESET_ID_START
static var _loaded := false


static func _mod_loader():
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		return (ml as SceneTree).root.get_node_or_null("ModLoader")
	return null


static func ensure_loaded() -> void:
	if _loaded:
		return
	_loaded = true
	PRESETS_BY_KEY.clear()
	PRESETS_BY_ID.clear()
	_custom_keys.clear()
	_next_custom_id = CUSTOM_PRESET_ID_START
	OutfitRegistry.ensure_loaded()

	var paths: Array = ["res://data/characters.json", "res://mods/characters.json"]
	var ml = _mod_loader()
	if ml != null and ml.has_method("json_paths"):
		paths = ml.json_paths("characters.json")
	for path in paths:
		_load_file(str(path), false)

	if OS.get_environment("TW_SELFTEST") == "" and FileAccess.file_exists(USER_CHARACTERS_PATH):
		_load_file(USER_CHARACTERS_PATH, true)


static func reload_overlays() -> void:
	_loaded = false
	ensure_loaded()


static func _load_file(path: String, is_custom: bool) -> void:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return
	var parsed = JSON.parse_string(f.get_as_text())
	f.close()
	if not (parsed is Dictionary):
		print("[CharacterRegistry] WARNING: %s is not a valid JSON object; skipped" % path)
		return
	var keys := (parsed as Dictionary).keys()
	keys.sort()
	for k in keys:
		if parsed[k] is Dictionary:
			_merge_preset(str(k), parsed[k] as Dictionary, is_custom)


static func register_character(char_key: String, preset_dict: Dictionary, is_custom: bool = false) -> Dictionary:
	ensure_loaded()
	return _merge_preset(char_key, preset_dict, is_custom)


static func _merge_preset(char_key: String, raw: Dictionary, is_custom: bool) -> Dictionary:
	var key := char_key.strip_edges()
	if key.is_empty():
		return {}
	var base: Dictionary = PRESETS_BY_KEY.get(key, {}).duplicate(true)
	for k in raw:
		if k == "gnm_weights" and raw[k] is Dictionary:
			var merged_w: Dictionary = base.get("gnm_weights", {}).duplicate(true)
			for wk in raw[k]:
				merged_w[str(wk)] = clampf(float(raw[k][wk]), 0.0, 1.0)
			base["gnm_weights"] = merged_w
		elif k == "gnm_full_weights" and raw[k] is Dictionary:
			var merged_fw: Dictionary = base.get("gnm_full_weights", {}).duplicate(true)
			for fwk in raw[k]:
				var v := clampf(float(raw[k][fwk]), -4.0, 4.0)
				if absf(v) > 0.0005:
					merged_fw[str(fwk)] = v
				else:
					merged_fw.erase(str(fwk))
			base["gnm_full_weights"] = merged_fw
		elif k == "outfit_slots" and raw[k] is Dictionary:
			var merged_o: Dictionary = base.get("outfit_slots", {}).duplicate(true)
			for ok in raw[k]:
				merged_o[str(ok)] = str(raw[k][ok]).strip_edges()
			base["outfit_slots"] = merged_o
		else:
			base[str(k)] = raw[k]

	var pid := int(base.get("preset_id", -1))
	if pid < 0:
		pid = _allocate_custom_id()
	base["preset_id"] = pid
	if pid >= _next_custom_id:
		_next_custom_id = pid + 1

	base["key"] = key
	base["display_name"] = str(base.get("display_name", key.replace("_", " ").capitalize()))
	base["unit_type"] = str(base.get("unit_type", "sword")).strip_edges().to_lower()
	var g_norm := str(base.get("gender", "neutral")).strip_edges().to_lower()
	if not (g_norm in ["male", "female", "neutral"]):
		g_norm = "neutral"
	base["gender"] = g_norm
	base["custom_mesh_override"] = str(base.get("custom_mesh_override", "")).strip_edges()
	base["lod2_mesh_override"] = str(base.get("lod2_mesh_override", "")).strip_edges()
	if not (base.get("gnm_weights") is Dictionary):
		base["gnm_weights"] = {}
	if not (base.get("gnm_full_weights") is Dictionary):
		base["gnm_full_weights"] = {}
	base["morph_backend"] = str(base.get("morph_backend", "")).strip_edges().to_lower()
	if not (base.get("outfit_slots") is Dictionary):
		base["outfit_slots"] = {}
	base["skin_tint"] = str(base.get("skin_tint", "#D2A684"))
	base["hair_tint"] = str(base.get("hair_tint", "#1C1A18"))
	base["faction_primary"] = str(base.get("faction_primary", "#2B5E9E"))
	base["faction_secondary"] = str(base.get("faction_secondary", "#D4AF37"))
	base["scar_intensity"] = clampf(float(base.get("scar_intensity", 0.0)), 0.0, 1.0)
	base["is_custom"] = is_custom or bool(base.get("is_custom", false))
	base["packed_outfits"] = OutfitRegistry.pack_slots(base["outfit_slots"] as Dictionary)

	var gw: Dictionary = base["gnm_weights"] as Dictionary
	var h_w := float(gw.get("height", 0.5))
	var b_w := float(gw.get("build", 0.5))
	base["height_scale"] = clampf(float(base.get("height_scale", lerpf(0.91, 1.11, h_w))), 0.5, 1.5)
	base["build_scale"] = clampf(float(base.get("build_scale", lerpf(0.88, 1.14, b_w))), 0.5, 1.5)

	PRESETS_BY_KEY[key] = base
	PRESETS_BY_ID[pid] = base
	if bool(base["is_custom"]):
		_custom_keys[key] = true
	return base


static func _allocate_custom_id() -> int:
	while PRESETS_BY_ID.has(_next_custom_id):
		_next_custom_id += 1
	var out := _next_custom_id
	_next_custom_id += 1
	return out


static func get_by_id(preset_id: int) -> Dictionary:
	ensure_loaded()
	if preset_id < 0:
		return {}
	return PRESETS_BY_ID.get(preset_id, {}) as Dictionary


static func get_by_key(char_key: String) -> Dictionary:
	ensure_loaded()
	return PRESETS_BY_KEY.get(char_key, {}) as Dictionary


static func list_presets(include_custom: bool = true) -> Array[Dictionary]:
	ensure_loaded()
	var out: Array[Dictionary] = []
	var ids := PRESETS_BY_ID.keys()
	ids.sort()
	for id_v in ids:
		var p: Dictionary = PRESETS_BY_ID[id_v]
		if not include_custom and bool(p.get("is_custom", false)):
			continue
		out.append(p)
	return out


# Copy-on-Write: promote any procedural soldier (or clone an existing preset)
# into a brand-new editable `CharacterPreset` with a fresh `preset_id`.
static func fork_from_soldier(dna_seed: int, packed_outfits: int,
		skin_color: Color, hair_color: Color, primary_color: Color, secondary_color: Color,
		unit_type: String = "sword", display_name: String = "",
		persist: bool = false) -> Dictionary:
	ensure_loaded()
	var dna := CharacterDNA.generate(dna_seed)
	var pid := _allocate_custom_id()
	var key := "custom_%d" % pid
	var label := display_name.strip_edges()
	if label.is_empty():
		label = "Custom Character #%d" % pid
	var raw := {
		"preset_id": pid,
		"display_name": label,
		"unit_type": unit_type,
		"dna_seed": dna_seed,
		"custom_mesh_override": "",
		"lod2_mesh_override": "",
		"gnm_weights": (dna["gnm_weights"] as Dictionary).duplicate(true),
		"height_scale": float(dna["height_scale"]),
		"build_scale": float(dna["build_scale"]),
		"skin_tint": "#" + skin_color.to_html(false),
		"hair_tint": "#" + hair_color.to_html(false),
		"faction_primary": "#" + primary_color.to_html(false),
		"faction_secondary": "#" + secondary_color.to_html(false),
		"scar_intensity": 0.0,
		"outfit_slots": OutfitRegistry.unpack_slots(packed_outfits),
		"is_custom": true,
	}
	var merged := _merge_preset(key, raw, true)
	if persist:
		save_custom_characters()
	return merged


static func save_custom_preset(preset: Dictionary, persist: bool = true) -> Dictionary:
	ensure_loaded()
	var key := str(preset.get("key", "")).strip_edges()
	var pid := int(preset.get("preset_id", -1))
	if key.is_empty():
		if pid < 0:
			pid = _allocate_custom_id()
		key = "custom_%d" % pid
	var copy := preset.duplicate(true)
	copy["preset_id"] = pid if pid >= 0 else _allocate_custom_id()
	copy["is_custom"] = true
	var merged := _merge_preset(key, copy, true)
	if persist:
		save_custom_characters()
	return merged


static func delete_custom_preset(preset_id: int, persist: bool = true) -> bool:
	ensure_loaded()
	if not PRESETS_BY_ID.has(preset_id):
		return false
	var p: Dictionary = PRESETS_BY_ID[preset_id]
	if not bool(p.get("is_custom", false)):
		return false
	var key := str(p.get("key", ""))
	PRESETS_BY_ID.erase(preset_id)
	PRESETS_BY_KEY.erase(key)
	_custom_keys.erase(key)
	if persist:
		save_custom_characters()
	return true


static func save_custom_characters(path: String = USER_CHARACTERS_PATH) -> bool:
	if path == USER_CHARACTERS_PATH and OS.get_environment("TW_SELFTEST") != "":
		return true
	var payload := {}
	for key in _custom_keys.keys():
		if not PRESETS_BY_KEY.has(key):
			continue
		var p: Dictionary = PRESETS_BY_KEY[key]
		payload[key] = _serialize_preset(p)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		print("[CharacterRegistry] WARNING: failed to save custom characters to %s" % path)
		return false
	f.store_string(JSON.stringify(payload, "  ") + "\n")
	f.close()
	return true


static func load_custom_characters_from(path: String) -> int:
	ensure_loaded()
	var before := _custom_keys.size()
	_load_file(path, true)
	return _custom_keys.size() - before


static func _serialize_preset(p: Dictionary) -> Dictionary:
	var out := {
		"preset_id": int(p.get("preset_id", 1000)),
		"display_name": str(p.get("display_name", "")),
		"unit_type": str(p.get("unit_type", "sword")),
		"gender": str(p.get("gender", "neutral")),
		"morph_backend": str(p.get("morph_backend", "")),
		"custom_mesh_override": str(p.get("custom_mesh_override", "")),
		"lod2_mesh_override": str(p.get("lod2_mesh_override", "")),
		"gnm_weights": (p.get("gnm_weights", {}) as Dictionary).duplicate(true),
		"gnm_full_weights": (p.get("gnm_full_weights", {}) as Dictionary).duplicate(true) if p.get("gnm_full_weights") is Dictionary else {},
		"height_scale": snappedf(float(p.get("height_scale", 1.0)), 0.001),
		"build_scale": snappedf(float(p.get("build_scale", 1.0)), 0.001),
		"skin_tint": str(p.get("skin_tint", "#D2A684")),
		"hair_tint": str(p.get("hair_tint", "#1C1A18")),
		"faction_primary": str(p.get("faction_primary", "#2B5E9E")),
		"faction_secondary": str(p.get("faction_secondary", "#D4AF37")),
		"scar_intensity": snappedf(float(p.get("scar_intensity", 0.0)), 0.001),
		"outfit_slots": (p.get("outfit_slots", {}) as Dictionary).duplicate(true),
	}
	return out
