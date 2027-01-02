# Modding Guide

The game is built around a **Luanti-inspired modding architecture** (`ModLoader`
+ `ModAPI`): you can tweak stats via plain JSON **or** ship multi-mod packs with
dependencies, custom maps, custom 3D scenes, custom ability effects, pluggable
unit AI, custom victory rules, declarative HUD buttons, and combat/lifecycle
event hooks — without touching core engine scripts.

## Quick start

| I want to... | Edit / create |
| --- | --- |
| Change unit stats, abilities, footprints, 3D scenes, or AI | `data/units.json` or `mods/<pack>/units.json` |
| Add a brand-new unit type | `data/units.json` or `mods/<pack>/units.json` |
| Change the default battlefield map | `data/terrain.json` |
| Add a new selectable battlefield map | `data/maps/<map>.json` or `mods/<pack>/maps/<map>.json` |
| Change camera / speed / UI / keys / language | `data/settings.json` or `mods/<pack>/settings.json` |
| Edit or translate UI strings | `data/strings.json` or `mods/<pack>/strings.json` |
| Write a scripted mod pack (custom rules, AI, effects, hooks, HUD) | `mods/<pack>/mod.json` + `mods/<pack>/init.gd` (see `mods/example_pack/`) |
| Drop in personal tweaks or `.pck` packs outside the repo | `user://mods/<pack>/`, `user://mods/*.pck`, external OS folders via Launcher, or `mods/*.json` |
| Toggle mods, adjust load order, save/load JSON presets | Built-in **Game Launcher & Mod Manager** (`menu/launcher.tscn`) |

### Merge precedence (`ModLoader`)

1. Built-in defaults
2. `res://data/<file>.json`
3. Enabled mod packs under `res://mods/<pack>/`, `user://mods/<pack>/`, and any
   **external mod folders** or `.pck`/`.zip` packs added in the Launcher, sorted
   in **topological dependency order** (`depends`, tie-broken by the Launcher's
   explicit user load order, then `load_order`, then `id`)
4. Legacy flat overlays (`res://mods/<file>.json`, then `user://mods/<file>.json`)

Later files win, and dictionaries merge key-by-key.

## Game Launcher, External Mods & Load-Order JSON (Phase 16)

Launching the project opens `menu/launcher.tscn`:

- **Toggle & Reorder**: Check/uncheck any discovered mod pack and use `▲` / `▼`
  to change override precedence. Dependencies are checked automatically and
  missing/disabled dependencies are flagged with a warning badge.
- **External Mods (outside `data/`)**:
  - Click **+ Add Mod Folder…** to pick either a single mod folder containing
    `mod.json` (plus optional JSON overlays, `maps/*.json`, and `init.gd`), or
    a parent directory containing multiple mod subfolders anywhere on disk.
  - Click **+ Add .pck / .zip…** to mount an external Godot resource pack.
  - External GDScript entry scripts (`"entry_script": "init.gd"`) are compiled
    and executed directly from the external folder.
- **Save / Load Order JSON**:
  - Changes auto-save to `user://mod_load_order.json`.
  - Use **Save Order JSON…** / **Load Order JSON…** to export and switch between
    named preset files anywhere on disk. Format:

```json
{
  "version": 1,
  "external_dirs": ["C:/MyMods/medieval_overhaul"],
  "external_pcks": ["C:/MyMods/extra_maps.pck"],
  "mods": [
    { "id": "example_pack", "enabled": true },
    { "id": "medieval_overhaul", "enabled": true }
  ]
}
```

- **Start Game / Quick Battle**: Applies the active mod load order live and
  enters `START_SCENE_PATH` (`menu/main_menu.tscn`, easy single-constant swap
  when a campaign/hub screen is added later) or jumps straight into `main.tscn`.
  `menu/main_menu.tscn` includes a **← Launcher / Mods** button to return.

## Mod Packs & Scripted Modding API (Phase 15)

Create a folder under `res://mods/<mod_id>/` or `user://mods/<mod_id>/` with a
`mod.json` manifest (see the ready-to-enable `mods/example_pack/`):

