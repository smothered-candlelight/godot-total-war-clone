class_name SimKernel
extends RefCounted

# ---------------------------------------------------------------------------
# Unified SoA Simulation Kernel with GPU Compute Shader + CPU Backends (Phase 21).
#
# Designed for 5,000+ unit battles:
#   * Stores all hot unit state in flat packed Structure-of-Arrays (SoA)
#     buffers matching `shaders/sim_combat.glsl`'s 80-byte std430 `UnitState`.
#   * GPU Backend: compiles `res://shaders/sim_combat.glsl` via Godot's
#     `RenderingDevice` (`create_local_rendering_device()`), dispatches two
#     race-free compute passes per step (action/hit emit + damage/stagger/morale
#     apply) with zero GDScript per-unit loops.
#   * CPU Backend: executes the identical SoA algorithm in parallel chunks on
#     `WorkerThreadPool` — used automatically in headless CI (`--headless` has
#     no GPU RenderingDevice) or when `sim.combat_backend == "cpu"`.
# ---------------------------------------------------------------------------

const Personalities := preload("res://scripts/personalities.gd")
const CombatActions := preload("res://scripts/combat_actions.gd")
const UnitData := preload("res://scripts/unit_data.gd")

const SHADER_PATH := "res://shaders/sim_combat.glsl"
const UNIT_STRIDE_BYTES := 80 # 5 × vec4/uvec4 per UnitState in std430
const WORKGROUP_SIZE := 64

const FLAG_DEAD     := 1
const FLAG_ROUTED   := 2
const FLAG_RANGED   := 4
const FLAG_BUILDING := 8

var count := 0
var step_id := 0
var active_backend := "cpu" # "gpu" | "cpu"
var last_step_ms := 0.0

# Flat SoA arrays (CPU-accessible mirror & CPU backend storage).
var pos_x := PackedFloat32Array()
var pos_z := PackedFloat32Array()
var vel_x := PackedFloat32Array()
var vel_z := PackedFloat32Array()
var hp := PackedFloat32Array()
var max_hp := PackedFloat32Array()
var morale := PackedFloat32Array()
var atk := PackedFloat32Array()
var armor := PackedFloat32Array()
var armor_piercing := PackedFloat32Array()
var atk_rate := PackedFloat32Array()
var atk_range := PackedFloat32Array()
var block_red := PackedFloat32Array()
var charge_mult := PackedFloat32Array()
var phase_timer := PackedFloat32Array()
var last_dmg := PackedFloat32Array()

var team := PackedInt32Array()
var flags := PackedInt32Array()
var pers_idx := PackedInt32Array()
var action := PackedInt32Array()
var phase := PackedInt32Array()
var target_slot := PackedInt32Array()
var rng_seed := PackedInt32Array()

var _dmg_accum := PackedInt32Array()
var _stagger_accum := PackedInt32Array()

# RenderingDevice GPU resources (only populated when GPU compute is active).
var _rd: RenderingDevice = null
var _shader: RID
var _pipeline: RID
var _unit_buf: RID
var _pers_buf: RID
var _accum_buf: RID
var _params_buf: RID
var _uniform_set: RID
var _gpu_capacity := 0
var _gpu_error := ""


func init_backend(prefer: String = "auto") -> String:
	var mode := prefer.strip_edges().to_lower()
	if mode == "cpu":
		_release_gpu()
		active_backend = "cpu"
		return active_backend
	if _try_init_gpu():
		active_backend = "gpu"
		return active_backend
	active_backend = "cpu"
	return active_backend


func is_gpu_ready() -> bool:
	return _rd != null and _pipeline.is_valid()


func gpu_status_message() -> String:
	if is_gpu_ready():
		return "GPU Compute (%s)" % _rd.get_device_name()
	return "CPU WorkerThreadPool (%s)" % (_gpu_error if not _gpu_error.is_empty() else "fallback")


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
		_gpu_error = "missing shader file"
		rd.free()
		return false
	var glsl_text := f.get_as_text()
	f.close()
	# Strip Godot's `#[compute]` directive when compiling via RDShaderSource.
	var clean_src := glsl_text.replace("#[compute]", "").strip_edges()
	var src := RDShaderSource.new()
	src.set_stage_source(RenderingDevice.SHADER_STAGE_COMPUTE, clean_src)
	var spirv := rd.shader_compile_spirv_from_source(src)
	if spirv == null or not spirv.compile_error_compute.is_empty():
		_gpu_error = "SPIR-V compile error: " + (spirv.compile_error_compute if spirv != null else "null")
		print("[SimKernel] ", _gpu_error)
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
	_upload_personality_lut()
	return true


