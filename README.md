# Godot Total War Clone

A small real-time strategy battle prototype built in **Godot 4.7**, inspired by
the Total War series: large blob battles, unit selection boxes, formation
movement orders, focused attack commands, terrain that affects movement speed,
JSON-driven unit stats with a modding overlay, and a parallelised simulation
kernel inspired by molecular dynamics codes.

## Running the game

Open the project in Godot 4.7 (or newer) and press F5, or run directly:

```
Godot_v4.7.2-stable_mono_win64_console.exe --path .
```

The scene entry point is `main.tscn`; the `GameWorld` autoload builds the
procedural battle map at startup.

## Controls

| Input | Action |
| --- | --- |
| WASD | Move camera (yaw-plane) |
| Mouse wheel | Zoom (dolly along view direction) |
| Z / X | Raise / lower camera height |
| Q / E | Rotate yaw, R / F: pitch |
| Left click / left-drag box | Select friendly units (axis-aligned screen-space box) |
| Right click ground | Move selected units in a grid formation |
| Right click enemy | Focused attack order (pursue anywhere until it dies) |
| Tab | Select all units |
| Esc | Deselect |
| 1–5 | Select unit group (Ctrl+1–9 assign/ungroup, Shift+1–5 spawn a test unit) |
| **Space** | Pause / resume the battle |
| **, / .** | Battle speed down / up by 0.25× (range 0.25×–4×) |
| Speed bar (bottom-left) | Pause button, 0.5×/1×/2× presets, fine slider |
| F12 | Save a screenshot to the user data folder |

## Documentation map

| File | Contents |
| --- | --- |
| `PLAN.md` | Roadmap and phase history (what shipped in each phase) |
| `MODDING.md` | How to add/override unit stats via `data/` and `mods/` JSON |
| `PERFORMANCE.md` | Molecular-dynamics-inspired simulation optimisations, benchmarks |

## Development & testing

Everything runs headless; no rendering required for the test harnesses.

```
# Full self-test suite (terrain, mods, groups, selection pane, drag box,
# speed controls, pause/resume, spatial-grid targeting):
TW_SELFTEST=1 Godot_console.exe --headless --rendering-driver opengl3 --path .

# Standalone combat simulation (no UI, brute-force targeting fallback):
Godot_console.exe --headless -s test_combat.gd

# Performance benchmark (spawns 600+ units and times the sim paths):
Godot_console.exe --headless -s bench_sim.gd -- --bench-units=600

# Drag-box visual regression (writes screenshots mid-drag at several camera angles):
TW_DRAGTEST=1 Godot_console.exe --path . --rendering-driver opengl3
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
- `scripts/battle_manager.gd` — army spawning, input, selection/orders, UI,
  battle-speed control, and the simulation maintenance loop (grid rebuilds +
  parallel target scans).
- `scripts/unit.gd` — one unit: movement, separation, combat, cached enemy
  ("neighbour list").
- `scripts/sim_grid.gd` — linked-cell spatial hash grid with cutoff-radius
  queries and a static chunk function for worker threads.
- `battle_camera.gd` — yaw-plane RTS camera.

See `PERFORMANCE.md` for how the simulation is parallelised across cores.