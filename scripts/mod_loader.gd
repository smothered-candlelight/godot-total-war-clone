extends Node

# ---------------------------------------------------------------------------
# ModLoader autoload (Phase 15, expanded Phase 16) — Luanti-inspired mod pack
# discovery, load-order persistence, external mod folder/pack mounting,
# runtime registration API, and lifecycle event bus.
#
# Registered FIRST in project.godot so mod packs are discovered, mounted, and
# ordered before GameWorld, GameSetup, Settings, Loc, or UnitData load JSON.
#
# Discovery roots:
#   1. `res://mods/<pack>/`         — shipped/project mod packs (with mod.json)
#   2. `user://mods/<pack>/`        — user data folder mod packs & .pck/.zip
#   3. User-added external folders  — anywhere on the filesystem (either a
#                                     single mod folder with mod.json, or a
#                                     parent folder containing mod subfolders)
#   4. User-added external .pck/.zip packs mounted via load_resource_pack()
#   5. Legacy flat overlays         — `res://mods/<file>`, `user://mods/<file>`
#
# Load order & enable/disable state persists to `user://mod_load_order.json`
# and can also be exported/imported to arbitrary JSON preset files from the
# Launcher UI (`menu/launcher.tscn`).
# ---------------------------------------------------------------------------

const ModAPI := preload("res://scripts/mod_api.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")
const Loc := preload("res://scripts/loc.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")

const MOD_ROOTS := ["res://mods", "user://mods"]
const DEFAULT_CONFIG_PATH := "user://mod_load_order.json"

static var instance = null

signal mods_reloaded

# All discovered mod packs (enabled AND disabled) in current launcher order.
var discovered_mods: Array = []
# Active (enabled & dependency-satisfied) mod packs in final load order.
var loaded_mods: Array = []
var _mods_by_id := {} # mod_id -> manifest Dictionary
var _script_instances: Array = []

# Persisted launcher configuration
var external_dirs: Array = [] # Array[String] of absolute or res/user paths
var external_pcks: Array = [] # Array[String] of external .pck/.zip paths
var _mounted_pcks := {} # path -> true (avoid remounting the same pack)
var _config_order: Array = [] # Array[{"id": String, "enabled": bool}]
# Mod entries present in the loaded config JSON that are not installed locally
# (tracked for status reporting; never blocks loading of installed mods).
var missing_config_mods: Array = []

# Registries populated by scripted mods via ModAPI
var _hooks := {} # event_name -> Array[{fn: Callable, priority: int, tag: String}]
var _ability_effects := {} # effect_key -> {fn: Callable, tag: String}
var _ai_handlers := {} # ai_id -> {fn: Callable, tag: String}
var _victory_rules := {} # rule_id -> {fn: Callable, tag: String}
var _hud_buttons: Array = [] # Array[{id, label, tooltip, callback, tag}]
var _extra_maps: Array = [] # Array[{path, name, tag}]
var _extra_terrain_types := {} # type_id -> {def: Dictionary, tag: String}
var _mod_settings := {} # mod_id -> Array[Dictionary] (registered programmatically)
var _diplomacy := {} # "a:b" -> bool
var active_victory_rule: String = ""

var _initialized := false


func _init() -> void:
	instance = self


func _ready() -> void:
	ensure_initialized()


func ensure_initialized() -> void:
	if _initialized:
		return
	_initialized = true
	# Load saved launcher config unless running headless self-tests (keeps CI
	# and local TW_SELFTEST runs deterministic regardless of user mod toggles).
	if OS.get_environment("TW_SELFTEST") == "" and FileAccess.file_exists(DEFAULT_CONFIG_PATH):
		var cfg := load_config_file(DEFAULT_CONFIG_PATH)
		if not cfg.is_empty():
			_ingest_config(cfg)
	_mount_all_pcks()
	discover_and_load_mods(false)


# ---------------------------------------------------------------------------
# External resource packs & directories
# ---------------------------------------------------------------------------

func _mount_all_pcks() -> void:
	var dir := DirAccess.open("user://mods")
	if dir != null:
		var files := Array(dir.get_files())
		files.sort()
		for f_raw in files:
			var f := str(f_raw)
			if f.ends_with(".pck") or f.ends_with(".zip"):
				_mount_pck("user://mods/" + f)
	for pck_raw in external_pcks:
		_mount_pck(str(pck_raw))


