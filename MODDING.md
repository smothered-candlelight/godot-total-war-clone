# Modding Guide

The game is data-driven on purpose: **you can change almost everything by
editing JSON files — no code required.** All moddable files live in `data/`,
and an optional `mods/` overlay folder is merged on top at startup.

## Quick start

| I want to...                        | Edit this file              |
| ----------------------------------- | --------------------------- |
| Change unit stats / colors          | `data/units.json`           |
| Add a brand-new unit type           | `data/units.json`           |
| Change map size, terrain, rivers    | `data/terrain.json`         |
| Keep tweaks without touching the above | create `mods/units.json` and/or `mods/terrain.json` |

Precedence: built-in defaults → `data/*.json` → `mods/*.json`. Later files
win, and dictionaries are merged key-by-key (so you can change just one
number).

## `data/units.json` — unit archetypes

Each top-level key is a unit type id. Fields:

```jsonc
"archer": {
  "display":   "Archers",     // name shown above the blob and in the unit pane
  "color":     [1.0, 0.6, 0.1], // RGB in 0..1
  "max_hp":    80,            // squad hit points (one blob = one squad)
  "atk":       12,            // damage per attack tick
  "atk_range": 40.0,          // meters; melee units use ~2.6-3.4
  "ranged":    true,          // true = shoots from a distance
  "speed":     6.0,           // meters/second (terrain multiplies this!)
  "bonus": { "cavalry": 2.0 } // damage x-multiplier vs listed unit types
}
```

**Adding a new unit** is just a new key, e.g. `"war_elephant"`. The battle
spawner automatically gives any unknown type its own column in both armies —
no other changes needed. Use keys `Shift+1..5` to spawn units at the camera
(extend `SPAWN_TYPES` in `scripts/battle_manager.gd` if you want more than
five hotkey slots).

Invalid or missing fields degrade gracefully: unknown unit types fall back
to a generic melee squad with a warning in the console instead of crashing.

## `data/terrain.json` — the battlefield

```jsonc
{
  "map_half": 80.0,   // map extends +/- this many meters from center
  "cell_size": 4.0,   // terrain grid resolution (smaller = more detail, more cells)
  "spawn_x": 45.0,    // each army starts this far from the center
  "seed": 12345,      // deterministic terrain layout (change for a new map)

  "types": {          // terrain types: color + movement speed multiplier
    "grass":  { "color": [0.60, 0.65, 0.52], "speed_mult": 1.0 },
    "rough":  { "color": [0.50, 0.44, 0.30], "speed_mult": 0.7 },
    "forest": { "color": [0.27, 0.42, 0.26], "speed_mult": 0.55 },
    "river":  { "color": [0.28, 0.44, 0.70], "speed_mult": 0.35 },
    "road":   { "color": [0.70, 0.64, 0.52], "speed_mult": 1.4 }
  },

  "river": {          // a meandering band; the road always bridges it
    "center_x": 0.0, "width": 6.0, "meander": 9.0, "wavelength": 45.0
  },
  "road": { "half_width": 2.5 },   // east-west highway through the center

  "patches": [        // random blobs of a terrain type
    { "count": 8, "radius_min": 8.0, "radius_max": 16.0, "type": "rough" },
    { "count": 7, "radius_min": 6.0, "radius_max": 14.0, "type": "forest" }
  ]
}
```

You can add your own terrain type (e.g. `"swamp"`), reference it from a
patch entry, and units will automatically be slowed/speeded by it. Remove
the `river` or `road` keys entirely to delete those features.

## Terrain rules of engagement

- Terrain only affects **movement speed** (`speed_mult` above).
- Roads bridge rivers, so the central highway is always crossable.
- Random patches never spawn within 8m of the army columns.

## Testing your mod

From the project root (Windows):

```bat
:: syntax-check every script
"C:\...\Godot_console.exe" --headless --check-only --script scripts/battle_manager.gd

:: run a headless battle simulation
"C:\...\Godot_console.exe" --headless -s test_combat.gd

:: or just launch the game normally
"C:\...\Godot_console.exe" --path .
```

In-game, press **F12** to save a screenshot to
`%APPDATA%\Godot\app_userdata\Godot_Total_War_Clone\screenshots`.

## Code layout (for deeper changes)

| File                       | Role                                             |
| -------------------------- | ------------------------------------------------ |
| `scripts/game_world.gd`    | Autoload singleton: terrain generation + queries  |
| `scripts/unit_data.gd`     | Unit archetype registry + JSON overlay merging    |
| `scripts/unit.gd`          | One squad blob: movement, combat, labels          |
| `scripts/battle_manager.gd`| Armies, selection, orders, UI, win/lose           |
| `battle_camera.gd`         | Total War-style RTS camera                        |