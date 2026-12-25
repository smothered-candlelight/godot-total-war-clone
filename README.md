# Godot Total War Clone

A small real-time strategy battle prototype built in **Godot 4.8**, inspired by
the Total War series: large blob battles, unit selection boxes, formation
movement orders, focused attack commands, terrain that affects movement speed,
JSON-driven unit stats with a modding overlay, and a parallelised simulation
kernel inspired by molecular dynamics codes.

## Running the game

Open the project in Godot 4.8 (or newer) and press F5, or run directly:

```
Godot_v4.8-stable_mono_win64_console.exe --path .
```

The scene entry point is `main.tscn`; the `GameWorld` autoload builds the
procedural battle map at startup.

## Controls

All controls and camera bindings are configurable in `data/settings.json`
(see `MODDING.md`); the table below shows the defaults.

| Input | Action |
| --- | --- |
| WASD | Move camera (yaw-plane). Works at the same time as any drag gesture or the wheel |
| Mouse wheel | Raise / lower the camera (scroll up/down). Set `camera.wheel_mode: "dolly_zoom"` for the old zoom behaviour |
| Middle-drag | **Orbit** the view (yaw + pitch, pitch clamped so it cannot flip). Configurable via `camera.rotate_button` |
| Pan button drag | Translate the camera in screen space. Disabled by default; set `camera.pan_button` to e.g. `"right"` or `"shift+middle"` |
| Z / X | Raise / lower camera height |
| Q / E | Rotate yaw, R / F: pitch |
| Left click / left-drag box | Select friendly units (axis-aligned screen-space box) |
| Right click ground | Move selected units in a grid formation. Squads that were formed by a line-formation order keep their shape |
| **Long right-drag** | **Line order**: the selection forms up along the dragged line (parallel lines when space runs out); squads stay together and remember the shape until an attack order makes them forget it |
| Right click enemy | Focused attack order. Ranged units either volley or charge, according to the **Ranged orders** toggle in the Units panel (`battle.ranged_order_mode`). In `VOLLEY` they hold their ground and fire at enemies in range — they do **not** reposition to keep their distance (a separate "maintain range / kite" toggle is planned) |
| Tab | Select all units (works even while a UI button has focus) |
| Esc | Deselect (closes an open popup menu first) |
| **H** | Halt the selection: cancels move and attack orders in place, leaving volley/snipe fire discipline untouched |
| **O** | Formation popup for the selection: Default block / Line / Column / Square / Circle / Spread out |
| 1–9 | Select unit group (Ctrl+1–9 assign/ungroup, Shift+1–7 spawn a test unit) |
| **Space** | Pause / resume the battle (exactly one toggle per press) |
| **, / .** | Battle speed down / up (`battle.speed_step`, range `speed_min`–`speed_max`) |
| Speed bar (bottom-left) | Pause button, 0.5×/1×/2× presets, fine slider |
| F12 | Save a screenshot to the user data folder |

### Unit panel (top-right)

- Each row is one unit: name and remaining HP percentage.
- **Click** a row = select only that unit. **Ctrl+click** = add/remove it from
  the current selection.
- Selected rows are highlighted with a filled background in the unit's colour,
  a bright border and a `▶` marker.
- Units assigned to a group (1–9) are listed together, adjacent and inside a
  bordered box under a `— Group N —` header; unassigned units follow below an
  `— ungrouped —` divider. The row list scrolls when an army outgrows the panel.
- **Squad rows** command whole squads: one row per squad with its member count,
  average HP% and fire-mode tags (`[V/C]` volley/charge, `[S/W]` snipe/fire-at-
  will, `?` when members disagree). Click selects every member; right-click
  opens the member manager (disband, remove members). Right-click any unit row
  to join/leave/create squads — a unit belongs to at most one squad.
