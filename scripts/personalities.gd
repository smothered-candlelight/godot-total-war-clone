class_name Personalities
extends RefCounted

# ---------------------------------------------------------------------------
# 16 Personalities System (Phase 20).
#
# Loads the 16 MBTI-keyed personality profiles from `data/personalities.json`
# (with optional mod overlays). Each profile shapes:
#   * Action selection weights (light, heavy, dodge, block, parry)
#   * Duel challenge & acceptance probabilities
#   * Tactical retreat willingness during duels
#   * Morale resilience multiplier
#
# Display label respects `battle.personality_labels` ("mbti" default vs
# "tactical" archetype name).
# ---------------------------------------------------------------------------

const Settings := preload("res://scripts/settings.gd")

const ALL_IDS := [
	"ISTJ", "ISFJ", "INFJ", "INTJ",
	"ISTP", "ISFP", "INFP", "INTP",
	"ESTP", "ESFP", "ENFP", "ENTP",
	"ESTJ", "ESFJ", "ENFJ", "ENTJ",
]

static var PROFILES := {}
static var _loaded := false


static func ensure_loaded() -> void:
	if _loaded and not PROFILES.is_empty():
		return
	_loaded = true
	PROFILES.clear()
	var paths: Array = ["res://data/personalities.json", "res://mods/personalities.json"]
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		var loader = (ml as SceneTree).root.get_node_or_null("ModLoader")
		if loader != null and loader.has_method("json_paths"):
			paths = loader.json_paths("personalities.json")
	for p in paths:
		var f := FileAccess.open(str(p), FileAccess.READ)
		if f == null:
			continue
		var parsed = JSON.parse_string(f.get_as_text())
		f.close()
		if parsed is Dictionary:
			for k in parsed:
				PROFILES[str(k)] = parsed[k]
	if PROFILES.is_empty():
		for pid in ALL_IDS:
			PROFILES[pid] = {
				"tactical": pid,
				"weights": {"light": 1.0, "heavy": 1.0, "dodge": 1.0, "block": 1.0, "parry": 1.0},
				"duel_challenge": 0.25,
				"duel_accept": 0.6,
				"tactical_retreat": 0.35,
				"morale_resilience": 1.0,
			}


static func get_profile(pid: String) -> Dictionary:
	ensure_loaded()
	if PROFILES.has(pid):
		return PROFILES[pid] as Dictionary
	return PROFILES.get("ISTJ", {
		"tactical": "Stalwart",
		"weights": {"light": 1.0, "heavy": 1.0, "dodge": 1.0, "block": 1.0, "parry": 1.0},
		"duel_challenge": 0.2,
		"duel_accept": 0.5,
		"tactical_retreat": 0.3,
		"morale_resilience": 1.0,
	}) as Dictionary


static func index_of(pid: String) -> int:
	var idx := ALL_IDS.find(pid)
	return idx if idx >= 0 else 0


static func id_from_index(idx: int) -> String:
	return ALL_IDS[clampi(idx, 0, ALL_IDS.size() - 1)]


# Display label honoring the user's `battle.personality_labels` setting:
#   "mbti" (default) -> "ESTP"
#   "tactical"       -> "Vanguard"
#   "both"           -> "ESTP — Vanguard"
static func display_label(pid: String, mode_override: String = "") -> String:
	var prof := get_profile(pid)
	var mode := mode_override if not mode_override.is_empty() \
			else Settings.gets("battle.personality_labels", "mbti").strip_edges().to_lower()
	var tact := str(prof.get("tactical", pid))
	match mode:
		"tactical":
			return tact
		"both":
			return "%s (%s)" % [pid, tact]
		_:
			return pid


static func roll_for_type(type_id: String, seed_hint: int = -1) -> String:
	ensure_loaded()
	# Slight thematic bias per archetype while preserving all 16 personalities.
	var preferred: Array = []
	match type_id:
		"cavalry", "axemen":
			preferred = ["ESTP", "ENTJ", "ESFP", "ISTP", "ENFJ"]
		"pike", "spear":
			preferred = ["ISTJ", "ESTJ", "ISFJ", "ESFJ", "INFJ"]
		"archer", "javelin":
			preferred = ["INTJ", "INTP", "ISFP", "ISTP", "INFJ"]
		"paladin":
			preferred = ["ENFJ", "ESTJ", "ENTJ", "ISTJ", "INFJ"]
		_:
			preferred = ALL_IDS
	var r := randf() if seed_hint < 0 else fmod(absf(sin(float(seed_hint) * 12.9898) * 43758.5453), 1.0)
	if r < 0.45 and not preferred.is_empty():
		var idx := int(floorf(fmod(r * 100.0, float(preferred.size()))))
		return str(preferred[idx])
	var all_idx := randi() % ALL_IDS.size() if seed_hint < 0 else absi(seed_hint) % ALL_IDS.size()
	return ALL_IDS[all_idx]
