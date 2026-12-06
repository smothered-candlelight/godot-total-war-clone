# Plan: Simplified Total War: Three Kingdoms Clone

Goal: a real-time tactical battle on a flat field. Units are colored blobs
(one blob = one squad) representing TW-style unit archetypes.

## Unit types (Phase 1)

| Type       | Blob color | HP | Melee ATK | Ranged | Range | Speed | Special        |
|------------|-----------|----|-----------|--------|-------|-------|----------------|
| Archers    | orange    | 80 | 4         | 12     | 40    | 6     | weak in melee  |
| Sword Inf. | green     | 100| 10        | –      | melee | 5     | balanced       |
| Spear Inf. | blue      | 100| 9         | –      | melee | 5     | x2 vs cavalry  |
| Pike Inf.  | purple    | 120| 7         | –      | melee | 3.5   | x2.5 vs cavalry, tanky |
| Cavalry    | red       | 90 | 12        | –      | melee | 12    | fast, x2 vs archers |

Matchup rule: attacker type bonus table in `scripts/unit_data.gd`.

## Controls (Phase 2)

- WASD: move camera (yaw-plane, Total War style)
- Mouse wheel: zoom (dolly along view direction)
- Z / X: raise / lower camera
- Q/E: rotate yaw. R/F: pitch.
- Left click / left-drag box: select friendly units
- Right click on ground: move selected units (grid formation)
- Right click on an enemy: focused attack order (units pursue that unit
  anywhere until it dies; overrides auto-targeting)
- Tab: select all units. Esc: deselect.
- Keys 1-5: spawn a player unit of each type (testing aid)

## Combat (Phase 3)

- Units auto-engage the nearest enemy in weapon range.
- Melee units fight at contact distance; archers fire from range and
  pursue up to 1.5x their range.
- Damage = ATK * matchup bonus * random variance, on a 1s attack tick.
- HP bar via label text; dead units fade out and are removed.

## Win condition (Phase 4)

- One team fully eliminated -> victory/defeat banner, combat halts.

## Later ideas

- Morale / routing instead of kill-to-zero
- Terrain (hills, trees blocking ranged fire)
- Formations & stances (wedge, line; hold/activate)
- Real unit models, animation, camera height rules
- Larger battles with more units per blob
## Phase 5 (shipped): terrain, groups, modding
- data/terrain.json + GameWorld autoload: procedural river/road/forest patches, speed multipliers per terrain type.
- data/units.json + mods/ overlay: JSON-driven unit stats; new types auto-spawn (see mods/units.json "scout").
- Selection pane (top-right) + unit groups 1-9 (recall), Ctrl+1-9 (assign/ungroup). Shift+1-5 spawns units.
- test_phase2.gd covers terrain/mod/groups/pane; run via TW_SELFTEST=1 env var.
