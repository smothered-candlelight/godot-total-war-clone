extends Node

# ---------------------------------------------------------------------------
# ModLoader autoload (Phase 15) — Luanti-inspired mod pack loader, registry,
# and lifecycle event bus.
#
# Registered FIRST in project.godot so mod packs are discovered, mounted, and
# dependency-sorted before GameWorld, GameSetup, Settings, Loc, or UnitData
# load their JSON data.
#
# Discovery roots (in precedence order):
#   1. `res://data/<file>`          — base game data
#   2. `res://mods/<pack>/<file>`   — shipped/local mod packs (with mod.json)
#   3. `user://mods/<pack>/<file>`  — user-installed mod packs & .pck archives
#   4. `res://mods/<file>`          — legacy flat overlay (e.g. mods/units.json)
#   5. `user://mods/<file>`         — user flat personal overlay
#
# Each mod pack folder may include a `mod.json` manifest:
#   { "id", "name", "version", "enabled", "load_order", "depends", "entry_script" }
# Enabled packs with an `entry_script` (e.g. `init.gd`) have `mod_init(api)`
# invoked with a `ModAPI` instance.
# ---------------------------------------------------------------------------

const ModAPI := preload("res://scripts/mod_api.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")

const MOD_ROOTS := ["res://mods", "user://mods"]

# Static mirror of active instance so RefCounted classes (UnitData, Settings,
# Loc) can query mod paths without requiring a SceneTree reference.
static var instance = null

var loaded_mods: Array = [] # ordered Array of manifest Dictionaries
var _mods_by_id := {} # mod_id -> manifest Dictionary
var _script_instances: Array = [] # keep loaded mod script instances alive

# Registries populated by scripted mods via ModAPI
var _hooks := {} # event_name -> Array[{fn: Callable, priority: int, tag: String}]
var _ability_effects := {} # effect_key -> {fn: Callable, tag: String}
var _ai_handlers := {} # ai_id -> {fn: Callable, tag: String}
var _victory_rules := {} # rule_id -> {fn: Callable, tag: String}
var _hud_buttons: Array = [] # Array[{id, label, tooltip, callback, tag}]
var _extra_maps: Array = [] # Array[{path, name, tag}]
var _extra_terrain_types := {} # type_id -> {def: Dictionary, tag: String}
var _diplomacy := {} # "a:b" -> bool (empty => fast default team_a != team_b)
var active_victory_rule: String = "" # optional override for the active battle

var _initialized := false


func _init() -> void:
	instance = self


func _ready() -> void:
	ensure_initialized()


func ensure_initialized() -> void:
	if _initialized:
		return
	_initialized = true
	_mount_user_pcks()
	discover_and_load_mods()


# Mount optional .pck/.zip mod packs placed in user://mods/ so players can drop
# compiled Godot mod packs alongside their save data without rebuilding.
func _mount_user_pcks() -> void:
	var dir := DirAccess.open("user://mods")
	if dir == null:
		return
	var files := Array(dir.get_files())
	files.sort()
	for f_raw in files:
		var f := str(f_raw)
		if f.ends_with(".pck") or f.ends_with(".zip"):
			var full: String = "user://mods/" + f
			var ok := ProjectSettings.load_resource_pack(full, false)
			print("[ModLoader] resource pack %s -> %s" % [full, "loaded" if ok else "failed"])


