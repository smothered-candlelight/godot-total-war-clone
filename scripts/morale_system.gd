class_name MoraleSystem
extends RefCounted

# ---------------------------------------------------------------------------
# Stronger Battlefield Morale System (Phase 20).
#
# Calibrated so armies with average/low morale stats break around 10–20% army
# casualties instead of fighting to near-annihilation:
#   * Army-wide casualty shock: steep penalty once losses cross 10–20%.
#   * Local contagion: nearby ally deaths and routs deal immediate AoE morale
#     shock so failing flanks trigger authentic chain-routs.
#   * Local outnumbered pressure: being outnumbered in close quarters steadily
#     erodes morale.
#   * Duel swings: winning or losing a duel creates strong AoE + army-wide
#     morale shifts.
# ---------------------------------------------------------------------------

const Personalities := preload("res://scripts/personalities.gd")

const CONTAGION_RADIUS := 14.0
const ALLY_DEATH_SHOCK := 14.0
const ALLY_ROUT_SHOCK := 10.0
const DUEL_AOE_RADIUS := 22.0
const DUEL_WIN_AOE := 22.0
const DUEL_WIN_ARMY := 8.0
const DUEL_LOSS_AOE := -26.0
const DUEL_LOSS_ARMY := -12.0
const DUEL_RETREAT_AOE := -10.0
const DUEL_RETREAT_ARMY := -4.0

# Continuous army-wide morale pressure per team (0..80), applied smoothly.
var army_shock := {0: 0.0, 1: 0.0}
var _last_casualty_step := {0: 0, 1: 0}
var _tick_accum := 0.0


func reset() -> void:
	army_shock = {0: 0.0, 1: 0.0}
	_last_casualty_step = {0: 0, 1: 0}
	_tick_accum = 0.0


func casualty_fraction(team: int, initial_fighters: int, living_fighters: int,
		escaped: int = 0) -> float:
	if initial_fighters <= 0:
		return 0.0
	var lost := maxi(initial_fighters - living_fighters - escaped, 0)
	return clampf(float(lost) / float(initial_fighters), 0.0, 1.0)


# Non-linear army casualty shock curve:
#   * 0%–8% losses: light pressure (0..8)
#   * 10% losses:   ~18 morale pressure
#   * 15% losses:   ~36 morale pressure
#   * 20% losses:   ~52 morale pressure (breaks average/low morale ~70–80 armies!)
static func army_casualty_pressure(cas_frac: float) -> float:
	if cas_frac <= 0.0:
		return 0.0
	if cas_frac <= 0.08:
		return cas_frac * 100.0
	return minf(8.0 + (cas_frac - 0.08) * 365.0, 75.0)


func apply_resilience(unit, raw_delta: float) -> float:
	if raw_delta >= 0.0:
		return raw_delta
	var prof: Dictionary = Personalities.get_profile(str(unit.personality_id))
	var res := clampf(float(prof.get("morale_resilience", 1.0)), 0.5, 1.6)
	return raw_delta * res


# Called periodically by BattleManager (`sim_delta > 0`). Applies army-wide
# casualty wave shocks as army losses cross 10–20% thresholds.
func tick(mgr, sim_delta: float) -> void:
	if mgr == null or sim_delta <= 0.0:
		return
	_tick_accum += sim_delta
	if _tick_accum < 0.35:
		return
	var step_dt := _tick_accum
	_tick_accum = 0.0

	for team in [0, 1]:
		var list: Array = mgr.player_units if team == 0 else mgr.enemy_units
		var init_n := int(mgr._initial_fighters.get(team, 0))
		if init_n < 5:
			continue # skip tiny duel/smoke spawns so 1v1 tests don't instant-rout
		var alive_n := int(mgr._count_fighters(list))
		var esc_n := int(mgr.escaped_survivors.get(team, 0))
		var cas_frac := casualty_fraction(team, init_n, alive_n, esc_n)
		var target_shock := army_casualty_pressure(cas_frac)
		var prev_shock := float(army_shock.get(team, 0.0))
		if target_shock > prev_shock + 0.5:
			var wave := target_shock - prev_shock
			army_shock[team] = target_shock
			for u in list:
				if u == null or not is_instance_valid(u) or u.dead or u.is_building or u.routed:
					continue
				u.adjust_morale(apply_resilience(u, -wave))
		# Ongoing outnumbered pressure in dense melees (reads Verlet SoA slots
		# directly — zero temporary Array allocations at 2,000+ units).
		var v = mgr.sim.verlet
		if v != null and v.count > 0:
			for u in list:
				if u == null or not is_instance_valid(u) or u.dead or u.is_building or u.routed:
					continue
				if not bool(u._fighting):
					continue
				var slot: int = v.slot_for(u.sim_index)
				if slot < 0:
					continue
				var allies := 0
				var foes := 0
				for k in range(v.offsets[slot], v.offsets[slot + 1]):
					var j: int = v.neighbors[k]
					if int(v.is_static[j]) == 1:
						continue
					if int(v.team[j]) == team:
						allies += 1
					else:
						foes += 1
				if foes > allies + 1:
					var drain := -float(foes - allies) * 2.4 * step_dt
					u.adjust_morale(apply_resilience(u, drain))


