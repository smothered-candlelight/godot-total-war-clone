extends RefCounted

# Example scripted mod entry point (Phase 15).
# Set `"enabled": true` in `mods/example_pack/mod.json` to activate it in play.

var _kills := {0: 0, 1: 0}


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

	# 3. Lifecycle hooks: reset & track per-team kills and display via HUD button.
	api.register_hook("battle_init", func(_ctx):
		_kills[0] = 0
		_kills[1] = 0
	)
	api.register_hook("unit_killed", func(ctx):
		var killer = ctx.get("killer", null)
		if killer != null and is_instance_valid(killer):
			var t := int(killer.team)
			_kills[t] = int(_kills.get(t, 0)) + 1
	)

	# 4. Declarative HUD button added to the battle UI automatically.
	api.register_hud_button({
		"id": "example_kills",
		"label": "Kills",
		"tooltip": "Show kills tracked by example_pack",
		"callback": func(mgr):
			mgr._show_status("Kills — Player: %d   Enemy: %d" % [_kills[0], _kills[1]])
	})
