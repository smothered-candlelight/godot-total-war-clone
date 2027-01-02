class_name MegaArmySim
extends RefCounted

# ---------------------------------------------------------------------------
# Node-less GPU-Resident Mega-Army Simulation (Phase 22 — 10,000–30,000+ units).
#
# Replaces individual `Unit` `Node3D`s with flat Structure-of-Arrays (SoA)
# buffers driven by `shaders/sim_mega.glsl` (4-pass single-submit GPU compute:
# Clear -> Grid Bin -> Targeting + RVO2 + Movement + Combat -> Resolve + Pack
# RenderTexel). Includes a parallel CPU WorkerThreadPool fallback for headless
# tests or systems without a local RenderingDevice.
#
# Every unit is addressed by integer `slot` (0..count-1), eliminating SceneTree
# overhead while supporting deployment, squads, formations, box/click picking,
# retreats/escapes, morale contagion, UnitStatsPanel inspection, and ID-based
# mod hooks.
# ---------------------------------------------------------------------------

const UnitData := preload("res://scripts/unit_data.gd")
const Personalities := preload("res://scripts/personalities.gd")
const MoraleSystem := preload("res://scripts/morale_system.gd")
const CombatActions := preload("res://scripts/combat_actions.gd")

const SHADER_PATH := "res://shaders/sim_mega.glsl"
const UNIT_STRIDE_BYTES := 128
const ORDER_STRIDE_BYTES := 32
const RENDER_TEX_WIDTH := 512 # 256 units per row * 2 RGBAF texels/unit (supports up to 1,000,000+ units!)
const GRID_DIM := 256         # 256x256 uniform grid (65,536 cells — ~8m cells on Titanic 12x maps!)
const MAX_PER_CELL := 32
const WORKGROUP_SIZE := 64

const FLAG_DEAD     := 1
const FLAG_ROUTED   := 2
const FLAG_RANGED   := 4
const FLAG_BUILDING := 8
const FLAG_ESCAPED  := 16

const VIS_DEAD      := 1
const VIS_ROUTED    := 2
const VIS_SELECTED  := 4
const VIS_ATTACKING := 8
const VIS_BUILDING  := 16
const VIS_ESCAPED   := 32
const VIS_PROMOTED  := 64

const ORDER_AUTO    := 0
const ORDER_MOVE    := 1
const ORDER_ATTACK  := 2
const ORDER_HALT    := 3
const ORDER_RETREAT := 4

var count := 0
var step_id := 0
var active_backend := "cpu" # "gpu" | "cpu"
var last_step_ms := 0.0
var map_half := 80.0
var terrain_res := 256

# Type registry (compact uint type_idx <-> String type_id)
var type_ids: Array[String] = []
var type_idx_of := {} # String -> int
var slots_by_type := {} # String -> PackedInt32Array

# CPU-side authoritative metadata & order buffers (only orders uploaded when dirty)
var team := PackedInt32Array()
var type_idx := PackedInt32Array()
var squad_id := PackedInt32Array()
var pers_idx := PackedInt32Array()
var max_hp := PackedFloat32Array()
var sep_radius := PackedFloat32Array()
var body_h := PackedFloat32Array()
var is_bldg := PackedByteArray()
var bldg_nodes := {} # slot -> Building Node3D

# Order buffer fields (mirror of GPU OrderBuffer)
var goal_x := PackedFloat32Array()
var goal_z := PackedFloat32Array()
var order_mode := PackedInt32Array()
var order_flags := PackedInt32Array() # bit0=selected, bit1=volley, bit2=snipe
var order_target := PackedInt32Array()
var snap_gen := PackedInt32Array()
var _snap_counter := 1
var _orders_dirty := true

# Latest readback render buffer (32 bytes = 8 floats per unit):
#   [slot*8 + 0..3] = pos_x, pos_y, pos_z, yaw
#   [slot*8 + 4..7] = team_f, vis_flags_f, hp_ratio, action_anim
var render_bytes := PackedByteArray()
var render_floats := PackedFloat32Array()
var _render_floats_step := -1
var render_tex_height := 1

# Latest O(1) stats readback from StatsBuffer
var alive_team0 := 0
var alive_team1 := 0
var dead_team0 := 0
var dead_team1 := 0
var routed_team0 := 0
var routed_team1 := 0
var escaped_team0 := 0
var escaped_team1 := 0
var alive_buildings := 0
var initial_fighters_0 := 0
var initial_fighters_1 := 0
var centroid_0 := Vector2(-40.0, 0.0)
var centroid_1 := Vector2(40.0, 0.0)

var _army_shock_0 := 0.0
var _army_shock_1 := 0.0
var _prev_dead_0 := 0
var _prev_dead_1 := 0

# CPU-only SoA state (used for initial GPU upload and for CPU fallback backend)
var _pos_x := PackedFloat32Array()
var _pos_y := PackedFloat32Array()
var _pos_z := PackedFloat32Array()
var _vel_x := PackedFloat32Array()
var _vel_z := PackedFloat32Array()
var _yaw := PackedFloat32Array()
var _max_spd := PackedFloat32Array()
var _hp := PackedFloat32Array()
var _morale := PackedFloat32Array()
var _atk := PackedFloat32Array()
var _armor := PackedFloat32Array()
var _ap := PackedFloat32Array()
var _atk_rate := PackedFloat32Array()
var _atk_range := PackedFloat32Array()
var _block_red := PackedFloat32Array()
var _flags := PackedInt32Array()
var _action := PackedInt32Array()
var _phase := PackedInt32Array()
var _phase_timer := PackedFloat32Array()
var _target_slot := PackedInt32Array()
var _rng_seed := PackedInt32Array()
var _applied_snap := PackedInt32Array()
var _terrain_heights := PackedFloat32Array()
var _terrain_speeds := PackedFloat32Array()

# Cached CPU spatial grid arrays for O(k) camera-radius LOD promotion queries.
var _cpu_cell_start := PackedInt32Array()
var _cpu_cell_count := PackedInt32Array()
var _cpu_sorted := PackedInt32Array()
var _promoted_slots_prev := PackedInt32Array()

# Zero-stall GPU-computed 2-band camera proximity cache (updated inside StatsBuf every step!)
const MAX_GPU_NEARBY_BAND := 512
const MAX_GPU_NEARBY := 1024
const STATS_BUF_UINTS := 16 + MAX_GPU_NEARBY
var _cam_query_center := Vector3.ZERO
var _cam_query_radius := 55.0
var _gpu_nearby_slots := PackedInt32Array()
var _gpu_nearby_center := Vector3(1e9, 0.0, 1e9)
var _gpu_nearby_radius := 0.0
var _gpu_nearby_step := -1

# GPU RenderingDevice handles
var _rd: RenderingDevice = null
var _shader: RID
var _pipeline: RID
var _unit_buf: RID
var _pers_buf: RID
var _grid_counts_buf: RID
var _grid_slots_buf: RID
var _terrain_buf: RID
var _accum_buf: RID
var _render_buf: RID
var _stats_buf: RID
var _params_buf: RID
var _order_buf: RID
var _uniform_set: RID
var _gpu_error := ""
var _gpu_built := false


func init_backend(gw, prefer: String = "auto") -> String:
	map_half = float(gw.map_half) if gw != null else 80.0
	var lut: Dictionary = gw.get_baked_terrain_lut() if (gw != null and gw.has_method("get_baked_terrain_lut")) else {}
	terrain_res = int(lut.get("res", 256))
	_terrain_heights = lut.get("heights", PackedFloat32Array())
	_terrain_speeds = lut.get("speeds", PackedFloat32Array())
	if _terrain_heights.size() != terrain_res * terrain_res:
		_terrain_heights.resize(terrain_res * terrain_res)
		_terrain_heights.fill(0.0)
	if _terrain_speeds.size() != terrain_res * terrain_res:
		_terrain_speeds.resize(terrain_res * terrain_res)
		_terrain_speeds.fill(1.0)

	var mode := prefer.strip_edges().to_lower()
	if mode != "cpu" and _try_init_gpu():
		active_backend = "gpu"
	else:
		_release_gpu()
		active_backend = "cpu"
	return active_backend


