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
| Change camera / speed / UI / keys   | `data/settings.json`        |
| Keep tweaks without touching the above | create `mods/units.json`, `mods/terrain.json` and/or `mods/settings.json` |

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
  "bonus": { "cavalry": 2.0 },// damage x-multiplier vs listed unit types
  "ammo":      24,            // OPTIONAL: shots before the unit runs dry.
                              // Omit (or set -1) for unlimited ammunition.
  "default_volley": true,     // OPTIONAL: override battle.ranged_order_mode
  "default_snipe": false      //        for THIS type when it spawns
}
```

Only ranged types can run out of arrows: once `ammo` reaches 0 the unit stops
firing and holds its ground, and the unit pane shows the count in brackets
(`Archers 100% (7)`). Melee types ignore the field entirely.

**Adding a new unit** is just a new key, e.g. `"war_elephant"`. The battle
spawner automatically gives any unknown type its own column in both armies —
no other changes needed. Use keys `Shift+1..7` to spawn units at the camera;
the list behind those keys is `battle.spawn_types` in `data/settings.json`
(add more entries, or raise `input.spawn_count`, to get more hotkey slots).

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
  ],

  "hills": [          // smooth height bumps (Phase 11): real 3D elevation
    { "x": 20.0, "z": -30.0, "radius": 18.0, "height": 4.0 }
  ],

  "buildings": [      // destructible static props (Phase 11)
    { "x": 16.0, "z": -14.0, "hp": 900 }
  ]
}
```

You can add your own terrain type (e.g. `"swamp"`), reference it from a
patch entry, and units will automatically be slowed/speeded by it. Remove
the `river` or `road` keys entirely to delete those features.

A patch entry may also be an **explicit single patch**: give it `x`, `z` and
`type` (optionally `radius`) instead of `count` + radius ranges, and the blob
is placed exactly there — this lets you author a map cell-by-cell instead of
trusting random blobs. The ground mesh is a real heightfield: every vertex is
elevated by `GameWorld.height_at(x, z)`, which sums smoothstep hills from the
`hills` list; units and buildings sample the same function so they sit on the
slope instead of floating.

**Buildings** are destructible team-2 scenery (`scripts/building.gd`):
they block movement (their wider collision disc makes troops slide around
them), are ignored by all auto-targeting, never count toward victory/defeat,
and can only be destroyed by explicit attack orders. Their stats come from the
`"building"` entry in `data/units.json`; per-instance HP overrides come from
the `hp` field above.

## `data/settings.json` — gameplay, UI and input settings

Everything below has a built-in default in `scripts/settings.gd`; the JSON file
only needs the keys you want to change (missing keys fall back, and unknown
keys are ignored with a console warning rather than a crash). A
`mods/settings.json` is merged on top for personal tweaks.

