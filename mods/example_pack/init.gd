extends RefCounted

# Example scripted mod entry point (Phase 15, updated Phase 16.2).
# Enable via the Game Launcher (`menu/launcher.tscn`) or set `"enabled": true`
# in `mods/example_pack/mod.json`.

var _kills := {0: 0, 1: 0}
var _tracker_visible := false
var _tracker_panel: PanelContainer = null
var _tracker_label: Label = null


func mod_init(api) -> void:
	# 1. Custom ability effect: AoE heal for nearby friendly units.
	api.register_ability_effect("aoe_heal", func(caster, amount, effect_dict, mgr):
		if mgr == null:
			return
		var radius := float(effect_dict.get("aoe_radius", 12.0))
		var allies: Array = mgr.player_units if int(caster.team) == 0 else mgr.enemy_units
		for ally in allies:
			if ally != null and is_instance_valid(ally) and not ally.dead \
					and not ally.is_building \
					and caster.global_position.distance_to(ally.global_position) <= radius:
				ally.hp = minf(ally.max_hp, ally.hp + float(amount))
	)

	# 2. Pluggable AI: "vanguard" aggressively advances toward the nearest foe.
	api.register_ai("vanguard", func(u, sim_delta, _enemy, _mgr):
		var target = u._resolve_enemy(200.0)
		if target != null and is_instance_valid(target) and not target.dead:
			u._move_towards(target.global_position, u.move_speed_now() * 0.85, sim_delta)
	)

	# 3. Lifecycle hooks: reset & track per-team kills and live-update panel.
	api.register_hook("battle_init", func(_ctx):
		_kills[0] = 0
		_kills[1] = 0
		_tracker_visible = false
		_tracker_panel = null
		_tracker_label = null
	)
	api.register_hook("unit_killed", func(ctx):
		var killer = ctx.get("killer", null)
		if killer != null and is_instance_valid(killer):
			var t := int(killer.team)
			_kills[t] = int(_kills.get(t, 0)) + 1
			_refresh_tracker()
	)

	# 4. Declarative HUD button in the bottom mod dock (beside Controls F8)
	#    that toggles the live kill tracker on and off.
	api.register_hud_button({
		"id": "example_kills",
		"label": "Kills",
		"dock": "bottom",
		"tooltip": "Show / hide live kill tracker (example_pack)",
		"callback": func(mgr):
			_toggle_tracker(mgr)
	})


func _toggle_tracker(mgr) -> void:
	_tracker_visible = not _tracker_visible
	if _tracker_visible:
		_ensure_tracker_ui(mgr)
		_refresh_tracker()
	if _tracker_panel != null and is_instance_valid(_tracker_panel):
		_tracker_panel.visible = _tracker_visible


func _ensure_tracker_ui(mgr) -> void:
	if _tracker_panel != null and is_instance_valid(_tracker_panel):
		return
	if mgr == null or mgr.hud == null or mgr.hud.ui_layer == null:
		return
	var panel := PanelContainer.new()
	panel.name = "ExampleKillTracker"
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.05, 0.08, 0.13, 0.88)
	sb.border_color = Color(0.85, 0.72, 0.35, 0.9)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(8.0)
	panel.add_theme_stylebox_override("panel", sb)

	var lbl := Label.new()
	lbl.name = "ExampleKillTrackerLabel"
	lbl.add_theme_font_size_override("font_size", 14)
	lbl.add_theme_color_override("font_color", Color(0.96, 0.90, 0.62))
	panel.add_child(lbl)

	mgr.hud.ui_layer.add_child(panel)
	var dock = mgr.hud.get_mod_dock("bottom") if mgr.hud.has_method("get_mod_dock") else null
	if dock != null and dock is Control:
		panel.position = (dock as Control).position + Vector2(0.0, -44.0)
	else:
		var vp = mgr.get_viewport()
		var y_pos := 100.0
		if vp != null:
			y_pos = maxf(vp.get_visible_rect().size.y - 138.0, 8.0)
		panel.position = Vector2(168.0, y_pos)
	_tracker_panel = panel
	_tracker_label = lbl


func _refresh_tracker() -> void:
	if _tracker_label != null and is_instance_valid(_tracker_label):
		_tracker_label.text = "Kills — Player: %d   Enemy: %d" % [_kills[0], _kills[1]]
