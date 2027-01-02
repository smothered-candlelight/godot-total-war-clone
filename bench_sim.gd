extends SceneTree

# Headless performance benchmark for the phase-6 simulation work.
# Run:  Godot_console.exe --headless -s bench_sim.gd [--bench-units=600]
#
# Measures, on this machine:
#   A. brute-force nearest-enemy pass            (O(n^2), pre-grid behaviour)
#   B. linked-cell grid nearest-enemy pass       (O(n*k) cutoff queries)
#   C. WorkerThreadPool parallel full pass       (parallel compute, serial apply)
# and sanity-checks that C agrees with B.

const N_DEFAULT := 600
var mgr = null
var units := []
var n := N_DEFAULT
var state := 0
var wait_frames := 0
var results := {}


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--bench-units="):
			n = int(a.split("=")[1])
	var bm = load("res://scripts/battle_manager.gd").new()
	root.add_child(bm)
	mgr = bm


func _process(_delta: float) -> bool:
	match state:
		0: # let the manager boot and build its UI/terrain first
			wait_frames += 1
			if wait_frames >= 3:
				state = 1
		1: # spawn the extra units in a random scatter, then freeze combat
			var rng := RandomNumberGenerator.new()
			rng.seed = 7
			var types := ["archer", "sword", "spear", "pike", "cavalry"]
			while units.size() < n:
				var t: String = types[rng.randi_range(0, types.size() - 1)]
				var team := 0 if units.size() % 2 == 0 else 1
				var x := rng.randf_range(-70.0, 70.0)
				var z := rng.randf_range(-70.0, 70.0)
				units.append(mgr._spawn_unit(t, team, Vector3(x, 0, z)))
			print("[bench] spawned %d units on %d cores" % [units.size(), OS.get_processor_count()])
			mgr.battle_paused = true # freeze combat so the bench is stable
			mgr._rebuild_grid()
			state = 2
			wait_frames = 0
		2: # wait for the linked-cell grid to be built
			wait_frames += 1
			if wait_frames > 30 and mgr.sim_grid != null and mgr.sim_grid.count > 0:
				results["grid_count"] = mgr.sim_grid.count
				print("[bench] A: brute-force O(n^2) pass...")
				state = 3
			elif wait_frames == 60:
				print("[bench] warning: grid not built after 60 frames")
		3: # A: brute force, every unit scans every other unit
			var t0 := Time.get_ticks_usec()
			for u in units:
				var best = null
				var best_d := 45.0
				for o in units:
					if o == u or o.dead or o.team == u.team:
						continue
					var d = u.global_position.distance_to(o.global_position)
					if d < best_d:
						best_d = d
						best = o
			results["brute_ms"] = (Time.get_ticks_usec() - t0) / 1000.0
			print("[bench] A done in %.0f ms; B: grid pass..." % results["brute_ms"])
			state = 4
		4: # B: one grid query per unit (the manager's live query path)
			var t0 := Time.get_ticks_usec()
			for u in units:
				mgr.scan_nearest_for(u, 45.0)
			results["grid_ms"] = (Time.get_ticks_usec() - t0) / 1000.0
			# remember B's answers for the C sanity check (using the same
			# per-unit chase range the parallel dispatcher uses)
			var expected := {}
			for u in units:
				var f = mgr.scan_nearest_for(u, float(u.chase_range()))
				expected[u.sim_index] = f.sim_index if f != null else -1
			results["expected"] = expected
			print("[bench] B done in %.0f ms; C: parallel dispatch..." % results["grid_ms"])
			state = 5
			wait_frames = 0
		5: # C: dispatch a parallel pass and time one full apply cycle
			results["applies_at_dispatch"] = mgr.par_applies
			results["dispatch_t0"] = Time.get_ticks_usec()
			mgr.dispatch_parallel_scan()
			state = 6
			wait_frames = 0
		6: # wait for the manager to consume one completed parallel pass
			wait_frames += 1
			if mgr.sim._par_running:
				mgr.sim.maintain(0.016, mgr._all_units, false)
			if mgr.par_applies > results["applies_at_dispatch"]:
				results["parallel_cycle_ms"] = (Time.get_ticks_usec() - results["dispatch_t0"]) / 1000.0
				results["parallel_wait_frames"] = wait_frames
				var diffs := 0
				for u in units:
					var slot: int = mgr._par_slot_of.get(u.sim_index, -1)
					var got: int = mgr._par_out[slot] if (slot >= 0 and slot < mgr._par_out.size()) else -255
					var exp: int = results["expected"][u.sim_index]
					if got != exp:
						diffs += 1
						if diffs <= 8:
							var eg = mgr.unit_by_sim_index(exp)
							var dist := -1.0
							if eg != null and not eg.dead:
								dist = u.global_position.distance_to(eg.global_position)
							print("[bench] mismatch idx=%d parallel=%d grid=%d range=%.0f dist=%.1f" % [
								u.sim_index, got, exp, u.chase_range(), dist])
				results["mismatch_vs_grid"] = diffs
				_report()
				return true
			if wait_frames > 600: # 10s safety valve
				print("[bench] TIMEOUT waiting for workers (applies=%d)" % mgr.par_applies)
				return true
	return false


