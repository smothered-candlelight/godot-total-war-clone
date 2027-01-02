class_name CharacterDNA
extends RefCounted

# ---------------------------------------------------------------------------
# Deterministic GNM v4 Body & Face DNA Generator (Milestone 1).
#
# Stores immutable biological identity as a single 32-bit `dna_seed` in the
# cold sidecar (`AppearanceStore`). Whenever a soldier is promoted to LOD 0/1
# or edited in the Character Creator, `generate(dna_seed)` deterministically
# reconstructs 28 curated GNM morph weights, height/build scales, skin tone,
# and hair color without bloating hot simulation buffers or touching Godot's
# global RNG state.
# ---------------------------------------------------------------------------

const MORPH_KEYS: Array[String] = [
	# General / Overall proportions (2)
	"height",
	"build",
	# Torso proportions (6)
	"shoulder_width",
	"chest_depth",
	"waist_width",
	"hip_width",
	"neck_thickness",
	"muscle_mass",
	# Arms proportions (4)
	"arm_length",
	"upper_arm_bulk",
	"forearm_bulk",
	"hand_size",
	# Legs proportions (4)
	"leg_length",
	"thigh_bulk",
	"calf_bulk",
	"foot_size",
	# Facial structure (19)
	"head_scale",
	"forehead_slope",
	"brow_ridge",
	"brow_height",
	"eye_size",
	"eye_spacing",
	"eye_tilt",
	"cheekbone_width",
	"cheekbone_height",
	"nose_length",
	"nose_width",
	"nose_bridge",
	"jaw_width",
	"jaw_height",
	"chin_length",
	"chin_prominence",
	"mouth_width",
	"lip_fullness",
	"ear_size",
]

# Categorized morph groups for the Character Creator tab layout.
const MORPH_TABS := {
	"General": ["height", "build"],
	"Face": [
		"head_scale", "forehead_slope", "brow_ridge", "brow_height",
		"eye_size", "eye_spacing", "eye_tilt",
		"cheekbone_width", "cheekbone_height",
		"nose_length", "nose_width", "nose_bridge",
		"jaw_width", "jaw_height", "chin_length", "chin_prominence",
		"mouth_width", "lip_fullness", "ear_size",
	],
	"Torso": [
		"shoulder_width", "chest_depth", "waist_width",
		"hip_width", "neck_thickness", "muscle_mass",
	],
	"Arms": [
		"arm_length", "upper_arm_bulk", "forearm_bulk", "hand_size",
	],
	"Legs": [
		"leg_length", "thigh_bulk", "calf_bulk", "foot_size",
	],
}

# Natural human skin tone anchors interpolated deterministically per seed.
const SKIN_PALETTE: Array[Color] = [
	Color(0.92, 0.78, 0.66),
	Color(0.86, 0.69, 0.55),
	Color(0.80, 0.62, 0.47),
	Color(0.73, 0.54, 0.39),
	Color(0.64, 0.46, 0.33),
	Color(0.52, 0.36, 0.25),
]

const HAIR_PALETTE: Array[Color] = [
	Color(0.08, 0.07, 0.07),
	Color(0.14, 0.11, 0.09),
	Color(0.22, 0.16, 0.12),
	Color(0.32, 0.24, 0.17),
	Color(0.45, 0.42, 0.39), # veteran greying
]


# Pure SplitMix-style 32-bit hash (deterministic across platforms & runs).
static func _mix_u32(x: int) -> int:
	var v: int = x & 0xFFFFFFFF
	v = ((v ^ (v >> 16)) * 0x7FEB352D) & 0xFFFFFFFF
	v = ((v ^ (v >> 15)) * 0x846CA68B) & 0xFFFFFFFF
	v = (v ^ (v >> 16)) & 0xFFFFFFFF
	return v


static func _unit_float(seed_val: int, salt: int) -> float:
	var h := _mix_u32(seed_val ^ ((salt + 1) * 0x9E3779B9))
	return float(h & 0x00FFFFFF) / 16777216.0


# Bell-curved [0..1] sample (mean 0.5) so procedural troops look grounded and
# natural while retaining distinct individuals.
static func _bell_float(seed_val: int, salt: int) -> float:
	var a := _unit_float(seed_val, salt * 2)
	var b := _unit_float(seed_val, salt * 2 + 1)
	return clampf((a + b) * 0.5, 0.0, 1.0)


# Deterministically derive a unit's immutable `dna_seed` from its spawn id and
# optional battle seed.
static func make_seed(unit_id: int, salt: int = 0x51A7F00D) -> int:
	var h := _mix_u32((unit_id + 1) * 0x27D4EB2D ^ salt)
	return (h & 0x7FFFFFFF) | 1


