# PERFORMANCE.md — molecular-dynamics ideas applied to the RTS simulation

This document records how large-scale **molecular dynamics (MD)** simulation
practice was studied and applied to this project's unit simulation, what was
measured, and which further steps are planned. It is deliberately concrete:
every technique below maps to code you can find and read.

## 1. Research summary (what MD codes do about scale)

Classical MD simulates 10⁴–10⁹ interacting particles. Two problems dominate:

1. **All-pairs force evaluation is O(n²).** Nobody computes every atom's
   interaction with every other atom.
2. **Threads must not corrupt each other.** Particle updates are parallel,
   but neighbour relationships change constantly.

The standard answers, all borrowed from the MD literature:

| MD technique | What it actually does |
| --- | --- |
| **Cutoff radius** | Interactions vanish beyond a fixed distance (e.g. LJ 2.5σ), so each particle only needs to consider *local* neighbours. |
| **Linked-cell / Verlet cell lists** | Space is divided into cells ~1–2× the cutoff. A query scans only the cells overlapping the search radius → cost scales with local density, not total population (Allen & Tildesley; Verlet 1965). |
| **Skin / neighbour-list cadence** | Rebuilding lists every step is wasteful; positions are cached with a "skin" buffer so lists stay valid for several steps. |
| **Parallel compute, serial apply** | Each thread computes contributions for a disjoint index range; results are merged deterministically. No shared mutable state during the parallel region. |
| **Stable particle indices + packed arrays** | Atoms live in SoA (structure-of-arrays) buffers with permanent ids so worker i's output at slot j always refers to atom j. |

## 2. Mapping MD ideas onto blob battles

| MD concept | RTS equivalent implemented here |
| --- | --- |
| Interatomic potential cutoff | Unit *chase range* / weapon range — nobody fights anyone beyond it. |
| Atoms | Units (`sim_index`, stable, never reused). |
| Simulation box | The battle map (±76 m). |
| Linked cells | `scripts/sim_grid.gd` — 8 m cells, buckets of unit ids. |
| Skin | `GRID_REBUILD_INTERVAL = 0.15 s`; positions cached between rebuilds (`SKIN = 2.0` documents the intended drift budget). |
| Neighbour list reuse | `unit.cached_enemy` with `TARGET_REFRESH = 0.5 s`, staggered per unit (`TARGET_STAGGER`) so scans don't spike on one frame — units keep fighting a *cached* enemy between scans, exactly like MD neighbour lists persisting across steps. |
| Parallel compute / serial apply | `battle_manager.gd` → `dispatch_parallel_scan()` / `_apply_parallel_results()`. |
| SoA buffers | `PackedVector3Array`/`PackedInt32Array` built per pass, indexed by `sim_index`. |

### 2.1 Cutoff-radius queries (`sim_grid.gd`)

`nearest_enemy(from, team, max_range)` scans only the `(2⌈r/8⌉+1)²` cells
overlapping the query sphere. For a unit with 5 m chase range that is a 3×3
cell window regardless of how many units are on the map — the O(n²) collapse
of "who does everyone fight?" becomes O(n·k).

### 2.2 Parallel compute, serial apply (`battle_manager.gd`)

For large battles (≥ `par_min_units = 40` living units) every 0.5 s:

1. Snapshot the living units into packed SoA arrays + an **immutable snapshot
   grid** (workers can never see arrays swapped mid-pass by the periodic
   rebuild — the MD analogue of freezing coordinates for a time step).
2. Split `[0, n)` into `clamp(cores−1, 1, 4)` contiguous chunks; each chunk is
   a `WorkerThreadPool` task that only *reads* and writes its own disjoint
   output range (`SimGrid.nearest_scan_chunk`, with a completion flag).
3. `_apply_parallel_results()` merges on the main thread **in index order**,
   so thread scheduling never changes which unit fights which — battles stay
   deterministic, like serialised MD trajectories.

Smaller battles (< 40 units) skip the pool entirely: direct grid queries are
cheaper than dispatch overhead. Units also fall back to brute force when
running standalone (`godot -s test_combat.gd` has no manager).

### 2.3 Separation without O(n²) crowding

Crowding/avoidance used to compare every unit against every other unit.
`grid_separation_impulse()` now queries `sim_grid.nearby(pos, u.sep_query_radius())`
— the cutoff-radius trick again, scaled per unit to cover larger Phase 13
`body_size` footprints (such as cavalry and buildings) — and resolves AABB
box overlaps via `Unit.separation_push_from()`.

### 2.4 Terrain decoration instancing

As of Phase 12, `GameWorld._build_decorations()` batches all forest trees into
one `MultiMeshInstance3D` (`DecorTrees`) and all rough-terrain rocks into one
`MultiMeshInstance3D` (`DecorRocks`), keeping map vegetation to two draw calls
regardless of patch density.

### 2.5 Phase 14 simulation correctness & efficiency improvements