```jsonc
{
  "id": "example_pack",
  "name": "Example Scripted Mod Pack",
  "version": "1.0.0",
  "author": "you",
  "description": "Adds paladins, AoE healing, vanguard AI, kill counter, and an arena map.",
  "enabled": true,
  "load_order": 100,
  "depends": [],           // list of required mod IDs (sorted before this mod)
  "entry_script": "init.gd" // optional GDScript implementing `func mod_init(api)`
}
```

Any `units.json`, `settings.json`, `strings.json`, `terrain.json`, or
`maps/*.json` inside an enabled mod pack is discovered and merged automatically.
`.pck` / `.zip` resource packs placed in `user://mods/` are mounted automatically
at startup.

### `ModAPI` surface (`func mod_init(api)`)

```gdscript
extends RefCounted

func mod_init(api) -> void:
	# 1. Content registration
	api.register_unit("my_unit", { ... })
	api.register_terrain_type("lava", { "color": [1.0, 0.25, 0.0], "speed_mult": 0.3 })
	api.register_map("maps/arena.json", "My Arena")

	# 2. Custom ability effect keys (invoked when a unit uses an ability containing that key)
	api.register_ability_effect("aoe_heal", func(caster, value, effect_dict, mgr):
		...
	)

	# 3. Pluggable AI controllers (referenced via `"ai": "my_ai"` in units.json,
	#    or register `"default_enemy"` to replace team 1's default AI globally)
	api.register_ai("vanguard", func(unit, sim_delta, enemy, mgr):
		...
	)

	# 4. Custom victory rules (selected via map JSON `"victory_rule"`,
	#    settings `"battle.victory_rule"`, or `ModLoader.active_victory_rule`)
	api.register_victory_rule("survive_60s", func(mgr):
		return "SURVIVED!" if ... else false
	)

	# 5. Declarative HUD buttons & team diplomacy
	#    "dock" places the button in a dedicated screen-edge holder:
	#    "bottom" (default, beside Controls F8) | "top" | "left" | "right"
	api.register_hud_button({ "id": "my_btn", "label": "Info", "dock": "bottom", "tooltip": "...", "callback": func(mgr): ... })
	api.set_hostile(0, 2, false) # optional team alliance / hostility overrides

	# 6. Lifecycle & combat event hooks (higher priority runs first)
	#    Events: "battle_init", "unit_spawn", "before_damage" (mutable amount/cancel),
	#            "after_damage", "unit_killed", "ability_used", "duel_started",
	#            "duel_ended", "battle_tick", "battle_end"
	api.register_hook("before_damage", func(ctx):
		if ctx["defender"].type_id == "paladin":
			ctx["amount"] *= 0.85
	)
```

Built-in example & utility mod packs in `res://mods/`:
- `mods/fps_counter/` — toggleable live FPS, frame time, unit count, and RAM badge.
- `mods/duel_tracker/` — **Duel Notifier & Camera Jump**: listens to `duel_started` / `duel_ended` (in both standard and Mega-Sim battles), displays pop-up notifications + a live active-duels panel, and jumps/tracks the camera straight to any ongoing duel (click row or press `U`).
- `mods/example_pack/` — custom Paladin unit, AoE heal ability, vanguard AI, arena map, and kill tracker.

## `data/units.json` — unit archetypes

Each top-level key is a unit type id. Fields:

