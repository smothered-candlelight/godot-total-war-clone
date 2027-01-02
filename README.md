# Godot Total War Clone

A real-time tactical battle prototype built in **Godot 4.8**, inspired by the
Total War series: pre-battle map and army setup, large blob battles, unit
selection boxes, squad & group management, formation movement orders, focused
attack commands, morale/routing and active unit abilities, 3D heightfield
terrain with destructible buildings, JSON-driven data with a modding overlay,
and a parallelised simulation kernel inspired by molecular dynamics codes.

## Running the game

Open the project in Godot 4.8 (or newer) and press **F5**, or run directly:

```
Godot_v4.8-stable_mono_win64_console.exe --path .
```

The scene entry point is the **Game Launcher & Mod Manager** (`menu/launcher.tscn`),
where you can toggle mods on/off, adjust mod load order (`▲` / `▼`), add external
mod folders or `.pck`/`.zip` packs stored outside the project's `data/` folder,
save/load ordered mod lists as JSON presets, open the **Character Creator**
(`menu/character_creator.tscn`) and manage **Unique Characters** (historical and
custom generals saved to `user://custom_characters.json`), and click **Start
Game** to enter the pre-battle setup menu (`menu/main_menu.tscn` — or **Quick
Battle** to jump straight into `main.tscn`). In `menu/main_menu.tscn` you choose
the battlefield map, army compositions, and team commanders (`GameSetup`
autoload) before launching into `main.tscn` (`GameWorld` autoload builds the 3D
terrain mesh and decorations, and `BattleManager` runs the battle). Set
`TW_AUTOSTART=1` to skip both the launcher and setup menu with default armies,
and optionally `TW_MAP=res://data/maps/<file>.json` to jump directly into a
specific map.

## Character customization, scavenging & 4-tier distance LOD

Every fighter on the battlefield—from procedural rank-and-file soldiers to named
historical presets (Guan Yu, Cao Cao, Zhuge Liang, Diaochan in `data/characters.json`) and
player-created characters—shares one unified appearance and animation pipeline:

- **Cold sidecar appearance (`scripts/character/appearance_store.gd`)**: keeps
  hot simulation structs lean by storing `preset_id`, immutable `dna_seed`,
  mutable 64-bit `outfit_slots` (8 packed gear slots), and packed skin/hair/faction
  colors in cold sidecar arrays indexed by `unit_id`.
- **Google GNM v4.0 + Quaternius & MakeHuman CC0 assets**: uses decimated,
  real-time Google GNM v4 body meshes + full 352-mode binary basis (`assets/gnm/`,
  Apache 2.0), remapped MakeHuman CC0 skin & eye textures (`assets/textures/`),
  8 fitted & skinned MakeHuman CC0 clothing/helmet/hair packs
  (`assets/outfits/makehuman/`), 21 retargeted Quaternius Universal Animation
  Library 1 & 2 clips (`assets/animations/`), and 22 Quaternius Medieval Weapons
  & Ultimate RPG gear meshes (`assets/outfits/quaternius/`, CC0 1.0). See
  `THIRD_PARTY_LICENSES.md`.
- **Dual-Backend Character Creator (`menu/character_creator.tscn`)**:
  choose between **Fast Curated (35)** (GPU blend shapes across `General`,
  `Face`, `Torso`, `Arms`, `Legs`, `Outfits`, `Overrides` tabs) and
  **Full GNM (352 Godot LBS)** (`character.morph_backend: "full_gnm_godot"` +
  the searchable **`GNM 352`** tab), which evaluates all 352 official Google
  GNM v4 identity modes (`skel_*`, `body_*`, `face_*`, `hand_*`, `eyes_*`,
  `teeth_*`), computes exact 64-joint rest poses, and runs Linear Blend Skinning
  directly in Godot with zero Python at runtime.
