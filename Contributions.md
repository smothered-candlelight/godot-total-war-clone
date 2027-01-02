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
- **Phases 17–21 — Large-Scale Simulation, Combat Depth & GPU Compute**:
  - Implemented `UnitStatsPanel` split-pane inspector, Squad Manager batch DnD,
    deployment phase, map-size scaling up to Titanic (12×), Verlet neighbor
    lists (`scripts/verlet_neighbors.gd`), RVO2/ORCA avoidance
    (`scripts/rvo2_solver.gd`), traffic-aware road routing
    (`scripts/road_nav_graph.gd`), Brawlhalla-style action-frame combat
    (`scripts/combat_actions.gd`), 16 MBTI personalities
    (`scripts/personalities.gd`), morale contagion (`scripts/morale_system.gd`),
    individual duels (`scripts/duel_manager.gd`), GLSL compute shaders
    (`shaders/sim_combat.glsl`, `shaders/sim_mega.glsl`), and `MegaArmySim`.
- **Phase 22 — Unified Distance-Based Character Customization (GNM v4), Scavenging, Animation System & Quaternius Asset Integration**:
  - Built cold sidecar appearance storage (`scripts/character/appearance_store.gd`),
    deterministic GNM DNA (`character_dna.gd`), Copy-on-Write presets & named
    historical characters (`character_registry.gd`, `data/characters.json`:
    Guan Yu, Cao Cao, Zhuge Liang), modular 8-slot gear & live battlefield
    scavenging (`outfit_registry.gd`, `data/outfits.json`,
    `equip_scavenged_item()`), and unified animation clip/GPU-slice mapping
    (`animation_registry.gd`, `data/animations.json`).
  - Built purely distance-based 4-tier rendering in `scripts/unit_renderer.gd`:
    `HeroRigPool` (`hero_rig_pool.gd`) with O(k) `SimGrid` / `MegaArmySim`
    spatial promotion, hysteresis margins, LRU bake caching, per-frame bake
    throttling, `CharacterAssembler` bitmask body-triangle culling, Godot 4.8
    `SkeletonModifier3D` stack (`TwoBoneIK3D` → `LookAtModifier3D` →
    `BoneTwistDisperser3D` → `SpringBoneSimulator3D`), GPU Bone-Matrix Texture
    skinning (`bone_texture_baker.gd`, `shaders/unit_instanced.gdshader`) with
    battle-wide modular LOD 2 `MultiMeshInstance3D` buckets, and shadow-free
    LOD 3 weapon silhouettes.
  - Exported optimized Google GNM v4.0 LOD 0/1/2 `.glb` meshes via Blender
    (`assets/gnm/`, `gnm_asset_loader.gd`), retargeted 21 Quaternius UAL 1 & 2
    locomotion/combat animations onto the GNM v4 skeleton
    (`assets/animations/quaternius_gnm_anims.json`), and integrated 22 scaled,
    opaque Quaternius Medieval Weapons & Ultimate RPG `.glb` gear meshes with
    automatic LOD 0/1 soft-skinning and LOD 2 `UV2` GPU bone packing.
  - Built `menu/character_creator.tscn` & `menu/character_creator.gd` (with
    live 3D GNM turntable preview and Copy-on-Write saving), added **Character
    Creator** and the **Unique Characters** list directly to the Mod Launcher
    (`menu/launcher.gd`), added optional 3D LOD 0 portraits to
    `scripts/unit_stats_panel.gd`, added Character & LOD settings in
    `scripts/settings.gd` / `settings_panel.gd`, and added automated test
    suites (`test_character_m1.gd`, `test_character_m3.gd`,
    `test_character_m4.gd`) plus third-party license documentation
    (`THIRD_PARTY_LICENSES.md`).