```jsonc
"cavalry": {
  "display":         "Cavalry",         // name shown above the blob and in the UI
  "color":           [0.9, 0.15, 0.15], // RGB in 0..1
  "max_hp":          90,                // unit hit points
  "atk":             12,                // base damage per attack
  "atk_rate":        1.2,               // OPTIONAL: attacks per second (default 1.0)
  "atk_range":       2.8,               // metres; melee units use ~2.6-3.4, ranged 24-40
  "ranged":          false,             // true = shoots from a distance
  "speed":           12.0,              // metres/second (terrain multiplies this!)
  "bonus":           { "archer": 2.0 }, // damage multiplier vs listed unit types

  // Ranged-only optional fields:
  "ammo":            24,                // shots before running dry (-1 or omit = unlimited)
  "default_volley":  true,              // override battle.ranged_order_mode at spawn
  "default_snipe":   false,             // override battle.default_snipe at spawn

  // Phase 12 defensive, morale & siege attributes (all optional):
  "armor":           0.15,              // 0..0.9 fraction of damage negated
  "armor_piercing":  0.0,               // 0..1.0 fraction of defender armor ignored
  "dodge":           0.0,               // 0..0.9 chance to avoid a hit completely
  "parry":           0.0,               // 0..0.9 melee-only chance to halve damage
  "block":           0.0,               // 0..0.9 melee-only chance to reduce damage
  "block_reduction": 0.4,               // 0..1.0 damage reduction when block triggers
  "charge_bonus":    2.0,               // melee damage multiplier when moving recently
  "building_damage": 0.5,               // damage multiplier vs destructible buildings
  "morale":          95,                // starting morale 0..100 (routs <= 25, rallies >= 55)

  // Phase 12 active abilities (optional array):
  "abilities": [
    {
      "id":       "thunder_charge",     // unique id for cooldown & grouping in UI
      "name":     "Thunder Charge",     // label on the ability button
      "cooldown": 15.0,                 // seconds (simulation time)
      "effect": {
        "atk_mult":       2.0,          // timed buffs require "duration" > 0
        "speed_mult":     1.2,
        "armor_add":      0.25,
        "duration":       4.0,
        "morale_restore": 35,           // instant morale recovery (can rally)
        "heal":           20            // instant HP recovery (clamped to max_hp)
      }
    }
  ],

  // Phase 13 physical footprint (optional; defaults to [1.6, 1.4, 1.6]):
  "body_size":       [2.0, 1.6, 2.8],   // [width, height, depth] metres; scales 3D mesh
                                        // and AABB collision/separation footprint

  // Phase 15 extensible visuals & AI (all optional):
  "scene":           "res://mods/my_pack/models/knight.tscn", // custom 3D model scene
  "ai":              "vanguard"         // pluggable AI id registered via ModAPI.register_ai
}
```

Notes:

- Only ranged types consume `ammo`: once `ammo` reaches `0` the unit stops
  firing and holds its ground, and the unit pane displays `(0)`.
- **Adding a new unit** is just adding a new key, e.g. `"war_elephant"` (see
  `mods/units.json` for the shipped `"scout"` example). Both the pre-battle
  menu and the default spawner pick it up automatically. To bind it to a
  `Shift+N` spawn hotkey, add it to `battle.spawn_types` and raise
  `input.spawn_count` in `data/settings.json`.
- Unknown unit types degrade gracefully to a generic melee fallback with a
  console warning instead of crashing.
- The `"building"` key defines default stats for destructible map structures
  and is excluded from army columns and the pre-battle army setup list.

## `data/terrain.json` and `data/maps/*.json` — battlefields

Every `.json` file placed in `data/maps/` is discovered automatically by
`GameSetup.list_maps()` and appears in the pre-battle menu's **Battlefield**
dropdown alongside the default `data/terrain.json`. Any `mods/terrain.json`
overlay is deep-merged on top of whichever map is loaded.

