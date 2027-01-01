extends Node

# Autoload singleton (registered in project.godot as "GameSetup").
#
# Carries the pre-battle choices made on the main menu into BattleManager:
#   * map_path  — which terrain database file to load for the battle
#   * team_comps[team] — Array of {"type": id, "count": n} entries; an empty
#     entry list means "use the built-in default layout" (keeps headless self
#     tests and quick launches deterministic).
#
# The menu scene writes here, then switches to main.tscn; BattleManager reads
# these values during its _ready().

const UnitData := preload("res://scripts/unit_data.gd")

const DEFAULT_MAP := "res://data/terrain.json"

var map_path := DEFAULT_MAP
var team_comps := {} # int team -> Array of {type, count}

func _init() -> void:
	# TW_MAP lets developers/self-tests force a specific battlefield without
	# going through the menu (e.g. TW_MAP=res://data/maps/highland_pass.json).
	var env_map := OS.get_environment("TW_MAP")
	if env_map != "":
		map_path = env_map


# Every map database shipped with the project plus maps provided by enabled mod
# packs (`res://mods/<pack>/maps/`, `user://mods/`, or `api.register_map()`).
func list_maps() -> Array:
	var ml := get_node_or_null("/root/ModLoader")
	if ml != null and ml.has_method("discover_maps"):
		return ml.discover_maps(DEFAULT_MAP)
	var out: Array = []
	out.append(_map_entry(DEFAULT_MAP))
	var dir := DirAccess.open("res://data/maps")
	if dir != null:
		for f in dir.get_files():
			if f.ends_with(".json"):
				out.append(_map_entry("res://data/maps/" + f))
	return out


func _map_entry(path: String) -> Dictionary:
	var display := path.get_file().trim_suffix(".json").capitalize()
	var cfg: Dictionary = {}
	var f := FileAccess.open(path, FileAccess.READ)
	if f != null:
		var parsed = JSON.parse_string(f.get_as_text())
		f.close()
		if parsed is Dictionary and parsed.has("name"):
			display = str(parsed["name"])
	return {"path": path, "name": display}


# Default army: every non-building unit type at `per_column` units each, in
# the standard order — identical to the legacy ARMY_LAYOUT behaviour.
func default_comp(per_column: int) -> Array:
	var out: Array = []
	for type_id in UnitData.TYPES.keys():
		if type_id == "building":
			continue
		out.append({"type": str(type_id), "count": per_column})
	return out


# Resolved composition for a team: menu choice when present, default otherwise.
func comp_for(team: int, per_column: int) -> Array:
	var comps: Array = []
	if team_comps.has(team):
		comps = team_comps[team] as Array
		if not comps.is_empty():
			return comps
	return default_comp(per_column)