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