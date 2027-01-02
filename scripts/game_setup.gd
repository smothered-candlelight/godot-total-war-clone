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

const MAP_SIZES := [
	{"id": "small",    "label": "Small (0.75×)",    "scale": 0.75, "unit_cap": 60},
	{"id": "standard", "label": "Standard (1×)",    "scale": 1.0,  "unit_cap": 120},
	{"id": "large",    "label": "Large (1.5×)",     "scale": 1.5,  "unit_cap": 300},
	{"id": "huge",     "label": "Huge (2.5×)",      "scale": 2.5,  "unit_cap": 1000},
	{"id": "epic",     "label": "Epic (4×)",        "scale": 4.0,  "unit_cap": 5000},
	{"id": "colossal", "label": "Colossal (6×)",    "scale": 6.0,  "unit_cap": 15000},
	{"id": "titanic",  "label": "Titanic (12×)",    "scale": 12.0, "unit_cap": 100000},
]

const DURATION_PRESETS := [
	{"label": "10 min (Short)",    "minutes": 10.0},
	{"label": "12 min (Standard)", "minutes": 12.0},
	{"label": "15 min (Long)",     "minutes": 15.0},
	{"label": "20 min (Extended)", "minutes": 20.0},
	{"label": "Unlimited",         "minutes": 0.0},
]

var map_path := DEFAULT_MAP
var map_size_id := "standard"
var nightfall_minutes := 12.0
var team_comps := {} # int team -> Array of {type, count}
var team_commanders := {0: -1, 1: -1} # int team -> CharacterRegistry preset_id (-1 = none)
var creator_return_scene := "res://menu/main_menu.tscn"
var creator_initial_preset_id := -1 # -1 = default first, -2 = start new custom character, >= 0 = specific preset_id


func map_size_entry(size_id: String = "") -> Dictionary:
	var target := map_size_id if size_id.is_empty() else size_id
	for entry in MAP_SIZES:
		if str(entry["id"]) == target:
			return entry
	return MAP_SIZES[1]


func map_size_scale(size_id: String = "") -> float:
	return float(map_size_entry(size_id)["scale"])


# Map-size-scaled total army unit cap per team. Scales cleanly with the chosen
# map size tier (and also accounts for custom maps with larger base map_half).
func army_unit_cap(size_id: String = "", p_map_path: String = "") -> int:
	var base_cap := int(map_size_entry(size_id)["unit_cap"])
	var mp := map_path if p_map_path.is_empty() else p_map_path
	var f := FileAccess.open(mp, FileAccess.READ)
	if f != null:
		var parsed = JSON.parse_string(f.get_as_text())
		f.close()
		if parsed is Dictionary:
			var mh := float(parsed.get("map_half", 80.0))
			if mh > 80.0:
				var area_mult := (mh / 80.0) * (mh / 80.0)
				base_cap = maxi(base_cap, int(roundf(120.0 * area_mult * map_size_scale(size_id))))
	return maxi(base_cap, 24)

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