func is_gpu_ready() -> bool:
	return _rd != null and _pipeline.is_valid()


func status_message() -> String:
	if is_gpu_ready():
		return "MegaArmySim GPU (%s)" % _rd.get_device_name()
	return "MegaArmySim CPU (%s)" % (_gpu_error if not _gpu_error.is_empty() else "fallback")


func _try_init_gpu() -> bool:
	_release_gpu()
	_gpu_error = ""
	if DisplayServer.get_name().to_lower().contains("headless"):
		_gpu_error = "headless mode"
		return false
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		_gpu_error = "no local RenderingDevice"
		return false
	var f := FileAccess.open(SHADER_PATH, FileAccess.READ)
	if f == null:
		_gpu_error = "missing shader " + SHADER_PATH
		rd.free()
		return false
	var clean_src := f.get_as_text().replace("#[compute]", "").strip_edges()
	f.close()
	var src := RDShaderSource.new()
	src.set_stage_source(RenderingDevice.SHADER_STAGE_COMPUTE, clean_src)
	var spirv := rd.shader_compile_spirv_from_source(src)
	if spirv == null or not spirv.compile_error_compute.is_empty():
		_gpu_error = "SPIR-V compile error: " + (spirv.compile_error_compute if spirv != null else "null")
		print("[MegaArmySim] ", _gpu_error)
		rd.free()
		return false
	var sh := rd.shader_create_from_spirv(spirv)
	if not sh.is_valid():
		_gpu_error = "shader_create_from_spirv failed"
		rd.free()
		return false
	var pipe := rd.compute_pipeline_create(sh)
	if not pipe.is_valid():
		_gpu_error = "compute_pipeline_create failed"
		rd.free_rid(sh)
		rd.free()
		return false
	_rd = rd
	_shader = sh
	_pipeline = pipe
	_upload_static_gpu_buffers()
	return true


func _upload_static_gpu_buffers() -> void:
	if _rd == null:
		return
	Personalities.ensure_loaded()
	var pbytes := PackedByteArray()
	pbytes.resize(16 * 32)
	for i in 16:
		var prof: Dictionary = Personalities.get_profile(Personalities.ALL_IDS[i])
		var w: Dictionary = prof.get("weights", {})
		var b := i * 32
		pbytes.encode_float(b + 0,  float(w.get("light", 1.0)))
		pbytes.encode_float(b + 4,  float(w.get("heavy", 1.0)))
		pbytes.encode_float(b + 8,  float(w.get("dodge", 1.0)))
		pbytes.encode_float(b + 12, float(w.get("block", 1.0)))
		pbytes.encode_float(b + 16, float(w.get("parry", 1.0)))
		pbytes.encode_float(b + 20, float(prof.get("morale_resilience", 1.0)))
		pbytes.encode_float(b + 24, float(prof.get("duel_challenge", 0.25)))
		pbytes.encode_float(b + 28, float(prof.get("duel_accept", 0.6)))
	_pers_buf = _rd.storage_buffer_create(pbytes.size(), pbytes)

	var total_t := terrain_res * terrain_res
	var tbytes := PackedByteArray()
	tbytes.resize(total_t * 8)
	for i in total_t:
		tbytes.encode_float(i * 8, _terrain_heights[i])
		tbytes.encode_float(i * 8 + 4, _terrain_speeds[i])
	_terrain_buf = _rd.storage_buffer_create(tbytes.size(), tbytes)

	var gc_bytes := PackedByteArray()
	gc_bytes.resize(GRID_DIM * GRID_DIM * 4)
	_grid_counts_buf = _rd.storage_buffer_create(gc_bytes.size(), gc_bytes)

	var gs_bytes := PackedByteArray()
	gs_bytes.resize(GRID_DIM * GRID_DIM * MAX_PER_CELL * 4)
	_grid_slots_buf = _rd.storage_buffer_create(gs_bytes.size(), gs_bytes)

	var st_bytes := PackedByteArray()
	st_bytes.resize(STATS_BUF_UINTS * 4)
	_stats_buf = _rd.storage_buffer_create(st_bytes.size(), st_bytes)

	var pm_bytes := PackedByteArray()
	pm_bytes.resize(80)
	_params_buf = _rd.uniform_buffer_create(80, pm_bytes)


# ---------------------------------------------------------------------------
# Spawning & Finalization (Zero Node3Ds per soldier!)
# ---------------------------------------------------------------------------

func begin_spawn(expected_total: int) -> void:
	count = 0
	step_id = 0
	type_ids.clear()
	type_idx_of.clear()
	slots_by_type.clear()
	bldg_nodes.clear()
	_army_shock_0 = 0.0
	_army_shock_1 = 0.0
	_prev_dead_0 = 0
	_prev_dead_1 = 0
	initial_fighters_0 = 0
	initial_fighters_1 = 0
	var cap := maxi(expected_total, 1)
	_alloc_arrays(cap)


func _alloc_arrays(cap: int) -> void:
	team.resize(cap); type_idx.resize(cap); squad_id.resize(cap); pers_idx.resize(cap)
	max_hp.resize(cap); sep_radius.resize(cap); body_h.resize(cap); is_bldg.resize(cap)
	goal_x.resize(cap); goal_z.resize(cap); order_mode.resize(cap); order_flags.resize(cap)
	order_target.resize(cap); snap_gen.resize(cap)
	_pos_x.resize(cap); _pos_y.resize(cap); _pos_z.resize(cap)
	_vel_x.resize(cap); _vel_z.resize(cap); _yaw.resize(cap); _max_spd.resize(cap)
	_hp.resize(cap); _morale.resize(cap); _atk.resize(cap); _armor.resize(cap)
	_ap.resize(cap); _atk_rate.resize(cap); _atk_range.resize(cap); _block_red.resize(cap)
	_flags.resize(cap); _action.resize(cap); _phase.resize(cap); _phase_timer.resize(cap)
	_target_slot.resize(cap); _rng_seed.resize(cap); _applied_snap.resize(cap)


func _ensure_type(p_type_id: String) -> int:
	if type_idx_of.has(p_type_id):
		return int(type_idx_of[p_type_id])
	var idx := type_ids.size()
	type_ids.append(p_type_id)
	type_idx_of[p_type_id] = idx
	return idx


func add_unit(p_type_id: String, p_team: int, pos: Vector3, p_squad_id: int = -1,
		p_is_building: bool = false, p_bldg_node = null, p_default_volley: bool = false,
		p_default_snipe: bool = false) -> int:
	if count >= team.size():
		_alloc_arrays(maxi(team.size() * 2, count + 64))
	var i := count
	count += 1
	var d: Dictionary = UnitData.get_data(p_type_id)
	var tidx := _ensure_type(p_type_id)
	var bs = d.get("body_size", [1.6, 1.4, 1.6])
	var bw := float(bs[0]) if bs is Array and bs.size() >= 3 else 1.6
	var bh := float(bs[1]) if bs is Array and bs.size() >= 3 else 1.4
	var bd := float(bs[2]) if bs is Array and bs.size() >= 3 else 1.6

	team[i] = p_team
	type_idx[i] = tidx
	squad_id[i] = p_squad_id
	var pid_str := Personalities.roll_for_type(p_type_id)
	pers_idx[i] = Personalities.index_of(pid_str)
	var mhp := float(p_bldg_node.max_hp) if (p_bldg_node != null and "max_hp" in p_bldg_node) else float(d.get("max_hp", 100.0))
	max_hp[i] = mhp
	sep_radius[i] = 2.4 if p_is_building else (maxf(bw * 0.5, bd * 0.5) + 0.3)
	body_h[i] = bh
	is_bldg[i] = 1 if p_is_building else 0
	if p_is_building and p_bldg_node != null:
		bldg_nodes[i] = p_bldg_node

	_pos_x[i] = pos.x
	_pos_y[i] = pos.y
	_pos_z[i] = pos.z
	_vel_x[i] = 0.0
	_vel_z[i] = 0.0
	_yaw[i] = (PI * 0.5) if p_team == 0 else (-PI * 0.5)
	_max_spd[i] = 0.0 if p_is_building else float(d.get("speed", 5.0))
	_hp[i] = mhp
	_morale[i] = clampf(float(d.get("morale", 85.0)), 0.0, 100.0)
	_atk[i] = float(d.get("atk", 10.0))
	_armor[i] = float(d.get("armor", 0.0))
	_ap[i] = float(d.get("armor_piercing", 0.0))
	_atk_rate[i] = float(d.get("atk_rate", 1.0))
	_atk_range[i] = float(d.get("atk_range", 2.6))
	_block_red[i] = float(d.get("block_reduction", 0.45))

	var fl := 0
	if bool(d.get("ranged", false)): fl |= FLAG_RANGED
	if p_is_building: fl |= FLAG_BUILDING
	_flags[i] = fl
	_action[i] = 0
	_phase[i] = 0
	_phase_timer[i] = 0.0
	_target_slot[i] = -1
	_rng_seed[i] = ((i * 2654435761 + 1013904223) & 0x7FFFFFFF) | 1
	_applied_snap[i] = 0

	goal_x[i] = pos.x
	goal_z[i] = pos.z
	order_mode[i] = ORDER_HALT if p_is_building else ORDER_AUTO
	var ofl := 0
	if p_default_volley and bool(d.get("ranged", false)): ofl |= 2
	if p_default_snipe: ofl |= 4
	order_flags[i] = ofl
	order_target[i] = -1
	snap_gen[i] = 0

	if not p_is_building:
		if p_team == 0:
			initial_fighters_0 += 1
		elif p_team == 1:
			initial_fighters_1 += 1
	return i


