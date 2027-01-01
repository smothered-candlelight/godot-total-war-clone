class_name CombatActions
extends RefCounted

# ---------------------------------------------------------------------------
# Brawlhalla-inspired Single-Action Frame Combat System (Phase 20).
#
# On any given combat beat, a unit commits to ONE action at a time:
#   IDLE, LIGHT_ATTACK, HEAVY_ATTACK, RANGED_SHOT, DODGE, BLOCK, PARRY, STAGGERED
#
# Every action advances through explicit phases:
#   STARTUP  -> wind-up (interruptible / telegraphed to opponent)
#   ACTIVE   -> hitbox or invulnerability / guard / parry window is live
#   RECOVERY -> cooldown before the unit may pick its next action
#
# Punish-window dynamics:
#   * `DODGE` has a brief total cycle (`0.38 s`) — if a defender dodges an
#     opponent's `HEAVY_ATTACK` (recovery `0.50 s`) or `LIGHT_ATTACK` (recovery
#     `0.28 s`), the defender exits cooldown first and gets a clean counter-hit
#     before the attacker can block, parry, or dodge again.
#   * `PARRY` has a tighter active window than `BLOCK`, but catching a melee
#     strike during `PARRY.ACTIVE` negates 100% of damage and inflicts
#     `STAGGERED` (`0.45 s` hitstun) on the attacker.
#   * Unit `atk_rate` acts like Brawlhalla's Dexterity, scaling recovery times.
# ---------------------------------------------------------------------------

const Personalities := preload("res://scripts/personalities.gd")

enum Action {
	IDLE,
	LIGHT_ATTACK,
	HEAVY_ATTACK,
	RANGED_SHOT,
	DODGE,
	BLOCK,
	PARRY,
	STAGGERED,
}

enum Phase {
	NONE,
	STARTUP,
	ACTIVE,
	RECOVERY,
}

# Base timing table (seconds) at atk_rate = 1.0: [startup, active, recovery, dmg_mult]
const TIMINGS := {
	Action.LIGHT_ATTACK: [0.12, 0.08, 0.28, 0.90],
	Action.HEAVY_ATTACK: [0.28, 0.12, 0.50, 1.48],
	Action.RANGED_SHOT:  [0.10, 0.06, 0.64, 1.00],
	Action.DODGE:        [0.03, 0.22, 0.13, 0.00],
	Action.BLOCK:        [0.05, 0.34, 0.20, 0.00],
	Action.PARRY:        [0.04, 0.16, 0.24, 0.00],
	Action.STAGGERED:    [0.00, 0.00, 0.45, 0.00],
}

const ACTION_NAMES := {
	Action.IDLE: "Idle",
	Action.LIGHT_ATTACK: "Light Attack",
	Action.HEAVY_ATTACK: "Heavy Attack",
	Action.RANGED_SHOT: "Ranged Shot",
	Action.DODGE: "Dodge",
	Action.BLOCK: "Block",
	Action.PARRY: "Parry",
	Action.STAGGERED: "Staggered",
}

const PHASE_NAMES := {
	Phase.NONE: "",
	Phase.STARTUP: "Startup",
	Phase.ACTIVE: "Active",
	Phase.RECOVERY: "Recovery",
}


static func action_name(act: int) -> String:
	return str(ACTION_NAMES.get(act, "Idle"))


static func phase_name(ph: int) -> String:
	return str(PHASE_NAMES.get(ph, ""))


# Compute [startup, active, recovery] scaled by unit's `atk_rate` (Dexterity).
static func scaled_timings(act: int, atk_rate: float) -> Array:
	var base: Array = TIMINGS.get(act, [0.12, 0.08, 0.28, 1.0])
	var rate := clampf(atk_rate, 0.35, 3.0)
	var dex_scale := 1.0 / sqrt(rate)
	if act == Action.RANGED_SHOT:
		# Keep ranged fire cadence closely matched to 1.0 / atk_rate.
		var total := 1.0 / maxf(atk_rate, 0.1)
		var su := minf(float(base[0]), total * 0.2)
		var ac := minf(float(base[1]), total * 0.15)
		var rec := maxf(total - su - ac, 0.12)
		return [su, ac, rec, float(base[3])]
	if act == Action.DODGE or act == Action.STAGGERED:
		return [float(base[0]), float(base[1]), float(base[2]) * clampf(dex_scale, 0.75, 1.25), float(base[3])]
	return [
		float(base[0]) * clampf(dex_scale, 0.7, 1.3),
		float(base[1]),
		float(base[2]) * clampf(dex_scale, 0.6, 1.5),
		float(base[3]),
	]


# Select the next single action for an `IDLE` unit in combat range, combining
# opponent state (reactive defense vs punish window), unit stats, and 16-type
# personality weights.
static func choose_action(unit, enemy, data: Dictionary, is_ranged: bool) -> int:
	if is_ranged:
		return Action.RANGED_SHOT

	var prof: Dictionary = Personalities.get_profile(str(unit.personality_id))
	var w: Dictionary = prof.get("weights", {})
	var w_light := maxf(float(w.get("light", 1.0)), 0.1)
	var w_heavy := maxf(float(w.get("heavy", 1.0)), 0.1)
	var w_dodge := maxf(float(w.get("dodge", 1.0)), 0.05)
	var w_block := maxf(float(w.get("block", 1.0)), 0.05)
	var w_parry := maxf(float(w.get("parry", 1.0)), 0.05)

	var enemy_winding_up := false
	var enemy_vulnerable := false
	if enemy != null and is_instance_valid(enemy) and not enemy.is_building:
		var e_act: int = int(enemy.combat_action)
		var e_ph: int = int(enemy.combat_phase)
		if (e_act == Action.LIGHT_ATTACK or e_act == Action.HEAVY_ATTACK) and e_ph == Phase.STARTUP:
			enemy_winding_up = true
		elif e_act == Action.STAGGERED or e_ph == Phase.RECOVERY:
			enemy_vulnerable = true

	# Punish window! Opponent is recovering or staggered -> commit to attack.
	if enemy_vulnerable:
		var h_bias := w_heavy * (1.35 if int(enemy.combat_action) == Action.STAGGERED else 0.9)
		return Action.HEAVY_ATTACK if randf() < h_bias / (w_light + h_bias) else Action.LIGHT_ATTACK

	# Scale defensive action probabilities by unit's defensive stats & opponent wind-up.
	var stat_dodge := clampf(float(data.get("dodge", 0.0)), 0.0, 0.85) + 0.06
	var stat_block := clampf(float(data.get("block", 0.0)), 0.0, 0.85) + 0.05
	var stat_parry := clampf(float(data.get("parry", 0.0)), 0.0, 0.85) + 0.04
	var def_boost := 2.4 if enemy_winding_up else 0.45

	var p_light := w_light * 1.1
	var p_heavy := w_heavy * 0.55
	var p_dodge := w_dodge * stat_dodge * def_boost
	var p_block := w_block * stat_block * def_boost
	var p_parry := w_parry * stat_parry * def_boost

	var total := p_light + p_heavy + p_dodge + p_block + p_parry
	var roll := randf() * total
	if roll < p_light:
		return Action.LIGHT_ATTACK
	roll -= p_light
	if roll < p_heavy:
		return Action.HEAVY_ATTACK
	roll -= p_heavy
	if roll < p_dodge:
		return Action.DODGE
	roll -= p_dodge
	if roll < p_block:
		return Action.BLOCK
	return Action.PARRY