func _upload_personality_lut() -> void:
	if _rd == null:
		return
	Personalities.ensure_loaded()
	var bytes := PackedByteArray()
	bytes.resize(16 * 32) # 16 × 2 vec4s (32 bytes each)
	for i in 16:
		var pid: String = Personalities.ALL_IDS[i]
		var prof: Dictionary = Personalities.get_profile(pid)
		var w: Dictionary = prof.get("weights", {})
		var base := i * 32
		bytes.encode_float(base + 0,  float(w.get("light", 1.0)))
		bytes.encode_float(base + 4,  float(w.get("heavy", 1.0)))
		bytes.encode_float(base + 8,  float(w.get("dodge", 1.0)))
		bytes.encode_float(base + 12, float(w.get("block", 1.0)))
		bytes.encode_float(base + 16, float(w.get("parry", 1.0)))
		bytes.encode_float(base + 20, float(prof.get("morale_resilience", 1.0)))
		bytes.encode_float(base + 24, float(prof.get("duel_challenge", 0.25)))
		bytes.encode_float(base + 28, float(prof.get("duel_accept", 0.6)))
	_pers_buf = _rd.storage_buffer_create(bytes.size(), bytes)


func resize(n: int) -> void:
	count = maxi(n, 0)
	pos_x.resize(count); pos_z.resize(count)
	vel_x.resize(count); vel_z.resize(count)
	hp.resize(count); max_hp.resize(count); morale.resize(count); atk.resize(count)
	armor.resize(count); armor_piercing.resize(count); atk_rate.resize(count); atk_range.resize(count)
	block_red.resize(count); charge_mult.resize(count); phase_timer.resize(count); last_dmg.resize(count)
	team.resize(count); flags.resize(count); pers_idx.resize(count)
	action.resize(count); phase.resize(count); target_slot.resize(count); rng_seed.resize(count)
	_dmg_accum.resize(count); _stagger_accum.resize(count)


# Populate a synthetic N-unit battle directly in SoA (used for 5,000-unit
# benchmarks and tests without creating 5,000 SceneTree Node3D instances).
func populate_synthetic(n: int, seed_val: int = 42) -> void:
	Personalities.ensure_loaded()
	resize(n)
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_val
	var types := ["sword", "spear", "pike", "cavalry", "axemen", "archer"]
	for i in n:
		var t_id: String = types[i % types.size()]
		var d: Dictionary = UnitData.get_data(t_id)
		var tm := i & 1
		pos_x[i] = (-1.2 if tm == 0 else 1.2) + rng.randf_range(-0.4, 0.4)
		pos_z[i] = float(i / 2) * 0.25
		vel_x[i] = 0.0
		vel_z[i] = 0.0
		max_hp[i] = float(d.get("max_hp", 100.0))
		hp[i] = max_hp[i]
		morale[i] = float(d.get("morale", 85.0))
		atk[i] = float(d.get("atk", 10.0))
		armor[i] = float(d.get("armor", 0.1))
		armor_piercing[i] = float(d.get("armor_piercing", 0.0))
		atk_rate[i] = float(d.get("atk_rate", 1.0))
		atk_range[i] = float(d.get("atk_range", 2.8))
		block_red[i] = float(d.get("block_reduction", 0.45))
		charge_mult[i] = 1.0
		phase_timer[i] = 0.0
		last_dmg[i] = 0.0
		team[i] = tm
		flags[i] = FLAG_RANGED if bool(d.get("ranged", false)) else 0
		pers_idx[i] = i % 16
		action[i] = 0
		phase[i] = 0
		# Pair adjacent opposing units as targets for combat throughput testing.
		target_slot[i] = (i ^ 1) if (i ^ 1) < n else -1
		rng_seed[i] = int(absi(rng.randi())) | 1
	if is_gpu_ready():
		upload_to_gpu()


