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
- Space: pause/resume battle; comma/period: speed -/+ 0.25x (see Phase 6)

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

## Phase 6 (shipped): battle speed control, drag-box fix, MD-style parallel sim
- Battle speed controls: on-screen bar (pause toggle, 0.5x/1x/2x presets, fine
  slider 0.25x-4x) + hotkeys Space (pause), comma/period (speed -/+). Units
  scale their simulated delta by one authoritative `get_sim_scale()`.
- Drag-box selection visual fixed: was a 2-point Line2D (a diagonal line);
  now a closed, axis-aligned screen-space quad (Polygon2D fill + border) that
  renders identically at any camera angle; box select skips anything behind
  the camera plane.
- Performance (see PERFORMANCE.md): molecular-dynamics techniques applied —
  cutoff-radius queries, linked-cell spatial hash (`scripts/sim_grid.gd`),
  skin-style periodic rebuilds + staggered cached enemy lists, and
  WorkerThreadPool "parallel compute, serial apply" scans with deterministic
  index-ordered results. Measured ~11x faster targeting passes at 636 units;
  parallel path validated identical to the single-threaded grid path.
- New dev tools: `bench_sim.gd` (-s benchmark), TW_DRAGTEST=1 drag-box visual
  regression harness, [DIAG] mismatch prints in test_phase2.gd.
- Docs: README.md (project overview + controls + testing), PERFORMANCE.md
  (MD-inspired optimisation write-up + benchmarks).

## Phase 7 (shipped): input/QoL overhaul + settings layer, bug-fix pass

Bug-fix pass driven by the user's issue list. All six reported bugs are fixed
and covered by new headless regression tests (`test_phase2.gd`, phase-7
section); the suite is now **69 checks, all passing**.

### Bugs found & fixed

1. **Tab no longer selected all units (regression).** Root cause: Godot's GUI
   *focus pass* runs between `_input()` and `_unhandled_input()`. As soon as
   any `Control` took keyboard focus (e.g. after clicking the pause button),
   Tab was consumed for focus navigation and never reached our handler — with
   nothing focusable, Tab worked again (diagnosed with a throwaway probe that
   injected key events and printed selection size). Fix: key handling moved out
   of `_unhandled_input()` into `_input()` → `_handle_key()`, which runs before
   the focus pass, and every UI `Control` is now `FOCUS_NONE` (`_set_focus_free`,
   recursive over the CanvasLayer) so no control can steal keyboard focus.
2. **Space pause double-registered per press.** Root cause: the same as (1) —
   a focused Button activated on Space *and* our hotkey handler ran, so each
   press toggled pause twice (a net no-op). Removing the duplicate key block
   from `_unhandled_input()` and making buttons `FOCUS_NONE` yields exactly one
   toggle per press. Key auto-repeat is also ignored now (`event.echo`), so held
   keys no longer machine-gun the pause/speed hotkeys.
3. **Mouse wheel did nothing.** Root cause: the camera polled
   `Input.is_action_pressed("camera_zoom_in")` in `_process()`, but a wheel
   notch is a press+release *inside a single frame*, so the polled state was
   never observed. Fix: the camera now consumes wheel events directly in
   `_unhandled_input()` with a smoothed accumulator (`_wheel_target`), which is
   both reliable and feels fluid. Wheel defaults to **camera up/down**
   (`camera.wheel_mode: "vertical"`); set it to `"dolly_zoom"` for old zoom.
4. **No pan gesture.** Added middle-button drag panning (`camera.pan_button`,
   `camera.pan_enabled`), with the right button also usable as a pan button (in
   which case a right-drag no longer issues a move order). Camera height is
   clamped by `camera.min_height` / `max_height`.
