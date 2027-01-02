class_name Settings
extends RefCounted

# ---------------------------------------------------------------------------
# Central, MODDABLE configuration for the whole game (Phase 7).
#
# Everything that used to be a hard-coded const in battle_manager.gd /
# battle_camera.gd now lives here and can be changed without touching code:
#
#   res://data/settings.json   - shipped baseline (edit this)
#   res://mods/settings.json   - optional overlay (wins over the above)
#
# Merge order matches units.json / terrain.json: defaults -> data/ -> mods/.
# Missing files or missing keys fall back to the built-in defaults, so a broken
# or partial settings file degrades gracefully instead of crashing the battle.
#
# Usage from other scripts:
#   const Settings := preload("res://scripts/settings.gd")
#   var step := Settings.getf("camera.wheel_step", 6.0)
# ---------------------------------------------------------------------------

static var _loaded := false
static var _base_data_snapshot := {}
const USER_SETTINGS_PATH := "user://settings.json"

# Built-in defaults (these are the Phase 6 values, kept as a safety net).
static var DATA := {
	"camera": {
		"move_speed": 50.0,
		"rotation_speed": 90.0,
		"zoom_speed": 30.0,
		"wheel_mode": "vertical", # "vertical" (up/down) or "dolly_zoom"
		"wheel_step": 6.0, # metres per mouse-wheel notch
		"wheel_smoothing": 12.0, # higher = snappier wheel response
		"drag_smoothing": 12.0,
		"rotate_enabled": true,
		"rotate_button": "middle",
		"drag_rotate_sensitivity": 0.2,
		"pitch_min_deg": -85.0,
		"pitch_max_deg": 25.0,
		"orbit_lock_cursor": true, # MOUSE_MODE_CAPTURED while rotating
		"pan_enabled": true,
		"pan_button": "none", # "none" | "middle" | "right" | "shift+middle"
		"pan_speed": 1.0, # screen-space pan multiplier
		"min_height": 2.0,
		"max_height": 360.0,
		"shift_speed_mult": 4.5,
	},
	"markers": {
		"enabled": true,
		"arrow_scale": 1.0,
		"show_range_rings": true,
		"range_ring_alpha": 0.28,
	},
	"sim": {
		"grid_rebuild_interval": 0.15,
		"parallel_scan_interval": 0.5,
		"parallel_min_units": 40,
		"combat_backend": "auto", # "auto" | "gpu" | "cpu"
		"instanced_min_units": 120,
	},
	"character": {
		"lod0_dist": 18.0,
		"lod0_hysteresis": 2.0,
		"lod0_max_rigs": 8,
		"lod1_dist": 45.0,
		"lod1_hysteresis": 3.0,
		"lod1_max_rigs": 24,
		"lod2_dist": 160.0,
		"lod2_hysteresis": 8.0,
		"bakes_per_frame": 2,
		"lru_cache_size": 48,
		"portrait_3d_enabled": true,
		"enable_scavenging": true,
	},
	"battle": {
		"units_per_column": 3,
		"column_gap": 4.0,
		"spawn_types": ["archer", "sword", "spear", "pike", "cavalry",
				"javelin", "axemen"],
		"speed_min": 0.25,
		"speed_max": 4.0,
		"speed_step": 0.25,
		# Default ranged-order mode for newly spawned units (per-type
		# "default_volley" in units.json wins over this).
		"ranged_order_mode": "range",
		# Default snipe mode for newly spawned ranged units (per-type
		# "default_snipe" wins over this).
		"default_snipe": false,
		# What the panel toggles resolve a MIXED selection to: pressing the
		# toggle on units that do not all share a value unifies them to the
		# configured result instead of flipping each unit individually.
		"mixed_ranged_default": "volley", # "volley" | "charge"
		"mixed_snipe_default": "snipe",  # "snipe"  | "will"
		# Direct positional push (m/s per unit of overlap) applied to idle units
		# so stationary blobs never stack on top of each other.
		"separation_push": 2.5,
		"deployment_enabled": true,
		"nightfall_minutes": 12.0,
		"personality_labels": "mbti",
	},
	"ui": {
		"click_pick_radius_px": 48.0,
		"drag_click_threshold_px": 8.0,
		"line_drag_min_px": 48.0,
		"pane_width": 236.0,
		"pane_height": 620.0,
		"pane_margin": 16.0,
		"pane_row_font": 12,
		"pane_refresh": 0.3,
		"formation_spacing": 3.5,
		"order_preview_clamp": 46.0,
		"autoshot_enabled": false,
		# Active UI language for data/strings.json (falls back to "en").
		"language": "en",
	},
	"input": {
		"group_first_key": "1",
		"group_count": 9,
		"spawn_first_key": "1",
		"spawn_count": 7,
		"group_assign_modifier": "ctrl",
		"spawn_modifier": "shift",
		"commands": {
			"pause": "space",
			"speed_down": "comma",
			"speed_up": "period",
			"select_all": "tab",
			"deselect": "escape",
			"halt": "h",
			"free_roam": "g",
			"retreat": "k",
			"formation": "o",
			"screenshot": "f12",
			"toggle_help": "f8",
		},
		"camera_bindings": {
			"camera_forward": ["w"],
			"camera_backward": ["s"],
			"camera_left": ["a"],
			"camera_right": ["d"],
			"camera_up": ["z"],
			"camera_down": ["x"],
			"camera_rotate_left": ["q"],
			"camera_rotate_right": ["e"],
			"camera_rotate_up": ["r"],
			"camera_rotate_down": ["f"],
		},
	},
}