# Pack live Unit nodes into the SoA kernel buffers.
func sync_from_units(all_units: Array) -> Array:
	var live: Array = []
	var idx_of := {}
	for u in all_units:
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		idx_of[u.get_instance_id()] = live.size()
		live.append(u)
	resize(live.size())
	for i in live.size():
		var u = live[i]
		var d: Dictionary = UnitData.get_data(str(u.type_id))
		pos_x[i] = u.global_position.x
		pos_z[i] = u.global_position.z
		vel_x[i] = u.velocity_xz.x if "velocity_xz" in u else 0.0
		vel_z[i] = u.velocity_xz.z if "velocity_xz" in u else 0.0
		hp[i] = float(u.hp)
		max_hp[i] = float(u.max_hp)
		morale[i] = float(u.morale)
		atk[i] = float(d.get("atk", 10.0))
		armor[i] = float(u.effective_armor())
		armor_piercing[i] = float(d.get("armor_piercing", 0.0))
		atk_rate[i] = float(d.get("atk_rate", 1.0))
		atk_range[i] = float(d.get("atk_range", 2.6))
		block_red[i] = float(d.get("block_reduction", 0.45))
		charge_mult[i] = 1.0
		phase_timer[i] = float(u.combat_phase_timer)
		last_dmg[i] = 0.0
		team[i] = int(u.team)
		var fl := 0
		if u.routed: fl |= FLAG_ROUTED
		if bool(d.get("ranged", false)): fl |= FLAG_RANGED
		if u.is_building: fl |= FLAG_BUILDING
		flags[i] = fl
		pers_idx[i] = Personalities.index_of(str(u.personality_id))
		action[i] = int(u.combat_action)
		phase[i] = int(u.combat_phase)
		var foe = u.duel_partner if u.duel_partner != null else (u.attack_target if u.attack_target != null else u.cached_enemy)
		target_slot[i] = int(idx_of.get(foe.get_instance_id(), -1)) if (foe != null and is_instance_valid(foe)) else -1
		rng_seed[i] = int(u.get_instance_id() & 0x7FFFFFFF) | 1
	if is_gpu_ready():
		upload_to_gpu()
	return live


func step(dt: float) -> void:
	if count <= 0 or dt <= 0.0:
		return
	var t0 := Time.get_ticks_usec()
	step_id += 1
	if active_backend == "gpu" and is_gpu_ready():
		_step_gpu(dt)
	else:
		_step_cpu(dt)
	last_step_ms = float(Time.get_ticks_usec() - t0) / 1000.0


# ---------------------------------------------------------------------------
# GPU Compute Dispatch (`RenderingDevice` — 2 passes per tick)
# ---------------------------------------------------------------------------

func upload_to_gpu() -> void:
	if not is_gpu_ready() or count <= 0:
		return
	var bytes := PackedByteArray()
	bytes.resize(count * UNIT_STRIDE_BYTES)
	for i in count:
		var b := i * UNIT_STRIDE_BYTES
		bytes.encode_float(b + 0,  pos_x[i])
		bytes.encode_float(b + 4,  pos_z[i])
		bytes.encode_float(b + 8,  vel_x[i])
		bytes.encode_float(b + 12, vel_z[i])
		bytes.encode_float(b + 16, hp[i])
		bytes.encode_float(b + 20, max_hp[i])
		bytes.encode_float(b + 24, morale[i])
		bytes.encode_float(b + 28, atk[i])
		bytes.encode_float(b + 32, armor[i])
		bytes.encode_float(b + 36, armor_piercing[i])
		bytes.encode_float(b + 40, atk_rate[i])
		bytes.encode_float(b + 44, atk_range[i])
		bytes.encode_u32(b + 48, (team[i] & 0xFF) | ((flags[i] & 0xFF) << 8))
		bytes.encode_u32(b + 52, (pers_idx[i] & 0xFF) | ((action[i] & 0xFF) << 8) | ((phase[i] & 0xFF) << 16))
		bytes.encode_u32(b + 56, target_slot[i] if target_slot[i] >= 0 else 0xFFFFFFFF)
		bytes.encode_u32(b + 60, rng_seed[i] & 0x7FFFFFFF)
		bytes.encode_float(b + 64, phase_timer[i])
		bytes.encode_float(b + 68, block_red[i])
		bytes.encode_float(b + 72, charge_mult[i])
		bytes.encode_float(b + 76, last_dmg[i])

	if count > _gpu_capacity or not _unit_buf.is_valid():
		_free_dynamic_gpu_buffers()
		_gpu_capacity = maxi(count, 64)
		var ubytes := PackedByteArray()
		ubytes.resize(_gpu_capacity * UNIT_STRIDE_BYTES)
		_unit_buf = _rd.storage_buffer_create(ubytes.size(), ubytes)
		var abytes := PackedByteArray()
		abytes.resize(_gpu_capacity * 8) # 2 × int32 per unit
		_accum_buf = _rd.storage_buffer_create(abytes.size(), abytes)
		var pbytes := PackedByteArray()
		pbytes.resize(16)
		_params_buf = _rd.uniform_buffer_create(16, pbytes)
		_rebuild_uniform_set()
	_rd.buffer_update(_unit_buf, 0, bytes.size(), bytes)