func _mount_pck(path: String) -> bool:
	if path.is_empty() or _mounted_pcks.has(path):
		return _mounted_pcks.has(path)
	if not FileAccess.file_exists(path):
		print("[ModLoader] WARNING: external pack not found: %s" % path)
		return false
	var ok := ProjectSettings.load_resource_pack(path, false)
	if ok:
		_mounted_pcks[path] = true
	print("[ModLoader] resource pack %s -> %s" % [path, "loaded" if ok else "failed"])
	return ok


func add_external_dir(dir_path: String) -> bool:
	var norm := _normalize_dir(dir_path)
	if norm.is_empty() or not DirAccess.dir_exists_absolute(norm):
		return false
	if not external_dirs.has(norm):
		external_dirs.append(norm)
	return true


func remove_external_dir(dir_path: String) -> void:
	external_dirs.erase(_normalize_dir(dir_path))


func add_external_pck(pck_path: String) -> bool:
	var norm := pck_path.strip_edges().replace("\\", "/")
	if norm.is_empty() or not FileAccess.file_exists(norm):
		return false
	if not external_pcks.has(norm):
		external_pcks.append(norm)
	return _mount_pck(norm)


func remove_external_pck(pck_path: String) -> void:
	external_pcks.erase(pck_path.strip_edges().replace("\\", "/"))


static func _normalize_dir(p: String) -> String:
	var s := p.strip_edges().replace("\\", "/")
	while s.ends_with("/") and s.length() > 1 and not s.ends_with(":/"):
		s = s.substr(0, s.length() - 1)
	return s


# ---------------------------------------------------------------------------
# Discovery, ordering & live reloading
# ---------------------------------------------------------------------------

func _clear_mod_script_registrations() -> void:
	_script_instances.clear()
	_hooks.clear()
	_ability_effects.clear()
	_ai_handlers.clear()
	_victory_rules.clear()
	_hud_buttons.clear()
	_extra_maps.clear()
	_extra_terrain_types.clear()
	_mod_settings.clear()
	_diplomacy.clear()


# Lightweight manifest-only scan used by the Launcher UI: refreshes
# `discovered_mods`, `missing_deps`, and `missing_config_mods` WITHOUT
# reloading Settings/Loc/UnitData/GameWorld or executing mod entry scripts.
# The actual game reload runs once when the player clicks Start Game / Quick Battle.
func refresh_discovery() -> Dictionary:
	discovered_mods.clear()
	_mods_by_id.clear()
	missing_config_mods.clear()

	# 1. Inject RimWorld-style "core" base-game package (always enabled, movable
	#    in load order so pre-core framework mods can load before res://data/ and
	#    standard override mods load after Core).
	var all_by_id := {}
	all_by_id["core"] = {
		"id": "core",
		"name": "Core (Base Game)",
		"version": "1.0.0",
		"author": "godot-total-war-clone",
		"description": "Base game units, maps, combat rules, and defaults (res://data/). Always enabled. Place framework mods above Core and override/content mods below Core.",
		"enabled": true,
		"core": true,
		"load_order": 0,
		"depends": [],
		"dir": "res://data",
		"source": "core",
		"entry_script": "",
		"settings": [],
		"missing_deps": [],
	}
	# 2. Scan all roots (built-in res://mods, user://mods, and external folders).
	_scan_mod_root(all_by_id, "res://mods", "built-in")
	_scan_mod_root(all_by_id, "user://mods", "user")
	for ext in external_dirs:
		_scan_external_path(all_by_id, str(ext))

	# 2. Apply saved enable flags and explicit user load-order positions.
	#    Any mod IDs in `_config_order` not present on this machine are
	#    recorded in `missing_config_mods` and skipped cleanly so all found
	#    mods still load in their exact configured order and state.
	var cfg_enabled := {}
	var cfg_rank := {}
	var missing_disabled: Array = []
	var missing_enabled: Array = []
	for i in _config_order.size():
		var item = _config_order[i]
		if item is Dictionary and item.has("id"):
			var mid := str(item["id"]).strip_edges()
			if mid.is_empty():
				continue
			cfg_rank[mid] = i
			var en := bool(item.get("enabled", true))
			if item.has("enabled"):
				cfg_enabled[mid] = en
			if not all_by_id.has(mid):
				missing_config_mods.append({"id": mid, "enabled": en})
				if en:
					missing_enabled.append(mid)
				else:
					missing_disabled.append(mid)

	var all_list: Array = []
	for id in all_by_id.keys():
		var m: Dictionary = all_by_id[id]
		if cfg_enabled.has(id) and not bool(m.get("core", false)):
			m["enabled"] = bool(cfg_enabled[id])
		if bool(m.get("core", false)):
			m["enabled"] = true
		if cfg_rank.has(id):
			m["user_rank"] = int(cfg_rank[id])
		elif bool(m.get("core", false)):
			m["user_rank"] = -1
		else:
			m["user_rank"] = 100000 + int(m.get("load_order", 100))
		all_list.append(m)

	all_list.sort_custom(func(a, b):
		var ra := int(a.get("user_rank", 100000))
		var rb := int(b.get("user_rank", 100000))
		if ra != rb:
			return ra < rb
		return str(a["id"]) < str(b["id"]))

	for m in all_list:
		discovered_mods.append(m)
		_mods_by_id[str(m["id"])] = m

	recompute_dependencies()
	return {
		"found": discovered_mods.size(),
		"missing_disabled": missing_disabled,
		"missing_enabled": missing_enabled,
	}