# ---------------------------------------------------------------------------
# Loading / querying
# ---------------------------------------------------------------------------

static func _mod_loader():
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		return (ml as SceneTree).root.get_node_or_null("ModLoader")
	return null


static func ensure_loaded() -> void:
	if _base_data_snapshot.is_empty():
		_base_data_snapshot = DATA.duplicate(true)
	if _loaded:
		return
	_loaded = true
	var paths: Array = ["res://data/settings.json", "res://mods/settings.json"]
	var ml = _mod_loader()
	if ml != null and ml.has_method("json_paths"):
		paths = ml.json_paths("settings.json")
	for path in paths:
		var parsed := _load_json(str(path))
		if parsed.is_empty():
			continue
		_deep_merge(DATA, parsed)
	# Apply persistent user overrides from Launcher/Settings Panel last
	# (skipped during TW_SELFTEST so automated tests stay deterministic).
	if OS.get_environment("TW_SELFTEST") == "" and FileAccess.file_exists(USER_SETTINGS_PATH):
		var user_cfg := _load_json(USER_SETTINGS_PATH)
		if not user_cfg.is_empty():
			_deep_merge(DATA, user_cfg)


static func load_user_settings() -> Dictionary:
	if not FileAccess.file_exists(USER_SETTINGS_PATH):
		return {}
	return _load_json(USER_SETTINGS_PATH)


static func set_value(path: String, value: Variant) -> void:
	ensure_loaded()
	_set_nested(DATA, path, value)


static func save_user_settings(overrides: Dictionary) -> bool:
	var existing := load_user_settings()
	_deep_merge(existing, overrides)
	var f := FileAccess.open(USER_SETTINGS_PATH, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify(existing, "  "))
	f.close()
	reload_overlays()
	return true


static func reset_user_settings() -> void:
	if FileAccess.file_exists(USER_SETTINGS_PATH):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(USER_SETTINGS_PATH))
	reload_overlays()


static func _set_nested(dict: Dictionary, path: String, value: Variant) -> void:
	var parts := path.split(".")
	var cur := dict
	for i in range(parts.size() - 1):
		var k := parts[i]
		if not cur.has(k) or not (cur[k] is Dictionary):
			cur[k] = {}
		cur = cur[k] as Dictionary
	cur[parts[parts.size() - 1]] = value


# Reset to built-in defaults and re-merge settings from the active mod order.
# Note: named `reload_overlays` (not `reload`) so it never shadows `Script.reload()`.
static func reload_overlays() -> void:
	if _base_data_snapshot.is_empty():
		_base_data_snapshot = DATA.duplicate(true)
	DATA = _base_data_snapshot.duplicate(true)
	_loaded = false
	ensure_loaded()
	apply_camera_bindings()


static func section(name: String) -> Dictionary:
	ensure_loaded()
	var v = DATA.get(name, {})
	return v if v is Dictionary else {}


# Dot-path lookup with a default, e.g. getf("camera.wheel_step", 6.0).
static func getf(path: String, fallback: float) -> float:
	ensure_loaded()
	var node = DATA
	for part in path.split("."):
		if node is Dictionary and (node as Dictionary).has(part):
			node = (node as Dictionary)[part]
		else:
			return fallback
	return float(node) if (typeof(node) in [TYPE_FLOAT, TYPE_INT]) else fallback


static func geti(path: String, fallback: int) -> int:
	return int(getf(path, float(fallback)))