- **Ranged orders** and **Snipe** buttons (top of the panel) apply to the current
  selection: one press flips just the selected units (a mixed selection is
  unified to the configured defaults, `battle.mixed_ranged_default` /
  `battle.mixed_snipe_default`); with nothing selected they flip the battle-wide
  default used for newly spawned units. `VOLLEY` holds at weapon range and
  shoots, `CHARGE` sends ranged units into melee; a **sniping** unit holds fire
  entirely until given an explicit attack order.
- Ranged types with limited arrows show their remaining count in brackets, e.g.
  `Archers 100% (7)`. At 0 arrows the squad holds fire.

### Orders on the ground

Selecting units draws their current orders straight onto the battlefield:

- A **cyan arrow** points from each selected unit at its move destination; an
  **attack order** (focused fire) is drawn in red.
- Selected **ranged units** get a thin band on the ground marking their weapon
  range, so you can see how far they can shoot before committing.

Both are toggled and scaled through the `markers` settings block
(`markers.enabled`, `markers.arrow_scale`, `markers.show_range_rings`).

## Documentation map

| File | Contents |
| --- | --- |
| `PLAN.md` | Roadmap, phase history, and the bug-fix log for each phase |
| `MODDING.md` | How to change unit stats, terrain and settings via `data/` + `mods/` JSON |
| `PERFORMANCE.md` | Molecular-dynamics-inspired simulation optimisations, benchmarks |

## Development & testing

Everything runs headless; no rendering required for the test harnesses.

```
# Full self-test suite (terrain, mods, groups, selection pane + grouping
# visuals, drag box, speed controls, pause/resume, settings layer, keyboard/
# mouse input regressions, spatial-grid targeting, order markers, ammunition
# and ranged-order behaviour, squads + snipe mode, halt + formations):
# 154 checks.
TW_SELFTEST=1 Godot_console.exe --headless --rendering-driver opengl3 --path .

# Standalone combat simulation (no UI, brute-force targeting fallback):
Godot_console.exe --headless -s test_combat.gd

# Performance benchmark (spawns 600+ units and times the sim paths):
Godot_console.exe --headless -s bench_sim.gd -- --bench-units=600

# Drag-box visual regression (writes screenshots mid-drag at several camera angles):
TW_DRAGTEST=1 Godot_console.exe --path . --rendering-driver opengl3

# Order-marker visual check (selects a mixed group, issues move then attack
# orders, and screenshots both states):
TW_MARKER_SHOT=1 Godot_console.exe --path . --rendering-driver opengl3
```

Test entry points:

- `test_phase2.gd` — in-game self-test (runs when `TW_SELFTEST=1`).
- `test_combat.gd` — `-s` combat smoke test.
- `bench_sim.gd` — `-s` performance benchmark for the sim kernel.

## Architecture (short version)

- `scripts/game_world.gd` (autoload) — procedural terrain, per-terrain speed
  multipliers.
- `scripts/unit_data.gd` — unit stat table merged from `data/units.json` and
  the `mods/` overlay.
- `scripts/settings.gd` — settings layer: built-in defaults merged with
  `data/settings.json` and `mods/settings.json`; owns key-binding parsing and
  runtime `InputMap` registration of the camera actions.
- `scripts/battle_manager.gd` — army spawning, input, selection/orders, UI,
  battle-speed control, and the simulation maintenance loop (grid rebuilds +
  parallel target scans).
- `scripts/order_markers.gd` — pooled ground overlays for the selection: order
  arrows and ranged-range bands.
- `scripts/unit.gd` — one unit: movement, separation, combat, cached enemy
  ("neighbour list").
- `scripts/sim_grid.gd` — linked-cell spatial hash grid with cutoff-radius
  queries and a static chunk function for worker threads.
- `battle_camera.gd` — yaw-plane RTS camera: settings-driven movement,
  event-driven wheel scroll (up/down or dolly zoom), middle-drag panning.

See `PERFORMANCE.md` for how the simulation is parallelised across cores.