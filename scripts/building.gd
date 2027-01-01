class_name Building
extends "res://scripts/unit.gd"

# Destructible building (Phase 11). Buildings are static, team-2 entities:
#   * they block movement — the separation grid treats their `sep_radius` as a
#     collision disc, so marching units slide around them;
#   * auto-targeting ignores them (see Unit._resolve_enemy / BattleManager's
#     scans) but a right-click ATTACK order on one makes nearby units fight it;
#   * they shoot back: their units.json "building" entry gives them an attack
#     that ticks against any enemy in range;
#   * at 0 HP they collapse (the base class death tween removes them).
#
# Spawned by BattleManager from the "buildings" list in data/terrain.json.

func _init() -> void:
	is_building = true


func setup(p_type_id: String, p_team: int, p_lightweight: bool = false) -> void:
	super.setup(p_type_id, p_team, p_lightweight)
	# Buildings never reposition, so an accidental move order is a no-op.
	has_move_order = false