# Boolean lookup: accepts JSON true/false as well as 1/0 numbers.
static func getb(path: String, fallback: bool) -> bool:
	ensure_loaded()
	var node = DATA
	for part in path.split("."):
		if node is Dictionary and (node as Dictionary).has(part):
			node = (node as Dictionary)[part]
		else:
			return fallback
	if typeof(node) == TYPE_BOOL:
		return node
	if typeof(node) in [TYPE_FLOAT, TYPE_INT]:
		return float(node) > 0.5
	return fallback


static func gets(path: String, fallback: String) -> String:
	ensure_loaded()
	var node = DATA
	for part in path.split("."):
		if node is Dictionary and (node as Dictionary).has(part):
			node = (node as Dictionary)[part]
		else:
			return fallback
	return str(node)


static func getarr(path: String, fallback: Array) -> Array:
	ensure_loaded()
	var node = DATA
	for part in path.split("."):
		if node is Dictionary and (node as Dictionary).has(part):
			node = (node as Dictionary)[part]
		else:
			return fallback
	return node if node is Array else fallback


static func has_key(path: String) -> bool:
	ensure_loaded()
	var node = DATA
	for part in path.split("."):
		if node is Dictionary and (node as Dictionary).has(part):
			node = (node as Dictionary)[part]
		else:
			return false
	return true


# ---------------------------------------------------------------------------
# Input bindings (moddable keyboard/mouse config)
# ---------------------------------------------------------------------------

static var KEY_ALIASES := {
	"space": KEY_SPACE, "tab": KEY_TAB, "enter": KEY_ENTER, "return": KEY_ENTER,
	"escape": KEY_ESCAPE, "esc": KEY_ESCAPE, "backspace": KEY_BACKSPACE,
	"comma": KEY_COMMA, "period": KEY_PERIOD, "slash": KEY_SLASH,
	"minus": KEY_MINUS, "plus": KEY_PLUS, "equal": KEY_EQUAL,
	"up": KEY_UP, "down": KEY_DOWN, "left": KEY_LEFT, "right": KEY_RIGHT,
	"shift": KEY_SHIFT, "ctrl": KEY_CTRL, "alt": KEY_ALT, "meta": KEY_META,
	"mouse_left": -100, "mouse_right": -101, "mouse_middle": -102,
}

static var KEY_MOD_MASK := {
	"shift": KEY_MASK_SHIFT,
	"ctrl": KEY_MASK_CTRL,
	"alt": KEY_MASK_ALT,
	"meta": KEY_MASK_META,
}

# Mouse buttons, keyed by the names accepted in settings.json.
static var BUTTON_CODES := {
	"left": MOUSE_BUTTON_LEFT,
	"right": MOUSE_BUTTON_RIGHT,
	"middle": MOUSE_BUTTON_MIDDLE,
	"back": 6,  # MOUSE_BUTTON_WHEEL_DOWN position on some layouts
	"forward": 7,
	"none": MOUSE_BUTTON_NONE,
}


# Parse a *mouse button* gesture token — "middle", "none", "right", or one with
# a required modifier such as "shift+middle" — into {button: int, mask: int}.
# Returns null for unknown names. Used by the camera drag gestures so a mod can
# choose which button orbits vs pans (and whether pan exists at all).
static func parse_button(token: String) -> Variant:
	var t := token.strip_edges().to_lower()
	if t.is_empty():
		return {"button": MOUSE_BUTTON_NONE, "mask": 0}
	if t.ends_with("_button"):
		t = t.trim_suffix("_button")
	var parts := t.split("+")
	var mask := 0
	for i in range(parts.size() - 1):
		if KEY_MOD_MASK.has(parts[i]):
			mask |= int(KEY_MOD_MASK[parts[i]])
		else:
			return null
	var name := parts[parts.size() - 1]
	if not BUTTON_CODES.has(name):
		return null
	return {"button": int(BUTTON_CODES[name]), "mask": mask}