```jsonc
{
  "name":      "Green Fields (default)", // display name in the main menu
  "map_half":  80.0,   // map extends +/- this many metres from center
  "cell_size": 4.0,    // terrain grid resolution (smaller = finer mesh)
  "spawn_x":   45.0,   // each army starts this far from center on +/-X
  "seed":      12345,  // deterministic RNG seed for random "count" patches

  "types": {           // terrain types: vertex color + movement speed multiplier
    "grass":  { "color": [0.60, 0.65, 0.52], "speed_mult": 1.0 },
    "rough":  { "color": [0.50, 0.44, 0.30], "speed_mult": 0.7 },
    "forest": { "color": [0.27, 0.42, 0.26], "speed_mult": 0.55 },
    "river":  { "color": [0.28, 0.44, 0.70], "speed_mult": 0.35 },
    "road":   { "color": [0.70, 0.64, 0.52], "speed_mult": 1.4 }
  },

  // Optional meandering river band (roads always bridge it):
  "river": {
    "center_x": 0.0, "width": 6.0, "meander": 9.0, "wavelength": 45.0
  },

  // Legacy straight central road (optional):
  "road": { "half_width": 2.5 },

  // Phase 12 authored polyline roads (preferred over legacy "road"):
  "roads": [
    { "points": [[-80.0, -10.0], [-20.0, -4.0], [20.0, 6.0], [80.0, 2.0]], "half_width": 2.5 }
  ],

  // Phase 12 cell-override ASCII grid (optional; rows run +Z, chars run +X):
  "grid_chars": { "G": "grass", "R": "rough", "F": "forest" },
  "grid": [
    "RRRRGGGG...",
    "RRRRGGGG..."
  ],

  // Terrain patches: explicit single blobs (x/z/radius/type) OR seeded random blobs (count):
  "patches": [
    { "x": -24, "z": -38, "radius": 9.0, "type": "forest" },
    { "count": 6, "radius_min": 8.0, "radius_max": 16.0, "type": "rough" }
  ],

  // Phase 11/12 smoothstep 3D hills (also computes slope normals for shading):
  "hills": [
    { "x": 20.0, "z": -30.0, "radius": 18.0, "height": 4.0 }
  ],

  // Phase 11 destructible buildings (team 2; hp overrides units.json "building"):
  "buildings": [
    { "x": 16.0, "z": -14.0, "hp": 900 }
  ]
}
```

Terrain priority at `(x, z)` in `GameWorld.cell_type_at`:
1. Legacy `"road"` band
2. Polyline `"roads"`
3. `"grid"` / `"grid_chars"` cell overrides
4. `"river"` band
5. `"patches"` (first matching circle)
6. `"grass"` fallback

Visual decorations: `"forest"` patches automatically spawn instanced low-poly
trees and `"rough"` patches spawn instanced rocks (`MultiMeshInstance3D`); they
are purely visual and do not add separate collision boxes.

**Buildings** (`scripts/building.gd`) are static team-2 obstacles with a wider
collision footprint (`2.4 m` half-extents), excluded from auto-targeting and
win/loss counts, and attackable via explicit right-click attack orders.

## `data/settings.json` — gameplay, UI and input settings

Everything below has a built-in default in `scripts/settings.gd`; the JSON file
only needs the keys you want to change. A `mods/settings.json` is deep-merged
on top for personal tweaks.