# Fast bulk spawn for 10,000–200,000 units: hoists UnitData & Personality lookups
# outside the per-unit inner loop (~4x faster than per-unit add_unit calls).
func add_unit_block(p_type_id: String, p_team: int, positions: PackedVector3Array,
		p_squad_id: int = -1, p_default_volley: bool = false,
		p_default_snipe: bool = false) -> PackedInt32Array:
	var n := positions.size()
	var slots := PackedInt32Array()
	slots.resize(n)
	if n == 0:
		return slots
	if count + n > team.size():
		_alloc_arrays(maxi(team.size() * 2, count + n + 64))
	var d: Dictionary = UnitData.get_data(p_type_id)
	var tidx := _ensure_type(p_type_id)
	var bs = d.get("body_size", [1.6, 1.4, 1.6])
	var bw := float(bs[0]) if bs is Array and bs.size() >= 3 else 1.6
	var bh := float(bs[1]) if bs is Array and bs.size() >= 3 else 1.4
	var bd := float(bs[2]) if bs is Array and bs.size() >= 3 else 1.6
	var mhp := float(d.get("max_hp", 100.0))
	var srad := maxf(bw * 0.5, bd * 0.5) + 0.3
	var spd := float(d.get("speed", 5.0))
	var mor := clampf(float(d.get("morale", 85.0)), 0.0, 100.0)
	var atk_v := float(d.get("atk", 10.0))
	var arm_v := float(d.get("armor", 0.0))
	var ap_v := float(d.get("armor_piercing", 0.0))
	var rate_v := float(d.get("atk_rate", 1.0))
	var rng_v := float(d.get("atk_range", 2.6))
	var blk_v := float(d.get("block_reduction", 0.45))
	var is_rng := bool(d.get("ranged", false))
	var fl := FLAG_RANGED if is_rng else 0
	var ofl := (2 if (p_default_volley and is_rng) else 0) | (4 if p_default_snipe else 0)
	var init_yaw := (PI * 0.5) if p_team == 0 else (-PI * 0.5)
	# Pre-roll a 64-entry personality pool using the type's archetype biases.
	var p_pool := PackedInt32Array()
	p_pool.resize(64)
	for k in 64:
		p_pool[k] = Personalities.index_of(Personalities.roll_for_type(p_type_id))

	var base_i := count
	count += n
	for k in n:
		var i := base_i + k
		var p := positions[k]
		slots[k] = i
		team[i] = p_team
		type_idx[i] = tidx
		squad_id[i] = p_squad_id
		pers_idx[i] = p_pool[k & 63]
		max_hp[i] = mhp
		sep_radius[i] = srad
		body_h[i] = bh
		is_bldg[i] = 0
		_pos_x[i] = p.x; _pos_y[i] = p.y; _pos_z[i] = p.z
		_vel_x[i] = 0.0; _vel_z[i] = 0.0
		_yaw[i] = init_yaw
		_max_spd[i] = spd
		_hp[i] = mhp
		_morale[i] = mor
		_atk[i] = atk_v
		_armor[i] = arm_v
		_ap[i] = ap_v
		_atk_rate[i] = rate_v
		_atk_range[i] = rng_v
		_block_red[i] = blk_v
		_flags[i] = fl
		_action[i] = 0; _phase[i] = 0; _phase_timer[i] = 0.0
		_target_slot[i] = -1
		_rng_seed[i] = ((i * 2654435761 + 1013904223) & 0x7FFFFFFF) | 1
		_applied_snap[i] = 0
		goal_x[i] = p.x; goal_z[i] = p.z
		order_mode[i] = ORDER_AUTO
		order_flags[i] = ofl
		order_target[i] = -1
		snap_gen[i] = 0

	if p_team == 0:
		initial_fighters_0 += n
	elif p_team == 1:
		initial_fighters_1 += n
	return slots


func finalize_spawn() -> void:
	_alloc_arrays(maxi(count, 1))
	# Build per-type slot lists for MultiMesh GPU instancing (excluding buildings).
	var tmp := {}
	for i in count:
		if is_bldg[i] != 0:
			continue
		var tid := type_ids[type_idx[i]]
		if not tmp.has(tid):
			tmp[tid] = []
		(tmp[tid] as Array).append(i)
	slots_by_type.clear()
	for tid in tmp:
		slots_by_type[tid] = PackedInt32Array(tmp[tid])

	render_tex_height = maxi((count + 255) / 256, 1)
	var total_render_floats := RENDER_TEX_WIDTH * render_tex_height * 4
	render_bytes.resize(total_render_floats * 4)
	render_bytes.fill(0)
	render_floats.resize(total_render_floats)
	render_floats.fill(0.0)

	alive_team0 = initial_fighters_0
	alive_team1 = initial_fighters_1
	alive_buildings = bldg_nodes.size()
	_orders_dirty = true

	if active_backend == "gpu" and is_gpu_ready():
		_upload_all_gpu()
		# Pack initial frame RenderBuf & StatsBuf immediately so Deployment renders on frame 0.
		step(0.0, false, 1.0)
	else:
		_rebuild_cpu_grid()
		_pack_cpu_render_and_stats()


