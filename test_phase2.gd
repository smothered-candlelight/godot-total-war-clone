extends Node

# Phase 2 regression test: terrain data, mod overlays, groups, selection pane.
# Launched by battle_manager when the TW_SELFTEST env var is set:
#   Godot_console.exe --path .   (with TW_SELFTEST=1 in the environment)

var mgr = null
var fails := 0


func _ready() -> void:
	mgr = get_parent() # BattleManager
	await get_tree().process_frame

	# --- terrain ---------------------------------------------------------
	check("road at center", String(GameWorld.cell_type_at(0.0, 0.0)) == "road")
	var river_found := false
	for x in range(-80, 81):
		if GameWorld.cell_type_at(float(x), 30.0) == "river":
			river_found = true
			break
	check("river band exists", river_found)
	check("road speeds up (>1)", GameWorld.speed_mult_at(Vector3(0, 0, 0)) > 1.0)
	var slows := false
	for i in 800:
		var x := randf() * 160.0 - 80.0
		var z := randf() * 160.0 - 80.0
		if GameWorld.speed_mult_at(Vector3(x, 0.0, z)) < 0.9:
			slows = true
			break
	check("some terrain slows units", slows)
	var terrain_found := false
	for c in mgr.get_children():
		if c.name == "TerrainMesh":
			terrain_found = true
	check("terrain mesh built", terrain_found)

	# --- mod overlays ----------------------------------------------------
	var ud = load("res://scripts/unit_data.gd")
	check("scout mod type loaded", ud.TYPES.has("scout"))
	if ud.TYPES.has("scout"):
		check("scout stats merged", int(ud.TYPES["scout"]["max_hp"]) == 70 and float(ud.TYPES["scout"]["speed"]) == 14.0)
	var scout_spawned := false
	for u in mgr.player_units:
		if u.type_id == "scout":
			scout_spawned = true
	check("modded unit auto-spawned", scout_spawned)
	check("army scaled to 6 types (18)", mgr.player_units.size() == 18 and mgr.enemy_units.size() == 18)

	# --- groups ----------------------------------------------------------
	mgr._select_all()
	check("select all = 18", mgr.selection.size() == 18)
	mgr._assign_group(1)
	check("group 1 created", mgr.unit_groups.has(1) and mgr.unit_groups[1].size() == 18)
	mgr._clear_selection()
	check("deselect", mgr.selection.size() == 0)
	mgr._select_group(1)
	var all_sel := true
	for u in mgr.selection:
		if not u.selected:
			all_sel = false
	check("recall group 1", mgr.selection.size() == 18 and all_sel)
	mgr._assign_group(1) # same key again -> ungroup
	check("ungrouped on repeat", not mgr.unit_groups.has(1))
	mgr._select_group(1)
	check("empty group recalls nothing", mgr.selection.size() == 0)

	# --- selection pane ----------------------------------------------------
	await get_tree().process_frame
	await get_tree().process_frame
	var rows := 0
	if mgr._pane != null:
		for c in mgr._pane.get_children():
			if c.name.begins_with("Row_"):
				rows += 1
	check("pane shows 18 rows", rows == 18)
	var u0 = mgr.player_units[0]
	mgr._on_pane_row(u0)
	check("pane row selects", mgr.selection.size() == 1 and u0.selected)
	mgr._on_pane_row(u0)
	check("pane row deselects", mgr.selection.size() == 0 and not u0.selected)

	# --- drag rectangle (phase 6) ---------------------------------------
	mgr._drag_active = true
	mgr._set_drag_rect(Vector2(10, 20), Vector2(40, 80))
	var pts = mgr._drag_border.points
	check("drag rect is a closed quad", pts.size() == 5)
	check("drag rect axis-aligned",
			pts[0] == Vector2(10, 20) and pts[1] == Vector2(40, 20)
			and pts[2] == Vector2(40, 80) and pts[3] == Vector2(10, 80)
			and pts[4] == pts[0])
	# drag from bottom-right to top-left must produce the same rectangle
	mgr._set_drag_rect(Vector2(40, 80), Vector2(10, 20))
	check("drag rect direction-independent", mgr._drag_border.points[0] == Vector2(10, 20))
	mgr._drag_active = false
	mgr._drag_fill.visible = false
	mgr._drag_border.visible = false

	# --- battle speed controls (phase 6) ---------------------------------
	check("speed defaults to 1x", mgr.battle_speed == 1.0 and not mgr.battle_paused)
	mgr._set_speed(2.0)
	check("speed preset 2x syncs slider",
			mgr.battle_speed == 2.0 and mgr._speed_slider.value == 2.0)
	mgr._change_speed(-10.0)
	check("speed clamps to minimum", mgr.battle_speed == mgr.SPEED_MIN)
	mgr._change_speed(10.0)
	check("speed clamps to maximum", mgr.battle_speed == mgr.SPEED_MAX)
	mgr._toggle_pause()
	check("pause -> sim scale 0", mgr.get_sim_scale() == 0.0)
	mgr._toggle_pause()
	check("resume -> restores speed", mgr.get_sim_scale() == mgr.battle_speed)
	# Paused combat must be frozen: two adjacent melee units, zero damage while paused.
	mgr.battle_speed = 1.0
	var pa = mgr._spawn_unit("sword", 0, Vector3(0, 0, -2.5))
	var ea = mgr._spawn_unit("sword", 1, Vector3(0, 0, 2.5))
	await get_tree().create_timer(0.5).timeout
	var hp_pa := float(pa.hp)
	var hp_ea := float(ea.hp)
	mgr.battle_paused = true
	await get_tree().create_timer(1.0).timeout
	check("paused combat is frozen", float(pa.hp) == hp_pa and float(ea.hp) == hp_ea)
	mgr._toggle_pause() # resume
	var deadline := 0.0
	while deadline < 4.0 and float(pa.hp) == hp_pa and float(ea.hp) == hp_ea:
		await get_tree().create_timer(0.2).timeout
		deadline += 0.2
	check("resumed combat damages", float(pa.hp) < hp_pa or float(ea.hp) < hp_ea)

	# --- spatial grid vs brute force (phase 6) ---------------------------
	for frame in 30:
		await get_tree().process_frame
	check("grid was built", mgr.sim_grid != null and mgr.sim_grid.count > 0)
	var mismatches := 0
	for probe_u in mgr.player_units:
		if not is_instance_valid(probe_u) or probe_u.dead:
			continue
		var brute: Node3D = null
		var brute_d := 45.0
		for o in mgr._all_units:
			if o == probe_u or not is_instance_valid(o) or o.dead or o.team == probe_u.team:
				continue
			var d = probe_u.global_position.distance_to(o.global_position)
			if d < brute_d:
				brute_d = d
				brute = o
		var via_mgr = mgr.scan_nearest_for(probe_u, brute_d + 0.2)
		# Same nearest unit, or within a skin of it (grid may be one rebuild stale).
		if brute != null:
			var vd = via_mgr.global_position.distance_to(brute.global_position) if via_mgr != null else 999.0
			if via_mgr == null or vd > brute_d + 3.0:
				print("[DIAG] targeting mismatch: %s vs brute=%s (d=%.1f, brute_d=%.1f)" % [
					str(via_mgr), str(brute), vd, brute_d])
				mismatches += 1
	check("grid targeting matches brute force", mismatches == 0)

	print("--------------------------------------------------")
	if fails == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", fails)
	get_tree().quit()


func check(label: String, ok: bool) -> void:
	print(("PASS  " if ok else "FAIL  ") + label)
	if not ok:
		fails += 1