- **Purely distance-based 4-tier rendering (`scripts/unit_renderer.gd`)** with
  hysteresis margins:
  - **LOD 0 (`0–18 m ±2 m`)**: Pooled GNM rigs (`HeroRigPool`) with 6 UDIM
    surfaces, GPU blend shapes, bitmask under-armor triangle culling, and Godot
    4.8 `SkeletonModifier3D` stack (`TwoBoneIK3D` → `LookAtModifier3D` →
    `BoneTwistDisperser3D` → `SpringBoneSimulator3D`).
  - **LOD 1 (`18–45 m ±3 m`)**: Decimated pooled rigs driven by lightweight
    `AnimationPlayer`.
  - **LOD 2 (`45–160 m ±8 m`)**: Unlimited **battle-wide modular outfit buckets**
    (`MultiMeshInstance3D` grouped globally by `outfit_id`, never per-regiment)
    using a shared `192×230 RGBA16F` GPU Bone-Matrix Texture so scavenged gear
    never fragments draw calls.
  - **LOD 3 (`160 m+`)**: Shadow-free weapon-class silhouettes with vertex-bob
    animation and coarse frustum culling.
- **Live scavenging & Copy-on-Write presets**: `BattleManager.equip_scavenged_item()`
  mutates a soldier's gear byte, recalculates `armor_rating`, routes them to new
  LOD 2 buckets automatically, and invalidates active LOD 0/1 rig caches.
  Customizing any soldier or historical preset forks a new entry into
  `user://custom_characters.json` and adds it to the Unique Characters list;
  named characters are referred to by their character name across overhead
  labels, HUD rows, Squad Manager, Unit Stats, and duel notifications.
- **Game MCP Server & Agent-vs-Agent Arena (`MCP.md`)**: includes an opt-in
  localhost Godot bridge (`scripts/mcp_bridge.gd`), zero-dependency Python stdio
  MCP server (`tools/tw_mcp_server.py`, with `--team 0|1` isolation and
  config-gated `--enable-qa` playtest tools), and a WEGO / real-time Blue-vs-Red
  match runner (`tools/agent_arena.py`). See `MCP.md`.

## Unit types & combat

Eight archetypes ship in `data/units.json` (plus an example modded `"scout"`
unit in `mods/units.json` and destructible `"building"` map props):

- **Melee**: Sword Infantry, Spear Infantry (bonus vs cavalry), Pike Infantry
  (heavy anti-cavalry), Cavalry (fast, large mounted footprint, strong charge
  bonus), Axemen (armor-piercing, siege bonus vs buildings).
- **Ranged**: Archers (long range, 24 ammo), Javelins (mid range, 16 ammo,
  armor-piercing, bonus vs pikes).
- **Combat, duels & morale**: Per-type attack rates (`atk_rate`), `charge_bonus`,
  `armor` / `armor_piercing`, `dodge`, `parry`, `block`, `building_damage`,
  morale erosion on casualties (units rout below 25 morale and rally out of
  contact above 55), personality-driven **1v1 duels** with golden duel rings in
  both standard and Mega-Sim battles (tracked by the built-in
  `mods/duel_tracker/` mod with pop-up notifications and `U` camera jump), and
  active **special abilities** (e.g., *Salvo*, *Rally*, *Shield Wall*, *Brace
  Shields*, *Pike Wall*, *Thunder Charge*, *Quickdraw*, *Frenzy*).
- **Footprints**: Each type defines `body_size: [w, h, d]`, scaling its 3D mesh
  and axis-aligned separation footprint.

## Maps & terrain

Maps live in `data/terrain.json` (default: *Green Fields*) and `data/maps/`
(*Highland Pass*, *River Valley*, *Village War*). Terrain supports smoothstep
3D hills (`height_at`), rivers, polyline roads, explicit or seeded terrain
patches, cell-override ASCII grids, instanced 3D trees and rocks
(`MultiMeshInstance3D`), and destructible team-2 buildings (which block
movement, fight back if engaged, are ignored by auto-targeting, and do not
count toward win/loss).

## Controls

All controls and camera bindings are configurable in `data/settings.json`
(see `MODDING.md`); the table below shows the defaults.