```jsonc
{
  "camera": {
    "move_speed": 50.0,        // m/s of WASD camera movement
    "rotation_speed": 90.0,    // deg/s for Q/E/R/F
    "zoom_speed": 30.0,        // reference speed used when scaling dolly zoom
    "wheel_mode": "vertical",  // "vertical" = wheel scrolls the camera up/down
                               // "dolly_zoom" = old behaviour (wheel zooms)
    "wheel_step": 6.0,         // metres per wheel notch
    "wheel_smoothing": 12.0,   // higher = snappier wheel response
    "rotate_enabled": true,    // master switch for the drag-orbit gesture
    "rotate_button": "middle", // button that orbits the view; accepts a
                               // modifier prefix too ("shift+middle")
    "drag_rotate_sensitivity": 0.2, // degrees of view rotation per pixel dragged
    "pitch_min_deg": -85.0,    // how far down the camera may tilt
    "pitch_max_deg": 25.0,     // how far up (past the horizon) it may tilt

    // Phase 11: while a rotate-drag is held, the OS cursor is warped back to
    // the screen centre once it drifts past the recenter radius, so long orbit
    // sweeps are limited only by how far you drag, not by the screen edge.
    "orbit_warp_enabled": true,
    "orbit_recenter_px": 240.0,

    "pan_enabled": true,       // master switch for drag-panning
    "pan_button": "none",      // "none" | "middle" | "right" | "shift+middle"...
                               // set it to "right" and a right-drag pans instead
                               // of issuing a move order
    "pan_speed": 1.0,          // screen-space pan multiplier
    "min_height": 2.0,         // camera height clamp
    "max_height": 120.0
  },

  "sim": {
    "grid_rebuild_interval": 0.15,   // s between spatial-hash grid rebuilds
    "parallel_scan_interval": 0.5,   // s between parallel target-scan passes
    "parallel_min_units": 40         // below this many units, scan single-threaded
  },

  "battle": {
    "units_per_column": 3,   // squads per army column (total = types x this)
    "column_gap": 4.0,       // metres between columns
    "spawn_types": ["archer", "sword", "spear", "pike", "cavalry",
                    "javelin", "axemen"],
    "speed_min": 0.25,       // battle-speed slider range (x)
    "speed_max": 4.0,
    "speed_step": 0.25,      // , / . key increments
    "ranged_order_mode": "range", // what a right-click attack order means for
                       // ranged units: "range"/"volley" = hold the current
                       // ground and fire at anything in weapon range (no
                       // repositioning to keep range — that is a separate,
                       // planned toggle); "melee"/"charge" = close to melee.
                       // The Units panel toggle flips this at runtime — but
                       // only for the CURRENT SELECTION; with nothing selected
                       // it flips this battle-wide default for new spawns.
    "default_snipe": false,  // same rule: battle-wide default for newly
                       // spawned units (per-type `default_snipe` overrides).
                       // A sniping ranged unit holds fire until ordered to
                       // attack explicitly.
    "mixed_ranged_default": "volley", // what a mixed-selection VOLLEY/CHARGE
    "mixed_snipe_default": "snipe",   // toggle press unifies to
    "separation_push": 2.5            // m/s at which idle units shove each
                                     // other apart so they never stack
  },
  // Note: `input.commands` also has "halt": "h" (cancel all orders in place,
  // fire discipline untouched) and "formation": "o" (formation popup).

  "ui": {
    "click_pick_radius_px": 48.0,   // screen-space click tolerance for units
    "drag_click_threshold_px": 8.0, // below this a drag counts as a click
    "pane_width": 236.0,            // unit panel size in pixels
    "pane_height": 620.0,     // height of the unit panel (rows scroll inside)
    "pane_margin": 16.0,      // gap between the panel and the screen edge
    "pane_row_font": 12,
    "pane_refresh": 0.3,            // s between unit-panel refreshes
    "formation_spacing": 3.5,       // spacing of grid formations
    "order_preview_clamp": 46.0,    // how far an order preview may extend (m)
    "language": "en"                // string table to use (see strings.json)
  },

  "markers": {                // ground overlays for the current selection
    "enabled": true,          // master switch for order arrows + range rings
    "arrow_scale": 1.0,       // size multiplier for the order arrows
    "show_range_rings": true, // draw a band at ranged units' weapon range
    "range_ring_alpha": 0.28  // transparency of that band
  },

  "input": {
    "group_first_key": "1",   // first group key
    "group_count": 9,         // number of groups (Ctrl+N assign/ungroup, N recall)
    "spawn_first_key": "1",   // first spawn hotkey
    "spawn_count": 5,         // number of Shift+N spawn slots
    "group_assign_modifier": "ctrl",
    "spawn_modifier": "shift",

    // Hotkeys. Values are "key name" or "keyname+modifier" tokens:
    // space, tab, enter, escape, backspace, comma, period, slash, minus, plus,
    // up/down/left/right, a-z, 0-9, f1-f12 — optionally + ctrl/shift/alt/meta.
    "commands": {
      "pause": "space",
      "speed_down": "comma",
      "speed_up": "period",
      "select_all": "tab",
      "deselect": "escape",
      "screenshot": "f12",
      "toggle_help": "f8"   // shows/hides the control-explanation overlay
    },

    // Camera keys. Each action takes a LIST of bindings (any one works), so you
    // can offer several keys for the same movement, e.g. ["w", "up"].
    "camera_bindings": {
      "camera_forward": ["w"],
      "camera_backward": ["s"],
      "camera_left": ["a"],
      "camera_right": ["d"],
      "camera_up": ["z"],
      "camera_down": ["x"],
      "camera_rotate_left": ["q"],
      "camera_rotate_right": ["e"],
      "camera_rotate_up": ["r"],
      "camera_rotate_down": ["f"]
    }
  }
}
```

Notes:

- **You do not need to edit `project.godot` to rebind the camera.** The
  bindings above are registered into Godot's `InputMap` at startup by
  `Settings.apply_camera_bindings()`, which overrides the project-level
  definitions. Modifiers may be combined (`"ctrl+shift+r"`).
- Invalid binding tokens print a warning and are skipped; the rest still apply.
- **Letters must be written as letters** (`"w"`, `"shift+w"`), never as ASCII
  codes: Godot's `KEY_W` is 65+alphabet offsets while `'w'` is 119 in ASCII, and
  registering the raw ASCII value silently produced dead bindings (this was the
  "WASD stopped working" bug).
- Keyboard and mouse gestures are independent: a key can be held while dragging,
  and the wheel keeps scrolling mid-drag.
- The unit panel lists grouped units adjacent to each other inside a bordered
  box; its width/height/font come from the `ui.*` keys above.

## `data/strings.json` — localization (Phase 11)

User-facing text lives in a swappable string database instead of being baked
into scripts:

```jsonc
{
  "en": {
    "help_text": "WASD move ... (F8 hides this panel)",
    "status_halted": "Halt: %d unit(s) stopping in place",
    "...": "..."
  }
}
```

* `scripts/loc.gd` loads `data/strings.json`, then deep-merges
  `res://mods/strings.json` over it (mods may add a second language or replace
  individual keys).
* The active language is the `ui.language` setting in `data/settings.json`
  (`"en"`, or any other table key you ship, e.g. `"zh"`).
* Missing translations fall back to the English table, then to the raw key —
  a typo can never crash the UI.
* `%s` / `%d` placeholders are formatted with the arguments passed at the call
  site: `Loc.t("status_halted", [3])`.

To add a language: create another top-level key in your mod's `strings.json`
with the same structure, then set `ui.language` to it.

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
| `scripts/settings.gd`      | Settings layer: defaults + data/ + mods/ merge, key bindings |
| `scripts/unit.gd`          | One squad blob: movement, combat, labels          |
| `scripts/battle_manager.gd`| Armies, selection, orders, UI, win/lose           |
| `battle_camera.gd`         | Total War-style RTS camera (settings-driven)      |
| `data/settings.json`       | Camera / sim / battle / UI / input settings       |