func _report() -> void:
	print("=================================================")
	print("[bench] units                 : %d" % results.get("grid_count", n))
	print("[bench] cores                 : %d" % OS.get_processor_count())
	print("[bench] A brute-force O(n^2)  : %.1f ms" % results.get("brute_ms", -1.0))
	print("[bench] B linked-cell grid    : %.1f ms  (%.0fx faster)" % [
		results.get("grid_ms", -1.0),
		results.get("brute_ms", 1.0) / maxf(results.get("grid_ms", 1.0), 0.001)])
	print("[bench] C parallel dispatch->apply cycle : %.1f ms (%d frames)" % [
		results.get("parallel_cycle_ms", -1.0), results.get("parallel_wait_frames", -1)])
	print("[bench] C mismatches vs B     : %d" % results.get("mismatch_vs_grid", -1))
	_bench_soa_5000()
	_bench_modular_lod2_scavenging()
	print("=================================================")
	quit.call_deferred()


# Milestone 2: verify battle-wide modular LOD 2/3 batching under heavy scavenging
# across thousands of soldiers and dozens of squads (draw calls scale with unique
# outfit_id count, NEVER squad count!).
func _bench_modular_lod2_scavenging() -> void:
	var OutfitReg = load("res://scripts/character/outfit_registry.gd")
	var AppStore = load("res://scripts/character/appearance_store.gd")
	var BoneBaker = load("res://scripts/character/bone_texture_baker.gd")
	var MegaSim = load("res://scripts/mega_army_sim.gd")
	var URenderer = load("res://scripts/unit_renderer.gd")

	var btex: ImageTexture = BoneBaker.get_shared_bone_texture()
	print("[bench] GPU Bone-Matrix Tex   : %dx%d (RGBA16F=%s)" % [
		btex.get_width(), btex.get_height(),
		str(BoneBaker.get_shared_bone_image().get_format() == Image.FORMAT_RGBAH)])

	# Spawn 2,400 soldiers split into 60 distinct squads, then heavily scavenge
	# random helmets/torsos/weapons across every squad.
	var total_u := 2400
	var squads_n := 60
	var msim = MegaSim.new()
	msim.init_backend(null, "cpu")
	msim.begin_spawn(total_u)
	var store = AppStore.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 2027
	var types := ["sword", "spear", "pike", "archer", "cavalry", "axemen"]
	var per_sq := total_u / squads_n
	for sq in squads_n:
		var tid: String = types[sq % types.size()]
		var tm := sq & 1
		var pts := PackedVector3Array()
		pts.resize(per_sq)
		for k in per_sq:
			pts[k] = Vector3(rng.randf_range(-70.0, 70.0), 0.0, rng.randf_range(-70.0, 70.0))
		var sl: PackedInt32Array = msim.add_unit_block(tid, tm, pts, sq)
		store.init_unit_block(sl, tid, tm)

	# Heavy scavenging: 1,200 soldiers loot mismatched armor/weapons from other classes!
	var helmets: Array = OutfitReg.outfits_for_slot("helmet")
	var torsos: Array = OutfitReg.outfits_for_slot("torso")
	var weapons: Array = OutfitReg.outfits_for_slot("main_weapon")
	var unique_equipped := {}
	for i in range(0, total_u, 2):
		store.equip_scavenged_item(i, "helmet", str(helmets[i % helmets.size()]))
		store.equip_scavenged_item(i, "torso", str(torsos[(i * 3) % torsos.size()]))
		store.equip_scavenged_item(i, "main_weapon", str(weapons[(i * 5) % weapons.size()]))
	for i in total_u:
		var eq: Dictionary = store.get_equipped_outfits(i)
		for k in eq:
			var oid := str(eq[k])
			if not oid.is_empty():
				unique_equipped[oid] = true

	msim.finalize_spawn()
	var ur = URenderer.new()
	ur.appearance_store = store
	root.add_child(ur)
	var t0 := Time.get_ticks_usec()
	ur.setup_mega_sim(msim, 80.0)
	var build_ms := float(Time.get_ticks_usec() - t0) / 1000.0
	var stats: Dictionary = ur.get_lod_stats()
	var buckets := int(stats["lod2_buckets"])
	# Expected: 1 shared body bucket + 1 bucket per unique equipped outfit_id (<= unique_equipped + 1),
	# completely independent of squad count (60 squads * 8 slots would be 480 if per-squad!).
	var ok_scaling: bool = buckets == unique_equipped.size() + 1 and buckets < squads_n
	print("[bench] Modular LOD2 (%du, %d squads, 50%% scavenged): %d draw-call buckets (unique_outfits=%d, build=%.1f ms) -> %s" % [
		total_u, squads_n, buckets, unique_equipped.size(), build_ms,
		"PASS" if ok_scaling else "FAIL"])
	# Verify O(k) spatial query around camera
	var qt0 := Time.get_ticks_usec()
	var near: PackedInt32Array = msim.query_nearby_slots(Vector3.ZERO, 45.0)
	var q_ms := float(Time.get_ticks_usec() - qt0) / 1000.0
	print("[bench] MegaSim spatial query (45m): %d candidates in %.2f ms" % [near.size(), q_ms])
	ur.queue_free()
	msim.dispose()


# Phase 21: benchmark the SoA combat kernel at 1,000 / 2,500 / 5,000 units!
func _bench_soa_5000() -> void:
	var sk = load("res://scripts/sim_kernel.gd").new()
	var mode: String = sk.init_backend("auto")
	print("[bench] SoA Combat Kernel     : %s" % sk.gpu_status_message())
	for sz in [1000, 2500, 5000]:
		sk.populate_synthetic(sz, 42)
		# Warmup tick
		sk.step(0.05)
		var total_ms := 0.0
		var iters := 10
		for _k in iters:
			sk.step(0.05)
			total_ms += sk.last_step_ms
		print("[bench] SoA %4d units (%s)  : %.2f ms/step (avg of %d steps)" % [
			sz, mode, total_ms / float(iters), iters])
	sk.dispose()