| Input | Action |
| --- | --- |
| WASD (+`Shift` fast / +`Ctrl` slow) | Move camera (yaw-plane). Hold `Shift` to sprint across large maps or `Ctrl` for precision slow cinematic movement (`camera.ctrl_speed_mult`) |
| Mouse wheel (+`Ctrl` fine) | Raise / lower the camera (scroll up/down). Hold `Ctrl` for fine zoom; set `camera.wheel_mode: "dolly_zoom"` for dolly zoom |
| Middle-drag (+`Ctrl` fine) | **Orbit** the view (yaw + pitch, pitch clamped so it cannot flip). Configurable via `camera.rotate_button` |
| Pan button drag | Translate the camera in screen space. Disabled by default; set `camera.pan_button` to e.g. `"right"` or `"shift+middle"` |
| Z / X (+`Shift` / +`Ctrl`) | Raise / lower camera height |
| Q / E, R / F (+`Ctrl` slow) | Rotate yaw (`Q`/`E`), pitch (`R`/`F`) |
| Left click / left-drag box | Select friendly units (axis-aligned screen-space box). Clicking any squad member selects the whole squad |
| Right click ground | Move selected units in a grid formation. Squads that were formed by a line-formation or formation-menu order keep their remembered shape |
| **Long right-drag** | **Line order**: the selection forms up along the dragged line (stretching to fill long drags and wrapping into parallel lines when cramped); squads stay together and remember the shape until an attack order makes them forget it |
| Right click enemy / building | Focused attack order. Ranged units either volley or charge according to each unit's **Ranged orders** mode (`battle.ranged_order_mode`). In `VOLLEY` they hold their ground and fire at targets in range — they do **not** kite backwards (a separate "maintain range / kite" toggle is planned) |
| Tab | Select all friendly units (works even while a UI button has focus) |
| Esc | Close Squad Manager → close open popup menu → deselect |
| **H** | Halt the selection: cancels move and attack orders in place, leaving volley/snipe fire discipline untouched |
| **O** | Formation popup for the selection: Default / Line / Column / Square / Circle / Spread |
| 1–9 | Recall unit group (`Ctrl+1–9` assign/ungroup, `Shift+1–7` spawn a friendly test unit at camera) |
| **Space** | Pause / resume the battle (exactly one toggle per press) |
| **, / .** | Battle speed down / up (`battle.speed_step`, range `speed_min`–`speed_max`) |
| **U** | Jump camera to the next ongoing 1v1 duel (*Duel Notifier & Camera Jump* mod, `mods/duel_tracker/`) |
| Speed bar (bottom-left) | Pause button, `0.5×` / `1×` / `2×` presets, fine slider |
| **F8** / `Controls (F8)` button | Toggle the controls help overlay (works even after the battle ends) |
| F12 | Save a screenshot to the user data folder |

### Unit panel (top-right) & Squad Manager

- Each unit row shows the unit name, remaining HP percentage, and remaining
  ammunition in brackets for limited-ammo ranged types, e.g. `Archers 100% (7)`.
- **Click** a row = select only that unit. **Ctrl+click** = add/remove it from
  the current selection.
- Selected rows are highlighted with a filled background in the unit's colour,
  a bright border, and a `▶` marker.
- Units assigned to a group (`1–9`) are grouped inside a bordered box under a
  `— Group N —` header; unassigned units follow below `— ungrouped —`. The row
  list scrolls when an army outgrows the panel.
- **Squad rows** command whole squads: one summary row per squad showing member
  count, average HP%, group tags (`[1]`, `[1+2]`), and fire-mode tags (`[V/C]`
  volley/charge, `[S/W]` snipe/fire-at-will, `?` when members disagree).
  - **Left-click** selects every member.
  - **Right-click a unit row** opens the membership menu (join/leave/create
    squad from selection — a unit belongs to at most one squad).
  - **Right-click a squad row** opens the full-screen **Squad Manager**
    (`scripts/squad_manager.gd`, inset so the unit panel stays visible): click
    **+ New squad** to create a squad directly, drag unit chips between squad
    rows or into `Unassigned`, click **+ Add unit** for a searchable unit
    picker, or **✖ Disband** a squad.
- **Ranged orders** (`VOLLEY`/`CHARGE`) and **Ranged fire** (`AT WILL`/`SNIPE`)
  buttons at the top of the panel apply to the current selection (mixed
  selections unify to `battle.mixed_ranged_default` /
  `battle.mixed_snipe_default`; with nothing selected they flip the battle-wide
  defaults for newly spawned units).