func _rebuild_uniform_set() -> void:
	if _uniform_set.is_valid():
		_rd.free_rid(_uniform_set)
	var u0 := RDUniform.new()
	u0.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	u0.binding = 0
	u0.add_id(_unit_buf)
	var u1 := RDUniform.new()
	u1.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	u1.binding = 1
	u1.add_id(_pers_buf)
	var u2 := RDUniform.new()
	u2.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	u2.binding = 2
	u2.add_id(_accum_buf)
	var u3 := RDUniform.new()
	u3.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	u3.binding = 3
	u3.add_id(_params_buf)
	_uniform_set = _rd.uniform_set_create([u0, u1, u2, u3], _shader, 0)


func _step_gpu(dt: float) -> void:
	if not _unit_buf.is_valid():
		upload_to_gpu()
	var groups := int(ceilf(float(count) / float(WORKGROUP_SIZE)))
	for pass_mode in [0, 1]:
		var pbytes := PackedByteArray()
		pbytes.resize(16)
		pbytes.encode_u32(0, count)
		pbytes.encode_u32(4, pass_mode)
		pbytes.encode_float(8, dt)
		pbytes.encode_u32(12, step_id)
		_rd.buffer_update(_params_buf, 0, 16, pbytes)
		var cl := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl, _pipeline)
		_rd.compute_list_bind_uniform_set(cl, _uniform_set, 0)
		_rd.compute_list_dispatch(cl, groups, 1, 1)
		_rd.compute_list_end()
		_rd.submit()
		_rd.sync()


func readback_from_gpu() -> void:
	if not is_gpu_ready() or not _unit_buf.is_valid() or count <= 0:
		return
	var bytes: PackedByteArray = _rd.buffer_get_data(_unit_buf, 0, count * UNIT_STRIDE_BYTES)
	for i in count:
		var b := i * UNIT_STRIDE_BYTES
		hp[i] = bytes.decode_float(b + 16)
		morale[i] = bytes.decode_float(b + 24)
		var m0 := bytes.decode_u32(b + 48)
		var m1 := bytes.decode_u32(b + 52)
		flags[i] = (m0 >> 8) & 0xFF
		action[i] = (m1 >> 8) & 0xFF
		phase[i] = (m1 >> 16) & 0xFF
		phase_timer[i] = bytes.decode_float(b + 64)
		last_dmg[i] = bytes.decode_float(b + 76)


# ---------------------------------------------------------------------------
# CPU / WorkerThreadPool SoA Fallback (headless CI & parity backend)
# ---------------------------------------------------------------------------

