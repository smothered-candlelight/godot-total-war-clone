class_name UnitData
extends RefCounted

# Central registry of unit archetypes. One entry per type.
# Fields:
#   display    - name shown above the blob
#   color      - blob color
#   max_hp     - squad hit points (blob = one squad)
#   atk        - base melee/ranged attack per hit
#   atk_rate   - attacks per second (default 1.0)
#   atk_range  - weapon range in meters (melee = contact distance)
#   ranged     - true if this unit attacks from a distance
#   speed      - movement speed m/s
#   bonus      - Dictionary of {enemy_type_id: damage multiplier}
#   ammo       - optional shots per spawn (ranged units)
# --- Phase 12 defensive/combat attributes (all optional, see defaults below) --
#   armor           - fraction 0..0.9 of incoming damage negated
#   armor_piercing  - fraction of the DEFENDER's armor this type ignores
#   block           - chance 0..0.9 to soften a melee blow by block_reduction
#   block_reduction - fraction (default 0.4) applied when block triggers
#   dodge           - chance 0..0.9 to avoid an incoming hit entirely
#   parry           - chance 0..0.9 (melee only) to halve the blow instead
#   building_damage - damage multiplier vs buildings (siege)
#   charge_bonus    - melee damage multiplier while charging (moving recently)
#   morale          - starting morale 0..100; erosion/routing see unit.gd
#   abilities       - Array of {id, name?, cooldown, effect:{atk_mult|speed_mult|
#                    armor_add (with duration) or morale_restore|heal}}
#   body_size       - [width, height, depth] metres. Scales the 3D box model
#                    and derives the unit's collision footprint (plus a small
#                    clearance): cavalry get big rectangular mounts, foot
#                    soldiers stay compact. Defaults to [1.6, 1.4, 1.6].

# static var (not const) so JSON overlays can add/replace entries.
static var TYPES := {
	"archer": {
		"display": "Archers",
		"color": Color(1.0, 0.6, 0.1),
		"max_hp": 80,
		"atk": 12,
		"atk_range": 40.0,
		"ranged": true,
		"speed": 6.0,
		"bonus": {"cavalry": 2.0},
	},
	"sword": {
		"display": "Sword Infantry",
		"color": Color(0.2, 0.8, 0.3),
		"max_hp": 100,
		"atk": 10,
		"atk_range": 2.6,
		"ranged": false,
		"speed": 5.0,
		"bonus": {},
	},
	"spear": {
		"display": "Spear Infantry",
		"color": Color(0.2, 0.45, 0.9),
		"max_hp": 100,
		"atk": 9,
		"atk_range": 3.0,
		"ranged": false,
		"speed": 5.0,
		"bonus": {"cavalry": 2.0},
	},
	"pike": {
		"display": "Pike Infantry",
		"color": Color(0.6, 0.25, 0.8),
		"max_hp": 120,
		"atk": 7,
		"atk_range": 3.4,
		"ranged": false,
		"speed": 3.5,
		"bonus": {"cavalry": 2.5},
	},
	"cavalry": {
		"display": "Cavalry",
		"color": Color(0.9, 0.15, 0.15),
		"max_hp": 90,
		"atk": 12,
		"atk_range": 2.8,
		"ranged": false,
		"speed": 12.0,
		"bonus": {"archer": 2.0},
	},
}

# ---------------------------------------------------------------------------
# Modding overlays (see MODDING.md).
#
# Built-in TYPES above are the defaults. At first use, JSON files are merged
# on top so modders can tune or add units WITHOUT touching this script:
#   res://data/units.json  - shipped baseline (editable)
#   res://mods/units.json  - optional user/mod pack overlay
# New type ids are accepted too; BattleManager will auto-column them.
# ---------------------------------------------------------------------------

static var _overlays_applied := false
static var _base_types_snapshot := {}

static func _mod_loader():
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		return (ml as SceneTree).root.get_node_or_null("ModLoader")
	return null

static func ensure_overlays() -> void:
	if _base_types_snapshot.is_empty():
		_base_types_snapshot = TYPES.duplicate(true)
	if _overlays_applied:
		return
	_overlays_applied = true
	var paths: Array = ["res://data/units.json", "res://mods/units.json"]
	var ml = _mod_loader()
	if ml != null and ml.has_method("json_paths"):
		paths = ml.json_paths("units.json")
	for path in paths:
		var f := FileAccess.open(str(path), FileAccess.READ)
		if f == null:
			continue
		var text := f.get_as_text()
		f.close()
		var parsed = JSON.parse_string(text)
		if not (parsed is Dictionary):
			print("[UnitData] WARNING: %s is not a valid JSON object; skipped" % path)
			continue
		for type_id in parsed:
			_apply_overlay(str(type_id), parsed[type_id])

# Reset to built-in defaults and re-merge all currently active mod overlays
# (called by ModLoader when the player changes enabled mods or load order).
# Note: named `reload_overlays` (not `reload`) so it never shadows `Script.reload()`.
static func reload_overlays() -> void:
	if _base_types_snapshot.is_empty():
		_base_types_snapshot = TYPES.duplicate(true)
	TYPES = _base_types_snapshot.duplicate(true)
	_overlays_applied = false
	ensure_overlays()

# Programmatic registration / override for scripted mods (ModAPI.register_unit).
static func register_type(type_id: String, definition: Dictionary) -> void:
	ensure_overlays()
	_apply_overlay(type_id, definition)

static func _apply_overlay(type_id: String, overlay) -> void:
	if not (overlay is Dictionary):
		return
	var base: Dictionary = {}
	if TYPES.has(type_id):
		base = TYPES[type_id].duplicate(true)
	for key in overlay:
		if key == "color":
			var c = overlay[key]
			if (c is Array) and c.size() == 3:
				base["color"] = Color(float(c[0]), float(c[1]), float(c[2]))
		elif key == "bonus":
			if overlay[key] is Dictionary:
				var b: Dictionary = base.get("bonus", {})
				for k in overlay[key]:
					b[str(k)] = float(overlay[key][k])
				base["bonus"] = b
		else:
			base[key] = overlay[key]
	TYPES[type_id] = base

# Multiplier applied when `attacker_type` attacks `defender_type`.
static func damage_multiplier(attacker_type: String, defender_type: String) -> float:
	var data: Dictionary = get_data(attacker_type)
	var bonus: Dictionary = data.get("bonus", {})
	return float(bonus.get(defender_type, 1.0))

static func get_data(type_id: String) -> Dictionary:
	ensure_overlays()
	if TYPES.has(type_id):
		return TYPES[type_id]
	# Unknown type: fall back to a sensible melee default so a bad mod
	# reference degrades gracefully instead of crashing the battle.
	print("[UnitData] WARNING: unknown unit type '%s'; using fallback" % type_id)
	var fallback: Dictionary = {
		"display": type_id.capitalize(),
		"color": Color(0.8, 0.8, 0.8),
		"max_hp": 100, "atk": 10, "atk_rate": 1.0, "atk_range": 2.6,
		"ranged": false, "speed": 5.0, "bonus": {},
		"armor": 0.0, "armor_piercing": 0.0, "block": 0.0, "dodge": 0.0,
		"parry": 0.0, "building_damage": 1.0, "charge_bonus": 1.0, "morale": 100.0,
		"body_size": [1.6, 1.4, 1.6],
	}
	TYPES[type_id] = fallback
	return fallback