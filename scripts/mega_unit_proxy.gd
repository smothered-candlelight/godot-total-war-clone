class_name MegaUnitProxy
extends RefCounted

# ---------------------------------------------------------------------------
# Lightweight on-demand duck-typed Unit view for Node-less MegaArmySim slots
# (Phase 22). Allows UnitStatsPanel, SquadManager, and ID-based Mod Hooks to
# inspect any soldier out of 10,000–30,000 without allocating SceneTree Nodes.
# ---------------------------------------------------------------------------

const UnitData := preload("res://scripts/unit_data.gd")
const Personalities := preload("res://scripts/personalities.gd")

var sim = null # MegaArmySim
var slot: int = -1

var sim_index: int:
	get: return slot

var type_id: String:
	get: return sim.get_unit_type_id(slot) if sim != null else "sword"

var team: int:
	get: return sim.get_unit_team(slot) if sim != null else 0

var squad_id: int:
	get: return sim.get_unit_squad(slot) if sim != null else -1

var is_building: bool:
	get: return sim.is_unit_building(slot) if sim != null else false

var dead: bool:
	get: return sim.is_unit_dead(slot) if sim != null else true

var routed: bool:
	get: return sim.is_unit_routed(slot) if sim != null else false

var selected: bool:
	get: return sim.is_unit_selected(slot) if sim != null else false

var hp: float:
	get: return sim.get_unit_hp(slot) if sim != null else 0.0

var max_hp: float:
	get: return sim.get_unit_max_hp(slot) if sim != null else 100.0

var morale: float:
	get: return sim.get_unit_morale(slot) if sim != null else 100.0

var personality_id: String:
	get: return sim.get_unit_personality(slot) if sim != null else "ISTJ"

var combat_action: int:
	get: return sim.get_unit_action(slot) if sim != null else 0

var combat_phase: int:
	get: return sim.get_unit_phase(slot) if sim != null else 0

var global_position: Vector3:
	get: return sim.get_unit_pos(slot) if sim != null else Vector3.ZERO

var volley_mode: bool:
	get: return sim.is_unit_volley(slot) if sim != null else false

var snipe_mode: bool:
	get: return sim.is_unit_snipe(slot) if sim != null else false

var ammo_left: int:
	get: return -1

var buffs: Dictionary:
	get: return {}

var _clock: float = 0.0
var duel_partner = null
var custom_display_name: String = ""

func get_display_name() -> String:
	if not custom_display_name.is_empty():
		return custom_display_name
	return str(UnitData.get_data(type_id).get("display", type_id))

var _fighting: bool:
	get: return combat_action != 0

var body_size: Vector3:
	get:
		var d: Dictionary = UnitData.get_data(type_id)
		var bs = d.get("body_size", [1.6, 1.4, 1.6])
		if bs is Array and bs.size() >= 3:
			return Vector3(float(bs[0]), float(bs[1]), float(bs[2]))
		return Vector3(1.6, 1.4, 1.6)


func _init(p_sim = null, p_slot: int = -1) -> void:
	sim = p_sim
	slot = p_slot


func effective_armor() -> float:
	if sim != null and sim.has_method("get_unit_armor"):
		return float(sim.get_unit_armor(slot))
	var d: Dictionary = UnitData.get_data(type_id)
	return float(d.get("armor", 0.0))


func effective_speed() -> float:
	var d: Dictionary = UnitData.get_data(type_id)
	return float(d.get("speed", 5.0))


func move_speed_now() -> float:
	return effective_speed()


func swing_efficiency() -> float:
	return sim.get_unit_swing_efficiency(slot) if sim != null else 1.0


func abilities() -> Array:
	var d: Dictionary = UnitData.get_data(type_id)
	var a = d.get("abilities", [])
	return a if a is Array else []


func ability_cooldown_left(_ab: Dictionary) -> float:
	return 0.0


func can_use_ability(_ab: Dictionary) -> bool:
	return false


func use_ability(_ab: Dictionary) -> bool:
	return false


func is_active() -> bool:
	return sim != null and slot >= 0 and slot < sim.count and not dead