```jsonc
{
  "camera": {
    "move_speed": 50.0,        // m/s of WASD camera movement
    "rotation_speed": 90.0,    // deg/s for Q/E/R/F
    "zoom_speed": 30.0,        // reference speed for dolly zoom
    "wheel_mode": "vertical",  // "vertical" = up/down, "dolly_zoom" = zoom along view
    "wheel_step": 6.0,         // metres per wheel notch
    "wheel_smoothing": 12.0,   // higher = snappier wheel response
    "drag_smoothing": 12.0,    // optional; higher = snappier orbit/pan response
    "rotate_enabled": true,    // master switch for drag-orbit
    "rotate_button": "middle", // button that orbits (supports modifier, e.g. "shift+middle")
    "drag_rotate_sensitivity": 0.2, // degrees per pixel dragged
    "pitch_min_deg": -85.0,    // downward pitch clamp
    "pitch_max_deg": 25.0,     // upward pitch clamp
    "orbit_lock_cursor": true, // lock OS cursor (MOUSE_MODE_CAPTURED) while orbiting
                               // (legacy key "orbit_warp_enabled" still accepted)
    "pan_enabled": true,       // master switch for drag-pan
    "pan_button": "none",      // "none" | "middle" | "right" | "shift+middle"...
    "pan_speed": 1.0,          // screen-space pan multiplier
    "min_height": 2.0,
    "max_height": 120.0
  },

  "sim": {
    "grid_rebuild_interval": 0.15, // seconds between spatial-hash grid rebuilds
    "parallel_scan_interval": 0.5, // seconds between parallel target scans
    "parallel_min_units": 40       // below this count, scan single-threaded
  },

  "battle": {
    "units_per_column": 3,   // default units per type in each army
    "column_gap": 4.0,       // metres between units in a spawn column
    "spawn_types": ["archer", "sword", "spear", "pike", "cavalry",
                    "javelin", "axemen"],
    "speed_min": 0.25,       // battle-speed slider range (x)
    "speed_max": 4.0,
    "speed_step": 0.25,      // , / . key increments
    "ranged_order_mode": "range",     // default for new spawns: "range" (volley) | "melee" (charge)
    "default_snipe": false,           // default snipe mode for new ranged spawns
    "mixed_ranged_default": "volley", // mixed-selection unify target ("volley" | "charge")
    "mixed_snipe_default": "snipe",   // mixed-selection unify target ("snipe" | "will")
    "separation_push": 2.5            // m/s direct positional separation push
  },

  "ui": {
    "click_pick_radius_px": 48.0,   // screen-space click tolerance for units
    "drag_click_threshold_px": 8.0, // below this a drag counts as a click
    "line_drag_min_px": 48.0,       // minimum RMB drag distance for a line order
    "pane_width": 236.0,
    "pane_height": 620.0,
    "pane_margin": 16.0,
    "pane_row_font": 12,
    "pane_refresh": 0.3,
    "formation_spacing": 3.5,       // spacing of formations (metres)
    "order_preview_clamp": 46.0,
    "autoshot_enabled": false,      // set true (or TW_AUTOSHOT=1) for periodic auto PNGs
    "language": "en"                // active language key in data/strings.json
  },

  "markers": {
    "enabled": true,          // master switch for order arrows + range rings
    "arrow_scale": 1.0,       // size multiplier for order arrows
    "show_range_rings": true, // draw a band at ranged units' weapon range
    "range_ring_alpha": 0.28  // transparency of range bands
  },

  "input": {
    "group_first_key": "1",
    "group_count": 9,
    "spawn_first_key": "1",
    "spawn_count": 7,
    "group_assign_modifier": "ctrl",
    "spawn_modifier": "shift",

    // Hotkeys: "keyname" or "modifier+keyname"
    // Supported names: space, tab, enter, escape, backspace, comma, period,
    // slash, minus, plus, equal, up/down/left/right, a-z, 0-9, f1-f12.
    "commands": {
      "pause": "space",
      "speed_down": "comma",
      "speed_up": "period",
      "select_all": "tab",
      "deselect": "escape",
      "halt": "h",
      "formation": "o",
      "screenshot": "f12",
      "toggle_help": "f8"
    },

    // Camera keys: each action takes a LIST of bindings (e.g. ["w", "up"]).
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

- **You do not need to edit `project.godot` to rebind the camera.**
  `Settings.apply_camera_bindings()` overrides camera actions in `InputMap` at
  startup.
- **Letters must be written as letters** (`"w"`, `"shift+w"`), never raw ASCII
  codes (`KEY_W` is 87 while ASCII `'w'` is 119).
- Keyboard and mouse gestures are independent and can be used simultaneously.

## `data/strings.json` — localization

User-facing text lives in a swappable string database keyed by language code:

```jsonc
{
  "en": {
    "help_text": "LMB: select ...",
    "status_halted": "Halt: %d unit(s) stopping in place",
    "battle_end_title": "BATTLE SUMMARY"
  }
}
```

- `scripts/loc.gd` loads `data/strings.json` and deep-merges
  `res://mods/strings.json` on top.
- Active language comes from `ui.language` in `data/settings.json`.
- Missing keys fall back to `"en"`, then to the raw key string.
- `%s` / `%d` placeholders are formatted via `Loc.t("key", [arg1, ...])`.

## Character Customization, Outfits, Presets & Animations

Every soldier and named general shares one unified, purely distance-based
appearance and animation pipeline (`LOD 0` 0–18 m, `LOD 1` 18–45 m, `LOD 2`
45–160 m battle-wide modular instancing, `LOD 3` 160 m+ silhouettes). Mods can
layer JSON overlays for `outfits.json`, `characters.json`, and `animations.json`
inside any mod pack (`res://mods/<pack>/` or `user://mods/<pack>/`), or
register entries programmatically via `ModAPI`:

```gdscript
func mod_init(api) -> void:
	api.register_outfit("armor_mod_imperial", {
		"slot": "torso",
		"display": "Imperial Dragon Armor",
		"lod0_mesh": "res://mods/my_pack/outfits/lod0/imperial.glb",
		"lod1_mesh": "res://mods/my_pack/outfits/lod1/imperial.glb",
		"lod2_mesh": "res://mods/my_pack/outfits/lod2/imperial.glb",
		"hidden_body_mask": ["UpperTorso", "LowerTorso", "UpperArms"],
		"attachment_bone": "",
		"armor_value": 55.0
	})
	api.register_character("lu_bu", {
		"preset_id": 201,
		"display_name": "Lu Bu",
		"unit_type": "cavalry",
		"gnm_weights": { "height": 0.98, "shoulder_width": 0.88, "muscle_mass": 0.95 },
		"outfit_slots": { "helmet": "helmet_cavalry_plumed", "torso": "armor_mod_imperial" }
	})
	api.register_hook("item_scavenged", func(ctx):
		print("Unit %d scavenged %s -> armor %.2f" % [
			ctx["unit_id"], ctx["new_outfit_id"], ctx["armor_rating"]
		])
	)
```

### `data/outfits.json` — modular equipment catalog

Supported slots (8 packed 1-byte IDs, up to 255 items per slot):
`hair`, `beard`, `helmet`, `torso`, `legs`, `cloak`, `main_weapon`, `offhand_shield`.

- **`hidden_body_mask`**: array of GNM body regions stripped from the baked
  LOD 0/1 body mesh to prevent poke-through (`Head`, `Neck`, `UpperTorso`,
  `LowerTorso`, `Pelvis`, `UpperArms`, `Forearms`, `Hands`, `Thighs`, `Calves`,
  `Feet`, `Back`).
- **`attachment_bone`**: leave `""` for skinned soft gear (robes, armor,
  greaves, cloaks); set to a 64-joint GNM bone name (e.g., `"head"`, `"hand_r"`,
  `"hand_l"`, `"spine_02"`) for rigid `BoneAttachment3D` mounts.
- **`armor_value`**: RPG armor points summed across equipped slots to derive
  live combat `armor_rating` when scavenging (`BattleManager.equip_scavenged_item()`).
- **Drop-in `.glb` meshes**: Modders can point `lod0_mesh` / `lod1_mesh` /
  `lod2_mesh` at any standard static `.glb` file. `OutfitRegistry` preserves
  embedded multi-material finishes on rigid weapons/shields/crowns, automatically
  skins unrigged soft torso cuirasses onto `spine_01..03` + `upperarm_l/r` for
  LOD 0/1, and merges/bone-offsets/packs `UV2` GPU bone weights automatically
  for single-draw-call LOD 2 instancing.

### `data/characters.json` & `user://custom_characters.json`