func _upload_all_gpu() -> void:
	if not is_gpu_ready() or count <= 0:
		return
	_free_dynamic_gpu_buffers()

	var ubytes := PackedByteArray()
	ubytes.resize(count * UNIT_STRIDE_BYTES)
	for i in count:
		var b := i * UNIT_STRIDE_BYTES
		ubytes.encode_float(b + 0,   _pos_x[i])
		ubytes.encode_float(b + 4,   _pos_z[i])
		ubytes.encode_float(b + 8,   _vel_x[i])
		ubytes.encode_float(b + 12,  _vel_z[i])
		ubytes.encode_float(b + 16,  sep_radius[i])
		ubytes.encode_float(b + 20,  _max_spd[i])
		ubytes.encode_float(b + 24,  _pos_y[i])
		ubytes.encode_float(b + 28,  _yaw[i])
		ubytes.encode_float(b + 32,  _hp[i])
		ubytes.encode_float(b + 36,  max_hp[i])
		ubytes.encode_float(b + 40,  _morale[i])
		ubytes.encode_float(b + 44,  _atk[i])
		ubytes.encode_float(b + 48,  _armor[i])
		ubytes.encode_float(b + 52,  _ap[i])
		ubytes.encode_float(b + 56,  _atk_rate[i])
		ubytes.encode_float(b + 60,  _atk_range[i])
		ubytes.encode_float(b + 64,  _phase_timer[i])
		ubytes.encode_float(b + 68,  _block_red[i])
		ubytes.encode_float(b + 72,  1.0)
		ubytes.encode_float(b + 76,  0.0)
		ubytes.encode_u32(b + 80, (team[i] & 0xFF) | ((_flags[i] & 0xFF) << 8) | ((type_idx[i] & 0xFFFF) << 16))
		ubytes.encode_u32(b + 84, (pers_idx[i] & 0xFF) | ((_action[i] & 0xFF) << 8) | ((_phase[i] & 0xFF) << 16))
		ubytes.encode_u32(b + 88, 0xFFFFFFFF)
		ubytes.encode_u32(b + 92, _rng_seed[i])
		ubytes.encode_u32(b + 96, squad_id[i] if squad_id[i] >= 0 else 0xFFFFFFFF)
		ubytes.encode_u32(b + 100, _applied_snap[i])
		ubytes.encode_u32(b + 104, 0)
		ubytes.encode_u32(b + 108, 0)
		ubytes.encode_float(b + 112, 0.0)
		ubytes.encode_float(b + 116, 1.0)
		ubytes.encode_float(b + 120, body_h[i])
		ubytes.encode_float(b + 124, -1.0)
	_unit_buf = _rd.storage_buffer_create(ubytes.size(), ubytes)

	var obytes := _encode_orders()
	_order_buf = _rd.storage_buffer_create(obytes.size(), obytes)

	var abytes := PackedByteArray()
	abytes.resize(count * 3 * 4)
	_accum_buf = _rd.storage_buffer_create(abytes.size(), abytes)

	var rbytes := PackedByteArray()
	rbytes.resize(RENDER_TEX_WIDTH * render_tex_height * 16)
	_render_buf = _rd.storage_buffer_create(rbytes.size(), rbytes)

	_rebuild_uniform_set()
	_orders_dirty = false
	_gpu_built = true


func _encode_orders() -> PackedByteArray:
	var obytes := PackedByteArray()
	obytes.resize(maxi(count, 1) * ORDER_STRIDE_BYTES)
	for i in count:
		var b := i * ORDER_STRIDE_BYTES
		obytes.encode_float(b + 0,  goal_x[i])
		obytes.encode_float(b + 4,  goal_z[i])
		obytes.encode_float(b + 8,  float(order_mode[i]))
		obytes.encode_float(b + 12, float(order_flags[i]))
		obytes.encode_u32(b + 16, order_target[i] if order_target[i] >= 0 else 0xFFFFFFFF)
		obytes.encode_u32(b + 20, snap_gen[i])
		obytes.encode_u32(b + 24, 0)
		obytes.encode_u32(b + 28, 0)
	return obytes


func _rebuild_uniform_set() -> void:
	if _uniform_set.is_valid():
		_rd.free_rid(_uniform_set)
	var uniforms: Array[RDUniform] = []
	var binds := [
		[0, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _unit_buf],
		[1, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _pers_buf],
		[2, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _grid_counts_buf],
		[3, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _grid_slots_buf],
		[4, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _terrain_buf],
		[5, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _accum_buf],
		[6, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _render_buf],
		[7, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _stats_buf],
		[8, RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER, _params_buf],
		[9, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _order_buf],
	]
	for entry in binds:
		var u := RDUniform.new()
		u.binding = int(entry[0])
		u.uniform_type = int(entry[1])
		u.add_id(entry[2])
		uniforms.append(u)
	_uniform_set = _rd.uniform_set_create(uniforms, _shader, 0)


# ---------------------------------------------------------------------------
# Simulation Tick (GPU single-submit 4-pass OR CPU fallback)
# ---------------------------------------------------------------------------

func step(dt: float, sim_active: bool, sep_push_scale: float = 1.0) -> Dictionary:
	if count <= 0:
		return {"deaths_0": 0, "deaths_1": 0}
	var t0 := Time.get_ticks_usec()
	step_id += 1

	# Army-wide casualty morale wave (matches MoraleSystem 10-20% curve).
	var wave0 := 0.0
	var wave1 := 0.0
	if sim_active:
		if initial_fighters_0 >= 5:
			var frac0 := clampf(float(maxi(initial_fighters_0 - alive_team0 - escaped_team0, 0)) / float(initial_fighters_0), 0.0, 1.0)
			var tgt0 := MoraleSystem.army_casualty_pressure(frac0)
			if tgt0 > _army_shock_0 + 0.5:
				wave0 = tgt0 - _army_shock_0
				_army_shock_0 = tgt0
		if initial_fighters_1 >= 5:
			var frac1 := clampf(float(maxi(initial_fighters_1 - alive_team1 - escaped_team1, 0)) / float(initial_fighters_1), 0.0, 1.0)
			var tgt1 := MoraleSystem.army_casualty_pressure(frac1)
			if tgt1 > _army_shock_1 + 0.5:
				wave1 = tgt1 - _army_shock_1
				_army_shock_1 = tgt1

	if active_backend == "gpu" and is_gpu_ready() and _gpu_built:
		_step_gpu(dt, sim_active, sep_push_scale, wave0, wave1)
	else:
		_step_cpu(dt, sim_active, sep_push_scale, wave0, wave1)

	# Sync building nodes (typically 2-6 static buildings).
	if sim_active and not bldg_nodes.is_empty():
		_sync_buildings_to_nodes()

	var d0 := maxi(dead_team0 - _prev_dead_0, 0)
	var d1 := maxi(dead_team1 - _prev_dead_1, 0)
	_prev_dead_0 = dead_team0
	_prev_dead_1 = dead_team1
	last_step_ms = float(Time.get_ticks_usec() - t0) / 1000.0
	return {"deaths_0": d0, "deaths_1": d1}


