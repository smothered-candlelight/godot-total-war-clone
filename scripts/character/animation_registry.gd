class_name AnimationRegistry
extends RefCounted

# ---------------------------------------------------------------------------
# Unified Animation State -> Clip / GPU Bone-Matrix Slice Table (Milestone 1).
#
# Guarantees zero-pop animation handoff between LOD 0 (`AnimationTree`),
# LOD 1 (`AnimationPlayer`), and LOD 2 (GPU Bone-Matrix Texture in
# `shaders/unit_instanced.gdshader`) by mapping every logical state from
# `CombatActions` + locomotion to both an animation clip and its exact
# `(start_frame, end_frame, fps, loop)` row slice in the shared bone texture.
# ---------------------------------------------------------------------------

const CombatActions := preload("res://scripts/combat_actions.gd")

enum AnimState {
	IDLE = 0,
	WALK = 1,
	RUN = 2,
	LIGHT_ATTACK = 3,
	HEAVY_ATTACK = 4,
	RANGED_SHOT = 5,
	DODGE = 6,
	BLOCK = 7,
	PARRY = 8,
	STAGGERED = 9,
	ROUT_FLEE = 10,
	DEATH = 11,
}

const STATE_KEYS: Array[String] = [
	"idle", "walk", "run", "light_attack", "heavy_attack", "ranged_shot",
	"dodge", "block", "parry", "staggered", "rout_flee", "death",
]

static var STATES := {}       # state_name -> Dictionary
static var BY_ID: Array = []  # [state_id] -> Dictionary
static var total_frames := 230
static var _loaded := false


static func _mod_loader():
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		return (ml as SceneTree).root.get_node_or_null("ModLoader")
	return null


static func ensure_loaded() -> void:
	if _loaded:
		return
	_loaded = true
	STATES.clear()
	BY_ID.clear()
	BY_ID.resize(16)
	for i in 16:
		BY_ID[i] = {
			"state_id": i,
			"name": STATE_KEYS[i] if i < STATE_KEYS.size() else "idle",
			"clip": "gnm_locomotion/idle",
			"start_frame": 0,
			"end_frame": 23,
			"fps": 24.0,
			"loop": true,
			"blend_time": 0.15,
		}

	var paths: Array = ["res://data/animations.json", "res://mods/animations.json"]
	var ml = _mod_loader()
	if ml != null and ml.has_method("json_paths"):
		paths = ml.json_paths("animations.json")
	for path in paths:
		var f := FileAccess.open(str(path), FileAccess.READ)
		if f == null:
			continue
		var parsed = JSON.parse_string(f.get_as_text())
		f.close()
		if not (parsed is Dictionary):
			continue
		for k in parsed:
			if parsed[k] is Dictionary:
				_merge_state(str(k), parsed[k] as Dictionary)
	_recompute_total_frames()


static func reload_overlays() -> void:
	_loaded = false
	ensure_loaded()


static func register_animation(state_name: String, spec: Dictionary) -> void:
	ensure_loaded()
	_merge_state(state_name, spec)
	_recompute_total_frames()


static func _merge_state(state_name: String, raw: Dictionary) -> void:
	var nm := state_name.strip_edges().to_lower()
	if nm.is_empty():
		return
	var base: Dictionary = STATES.get(nm, {}).duplicate(true)
	for k in raw:
		base[str(k)] = raw[k]
	var sid := int(base.get("state_id", STATE_KEYS.find(nm)))
	if sid < 0:
		sid = 0
	base["name"] = nm
	base["state_id"] = sid
	base["clip"] = str(base.get("clip", "gnm_locomotion/" + nm))
	base["start_frame"] = maxi(int(base.get("start_frame", 0)), 0)
	base["end_frame"] = maxi(int(base.get("end_frame", int(base["start_frame"]) + 15)), int(base["start_frame"]))
	base["fps"] = maxf(float(base.get("fps", 24.0)), 1.0)
	base["loop"] = bool(base.get("loop", sid <= 2 or sid == AnimState.ROUT_FLEE))
	base["blend_time"] = clampf(float(base.get("blend_time", 0.12)), 0.0, 1.0)
	STATES[nm] = base
	if sid >= 0 and sid < BY_ID.size():
		BY_ID[sid] = base


static func _recompute_total_frames() -> void:
	var mx := 1
	for st in STATES.values():
		mx = maxi(mx, int((st as Dictionary).get("end_frame", 0)) + 1)
	total_frames = mx


static func get_state(state_id: int) -> Dictionary:
	ensure_loaded()
	var idx := clampi(state_id, 0, BY_ID.size() - 1)
	return BY_ID[idx] as Dictionary


static func get_by_name(state_name: String) -> Dictionary:
	ensure_loaded()
	return STATES.get(state_name, BY_ID[0]) as Dictionary


# Map a combat action + locomotion state into the unified `AnimState` enum.
static func resolve_state(combat_action: int, speed_sq: float, routed: bool, dead: bool) -> int:
	if dead:
		return AnimState.DEATH
	if routed:
		return AnimState.ROUT_FLEE
	match combat_action:
		CombatActions.Action.LIGHT_ATTACK: return AnimState.LIGHT_ATTACK
		CombatActions.Action.HEAVY_ATTACK: return AnimState.HEAVY_ATTACK
		CombatActions.Action.RANGED_SHOT:  return AnimState.RANGED_SHOT
		CombatActions.Action.DODGE:        return AnimState.DODGE
		CombatActions.Action.BLOCK:        return AnimState.BLOCK
		CombatActions.Action.PARRY:        return AnimState.PARRY
		CombatActions.Action.STAGGERED:    return AnimState.STAGGERED
		_:
			if speed_sq > 56.0: # > ~7.5 m/s (cavalry / sprint)
				return AnimState.RUN
			if speed_sq > 0.25:
				return AnimState.WALK
			return AnimState.IDLE


# Returns a 16-entry PackedVector4Array (or Array[Vector4]) for GPU uniform LUT:
# each entry is Vector4(start_frame, end_frame, fps, 1.0 if loop else 0.0).
static func gpu_clip_table() -> Array[Vector4]:
	ensure_loaded()
	var out: Array[Vector4] = []
	out.resize(16)
	for i in 16:
		var st: Dictionary = BY_ID[i]
		out[i] = Vector4(
			float(st["start_frame"]),
			float(st["end_frame"]),
			float(st["fps"]),
			1.0 if bool(st["loop"]) else 0.0
		)
	return out
