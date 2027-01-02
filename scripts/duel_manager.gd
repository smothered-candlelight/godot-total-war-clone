class_name DuelManager
extends RefCounted

# ---------------------------------------------------------------------------
# Individual Duels System (Phase 20).
#
# Personality-driven 1v1 duels inside larger battles:
#   * Challenge & accept/refuse decisions scale with both units' 16-type
#     personality weights (`duel_challenge`, `duel_accept`), HP, and morale.
#   * Active duels create a visual golden ring and soft RVO2 exclusion obstacle
#     so surrounding units avoid interfering (leaving a clean hook for future
#     unit-relationship rescue mechanics).
#   * Duels can conclude by:
#       1. Death of one duelist
#       2. Morale break (rout) of one duelist
#       3. Personality-driven tactical retreat (disengaging cleanly before death)
#   * Duel outcomes trigger strong AoE + army-wide morale swings via MoraleSystem.
# ---------------------------------------------------------------------------

const Personalities := preload("res://scripts/personalities.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const Loc := preload("res://scripts/loc.gd")

const DUEL_RING_RADIUS := 4.2
const DUEL_CHALLENGE_RANGE := 4.8
const MEGA_DUEL_CHALLENGE_RANGE := 6.5
const DUEL_COOLDOWN := 14.0
const REFUSE_MORALE_HIT := -6.0

var active_duels: Array = [] # Array of {id, is_mega, a, b, slot_a, slot_b, name_a, name_b, team_a, team_b, center, radius, elapsed, ring}
var _cooldown_until := {}    # instance_id or (-1000000 - slot) -> sim clock time
var _mega_dueling_slots := {} # slot -> true
var _check_timer := 0.0
var _sim_clock := 0.0
var _next_duel_id := 1
var enabled := true
var duels_started := 0
var duels_resolved := 0


func reset() -> void:
	for d in active_duels:
		_free_ring(d.get("ring", null))
	active_duels.clear()
	_cooldown_until.clear()
	_mega_dueling_slots.clear()
	_check_timer = 0.0
	_sim_clock = 0.0
	_next_duel_id = 1
	duels_started = 0
	duels_resolved = 0


func tick(mgr, sim_delta: float) -> void:
	if mgr == null or sim_delta <= 0.0:
		return
	_sim_clock += sim_delta
	_update_active_duels(mgr, sim_delta)
	if not enabled:
		return
	_check_timer -= sim_delta
	if _check_timer <= 0.0:
		_check_timer = 0.75
		_scan_for_challenges(mgr)


func _update_active_duels(mgr, sim_delta: float) -> void:
	for i in range(active_duels.size() - 1, -1, -1):
		var d: Dictionary = active_duels[i]
		var a = d["a"]
		var b = d["b"]
		d["elapsed"] = float(d["elapsed"]) + sim_delta
		var a_ok: bool = a != null and is_instance_valid(a) and not a.dead
		var b_ok: bool = b != null and is_instance_valid(b) and not b.dead

		if not a_ok and not b_ok:
			_end_duel_at(i, mgr, null, null, "death")
			continue
		if not a_ok:
			_end_duel_at(i, mgr, b, a, "death")
			continue
		if not b_ok:
			_end_duel_at(i, mgr, a, b, "death")
			continue
		if a.routed:
			_end_duel_at(i, mgr, b, a, "rout")
			continue
		if b.routed:
			_end_duel_at(i, mgr, a, b, "rout")
			continue

		# Update duel center between the two fighters.
		var center: Vector3 = (a.global_position + b.global_position) * 0.5
		d["center"] = center
		var ring = d.get("ring", null)
		if ring != null and is_instance_valid(ring):
			(ring as Node3D).global_position = Vector3(center.x, center.y + 0.14, center.z)

		# Personality-driven tactical retreat check (duels don't require death!).
		if float(d["elapsed"]) >= 2.0:
			if _should_tactical_retreat(a, b):
				_perform_tactical_retreat(a, b)
				_end_duel_at(i, mgr, b, a, "retreat")
				continue
			if _should_tactical_retreat(b, a):
				_perform_tactical_retreat(b, a)
				_end_duel_at(i, mgr, a, b, "retreat")
				continue


func _should_tactical_retreat(u, opp) -> bool:
	var hp_ratio := clampf(float(u.hp) / maxf(float(u.max_hp), 1.0), 0.0, 1.0)
	var opp_ratio := clampf(float(opp.hp) / maxf(float(opp.max_hp), 1.0), 0.0, 1.0)
	if hp_ratio > 0.42 or hp_ratio >= opp_ratio - 0.12:
		return false
	var prof: Dictionary = Personalities.get_profile(str(u.personality_id))
	var ret_w := float(prof.get("tactical_retreat", 0.35))
	# Check probability scaled smoothly per tick (~0.75s cadence / continuous).
	return randf() < ret_w * (0.45 - hp_ratio) * 0.5


func _perform_tactical_retreat(retreater, opp) -> void:
	var away: Vector3 = retreater.global_position - opp.global_position
	away.y = 0.0
	away = away.normalized() if away.length_squared() > 0.01 else Vector3(-1.0, 0.0, 0.0)
	retreater.command_move(retreater.global_position + away * 10.0, Vector3.ZERO)


func _end_duel_at(idx: int, mgr, winner, loser, outcome: String) -> void:
	var d: Dictionary = active_duels[idx]
	var a = d["a"]
	var b = d["b"]
	var center: Vector3 = d["center"]
	_free_ring(d.get("ring", null))
	active_duels.remove_at(idx)

	for u in [a, b]:
		if u != null and is_instance_valid(u):
			u.duel_partner = null
			_cooldown_until[u.get_instance_id()] = _sim_clock + DUEL_COOLDOWN

	duels_resolved += 1
	var w_name := _display_name_standard(mgr, winner) if winner != null else ""
	var l_name := _display_name_standard(mgr, loser) if loser != null else ""
	var w_team := int(winner.team) if (winner != null and is_instance_valid(winner)) else -1
	if mgr != null and mgr.has_method("on_duel_resolved"):
		mgr.on_duel_resolved(winner, loser, center, outcome)
	if mgr != null and mgr.has_method("_emit_mod_hook"):
		mgr._emit_mod_hook("duel_ended", {
			"mgr": mgr,
			"duel_id": int(d.get("id", 0)),
			"center": center,
			"winner_name": w_name,
			"loser_name": l_name,
			"winner_team": w_team,
			"outcome": outcome,
			"is_mega": false,
		})


func _scan_for_challenges(mgr) -> void:
	if active_duels.size() >= 12:
		return
	for u in mgr.player_units:
		if not _eligible_for_duel(u):
			continue
		var foe = u.cached_enemy
		if not _eligible_for_duel(foe):
			continue
		if int(foe.team) == int(u.team):
			continue
		if u.global_position.distance_to(foe.global_position) > DUEL_CHALLENGE_RANGE:
			continue
		var prof: Dictionary = Personalities.get_profile(str(u.personality_id))
		var ch_prob := float(prof.get("duel_challenge", 0.2)) * 0.25
		if randf() < ch_prob:
			attempt_duel(mgr, u, foe)
			if active_duels.size() >= 12:
				return


func _eligible_for_duel(u) -> bool:
	if u == null or not is_instance_valid(u) or u.dead or u.routed or u.retreating or u.is_building:
		return false
	if u.duel_partner != null:
		return false
	if bool(UnitData.get_data(str(u.type_id)).get("ranged", false)):
		return false
	if float(_cooldown_until.get(u.get_instance_id(), -999.0)) > _sim_clock:
		return false
	return true


# Personality-driven duel challenge & acceptance/refusal. Returns true if a
# duel started, false if refused or ineligible. `force_accept` lets tests verify
# both accepted and refused paths deterministically.
func attempt_duel(mgr, challenger, target, force_decision: String = "") -> bool:
	if challenger == null or target == null or not is_instance_valid(challenger) or not is_instance_valid(target):
		return false
	if challenger.dead or target.dead or challenger.is_building or target.is_building:
		return false
	if challenger.duel_partner != null or target.duel_partner != null:
		return false

	var prof_t: Dictionary = Personalities.get_profile(str(target.personality_id))
	var acc_prob := float(prof_t.get("duel_accept", 0.55))
	var hp_t := clampf(float(target.hp) / maxf(float(target.max_hp), 1.0), 0.0, 1.0)
	acc_prob *= (0.5 + 0.5 * hp_t)
	var accepted := false
	if force_decision == "accept":
		accepted = true
	elif force_decision == "refuse":
		accepted = false
	else:
		accepted = randf() < acc_prob

	if not accepted:
		_cooldown_until[challenger.get_instance_id()] = _sim_clock + DUEL_COOLDOWN * 0.5
		_cooldown_until[target.get_instance_id()] = _sim_clock + DUEL_COOLDOWN * 0.5
		target.adjust_morale(REFUSE_MORALE_HIT)
		return false

	challenger.duel_partner = target
	target.duel_partner = challenger
	challenger.command_attack(target, false)
	target.command_attack(challenger, false)
	var center: Vector3 = (challenger.global_position + target.global_position) * 0.5
	var ring := _spawn_duel_ring(mgr, center)
	var did := _next_duel_id
	_next_duel_id += 1
	var name_a := _display_name_standard(mgr, challenger)
	var name_b := _display_name_standard(mgr, target)
	active_duels.append({
		"id": did,
		"is_mega": false,
		"a": challenger,
		"b": target,
		"slot_a": int(challenger.sim_index),
		"slot_b": int(target.sim_index),
		"name_a": name_a,
		"name_b": name_b,
		"team_a": int(challenger.team),
		"team_b": int(target.team),
		"center": center,
		"radius": DUEL_RING_RADIUS,
		"elapsed": 0.0,
		"ring": ring,
	})
	duels_started += 1
	if mgr != null and mgr.has_method("_emit_mod_hook"):
		mgr._emit_mod_hook("duel_started", {
			"mgr": mgr,
			"duel_id": did,
			"center": center,
			"name_a": name_a,
			"name_b": name_b,
			"team_a": int(challenger.team),
			"team_b": int(target.team),
			"is_mega": false,
			"slot_a": int(challenger.sim_index),
			"slot_b": int(target.sim_index),
			"a": challenger,
			"b": target,
		})
	return true


# ---------------------------------------------------------------------------
# Large-Scale MegaArmySim Duels (600–100,000+ units, zero GPU readback stalls!)
# ---------------------------------------------------------------------------

func tick_mega(mgr, mega_sim, sim_delta: float) -> void:
	if mgr == null or mega_sim == null or sim_delta <= 0.0:
		return
	_sim_clock += sim_delta
	_update_active_mega_duels(mgr, mega_sim, sim_delta)
	if not enabled:
		return
	_check_timer -= sim_delta
	if _check_timer <= 0.0:
		_check_timer = 0.85
		_scan_for_mega_challenges(mgr, mega_sim)


func _mega_cd_key(slot: int) -> int:
	return -1000000 - slot


func _mega_eligible(mega_sim, rf: PackedFloat32Array, slot: int) -> bool:
	if slot < 0 or slot >= int(mega_sim.count):
		return false
	if mega_sim.is_bldg[slot] != 0 or _mega_dueling_slots.has(slot):
		return false
	var o := slot * 8
	if o + 7 >= rf.size():
		return false
	var vf := int(roundf(rf[o + 5]))
	if (vf & (mega_sim.VIS_DEAD | mega_sim.VIS_ROUTED | mega_sim.VIS_ESCAPED)) != 0:
		return false
	if bool(UnitData.get_data(mega_sim.get_unit_type_id(slot)).get("ranged", false)):
		return false
	if float(_cooldown_until.get(_mega_cd_key(slot), -999.0)) > _sim_clock:
		return false
	return true


func _scan_for_mega_challenges(mgr, mega_sim) -> void:
	if active_duels.size() >= 12 or mega_sim.alive_team0 <= 0 or mega_sim.alive_team1 <= 0:
		return
	var rf: PackedFloat32Array = mega_sim.get_render_floats()
	var n: int = int(mega_sim.count)
	if n <= 1 or rf.size() < n * 8:
		return

	# Collect active melee front-line fighters from BOTH teams in one lightweight
	# pass over CPU-resident `render_floats` (runs once every ~0.85s, ZERO GPU stalls!).
	var front_0: Array[int] = []
	var front_1: Array[int] = []
	var store = mgr.appearance_store if mgr != null else null

	# Priority: named historical/custom commanders always get first consideration!
	if store != null:
		var p_n: int = mini(n, store.preset_id.size())
		for s in p_n:
			if store.preset_id[s] >= 0 and _mega_eligible(mega_sim, rf, s):
				if int(mega_sim.team[s]) == 0 and front_0.size() < 48:
					front_0.append(s)
				elif int(mega_sim.team[s]) == 1 and front_1.size() < 96:
					front_1.append(s)

	var dead_mask := int(mega_sim.VIS_DEAD) | int(mega_sim.VIS_ROUTED) | int(mega_sim.VIS_ESCAPED)
	var start_off := randi() % n
	for step_i in n:
		if front_0.size() >= 48 and front_1.size() >= 96:
			break
		var s := (start_off + step_i) % n
		var o := s * 8
		var st := int(floorf(maxf(rf[o + 7], 0.0)))
		if st < 3 or st > 9:
			continue
		if (int(roundf(rf[o + 5])) & dead_mask) != 0:
			continue
		var tm := int(mega_sim.team[s])
		if tm == 0:
			if front_0.size() < 48 and _mega_eligible(mega_sim, rf, s) and not front_0.has(s):
				front_0.append(s)
		elif tm == 1:
			if front_1.size() < 96 and _mega_eligible(mega_sim, rf, s) and not front_1.has(s):
				front_1.append(s)

	if front_0.is_empty() or front_1.is_empty():
		return

	var r2 := MEGA_DUEL_CHALLENGE_RANGE * MEGA_DUEL_CHALLENGE_RANGE
	for a in front_0:
		if active_duels.size() >= 12:
			return
		var oa := a * 8
		var pax := rf[oa]
		var paz := rf[oa + 2]
		var best_b := -1
		var best_d2 := r2
		for b in front_1:
			if _mega_dueling_slots.has(b):
				continue
			var ob := b * 8
			var dx := rf[ob] - pax
			var dz := rf[ob + 2] - paz
			var d2 := dx * dx + dz * dz
			if d2 < best_d2:
				best_d2 = d2
				best_b = b
		if best_b < 0:
			continue
		var prof_a: Dictionary = Personalities.get_profile(mega_sim.get_unit_personality(a))
		var is_hero: bool = (store != null and store.has_unit(a) and int(store.preset_id[a]) >= 0)
		var ch_prob := float(prof_a.get("duel_challenge", 0.25)) * (0.75 if is_hero else 0.45)
		if randf() < ch_prob:
			attempt_mega_duel(mgr, mega_sim, a, best_b)


func attempt_mega_duel(mgr, mega_sim, slot_a: int, slot_b: int, force_decision: String = "") -> bool:
	var rf: PackedFloat32Array = mega_sim.get_render_floats()
	if not _mega_eligible(mega_sim, rf, slot_a) or not _mega_eligible(mega_sim, rf, slot_b):
		return false
	var prof_b: Dictionary = Personalities.get_profile(mega_sim.get_unit_personality(slot_b))
	var hp_b := clampf(rf[slot_b * 8 + 6], 0.0, 1.0)
	var acc_prob := float(prof_b.get("duel_accept", 0.55)) * (0.5 + 0.5 * hp_b)
	var accepted := (force_decision == "accept") if not force_decision.is_empty() else (randf() < acc_prob)
	if not accepted:
		_cooldown_until[_mega_cd_key(slot_a)] = _sim_clock + DUEL_COOLDOWN * 0.5
		_cooldown_until[_mega_cd_key(slot_b)] = _sim_clock + DUEL_COOLDOWN * 0.5
		return false

	mega_sim.issue_attack_order(PackedInt32Array([slot_a]), slot_b)
	mega_sim.issue_attack_order(PackedInt32Array([slot_b]), slot_a)
	_mega_dueling_slots[slot_a] = true
	_mega_dueling_slots[slot_b] = true

	var oa := slot_a * 8
	var ob := slot_b * 8
	var pa := Vector3(rf[oa], rf[oa + 1], rf[oa + 2])
	var pb := Vector3(rf[ob], rf[ob + 1], rf[ob + 2])
	var center := (pa + pb) * 0.5
	var ring := _spawn_duel_ring(mgr, center)
	var did := _next_duel_id
	_next_duel_id += 1
	var name_a := _display_name_mega(mgr, mega_sim, slot_a)
	var name_b := _display_name_mega(mgr, mega_sim, slot_b)
	active_duels.append({
		"id": did,
		"is_mega": true,
		"a": null,
		"b": null,
		"slot_a": slot_a,
		"slot_b": slot_b,
		"name_a": name_a,
		"name_b": name_b,
		"team_a": int(mega_sim.team[slot_a]),
		"team_b": int(mega_sim.team[slot_b]),
		"center": center,
		"radius": DUEL_RING_RADIUS,
		"elapsed": 0.0,
		"ring": ring,
	})
	duels_started += 1
	if mgr != null and mgr.has_method("_emit_mod_hook"):
		mgr._emit_mod_hook("duel_started", {
			"mgr": mgr,
			"duel_id": did,
			"center": center,
			"name_a": name_a,
			"name_b": name_b,
			"team_a": int(mega_sim.team[slot_a]),
			"team_b": int(mega_sim.team[slot_b]),
			"is_mega": true,
			"slot_a": slot_a,
			"slot_b": slot_b,
		})
	return true


func _update_active_mega_duels(mgr, mega_sim, sim_delta: float) -> void:
	var rf: PackedFloat32Array = mega_sim.get_render_floats()
	for i in range(active_duels.size() - 1, -1, -1):
		var d: Dictionary = active_duels[i]
		if not bool(d.get("is_mega", false)):
			continue
		var sa := int(d["slot_a"])
		var sb := int(d["slot_b"])
		d["elapsed"] = float(d["elapsed"]) + sim_delta
		var oa := sa * 8
		var ob := sb * 8
		if oa + 7 >= rf.size() or ob + 7 >= rf.size():
			_end_mega_duel_at(i, mgr, mega_sim, -1, -1, "death")
			continue
		var vfa := int(roundf(rf[oa + 5]))
		var vfb := int(roundf(rf[ob + 5]))
		var dead_mask := int(mega_sim.VIS_DEAD) | int(mega_sim.VIS_ESCAPED)
		var a_dead := (vfa & dead_mask) != 0
		var b_dead := (vfb & dead_mask) != 0
		if a_dead and b_dead:
			_end_mega_duel_at(i, mgr, mega_sim, -1, -1, "death")
			continue
		if a_dead:
			_end_mega_duel_at(i, mgr, mega_sim, sb, sa, "death")
			continue
		if b_dead:
			_end_mega_duel_at(i, mgr, mega_sim, sa, sb, "death")
			continue
		if (vfa & mega_sim.VIS_ROUTED) != 0:
			_end_mega_duel_at(i, mgr, mega_sim, sb, sa, "rout")
			continue
		if (vfb & mega_sim.VIS_ROUTED) != 0:
			_end_mega_duel_at(i, mgr, mega_sim, sa, sb, "rout")
			continue

		var pa := Vector3(rf[oa], rf[oa + 1], rf[oa + 2])
		var pb := Vector3(rf[ob], rf[ob + 1], rf[ob + 2])
		# Disengage cleanly if duelists got pushed far apart (> 18m)
		if pa.distance_squared_to(pb) > 324.0:
			_end_mega_duel_at(i, mgr, mega_sim, -1, -1, "disengaged")
			continue

		var center := (pa + pb) * 0.5
		d["center"] = center
		var ring = d.get("ring", null)
		if ring != null and is_instance_valid(ring):
			(ring as Node3D).global_position = Vector3(center.x, center.y + 0.14, center.z)

		# Personality-driven tactical retreat check
		if float(d["elapsed"]) >= 2.5:
			var hpa := clampf(rf[oa + 6], 0.0, 1.0)
			var hpb := clampf(rf[ob + 6], 0.0, 1.0)
			if hpa <= 0.40 and hpa < hpb - 0.12:
				var rw := float(Personalities.get_profile(mega_sim.get_unit_personality(sa)).get("tactical_retreat", 0.35))
				if randf() < rw * (0.45 - hpa) * 0.4:
					var away := (pa - pb); away.y = 0.0
					away = away.normalized() if away.length_squared() > 0.01 else Vector3(-1.0, 0.0, 0.0)
					mega_sim.issue_move_orders(PackedInt32Array([sa]), PackedVector3Array([pa + away * 10.0]))
					_end_mega_duel_at(i, mgr, mega_sim, sb, sa, "retreat")
					continue
			if hpb <= 0.40 and hpb < hpa - 0.12:
				var rw2 := float(Personalities.get_profile(mega_sim.get_unit_personality(sb)).get("tactical_retreat", 0.35))
				if randf() < rw2 * (0.45 - hpb) * 0.4:
					var away2 := (pb - pa); away2.y = 0.0
					away2 = away2.normalized() if away2.length_squared() > 0.01 else Vector3(1.0, 0.0, 0.0)
					mega_sim.issue_move_orders(PackedInt32Array([sb]), PackedVector3Array([pb + away2 * 10.0]))
					_end_mega_duel_at(i, mgr, mega_sim, sa, sb, "retreat")
					continue


func _end_mega_duel_at(idx: int, mgr, mega_sim, winner_slot: int, loser_slot: int, outcome: String) -> void:
	var d: Dictionary = active_duels[idx]
	var sa := int(d["slot_a"])
	var sb := int(d["slot_b"])
	var center: Vector3 = d["center"]
	_free_ring(d.get("ring", null))
	active_duels.remove_at(idx)
	_mega_dueling_slots.erase(sa)
	_mega_dueling_slots.erase(sb)
	_cooldown_until[_mega_cd_key(sa)] = _sim_clock + DUEL_COOLDOWN
	_cooldown_until[_mega_cd_key(sb)] = _sim_clock + DUEL_COOLDOWN
	# Release locked duelists back to free-roam so survivors keep fighting!
	var free_list := PackedInt32Array()
	if sa >= 0 and not mega_sim.is_unit_dead(sa) and not (outcome == "retreat" and loser_slot == sa):
		free_list.append(sa)
	if sb >= 0 and not mega_sim.is_unit_dead(sb) and not (outcome == "retreat" and loser_slot == sb):
		free_list.append(sb)
	if not free_list.is_empty():
		mega_sim.issue_free_roam(free_list)
	duels_resolved += 1
	if outcome == "death" and winner_slot >= 0 and loser_slot >= 0 \
			and mgr != null and mgr.has_method("on_mega_duel_resolved"):
		mgr.on_mega_duel_resolved(winner_slot, loser_slot, center, outcome)
	var w_name := str(d["name_a"]) if winner_slot == sa else (str(d["name_b"]) if winner_slot == sb else "")
	var l_name := str(d["name_a"]) if loser_slot == sa else (str(d["name_b"]) if loser_slot == sb else "")
	var w_team := int(mega_sim.team[winner_slot]) if (winner_slot >= 0 and winner_slot < int(mega_sim.count)) else -1
	if mgr != null and mgr.has_method("_emit_mod_hook"):
		mgr._emit_mod_hook("duel_ended", {
			"mgr": mgr,
			"duel_id": int(d.get("id", 0)),
			"center": center,
			"winner_name": w_name,
			"loser_name": l_name,
			"winner_team": w_team,
			"outcome": outcome,
			"is_mega": true,
		})


func _display_name_standard(mgr, u) -> String:
	if u == null or not is_instance_valid(u):
		return "Fighter"
	var uid := int(u.sim_index)
	if mgr != null and mgr.appearance_store != null and mgr.appearance_store.has_unit(uid):
		var pid: int = mgr.appearance_store.preset_id[uid]
		if pid >= 0:
			var p := CharacterRegistry.get_by_id(pid)
			var dn := str(p.get("display_name", ""))
			if not dn.is_empty():
				return Loc.t(dn)
	return str(UnitData.get_data(str(u.type_id)).get("display", u.type_id))


func _display_name_mega(mgr, mega_sim, slot: int) -> String:
	if slot < 0 or slot >= int(mega_sim.count):
		return "Fighter"
	if mgr != null and mgr.appearance_store != null and mgr.appearance_store.has_unit(slot):
		var pid: int = mgr.appearance_store.preset_id[slot]
		if pid >= 0:
			var p := CharacterRegistry.get_by_id(pid)
			var dn := str(p.get("display_name", ""))
			if not dn.is_empty():
				return Loc.t(dn)
	var tid := str(mega_sim.get_unit_type_id(slot))
	return str(UnitData.get_data(tid).get("display", tid))


# Clean read-only snapshot of all ongoing duels (Standard + Mega-Sim) for HUD/mods.
func get_active_duels_info(mgr) -> Array:
	var out: Array = []
	var rf := PackedFloat32Array()
	if mgr != null and mgr.mega_sim != null:
		rf = mgr.mega_sim.get_render_floats()
	for d in active_duels:
		var is_mega := bool(d.get("is_mega", false))
		var hp_a := 1.0
		var hp_b := 1.0
		if is_mega:
			var sa := int(d.get("slot_a", -1))
			var sb := int(d.get("slot_b", -1))
			if sa >= 0 and sa * 8 + 6 < rf.size():
				hp_a = clampf(rf[sa * 8 + 6], 0.0, 1.0)
			if sb >= 0 and sb * 8 + 6 < rf.size():
				hp_b = clampf(rf[sb * 8 + 6], 0.0, 1.0)
		else:
			var a = d.get("a", null)
			var b = d.get("b", null)
			if a != null and is_instance_valid(a):
				hp_a = clampf(float(a.hp) / maxf(float(a.max_hp), 1.0), 0.0, 1.0)
			if b != null and is_instance_valid(b):
				hp_b = clampf(float(b.hp) / maxf(float(b.max_hp), 1.0), 0.0, 1.0)
		out.append({
			"id": int(d.get("id", 0)),
			"is_mega": is_mega,
			"name_a": str(d.get("name_a", "Ally")),
			"name_b": str(d.get("name_b", "Enemy")),
			"team_a": int(d.get("team_a", 0)),
			"team_b": int(d.get("team_b", 1)),
			"hp_a": hp_a,
			"hp_b": hp_b,
			"center": d["center"],
			"elapsed": float(d.get("elapsed", 0.0)),
		})
	return out


# Soft RVO2 obstacles for every active duel that `u` is NOT participating in,
# keeping surrounding units out of the duel ring without hard-blocking duelists.
func obstacles_for(u) -> Array:
	if active_duels.is_empty():
		return []
	var out: Array = []
	for d in active_duels:
		if d["a"] == u or d["b"] == u:
			continue
		if can_interfere_in_duel(u, d):
			continue
		var c: Vector3 = d["center"]
		out.append({"pos": Vector2(c.x, c.z), "radius": float(d["radius"])})
	return out


# Future hook for unit-relationship rescue mechanics (currently always false so
# surrounding units avoid interfering with active duels).
func can_interfere_in_duel(_unit, _duel: Dictionary) -> bool:
	return false


func _spawn_duel_ring(mgr, center: Vector3) -> MeshInstance3D:
	if mgr == null:
		return null
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var segs := 32
	var outer := DUEL_RING_RADIUS
	var inner := outer - 0.35
	for i in segs:
		var a0 := TAU * float(i) / float(segs)
		var a1 := TAU * float(i + 1) / float(segs)
		var p0 := Vector3(cos(a0) * outer, 0.0, sin(a0) * outer)
		var p1 := Vector3(cos(a1) * outer, 0.0, sin(a1) * outer)
		var q0 := Vector3(cos(a0) * inner, 0.0, sin(a0) * inner)
		var q1 := Vector3(cos(a1) * inner, 0.0, sin(a1) * inner)
		st.add_vertex(p0); st.add_vertex(p1); st.add_vertex(q1)
		st.add_vertex(p0); st.add_vertex(q1); st.add_vertex(q0)
	var mi := MeshInstance3D.new()
	mi.name = "DuelRing_%d" % duels_started
	mi.mesh = st.commit()
	var mat := StandardMaterial3D.new()
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = Color(1.0, 0.85, 0.2, 0.65)
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	mi.material_override = mat
	mi.position = Vector3(center.x, center.y + 0.14, center.z)
	mgr.add_child(mi)
	return mi


func _free_ring(ring) -> void:
	if ring != null and is_instance_valid(ring):
		(ring as Node).queue_free()
