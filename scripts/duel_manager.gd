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

const DUEL_RING_RADIUS := 4.2
const DUEL_CHALLENGE_RANGE := 4.8
const DUEL_COOLDOWN := 14.0
const REFUSE_MORALE_HIT := -6.0

var active_duels: Array = [] # Array of {a, b, center, radius, elapsed, ring}
var _cooldown_until := {}    # instance_id -> sim clock time
var _check_timer := 0.0
var _sim_clock := 0.0
var enabled := true
var duels_started := 0
var duels_resolved := 0


func reset() -> void:
	for d in active_duels:
		_free_ring(d.get("ring", null))
	active_duels.clear()
	_cooldown_until.clear()
	_check_timer = 0.0
	_sim_clock = 0.0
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
	if mgr != null and mgr.has_method("on_duel_resolved"):
		mgr.on_duel_resolved(winner, loser, center, outcome)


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
	active_duels.append({
		"a": challenger,
		"b": target,
		"center": center,
		"radius": DUEL_RING_RADIUS,
		"elapsed": 0.0,
		"ring": ring,
	})
	duels_started += 1
	return true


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