func discover_and_load_mods() -> void:
	loaded_mods.clear()
	_mods_by_id.clear()
	_script_instances.clear()

	var raw_by_id := {}
	for root in MOD_ROOTS:
		var dir := DirAccess.open(root)
		if dir == null:
			continue
		var subdirs := Array(dir.get_directories())
		subdirs.sort()
		for sub_raw in subdirs:
			var sub := str(sub_raw)
			var mod_dir := "%s/%s" % [root, sub]
			var manifest_path := mod_dir + "/mod.json"
			if not FileAccess.file_exists(manifest_path):
				continue
			var m := _read_manifest(manifest_path, sub, mod_dir)
			if m.is_empty() or not bool(m.get("enabled", true)):
				continue
			# Later root (user://mods) overrides earlier root (res://mods) on same id.
			raw_by_id[str(m["id"])] = m

	var ordered := _resolve_load_order(raw_by_id)
	for m in ordered:
		loaded_mods.append(m)
		_mods_by_id[str(m["id"])] = m
		_run_mod_entry_script(m)
	if not loaded_mods.is_empty():
		var names: Array = []
		for m in loaded_mods:
			names.append("%s (%s)" % [str(m["id"]), str(m.get("version", "0.0.0"))])
		print("[ModLoader] active mod packs: ", ", ".join(names))


static func _read_manifest(path: String, fallback_id: String, mod_dir: String) -> Dictionary:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var parsed = JSON.parse_string(f.get_as_text())
	f.close()
	if not (parsed is Dictionary):
		print("[ModLoader] WARNING: %s is not a valid JSON object; skipped" % path)
		return {}
	var d: Dictionary = (parsed as Dictionary).duplicate(true)
	if not d.has("id") or str(d["id"]).strip_edges().is_empty():
		d["id"] = fallback_id
	d["id"] = str(d["id"]).strip_edges()
	d["dir"] = mod_dir
	if not d.has("enabled"):
		d["enabled"] = true
	if not d.has("load_order"):
		d["load_order"] = 100
	if not d.has("depends") or not (d["depends"] is Array):
		d["depends"] = []
	return d


# Topological sort respecting `depends`, breaking ties by (`load_order`, `id`).
# Mods with missing or cyclic dependencies warn and are skipped gracefully.
static func _resolve_load_order(raw_by_id: Dictionary) -> Array:
	var remaining := raw_by_id.duplicate()
	var resolved: Array = []
	var resolved_ids := {}
	while not remaining.is_empty():
		var ready: Array = []
		for id in remaining.keys():
			var m: Dictionary = remaining[id]
			var deps_ok := true
			for dep in m["depends"]:
				if not resolved_ids.has(str(dep)):
					deps_ok = false
					break
			if deps_ok:
				ready.append(m)
		if ready.is_empty():
			for id in remaining.keys():
				print("[ModLoader] WARNING: skipping mod '%s' (missing or cyclic dependency: %s)" % [
					id, str(remaining[id]["depends"])])
			break
		ready.sort_custom(func(a, b):
			var oa := int(a.get("load_order", 100))
			var ob := int(b.get("load_order", 100))
			if oa != ob:
				return oa < ob
			return str(a["id"]) < str(b["id"]))
		for m in ready:
			var id := str(m["id"])
			resolved.append(m)
			resolved_ids[id] = true
			remaining.erase(id)
	return resolved


func _run_mod_entry_script(m: Dictionary) -> void:
	var entry := str(m.get("entry_script", "")).strip_edges()
	if entry.is_empty():
		return
	var script_path := str(m["dir"]).path_join(entry)
	if not FileAccess.file_exists(script_path):
		print("[ModLoader] WARNING: mod '%s' entry_script not found: %s" % [m["id"], script_path])
		return
	var scr = load(script_path)
	if scr == null:
		print("[ModLoader] WARNING: failed to load mod script %s" % script_path)
		return
	var inst = scr.new()
	if inst == null:
		return
	_script_instances.append(inst)
	var api := ModAPI.new(self, str(m["id"]), str(m["dir"]))
	if inst.has_method("mod_init"):
		inst.mod_init(api)


# ---------------------------------------------------------------------------
# Layered JSON & Map discovery (static helpers safe even without autoload tree)
# ---------------------------------------------------------------------------

func json_paths(filename: String) -> Array:
	return static_json_paths(filename)


func discover_maps(default_map: String = "res://data/terrain.json") -> Array:
	return static_discover_maps(default_map)