- **Ability bar**: appears below the fire-discipline toggles whenever the
  current selection has active abilities, showing one button per distinct
  ability with live cooldown countdowns.

### Orders on the ground & battle summary

- Selecting units draws pooled ground overlays (`scripts/order_markers.gd`):
  **cyan arrows** for move orders, **red arrows** for focused attack orders,
  and translucent **range bands** for selected ranged units. Controlled via
  `markers.*` in `data/settings.json`.
- When all fighting units of one side are eliminated (buildings excluded), a
  full-screen **Battle Summary** overlay displays the outcome, duration, and
  survivor/loss counts per side with a button to return to the battle menu.

## Documentation map

| File | Contents |
| --- | --- |
| `PLAN.md` | Roadmap, phase history (Phases 1–22), and future work |
| `MODDING.md` | Luanti-style mod packs, `ModAPI`, outfits/characters/animations JSON, maps, strings, and settings |
| `PERFORMANCE.md` | Molecular-dynamics-inspired simulation, GPU compute, and 4-tier character LOD benchmarks |
| `Contributions.md` | Attribution log of human, AI agent, and third-party asset contributions |
| `THIRD_PARTY_LICENSES.md` | Licenses, attributions, and modification notices for Google GNM v4.0 (Apache 2.0) and Quaternius packs (CC0 1.0) |

## Development & testing

Everything runs headless; no rendering is required for the self-test or
simulation harnesses.

```
# Full in-game self-test suite (Phases 2–16: terrain, mods, groups, pane,
# drag box, speed, pause, settings, input regressions, spatial grid, order
# markers, ammo, ranged toggles, squads, snipe, halt, formations, localization,
# heightfield, buildings, morale/abilities, map reload, footprints, DnD, battle
# summary, cursor-lock orbit, squad creation, line preview/single-rank,
# right-hand slip pathfinding, cross-army collisions, soft-goal & squad attack
# orders, ModLoader/ModAPI scripted modding, Launcher & external mod presets):
# 291 checks on the default map (289 on alternate maps via TW_MAP=...).
TW_SELFTEST=1 Godot_console.exe --headless --rendering-driver opengl3 --path .

# Run the self-test suite against an alternate map:
TW_SELFTEST=1 TW_MAP=res://data/maps/highland_pass.json Godot_console.exe --headless --rendering-driver opengl3 --path .

# Character customization, LOD, scavenging & launcher E2E suites:
Godot_console.exe --headless --path . -s test_character_m1.gd
Godot_console.exe --headless --path . -s test_character_m3.gd
Godot_console.exe --headless --path . -s test_character_m4.gd

# Standalone combat smoke test (no UI, brute-force targeting fallback):
Godot_console.exe --headless -s test_combat.gd

# Performance benchmark (spawns 600+ units and times the sim paths):
Godot_console.exe --headless -s bench_sim.gd -- --bench-units=600

# Visual regression / screenshot hooks (add TW_AUTOSTART=1 when bypassing menu):
TW_AUTOSTART=1 TW_DRAGTEST=1 Godot_console.exe --path . --rendering-driver opengl3
TW_AUTOSTART=1 TW_MARKER_SHOT=1 Godot_console.exe --path . --rendering-driver opengl3
TW_AUTOSTART=1 TW_END_SHOT=1 Godot_console.exe --path . --rendering-driver opengl3
TW_MENU_SHOT=1 Godot_console.exe --path . --rendering-driver opengl3
TW_LAUNCHER_SHOT=1 Godot_console.exe --path . --rendering-driver opengl3
```

Test entry points:

- `test_phase2.gd` — in-game self-test suite (runs when `TW_SELFTEST=1`).
- `test_character_m1.gd`, `test_character_m3.gd`, `test_character_m4.gd` — character DNA/scavenging, LOD/rig-pool/culling, and Character Creator + Launcher E2E tests.
- `test_combat.gd` — `-s` standalone combat smoke test.
- `bench_sim.gd` — `-s` performance benchmark for the sim kernel and battle-wide LOD 2 batching.

## Architecture (short version)