# Recomputes `missing_deps` badges across `discovered_mods` purely in memory
# (no disk I/O and no game-layer reboot).
func recompute_dependencies() -> void:
	var enabled_by_id := {}
	for m in discovered_mods:
		if bool(m.get("enabled", true)):
			enabled_by_id[str(m["id"])] = m
	for m in discovered_mods:
		var missing: Array = []
		for dep in m.get("depends", []):
			var did := str(dep)
			if not enabled_by_id.has(did):
				missing.append(did)
		m["missing_deps"] = missing


func discover_and_load_mods(reload_data_layers: bool = true) -> void:
	_clear_mod_script_registrations()
	loaded_mods.clear()
	refresh_discovery()

	var enabled_by_id := {}
	for m in discovered_mods:
		if bool(m.get("enabled", true)):
			enabled_by_id[str(m["id"])] = m

	var ordered := _resolve_load_order(enabled_by_id)
	for m in ordered:
		loaded_mods.append(m)

	# Reload JSON data layers FIRST (in the new active mod order), THEN run
	# scripted mod entry points so programmatic registrations layer on top.
	if reload_data_layers:
		Settings.reload_overlays()
		Loc.reload_overlays()
		UnitData.reload_overlays()
		OutfitRegistry.reload_overlays()
		CharacterRegistry.reload_overlays()
		AnimationRegistry.reload_overlays()

	for m in loaded_mods:
		_run_mod_entry_script(m)

	if reload_data_layers:
		var gw := get_node_or_null("/root/GameWorld")
		if gw != null and gw.has_method("reload_map"):
			gw.reload_map(str(gw.map_path))

	if not loaded_mods.is_empty():
		var names: Array = []
		for m in loaded_mods:
			names.append("%s (%s)" % [str(m["id"]), str(m.get("version", "0.0.0"))])
		print("[ModLoader] active mod packs: ", ", ".join(names))
	mods_reloaded.emit()


func _scan_mod_root(all_by_id: Dictionary, root: String, source_label: String) -> void:
	var dir := DirAccess.open(root)
	if dir == null:
		return
	var subdirs := Array(dir.get_directories())
	subdirs.sort()
	for sub_raw in subdirs:
		var sub := str(sub_raw)
		var mod_dir := "%s/%s" % [root, sub]
		var manifest_path := mod_dir + "/mod.json"
		if not FileAccess.file_exists(manifest_path):
			continue
		var m := _read_manifest(manifest_path, sub, mod_dir, source_label)
		if not m.is_empty():
			all_by_id[str(m["id"])] = m


# External folders may be EITHER a single mod pack directory containing
# `mod.json`, OR a parent directory holding multiple mod pack subdirectories.
func _scan_external_path(all_by_id: Dictionary, ext_dir: String) -> void:
	var norm := _normalize_dir(ext_dir)
	if norm.is_empty() or not DirAccess.dir_exists_absolute(norm):
		return
	var direct_manifest := norm + "/mod.json"
	if FileAccess.file_exists(direct_manifest):
		var m := _read_manifest(direct_manifest, norm.get_file(), norm, "external")
		if not m.is_empty():
			all_by_id[str(m["id"])] = m
		return
	_scan_mod_root(all_by_id, norm, "external")


static func _read_manifest(path: String, fallback_id: String, mod_dir: String,
		source_label: String = "built-in") -> Dictionary:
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
	if not d.has("name") or str(d["name"]).strip_edges().is_empty():
		d["name"] = d["id"].capitalize()
	d["dir"] = mod_dir
	d["source"] = source_label
	if not d.has("enabled"):
		d["enabled"] = true
	if not d.has("load_order"):
		d["load_order"] = 100
	if not d.has("depends") or not (d["depends"] is Array):
		d["depends"] = []
	return d