- **Stable `sim_index` lookup (`_units_by_id`)**: `BattleManager` now resolves
  grid and parallel-scan IDs through `unit_by_sim_index()` instead of indexing
  the compacted `_all_units` array, preventing index drift or dropped enemy
  collisions after casualties.
- **Single separation query per frame**: `Unit._process()` computes
  `_separation_impulse()` once per tick and reuses it for both positional
  de-overlapping and movement steering (halving separation queries for moving
  units).
- **Buildings excluded from parallel scans**: `dispatch_parallel_scan()` omits
  static buildings from the targeting snapshot and `_apply_parallel_results()`
  guards against them.
- **Opt-in autoscreenshots**: periodic GPU readback captures are now disabled
  during normal play unless `TW_AUTOSHOT=1` or `ui.autoshot_enabled: true` is
  set.

## 3. Measured results

Benchmark: `bench_sim.gd`, 636 living units scattered over the map, combat
frozen, this machine (16-thread laptop CPU; `OS.get_processor_count()`=16).

```
[bench] A brute-force O(n^2)           :  75–85 ms per full pass
[bench] B linked-cell grid             :   7 ms  (~11× faster)
[bench] C parallel dispatch→apply cycle:  14 ms  (3 frames incl. pool latency)
[bench] C mismatches vs B              :   0     (parallel results identical to grid path)
```

Takeaways:

- The **grid alone** removes the quadratic bottleneck; at 636 units it is
  already ~11× cheaper than all-pairs.
- The **worker pool** matters less here than dispatch latency suggests — for
  ≤ ~600 units a single-threaded grid pass (~7 ms) is under one frame budget.
  The parallel path is the scaling headroom: its *compute* shrinks with more
  cores even though thread dispatch adds a few ms of floor latency. At several
  thousand units (the "later ideas" scale) the crossover moves decisively in
  favour of the pool, and `par_min_units`/`PAR_INTERVAL` are the knobs to tune.
- Determinism held: parallel results matched single-threaded grid results on
  every unit (0 mismatches), because apply order is by index.

A real bug was caught by this harness during development: the brute-force
fallback in `scan_nearest_for()` assigned `best = o` outside the distance
check, silently returning *the last enemy scanned* instead of the nearest.
The grid-vs-brute-force comparison in both `bench_sim.gd` and `test_phase2.gd`
exists precisely to make this class of bug impossible to hide.

### 3.1 Phase 19–21 scale results (Verlet + RVO2 + GPU Compute SoA at 5,000 units)

Measured via `bench_sim.gd` on the same machine (16-thread CPU + AMD Radeon 780M,
Godot 4.8 D3D12 `RenderingDevice`):

```
[bench] SoA Combat Kernel (CPU headless) : 1000u = 0.85 ms | 2500u = 1.77 ms | 5000u = 3.48 ms/step
[bench] SoA Combat Kernel (GPU D3D12)    : 1000u = 0.22 ms | 2500u = 0.25 ms | 5000u = 0.37 ms/step
```

- `shaders/sim_combat.glsl` + `scripts/sim_kernel.gd` achieves **0.37 ms/step
  for 5,000 units** on GPU (~9.4× faster than the CPU SoA fallback), while
  `scripts/unit_renderer.gd` batches each unit archetype into one
  `MultiMeshInstance3D` draw call with `Label3D` LOD capping.
- `scripts/verlet_neighbors.gd` triggers spatial rebuilds only on membership
  change or when max unit drift exceeds `0.5 × r_skin`, feeding compact CSR
  neighbor lists directly into `scripts/rvo2_solver.gd`.

### 3.2 Phase 22 character customization & 4-tier distance LOD results

Measured with official Google GNM v4.0 LOD 0/1/2 `.glb` assets, 21 retargeted
Quaternius UAL 1 & 2 animations, and 22 Quaternius gear meshes (`bench_sim.gd`
and zoom-in profiling):

```
[PERF] GNMAssetLoader.prewarm() (LOD 0+1+2 once at startup) : 27.3 ms (0 ms cold hitch on zoom)
[PERF] Warm LOD 0 character bake (GPU blend-shape path)     : 0.87 ms (down from 423.7 ms CPU loop)
[POLY] Armored GNM LOD 0 body (6 UDIMs, 16 GPU shape keys)  : 7,734 tris kept / 5,955 culled
[POLY] Armored GNM LOD 1 body (1 surface, 0 shape keys)     : 2,124 tris kept / 1,575 culled
[POLY] Worst-case zoomed melee (8×LOD0 + 24×LOD1)           : 112,848 body tris (down from ~770k+)
[LOD2] 2,400 units, 60 squads, 50% scavenged gear           : 42 battle-wide draw-call buckets
[GRID] MegaSim 45 m spatial promotion query (782 candidates): 1.16 ms
```