- `menu/launcher.gd` / `menu/launcher.tscn` — Game Launcher & Mod Manager entry
  screen (toggle/reorder mods, add external mod folders & `.pck`/`.zip` packs,
  save/load JSON load-order presets, and launch the game).
- `scripts/mod_loader.gd` (`ModLoader` autoload) & `scripts/mod_api.gd` —
  Luanti-inspired mod pack discovery (`res://mods/`, `user://mods/`, external OS
  folders, `.pck`/`.zip`), load-order JSON persistence, live overlay reloading,
  dependency ordering, event bus, and registration API (`register_unit`,
  `register_ability_effect`, `register_ai`, `register_victory_rule`,
  `register_hud_button`, `register_map`, `register_terrain_type`, `set_hostile`).
- `menu/main_menu.gd` / `menu/main_menu.tscn` — pre-battle setup screen (map
  picker, per-team unit composition, and `← Launcher / Mods` back button).
- `scripts/game_setup.gd` (`GameSetup` autoload) — stores pre-battle map and
  army composition choices and discovers base + mod maps.
- `scripts/game_world.gd` (`GameWorld` autoload) — map JSON loader, 3D
  heightfield (`height_at`), terrain speed queries, vertex-coloured terrain
  mesh, and `MultiMeshInstance3D` tree/rock decorations.
- `scripts/unit_data.gd` — unit archetype registry merged from `data/units.json`
  and enabled mod overlays.
- `scripts/settings.gd` — settings layer (`defaults → data/ → mods/`), key &
  mouse binding parser, and runtime `InputMap` registration for camera actions.
- `scripts/loc.gd` — localization table loader (`data/strings.json` + mod
  overlays) selected by `ui.language`.
- `scripts/battle_manager.gd` — slim battle orchestrator coordinating spawning,
  input, selection, orders, squads, and game loop.
- `scripts/sim_scheduler.gd` — spatial-hash grid maintenance, stable `sim_index`
  lookup, and `WorkerThreadPool` parallel target scans.
- `scripts/formation_layout.gd` — pure line, block, and preset formation layout
  & preview geometry.
- `scripts/battle_hud.gd` — battle UI, unit/squad panel, ability bar, mod HUD
  buttons, and battle-end summary overlay.
- `scripts/squad_manager.gd` — full-screen drag-and-drop squad organiser with
  searchable unit picker.
- `scripts/order_markers.gd` — pooled ground overlays for the selection: order
  arrows and ranged weapon-range bands.
- `scripts/unit.gd` — one unit: movement, AABB footprint separation, combat
  (armor/AP/dodge/parry/block/charge), morale/routing, abilities, cached enemy
  ("neighbour list").
- `scripts/building.gd` — `Unit` subclass for static destructible team-2
  buildings.
- `scripts/sim_grid.gd` — linked-cell spatial hash grid with cutoff-radius
  queries and static worker-thread chunk scan.
- `menu/character_creator.gd` / `menu/character_creator.tscn` — interactive 3D
  GNM Character Creator studio (accessible from both `menu/launcher.tscn` and
  `menu/main_menu.tscn`) with Copy-on-Write saving to `user://custom_characters.json`.
- `scripts/character/` — decoupled character & animation subsystem
  (`appearance_store.gd`, `character_dna.gd`, `character_registry.gd`,
  `outfit_registry.gd`, `animation_registry.gd`, `gnm_asset_loader.gd`,
  `gnm_placeholder_factory.gd`, `bone_texture_baker.gd`,
  `character_assembler.gd`, `skeleton_modifier_adapter.gd`, `hero_rig_pool.gd`).
- `scripts/unit_renderer.gd` & `shaders/unit_instanced.gdshader` — unified
  distance-based 4-tier renderer (`HeroRigPool` LOD 0/1, battle-wide modular
  GPU-skinned LOD 2 buckets, and shadow-free LOD 3 silhouettes).
- `battle_camera.gd` — yaw-plane RTS camera: settings-driven WASD/QE/RF/ZX,
  event-driven wheel scroll (vertical or dolly zoom), middle-drag orbit and
  configurable drag-pan.

See `PERFORMANCE.md` for how the simulation is parallelised across cores, and
`PLAN.md` for known issues and upcoming work.
