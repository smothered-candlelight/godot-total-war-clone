class_name ModAPI
extends RefCounted

# ---------------------------------------------------------------------------
# ModAPI (Phase 15) — Luanti-inspired registration & event surface passed to
# every mod pack's `mod_init(api)` entry point.
#
# Mods interact with the core engine through this facade rather than editing
# core scripts:
#   * Content registration: register_unit, register_terrain_type, register_map
#   * Behavior extension:   register_ability_effect, register_ai,
#                           register_victory_rule, set_hostile
#   * UI extension:         register_hud_button
#   * Lifecycle event bus:  register_hook ("battle_init", "unit_spawn",
#                           "before_damage", "after_damage", "unit_killed",
#                           "ability_used", "battle_tick", "battle_end")
# ---------------------------------------------------------------------------

const Settings := preload("res://scripts/settings.gd")
const Loc := preload("res://scripts/loc.gd")

var _loader = null # ModLoader autoload
var mod_id: String = ""
var mod_dir: String = ""


func _init(p_loader, p_mod_id: String = "", p_mod_dir: String = "") -> void:
	_loader = p_loader
	mod_id = p_mod_id
	mod_dir = p_mod_dir


func register_unit(type_id: String, definition: Dictionary) -> void:
	_loader.register_unit(type_id, definition, mod_id)


func register_outfit(outfit_id: String, definition: Dictionary) -> void:
	_loader.register_outfit(outfit_id, definition, mod_id)


func register_character(char_key: String, preset: Dictionary) -> void:
	_loader.register_character(char_key, preset, mod_id)


func register_animation(state_name: String, spec: Dictionary) -> void:
	_loader.register_animation(state_name, spec, mod_id)


func register_terrain_type(type_id: String, definition: Dictionary) -> void:
	_loader.register_terrain_type(type_id, definition, mod_id)


func register_map(path: String, display_name: String = "") -> void:
	var resolved := path
	if not resolved.begins_with("res://") and not resolved.begins_with("user://") \
			and not mod_dir.is_empty():
		resolved = mod_dir.path_join(path)
	_loader.register_map(resolved, display_name, mod_id)


func register_ability_effect(effect_key: String, handler: Callable) -> void:
	_loader.register_ability_effect(effect_key, handler, mod_id)


func register_ai(ai_id: String, handler: Callable) -> void:
	_loader.register_ai(ai_id, handler, mod_id)


func register_victory_rule(rule_id: String, handler: Callable) -> void:
	_loader.register_victory_rule(rule_id, handler, mod_id)


func register_hud_button(spec: Dictionary) -> void:
	_loader.register_hud_button(spec, mod_id)


func set_hostile(team_a: int, team_b: int, hostile: bool) -> void:
	_loader.set_hostile(team_a, team_b, hostile)


func register_hook(event_name: String, handler: Callable, priority: int = 0) -> void:
	_loader.register_hook(event_name, handler, priority, mod_id)


func register_setting(spec: Dictionary) -> void:
	_loader.register_setting(spec, mod_id)


func get_setting(path: String, fallback: Variant = null) -> Variant:
	if fallback is bool:
		return Settings.getb(path, fallback)
	if fallback is int:
		return Settings.geti(path, fallback)
	if fallback is float:
		return Settings.getf(path, fallback)
	if fallback is Array:
		return Settings.getarr(path, fallback)
	return Settings.gets(path, str(fallback))


func t(key: String, args: Array = []) -> String:
	return Loc.t(key, args)