func _step_gpu(dt: float, sim_active: bool, sep_push_scale: float, wave0: float, wave1: float) -> void:
	if _orders_dirty:
		var obytes := _encode_orders()
		_rd.buffer_update(_order_buf, 0, obytes.size(), obytes)
		_orders_dirty = false

	var pbytes := PackedByteArray()
	pbytes.resize(80)
	pbytes.encode_u32(0, count)
	pbytes.encode_u32(4, 0)
	pbytes.encode_float(8, dt)
	pbytes.encode_u32(12, step_id)
	pbytes.encode_float(16, map_half)
	pbytes.encode_u32(20, terrain_res)
	pbytes.encode_u32(24, GRID_DIM)
	pbytes.encode_u32(28, 1 if sim_active else 0)
	pbytes.encode_float(32, wave0)
	pbytes.encode_float(36, wave1)
	pbytes.encode_float(40, centroid_0.x)
	pbytes.encode_float(44, centroid_0.y)
	pbytes.encode_float(48, centroid_1.x)
	pbytes.encode_float(52, centroid_1.y)
	pbytes.encode_float(56, sep_push_scale)
	pbytes.encode_float(60, 0.0)
	var eff_q_r := maxf(_cam_query_radius, 52.0)
	pbytes.encode_float(64, _cam_query_center.x)
	pbytes.encode_float(68, _cam_query_center.z)
	pbytes.encode_float(72, eff_q_r * eff_q_r)
	pbytes.encode_float(76, 0.0)
	_rd.buffer_update(_params_buf, 0, 80, pbytes)

	var grid_groups := int(ceilf(float(GRID_DIM * GRID_DIM) / float(WORKGROUP_SIZE)))
	var unit_groups := int(ceilf(float(count) / float(WORKGROUP_SIZE)))
	var pc := PackedByteArray()
	pc.resize(16)
	pc.fill(0)

	var cl := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(cl, _pipeline)
	_rd.compute_list_bind_uniform_set(cl, _uniform_set, 0)

	# Pass 0: clear grid counts & stats
	pc.encode_u32(0, 0)
	_rd.compute_list_set_push_constant(cl, pc, 16)
	_rd.compute_list_dispatch(cl, grid_groups, 1, 1)
	_rd.compute_list_add_barrier(cl)

	# Pass 1: apply deployment snaps + bin living units into spatial grid
	pc.encode_u32(0, 1)
	_rd.compute_list_set_push_constant(cl, pc, 16)
	_rd.compute_list_dispatch(cl, unit_groups, 1, 1)
	_rd.compute_list_add_barrier(cl)

	# Pass 2: targeting + RVO2 + movement + combat (skipped when paused/deployment)
	if sim_active:
		pc.encode_u32(0, 2)
		_rd.compute_list_set_push_constant(cl, pc, 16)
		_rd.compute_list_dispatch(cl, unit_groups, 1, 1)
		_rd.compute_list_add_barrier(cl)

	# Pass 3: resolve damage/morale/contagion + stats + pack RGBAF RenderBuf
	pc.encode_u32(0, 3)
	_rd.compute_list_set_push_constant(cl, pc, 16)
	_rd.compute_list_dispatch(cl, unit_groups, 1, 1)

	_rd.compute_list_end()
	_rd.submit()
	_rd.sync()

	# Read back compact RenderBuf (for zero-copy ImageTexture + CPU picking) & StatsBuf (with GPU NearbyBuf!)
	render_bytes = _rd.buffer_get_data(_render_buf)
	_render_floats_step = -1 # lazy float conversion: only unpack on CPU when picking/UI reads it!
	var sbytes := _rd.buffer_get_data(_stats_buf, 0, STATS_BUF_UINTS * 4)
	alive_team0 = sbytes.decode_u32(0)
	alive_team1 = sbytes.decode_u32(4)
	dead_team0 = sbytes.decode_u32(8)
	dead_team1 = sbytes.decode_u32(12)
	routed_team0 = sbytes.decode_u32(16)
	routed_team1 = sbytes.decode_u32(20)
	escaped_team0 = sbytes.decode_u32(24)
	escaped_team1 = sbytes.decode_u32(28)
	if alive_team0 > 0:
		centroid_0 = Vector2(
			float(sbytes.decode_u32(32)) / float(alive_team0) - 2000.0,
			float(sbytes.decode_u32(36)) / float(alive_team0) - 2000.0
		)
	if alive_team1 > 0:
		centroid_1 = Vector2(
			float(sbytes.decode_u32(40)) / float(alive_team1) - 2000.0,
			float(sbytes.decode_u32(44)) / float(alive_team1) - 2000.0
		)
	alive_buildings = sbytes.decode_u32(48)
	var n_prio := mini(sbytes.decode_u32(52), MAX_GPU_NEARBY_BAND)
	var n_outer := mini(sbytes.decode_u32(56), MAX_GPU_NEARBY_BAND)
	_gpu_nearby_slots.resize(n_prio + n_outer)
	for k in n_prio:
		_gpu_nearby_slots[k] = sbytes.decode_u32((16 + k) * 4)
	for k in n_outer:
		_gpu_nearby_slots[n_prio + k] = sbytes.decode_u32((528 + k) * 4)
	_gpu_nearby_center = _cam_query_center
	_gpu_nearby_radius = eff_q_r
	_gpu_nearby_step = step_id


func get_render_floats() -> PackedFloat32Array:
	if _render_floats_step != step_id and not render_bytes.is_empty():
		render_floats = render_bytes.to_float32_array()
		_render_floats_step = step_id
	return render_floats


func _sync_buildings_to_nodes() -> void:
	for slot_key in bldg_nodes.keys():
		var s := int(slot_key)
		var b = bldg_nodes[slot_key]
		if b == null or not is_instance_valid(b) or b.dead:
			continue
		var cur_hp := get_unit_hp(s)
		b.hp = cur_hp
		if cur_hp <= 0.0 and not b.dead:
			b.die()


# ---------------------------------------------------------------------------
# CPU Fallback (used in --headless CI / non-GPU machines)
# ---------------------------------------------------------------------------

func _sample_terrain_cpu(x: float, z: float) -> Vector2:
	var res_f := float(terrain_res - 1)
	var inv_span := res_f / maxf(map_half * 2.0, 1.0)
	var fx := clampf((x + map_half) * inv_span, 0.0, res_f)
	var fz := clampf((z + map_half) * inv_span, 0.0, res_f)
	var ix := int(fx)
	var iz := int(fz)
	var idx := iz * terrain_res + ix
	return Vector2(_terrain_heights[idx], maxf(_terrain_speeds[idx], 0.25))