# Topological sort respecting `depends`, breaking ties by user rank / load_order,
# then `id`. Mods with missing or cyclic dependencies warn and are skipped.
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
			var ra := int(a.get("user_rank", int(a.get("load_order", 100))))
			var rb := int(b.get("user_rank", int(b.get("load_order", 100))))
			if ra != rb:
				return ra < rb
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
	var scr = _load_mod_script(script_path)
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


# Loads GDScript from either `res://`/`user://` or an arbitrary external OS path.
static func _load_mod_script(script_path: String):
	if script_path.begins_with("res://") or script_path.begins_with("user://"):
		return load(script_path)
	var f := FileAccess.open(script_path, FileAccess.READ)
	if f == null:
		return null
	var code := f.get_as_text()
	f.close()
	var scr := GDScript.new()
	scr.source_code = code
	var err := scr.reload()
	if err != OK:
		print("[ModLoader] WARNING: external script compile error (%d) in %s" % [err, script_path])
		return null
	return scr


# ---------------------------------------------------------------------------
# Save / Load Mod Load Order JSON
# ---------------------------------------------------------------------------

func export_config() -> Dictionary:
	var mods_arr: Array = []
	for m in discovered_mods:
		mods_arr.append({
			"id": str(m["id"]),
			"enabled": bool(m.get("enabled", false)),
		})
	return {
		"version": 1,
		"external_dirs": external_dirs.duplicate(),
		"external_pcks": external_pcks.duplicate(),
		"mods": mods_arr,
	}


func save_config_file(path: String = DEFAULT_CONFIG_PATH) -> bool:
	# Never clobber the player's saved user://mod_load_order.json during headless self-tests.
	if path == DEFAULT_CONFIG_PATH and OS.get_environment("TW_SELFTEST") != "":
		return true
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		print("[ModLoader] WARNING: failed to write mod config to %s" % path)
		return false
	f.store_string(JSON.stringify(export_config(), "  ") + "\n")
	f.close()
	return true


static func load_config_file(path: String = DEFAULT_CONFIG_PATH) -> Dictionary:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var parsed = JSON.parse_string(f.get_as_text())
	f.close()
	return parsed if parsed is Dictionary else {}


func _ingest_config(cfg: Dictionary) -> void:
	if cfg.has("external_dirs") and cfg["external_dirs"] is Array:
		external_dirs.clear()
		for d in cfg["external_dirs"]:
			var norm := _normalize_dir(str(d))
			if not norm.is_empty() and not external_dirs.has(norm):
				external_dirs.append(norm)
	if cfg.has("external_pcks") and cfg["external_pcks"] is Array:
		external_pcks.clear()
		for p in cfg["external_pcks"]:
			var norm := str(p).strip_edges().replace("\\", "/")
			if not norm.is_empty() and not external_pcks.has(norm):
				external_pcks.append(norm)
	if cfg.has("mods") and cfg["mods"] is Array:
		_config_order.clear()
		var seen_ids := {}
		for item in cfg["mods"]:
			var mid := ""
			var en := true
			if item is Dictionary and item.has("id"):
				mid = str(item["id"]).strip_edges()
				en = bool(item.get("enabled", true))
			elif item is String:
				mid = (item as String).strip_edges()
				en = true
			if not mid.is_empty() and not seen_ids.has(mid):
				seen_ids[mid] = true
				_config_order.append({"id": mid, "enabled": en})


# Apply a mod configuration dictionary (updating external dirs/pcks, order, and
# enable flags), optionally persist to DEFAULT_CONFIG_PATH, and either reload
# data/scripts immediately (`reload_now = true`) or only refresh launcher
# discovery (`reload_now = false`, deferred until entering the game).
func apply_config(cfg: Dictionary, persist: bool = true, reload_now: bool = true) -> Dictionary:
	_ingest_config(cfg)
	_mount_all_pcks()
	var report: Dictionary = {}
	if reload_now:
		discover_and_load_mods(true)
		var miss_dis: Array = []
		var miss_en: Array = []
		for mc in missing_config_mods:
			if bool(mc.get("enabled", false)):
				miss_en.append(str(mc["id"]))
			else:
				miss_dis.append(str(mc["id"]))
		report = {
			"found": discovered_mods.size(),
			"missing_disabled": miss_dis,
			"missing_enabled": miss_en,
		}
	else:
		report = refresh_discovery()
	if persist:
		save_config_file(DEFAULT_CONFIG_PATH)
	return report


func set_mod_enabled(mod_id: String, enabled: bool) -> void:
	if mod_id == "core":
		return # Core base game cannot be disabled
	for m in discovered_mods:
		if str(m["id"]) == mod_id:
			m["enabled"] = enabled
			break
	recompute_dependencies()
	_sync_config_order_from_discovered()