# Immediate AoE morale contagion when a unit is killed (O(k) via spatial grid).
func on_unit_killed(mgr, victim) -> void:
	if mgr == null or victim == null or victim.is_building:
		return
	var team := int(victim.team)
	var vpos: Vector3 = victim.global_position
	var r2 := CONTAGION_RADIUS * CONTAGION_RADIUS
	var full_list: Array = mgr.player_units if team == 0 else mgr.enemy_units
	var use_grid: bool = full_list.size() >= 100 and mgr.sim != null \
			and mgr.sim.has_method("grid_nearby_in_radius") \
			and mgr.sim.sim_grid != null and mgr.sim.sim_grid.count > 0
	var candidates: Array = mgr.sim.grid_nearby_in_radius(vpos, CONTAGION_RADIUS, team) if use_grid else full_list
	for u in candidates:
		if u == null or u == victim or not is_instance_valid(u) or u.dead or u.is_building or u.routed:
			continue
		var d: Vector3 = u.global_position - vpos
		d.y = 0.0
		var d2 := d.length_squared()
		if d2 <= r2:
			var falloff := 1.0 - (sqrt(d2) / CONTAGION_RADIUS) * 0.5
			u.adjust_morale(apply_resilience(u, -ALLY_DEATH_SHOCK * falloff))


# Immediate AoE morale contagion when a friendly unit breaks and routs (O(k) via spatial grid).
func on_unit_routed(mgr, router) -> void:
	if mgr == null or router == null or router.is_building:
		return
	var team := int(router.team)
	var rpos: Vector3 = router.global_position
	var r2 := CONTAGION_RADIUS * CONTAGION_RADIUS
	var full_list: Array = mgr.player_units if team == 0 else mgr.enemy_units
	var use_grid: bool = full_list.size() >= 100 and mgr.sim != null \
			and mgr.sim.has_method("grid_nearby_in_radius") \
			and mgr.sim.sim_grid != null and mgr.sim.sim_grid.count > 0
	var candidates: Array = mgr.sim.grid_nearby_in_radius(rpos, CONTAGION_RADIUS, team) if use_grid else full_list
	for u in candidates:
		if u == null or u == router or not is_instance_valid(u) or u.dead or u.is_building or u.routed:
			continue
		var d: Vector3 = u.global_position - rpos
		d.y = 0.0
		var d2 := d.length_squared()
		if d2 <= r2:
			var falloff := 1.0 - (sqrt(d2) / CONTAGION_RADIUS) * 0.5
			u.adjust_morale(apply_resilience(u, -ALLY_ROUT_SHOCK * falloff))


# Strong morale swing upon duel resolution (`outcome`: "death" | "rout" | "retreat").
func on_duel_resolved(mgr, winner, loser, center: Vector3, outcome: String) -> void:
	if mgr == null:
		return
	var win_team := int(winner.team) if (winner != null and is_instance_valid(winner)) else -1
	var lose_team := int(loser.team) if (loser != null and is_instance_valid(loser)) else -1
	var aoe_loss := DUEL_RETREAT_AOE if outcome == "retreat" else DUEL_LOSS_AOE
	var army_loss := DUEL_RETREAT_ARMY if outcome == "retreat" else DUEL_LOSS_ARMY
	var r2 := DUEL_AOE_RADIUS * DUEL_AOE_RADIUS

	if win_team >= 0:
		var wlist: Array = mgr.player_units if win_team == 0 else mgr.enemy_units
		for u in wlist:
			if u == null or not is_instance_valid(u) or u.dead or u.is_building:
				continue
			var d: Vector3 = u.global_position - center
			d.y = 0.0
			var boost := DUEL_WIN_ARMY + (DUEL_WIN_AOE if d.length_squared() <= r2 else 0.0)
			u.adjust_morale(boost)

	if lose_team >= 0:
		var llist: Array = mgr.player_units if lose_team == 0 else mgr.enemy_units
		for u in llist:
			if u == null or not is_instance_valid(u) or u.dead or u.is_building or u.routed:
				continue
			var d: Vector3 = u.global_position - center
			d.y = 0.0
			var shock := army_loss + (aoe_loss if d.length_squared() <= r2 else 0.0)
			u.adjust_morale(apply_resilience(u, shock))