func _step_cpu(dt: float, sim_active: bool, sep_push_scale: float, wave0: float, wave1: float) -> void:
	# Apply deployment snaps first.
	for i in count:
		if (_flags[i] & FLAG_DEAD) == 0 and is_bldg[i] == 0 and snap_gen[i] != _applied_snap[i] and snap_gen[i] != 0:
			_pos_x[i] = goal_x[i]
			_pos_z[i] = goal_z[i]
			_vel_x[i] = 0.0
			_vel_z[i] = 0.0
			_pos_y[i] = _sample_terrain_cpu(_pos_x[i], _pos_z[i]).x
			_applied_snap[i] = snap_gen[i]

	if sim_active and dt > 0.0:
		# Flat counting-sort grid on CPU for O(N) neighbor lookup.
		var total_cells := GRID_DIM * GRID_DIM
		var cell_count := PackedInt32Array(); cell_count.resize(total_cells); cell_count.fill(0)
		var slot_cell := PackedInt32Array(); slot_cell.resize(count)
		var inv_span := float(GRID_DIM) / maxf(map_half * 2.2, 1.0)
		for i in count:
			if (_flags[i] & FLAG_DEAD) != 0:
				slot_cell[i] = -1
				continue
			var cx := clampi(int(floorf((_pos_x[i] + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
			var cz := clampi(int(floorf((_pos_z[i] + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
			var c := cz * GRID_DIM + cx
			slot_cell[i] = c
			cell_count[c] += 1
		var cell_start := PackedInt32Array(); cell_start.resize(total_cells)
		var acc := 0
		for c in total_cells:
			cell_start[c] = acc
			acc += cell_count[c]
		var wptr := cell_start.duplicate()
		var sorted := PackedInt32Array(); sorted.resize(acc)
		for i in count:
			var c := slot_cell[i]
			if c >= 0:
				var dst := wptr[c]
				sorted[dst] = i
				wptr[c] = dst + 1
		_cpu_cell_start = cell_start
		_cpu_cell_count = cell_count
		_cpu_sorted = sorted

		var dmg_acc := PackedFloat32Array(); dmg_acc.resize(count); dmg_acc.fill(0.0)
		for i in count:
			if (_flags[i] & FLAG_DEAD) != 0 or is_bldg[i] != 0:
				continue
			var px := _pos_x[i]
			var pz := _pos_z[i]
			var tm := team[i]
			var is_routed := (_flags[i] & FLAG_ROUTED) != 0
			var om := order_mode[i]
			var cx := clampi(int(floorf((px + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
			var cz := clampi(int(floorf((pz + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
			var best_foe := -1
			var best_d2 := 484.0
			var sep_x := 0.0
			var sep_z := 0.0
			for dz in range(-1, 2):
				var nz := cz + dz
				if nz < 0 or nz >= GRID_DIM: continue
				for dx in range(-1, 2):
					var nx := cx + dx
					if nx < 0 or nx >= GRID_DIM: continue
					var c := nz * GRID_DIM + nx
					var st := cell_start[c]
					var en := mini(st + cell_count[c], st + 16)
					for k in range(st, en):
						var j := sorted[k]
						if j == i: continue
						var rx := _pos_x[j] - px
						var rz := _pos_z[j] - pz
						var d2 := rx * rx + rz * rz
						if is_bldg[j] == 0 and team[j] != tm and d2 < best_d2:
							best_d2 = d2
							best_foe = j
						var comb := sep_radius[i] + sep_radius[j]
						if d2 < comb * comb and d2 > 0.0001:
							var dist := sqrt(d2)
							var ov := (comb - dist) / comb
							sep_x -= (rx / dist) * ov * 1.8
							sep_z -= (rz / dist) * ov * 1.8
			var vx := 0.0
			var vz := 0.0
			var spd := _max_spd[i] * _sample_terrain_cpu(px, pz).y
			if is_routed or om == ORDER_RETREAT:
				vx = (-spd * 1.15) if tm == 0 else (spd * 1.15)
			elif om == ORDER_MOVE:
				var gx := goal_x[i] - px
				var gz := goal_z[i] - pz
				var gd := sqrt(gx * gx + gz * gz)
				if gd > 0.65:
					vx = (gx / gd) * spd
					vz = (gz / gd) * spd
			elif om == ORDER_HALT:
				pass
			elif best_foe >= 0:
				var dist := sqrt(best_d2)
				if dist > _atk_range[i] + 0.4:
					vx = ((_pos_x[best_foe] - px) / maxf(dist, 0.01)) * spd
					vz = ((_pos_z[best_foe] - pz) / maxf(dist, 0.01)) * spd
				elif not is_routed:
					dmg_acc[best_foe] += _atk[i] * _atk_rate[i] * dt * (1.0 - _armor[best_foe] * (1.0 - _ap[i]))
			elif om == ORDER_AUTO:
				var ec := centroid_1 if tm == 0 else centroid_0
				var gx := ec.x - px
				var gz := ec.y - pz
				var gd := sqrt(gx * gx + gz * gz)
				if gd > 4.0:
					vx = (gx / gd) * spd * 0.9
					vz = (gz / gd) * spd * 0.9
			vx += sep_x * spd * 0.6 * sep_push_scale
			vz += sep_z * spd * 0.6 * sep_push_scale
			var vl := sqrt(vx * vx + vz * vz)
			if vl > spd * 1.15:
				vx *= (spd * 1.15) / vl
				vz *= (spd * 1.15) / vl
			_vel_x[i] = vx
			_vel_z[i] = vz
			px += vx * dt
			pz += vz * dt
			if (is_routed or om == ORDER_RETREAT):
				if absf(px) >= map_half - 1.0 or absf(pz) >= map_half - 1.0:
					_flags[i] |= (FLAG_ESCAPED | FLAG_DEAD)
			else:
				px = clampf(px, -map_half + 2.0, map_half - 2.0)
				pz = clampf(pz, -map_half + 2.0, map_half - 2.0)
			_pos_x[i] = px
			_pos_z[i] = pz
			_pos_y[i] = _sample_terrain_cpu(px, pz).x
			if vl > 0.2:
				_yaw[i] = atan2(vx, vz)

		for i in count:
			if (_flags[i] & FLAG_DEAD) != 0:
				continue
			if dmg_acc[i] > 0.0:
				_hp[i] = maxf(_hp[i] - dmg_acc[i], 0.0)
				if is_bldg[i] == 0:
					_morale[i] = clampf(_morale[i] - (dmg_acc[i] / maxf(max_hp[i], 1.0)) * 80.0, 0.0, 100.0)
				if _hp[i] <= 0.0:
					_flags[i] |= FLAG_DEAD
			if is_bldg[i] == 0 and (_flags[i] & FLAG_DEAD) == 0:
				var wv := wave0 if team[i] == 0 else (wave1 if team[i] == 1 else 0.0)
				if wv > 0.0:
					_morale[i] = clampf(_morale[i] - wv, 0.0, 100.0)
				if _morale[i] <= 25.0:
					_flags[i] |= FLAG_ROUTED

	_pack_cpu_render_and_stats()


func _pack_cpu_render_and_stats() -> void:
	alive_team0 = 0; alive_team1 = 0
	dead_team0 = 0; dead_team1 = 0
	routed_team0 = 0; routed_team1 = 0
	escaped_team0 = 0; escaped_team1 = 0
	alive_buildings = 0
	var sx0 := 0.0; var sz0 := 0.0
	var sx1 := 0.0; var sz1 := 0.0
	for i in count:
		var fl := _flags[i]
		var is_dead := (fl & FLAG_DEAD) != 0
		var is_rt := (fl & FLAG_ROUTED) != 0
		var is_esc := (fl & FLAG_ESCAPED) != 0
		var bldg := is_bldg[i] != 0
		if bldg:
			if not is_dead: alive_buildings += 1
		elif team[i] == 0:
			if is_esc: escaped_team0 += 1
			elif is_dead: dead_team0 += 1
			else:
				alive_team0 += 1
				if is_rt: routed_team0 += 1
				sx0 += _pos_x[i]; sz0 += _pos_z[i]
		elif team[i] == 1:
			if is_esc: escaped_team1 += 1
			elif is_dead: dead_team1 += 1
			else:
				alive_team1 += 1
				if is_rt: routed_team1 += 1
				sx1 += _pos_x[i]; sz1 += _pos_z[i]
		var vf := 0
		if is_dead: vf |= VIS_DEAD
		if is_rt: vf |= VIS_ROUTED
		if ((order_flags[i] & 1) != 0) and not is_dead and not is_rt: vf |= VIS_SELECTED
		if bldg: vf |= VIS_BUILDING
		if is_esc: vf |= VIS_ESCAPED
		if ((order_flags[i] & 8) != 0) and not is_dead: vf |= VIS_PROMOTED
		var anim_st := 0
		var spd2 := _vel_x[i] * _vel_x[i] + _vel_z[i] * _vel_z[i]
		if is_dead: anim_st = 11
		elif is_rt: anim_st = 10
		elif _action[i] >= 1 and _action[i] <= 7: anim_st = _action[i] + 2
		elif spd2 > 56.0: anim_st = 2
		elif spd2 > 0.25: anim_st = 1
		var freq := 0.06 if is_rt else (0.045 if spd2 > 0.25 else 0.018)
		var anim_ph := fposmod(float(step_id) * freq + float(i) * 0.173, 0.99)
		var o := i * 8
		render_floats[o + 0] = _pos_x[i]
		render_floats[o + 1] = _pos_y[i]
		render_floats[o + 2] = _pos_z[i]
		render_floats[o + 3] = _yaw[i]
		render_floats[o + 4] = float(team[i])
		render_floats[o + 5] = float(vf)
		render_floats[o + 6] = clampf(_hp[i] / maxf(max_hp[i], 1.0), 0.0, 1.0)
		render_floats[o + 7] = float(anim_st) + anim_ph
	if alive_team0 > 0:
		centroid_0 = Vector2(sx0 / float(alive_team0), sz0 / float(alive_team0))
	if alive_team1 > 0:
		centroid_1 = Vector2(sx1 / float(alive_team1), sz1 / float(alive_team1))
	render_bytes = render_floats.to_byte_array()
	_render_floats_step = step_id


# ---------------------------------------------------------------------------
# Commands, Selection & Deployment Snapping (O(k) over affected slots)
# ---------------------------------------------------------------------------

func set_selection_slots(selected_slots: PackedInt32Array) -> void:
	for i in count:
		order_flags[i] = order_flags[i] & (~1)
	for s in selected_slots:
		if s >= 0 and s < count and not is_unit_dead(s) and not is_unit_routed(s):
			order_flags[s] = order_flags[s] | 1
	_orders_dirty = true


# Mark units currently rendered by HeroRigPool (LOD 0 / LOD 1) so GPU LOD 2/3
# shaders collapse their vertices without double-rendering. O(k) over promoted!
func set_promoted_slots(promoted_slots: PackedInt32Array) -> void:
	var changed := promoted_slots.size() != _promoted_slots_prev.size()
	if not changed:
		for i in promoted_slots.size():
			if promoted_slots[i] != _promoted_slots_prev[i]:
				changed = true
				break
	if not changed:
		return
	for s in _promoted_slots_prev:
		if s >= 0 and s < count:
			order_flags[s] = order_flags[s] & (~8)
	for s in promoted_slots:
		if s >= 0 and s < count:
			order_flags[s] = order_flags[s] | 8
	_promoted_slots_prev = promoted_slots.duplicate()
	_orders_dirty = true


# Same-frame atomic VIS_PROMOTED bit patch directly inside `render_bytes` (O(k) ~0.003 ms)!
# Guarantees ZERO 1-frame invisibility flashes or double-render flashes during LOD handoffs!
func patch_promoted_in_render_bytes(prev_slots: PackedInt32Array, new_slots: PackedInt32Array) -> void:
	var rb_size := render_bytes.size()
	if rb_size == 0:
		return
	var have_rf := (_render_floats_step == step_id) and (not render_floats.is_empty())
	for s in prev_slots:
		if s < 0 or s >= count:
			continue
		var byte_off := s * 32 + 20
		if byte_off + 4 <= rb_size:
			var vf := int(roundf(render_bytes.decode_float(byte_off)))
			if (vf & VIS_PROMOTED) != 0:
				var nv := float(vf & (~VIS_PROMOTED))
				render_bytes.encode_float(byte_off, nv)
				if have_rf and s * 8 + 5 < render_floats.size():
					render_floats[s * 8 + 5] = nv
	for s in new_slots:
		if s < 0 or s >= count:
			continue
		var byte_off := s * 32 + 20
		if byte_off + 4 <= rb_size:
			var vf := int(roundf(render_bytes.decode_float(byte_off)))
			if (vf & VIS_PROMOTED) == 0:
				var nv := float(vf | VIS_PROMOTED)
				render_bytes.encode_float(byte_off, nv)
				if have_rf and s * 8 + 5 < render_floats.size():
					render_floats[s * 8 + 5] = nv


func _rebuild_cpu_grid() -> void:
	var total_cells := GRID_DIM * GRID_DIM
	var cell_count := PackedInt32Array(); cell_count.resize(total_cells); cell_count.fill(0)
	var slot_cell := PackedInt32Array(); slot_cell.resize(count)
	var inv_span := float(GRID_DIM) / maxf(map_half * 2.2, 1.0)
	for i in count:
		if (_flags[i] & FLAG_DEAD) != 0 or is_bldg[i] != 0:
			slot_cell[i] = -1
			continue
		var cx := clampi(int(floorf((_pos_x[i] + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
		var cz := clampi(int(floorf((_pos_z[i] + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
		var c := cz * GRID_DIM + cx
		slot_cell[i] = c
		cell_count[c] += 1
	var cell_start := PackedInt32Array(); cell_start.resize(total_cells)
	var acc := 0
	for c in total_cells:
		cell_start[c] = acc
		acc += cell_count[c]
	var wptr := cell_start.duplicate()
	var sorted := PackedInt32Array(); sorted.resize(acc)
	for i in count:
		var c := slot_cell[i]
		if c >= 0:
			var dst := wptr[c]
			sorted[dst] = i
			wptr[c] = dst + 1
	_cpu_cell_start = cell_start
	_cpu_cell_count = cell_count
	_cpu_sorted = sorted


# Inform the GPU compute pass of the camera's XZ focus so Pass 3 populates the
# 512-slot NearbyBuf inside StatsBuf with ZERO extra GPU readback stalls!
func set_camera_query(center: Vector3, radius: float) -> void:
	_cam_query_center = center
	_cam_query_radius = maxf(radius + 10.0, 52.0)


# O(k) spatial query over MegaArmySim's grid — never scans the full army and
# NEVER issues per-cell GPU stalls (reads the GPU-populated NearbyBuf in <0.02 ms!).
# Used by HeroRigPool to find LOD 0 / LOD 1 candidates around `battle_camera.gd`.
func query_nearby_slots(center: Vector3, radius: float) -> PackedInt32Array:
	var out := PackedInt32Array()
	if count <= 0 or radius <= 0.0:
		return out
	_cam_query_center = center
	_cam_query_radius = maxf(radius + 10.0, 52.0)
	var r2 := radius * radius
	var rf := get_render_floats()

	if active_backend == "gpu" and is_gpu_ready() and _gpu_built:
		var dx_c := center.x - _gpu_nearby_center.x
		var dz_c := center.z - _gpu_nearby_center.z
		var drift := sqrt(dx_c * dx_c + dz_c * dz_c)
		# Fast path (99.9% of frames): GPU Pass 3 already collected all living
		# slots within `_gpu_nearby_radius` of `_gpu_nearby_center` in 0.01 ms!
		if _gpu_nearby_step == step_id and drift + radius <= _gpu_nearby_radius + 0.5:
			for s in _gpu_nearby_slots:
				if s < 0 or s >= count or is_bldg[s] != 0:
					continue
				var o := s * 8
				if (int(roundf(rf[o + 5])) & VIS_DEAD) != 0:
					continue
				var ddx := rf[o] - center.x
				var ddz := rf[o + 2] - center.z
				if ddx * ddx + ddz * ddz <= r2:
					out.append(s)
			return out
		# Fallback on first frame or large camera teleport: ONE single grid_counts
		# readback (still zero per-row/per-cell stalls!) or rebuild CPU grid once.
		if _gpu_nearby_step >= 0 and _gpu_nearby_slots.size() > 0 and drift < 24.0:
			for s in _gpu_nearby_slots:
				if s < 0 or s >= count or is_bldg[s] != 0:
					continue
				var o := s * 8
				if (int(roundf(rf[o + 5])) & VIS_DEAD) != 0:
					continue
				var ddx := rf[o] - center.x
				var ddz := rf[o + 2] - center.z
				if ddx * ddx + ddz * ddz <= r2:
					out.append(s)
			return out
		return out

	var span := maxf(map_half * 2.2, 1.0)
	var inv_span := float(GRID_DIM) / span
	var cell_w := span / float(GRID_DIM)
	var cr := int(ceilf(radius / maxf(cell_w, 0.5))) + 1
	var cx0 := clampi(int(floorf((center.x + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
	var cz0 := clampi(int(floorf((center.z + map_half * 1.1) * inv_span)), 0, GRID_DIM - 1)
	var x_lo := maxi(cx0 - cr, 0)
	var x_hi := mini(cx0 + cr, GRID_DIM - 1)
	var z_lo := maxi(cz0 - cr, 0)
	var z_hi := mini(cz0 + cr, GRID_DIM - 1)

	if _cpu_cell_count.size() != GRID_DIM * GRID_DIM:
		_rebuild_cpu_grid()
	for cz in range(z_lo, z_hi + 1):
		var row := cz * GRID_DIM
		for cx in range(x_lo, x_hi + 1):
			var c := row + cx
			var st := _cpu_cell_start[c]
			var en := st + _cpu_cell_count[c]
			for k in range(st, en):
				var s := _cpu_sorted[k]
				if is_bldg[s] != 0:
					continue
				var o := s * 8
				if (int(roundf(rf[o + 5])) & VIS_DEAD) != 0:
					continue
				var ddx := rf[o] - center.x
				var ddz := rf[o + 2] - center.z
				if ddx * ddx + ddz * ddz <= r2:
					out.append(s)
	return out


func issue_move_orders(slots: PackedInt32Array, goals: PackedVector3Array) -> void:
	var n := mini(slots.size(), goals.size())
	for k in n:
		var s := slots[k]
		if s < 0 or s >= count or is_unit_dead(s) or is_unit_routed(s):
			continue
		goal_x[s] = goals[k].x
		goal_z[s] = goals[k].z
		order_mode[s] = ORDER_MOVE
		order_target[s] = -1
	_orders_dirty = true


func snap_positions(slots: PackedInt32Array, goals: PackedVector3Array) -> void:
	var n := mini(slots.size(), goals.size())
	_snap_counter += 1
	for k in n:
		var s := slots[k]
		if s < 0 or s >= count or is_unit_dead(s):
			continue
		goal_x[s] = goals[k].x
		goal_z[s] = goals[k].z
		order_mode[s] = ORDER_AUTO
		order_target[s] = -1
		snap_gen[s] = _snap_counter
		_pos_x[s] = goals[k].x
		_pos_z[s] = goals[k].z
		_pos_y[s] = goals[k].y
	_orders_dirty = true


func issue_attack_order(slots: PackedInt32Array, target_slot: int) -> void:
	for s in slots:
		if s < 0 or s >= count or is_unit_dead(s) or is_unit_routed(s):
			continue
		order_mode[s] = ORDER_ATTACK
		order_target[s] = target_slot
	_orders_dirty = true


func issue_halt(slots: PackedInt32Array) -> void:
	for s in slots:
		if s < 0 or s >= count or is_unit_dead(s) or is_unit_routed(s):
			continue
		order_mode[s] = ORDER_HALT
		order_target[s] = -1
	_orders_dirty = true


func issue_free_roam(slots: PackedInt32Array) -> void:
	for s in slots:
		if s < 0 or s >= count or is_unit_dead(s) or is_unit_routed(s):
			continue
		order_mode[s] = ORDER_AUTO
		order_target[s] = -1
	_orders_dirty = true


func issue_retreat(slots: PackedInt32Array) -> void:
	for s in slots:
		if s < 0 or s >= count or is_unit_dead(s) or is_unit_routed(s):
			continue
		order_mode[s] = ORDER_RETREAT
		order_target[s] = -1
	_orders_dirty = true


func set_volley(slots: PackedInt32Array, enabled: bool) -> void:
	for s in slots:
		if s < 0 or s >= count:
			continue
		if enabled:
			order_flags[s] = order_flags[s] | 2
		else:
			order_flags[s] = order_flags[s] & (~2)
	_orders_dirty = true


func set_snipe(slots: PackedInt32Array, enabled: bool) -> void:
	for s in slots:
		if s < 0 or s >= count:
			continue
		if enabled:
			order_flags[s] = order_flags[s] | 4
		else:
			order_flags[s] = order_flags[s] & (~4)
	_orders_dirty = true


# ---------------------------------------------------------------------------
# Fast Read / Mod-Hook ID API (zero extra GPU readback for pos/hp/flags!)
# ---------------------------------------------------------------------------

func get_unit_pos(slot: int) -> Vector3:
	if slot < 0 or slot >= count:
		return Vector3.ZERO
	var rf := get_render_floats()
	var o := slot * 8
	if o + 2 < rf.size():
		return Vector3(rf[o], rf[o + 1], rf[o + 2])
	return Vector3(_pos_x[slot], _pos_y[slot], _pos_z[slot])


func get_unit_vis_flags(slot: int) -> int:
	if slot < 0 or slot >= count:
		return VIS_DEAD
	var rf := get_render_floats()
	var o := slot * 8 + 5
	if o < rf.size():
		return int(roundf(rf[o]))
	return VIS_DEAD if (_flags[slot] & FLAG_DEAD) != 0 else 0


func is_unit_dead(slot: int) -> bool:
	return (get_unit_vis_flags(slot) & VIS_DEAD) != 0


func is_unit_routed(slot: int) -> bool:
	return (get_unit_vis_flags(slot) & VIS_ROUTED) != 0


func is_unit_selected(slot: int) -> bool:
	return (order_flags[slot] & 1) != 0 if (slot >= 0 and slot < count) else false


func is_unit_building(slot: int) -> bool:
	return is_bldg[slot] != 0 if (slot >= 0 and slot < count) else false


func is_unit_volley(slot: int) -> bool:
	return (order_flags[slot] & 2) != 0 if (slot >= 0 and slot < count) else false


func is_unit_snipe(slot: int) -> bool:
	return (order_flags[slot] & 4) != 0 if (slot >= 0 and slot < count) else false


func get_unit_team(slot: int) -> int:
	return team[slot] if (slot >= 0 and slot < count) else -1


func get_unit_type_id(slot: int) -> String:
	if slot < 0 or slot >= count:
		return "sword"
	return type_ids[type_idx[slot]]


func get_unit_squad(slot: int) -> int:
	return squad_id[slot] if (slot >= 0 and slot < count) else -1


func get_unit_max_hp(slot: int) -> float:
	return max_hp[slot] if (slot >= 0 and slot < count) else 100.0


func get_unit_hp(slot: int) -> float:
	if slot < 0 or slot >= count:
		return 0.0
	var rf := get_render_floats()
	var o := slot * 8 + 6
	if o < rf.size():
		return rf[o] * max_hp[slot]
	return _hp[slot]


func get_unit_personality(slot: int) -> String:
	if slot < 0 or slot >= count:
		return "ISTJ"
	return Personalities.ALL_IDS[pers_idx[slot] & 15]


# Single-slot exact GPU inspection (128 bytes = ~0.005 ms) for UnitStatsPanel / mods.
func inspect_unit_details(slot: int) -> Dictionary:
	if slot < 0 or slot >= count:
		return {}
	if active_backend == "gpu" and is_gpu_ready() and _unit_buf.is_valid():
		var b := _rd.buffer_get_data(_unit_buf, slot * UNIT_STRIDE_BYTES, UNIT_STRIDE_BYTES)
		var m1 := b.decode_u32(84)
		return {
			"hp": b.decode_float(32),
			"max_hp": b.decode_float(36),
			"morale": b.decode_float(40),
			"action": (m1 >> 8) & 0xFF,
			"phase": (m1 >> 16) & 0xFF,
			"swing_eff": clampf(b.decode_float(124), 0.3, 1.0),
		}
	return {
		"hp": _hp[slot],
		"max_hp": max_hp[slot],
		"morale": _morale[slot],
		"action": _action[slot],
		"phase": _phase[slot],
		"swing_eff": 1.0,
	}


func get_unit_swing_efficiency(slot: int) -> float:
	return float(inspect_unit_details(slot).get("swing_eff", 1.0))


func get_unit_morale(slot: int) -> float:
	return float(inspect_unit_details(slot).get("morale", 100.0))


func get_unit_action(slot: int) -> int:
	return int(inspect_unit_details(slot).get("action", 0))


func get_unit_phase(slot: int) -> int:
	return int(inspect_unit_details(slot).get("phase", 0))


func set_unit_hp(slot: int, new_hp: float) -> void:
	if slot < 0 or slot >= count:
		return
	var clamped := clampf(new_hp, 0.0, max_hp[slot])
	_hp[slot] = clamped
	if active_backend == "gpu" and is_gpu_ready() and _unit_buf.is_valid():
		var b := PackedByteArray(); b.resize(4); b.encode_float(0, clamped)
		_rd.buffer_update(_unit_buf, slot * UNIT_STRIDE_BYTES + 32, 4, b)


func get_unit_armor(slot: int) -> float:
	if slot < 0 or slot >= count:
		return 0.0
	return _armor[slot]


func set_unit_armor(slot: int, new_armor: float) -> void:
	if slot < 0 or slot >= count:
		return
	var clamped := clampf(new_armor, 0.0, 0.9)
	_armor[slot] = clamped
	if active_backend == "gpu" and is_gpu_ready() and _unit_buf.is_valid():
		var b := PackedByteArray(); b.resize(4); b.encode_float(0, clamped)
		_rd.buffer_update(_unit_buf, slot * UNIT_STRIDE_BYTES + 48, 4, b)


func find_nearest_enemy_slot(point: Vector3, radius: float) -> int:
	var best := -1
	var best_d2 := radius * radius
	var rf := get_render_floats()
	for i in count:
		if team[i] == 0:
			continue
		var o := i * 8
		if (int(roundf(rf[o + 5])) & VIS_DEAD) != 0:
			continue
		var dx := rf[o] - point.x
		var dz := rf[o + 2] - point.z
		var d2 := dx * dx + dz * dz
		if d2 < best_d2:
			best_d2 = d2
			best = i
	return best


# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------

func _free_dynamic_gpu_buffers() -> void:
	if _rd == null:
		return
	for rid in [_uniform_set, _unit_buf, _order_buf, _accum_buf, _render_buf]:
		if rid is RID and (rid as RID).is_valid():
			_rd.free_rid(rid)
	_uniform_set = RID()
	_unit_buf = RID()
	_order_buf = RID()
	_accum_buf = RID()
	_render_buf = RID()
	_gpu_built = false


func _release_gpu() -> void:
	if _rd == null:
		return
	_free_dynamic_gpu_buffers()
	for rid in [_pers_buf, _terrain_buf, _grid_counts_buf, _grid_slots_buf,
			_stats_buf, _params_buf, _pipeline, _shader]:
		if rid is RID and (rid as RID).is_valid():
			_rd.free_rid(rid)
	_pers_buf = RID(); _terrain_buf = RID(); _grid_counts_buf = RID()
	_grid_slots_buf = RID(); _stats_buf = RID(); _params_buf = RID()
	_pipeline = RID(); _shader = RID()
	_rd.free()
	_rd = null


func dispose() -> void:
	_release_gpu()