Key architectural properties preserving frame budgets:
- **Zero GDScript vertex-morph loops at runtime**: `GNMAssetLoader` caches
  bitmask-culled `ArrayMesh`es globally by `(lod_tier, hidden_mask)` (filtering
  `ARRAY_INDEX` only) and evaluates per-soldier GNM identity + expression
  weights natively on the GPU via `MeshInstance3D.set_blend_shape_value()`.
- **Battle-wide LOD 2 modular batching**: `UnitRenderer` groups LOD 2
  `MultiMeshInstance3D` nodes globally by `outfit_id` with pooled reusable
  `PackedFloat32Array` upload buffers, so heavily scavenged armies scale with
  unique outfit count (~42) rather than squad count.
- **Disabled inactive pool rigs**: hidden slots in `HeroRigPool` stop their
  `AnimationPlayer`, disable `SkeletonModifier3D` nodes, and set
  `PROCESS_MODE_DISABLED` so off-screen rigs consume zero CPU/GPU work.

### 3.3 Mega-Sim 5,000 vs 5,000 (10,000-Unit) Live D3D12 Optimization Results

Measured on the same machine (AMD Radeon 780M integrated GPU, Godot 4.8 D3D12
Forward Mobile, VSync disabled, `open_field` Epic 4× map with 10,000 live
soldiers + 2 buildings):

| Scenario (5,000 vs 5,000 = 10,000 units) | Before | After | Gain |
| :--- | :---: | :---: | :---: |
| **Battlefield Overview** | 14.7 FPS (68.0 ms) | **155.1 FPS** (6.4 ms) | **10.6×** |
| **Army Close-Up (LOD 0 + LOD 1 + LOD 2)** | 2.0 FPS (495.0 ms) | **97–104 FPS** (~9.6 ms) | **> 48×** |
| **`MegaArmySim.query_nearby_slots()`** | 284.13 ms | **0.02–0.15 ms** | **> 1,800×** |
| **Rendered Primitives / Frame** | 151.21 M | **13.98 M** | **10.8× fewer** |
| **Draw Calls / Frame** | 112–162 | **85–102** | **~35% fewer** |

Key optimizations applied:
1. **GPU-side `NearbyBuf` inside `StatsBuffer` (`shaders/sim_mega.glsl`)**:
   Pass 3 atomically collects up to 512 living non-building slots inside the
   camera's LOD 1 radius directly on the GPU and returns them in the existing
   single `StatsBuf` readback—eliminating hundreds of per-cell synchronous
   `_rd.buffer_get_data()` D3D12 stalls (`284.13 ms → 0.02 ms`).
2. **GPU-driven LOD 2 ↔ LOD 3 switching & padded frustum culling
   (`shaders/unit_instanced.gdshader`)**: Mega-Sim LOD 2 buckets collapse
   distant (`> 92 m`) and off-frustum units before bone-matrix texture fetches,
   while battle-wide shadow-free LOD 3 silhouettes (`~48–60 tris`, zero bone
   fetches) render distant ranks seamlessly.
3. **Decimated LOD 2 gear & body meshes**: `gnm_body_lod2.glb` reduced from
   `1,109 → 460 tris` and all 22 Quaternius gear items exported to dedicated
   `assets/outfits/quaternius/lod2/*.glb` (`94–150 tris` each, 6–10× lighter).
4. **Shadow & vertex-bandwidth budgeting**: LOD 2 shadow casting restricted to
   base body / bespoke override (skipping tiny outfit/weapon/ring shadow
   passes), adaptive 1-bone GPU skinning (`u_fast_1bone_skin`) + single-split
   near shadow coverage (`SHADOW_ORTHOGONAL`, `95 m`) at 6,000+ units, reusable
   `Image` upload buffer, and ~30 Hz GPU compute pacing for 4,000+ unit battles.

## 4. Planned / possible next steps (MD roadmap for later phases)

- **Verlet-style skip lists with validity checks** instead of fixed-cadence
  rebuilds: rebuild a cell's bucket only when its members actually moved more
  than the skin. Saves work in lulls.
- **Cell-list colouring / spatial blocking for rendering**: group unit blobs
  per cell and use one `MultiMeshInstance3D`/`InstancedMesh` per cell chunk to
  cut draw calls as unit counts grow (MD visualisation tools do the same).
- **GPU path**: at 10k+ units, move separation + steering to a compute shader
  (GLES compute or Vulkan), keep combat logic on the CPU — the classic MD
  split of "force kernels on GPU, bookkeeping on CPU".
- **Time-decomposition (MD "r-spmd")** for very large battles: different
  units at different scan cadences (front line fast, rear slow) — already
  prototyped here by `TARGET_STAGGER`.
- **Tuning knobs** if content grows: `SimGrid.CELL_SIZE` (should stay ≈ weapon
  range / 2 for good bucket locality), `GRID_REBUILD_INTERVAL`,
  `PAR_INTERVAL`, `par_min_units`, and the thread clamp in
  `dispatch_parallel_scan()`.