- Named historical characters (e.g., `guan_yu`, `cao_cao`, `zhuge_liang`) and
  player-created presets created via the **Character Creator** (`menu/character_creator.tscn`,
  accessible from both the Mod Launcher's **Unique Characters** panel and Battle Setup)
  or Copy-on-Write promotion from `UnitStatsPanel`.
- Supports both **parametric GNM morph presets** (`gnm_weights`, `skin_tint`,
  `outfit_slots`) and **bespoke sculpted overrides** (`custom_mesh_override`,
  `lod2_mesh_override`) skinned to the same 64-joint GNM humanoid skeleton.

### `data/units.json` `"appearance_profile"`

Optional per-archetype dictionary mapping each of the 8 slots to an array of
candidate `outfit_id` strings rolled deterministically from each soldier's
immutable `dna_seed`. Unit definitions without `"appearance_profile"` fall back
cleanly to built-in defaults.

### `data/animations.json` & GPU Bone-Matrix Texture

Maps every combat & locomotion state (`idle`, `walk`, `run`, `light_attack`,
`heavy_attack`, `ranged_shot`, `dodge`, `block`, `parry`, `staggered`,
`rout_flee`, `death`) to both a `Skeleton3D` `AnimationLibrary` clip (LOD 0/1)
and a `(start_frame, end_frame, fps)` slice in the shared `192×N RGBA16F` GPU
Bone-Matrix Texture baked by `scripts/character/bone_texture_baker.gd` (LOD 2).

## Testing your mod

From the project root (Windows):

```bat
:: full headless self-test suite (291 checks on default map)
set TW_SELFTEST=1
Godot_console.exe --headless --rendering-driver opengl3 --path .

:: test a custom map file
set TW_SELFTEST=1
set TW_MAP=res://data/maps/highland_pass.json
Godot_console.exe --headless --rendering-driver opengl3 --path .

:: standalone combat smoke test
Godot_console.exe --headless -s test_combat.gd

:: launch the game normally
Godot_console.exe --path .
```

In-game, press **F12** to save a screenshot to
`%APPDATA%\Godot\app_userdata\Godot_Total_War_Clone\screenshots`.

## Code layout (for deeper changes)

| File | Role |
| --- | --- |
| `menu/launcher.gd` | Game Launcher & Mod Manager entry screen (toggles, load order, JSON presets, external mods, Character Creator & Unique Characters list) |
| `menu/character_creator.gd` | Interactive 3D GNM Character Creator studio (parametric morphs, 8 outfit slots, Copy-on-Write saving) |
| `menu/main_menu.gd` | Pre-battle setup UI (map, commander, & army composition picker) |
| `scripts/character/` | Unified character appearance, DNA, registries, GNM loader, assembler, modifier stack, bone-texture baker, and `HeroRigPool` |
| `THIRD_PARTY_LICENSES.md` | Verbatim license attributions & modification notices (Google GNM v4.0 Apache 2.0, Quaternius CC0 1.0) |
| `scripts/mod_loader.gd` | `ModLoader` autoload: mod pack discovery, external folders/packs, JSON load order, live reload, event bus |
| `scripts/mod_api.gd` | `ModAPI` facade passed to scripted mods' `mod_init(api)` |
| `scripts/game_setup.gd` | `GameSetup` autoload: pre-battle choices & map discovery |
| `scripts/game_world.gd` | `GameWorld` autoload: map JSON, heightfield, terrain mesh & decorations |
| `scripts/unit_data.gd` | Unit archetype registry + multi-mod JSON overlay merging |
| `scripts/settings.gd` | Settings layer (`defaults → data/ → mods/`) + binding parser |
| `scripts/loc.gd` | Localization string loader (`data/strings.json` + mod overlays) |
| `scripts/unit.gd` | One unit: movement, AABB separation, combat hooks, morale, abilities, pluggable AI |
| `scripts/building.gd` | Static destructible building subclass of `Unit` |
| `scripts/battle_manager.gd` | Battle orchestrator: spawning, input, selection, orders, squads, loop |
| `scripts/sim_scheduler.gd` | Spatial-hash grid maintenance, stable `sim_index` map, parallel target scans |
| `scripts/formation_layout.gd` | Pure line/block/preset formation & preview geometry engine |
| `scripts/battle_hud.gd` | HUD, unit/squad panel, ability bar, mod buttons, battle summary overlay |
| `scripts/squad_manager.gd` | Full-screen drag-and-drop squad organiser overlay |
| `scripts/order_markers.gd` | Pooled 3D ground order arrows and ranged weapon-range bands |
| `scripts/sim_grid.gd` | Linked-cell spatial hash grid + parallel worker scan chunk |
| `battle_camera.gd` | Yaw-plane RTS camera (settings-driven, cursor-locked orbit) |
| `mods/example_pack/` | Example scripted mod pack (disabled by default) |
| `data/units.json` | Shipped unit stats, abilities, and footprints |
| `data/terrain.json` | Default battlefield map (*Green Fields*) |
| `data/maps/*.json` | Additional selectable battlefields |
| `data/settings.json` | Camera, sim, battle, UI, marker, and input settings |
| `data/strings.json` | Localized UI strings |