static func static_json_paths(filename: String) -> Array:
	var paths: Array = ["res://data/" + filename]
	if instance != null and is_instance_valid(instance):
		instance.ensure_initialized()
		for m in instance.loaded_mods:
			var p := str(m["dir"]) + "/" + filename
			if FileAccess.file_exists(p):
				paths.append(p)
	# Legacy flat overlays keep existing `mods/units.json` etc. working as-is.
	for flat in ["res://mods/" + filename, "user://mods/" + filename]:
		if FileAccess.file_exists(flat) and not paths.has(flat):
			paths.append(flat)
	return paths


static func static_discover_maps(default_map: String = "res://data/terrain.json") -> Array:
	var out: Array = []
	var seen := {}
	_append_map_entry(out, seen, default_map, "")
	_scan_map_dir(out, seen, "res://data/maps")
	if instance != null and is_instance_valid(instance):
		instance.ensure_initialized()
		for m in instance.loaded_mods:
			_scan_map_dir(out, seen, str(m["dir"]) + "/maps")
		for extra in instance._extra_maps:
			_append_map_entry(out, seen, str(extra["path"]), str(extra.get("name", "")))
	_scan_map_dir(out, seen, "user://mods/maps")
	return out


static func _scan_map_dir(out: Array, seen: Dictionary, dir_path: String) -> void:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	var files := Array(dir.get_files())
	files.sort()
	for f_raw in files:
		var f := str(f_raw)
		if f.ends_with(".json"):
			_append_map_entry(out, seen, dir_path + "/" + f, "")


static func _append_map_entry(out: Array, seen: Dictionary, path: String, explicit_name: String) -> void:
	if seen.has(path) or not FileAccess.file_exists(path):
		return
	seen[path] = true
	var display := explicit_name
	if display.is_empty():
		display = path.get_file().trim_suffix(".json").capitalize()
		var f := FileAccess.open(path, FileAccess.READ)
		if f != null:
			var parsed = JSON.parse_string(f.get_as_text())
			f.close()
			if parsed is Dictionary and parsed.has("name"):
				display = str(parsed["name"])
	out.append({"path": path, "name": display})


# ---------------------------------------------------------------------------
# Registration API (called by ModAPI or directly by tests/mods)
# ---------------------------------------------------------------------------

func create_api(tag: String = "runtime", mod_dir: String = "") -> ModAPI:
	return ModAPI.new(self, tag, mod_dir)


func register_unit(type_id: String, definition: Dictionary, _tag: String = "") -> void:
	UnitData.ensure_overlays()
	UnitData.register_type(type_id, definition)


func register_terrain_type(type_id: String, definition: Dictionary, tag: String = "") -> void:
	_extra_terrain_types[type_id] = {"def": definition.duplicate(true), "tag": tag}
	var gw := get_node_or_null("/root/GameWorld")
	if gw != null and gw.has_method("register_terrain_type"):
		gw.register_terrain_type(type_id, definition)


func get_registered_terrain_types() -> Dictionary:
	var out := {}
	for k in _extra_terrain_types:
		out[k] = _extra_terrain_types[k]["def"]
	return out


func register_map(path: String, display_name: String = "", tag: String = "") -> void:
	for existing in _extra_maps:
		if str(existing["path"]) == path:
			existing["name"] = display_name
			return
	_extra_maps.append({"path": path, "name": display_name, "tag": tag})


func register_ability_effect(effect_key: String, handler: Callable, tag: String = "") -> void:
	_ability_effects[effect_key] = {"fn": handler, "tag": tag}


func get_ability_effect(effect_key: String) -> Variant:
	if _ability_effects.has(effect_key):
		return _ability_effects[effect_key]["fn"]
	return null


func register_ai(ai_id: String, handler: Callable, tag: String = "") -> void:
	_ai_handlers[ai_id] = {"fn": handler, "tag": tag}


func get_ai(ai_id: String) -> Variant:
	if _ai_handlers.has(ai_id):
		return _ai_handlers[ai_id]["fn"]
	return null