# Regenerate full GNM appearance biology from `dna_seed`.
static func generate(dna_seed: int, overrides: Dictionary = {}) -> Dictionary:
	var weights := {}
	for i in MORPH_KEYS.size():
		var k := MORPH_KEYS[i]
		weights[k] = _bell_float(dna_seed, i + 10)
	for ok in overrides:
		var ks := str(ok)
		if weights.has(ks):
			weights[ks] = clampf(float(overrides[ok]), 0.0, 1.0)

	var h_w := float(weights["height"])
	var b_w := float(weights["build"])
	var height_scale := lerpf(0.91, 1.11, h_w)
	var build_scale := lerpf(0.88, 1.14, b_w)

	var skin_t := _unit_float(dna_seed, 201)
	var s_f := skin_t * float(SKIN_PALETTE.size() - 1)
	var s0 := clampi(int(floorf(s_f)), 0, SKIN_PALETTE.size() - 2)
	var skin_col := SKIN_PALETTE[s0].lerp(SKIN_PALETTE[s0 + 1], s_f - float(s0))
	# Subtle warmth variation per soldier
	var warmth := (_unit_float(dna_seed, 202) - 0.5) * 0.05
	skin_col = Color(
		clampf(skin_col.r + warmth, 0.1, 1.0),
		clampf(skin_col.g + warmth * 0.3, 0.1, 1.0),
		clampf(skin_col.b - warmth * 0.4, 0.1, 1.0),
		1.0
	)

	var hair_r := _unit_float(dna_seed, 203)
	var h_idx := 0
	if hair_r > 0.90:
		h_idx = 4
	elif hair_r > 0.72:
		h_idx = 3
	elif hair_r > 0.48:
		h_idx = 2
	elif hair_r > 0.22:
		h_idx = 1
	var hair_col := HAIR_PALETTE[h_idx]

	return {
		"dna_seed": dna_seed,
		"gnm_weights": weights,
		"height_scale": height_scale,
		"build_scale": build_scale,
		"skin_tone": skin_col,
		"hair_color": hair_col,
	}


# Fast scale-only derivation for LOD 2 instance setup without allocating dicts.
static func derive_scales(dna_seed: int) -> Vector2:
	var h_w := _bell_float(dna_seed, 10) # MORPH_KEYS[0] == "height"
	var b_w := _bell_float(dna_seed, 11) # MORPH_KEYS[1] == "build"
	return Vector2(lerpf(0.91, 1.11, h_w), lerpf(0.88, 1.14, b_w))


# Pack/unpack RGBA8 inside a 32-bit int (R in low byte, A in high byte).
static func pack_rgba8(c: Color) -> int:
	var r := clampi(int(roundf(c.r * 255.0)), 0, 255)
	var g := clampi(int(roundf(c.g * 255.0)), 0, 255)
	var b := clampi(int(roundf(c.b * 255.0)), 0, 255)
	var a := clampi(int(roundf(c.a * 255.0)), 0, 255)
	return r | (g << 8) | (b << 16) | (a << 24)


static func unpack_rgba8(packed: int) -> Color:
	return Color(
		float(packed & 0xFF) / 255.0,
		float((packed >> 8) & 0xFF) / 255.0,
		float((packed >> 16) & 0xFF) / 255.0,
		float((packed >> 24) & 0xFF) / 255.0
	)


# Pack (height_scale, build_scale) into two 16-bit fixed-point channels (0..4.0).
static func pack_scale(height_scale: float, build_scale: float) -> int:
	var hq := clampi(int(roundf(clampf(height_scale, 0.25, 3.5) * 16384.0)), 0, 65535)
	var bq := clampi(int(roundf(clampf(build_scale, 0.25, 3.5) * 16384.0)), 0, 65535)
	return hq | (bq << 16)


static func unpack_scale(packed: int) -> Vector2:
	var hq := packed & 0xFFFF
	var bq := (packed >> 16) & 0xFFFF
	if hq == 0 and bq == 0:
		return Vector2.ONE
	return Vector2(float(hq) / 16384.0, float(bq) / 16384.0)


# Float-safe scale pack for GPU `INSTANCE_CUSTOM.w` (exact inside 24-bit float mantissa):
# encodes height_scale (0.5..1.5 -> 0..255) and build_scale (0.5..1.5 -> 0..255).
static func pack_scale_gpu(height_scale: float, build_scale: float) -> float:
	var h8 := clampi(int(roundf((clampf(height_scale, 0.5, 1.5) - 0.5) * 255.0)), 0, 255)
	var b8 := clampi(int(roundf((clampf(build_scale, 0.5, 1.5) - 0.5) * 255.0)), 0, 255)
	return float(h8 + b8 * 256)


static func parse_hex_color(hex_str: String, fallback: Color = Color.WHITE) -> Color:
	var s := hex_str.strip_edges()
	if s.is_empty():
		return fallback
	if Color.html_is_valid(s):
		return Color.html(s)
	return fallback


static func to_dict(dna: Dictionary) -> Dictionary:
	var out_w := {}
	var src_w = dna.get("gnm_weights", {})
	if src_w is Dictionary:
		for k in src_w:
			out_w[str(k)] = snappedf(float(src_w[k]), 0.001)
	var skin: Color = dna.get("skin_tone", SKIN_PALETTE[1]) as Color
	var hair: Color = dna.get("hair_color", HAIR_PALETTE[0]) as Color
	return {
		"dna_seed": int(dna.get("dna_seed", 1)),
		"gnm_weights": out_w,
		"height_scale": snappedf(float(dna.get("height_scale", 1.0)), 0.001),
		"build_scale": snappedf(float(dna.get("build_scale", 1.0)), 0.001),
		"skin_tint": "#" + skin.to_html(false),
		"hair_tint": "#" + hair.to_html(false),
	}


static func from_dict(d: Dictionary) -> Dictionary:
	var seed_val := int(d.get("dna_seed", 1))
	var overrides: Dictionary = d.get("gnm_weights", {}) if d.get("gnm_weights") is Dictionary else {}
	var res := generate(seed_val, overrides)
	if d.has("height_scale"):
		res["height_scale"] = clampf(float(d["height_scale"]), 0.5, 1.5)
	if d.has("build_scale"):
		res["build_scale"] = clampf(float(d["build_scale"]), 0.5, 1.5)
	if d.has("skin_tint"):
		res["skin_tone"] = parse_hex_color(str(d["skin_tint"]), res["skin_tone"] as Color)
	if d.has("hair_tint"):
		res["hair_color"] = parse_hex_color(str(d["hair_tint"]), res["hair_color"] as Color)
	return res
