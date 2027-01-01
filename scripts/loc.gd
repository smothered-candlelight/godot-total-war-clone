class_name Loc
extends RefCounted

# ---------------------------------------------------------------------------
# Localization layer (Phase 11).
#
# All player-facing strings live in data files instead of being hard-coded:
#   res://data/strings.json  - shipped baseline, keyed by language
#   res://mods/strings.json  - optional overlay (wins per-language)
#
# File format: top-level keys are language codes ("en", "zh", ...), each
# holding { string_key: "translated text" }. The active language is chosen by
# the `ui.language` setting in data/settings.json; lookups fall back to "en"
# and finally to the key itself, so a missing translation degrades gracefully.
#
# Usage:
#   const Loc := preload("res://scripts/loc.gd")
#   label.text = Loc.t("help_text")
#   status.text = Loc.t("units_moved", [count])   # %s / %d placeholders
# ---------------------------------------------------------------------------

const Settings := preload("res://scripts/settings.gd")

static var _loaded := false
static var _tables := {} # language -> { key: String }


static func _mod_loader():
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		return (ml as SceneTree).root.get_node_or_null("ModLoader")
	return null


static func ensure_loaded() -> void:
	if _loaded:
		return
	_loaded = true
	var paths: Array = ["res://data/strings.json", "res://mods/strings.json"]
	var ml = _mod_loader()
	if ml != null and ml.has_method("json_paths"):
		paths = ml.json_paths("strings.json")
	for path in paths:
		var parsed := _load_json(str(path))
		for lang in parsed:
			if not (parsed[lang] is Dictionary):
				continue
			if not _tables.has(str(lang)):
				_tables[str(lang)] = {}
			_deep_merge(_tables[str(lang)], parsed[lang])


# Named `reload_overlays` (not `reload`) so it never shadows `Script.reload()`.
static func reload_overlays() -> void:
	_tables.clear()
	_loaded = false
	ensure_loaded()


# Active language from settings (ui.language, default "en").
static func language() -> String:
	return str(Settings.gets("ui.language", "en")).strip_edges().to_lower()


# Translate `key`; optional `args` fill %s/%d placeholders sprintf-style.
static func t(key: String, args: Array = []) -> String:
	ensure_loaded()
	var lang := language()
	var text := ""
	for l in [lang, "en"]:
		if _tables.has(l):
			var table: Dictionary = _tables[l]
			if table.has(key):
				text = str(table[key])
				break
	if text.is_empty():
		return key
	if not args.is_empty() and text.contains("%"):
		return text % args
	return text


static func _load_json(path: String) -> Dictionary:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var text := f.get_as_text()
	f.close()
	var parsed = JSON.parse_string(text)
	if parsed is Dictionary:
		return parsed
	print("[Loc] WARNING: %s is not a valid JSON object; skipped" % path)
	return {}


static func _deep_merge(base: Dictionary, overlay: Dictionary) -> void:
	for key in overlay:
		var ov = overlay[key]
		if (base.get(key) is Dictionary) and (ov is Dictionary):
			_deep_merge(base[key], ov)
		else:
			base[key] = ov