func register_victory_rule(rule_id: String, handler: Callable, tag: String = "") -> void:
	_victory_rules[rule_id] = {"fn": handler, "tag": tag}


# Evaluates the active custom victory rule (priority: ModLoader.active_victory_rule
# -> GameWorld.victory_rule -> settings `battle.victory_rule`). Returns null when
# no custom rule is active so BattleManager runs the default elimination rule.
func evaluate_victory_rule(mgr) -> Variant:
	var rule_id := active_victory_rule
	if rule_id.is_empty():
		var gw := get_node_or_null("/root/GameWorld")
		if gw != null and "victory_rule" in gw:
			rule_id = str(gw.victory_rule)
	if rule_id.is_empty():
		rule_id = str(Settings.gets("battle.victory_rule", ""))
	if rule_id.is_empty() or not _victory_rules.has(rule_id):
		return null
	var fn: Callable = _victory_rules[rule_id]["fn"]
	if fn.is_valid():
		return fn.call(mgr)
	return null


func register_hud_button(spec: Dictionary, tag: String = "") -> void:
	var entry := spec.duplicate()
	entry["tag"] = tag
	_hud_buttons.append(entry)


func get_hud_buttons() -> Array:
	return _hud_buttons


# Team hostility / diplomacy table. Empty table uses the fast default `a != b`.
func set_hostile(team_a: int, team_b: int, hostile: bool) -> void:
	_diplomacy["%d:%d" % [team_a, team_b]] = hostile
	_diplomacy["%d:%d" % [team_b, team_a]] = hostile


func clear_diplomacy() -> void:
	_diplomacy.clear()


func are_hostile(team_a: int, team_b: int) -> bool:
	if team_a == team_b:
		return false
	if _diplomacy.is_empty():
		return true
	var key := "%d:%d" % [team_a, team_b]
	if _diplomacy.has(key):
		return bool(_diplomacy[key])
	return true


static func static_are_hostile(team_a: int, team_b: int) -> bool:
	if instance != null and is_instance_valid(instance):
		return instance.are_hostile(team_a, team_b)
	return team_a != team_b


# ---------------------------------------------------------------------------
# Event Bus (hooks sorted by descending priority — higher priority runs first)
# ---------------------------------------------------------------------------

func register_hook(event_name: String, handler: Callable, priority: int = 0, tag: String = "") -> void:
	if not _hooks.has(event_name):
		_hooks[event_name] = []
	var arr: Array = _hooks[event_name]
	arr.append({"fn": handler, "priority": priority, "tag": tag})
	arr.sort_custom(func(a, b): return int(a["priority"]) > int(b["priority"]))


func emit_hook(event_name: String, ctx: Dictionary) -> Dictionary:
	if not _hooks.has(event_name):
		return ctx
	for entry in _hooks[event_name]:
		var fn: Callable = entry["fn"]
		if fn.is_valid():
			fn.call(ctx)
	return ctx


# Removes every registration tagged with `tag` (useful for tests & hot-reload).
func clear_tag(tag: String) -> void:
	for ev in _hooks.keys():
		_hooks[ev] = (_hooks[ev] as Array).filter(func(e): return str(e.get("tag", "")) != tag)
	for k in _ability_effects.keys():
		if str(_ability_effects[k].get("tag", "")) == tag:
			_ability_effects.erase(k)
	for k in _ai_handlers.keys():
		if str(_ai_handlers[k].get("tag", "")) == tag:
			_ai_handlers.erase(k)
	for k in _victory_rules.keys():
		if str(_victory_rules[k].get("tag", "")) == tag:
			_victory_rules.erase(k)
	_hud_buttons = _hud_buttons.filter(func(e): return str(e.get("tag", "")) != tag)
	_extra_maps = _extra_maps.filter(func(e): return str(e.get("tag", "")) != tag)
	for k in _extra_terrain_types.keys():
		if str(_extra_terrain_types[k].get("tag", "")) == tag:
			_extra_terrain_types.erase(k)