5. **Right-pane selection semantics.** Plain click on a row now selects *only*
   that unit (Total War's default); Ctrl+click toggles a unit in/out of the
   current selection. Previously every row click behaved like Ctrl+click.
6. **Hard-coded values everywhere.** New `scripts/settings.gd` +
   `data/settings.json` (+ optional `mods/settings.json`) settings layer with
   `defaults → data/ → mods/` merge precedence, matching the existing unit /
   terrain modding pattern. Camera, sim timings, battle layout, speed limits,
   UI metrics, key bindings and camera bindings are all read from it; the
   previously hard-coded constants in `battle_manager.gd` are now settings-backed
   variables. Camera keys are registered into `InputMap` at runtime from
   `input.camera_bindings`, so **bindings can be changed without touching
   `project.godot`** (answering "can the AI adjust the Godot input mapping?").

### Also improved (from the issue list)

- Right column now groups units: units of the same group are sorted adjacent,
  wrapped in a bordered box with a `— Group N —` header, ungrouped units follow
  under an `— ungrouped —` divider. A unit belonging to several groups is listed
  once, under its lowest group (previously it could appear twice).
- Selected rows are unmistakable: filled background in the unit's own colour,
  2px bright border, white text and a `▶` prefix marker (replacing the old
  barely-visible darker text).
- Battle speed, grid rebuild / parallel-scan intervals, army layout, formation
  spacing, click-pick radius and pane metrics are all moddable.

### Still open (not started — see the plans file)

Order arrows for selected units; archer melee/ranged toggle + range indicator +
ammunition in the pane; army-colour vs unit-type shape/icon distinction; visible
arrow projectiles; RMB-drag to draw an extended friendly line; more units per
blob / larger default battles.

## Phase 7.1 (shipped): camera gesture fix, WASD fix, unit panel visibility

Three follow-up bugs from the user's first manual playtest, all fixed and covered
by new regression tests (`test_phase2.gd` now runs **96 checks, all passing**).

1. **WASD (and every letter key) stopped working.** `Settings.parse_binding()`
   mapped single characters to their raw ASCII code, but Godot's Key enum is not
   ASCII for letters: `'w'` is 119 while `KEY_W` is 87 (`'a'`=97 vs `KEY_A`=65).
   Phase 7 introduced `Settings.apply_camera_bindings()`, which *replaces* the
   project-level camera actions at runtime — so it overwrote the working
   `project.godot` bindings with unmatchable ones and killed WASD/Z-X/Q-E-R-F
   simultaneously. Letters are now converted to Key enum values (digits and
   punctuation already coincided, which is why those still worked). Regression
   tests assert both the mapping and that the resulting `InputMap` events carry
   the right key codes — a static assertion headless runs cannot otherwise make,
   because action-state polling needs a real window.
2. **The unit panel was invisible.** With `PRESET_TOP_RIGHT` anchors set, a
   Control's `position` is measured from the *right* edge, so setting
   `position.x = viewport_width - pane_width - margin` placed the panel a full
   screen-width to the right of the window. It now sets explicit anchor offsets
   (`offset_left/right/top/bottom`), gets a visible background stylebox, and
   re-pins itself on `Viewport.size_changed`.
3. **Middle-drag should orbit, not pan** (user correction). The drag gesture is
   now configurable per button: `camera.rotate_button` (default `"middle"`)
   orbits the view with yaw + pitch clamped between `camera.pitch_min_deg` and
   `camera.pitch_max_deg` so it can never flip upside down; `camera.pan_button`
   defaults to `"none"` and accepts modifier-prefixed names such as
   `"shift+middle"`. Both gestures accumulate independently of the polled key
   state, so keys, wheel and drag can be used together or interleaved — the
   specific thing that was asked for.

Also verified end-to-end through real viewport mouse events (previously only the
drag rectangle's geometry was covered): box select and single-click select both
select the unit under the cursor. The `TW_DRAGTEST` harness reports 0 selected
units at its four camera poses, which is expected (no units in those rectangles)
rather than a bug.

## Phase 8 (shipped): visible orders, limited ammunition, ranged-order toggle

Feature work requested after the Phase 7.1 fixes. Suite: **112 checks, all
passing**.

- **Order arrows + range bands** (`scripts/order_markers.gd`, new). Every
  selected unit gets a flat arrow on the ground pointing at its active order —
  cyan for a move destination, red for focused fire — and selected ranged units
  get a thin band marking their weapon range. Arrows are opaque with a dark
  backing arrow (alpha-blended outlines z-fought against the ground at this
  camera distance); bands are alpha-blended because they lie flat on terrain.
  Geometry is pooled and shared: one arrow mesh, one band mesh per distinct
  range, so large selections cost nothing per frame.
- **Ammunition.** Optional per-type `ammo` field in `data/units.json` (archers
  ship with 24). A unit that fires consumes one round; at zero it holds fire
  instead of swishing an empty bow at point-blank range, and the panel shows the
  remaining count in brackets. Melee types are unaffected (`ammo` omitted/-1 =
  unlimited).
- **Ranged orders: volley vs charge.** Right-clicking an enemy used to make
  archers charge into melee like infantry. `battle.ranged_order_mode`
  (default `"range"`) plus a toggle button at the top of the Units panel now
  decide whether a right-click attack order makes ranged units hold at weapon
  range and shoot, or close in. `Unit.command_attack(target, ranged)` carries
  the intent per unit, and a volley order halts movement once inside its own
  range.

Panel hardening found along the way: the panel is a `PanelContainer` (itself a
Container), so its content minimum size pushed it past the configured height and
off the bottom edge of the screen. It now has a fixed-size inner column — title,
toggle, then a `ScrollContainer` holding the rows — with `clip_contents` and an
explicit size in `_layout_pane()`. Long label strings were also shortening the
column's minimum width and shoving the panel past the right edge; the toggle is
now `Ranged orders: VOLLEY/CHARGE` and the details live in the README.

Also added a `TW_MARKER_SHOT=1` dev hook that selects a mixed group, issues move
then attack orders and screenshots both states, so the overlays can be checked
without playing by hand (used to produce the verification screenshots).

### Backlog note (user-confirmed semantics, Phase 8)

`VOLLEY` means **hold the ground and fire at anything that comes into weapon
range** — it deliberately does *not* reposition to keep its distance. That was
checked by hand and is intended behaviour. "Maintain range / kite backwards" is
a **separate future toggle**, not a bug in the current one: it would need its
own setting (e.g. `battle.kite_on_volley`) plus stand-off retargeting in
`Unit._process`, and should probably only apply to types with a speed advantage
over their threat class.

## Phase 9 (shipped): more units, snipe mode, selection-scoped toggles, squads

The "more units" update plus three bonus command features. Suite: **154
checks, all passing** (`TW_SELFTEST=1`; runs are deterministic again — the
ammo/snipe firing tests now pin their target explicitly instead of racing the
grid rebuild).

- **Two new unit types** in `data/units.json`: **Javelins** (ranged throwers,
  16 ammo, x1.5 vs pikes) and **Axemen** (heavy melee, x1.25 vs pikes). Spawn
  keys now cover 7 types (`input.spawn_count: 7`). Optional per-type
  `default_volley` / `default_snipe` fields override the battle-wide defaults
  for newly spawned units.
- **Snipe mode.** Per-unit `snipe_mode`: a sniping ranged unit holds its fire
  completely until it is given an explicit attack order (then it fires once).
  "Fire-at-will" is the inverse of the old Phase 8 toggle's meaning — the pane
  now has two selection-scoped toggles: `Ranged orders: VOLLEY/CHARGE` and
  `Snipe: AT WILL/SNIPE`.
- **Selection-scoped toggles.** One press flips only the current selection;
  with nothing selected it flips the battle-wide default used for new spawns
  (`battle.default_snipe`, `battle.ranged_order_mode`). Mixed selections are
  unified to the configured defaults (`battle.mixed_ranged_default` =
  "volley", `battle.mixed_snipe_default` = "snipe"). `Settings.getb()` added.
- **Squads.** A new command level between groups and single units: a unit
  belongs to at most one squad; selecting any member selects all members; the
  pane shows one summary row per squad (member count, HP%, volley/snipe state
  tags) that commands the squad as one unit. Right-clicking a unit row opens
  its membership menu (join / leave / "new squad from selection"); right-clicking
  a squad row opens the full member manager with a Disband item. Squads move
  and attack as single entities; dead members are pruned automatically.
- **Halt command (`H`).** Cancels every active order for the selection — move
  and attack alike — and deliberately leaves volley/snipe fire discipline
  untouched (`Unit.command_halt()`).
- **Line-formation orders (long right-drag).** Dragging the right button more
  than `ui.line_drag_min_px` (default 48) now forms the selection up ALONG the
  dragged line instead of converging on a point; when the line runs out of room
  the formation wraps onto parallel lines behind it. Squads are placed as rigid
  blocks and **remember the shape**: later plain move orders reproduce it, while
  attack orders make them forget it so units can reposition to fight
  (`squad_shapes`, forgotten in `_issue_orders_to`'s attack branch and on
  disband). The drag preview shows the exact layout the release will order.
- **Formation commands (`O`).** A popup menu (Default block / Line / Column /
  Square / Circle / Spread out) forms the current selection; squads remember the
  resulting shape like above. Stat-affecting formations are deferred until the
  bigger battle overhaul.
- **Latent parallel-sim bug fixed.** Worker snapshots contain living units
  only, but slots were indexed from `_all_units` (which still holds units whose
  death tween is pending), so any death mid-battle could read out of bounds.
  Slots now map back through reference arrays (`_par_src` / `_par_slot_of`).
- **Godot 4.8 port verified** earlier this session: 112-check suite x2, editor
  open/close, `bench_sim.gd` (grid 3x faster than brute force at 648 units,
  parallel path 0 mismatches). `config/features` bumped to 4.8.

## Phase 11 (shipped): localization, 3D terrain heightfield, destructible buildings, UX fixes

- **String database + language switch.** `scripts/loc.gd` (`Loc.t(key, args)`)
  loads `data/strings.json` and deep-merges `res://mods/strings.json` on top;
  the active table is chosen by the new `ui.language` setting (English → any
  other shipped language is a data change only). Missing keys fall back to the
  English table, then to the raw key; `%s`/`%d` args are formatted at the call
  site. Help overlay, pane titles, toggle labels, every status message and the
  squad-manager UI all read through `Loc.t` now.
- **3D terrain heightfield.** `data/terrain.json` gained a `"hills"` list
  (x/z/radius/height); `GameWorld.height_at(x, z)` sums smoothstep bumps and
  the ground mesh displaces every vertex by it. `"patches"` entries may now be
  explicit single blobs (`x`/`z`/`type`) so a map can be authored cell-by-cell
  instead of trusting random generation — the first step toward fully
  database-driven terrain. Units and buildings sample the heightfield every
  frame, so troops sit on slopes.
- **Destructible buildings.** New `"building"` unit type +
  `scripts/building.gd`: static team-2 props with a wider collision disc
  (`sep_radius` 2.4) that troops slide around, excluded from all auto-targeting
  (grid scans fall through past them), never counted for victory/defeat, and
  only engageable by explicit attack orders. Spawned from the `"buildings"`
  list in terrain.json; HP there overrides the type default (900).
- **Overlap-free starts.** `_resolve_overlaps()` iteratively pushes any pair
  closer than `MIN_START_SPACING` (2.6 m) apart after spawning (buildings stay
  put), snaps everyone onto the heightfield, and records
  `_spawn_layout_clean` for the test suite. `Shift+N` respawn probes candidate
  offsets so it can never drop a unit on top of another.
- **Anti-stacking separation.** Idle units (no move order, no attack target) are
  pushed apart directly at `battle.separation_push` m/s (default 2.5) via the
  separation grid, so parked blobs can no longer collapse into one spot.
- **Line-formation fixes.** Drag endpoints clamp to the map, entries sort by
  projection along the drawn line (units fill ALONG the drag, never forming a
  perpendicular line), capacity is measured along the full map chord so lines
  near the border work in every orientation, and wrapped rows use precomputed
  in-map lateral offsets. The green preview now draws exactly `_order_targets()`
  — the same function that issues the order — fixing the misaligned prediction
  for shape-remembering squads.
- **Middle-drag orbit warp.** While a rotate-drag is held, the OS cursor is
  warped back to viewport centre once it drifts past `camera.orbit_recenter_px`
  (with echo suppression so our own warp isn't double-counted), making orbit
  range effectively unlimited (`camera.orbit_warp_enabled`).
- **Squad manager (RMB on a squad row).** Full-screen overlay inset by the unit
  pane width so the right-hand column stays visible: one row per squad plus an
  ungrouped row, each with Disband / "+ Add unit" and draggable unit chips;
  drag a chip onto any row to reassign. "+ Add unit" opens a centred popup with
  a search box filtering every living unit not already in the squad — usable
  with hundreds of units. Group tags (`[G4]`) now show on squad rows in both the
  pane and the manager so it is visible which groups squads join.
- **Help overlay readability + F8.** The control-explanation panel got a dark
  background (StyleBoxFlat) and a `toggle_help` command (default F8) that works
  even after the battle ends; it is click-through (MOUSE_FILTER_IGNORE) so it
  never eats battlefield input. Any focused LineEdit (the squad search box)
  swallows hotkeys while typing.
- **Suite extended to 178 checks** covering all of the above (localization
  fallback/args, heightfield, building spawn/targeting rules, spawn overlap,
  separation push, line-order geometry incl. the map-edge case, preview==order
  consistency, F8 toggle, squad-manager rows + searchable add popup).

## Phase 12 (shipped, `bdedf2d`): extended combat, morale/routing, abilities, map database, pre-battle menu

- **Extended combat attributes** (`data/units.json`, `scripts/unit.gd`,
  `scripts/unit_data.gd`): per-type `atk_rate`, `armor`, `armor_piercing`,
  `dodge`, `parry`, `block`, `block_reduction`, `charge_bonus` (melee damage
  multiplier within `CHARGE_WINDOW` of moving), and `building_damage`.
- **Morale & routing**: wounds erode morale (`MORALE_HIT_FACTOR`); units rout
  at `<= 25` morale (fleeing away from threats and unable to attack) and slowly
  recover out of enemy contact (`> 25 m`) until rallying at `>= 55`. Morale
  also scales outgoing attack damage (`55%–100%`).
- **Active unit abilities**: per-type `abilities` array in `data/units.json`
  (*Salvo*, *Rally*, *Shield Wall*, *Brace Shields*, *Pike Wall*, *Thunder
  Charge*, *Quickdraw*, *Frenzy*) with simulation-clock cooldowns and timed
  buffs (`atk_mult`, `speed_mult`, `armor_add`) or instant `morale_restore` /
  `heal`. A dynamic ability bar appears in the unit panel for the current
  selection.
- **Database-driven maps & 3D terrain polish** (`scripts/game_world.gd`,
  `data/maps/`): `GameWorld.reload_map()` loads any map JSON with polyline
  `"roads"`, ASCII `"grid"` / `"grid_chars"` cell overrides, explicit patches,
  smoothstep `"hills"` with finite-difference slope normals (`_slope_normal`),
  and single-draw-call `MultiMeshInstance3D` trees (forests) and rocks (rough
  ground). Ships *Highland Pass*, *River Valley*, and *Village War*.
- **Pre-battle setup menu** (`menu/main_menu.tscn`, `menu/main_menu.gd`,
  `scripts/game_setup.gd`): new entry scene allowing map selection and per-team
  unit composition via `GameSetup` autoload. Headless/automated runs skip it
  with `TW_SELFTEST=1` or `TW_AUTOSTART=1` (and optional `TW_MAP=...`).

## Phase 13 (shipped, `e74f7c2`): body footprints, formation stretch/wrap, squad DnD, battle summary

- `data/units.json` gained `body_size: [w,h,d]` per type. `scripts/unit.gd`
  applies it to the 3D blob scale and derives `sep_ext` (half-extents + 0.2 m
  `SEP_MARGIN`); separation is AABB box-overlap resolution (`separation_push_from`,
  always on, buildings included). `sep_radius` is now "largest footprint
  half-extent" and `sep_query_radius()` scales the spatial-grid query per unit;
  `_resolve_overlaps()` spaces starts by real footprints.
- Line placement: each squad block stretches along the drag direction to fill its
  allocated share (`_stretched_block_offsets`); cramped drags wrap into parallel
  rows sized from the dragged segment length (map chord only as a cap).
- Squad manager DnD: chips flip to `MOUSE_FILTER_IGNORE` while dragging (the
  actual "silent drop failure" fix), drops complete on button **release** in both
  `_gui_input` and the `_input` fallback, target rows highlight under the cursor.
- Battle end shows a summary panel: duration, per-side survivors/losses, and a
  Return-to-battle-menu button (`_show_battle_summary`, strings in `data/strings.json`).
- New hooks: `TW_END_SHOT=1` ends the battle shortly after start so the summary
  overlay can be screenshotted. Suite is now **215 checks** (213 on alt maps,
  which skip the two default-map terrain checks).

## Phase 14 (shipped): code-review fixes, orbit cursor lock, formations, pathfinding, soft-goal & squad targeting

All 7 user-reported issues and every bug/cleanup item from the Phase 13 code
review have been implemented and verified across all 4 maps (**243 checks** on
default map, **241** on each alternate map, plus `test_combat.gd` and
`bench_sim.gd`).

### User-reported issues resolved

1. **Middle-drag camera orbit cursor lock (`battle_camera.gd`)**: replaced
   coordinate-mismatched manual cursor warping with `Input.MOUSE_MODE_CAPTURED`
   while middle-drag orbit is held, saving/restoring the viewport cursor on
   release, window focus loss, or scene exit — unbounded rotation with no
   warp-back reversal.
2. **Squad Manager `+ New squad` (`scripts/squad_manager.gd`, `scripts/battle_manager.gd`)**:
   added a `+ New squad` button in the Squad Manager header; empty draft player
   squads stay alive while the overlay is open so chips can be dragged/added
   in, and still-empty drafts are pruned automatically on close. Also fixed
   `Unassigned`'s `+ Add unit` picker to exclude already-unassigned units.
3. **Squad movement preview & overlapping squads (`scripts/battle_manager.gd`)**:
   stopped `_place_line_entry()` from mutating `squad_shapes` during previews;
   grouped non-contiguous squad members in `_order_entries()`; advanced cramped
   wrapped rows by full squad block depth; arranged multiple shape-remembering
   squads on non-overlapping anchors in `_order_targets()`; and skipped preview
   boxes behind the camera plane.
4. **Single-rank line formation for 3+ unit squads (`scripts/battle_manager.gd`)**:
   `_stretched_block_offsets()` and `_line_place_entries()` now compute columns
   from `span_along / formation_spacing`, placing all members of a 3+ unit
   squad into ONE single rank whenever the dragged line has room.
5. **Head-on pathfinding slip heuristic (`scripts/unit.gd`)**: added right-hand
   lateral steering (`Vector3(-desired.z, 0, desired.x)`) whenever separation
   pushes oppose desired travel direction, so opposing units slip past each
   other and around static buildings without deadlocking.
6. **Cross-army collisions & `sim_index` stability (`scripts/battle_manager.gd`, `scripts/unit.gd`)**:
   fixed the `_all_units.filter()` index-drift bug by resolving all spatial-grid
   and parallel-scan IDs through stable `_units_by_id` (`unit_by_sim_index()`),
   ensuring collisions and targeting work reliably across all armies even after
   casualties. Melee attack orders now halt at physical contact stand-off.
7. **Soft-goal attack orders & squad-level targeting (`scripts/unit.gd`, `scripts/battle_manager.gd`)**:
   - Designated targets act as a soft goal: units en route engage immediate
     threats in close/melee range first without clearing `attack_target` /
     `attack_target_squad`, then resume pursuit once the threat is dealt with.
   - Enemy columns now spawn in team-1 squads (filtered out of the player UI);
     targeting any squad member records `attack_target_squad` and automatically
     switches to the nearest surviving squad member on death until the entire
     squad is destroyed.

### Additional code-review fixes & cleanup

- Boolean settings (`camera.rotate_enabled`, `camera.pan_enabled`,
  `camera.orbit_lock_cursor` / `orbit_warp_enabled`, `markers.enabled`,
  `markers.show_range_rings`) now use `Settings.getb()`.
- Ranged attacks now pass through `Unit.resolve_hit(raw, type_id, false)` so
  armor, `armor_piercing`, and `dodge` apply; `dodge` uses an independent RNG
  roll from `parry`/`block`.
- Parallel target scans exclude buildings (`is_building`) in both dispatch and
  apply.
- Separated transient `_toast_label` feedback from `_status_label`; fixed
  `_apply_formation("line" / "column")` axes and map-border centering; fixed
  `_face_towards()` direction vector; fixed `_spawn_friendly_at_camera()` XZ
  overlap probe; gated autoscreenshots behind `TW_AUTOSHOT` /
  `ui.autoshot_enabled`; fixed `dolly_zoom` speed scaling, `range_ring_alpha`,
  `ui.pane_refresh` timer reset, inverted random patch exclusion in
  `game_world.gd`, slope Y snapping on separation push, and cached per-frame
  separation queries.
- Localized `menu/main_menu.gd` and remaining UI strings; differentiated
  `data/maps/river_valley.json`; removed dead `_on_squad_menu_item()` and
  temporary `tw_smdiag.gd`; added `Contributions.md` and free GitHub Actions CI
  (`.github/workflows/ci.yml`).

## Phase 14.1 (shipped): modular refactor, full UI localization, CI hardening

- Split `scripts/battle_manager.gd` (3,028 → ~815 lines) into three dedicated
  modules: `scripts/sim_scheduler.gd`, `scripts/formation_layout.gd`, and
  `scripts/battle_hud.gd`, keeping all existing hooks and test entry points
  compatible.
- Localized all remaining panel headers, tooltips, and human-readable ability
  effect summaries in `data/strings.json`.
- Synced `data/settings.json` and `scripts/settings.gd` (`orbit_lock_cursor`,
  `autoshot_enabled`, full camera/marker defaults), normalized legacy CRLF
  files to LF, fixed fresh-checkout `preload`s in `game_setup.gd` /
  `main_menu.gd`, and verified green GitHub Actions CI across all 4 maps.

## Phase 15 (shipped): Luanti-inspired modding engine foundation

- **`ModLoader` autoload (`scripts/mod_loader.gd`) & `ModAPI` (`scripts/mod_api.gd`)**:
  - Multi-mod pack discovery under `res://mods/<pack>/` and `user://mods/<pack>/`
    plus automatic `.pck`/`.zip` mounting and backward-compatible flat overlays.
  - Topological dependency sorting (`depends`, `load_order`, `id`) with graceful
    skipping on missing/cyclic dependencies.
  - Layered multi-mod merging across `units.json`, `settings.json`,
    `strings.json`, `terrain.json`, and mod-shipped `maps/*.json`.
  - Scripted mod entry point (`"entry_script": "init.gd"` → `mod_init(api)`)
    exposing `register_unit`, `register_terrain_type`, `register_map`,
    `register_ability_effect`, `register_ai`, `register_victory_rule`,
    `register_hud_button`, `set_hostile`, and a priority-ordered event bus
    (`battle_init`, `unit_spawn`, `before_damage` with cancel/scale,
    `after_damage`, `unit_killed`, `ability_used`, `battle_tick`, `battle_end`).
- **Data-driven 3D models & pluggable AI (`scripts/unit.gd`)**: units may
  specify `"scene": "res://..."` for custom 3D `PackedScene` visuals (falling
  back to procedural boxes) and `"ai": "<ai_id>"` for custom AI controllers.
- **Example scripted mod pack (`mods/example_pack/`)**: disabled by default;
  demonstrates a custom Paladin unit, AoE heal ability effect, Vanguard AI,
  kill-counter hooks, HUD button, and custom arena map.
- Self-test suite expanded to **258 checks** (256 on alternate maps).

## Phase 15.1 (shipped): squad line-preview deduplication & smooth continuous formation transition

- **Fixed phantom unit counts in squad line preview** (`scripts/battle_manager.gd`,
  `scripts/formation_layout.gd`, `scripts/battle_hud.gd`): `_box_select()`
  previously appended every squad member inside the selection box even after
  `_select_squad_members()` had already added them (yielding `2k - 1` entries
  for a `k`-unit squad when box-selected during melee); now deduplicated in
  `_box_select()`, `_select_group()`, and `FormationLayout.order_entries()`.
  Also refreshes preview immediately if a selected unit dies mid-drag, removes
  old preview `Line2D`s immediately before freeing, initializes `_last_mouse_pos`
  on RMB press, and elevates preview boxes onto the 3D terrain heightfield.
- **Smooth continuous squad formation transitions** (`scripts/formation_layout.gd`):
  replaced the hard cliff jump between `sqrt(k) × sqrt(k)` cramped blobs and
  `k × 1` single lines with a continuous progression:
  `compact blob → drawn-out multi-rank blob (columns stepping up one unit at a
  time) → dense single-layer line → sparse single-layer line`.
- Self-test suite expanded to **265 checks** (263 on alternate maps).

## Phase 16 (shipped): Game Launcher, Mod Manager & External Mod Sources

- **Launcher entry screen (`menu/launcher.tscn`, `menu/launcher.gd`)**:
  set as `project.godot`'s `run/main_scene` (bypassed automatically under
  `TW_SELFTEST`, `TW_AUTOSTART`, and `TW_MENU_SHOT` so CI and dev hooks stay
  unchanged). Includes **Start Game** (single-constant `START_SCENE_PATH`
  currently pointing to `menu/main_menu.tscn`, ready to redirect to a future
  campaign/hub scene) and **Quick Battle** (`main.tscn`), plus a
  `← Launcher / Mods` back button in `menu/main_menu.gd`.
- **Mod management & load-order JSON persistence (`scripts/mod_loader.gd`)**:
  - Discovers enabled and disabled mod packs, annotates missing dependencies,
    allows toggling mods ON/OFF and moving them up/down (`▲` / `▼`), and live-
    reloads `Settings`, `Loc`, `UnitData`, mod `entry_script`s, and `GameWorld`
    without restarting Godot (`reload_overlays()` methods added so they never
    shadow `Script.reload()`).
  - Auto-persists to `user://mod_load_order.json` (skipped during `TW_SELFTEST`
    for deterministic CI) and supports exporting/importing named load-order
    JSON presets anywhere on disk via `FileDialog`.
- **External mod sources (outside `data/`)**:
  - Supports adding external OS directories (either a single mod folder with
    `mod.json` or a parent folder containing multiple mod subfolders) and
    external `.pck`/`.zip` resource packs, plus compiling/running external
    `entry_script` GDScript files directly from disk.
- Self-test suite expanded to **277 checks** (275 on alternate maps).

## Phase 16.1 (shipped): stationary-unit de-collision & proactive avoidance

- **Proactive forward obstacle avoidance & stationary yield** (`scripts/unit.gd`,
  `scripts/sim_scheduler.gd`, `scripts/battle_manager.gd`):
  - Reuses the single per-frame spatial-grid neighbor query (`grid_nearby_units`)
    to detect stationary units, buildings, and oncoming units ahead along a
    mover's heading before hard overlap stalls it.
  - Head-on oncoming units and dead-center blockers obey the symmetric
    right-hand slip rule (`+right`), while off-center approaches to stationary
    units slip around the shorter/clearer side (`-sign(lat)`) instead of
    crossing the blocker's face or corner; contact fallback threshold lowered
    (`0.05 → 0.005`).
  - Cleared `has_move_order` on horizontal (XZ) arrival (`<= 0.4 m`) so arrived
    units stop acting as rigid walls (and units on hills with `target_pos.y == 0`
    actually complete their orders), fixed the framerate-dependent separation
    push deadzone (`sep_imp.length_squared() > 0.0001`), and added a gentle
    lateral courtesy yield for bumped idle units.
- Self-test suite expanded to **282 checks** (280 on alternate maps).

## Phase 16.2 (shipped): launcher deferred reload, resilient JSON presets, toggleable kill tracker

- **Deferred reload in Launcher** (`menu/launcher.gd`, `scripts/mod_loader.gd`):
  toggling mods, reordering, adding/removing external sources, and loading JSON
  presets now update manifests & dependencies in memory (`refresh_discovery()` /
  `recompute_dependencies()`) and show a `"changes apply on Start Game"` badge,
  executing the full data/script/`GameWorld` reload once when clicking
  **Start Game** or **Quick Battle**.
- **Resilient mod-list JSON loading** (`scripts/mod_loader.gd`): presets
  containing missing disabled/enabled mod IDs or nonexistent external folders
  skip missing entries cleanly, load all found local mods in their configured
  order and enabled state, and report the skipped count in the launcher status
  bar. `TW_SELFTEST` never overwrites `user://mod_load_order.json`.
- **Toggleable kill tracker** (`mods/example_pack/init.gd`): clicking the
  **Kills** HUD button now toggles a live `ExampleKillTracker` overlay panel on
  and off (auto-updating on `unit_killed`).
- Self-test suite expanded to **287 checks** (285 on alternate maps).

## Phase 16.3 (shipped): dedicated edge mod HUD docks & non-rotating buildings

- **Dedicated screen-edge mod button docks** (`scripts/battle_hud.gd`,
  `mods/example_pack/init.gd`):
  - Added four edge button-holders (`"bottom"`, `"top"`, `"left"`, `"right"`)
    accessible via `ModAPI.register_hud_button({"dock": ...})` and
    `BattleHud.get_mod_dock(edge)`.
  - Fixed startup ordering so `mod_bar` (`"bottom"` dock) lays out directly
    beside the `Controls (F8)` help button on frame 1 (fixing the `Kills`
    button appearing at `(0, 0)` until the speed bar refreshed), and anchored
    `example_pack`'s live kill tracker cleanly to the bottom dock.
- **Non-rotating buildings** (`scripts/unit.gd`): guarded both `_process()` and
  `_face_towards()` with `is_building` so buildings stay fixed in orientation
  instead of spinning toward nearby targets.
- Self-test suite expanded to **291 checks** (289 on alternate maps).

## Phase 17 (shipped): routed unit detachment, Unit Stats Inspector, Squad Manager multi-select & right-pane box select

- **Melee stand-off collision relief (`scripts/unit.gd`)**: added directional
  AABB contact calculation (`_melee_stand_off()`) so melee attackers halt right
  outside the separation boundary instead of overlapping `sep_ext` and
  vibrating in combat (interim relief ahead of Phase 19's RVO2 overhaul).
- **Routed unit detachment & unselectability (`scripts/unit.gd`,
  `scripts/battle_manager.gd`, `scripts/order_markers.gd`, `scripts/battle_hud.gd`)**:
  breaking morale immediately detaches a unit from its squad and all hot-key
  groups, cancels active orders, deselects it, hides its order arrows, blocks
  all selection/squad assignment while routed, and tags its row `[ROUTED]` in
  the right-hand pane.
- **Unified right-click context menu & Unit Stats Inspector
  (`scripts/unit_stats_panel.gd`, `scripts/battle_manager.gd`)**: right-clicking
  either a squad row OR a non-squad unit row now offers **Open Squad Manager…**
  and **Unit Stats…** (keeping quick join/leave/new-squad shortcuts on unit
  rows). The Unit Stats Inspector displays live HP/Morale bars, full combat
  attributes, matchup bonuses, abilities/buffs, and—when the unit belongs to a
  squad—a clickable squad-member roster row to switch between individual
  squadmates directly.
- **Squad Manager multi-select & batch drag (`scripts/squad_manager.gd`)**:
  added `Ctrl+click` chip toggling, click-and-drag box selection (with `Ctrl`
  add/toggle support), and batch drag-and-drop so dragging any selected chip
  moves the entire multi-selection into the target squad/Unassigned row. Also
  fixed a pre-existing `_drop_unit` / `_on_add_pick` bug that could leave a
  moved unit duplicated in its old squad.
- **Battle right-pane box-select with Ctrl (`scripts/battle_hud.gd`,
  `scripts/battle_manager.gd`)**: click-and-drag inside the right-hand unit
  pane draws a selection rectangle over visible unit/squad rows with `Ctrl`
  add/toggle support.
- Self-test suite expanded to **315 checks** (313 on alternate maps), all
  passing with zero errors.

## Phase 18 (shipped): deployment phase, map-size army caps & battle-ending rules

- **Map-size scaling & dynamic total army cap (`scripts/game_setup.gd`,
  `scripts/game_world.gd`, `menu/main_menu.gd`)**: removed the hardcoded 24/type
  `SpinBox` cap; added 5 map-size tiers (*Small 0.75×* up to *Epic 4×*, scaling
  `map_half`, `spawn_x`, roads, hills, patches, and buildings) and enforced a
  map-size-scaled total army cap per team (60 → 5,000 units) with multi-rank
  spawning in `BattleManager._spawn_armies()`.
- **Pre-battle deployment phase (`scripts/battle_manager.gd`,
  `scripts/battle_hud.gd`)**: battles start in `BattlePhase.DEPLOYMENT` with a
  translucent friendly deployment zone overlay, frozen sim/AI, instant clamped
  repositioning & formations/Squad Manager, and a prominent **Start Battle**
  button (bypassed under automated `TW_SELFTEST`/`TW_AUTOSTART` hooks).
- **Battle-ending adjustments & retreating (`scripts/battle_manager.gd`,
  `scripts/battle_hud.gd`, `scripts/unit.gd`)**:
  - **Retreat (`K` / HUD button)** and routed units can flee off the map edge
    and are tracked in `escaped_survivors[team]` (counted as survivors in the
    end summary).
  - **Concede** HUD button with confirmation dialog ends the battle early in
    defeat while preserving living + retreated survivors.
  - **Claim Victory vs. buildings**: defeating all enemy fighters while
    buildings remain enters `VICTORY_PENDING` with a non-blocking **Claim
    Victory** button; forced victory triggers only once all enemy fighters AND
    all buildings are destroyed.
  - **Time-of-Day / Nightfall timer**: configurable duration presets in the
    setup menu & `data/settings.json` (10 / 12 / 15 / 20 min / Unlimited), HUD
    afternoon-to-dusk clock, `DirectionalLight3D` sunset progression, and
    nightfall battle conclusion.

## Phase 19 (shipped): Verlet neighbor lists, RVO2 collision avoidance & traffic road graph

- **GROMACS-style Verlet neighbor lists (`scripts/verlet_neighbors.gd`)**:
  uniform spatial grid + compact CSR neighbor lists within `r_cutoff + r_skin`
  that rebuild only on membership change or when max displacement exceeds
  `0.5 × r_skin`, skipping redundant rebuilds during lulls.
- **2D RVO2 / ORCA collision avoidance (`scripts/rvo2_solver.gd`)**:
  velocity-space half-plane linear program over Verlet neighbors (reciprocal
  avoidance for moving peers, full mover responsibility + symmetry breaking
  around static buildings/parked units, plus live-position teleport guard and
  duel-ring soft obstacle hooks).
- **Traffic-aware coarse road graph (`scripts/road_nav_graph.gd`)**: builds
  coarse terrain + road polyline/bridge nodes from `GameWorld`, updates live
  node congestion periodically, and runs macro A\* routing around traffic jams
  to feed local waypoints into RVO2.

## Phase 20 (shipped): Brawlhalla-style action frames, 16 MBTI personalities, stronger morale & duels

- **Single-action frame combat (`scripts/combat_actions.gd`, `scripts/unit.gd`)**:
  units commit to one action at a time (`LIGHT_ATTACK`, `HEAVY_ATTACK`,
  `RANGED_SHOT`, `DODGE`, `BLOCK`, `PARRY`, `STAGGERED`) with explicit
  `startup`/`active`/`recovery` durations scaled by `atk_rate` (Dexterity).
  Dodging exits recovery faster than heavy/light attacks (opening punish
  windows); active `PARRY` negates melee hits and inflicts `STAGGERED` hitstun;
  recovering/staggered units cannot passively dodge/parry.
- **16 Personalities (`data/personalities.json`, `scripts/personalities.gd`)**:
  16 MBTI-keyed profiles driving action probabilities, duel decisions, tactical
  retreat thresholds, and morale resilience, with a `battle.personality_labels`
  toggle (`"mbti"` default vs `"tactical"` archetype names), displayed live in
  `UnitStatsPanel`.
- **Stronger morale (`scripts/morale_system.gd`)**: non-linear army casualty
  shock calibrated to break average/low-morale armies at 10–20% casualties,
  plus local ally death/rout contagion, outnumbered pressure, and duel morale
  swings.
- **Individual duels (`scripts/duel_manager.gd`)**: personality-driven
  challenge/accept/refuse, golden duel ring + RVO2 non-interference exclusion
  zone (with `can_interfere_in_duel()` hook reserved for future unit
  relationships), death / morale-break / tactical-retreat endings, and strong
  AoE + army morale impact.

## Phase 21 (shipped): 5,000+ unit SoA kernel, GPU compute shaders & MultiMesh rendering

- **GLSL Compute Shader + Unified SoA Kernel (`shaders/sim_combat.glsl`,
  `scripts/sim_kernel.gd`)**: std430 2-pass race-free GLSL 450 compute shader
  running action-frame combat, 16-personality selection, dodge/parry/block,
  armor/AP, and morale erosion via Godot `RenderingDevice`, with an automatic
  CPU SoA fallback for headless CI. Measured **0.37 ms/step for 5,000 units**
  on AMD Radeon 780M (`d3d12`) vs **3.48 ms/step** on CPU SoA (`bench_sim.gd`).
- **Instanced unit rendering (`scripts/unit_renderer.gd`)**: batches each unit
  archetype into a single `MultiMeshInstance3D` draw call (plus instanced
  selection rings) and caps floating `Label3D` visibility to `MAX_LOD_LABELS`
  for large battles.
- Self-test suite expanded to **359 checks** on the default map (**357** on
  each alternate map), all passing with zero errors.

## Phase 22 (shipped): Unified Distance-Based Character Customization (GNM v4), Scavenging & Animation System

- **Cold sidecar appearance & Copy-on-Write presets (`scripts/character/`,
  `data/outfits.json`, `data/characters.json`, `data/animations.json`)**:
  decoupled `preset_id`, immutable `dna_seed`, 64-bit packed `outfit_slots` (8
  equipment slots), and packed skin/hair/faction/wear colors from hot movement
  and combat loops. Ships historical presets (Guan Yu, Cao Cao, Zhuge Liang),
  live battlefield scavenging (`equip_scavenged_item()`), and `ModLoader` /
  `ModAPI` support for modded outfits, characters, and animations.
- **Purely distance-based 4-tier renderer (`scripts/unit_renderer.gd`,
  `scripts/character/hero_rig_pool.gd`, `character_assembler.gd`,
  `bone_texture_baker.gd`, `shaders/unit_instanced.gdshader`,
  `shaders/skin_character.gdshader`)**:
  - **LOD 0 (0–18 m ±2 m)** & **LOD 1 (18–45 m ±3 m)**: O(k) spatial promotion
    via `SimGrid` / `MegaArmySim.query_nearby_slots()`, hysteresis, LRU bake
    cache, per-frame bake budgeting, bitmask body-triangle culling, and Godot
    4.8 `SkeletonModifier3D` stack (`TwoBoneIK3D` → `LookAtModifier3D` →
    `BoneTwistDisperser3D` → `SpringBoneSimulator3D`).
  - **LOD 2 (45–160 m ±8 m)**: Battle-wide modular `MultiMeshInstance3D`
    buckets grouped globally by `outfit_id` (zero draw-call fragmentation from
    scavenging) driven by a shared `192×230 RGBA16F` GPU Bone-Matrix Texture.
  - **LOD 3 (160 m+)**: Shadow-free weapon-class silhouettes with coarse
    frustum culling.
- **Official Google GNM v4.0 & Quaternius CC0 assets (`assets/gnm/`,
  `assets/animations/`, `assets/outfits/quaternius/`, `THIRD_PARTY_LICENSES.md`)**:
  game-ready decimated GNM v4 LOD 0/1/2 `.glb` meshes (13.7k / 3.7k / 1.1k tris,
  6 UDIM surfaces & 16 GPU shape keys on LOD 0), 21 retargeted Quaternius UAL 1
  & 2 animations shared across LOD 0/1/2, and 22 Quaternius Medieval Weapons &
  Ultimate RPG gear meshes with automatic LOD 0/1 soft-skinning and LOD 2 `UV2`
  GPU bone packing.
- **Character Creator & Launcher Unique Characters (`menu/character_creator.tscn`,
  `menu/launcher.gd`, `menu/main_menu.gd`, `scripts/unit_stats_panel.gd`)**:
  live 3D GNM turntable creator launched from both the Mod Launcher and Battle
  Setup, live **Unique Characters** list in the Launcher, optional 3D LOD 0
  portraits in `UnitStatsPanel`, and Character & LOD knobs in Settings.
- Verified with `test_character_m1.gd` (26/26), `test_character_m3.gd` (19/19),
  `test_character_m4.gd` (14/14), `test_combat.gd`, `bench_sim.gd`, and 4-map
  `TW_SELFTEST=1`.

## Phase 24–25 (shipped): Expanded 35-Morph Tabs, Ctrl Precision Camera, 10k Mega-Sim Optimization, Zero-Flicker LOD & Duel Tracker Mod

- **35-Morph Categorized Character Creator (`menu/character_creator.gd`,
  `scripts/character/character_dna.gd`, `gnm_asset_loader.gd`,
  `character_assembler.gd`, `assets/gnm/gnm_body_lod0.glb`)**:
  re-exported GNM LOD 0 with 28 GPU shape keys (6 body PCA + 18 semantic
  facial sculpt morphs + 4 expressions) and organized all 35 body/face morphs
  into dedicated tabs (`General`, `Face`, `Torso`, `Arms`, `Legs`, `Outfits`,
  `Overrides`) with gender selection, A-Pose/T-Pose reference poses, deep zoom,
  and joint-safe under-armor body-triangle culling (`data/outfits.json`).
- **Precision Camera Slow-Mode (`battle_camera.gd`, `data/settings.json`,
  `scripts/settings_panel.gd`)**: holding `Ctrl` scales WASD/ZX movement
  (disabling altitude boost), Q/E/R/F rotation, scroll zoom, and drag orbit by
  `camera.ctrl_speed_mult` (`0.22×`), with `camera.min_height` lowered to `1.0 m`
  for cinematic duel close-ups.
- **5,000 vs 5,000 (10,000-Unit) Mega-Sim Optimization & Zero-Flicker LOD
  (`shaders/sim_mega.glsl`, `scripts/mega_army_sim.gd`,
  `shaders/unit_instanced.gdshader`, `scripts/unit_renderer.gd`,
  `scripts/character/hero_rig_pool.gd`, `assets/outfits/quaternius/lod2/`)**:
  2-band GPU `NearbyBuf` inside `StatsBuffer` (eliminating per-cell readback
  stalls: `284 ms → 0.02 ms`), GPU LOD 2↔LOD 3 distance switching & padded
  frustum culling, decimated LOD 2 body (`460 tris`) & Quaternius gear
  (`94–150 tris`), body-only LOD 2 shadows, adaptive 1-bone skinning, 30 Hz
  compute pacing, monotonic 2-pass zero-flicker `HeroRigPool` allocator, and
  same-frame `VIS_PROMOTED` bit patching (**155 FPS overview**, **97–104 FPS
  close-up** on AMD Radeon 780M, `0` rapid flickers, `0` desyncs).
- **Large-Scale Mega-Sim Duels & `duel_tracker` Mod (`scripts/duel_manager.gd`,
  `scripts/battle_manager.gd`, `mods/duel_tracker/`)**:
  enabled real 1v1 duels in 600–100,000 unit Mega-Sim battles (`tick_mega()`
  with golden rings, lethal duel scavenging, LOD 0 duelist promotion priority,
  and unified `duel_started` / `duel_ended` ModAPI hooks) and shipped the
  built-in **Duel Notifier & Camera Jump** mod pack (`mods/duel_tracker/`,
  pop-up notifications, active-duels panel, `U` hotkey camera jump, optional
  smooth tracking, and per-mod Settings tab).

## Phase 26 (shipped): Pure-Godot Full GNM v4 (352-Morph + LBS) Backend & MakeHuman CC0 Textures/Outfits

- **Pure-Godot Full GNM v4 Backend (`scripts/character/gnm_full_backend.gd`,
  `assets/gnm/gnm_full_basis.bin`)**:
  exported a compact 2.54 MB zlib-compressed sparse int16 basis pack of all 352
  official Google GNM v4 identity modes (`skel_*`, `body_000..099`,
  `face_000..099`, `hand_000..007`, `eyes_000..002`, `teeth_000..079`) plus the
  full 64-joint `joint_identity_basis`. Evaluates morphed vertices, exact
  64-joint rest poses, bitmask under-armor culling, and Linear Blend Skinning
  (`evaluate_lbs_pose` + morphed `Skeleton3D` skinning) directly in Godot with
  zero Python at runtime.
- **Backend Toggle & Searchable `GNM 352` UI (`data/settings.json`,
  `scripts/settings_panel.gd`, `menu/character_creator.gd`)**:
  added `character.morph_backend` (`fast_curated` / `full_gnm_godot`) in
  Settings and a top-bar selector + categorized, searchable **`GNM 352`** tab
  in the Character Creator with active-only filtering and category/full resets.
- **MakeHuman Community CC0 Textures & Outfits (`assets/textures/`,
  `assets/outfits/makehuman/`, `scripts/character/character_assembler.gd`,
  `scripts/character/outfit_registry.gd`, `data/outfits.json`)**:
  remapped CC0 MakeHuman skin (`bobby_03_young_female_hairless`) and eye
  (`mindfront_brown_eye_02`) textures onto Google GNM v4's 6-UDIM surfaces
  (per-surface skin/eye/teeth/tongue shading), and integrated 8 fitted,
  textured, GNM-skinned/attached CC0 MakeHuman clothing, helmet, and hair
  models with automatic glTF `Skin` bind-index remapping and embedded PBR
  material preservation.
- **GNM 352 Auto-Annotations, L↔R Symmetry, Soft-Cloth Deformation & Diaochan (`data/characters.json`, `assets/outfits/diaochan/`)**:
  embedded anatomical descriptions for all 352 modes into `gnm_full_basis.bin`,
  added `L↔R Symmetry` mirroring, implemented cached 3-nearest-vertex soft
  clothing surface deformation + cranium headgear scaling in `GNMFullBackend`,
  and added **Diaochan (`preset_id: 104`)** with 4 original Han-style outfits.

## Phase 27 (shipped): Game MCP Server, Opt-In Godot Bridge & Agent-vs-Agent Arena

- **Opt-In Godot TCP Bridge (`scripts/mcp_bridge.gd`, `project.godot`)**:
  dormant unless `TW_MCP_PORT` / `--mcp-port` is set (strictly `127.0.0.1`),
  supporting team-scoped Blue/Red tactical orders, async WEGO `step_simulation`,
  real-time speed/pause control, compact ASCII tactical map, live event feed,
  Character Creator sculpting, and config-gated QA telemetry (`TW_MCP_ENABLE_QA=1`).
- **Pure-Python Stdlib MCP Server & Arena (`tools/tw_mcp_server.py`,
  `tools/tw_mcp_client.py`, `tools/agent_arena.py`, `MCP.md`)**:
  zero-dependency MCP stdio server with `--team 0|1` isolation and `--enable-qa`
  config toggle, plus a Blue-vs-Red WEGO/real-time match runner supporting
  built-in tactical policies and external agent subprocesses (`tools/test_mcp_e2e.py`).

## Longer-term roadmap

1. **Modding UI & Sandboxing**: declarative mod-menu settings tabs and optional
   sandboxed scripting (Lua/WASM GDExtension) for untrusted community mods.
2. **Army distinguishability**: separate team identity (tint/banner/border)
   from unit-type colour (`_team_tint()` currently only darkens team 1 by 35%).
3. **Kiting toggle** (`battle.kite_on_volley`): separate stand-off repositioning
   mode for fast skirmishers (distinct from `VOLLEY` hold-ground).
4. **Visible arrow/javelin projectiles**: pooled instanced projectiles instead
   of instant damage.
5. **Kill/casualty tracking** in the battle summary, undefended-settlement
   victory rules, and mounted cavalry visuals.
