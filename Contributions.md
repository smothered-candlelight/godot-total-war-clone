# Contributions

This project is developed collaboratively by the repository owner and multiple
AI coding agents. This log tracks which agent / contributor implemented each
milestone so architectural decisions and responsibilities remain clear.

---

## Human Owner (`smothered-candlelight`)

- Initial project scaffolding, Godot 4 setup, and early battle camera prototype
  (`88e86b5`, `baddea1`, plus early camera fix `90c6d0c`).
- Product direction, manual playtesting, bug reports, gameplay design
  decisions (e.g., volley hold-ground vs kiting semantics, cursor-locked orbit,
  soft-goal attack targeting, squad targeting, Luanti-style moddability goals),
  and final review.

---

## Local Qwen 4 35B-A3B Agent

Built the core game from Phase 1 through Phase 13 (`c7359ab` .. `b6db021`):

- **Phases 1–4** (`c7359ab` .. `30bbec6`): Yaw-plane Total War camera, core
  unit archetypes (`archer`, `sword`, `spear`, `pike`, `cavalry`), screen-space
  click/box selection, move & focused-attack orders, auto-combat, win/loss
  detection, and unit lifecycle safety fixes.
- **Phase 5** (`ee14f91`): Procedural terrain with movement speed multipliers
  (`GameWorld`, `data/terrain.json`), JSON-driven unit stats with `mods/`
  overlay (`data/units.json`, `mods/units.json`), top-right unit selection
  pane, unit groups (`1–9` / `Ctrl+1–9`), and the `test_phase2.gd` headless
  self-test harness.
- **Phase 6** (`06ab1f9`): Battle speed bar (`Pause`, `0.5×/1×/2×`, slider,
  hotkeys), closed axis-aligned drag-box selection fix, molecular-dynamics-
  inspired simulation kernel (`scripts/sim_grid.gd`, periodic rebuilds,
  staggered neighbour lists, `WorkerThreadPool` parallel scans), `bench_sim.gd`,
  `README.md`, and `PERFORMANCE.md`.
- **Phases 7 & 7.1** (`b146ce1`, `afe844a`): Settings layer (`scripts/settings.gd`,
  `data/settings.json`), runtime `InputMap` camera bindings, `FOCUS_NONE` UI
  fixes (Tab select-all / Space double-toggle), event-driven mouse wheel,
  middle-drag orbit, panel anchor layout, and grouped/highlighted unit rows.
- **Phase 8** (`3925db2` .. `dcbb79f`): Pooled ground order markers
  (`scripts/order_markers.gd` — move/attack arrows and ranged weapon bands),
  limited ammunition, and `VOLLEY` / `CHARGE` ranged order toggle.
- **Godot 4.8 Port & Phase 9 + Bonus** (`190f8e4`, `7acac39`, `c1b9806`):
  Project port to Godot 4.8, `javelin` & `axemen` unit types, `SNIPE` /
  `AT WILL` fire discipline, selection-scoped toggles, squads, `H` halt
  command, `O` formation menu, long right-drag line formations, and squad shape
  memory.
- **Phase 11** (`5938a9c`): Localization database (`scripts/loc.gd`,
  `data/strings.json`), 3D smoothstep heightfield hills, destructible team-2
  buildings (`scripts/building.gd`), overlap-free army spawns, idle
  anti-stacking push, full-screen drag-and-drop `SquadManager` overlay
  (`scripts/squad_manager.gd`), and `F8` help toggle.
- **Phase 12** (`bdedf2d`): Extended combat stats (`atk_rate`, `armor`,
  `armor_piercing`, `dodge`, `parry`, `block`, `charge_bonus`,
  `building_damage`), morale & routing/rallying, active unit abilities +
  ability bar, database-driven maps (`data/maps/*.json`, polyline roads, ASCII
  grids, slope normals, `MultiMeshInstance3D` trees/rocks), and pre-battle
  setup menu (`menu/main_menu.tscn`, `scripts/game_setup.gd`).
- **Phase 13** (`e74f7c2`, `b6db021`): Data-driven `body_size` footprints and
  AABB separation, line stretching/wrapping, Squad Manager drop-on-release DnD,
  battle-end summary screen, and 215-check self-test suite.

---

## Antigravity Agent (Gemini)

Performed full codebase & GitHub repository review, documentation refresh,
Phase 14 bug fixes & cleanup, and CI setup:

- **Code Review & Documentation Refresh**: Audited all GDScript, scene, JSON,
  and test files plus remote GitHub repo state; pushed pending Phases 11–13
  commits; updated `README.md`, `MODDING.md`, `PLAN.md`, and `PERFORMANCE.md`
  and added this `Contributions.md`.
- **Phase 14 — User-Reported Fixes**:
  - Replaced coordinate-mismatched camera cursor warp with OS cursor capture
    (`Input.MOUSE_MODE_CAPTURED` while middle-drag orbit is held, restored on
    release / focus loss / tree exit) in `battle_camera.gd`.
  - Added `+ New squad` creation inside `SquadManager` (with draft empty-squad
    preservation while open and pruning on close) and fixed the `Unassigned`
    add-unit filter in `scripts/squad_manager.gd`.
  - Fixed squad line-formation & plain-move previews: stopped preview from
    mutating `squad_shapes`, grouped non-contiguous squad members in
    `_order_entries()`, advanced cramped wrapped rows by full squad depth,
    prevented multi-squad remembered shapes from stacking on the same move
    destination, and skipped off-camera preview slots.
  - Fixed 3+ unit squad line drags so squads spread into a single rank whenever
    the dragged span has room instead of always splitting into 2+ lines.
  - Added the right-hand slip steering heuristic in `scripts/unit.gd` to break
    head-on unit pathfinding deadlocks and slide cleanly around buildings.
  - Fixed cross-army collisions & targeting corruption by replacing
    `_all_units[id]` lookups (broken after unit deaths compacted `_all_units`)
    with stable `unit_by_sim_index()` lookup (`_units_by_id`), and gave melee
    attack orders physical contact stand-off.
  - Implemented soft-goal attack orders (engage immediate threats en route
    without discarding the designated order) and squad-level attack targeting
    (`attack_target_squad`, enemy column squads hidden from player HUD, auto-
    switching targets within the squad until the entire squad is eliminated).
- **Phase 14 — Code-Review Bug Fixes & Cleanup**:
  - Fixed `Settings.getf()` → `Settings.getb()` for all boolean settings
    (`camera.rotate_enabled`, `camera.pan_enabled`, `camera.orbit_lock_cursor` /
    `orbit_warp_enabled`, `markers.enabled`, `markers.show_range_rings`).
  - Routed ranged attacks through `Unit.resolve_hit()` (enabling ranged armor,
    `armor_piercing`, and `dodge`) and decoupled `dodge` from `parry`/`block`
    RNG rolls.
  - Excluded buildings from `dispatch_parallel_scan()` and
    `_apply_parallel_results()`.
  - Fixed `_face_towards()` direction argument, `_apply_formation("line" /
    "column")` axes & map-border centering, `_spawn_friendly_at_camera()` XZ
    overlap probe, `dolly_zoom` `zoom_speed` scaling, `markers.range_ring_alpha`,
    `ui.pane_refresh` timer reset, inverted random patch spawn-exclusion in
    `game_world.gd`, slope height snapping on separation push, and cached
    per-frame separation queries.
  - Separated transient `_toast_label` notifications from `_status_label` so
    messages survive `_physics_process()`, gated autoscreenshots behind
    `TW_AUTOSHOT` / `ui.autoshot_enabled`, localized `menu/main_menu.gd` and
    remaining UI strings, differentiated `data/maps/river_valley.json`, removed
    dead `_on_squad_menu_item()` and temporary `tw_smdiag.gd`, and fixed
    `SquadManager` anchor warnings.
- **Tests & CI**: Extended `test_phase2.gd` to **243 checks** (241 on alternate
  maps) with proper non-zero exit code on failure, verified across all 4 maps +
  `test_combat.gd` + `bench_sim.gd`, and added free GitHub Actions CI
  (`.github/workflows/ci.yml`).
- **Phase 14.1 — Modular Refactor & Polish**:
  - Split `scripts/battle_manager.gd` (3,028 → ~815 lines) into
    `scripts/sim_scheduler.gd`, `scripts/formation_layout.gd`, and
    `scripts/battle_hud.gd`.
  - Localized remaining panel headers, tooltips, and human-readable ability
    effect tooltips; synced `data/settings.json` and `scripts/settings.gd`;
    normalized legacy CRLF files to LF; fixed fresh-clone `preload`s in
    `scripts/game_setup.gd` and `menu/main_menu.gd`; added `--import` and
    timeouts to CI; updated GitHub repo description.