func move_mod(mod_id: String, delta: int) -> bool:
	var idx := -1
	for i in discovered_mods.size():
		if str(discovered_mods[i]["id"]) == mod_id:
			idx = i
			break
	if idx < 0:
		return false
	return move_mod_to(mod_id, idx + delta)


func move_mod_to(mod_id: String, target_index: int) -> bool:
	var idx := -1
	for i in discovered_mods.size():
		if str(discovered_mods[i]["id"]) == mod_id:
			idx = i
			break
	if idx < 0:
		return false
	var target := clampi(target_index, 0, discovered_mods.size() - 1)
	if target == idx:
		return false
	var item = discovered_mods[idx]
	discovered_mods.remove_at(idx)
	discovered_mods.insert(target, item)
	recompute_dependencies()
	_sync_config_order_from_discovered()
	return true


func _sync_config_order_from_discovered() -> void:
	_config_order.clear()
	for m in discovered_mods:
		_config_order.append({
			"id": str(m["id"]),
			"enabled": bool(m.get("enabled", false)),
		})


# ---------------------------------------------------------------------------
# Layered JSON & Map discovery
# ---------------------------------------------------------------------------

func json_paths(filename: String) -> Array:
	return static_json_paths(filename)


func discover_maps(default_map: String = "res://data/terrain.json") -> Array:
	return static_discover_maps(default_map)


static func static_json_paths(filename: String) -> Array:
	var paths: Array = []
	var core_added := false
	if instance != null and is_instance_valid(instance):
		instance.ensure_initialized()
		for m in instance.loaded_mods:
			if bool(m.get("core", false)) or str(m.get("id", "")) == "core":
				var cp := "res://data/" + filename
				if not paths.has(cp):
					paths.append(cp)
				core_added = true
			else:
				var p := str(m["dir"]) + "/" + filename
				if FileAccess.file_exists(p) and not paths.has(p):
					paths.append(p)
	if not core_added:
		paths.insert(0, "res://data/" + filename)
	for flat in ["res://mods/" + filename, "user://mods/" + filename]:
		if FileAccess.file_exists(flat) and not paths.has(flat):
			paths.append(flat)
	return paths


func register_setting(spec: Dictionary, tag: String = "") -> void:
	if tag.is_empty():
		return
	if not _mod_settings.has(tag):
		_mod_settings[tag] = []
	var arr: Array = _mod_settings[tag]
	var key := str(spec.get("key", ""))
	for i in arr.size():
		if str(arr[i].get("key", "")) == key:
			arr[i] = spec
			return
	arr.append(spec)


# Returns ordered per-mod setting schemas for every discovered mod that declares
# settings (either via `"settings": [...]` in mod.json or via api.register_setting).
func get_mod_settings_schemas() -> Array:
	var out: Array = []
	for m in discovered_mods:
		if bool(m.get("core", false)):
			continue
		var mid := str(m["id"])
		var merged: Array = []
		var seen := {}
		var manifest_settings = m.get("settings", [])
		if manifest_settings is Array:
			for s in manifest_settings:
				if s is Dictionary and s.has("key"):
					var k := str(s["key"])
					seen[k] = true
					merged.append(s)
		if _mod_settings.has(mid):
			for s in _mod_settings[mid]:
				if s is Dictionary and s.has("key"):
					var k := str(s["key"])
					if not seen.has(k):
						seen[k] = true
						merged.append(s)
		if not merged.is_empty():
			out.append({
				"id": mid,
				"name": str(m.get("name", mid)),
				"enabled": bool(m.get("enabled", false)),
				"settings": merged,
			})
	return out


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
# Registration API & Event Bus
# ---------------------------------------------------------------------------

func create_api(tag: String = "runtime", mod_dir: String = "") -> ModAPI:
	return ModAPI.new(self, tag, mod_dir)


func register_unit(type_id: String, definition: Dictionary, _tag: String = "") -> void:
	UnitData.ensure_overlays()
	UnitData.register_type(type_id, definition)


func register_outfit(outfit_id: String, definition: Dictionary, _tag: String = "") -> void:
	OutfitRegistry.register_outfit(outfit_id, definition)


func register_character(char_key: String, preset: Dictionary, _tag: String = "") -> void:
	CharacterRegistry.register_character(char_key, preset, false)


func register_animation(state_name: String, spec: Dictionary, _tag: String = "") -> void:
	AnimationRegistry.register_animation(state_name, spec)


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
