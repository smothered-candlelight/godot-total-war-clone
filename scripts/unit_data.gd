class_name UnitData
extends RefCounted

# Central registry of unit archetypes. One entry per type.
# Fields:
#   display    - name shown above the blob
#   color      - blob color
#   max_hp     - squad hit points (blob = one squad)
#   atk        - base melee/ranged attack per tick
#   atk_range  - weapon range in meters (melee = contact distance)
#   ranged     - true if this unit attacks from a distance
#   speed      - movement speed m/s
#   bonus      - Dictionary of {enemy_type_id: damage multiplier}

const TYPES := {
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

# Multiplier applied when `attacker_type` attacks `defender_type`.
static func damage_multiplier(attacker_type: String, defender_type: String) -> float:
	var data: Dictionary = TYPES[attacker_type]
	var bonus: Dictionary = data.get("bonus", {})
	return float(bonus.get(defender_type, 1.0))

static func get_data(type_id: String) -> Dictionary:
	return TYPES[type_id]