# Parse a binding token such as "w", "space", "f12", "comma", "ctrl+1",
# "middle" (mouse) into {keycode: int, mask: int}. Returns null if unknown.
static func parse_binding(token: String) -> Variant:
	var t := token.strip_edges().to_lower()
	if t.is_empty():
		return null
	if KEY_ALIASES.has(t):
		return {"keycode": int(KEY_ALIASES[t]), "mask": 0}
	# mouse buttons as bare names: left / right / middle
	match t:
		"left", "mouse_left":
			return {"keycode": -100, "mask": 0}
		"right", "mouse_right":
			return {"keycode": -101, "mask": 0}
		"middle", "mouse_middle":
			return {"keycode": -102, "mask": 0}
	# combos: "ctrl+1", "shift+w"
	var parts := t.split("+")
	if parts.size() > 1:
		var mask := 0
		for i in range(parts.size() - 1):
			if KEY_MOD_MASK.has(parts[i]):
				mask |= int(KEY_MOD_MASK[parts[i]])
			else:
				return null
		var last: Dictionary = parse_binding(parts[parts.size() - 1])
		if last == null or int(last["keycode"]) < 0:
			return null
		last["mask"] = mask
		return last
	if t.begins_with("f") and t.length() >= 2 and t.substr(1).is_valid_int():
		var fn := int(t.substr(1))
		if fn >= 1 and fn <= 12:
			return {"keycode": KEY_F1 + fn - 1, "mask": 0}
	# Single characters: letters and digits must be converted from their ASCII
	# code to Godot's Key enum value, which is NOT the same for letters!
	# 'a' is 97 in ASCII but KEY_A is 65; 'z' is 122 vs KEY_Z = 90. Digits and
	# punctuation do coincide (KEY_0 == 48, KEY_COMMA == 44), but converting
	# uniformly keeps the mapping obvious. Registering a raw ASCII code used to
	# silently break every letter binding (WASD/ZX/QE/RF all stopped working).
	var c := t.unicode_at(0)
	if c >= 97 and c <= 122:
		return {"keycode": c - 32, "mask": 0} # 'a'..'z' -> KEY_A..KEY_Z
	if c >= 48 and c <= 57:
		return {"keycode": c, "mask": 0} # '0'..'9' == KEY_0..KEY_9
	if c == 32:
		return {"keycode": KEY_SPACE, "mask": 0}
	return null


# Registers camera movement actions in InputMap from settings so the camera can
# stay rebindable without editing project.godot (editor Project Settings still
# act as a fallback when no binding is configured).
static func apply_camera_bindings() -> void:
	ensure_loaded()
	var bindings: Dictionary = section("input").get("camera_bindings", {})
	for action in bindings:
		var tokens: Array = bindings[action]
		InputMap.erase_action(str(action))
		InputMap.add_action(str(action), 0.2)
		for tok in tokens:
			var raw = parse_binding(str(tok))
			if raw == null:
				print("[Settings] WARNING: unknown camera binding '%s' for %s" % [tok, action])
				continue
			var b: Dictionary = raw
			var ev := InputEventKey.new()
			# Godot matches either logical or physical key codes; setting both
			# keeps rebinding robust across keyboard layouts.
			ev.keycode = int(b["keycode"])
			ev.physical_keycode = int(b["keycode"])
			# Modifiers are expressed through the boolean modifier properties
			# (InputEventWithModifiers has no exposed mask setter).
			var mask: int = int(b["mask"])
			if (mask & KEY_MASK_SHIFT) != 0:
				ev.shift_pressed = true
			if (mask & KEY_MASK_CTRL) != 0:
				ev.ctrl_pressed = true
			if (mask & KEY_MASK_ALT) != 0:
				ev.alt_pressed = true
			if (mask & KEY_MASK_META) != 0:
				ev.meta_pressed = true
			InputMap.action_add_event(str(action), ev)


# True if `event` is the key named by `token` (modifiers ignored — callers
# check modifier state separately with modifier_held()).
static func command_matches(event: InputEventKey, token: String) -> bool:
	var b = parse_binding(token)
	if b == null:
		return false
	var kc: int = int(b["keycode"])
	return event.keycode == kc or event.physical_keycode == kc

# True if the named modifier was held when `event` was generated.
static func modifier_held(event: InputEventKey, name: String) -> bool:
	match str(name).strip_edges().to_lower():
		"ctrl", "control":
			return event.ctrl_pressed
		"shift":
			return event.shift_pressed
		"alt":
			return event.alt_pressed
		"meta", "super", "os":
			return event.meta_pressed
		_: # empty or unrecognised -> treat as "no modifier required"
			return name.strip_edges().is_empty()


static func _load_json(path: String) -> Dictionary:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var text := f.get_as_text()
	f.close()
	var parsed = JSON.parse_string(text)
	if parsed is Dictionary:
		return parsed
	print("[Settings] WARNING: %s is not a valid JSON object; skipped" % path)
	return {}


static func _deep_merge(base: Dictionary, overlay: Dictionary) -> void:
	for key in overlay:
		var ov = overlay[key]
		if (base.get(key) is Dictionary) and (ov is Dictionary):
			_deep_merge(base[key], ov)
		else:
			base[key] = ov