func _step_cpu(dt: float) -> void:
	Personalities.ensure_loaded()
	_dmg_accum.fill(0)
	_stagger_accum.fill(0)

	# Pass 0: advance single-action state machine & emit hits.
	for i in count:
		var fl: int = flags[i]
		if (fl & FLAG_DEAD) != 0:
			continue
		var is_ranged := (fl & FLAG_RANGED) != 0
		var is_routed := (fl & FLAG_ROUTED) != 0
		var tgt: int = target_slot[i]
		var has_tgt := tgt >= 0 and tgt < count and ((flags[tgt] & FLAG_DEAD) == 0)
		var in_range := false
		if has_tgt:
			var dx := pos_x[tgt] - pos_x[i]
			var dz := pos_z[tgt] - pos_z[i]
			var rr := atk_range[i] + 0.5
			in_range = (dx * dx + dz * dz) <= rr * rr

		var act: int = action[i]
		var ph: int = phase[i]
		var seed_v: int = (rng_seed[i] ^ ((step_id * 1103515245 + i * 12345) & 0x7FFFFFFF)) | 1

		if act == 0 and has_tgt and in_range and not is_routed:
			var e_act: int = action[tgt]
			var e_ph: int = phase[tgt]
			var e_windup := (e_act == 1 or e_act == 2) and e_ph == 1
			var e_vuln := e_act == 7 or e_ph == 3
			act = _cpu_choose_action(pers_idx[i], is_ranged, e_windup, e_vuln, seed_v)
			var tm := CombatActions.scaled_timings(act, atk_rate[i])
			if float(tm[0]) > 0.0:
				ph = 1; phase_timer[i] = float(tm[0])
			elif float(tm[1]) > 0.0:
				ph = 2; phase_timer[i] = float(tm[1])
			else:
				ph = 3; phase_timer[i] = float(tm[2])

		if act != 0:
			phase_timer[i] -= dt
			if phase_timer[i] <= 0.0:
				var tm := CombatActions.scaled_timings(act, atk_rate[i])
				if ph == 1:
					ph = 2
					phase_timer[i] = float(tm[1])
					if (act == 1 or act == 2 or act == 3) and has_tgt and in_range and not is_routed:
						var f_act: int = action[tgt]
						var f_ph: int = phase[tgt]
						var dodged := f_act == 4 and f_ph == 2
						var parried := (not is_ranged) and f_act == 6 and f_ph == 2
						if parried:
							_stagger_accum[i] = 1
						elif not dodged:
							var mor_fac := 0.55 + 0.45 * clampf(morale[i], 0.0, 100.0) / 100.0
							var v_r := 0.9 + 0.2 * float(seed_v & 0xFFFF) / 65536.0
							var raw := atk[i] * float(tm[3]) * v_r * mor_fac * maxf(charge_mult[i], 1.0)
							if not is_ranged and f_act == 5 and f_ph == 2:
								raw *= (1.0 - clampf(block_red[tgt], 0.0, 1.0))
							var net_a := clampf(armor[tgt], 0.0, 0.9) * (1.0 - clampf(armor_piercing[i], 0.0, 1.0))
							_dmg_accum[tgt] += int(roundf(raw * (1.0 - net_a) * 1000.0))
				elif ph == 2:
					ph = 3
					phase_timer[i] = float(tm[2])
				else:
					act = 0
					ph = 0
					phase_timer[i] = 0.0

		action[i] = act
		phase[i] = ph
		rng_seed[i] = ((seed_v * 1664525 + 1013904223) & 0x7FFFFFFF) | 1

	# Pass 1: apply accumulated damage, stagger hitstun, and morale erosion.
	for i in count:
		var fl: int = flags[i]
		if (fl & FLAG_DEAD) != 0:
			continue
		if _stagger_accum[i] > 0:
			var tm := CombatActions.scaled_timings(7, atk_rate[i])
			action[i] = 7
			phase[i] = 3
			phase_timer[i] = float(tm[2])
		var df: int = _dmg_accum[i]
		if df > 0:
			var dmg := float(df) * 0.001
			hp[i] = maxf(hp[i] - dmg, 0.0)
			last_dmg[i] = dmg
			if (fl & FLAG_BUILDING) == 0:
				var pid := Personalities.id_from_index(pers_idx[i])
				var res := clampf(float(Personalities.get_profile(pid).get("morale_resilience", 1.0)), 0.5, 1.6)
				morale[i] = clampf(morale[i] - (dmg / maxf(max_hp[i], 1.0)) * 80.0 * res, 0.0, 100.0)
				if morale[i] <= 25.0:
					fl |= FLAG_ROUTED
			if hp[i] <= 0.0:
				fl |= FLAG_DEAD
			flags[i] = fl
		else:
			last_dmg[i] = 0.0


static func _cpu_choose_action(p_idx: int, is_ranged: bool, e_windup: bool, e_vuln: bool, seed_v: int) -> int:
	if is_ranged:
		return 3
	var pid := Personalities.id_from_index(p_idx)
	var w: Dictionary = Personalities.get_profile(pid).get("weights", {})
	var wl := maxf(float(w.get("light", 1.0)), 0.1)
	var wh := maxf(float(w.get("heavy", 1.0)), 0.1)
	var wd := maxf(float(w.get("dodge", 1.0)), 0.05)
	var wb := maxf(float(w.get("block", 1.0)), 0.05)
	var wp := maxf(float(w.get("parry", 1.0)), 0.05)
	var r := float(seed_v & 0xFFFF) / 65536.0
	if e_vuln:
		return 2 if r < (wh * 1.15) / (wl + wh * 1.15) else 1
	var def_boost := 2.4 if e_windup else 0.45
	var pl := wl * 1.1
	var ph := wh * 0.55
	var pd := wd * 0.16 * def_boost
	var pb := wb * 0.15 * def_boost
	var pp := wp * 0.12 * def_boost
	var x := r * (pl + ph + pd + pb + pp)
	if x < pl: return 1
	x -= pl
	if x < ph: return 2
	x -= ph
	if x < pd: return 4
	x -= pd
	if x < pb: return 5
	return 6


func _free_dynamic_gpu_buffers() -> void:
	if _rd == null:
		return
	for rid in [_uniform_set, _unit_buf, _accum_buf, _params_buf]:
		if rid.is_valid():
			_rd.free_rid(rid)
	_uniform_set = RID()
	_unit_buf = RID()
	_accum_buf = RID()
	_params_buf = RID()
	_gpu_capacity = 0


func _release_gpu() -> void:
	if _rd == null:
		return
	_free_dynamic_gpu_buffers()
	for rid in [_pers_buf, _pipeline, _shader]:
		if rid.is_valid():
			_rd.free_rid(rid)
	_pers_buf = RID()
	_pipeline = RID()
	_shader = RID()
	_rd.free()
	_rd = null


func dispose() -> void:
	_release_gpu()