- **Phase 26 — Pure-Godot Full GNM v4 (352-Morph + LBS) Backend & MakeHuman CC0 Textures/Outfits**:
  - Exported `assets/gnm/gnm_full_basis.bin` (2.54 MB zlib-compressed sparse
    int16 pack of all 352 official Google GNM v4 identity modes + 64-joint
    `joint_identity_basis`) and implemented `scripts/character/gnm_full_backend.gd`
    to perform full 352-mode vertex morphing, 64-joint rest-pose computation,
    bitmask culling, and Linear Blend Skinning (LBS) directly in Godot with
    zero Python at runtime.
  - Added selectable `character.morph_backend` (`fast_curated` vs
    `full_gnm_godot`) in `data/settings.json` / `scripts/settings_panel.gd` and
    added a live Backend toggle + searchable/categorized **`GNM 352`** tab to
    `menu/character_creator.gd`.
  - Remapped MakeHuman Community CC0 skin (`bobby_03_young_female_hairless`)
    and eye (`mindfront_brown_eye_02`) textures onto Google GNM v4's 6-UDIM
    surfaces (`assets/textures/gnm_skin_albedo.png`, `gnm_eye_albedo.png`) and
    wired per-surface textured skin/eye/teeth/tongue materials in
    `character_assembler.gd`.
  - Fitted, GNM-skinned, and integrated 8 textured MakeHuman Community CC0
    clothing, helmet, and hair assets (`assets/outfits/makehuman/*.glb` +
    `lod2/*.glb`) with automatic glTF `Skin` bind-index remapping and embedded
    PBR material preservation in `scripts/character/outfit_registry.gd`.
  - Added anatomical auto-annotations for all 352 modes in `gnm_full_basis.bin`,
    a `L↔R Symmetry` mirroring toggle in `menu/character_creator.gd`, soft
    clothing surface deformation + head-gear scaling for Full GNM 352 in
    `gnm_full_backend.gd`, and built-in historical preset **Diaochan**
    (`preset_id: 104`) with 4 original Han-style meshes (`assets/outfits/diaochan/`).
- **Phase 27 — Game MCP Server, Opt-In Godot Bridge & Agent-vs-Agent Arena**:
  - Added opt-in localhost `MCPBridge` autoload (`scripts/mcp_bridge.gd`)
    supporting team-scoped Blue/Red orders, async WEGO `step_simulation`,
    real-time pacing, ASCII tactical map, Character Creator live sculpting, and
    config-gated QA telemetry (`TW_MCP_ENABLE_QA=1`).
  - Added zero-dependency Python stdlib MCP stdio server
    (`tools/tw_mcp_server.py`, `tools/tw_mcp_client.py`), WEGO/real-time
    Agent-vs-Agent match runner (`tools/agent_arena.py`), end-to-end MCP test
    suite (`tools/test_mcp_e2e.py`), and `MCP.md`.

---

## Third-Party Asset Creators & Libraries

Full license texts and modification notices are documented in
[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md):

- **Google Research / Google LLC** — [Google GNM (Generative aNthropometric Model) v4.0](https://huggingface.co/google/gnm-v4) (`v4_0/gnm_body.npz`), licensed under **Apache License 2.0** (`assets/gnm/LICENSE-APACHE-2.0.txt`, `assets/gnm/NOTICE.txt`).
- **Tomás Laulhé (`@Quaternius`)** — [Universal Animation Library 1 & 2 (Standard)](https://quaternius.com), [Medieval Weapons Pack](https://quaternius.com/packs/medievalweapons.html), and [Ultimate RPG Items Pack](https://quaternius.com/packs/ultimaterpg.html), dedicated under **CC0 1.0 Universal** (`assets/animations/LICENSE-CC0-1.0.txt`, `assets/outfits/quaternius/LICENSE-CC0-1.0.txt`).
- **MakeHuman Community Contributors** (`bobby_03`, `mindfront`, `donitz`, `rehmanpolanski`, `grinsegold`, `culturalibre`, `cortu`, and the MakeHuman Project base mesh team) — [MakeHuman Community Asset Packs](https://static.makehumancommunity.org/assets/assetpacks/index.html) (`skins01`, `eyes01`, `suits02`, `hats02`, `hair01`), dedicated under **CC0 1.0 Universal** (`assets/textures/LICENSE-CC0-1.0.txt`, `assets/outfits/makehuman/LICENSE-CC0-1.0.txt`).