- **Phase 15 — Luanti-Inspired Modding Core Foundation**:
  - Added `ModLoader` autoload (`scripts/mod_loader.gd`) and `ModAPI`
    (`scripts/mod_api.gd`): multi-mod discovery (`res://mods/`, `user://mods/`,
    `.pck`), topological dependency sorting, multi-mod JSON/map overlays,
    priority event bus (`battle_init`, `unit_spawn`, `before_damage`,
    `after_damage`, `unit_killed`, `ability_used`, `battle_tick`, `battle_end`),
    and runtime registration for units, custom ability effects, pluggable AI,
    custom victory rules, terrain types, maps, HUD buttons, and team diplomacy.
  - Added optional custom 3D `scene` models and pluggable `ai` support to
    `scripts/unit.gd`, shipped `mods/example_pack/` (disabled by default),
    expanded the self-test suite to **258 checks** (256 on alternate maps), and
    updated `MODDING.md`, `README.md`, and `PLAN.md`.
- **Phase 15.1 — Playtest Fixes (Squad Line Preview & Continuous Formation Transition)**:
  - Fixed `_box_select()` duplicating squad members (`2k - 1` entries in
    `selection`), added defense-in-depth deduplication in
    `FormationLayout.order_entries()`, refreshed live previews on mid-drag
    casualties, fixed immediate preview node cleanup + terrain-height preview
    boxes, and replaced the hard multi-line-to-single-line cutoff with a smooth
    continuous transition (`compact blob → drawn-out blob → dense single line →
    sparse single line`). Expanded test suite to **265 checks** (263 on
    alternate maps).
- **Phase 16 — Game Launcher, Mod Manager & External Mod Sources**:
  - Built `menu/launcher.tscn` & `menu/launcher.gd` as the new entry scene with
    mod enable/disable toggles, `▲` / `▼` load-order controls, mod details
    inspector, external mod folder & `.pck`/`.zip` source picker, Save/Load
    load-order JSON presets, `Quick Battle`, and `Start Game` (`START_SCENE_PATH`
    → `menu/main_menu.tscn`, which gained a `← Launcher / Mods` back button).
  - Upgraded `scripts/mod_loader.gd` with external directory/pack scanning,
    external OS GDScript compilation, `user://mod_load_order.json` auto-save
    and preset import/export, and live overlay reloading (`reload_overlays()` in
    `unit_data.gd`, `settings.gd`, and `loc.gd`). Expanded test suite to
    **277 checks** (275 on alternate maps).
- **Phase 16.1 — Stationary-Unit De-Collision & Proactive Avoidance**:
  - Added proactive forward obstacle avoidance in `scripts/unit.gd` (reusing
    `SimScheduler.grid_nearby_units()` with zero extra grid lookups), lowered
    contact-slip threshold (`0.05 → 0.005`), routed off-center stationary
    approaches around the shorter/clearer side while keeping symmetric
    right-hand slip for head-on and dead-center encounters, added gentle
    lateral courtesy yield for bumped idle units, fixed framerate-dependent
    separation-push deadzone, and cleared `has_move_order` on horizontal (XZ)
    arrival (including hills). Expanded test suite to **282 checks** (280 on
    alternate maps).
- **Phase 16.2 — Launcher UX Polish & Toggleable Kill Tracker**:
  - Deferred full mod/data/`GameWorld` reloads in `menu/launcher.gd` until
    entering **Start Game** / **Quick Battle** (adding lightweight
    `refresh_discovery()` and `recompute_dependencies()` to `ModLoader`).
  - Hardened JSON load-order loading so presets containing missing/disabled
    mods or absent external paths still load all installed mods cleanly and
    report missing entries; prevented `TW_SELFTEST` from overwriting
    `user://mod_load_order.json`.
  - Upgraded `mods/example_pack/init.gd` so clicking **Kills** toggles a live
    kill-tracker HUD panel on and off. Expanded test suite to **287 checks**
    (285 on alternate maps).
- **Phase 16.3 — Dedicated Edge Mod Docks & Non-Rotating Buildings**:
  - Added four screen-edge mod button docks (`"bottom"`, `"top"`, `"left"`,
    `"right"`) in `scripts/battle_hud.gd`, fixed initial layout so the bottom
    dock (and `example_pack`'s **Kills** button) sits beside `Controls (F8)`
    from frame 1, and anchored `example_pack`'s kill tracker to the bottom dock.
  - Prevented buildings from rotating toward targets in `scripts/unit.gd`.
    Expanded test suite to **291 checks** (289 on alternate maps).
