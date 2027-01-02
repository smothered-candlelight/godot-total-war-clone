extends Node

# ---------------------------------------------------------------------------
# Opt-In Localhost MCP TCP Bridge Autoload (`MCPBridge`).
#
# Completely dormant during normal gameplay & tests (zero CPU / no sockets).
# Activates ONLY when `TW_MCP_PORT=<port>` or `--mcp-port=<port>` is provided.
# Listens strictly on `127.0.0.1:<port>` for newline-delimited JSON commands
# from `tools/tw_mcp_server.py` (or the Agent-vs-Agent match runner).
#
# Supports:
#   * Team-scoped tactical commands for BOTH Blue (0) and Red (1) armies
#   * Async WEGO simulation stepping (`step_simulation`) & real-time pacing
#   * Compact tactical ASCII map + structured state + event log + screenshots
#   * Live Character Creator sculpting (35 curated + 352 Full GNM + outfits)
#   * Config-gated QA / Playtest telemetry & UI automation (`TW_MCP_ENABLE_QA=1`)
# ---------------------------------------------------------------------------

const FormationLayout := preload("res://scripts/formation_layout.gd")
const Settings := preload("res://scripts/settings.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")

const MAX_EVENTS := 256

var _port := 0
var _qa_enabled := false
var _server: TCPServer = null
var _clients: Array = [] # Array[{peer: StreamPeerTCP, buf: String}]

# Pending async WEGO step or deferred screenshot/scene-load requests
var _pending_step: Dictionary = {} # {client, id, target_elapsed, start_elapsed, bm}
var _pending_shots: Array = []     # Array[{client, id, path, wait_frames}]
var _pending_scene: Dictionary = {} # {client, id, wait_frames, kind, extra}

# Event ring buffer fed via ModLoader hooks
var _events: Array = []
var _next_event_id := 1
var _hooks_registered := false


func _ready() -> void:
	_port = _resolve_port()
	_qa_enabled = _resolve_qa_enabled()
	if _port <= 0:
		set_process(false)
		set_physics_process(false)
		return

	_server = TCPServer.new()
	var err := _server.listen(_port, "127.0.0.1")
	if err != OK:
		push_warning("[MCPBridge] Failed to bind 127.0.0.1:%d (err=%d)" % [_port, err])
		_server = null
		set_process(false)
		set_physics_process(false)
		return

	print("[MCPBridge] listening on 127.0.0.1:%d (qa=%s)" % [_port, str(_qa_enabled)])
	_register_event_hooks()


func _exit_tree() -> void:
	if _server != null:
		_server.stop()
		_server = null
	for c in _clients:
		var p: StreamPeerTCP = c["peer"]
		p.disconnect_from_host()
	_clients.clear()


func _resolve_port() -> int:
	var env_p := OS.get_environment("TW_MCP_PORT").strip_edges()
	if not env_p.is_empty() and env_p.is_valid_int():
		return clampi(int(env_p), 1024, 65535)
	for arg in OS.get_cmdline_user_args():
		var s := str(arg)
		if s.begins_with("--mcp-port="):
			var v := s.substr(11).strip_edges()
			if v.is_valid_int():
				return clampi(int(v), 1024, 65535)
	for arg in OS.get_cmdline_args():
		var s := str(arg)
		if s.begins_with("--mcp-port="):
			var v := s.substr(11).strip_edges()
			if v.is_valid_int():
				return clampi(int(v), 1024, 65535)
	return 0


func _resolve_qa_enabled() -> bool:
	if OS.get_environment("TW_MCP_ENABLE_QA").strip_edges() in ["1", "true", "TRUE", "yes"]:
		return true
	for arg in OS.get_cmdline_user_args() + OS.get_cmdline_args():
		if str(arg) == "--enable-qa":
			return true
	return false


func _register_event_hooks() -> void:
	if _hooks_registered:
		return
	var ml := get_node_or_null("/root/ModLoader")
	if ml == null or not ml.has_method("register_hook"):
		return
	_hooks_registered = true
	ml.register_hook("duel_started", func(ev: Dictionary):
		_push_event("duel_started", {
			"duel_id": int(ev.get("duel_id", 0)),
			"name_a": str(ev.get("name_a", "")),
			"name_b": str(ev.get("name_b", "")),
			"team_a": int(ev.get("team_a", 0)),
			"team_b": int(ev.get("team_b", 1)),
		}), 90, "_mcp_bridge")
	ml.register_hook("duel_ended", func(ev: Dictionary):
		_push_event("duel_ended", {
			"duel_id": int(ev.get("duel_id", 0)),
			"winner": str(ev.get("winner_name", "")),
			"loser": str(ev.get("loser_name", "")),
			"winner_team": int(ev.get("winner_team", -1)),
		}), 90, "_mcp_bridge")
	ml.register_hook("unit_killed", func(ev: Dictionary):
		var v = ev.get("victim", null)
		_push_event("unit_killed", {
			"unit_id": int(v.sim_index) if (v != null and "sim_index" in v) else int(ev.get("victim_id", -1)),
			"team": int(v.team) if (v != null and "team" in v) else int(ev.get("victim_team", -1)),
			"type": str(v.type_id) if (v != null and "type_id" in v) else "",
		}), 90, "_mcp_bridge")
	ml.register_hook("battle_end", func(ev: Dictionary):
		_push_event("battle_end", {
			"outcome": str(ev.get("outcome", "")),
			"reason": str(ev.get("reason", "")),
		}), 90, "_mcp_bridge")


func _push_event(kind: String, data: Dictionary) -> void:
	var bm = _get_battle_manager()
	var t_sim := float(bm.battle_elapsed_sim) if bm != null else 0.0
	_events.append({
		"id": _next_event_id,
		"t": snappedf(t_sim, 0.01),
		"kind": kind,
		"data": data,
	})
	_next_event_id += 1
	if _events.size() > MAX_EVENTS:
		_events.pop_front()


func _process(_delta: float) -> void:
	if _server == null:
		return
	_accept_clients()
	_poll_clients()
	_tick_pending_scene()
	_tick_pending_step()
	_tick_pending_shots()


func _accept_clients() -> void:
	while _server.is_connection_available():
		var peer := _server.take_connection()
		if peer != null:
			peer.set_no_delay(true)
			_clients.append({"peer": peer, "buf": ""})


func _poll_clients() -> void:
	var i := _clients.size() - 1
	while i >= 0:
		var c: Dictionary = _clients[i]
		var peer: StreamPeerTCP = c["peer"]
		peer.poll()
		var st := peer.get_status()
		if st == StreamPeerTCP.STATUS_NONE or st == StreamPeerTCP.STATUS_ERROR:
			_clients.remove_at(i)
			i -= 1
			continue
		var avail := peer.get_available_bytes()
		if avail > 0:
			var chunk := peer.get_utf8_string(avail)
			c["buf"] = str(c["buf"]) + chunk
			while str(c["buf"]).contains("\n"):
				var buf_s: String = str(c["buf"])
				var nl := buf_s.find("\n")
				var line := buf_s.substr(0, nl).strip_edges()
				c["buf"] = buf_s.substr(nl + 1)
				if not line.is_empty():
					_handle_line(c, line)
		i -= 1


func _send_reply(client: Dictionary, req_id: Variant, ok: bool, payload: Variant) -> void:
	var peer: StreamPeerTCP = client.get("peer", null)
	if peer == null:
		return
	peer.poll()
	if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return
	var msg := {"id": req_id, "ok": ok}
	if ok:
		msg["result"] = payload
	else:
		msg["error"] = str(payload)
	var raw := (JSON.stringify(msg) + "\n").to_utf8_buffer()
	peer.put_data(raw)


func _handle_line(client: Dictionary, line: String) -> void:
	var parsed = JSON.parse_string(line)
	if not (parsed is Dictionary):
		_send_reply(client, null, false, "Invalid JSON request")
		return
	var req: Dictionary = parsed as Dictionary
	var req_id: Variant = req.get("id", null)
	var method := str(req.get("method", "")).strip_edges()
	var params: Dictionary = req.get("params", {}) if req.get("params") is Dictionary else {}

	# Check QA gate for qa_* methods
	if method.begins_with("qa_") and not _qa_enabled:
		_send_reply(client, req_id, false, "QA tools disabled (enable with TW_MCP_ENABLE_QA=1 or --enable-qa)")
		return

	# Async methods handle their own delayed reply cleanly!
	if method == "step_simulation":
		_cmd_step_simulation(client, req_id, params)
		return
	if method == "capture_screenshot" or method == "creator_screenshot":
		_cmd_capture_screenshot(client, req_id, params)
		return
	if method == "start_new_battle":
		_cmd_start_new_battle(client, req_id, params)
		return
	if method == "creator_open":
		_cmd_creator_open(client, req_id, params)
		return

	var res := _dispatch_sync(method, params)
	if bool(res.get("_err", false)):
		_send_reply(client, req_id, false, str(res.get("msg", "Unknown error")))
	else:
		_send_reply(client, req_id, true, res.get("data", {}))


func _ok(data: Variant) -> Dictionary:
	return {"_err": false, "data": data}


func _err(msg: String) -> Dictionary:
	return {"_err": true, "msg": msg}


func _dispatch_sync(method: String, p: Dictionary) -> Dictionary:
	match method:
		"ping":
			var cur := get_tree().current_scene
			return _ok({
				"pong": true,
				"scene": cur.scene_file_path if cur != null else "",
				"qa_enabled": _qa_enabled,
				"godot_version": Engine.get_version_info().get("string", ""),
			})
		"list_maps":
			var gs := get_node_or_null("/root/GameSetup")
			return _ok({"maps": gs.list_maps() if gs != null else []})
		"start_battle":
			return _cmd_start_battle()
		"set_paused":
			return _cmd_set_paused(p)
		"set_speed":
			return _cmd_set_speed(p)
		"get_battle_state":
			return _cmd_get_battle_state(p)
		"get_tactical_map":
			return _cmd_get_tactical_map(p)
		"get_events":
			return _cmd_get_events(p)
		"issue_move":
			return _cmd_issue_move(p)
		"issue_attack":
			return _cmd_issue_attack(p)
		"set_stance":
			return _cmd_set_stance(p)
		"use_ability":
			return _cmd_use_ability(p)
		"manage_squad":
			return _cmd_manage_squad(p)
		"focus_duel":
			return _cmd_focus_duel(p)
		"creator_list_presets":
			return _cmd_creator_list_presets()
		"creator_load_preset":
			return _cmd_creator_load_preset(p)
		"creator_set_morphs":
			return _cmd_creator_set_morphs(p)
		"creator_set_outfits":
			return _cmd_creator_set_outfits(p)
		"creator_set_camera":
			return _cmd_creator_set_camera(p)
		"creator_save_preset":
			return _cmd_creator_save_preset(p)
		"qa_camera_move":
			return _cmd_qa_camera_move(p)
		"qa_get_perf_telemetry":
			return _cmd_qa_get_perf_telemetry()
		"qa_list_ui_buttons":
			return _cmd_qa_list_ui_buttons()
		"qa_click_button":
			return _cmd_qa_click_button(p)
		"qa_set_setting":
			return _cmd_qa_set_setting(p)
		_:
			return _err("Unknown MCP bridge method: %s" % method)


# ---------------------------------------------------------------------------
# Scene & Battle Node Discovery Helpers
# ---------------------------------------------------------------------------

func _get_battle_manager():
	var cur := get_tree().current_scene
	if cur == null:
		return null
	if cur.has_method("start_battle") and "battle_phase" in cur:
		return cur
	var bm := cur.get_node_or_null("BattleManager")
	if bm != null and bm.has_method("start_battle"):
		return bm
	for c in cur.get_children():
		if c.has_method("start_battle") and "battle_phase" in c:
			return c
	return null


func _get_creator():
	var cur := get_tree().current_scene
	if cur != null and "_working_preset" in cur and cur.has_method("_rebuild_preview"):
		return cur
	return null


func _clamp_team_deploy(bm, team: int, pt: Vector3) -> Vector3:
	var mh := float(GameWorld.map_half)
	var x := pt.x
	if team == 0:
		x = clampf(x, -mh + 4.0, -mh * 0.12)
	else:
		x = clampf(x, mh * 0.12, mh - 4.0)
	var z := clampf(pt.z, -mh + 4.0, mh - 4.0)
	var y := float(GameWorld.height_at(x, z)) if GameWorld.has_method("height_at") else 0.0
	return Vector3(x, y, z)


# Resolve units owned by `team` matching `unit_ids`, `squad_id`, or `unit_type` (or all team units if none specified).
func _resolve_team_units(bm, team: int, p: Dictionary) -> Array:
	var out: Array = []
	var want_ids := {}
	if p.has("unit_ids") and p["unit_ids"] is Array:
		for v in (p["unit_ids"] as Array):
			want_ids[int(v)] = true
	var want_sid := int(p.get("squad_id", -1))
	var want_type := str(p.get("unit_type", "")).strip_edges().to_lower()
	var filter_all := want_ids.is_empty() and want_sid < 0 and want_type.is_empty()

	for u in bm._all_units:
		if u == null or not is_instance_valid(u) or u.dead or u.is_building:
			continue
		if int(u.team) != team:
			continue
		if filter_all:
			out.append(u)
		elif want_sid >= 0 and int(u.squad_id) == want_sid:
			out.append(u)
		elif not want_ids.is_empty() and want_ids.has(int(u.sim_index)):
			out.append(u)
		elif not want_type.is_empty() and str(u.type_id).to_lower() == want_type:
			out.append(u)
	return out


func _resolve_mega_slots(bm, team: int, p: Dictionary) -> PackedInt32Array:
	var slots := PackedInt32Array()
	if bm.mega_sim == null:
		return slots
	var ms = bm.mega_sim
	var want_ids := {}
	if p.has("unit_ids") and p["unit_ids"] is Array:
		for v in (p["unit_ids"] as Array):
			want_ids[int(v)] = true
	var want_sid := int(p.get("squad_id", -1))
	var want_type := str(p.get("unit_type", "")).strip_edges().to_lower()
	var filter_all := want_ids.is_empty() and want_sid < 0 and want_type.is_empty()

	if want_sid >= 0 and bm.mega_squads.has(want_sid):
		for s_v in (bm.mega_squads[want_sid] as PackedInt32Array):
			if s_v >= 0 and s_v < ms.unit_count and int(ms.alive_arr[s_v]) == 1 and int(ms.team_arr[s_v]) == team:
				slots.append(s_v)
		return slots

	for s in ms.unit_count:
		if int(ms.alive_arr[s]) != 1 or int(ms.team_arr[s]) != team:
			continue
		if filter_all:
			slots.append(s)
		elif not want_ids.is_empty() and want_ids.has(s):
			slots.append(s)
		elif not want_type.is_empty() and str(ms.type_name_of(s)).to_lower() == want_type:
			slots.append(s)
	return slots


# ---------------------------------------------------------------------------
# Async Scene / WEGO Stepping / Screenshot Handlers
# ---------------------------------------------------------------------------

func _cmd_start_new_battle(client: Dictionary, req_id: Variant, p: Dictionary) -> void:
	var gs := get_node_or_null("/root/GameSetup")
	if gs == null:
		_send_reply(client, req_id, false, "GameSetup autoload not available")
		return
	if p.has("map_path") and not str(p["map_path"]).is_empty():
		gs.map_path = str(p["map_path"])
	if p.has("map_size") and not str(p["map_size"]).is_empty():
		gs.map_size_id = str(p["map_size"])
	if p.has("nightfall_minutes"):
		gs.nightfall_minutes = maxf(float(p["nightfall_minutes"]), 0.0)
	if p.has("team0_comp") and p["team0_comp"] is Array:
		gs.team_comps[0] = p["team0_comp"]
	else:
		gs.team_comps.erase(0)
	if p.has("team1_comp") and p["team1_comp"] is Array:
		gs.team_comps[1] = p["team1_comp"]
	else:
		gs.team_comps.erase(1)
	if p.has("team0_commander"):
		gs.team_commanders[0] = int(p["team0_commander"])
	if p.has("team1_commander"):
		gs.team_commanders[1] = int(p["team1_commander"])

	_events.clear()
	_pending_step.clear()
	var err := get_tree().change_scene_to_file("res://main.tscn")
	if err != OK:
		_send_reply(client, req_id, false, "Failed to switch to main.tscn (err=%d)" % err)
		return
	_pending_scene = {
		"client": client,
		"id": req_id,
		"wait_frames": 4,
		"kind": "battle",
		"extra": {
			"auto_start": bool(p.get("auto_start", false)),
			"start_paused": bool(p.get("start_paused", true)),
		},
	}


func _cmd_creator_open(client: Dictionary, req_id: Variant, p: Dictionary) -> void:
	var gs := get_node_or_null("/root/GameSetup")
	if gs != null and p.has("preset_id"):
		gs.creator_initial_preset_id = int(p["preset_id"])
	var err := get_tree().change_scene_to_file("res://menu/character_creator.tscn")
	if err != OK:
		_send_reply(client, req_id, false, "Failed to open character_creator.tscn (err=%d)" % err)
		return
	_pending_scene = {
		"client": client,
		"id": req_id,
		"wait_frames": 4,
		"kind": "creator",
		"extra": {"preset_id": int(p.get("preset_id", -1))},
	}


func _tick_pending_scene() -> void:
	if _pending_scene.is_empty():
		return
	_pending_scene["wait_frames"] = int(_pending_scene["wait_frames"]) - 1
	if int(_pending_scene["wait_frames"]) > 0:
		return
	var ps := _pending_scene
	_pending_scene = {}
	var kind := str(ps["kind"])
	if kind == "battle":
		var bm = _get_battle_manager()
		if bm == null:
			_send_reply(ps["client"], ps["id"], false, "BattleManager did not initialize")
			return
		var extra: Dictionary = ps["extra"]
		if bool(extra.get("auto_start", false)) and bm.battle_phase == bm.BattlePhase.DEPLOYMENT:
			bm.start_battle()
		if bool(extra.get("start_paused", true)):
			bm.battle_paused = true
			if bm.has_method("_refresh_speed_ui"):
				bm._refresh_speed_ui()
		var st := _cmd_get_battle_state({"include_units": false})
		_send_reply(ps["client"], ps["id"], true, st.get("data", {}))
	elif kind == "creator":
		var cc = _get_creator()
		if cc == null:
			_send_reply(ps["client"], ps["id"], false, "CharacterCreator did not initialize")
			return
		var pid := int((ps["extra"] as Dictionary).get("preset_id", -1))
		if pid >= 0:
			cc._load_preset_into_editor(pid)
		_send_reply(ps["client"], ps["id"], true, {
			"opened": true,
			"active_preset_id": int(cc._working_preset.get("preset_id", -1)),
			"display_name": str(cc._working_preset.get("display_name", "")),
		})


func _cmd_step_simulation(client: Dictionary, req_id: Variant, p: Dictionary) -> void:
	var bm = _get_battle_manager()
	if bm == null:
		_send_reply(client, req_id, false, "No active BattleManager scene")
		return
	if not _pending_step.is_empty():
		_send_reply(client, req_id, false, "A step_simulation call is already in progress")
		return
	if bm.battle_phase == bm.BattlePhase.DEPLOYMENT:
		bm.start_battle()
	if bm.battle_over:
		var st := _cmd_get_battle_state({"include_units": false})
		_send_reply(client, req_id, true, {"stepped_seconds": 0.0, "already_over": true, "state": st.get("data", {})})
		return

	var secs := clampf(float(p.get("seconds", 5.0)), 0.1, 60.0)
	if p.has("speed"):
		bm.battle_speed = clampf(float(p["speed"]), bm.speed_min, bm.speed_max)
	var start_ev_id := _next_event_id - 1
	bm.battle_paused = false
	if bm.has_method("_refresh_speed_ui"):
		bm._refresh_speed_ui()
	_pending_step = {
		"client": client,
		"id": req_id,
		"start_elapsed": float(bm.battle_elapsed_sim),
		"target_elapsed": float(bm.battle_elapsed_sim) + secs,
		"start_ev_id": start_ev_id,
		"pause_after": bool(p.get("pause_after", true)),
	}


func _tick_pending_step() -> void:
	if _pending_step.is_empty():
		return
	var bm = _get_battle_manager()
	if bm == null:
		var ps := _pending_step
		_pending_step = {}
		_send_reply(ps["client"], ps["id"], false, "BattleManager exited during step_simulation")
		return
	var cur_t := float(bm.battle_elapsed_sim)
	var done: bool = cur_t >= float(_pending_step["target_elapsed"]) or bool(bm.battle_over) \
			or int(bm.battle_phase) == int(bm.BattlePhase.VICTORY_PENDING)
	if not done:
		return
	var ps := _pending_step
	_pending_step = {}
	if bool(ps.get("pause_after", true)):
		bm.battle_paused = true
		if bm.has_method("_refresh_speed_ui"):
			bm._refresh_speed_ui()
	var evs := _cmd_get_events({"since_id": int(ps["start_ev_id"])})
	var st := _cmd_get_battle_state({"include_units": false})
	_send_reply(ps["client"], ps["id"], true, {
		"stepped_seconds": snappedf(cur_t - float(ps["start_elapsed"]), 0.01),
		"elapsed_sim": snappedf(cur_t, 0.01),
		"new_events": (evs.get("data", {}) as Dictionary).get("events", []),
		"state": st.get("data", {}),
	})


func _cmd_capture_screenshot(client: Dictionary, req_id: Variant, p: Dictionary) -> void:
	var dn := DisplayServer.get_name().to_lower()
	if dn.contains("headless") or dn.is_empty():
		_send_reply(client, req_id, false, "Screenshots require a windowed (non-headless) Godot instance")
		return
	if p.has("cam_pos") and p["cam_pos"] is Array and (p["cam_pos"] as Array).size() >= 3:
		_cmd_qa_camera_move({"pos": p["cam_pos"], "look_at": p.get("look_at", null)})
	var out_path := str(p.get("path", "")).strip_edges()
	if out_path.is_empty():
		var dir_abs := ProjectSettings.globalize_path("user://mcp_shots")
		DirAccess.make_dir_recursive_absolute(dir_abs)
		out_path = dir_abs.path_join("shot_%d.png" % Time.get_ticks_msec())
	_pending_shots.append({
		"client": client,
		"id": req_id,
		"path": out_path,
		"wait_frames": 2,
	})


func _tick_pending_shots() -> void:
	if _pending_shots.is_empty():
		return
	var i := _pending_shots.size() - 1
	while i >= 0:
		var item: Dictionary = _pending_shots[i]
		item["wait_frames"] = int(item["wait_frames"]) - 1
		if int(item["wait_frames"]) <= 0:
			_pending_shots.remove_at(i)
			var vp := get_viewport()
			var img := vp.get_texture().get_image() if vp != null else null
			if img == null:
				_send_reply(item["client"], item["id"], false, "Viewport image unavailable")
			else:
				var pth := str(item["path"])
				DirAccess.make_dir_recursive_absolute(pth.get_base_dir())
				var err := img.save_png(pth)
				if err != OK:
					_send_reply(item["client"], item["id"], false, "Failed to save PNG (err=%d)" % err)
				else:
					_send_reply(item["client"], item["id"], true, {
						"path": pth,
						"width": img.get_width(),
						"height": img.get_height(),
					})
		i -= 1


# ---------------------------------------------------------------------------
# Battle Observation Commands
# ---------------------------------------------------------------------------

func _cmd_start_battle() -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	bm.start_battle()
	return _ok({"battle_phase": _phase_name(bm), "paused": bool(bm.battle_paused)})


func _cmd_set_paused(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	bm.battle_paused = bool(p.get("paused", true))
	if bm.has_method("_refresh_speed_ui"):
		bm._refresh_speed_ui()
	return _ok({"paused": bool(bm.battle_paused), "speed": float(bm.battle_speed)})


func _cmd_set_speed(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	bm.battle_speed = clampf(float(p.get("speed", 1.0)), bm.speed_min, bm.speed_max)
	if p.has("paused"):
		bm.battle_paused = bool(p["paused"])
	if bm.has_method("_refresh_speed_ui"):
		bm._refresh_speed_ui()
	return _ok({"speed": float(bm.battle_speed), "paused": bool(bm.battle_paused)})


func _phase_name(bm) -> String:
	match int(bm.battle_phase):
		0: return "DEPLOYMENT"
		1: return "ACTIVE"
		2: return "VICTORY_PENDING"
		3: return "ENDED"
		_: return "UNKNOWN"


func _cmd_get_battle_state(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	var team_filter := int(p.get("team", -1))
	var include_units := bool(p.get("include_units", not bm.mega_sim_active))

	var teams := {
		"0": {"alive": 0, "initial": int(bm._initial_fighters.get(0, 0)), "routed": 0, "retreated": int(bm.escaped_survivors.get(0, 0)), "morale_sum": 0.0, "hp_pct_sum": 0.0, "by_type": {}},
		"1": {"alive": 0, "initial": int(bm._initial_fighters.get(1, 0)), "routed": 0, "retreated": int(bm.escaped_survivors.get(1, 0)), "morale_sum": 0.0, "hp_pct_sum": 0.0, "by_type": {}},
	}
	var squad_accum := {} # sid -> {team, count, sx, sz, hp_sum, morale_sum, types}
	var units_out: Array = []

	if bm.mega_sim_active and bm.mega_sim != null:
		var ms = bm.mega_sim
		for s in ms.unit_count:
			if int(ms.alive_arr[s]) != 1:
				continue
			var tm := int(ms.team_arr[s])
			var tk := str(tm)
			if not teams.has(tk):
				continue
			var td: Dictionary = teams[tk]
			td["alive"] = int(td["alive"]) + 1
			var m_val := float(ms.morale_arr[s]) if s < ms.morale_arr.size() else 80.0
			td["morale_sum"] = float(td["morale_sum"]) + m_val
			var hp_p := clampf(float(ms.hp_arr[s]) / maxf(float(ms.max_hp_arr[s]), 1.0), 0.0, 1.0)
			td["hp_pct_sum"] = float(td["hp_pct_sum"]) + hp_p
			var ut := str(ms.type_name_of(s))
			var bt: Dictionary = td["by_type"]
			bt[ut] = int(bt.get(ut, 0)) + 1
		for sid_v in bm.mega_squads.keys():
			var sid := int(sid_v)
			var sq_slots: PackedInt32Array = bm.mega_squads[sid]
			var cnt := 0; var sx := 0.0; var sz := 0.0; var hs := 0.0; var tm_s := -1; var primary_t := ""
			for sl in sq_slots:
				if sl >= 0 and sl < ms.unit_count and int(ms.alive_arr[sl]) == 1:
					cnt += 1
					tm_s = int(ms.team_arr[sl])
					sx += float(ms.pos_x[sl]); sz += float(ms.pos_z[sl])
					hs += clampf(float(ms.hp_arr[sl]) / maxf(float(ms.max_hp_arr[sl]), 1.0), 0.0, 1.0)
					if primary_t.is_empty(): primary_t = str(ms.type_name_of(sl))
			if cnt > 0:
				squad_accum[sid] = {"squad_id": sid, "team": tm_s, "count": cnt, "type": primary_t, "center": [snappedf(sx / cnt, 0.1), snappedf(sz / cnt, 0.1)], "avg_hp_pct": int(roundf(hs / cnt * 100.0))}
	else:
		for u in bm._all_units:
			if u == null or not is_instance_valid(u) or u.dead or u.is_building:
				continue
			var tm := int(u.team)
			var tk := str(tm)
			if not teams.has(tk):
				continue
			var td: Dictionary = teams[tk]
			td["alive"] = int(td["alive"]) + 1
			if bool(u.routed):
				td["routed"] = int(td["routed"]) + 1
			td["morale_sum"] = float(td["morale_sum"]) + float(u.morale)
			var hp_p := clampf(float(u.hp) / maxf(float(u.max_hp), 1.0), 0.0, 1.0)
			td["hp_pct_sum"] = float(td["hp_pct_sum"]) + hp_p
			var ut := str(u.type_id)
			var bt: Dictionary = td["by_type"]
			bt[ut] = int(bt.get(ut, 0)) + 1

			var sid := int(u.squad_id)
			if sid >= 0:
				if not squad_accum.has(sid):
					squad_accum[sid] = {"squad_id": sid, "team": tm, "count": 0, "sx": 0.0, "sz": 0.0, "hp_sum": 0.0, "m_sum": 0.0, "type": ut}
				var sa: Dictionary = squad_accum[sid]
				sa["count"] = int(sa["count"]) + 1
				sa["sx"] = float(sa["sx"]) + u.global_position.x
				sa["sz"] = float(sa["sz"]) + u.global_position.z
				sa["hp_sum"] = float(sa["hp_sum"]) + hp_p
				sa["m_sum"] = float(sa["m_sum"]) + float(u.morale)

			if include_units and (team_filter < 0 or tm == team_filter):
				var ab_ready := false
				if u.abilities is Array and not (u.abilities as Array).is_empty():
					ab_ready = u.can_use_ability((u.abilities as Array)[0])
				units_out.append({
					"id": int(u.sim_index),
					"team": tm,
					"type": ut,
					"name": str(u.get_display_name()) if u.has_method("get_display_name") else ut,
					"pos": [snappedf(u.global_position.x, 0.1), snappedf(u.global_position.z, 0.1)],
					"hp": int(roundf(float(u.hp))),
					"max_hp": int(roundf(float(u.max_hp))),
					"morale": int(roundf(float(u.morale))),
					"ammo": int(u.ammo),
					"squad_id": sid,
					"routed": bool(u.routed),
					"volley": bool(u.volley_mode),
					"ability_ready": ab_ready,
				})

	var team_summary := {}
	for tk in ["0", "1"]:
		var td: Dictionary = teams[tk]
		var al := maxi(int(td["alive"]), 1)
		team_summary[tk] = {
			"alive": int(td["alive"]),
			"initial": int(td["initial"]),
			"routed": int(td["routed"]),
			"retreated": int(td["retreated"]),
			"avg_morale": int(roundf(float(td["morale_sum"]) / float(al))) if int(td["alive"]) > 0 else 0,
			"avg_hp_pct": int(roundf(float(td["hp_pct_sum"]) / float(al) * 100.0)) if int(td["alive"]) > 0 else 0,
			"by_type": td["by_type"],
		}

	var squads_out: Array = []
	for sid_v in squad_accum.keys():
		var sa: Dictionary = squad_accum[sid_v]
		if sa.has("center"):
			squads_out.append(sa)
		else:
			var c := maxi(int(sa["count"]), 1)
			squads_out.append({
				"squad_id": int(sa["squad_id"]),
				"team": int(sa["team"]),
				"count": int(sa["count"]),
				"type": str(sa["type"]),
				"center": [snappedf(float(sa["sx"]) / float(c), 0.1), snappedf(float(sa["sz"]) / float(c), 0.1)],
				"avg_hp_pct": int(roundf(float(sa["hp_sum"]) / float(c) * 100.0)),
				"avg_morale": int(roundf(float(sa["m_sum"]) / float(c))),
			})

	var duels_out: Array = []
	if bm.duel_mgr != null and bm.duel_mgr.has_method("get_active_duels_info"):
		for d in bm.duel_mgr.get_active_duels_info(bm):
			var ctr: Vector3 = d.get("center", Vector3.ZERO) as Vector3
			duels_out.append({
				"duel_id": int(d.get("id", 0)),
				"name_a": str(d.get("name_a", "")),
				"name_b": str(d.get("name_b", "")),
				"team_a": int(d.get("team_a", 0)),
				"team_b": int(d.get("team_b", 1)),
				"hp_a_pct": int(roundf(float(d.get("hp_a", 1.0)) * 100.0)),
				"hp_b_pct": int(roundf(float(d.get("hp_b", 1.0)) * 100.0)),
				"center": [snappedf(ctr.x, 0.1), snappedf(ctr.z, 0.1)],
			})

	var out := {
		"battle_phase": _phase_name(bm),
		"battle_over": bool(bm.battle_over),
		"elapsed_sim": snappedf(float(bm.battle_elapsed_sim), 0.01),
		"paused": bool(bm.battle_paused),
		"speed": snappedf(float(bm.battle_speed), 0.01),
		"map_half": float(GameWorld.map_half),
		"mega_sim_active": bool(bm.mega_sim_active),
		"teams": team_summary,
		"squads": squads_out,
		"active_duels": duels_out,
		"latest_event_id": _next_event_id - 1,
	}
	if include_units:
		out["units"] = units_out
	return _ok(out)


func _cmd_get_tactical_map(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	var w := clampi(int(p.get("width", 40)), 16, 80)
	var h := clampi(int(p.get("height", 20)), 10, 40)
	var mh := float(GameWorld.map_half)

	# Build terrain layer
	var grid: Array = []
	for gz in h:
		var row: Array = []
		var wz := lerpf(-mh, mh, (float(gz) + 0.5) / float(h))
		for gx in w:
			var wx := lerpf(-mh, mh, (float(gx) + 0.5) / float(w))
			var ch := "."
			if GameWorld.has_method("terrain_at"):
				var tname := str(GameWorld.terrain_at(wx, wz)).to_lower()
				if tname.contains("river") or tname.contains("water"):
					ch = "~"
				elif tname.contains("road"):
					ch = "="
				elif tname.contains("forest") or tname.contains("wood"):
					ch = "T"
				elif tname.contains("mud") or tname.contains("marsh"):
					ch = ":"
			if ch == "." and GameWorld.has_method("height_at") and float(GameWorld.height_at(wx, wz)) > 3.5:
				ch = "^"
			row.append(ch)
		grid.append(row)

	# Stamp buildings & units
	var b_counts := {} # Vector2i -> [blue_cnt, red_cnt]
	if bm.mega_sim_active and bm.mega_sim != null:
		var ms = bm.mega_sim
		for s in ms.unit_count:
			if int(ms.alive_arr[s]) != 1:
				continue
			var gx := clampi(int(((float(ms.pos_x[s]) + mh) / (2.0 * mh)) * float(w)), 0, w - 1)
			var gz := clampi(int(((float(ms.pos_z[s]) + mh) / (2.0 * mh)) * float(h)), 0, h - 1)
			var k := Vector2i(gx, gz)
			var c: Array = b_counts.get(k, [0, 0])
			if int(ms.team_arr[s]) == 0: c[0] = int(c[0]) + 1
			else: c[1] = int(c[1]) + 1
			b_counts[k] = c
	else:
		for u in bm._all_units:
			if u == null or not is_instance_valid(u) or u.dead:
				continue
			var gx := clampi(int(((u.global_position.x + mh) / (2.0 * mh)) * float(w)), 0, w - 1)
			var gz := clampi(int(((u.global_position.z + mh) / (2.0 * mh)) * float(h)), 0, h - 1)
			if u.is_building:
				grid[gz][gx] = "#"
				continue
			var k := Vector2i(gx, gz)
			var c: Array = b_counts.get(k, [0, 0])
			if int(u.team) == 0: c[0] = int(c[0]) + 1
			else: c[1] = int(c[1]) + 1
			b_counts[k] = c

	for k_v in b_counts.keys():
		var k: Vector2i = k_v
		var c: Array = b_counts[k]
		var nb := int(c[0]); var nr := int(c[1])
		if nb > 0 and nr > 0:
			grid[k.y][k.x] = "X" # melee clash
		elif nb >= 5:
			grid[k.y][k.x] = "B"
		elif nb > 0:
			grid[k.y][k.x] = "b"
		elif nr >= 5:
			grid[k.y][k.x] = "R"
		elif nr > 0:
			grid[k.y][k.x] = "r"

	# Stamp active duels as '*'
	if bm.duel_mgr != null and bm.duel_mgr.has_method("get_active_duels_info"):
		for d in bm.duel_mgr.get_active_duels_info(bm):
			var ctr: Vector3 = d.get("center", Vector3.ZERO) as Vector3
			var gx := clampi(int(((ctr.x + mh) / (2.0 * mh)) * float(w)), 0, w - 1)
			var gz := clampi(int(((ctr.z + mh) / (2.0 * mh)) * float(h)), 0, h - 1)
			grid[gz][gx] = "*"

	var lines: Array[String] = []
	for row in grid:
		lines.append("".join(PackedStringArray(row)))
	return _ok({
		"map_half": mh,
		"x_range": [-mh, mh],
		"z_range": [-mh, mh],
		"legend": ". open | = road | ~ river | ^ hill | T forest | # building | b/B Blue(team0) | r/R Red(team1) | X clash | * duel",
		"ascii": "\n".join(lines),
	})


func _cmd_get_events(p: Dictionary) -> Dictionary:
	var since_id := int(p.get("since_id", 0))
	var out: Array = []
	for ev in _events:
		if int(ev["id"]) > since_id:
			out.append(ev)
	return _ok({"events": out, "latest_event_id": _next_event_id - 1})


# ---------------------------------------------------------------------------
# Team-Scoped Tactical Order Commands (Blue = 0, Red = 1)
# ---------------------------------------------------------------------------

func _cmd_issue_move(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	var team := int(p.get("team", 0))
	if team != 0 and team != 1:
		return _err("team must be 0 (Blue) or 1 (Red)")
	if not (p.get("target") is Array) or (p["target"] as Array).size() < 2:
		return _err("target must be [x, z]")
	var t_arr: Array = p["target"]
	var pt := Vector3(float(t_arr[0]), 0.0, float(t_arr[1]))
	pt = FormationLayout.clamp_map_point(pt, GameWorld.map_half)
	var has_line := p.has("line_end") and p["line_end"] is Array and (p["line_end"] as Array).size() >= 2
	var pt_b := pt
	if has_line:
		var b_arr: Array = p["line_end"]
		pt_b = FormationLayout.clamp_map_point(Vector3(float(b_arr[0]), 0.0, float(b_arr[1])), GameWorld.map_half)

	if bm.mega_sim_active and bm.mega_sim != null:
		var slots := _resolve_mega_slots(bm, team, p)
		if slots.is_empty():
			return _err("No living units matched for team %d" % team)
		var goals := PackedVector3Array()
		var n := slots.size()
		goals.resize(n)
		var cols := maxi(int(ceilf(sqrt(float(n)))), 1)
		for i in n:
			var g := pt
			if has_line and n > 1:
				g = pt.lerp(pt_b, float(i) / float(n - 1))
			else:
				var cx := i % cols
				var cz := i / cols
				g = pt + Vector3((float(cx) - float(cols - 1) * 0.5) * 2.6, 0.0, float(cz) * 2.6)
			if bm.battle_phase == bm.BattlePhase.DEPLOYMENT:
				g = _clamp_team_deploy(bm, team, g)
			goals[i] = g
		bm.mega_sim.issue_move_orders(slots, goals)
		return _ok({"ordered": n, "team": team, "mode": "line" if has_line else "move"})

	var units := _resolve_team_units(bm, team, p)
	if units.is_empty():
		return _err("No living units matched for team %d" % team)
	if bm.battle_phase == bm.BattlePhase.DEPLOYMENT:
		pt = _clamp_team_deploy(bm, team, pt)
		pt_b = _clamp_team_deploy(bm, team, pt_b)

	if has_line:
		var out_slots: Array = []
		FormationLayout.line_place_entries(units, bm.squad_shapes, pt, pt_b, true, out_slots, bm.formation_spacing, GameWorld.map_half)
		if bm.battle_phase == bm.BattlePhase.DEPLOYMENT:
			for u in units:
				u.global_position = _clamp_team_deploy(bm, team, u.target_pos)
				u.command_halt()
	else:
		var targets := FormationLayout.order_targets(units, pt, bm.squad_shapes, bm.formation_spacing, GameWorld.map_half)
		for u in units:
			var id: int = u.get_instance_id()
			var dest: Vector3 = targets.get(id, pt) as Vector3
			if bm.battle_phase == bm.BattlePhase.DEPLOYMENT:
				u.global_position = _clamp_team_deploy(bm, team, dest)
				u.command_halt()
			else:
				u.command_move(pt, dest - pt)
	if bm.battle_phase == bm.BattlePhase.DEPLOYMENT:
		bm._rebuild_grid()
		if bm.unit_renderer != null:
			bm.unit_renderer.mark_dirty()
	return _ok({"ordered": units.size(), "team": team, "mode": "line" if has_line else "move"})


func _cmd_issue_attack(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	var team := int(p.get("team", 0))
	if team != 0 and team != 1:
		return _err("team must be 0 or 1")
	var enemy_team := 1 - team

	if bm.mega_sim_active and bm.mega_sim != null:
		var slots := _resolve_mega_slots(bm, team, p)
		if slots.is_empty():
			return _err("No living attackers matched for team %d" % team)
		var target_slot := int(p.get("target_unit_id", -1))
		if target_slot < 0 and p.has("target_squad_id"):
			var tsid := int(p["target_squad_id"])
			if bm.mega_squads.has(tsid):
				for s_v in (bm.mega_squads[tsid] as PackedInt32Array):
					if int(bm.mega_sim.alive_arr[s_v]) == 1 and int(bm.mega_sim.team_arr[s_v]) == enemy_team:
						target_slot = s_v; break
		if target_slot < 0:
			return _err("Specify target_unit_id or target_squad_id")
		bm.mega_sim.issue_attack_order(slots, target_slot)
		return _ok({"ordered": slots.size(), "team": team, "target_unit_id": target_slot})

	var attackers := _resolve_team_units(bm, team, p)
	if attackers.is_empty():
		return _err("No living attackers matched for team %d" % team)

	var target = null
	var tid := int(p.get("target_unit_id", -1))
	var tsid := int(p.get("target_squad_id", -1))
	for u in bm._all_units:
		if u == null or not is_instance_valid(u) or u.dead:
			continue
		if int(u.team) != enemy_team:
			continue
		if tid >= 0 and int(u.sim_index) == tid:
			target = u; break
		if tsid >= 0 and int(u.squad_id) == tsid:
			target = u; break
	if target == null:
		return _err("No living enemy target found")

	var rm := str(p.get("ranged_mode", "")).to_lower()
	for u in attackers:
		var use_ranged := bool(u.volley_mode)
		if rm == "volley": use_ranged = true
		elif rm == "charge": use_ranged = false
		u.command_attack(target, use_ranged)
		if int(u.squad_id) >= 0:
			bm.squad_shapes.erase(int(u.squad_id))
	return _ok({"ordered": attackers.size(), "team": team, "target_unit_id": int(target.sim_index)})


func _cmd_set_stance(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	var team := int(p.get("team", 0))
	var stance := str(p.get("stance", "")).strip_edges().to_lower()
	if bm.mega_sim_active and bm.mega_sim != null:
		var slots := _resolve_mega_slots(bm, team, p)
		if slots.is_empty():
			return _err("No living units matched for team %d" % team)
		match stance:
			"halt": bm.mega_sim.issue_halt(slots)
			"free_roam": bm.mega_sim.issue_free_roam(slots)
			"retreat": bm.mega_sim.issue_retreat(slots)
			"volley": bm.mega_sim.set_volley(slots, true)
			"charge": bm.mega_sim.set_volley(slots, false)
			"snipe": bm.mega_sim.set_snipe(slots, true)
			"at_will": bm.mega_sim.set_snipe(slots, false)
			_: return _err("Unknown stance: %s" % stance)
		return _ok({"updated": slots.size(), "team": team, "stance": stance})

	var units := _resolve_team_units(bm, team, p)
	if units.is_empty():
		return _err("No living units matched for team %d" % team)
	var mh := float(GameWorld.map_half)
	for u in units:
		match stance:
			"halt": u.command_halt()
			"free_roam": u.command_free_roam()
			"retreat":
				var ex := (-mh - 2.0) if team == 0 else (mh + 2.0)
				u.command_retreat(Vector3(ex, 0.0, clampf(u.global_position.z, -mh + 4.0, mh - 4.0)))
			"volley": u.volley_mode = true
			"charge": u.volley_mode = false
			"snipe": u.snipe_mode = true
			"at_will": u.snipe_mode = false
			_: return _err("Unknown stance: %s" % stance)
	return _ok({"updated": units.size(), "team": team, "stance": stance})


func _cmd_use_ability(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	var team := int(p.get("team", 0))
	var units := _resolve_team_units(bm, team, p)
	var want_ab := str(p.get("ability_id", "")).strip_edges()
	var activated := 0
	for u in units:
		if not (u.abilities is Array):
			continue
		for ab in (u.abilities as Array):
			if not (ab is Dictionary):
				continue
			if not want_ab.is_empty() and str(ab.get("id", "")) != want_ab:
				continue
			if u.use_ability(ab):
				activated += 1
				break
	return _ok({"activated": activated, "team": team})


func _cmd_manage_squad(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null:
		return _err("No active BattleManager scene")
	var team := int(p.get("team", 0))
	var action := str(p.get("action", "")).strip_edges().to_lower()
	if action == "create":
		var units := _resolve_team_units(bm, team, p)
		if units.is_empty():
			return _err("No units matched to create squad")
		var sid: int = bm._create_squad(units, team)
		return _ok({"squad_id": sid, "count": units.size(), "team": team})
	elif action == "disband":
		var sid := int(p.get("squad_id", -1))
		if sid < 0 or not bm.squads.has(sid):
			return _err("Invalid squad_id")
		if int(bm.squad_teams.get(sid, -1)) != team:
			return _err("Squad %d does not belong to team %d" % [sid, team])
		bm._disband_squad(sid)
		return _ok({"disbanded": sid})
	elif action == "formation":
		var kind := str(p.get("formation", "line")).to_lower()
		var units := _resolve_team_units(bm, team, p)
		if units.is_empty():
			return _err("No units matched for formation")
		var n := FormationLayout.apply_formation(units, bm.squad_shapes, kind,
				get_viewport().get_camera_3d(), bm.formation_spacing, GameWorld.map_half)
		return _ok({"formation": kind, "ordered": n})
	return _err("Unknown squad action: %s" % action)


func _cmd_focus_duel(p: Dictionary) -> Dictionary:
	var bm = _get_battle_manager()
	if bm == null or bm.duel_mgr == null:
		return _err("No active BattleManager")
	var duels: Array = bm.duel_mgr.get_active_duels_info(bm)
	if duels.is_empty():
		return _err("No active duels right now")
	var want_id := int(p.get("duel_id", -1))
	var chosen: Dictionary = duels[0]
	for d in duels:
		if want_id >= 0 and int(d.get("id", -1)) == want_id:
			chosen = d; break
	var ctr: Vector3 = chosen.get("center", Vector3.ZERO) as Vector3
	var cam := get_viewport().get_camera_3d()
	if cam != null:
		cam.global_position = ctr + Vector3(0.0, 4.5, 7.5)
		cam.look_at(ctr + Vector3(0.0, 1.1, 0.0), Vector3.UP)
	return _ok({"focused_duel_id": int(chosen.get("id", 0)), "center": [snappedf(ctr.x, 0.1), snappedf(ctr.z, 0.1)]})


# ---------------------------------------------------------------------------
# Character Creator Live Sculpting Commands
# ---------------------------------------------------------------------------

func _cmd_creator_list_presets() -> Dictionary:
	CharacterRegistry.ensure_loaded()
	var out: Array = []
	for p in CharacterRegistry.list_presets(true):
		out.append({
			"preset_id": int(p.get("preset_id", -1)),
			"key": str(p.get("key", "")),
			"display_name": str(p.get("display_name", "")),
			"gender": str(p.get("gender", "neutral")),
			"morph_backend": str(p.get("morph_backend", "fast_curated")),
			"is_custom": bool(p.get("is_custom", false)),
		})
	return _ok({"presets": out})


func _cmd_creator_load_preset(p: Dictionary) -> Dictionary:
	var cc = _get_creator()
	if cc == null:
		return _err("CharacterCreator scene is not open (call creator_open first)")
	var pid := int(p.get("preset_id", -1))
	cc._load_preset_into_editor(pid)
	return _ok({"preset_id": int(cc._working_preset.get("preset_id", -1)), "display_name": str(cc._working_preset.get("display_name", ""))})


func _cmd_creator_set_morphs(p: Dictionary) -> Dictionary:
	var cc = _get_creator()
	if cc == null:
		return _err("CharacterCreator scene is not open")
	if p.has("backend"):
		cc._working_preset["morph_backend"] = str(p["backend"])
	if p.has("gender"):
		cc._working_preset["gender"] = str(p["gender"])
	if p.has("symmetry") and cc._gnm352_symmetry_toggle != null:
		cc._gnm352_symmetry_toggle.button_pressed = bool(p["symmetry"])
	if p.has("curated") and p["curated"] is Dictionary:
		for k in (p["curated"] as Dictionary).keys():
			cc._on_morph_changed(str(k), float((p["curated"] as Dictionary)[k]))
	if p.has("gnm352") and p["gnm352"] is Dictionary:
		for k in (p["gnm352"] as Dictionary).keys():
			cc._on_gnm352_changed(str(k), float((p["gnm352"] as Dictionary)[k]))
	if p.has("colors") and p["colors"] is Dictionary:
		for cf in (p["colors"] as Dictionary).keys():
			cc._working_preset[str(cf)] = str((p["colors"] as Dictionary)[cf])
	cc._sync_ui_from_working()
	var bake: Dictionary = cc._rebuild_preview()
	return _ok({
		"used_full_gnm": bool(bake.get("used_full_gnm", false)),
		"kept_triangles": int(bake.get("kept_triangles", 0)),
		"culled_triangles": int(bake.get("culled_triangles", 0)),
	})


func _cmd_creator_set_outfits(p: Dictionary) -> Dictionary:
	var cc = _get_creator()
	if cc == null:
		return _err("CharacterCreator scene is not open")
	var slots: Dictionary = p.get("slots", {}) if p.get("slots") is Dictionary else {}
	for sname in slots.keys():
		cc._on_slot_changed(str(sname), str(slots[sname]))
	cc._sync_ui_from_working()
	cc._rebuild_preview()
	return _ok({"outfit_slots": cc._working_preset.get("outfit_slots", {})})


func _cmd_creator_set_camera(p: Dictionary) -> Dictionary:
	var cc = _get_creator()
	if cc == null:
		return _err("CharacterCreator scene is not open")
	if p.has("yaw"):
		cc._orbit_yaw = float(p["yaw"])
	var dist := float(p.get("dist", cc._cam_dist))
	var fy := float(p.get("focus_y", cc._focus_offset.y))
	var pitch := float(p.get("pitch", cc._orbit_pitch))
	cc._set_camera_preset(dist, fy, pitch)
	if p.has("anim"):
		cc._select_anim_by_key(str(p["anim"]))
	return _ok({"yaw": cc._orbit_yaw, "pitch": cc._orbit_pitch, "dist": cc._cam_dist, "focus_y": cc._focus_offset.y})


func _cmd_creator_save_preset(p: Dictionary) -> Dictionary:
	var cc = _get_creator()
	if cc == null:
		return _err("CharacterCreator scene is not open")
	if p.has("display_name") and not str(p["display_name"]).is_empty():
		cc._working_preset["display_name"] = str(p["display_name"])
	var saved: Dictionary = cc._on_save_preset()
	var pid := int(saved.get("preset_id", -1))
	if p.has("set_as_commander_team"):
		var tm := int(p["set_as_commander_team"])
		var gs := get_node_or_null("/root/GameSetup")
		if gs != null and (tm == 0 or tm == 1):
			gs.team_commanders[tm] = pid
	return _ok({"preset_id": pid, "display_name": str(saved.get("display_name", ""))})


# ---------------------------------------------------------------------------
# Config-Gated Automated Playtest & QA Tools (`TW_MCP_ENABLE_QA=1`)
# ---------------------------------------------------------------------------

func _cmd_qa_camera_move(p: Dictionary) -> Dictionary:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return _err("No active Camera3D")
	if p.has("pos") and p["pos"] is Array and (p["pos"] as Array).size() >= 3:
		var a: Array = p["pos"]
		cam.global_position = Vector3(float(a[0]), float(a[1]), float(a[2]))
	if p.has("look_at") and p["look_at"] is Array and (p["look_at"] as Array).size() >= 3:
		var l: Array = p["look_at"]
		cam.look_at(Vector3(float(l[0]), float(l[1]), float(l[2])), Vector3.UP)
	elif p.has("yaw_deg") or p.has("pitch_deg"):
		cam.rotation_degrees = Vector3(float(p.get("pitch_deg", cam.rotation_degrees.x)), float(p.get("yaw_deg", cam.rotation_degrees.y)), 0.0)
	return _ok({"pos": [snappedf(cam.global_position.x, 0.01), snappedf(cam.global_position.y, 0.01), snappedf(cam.global_position.z, 0.01)]})


func _cmd_qa_get_perf_telemetry() -> Dictionary:
	var cur := get_tree().current_scene
	var bm = _get_battle_manager()
	var out := {
		"fps": Engine.get_frames_per_second(),
		"draw_calls": RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME),
		"primitives": RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME),
		"scene": cur.scene_file_path if cur != null else "",
	}
	if bm != null and bm.unit_renderer != null and bm.unit_renderer.has_method("get_lod_stats"):
		out["lod"] = bm.unit_renderer.get_lod_stats()
	if bm != null:
		out["mega_sim_active"] = bool(bm.mega_sim_active)
		out["elapsed_sim"] = snappedf(float(bm.battle_elapsed_sim), 0.01)
	return _ok(out)


func _cmd_qa_list_ui_buttons() -> Dictionary:
	var cur := get_tree().current_scene
	if cur == null:
		return _ok({"buttons": []})
	var btns: Array = []
	var stack: Array = [cur]
	while not stack.is_empty():
		var n = stack.pop_back()
		if n is BaseButton and (n as Control).is_visible_in_tree():
			var b := n as BaseButton
			var r := b.get_global_rect()
			btns.append({
				"name": String(b.name),
				"text": str(b.text) if b is Button else "",
				"disabled": b.disabled,
				"rect": [int(r.position.x), int(r.position.y), int(r.size.x), int(r.size.y)],
			})
		for c in n.get_children():
			stack.append(c)
	return _ok({"buttons": btns})


func _cmd_qa_click_button(p: Dictionary) -> Dictionary:
	var cur := get_tree().current_scene
	if cur == null:
		return _err("No active scene")
	var want_name := str(p.get("name", "")).strip_edges()
	var want_text := str(p.get("text", "")).strip_edges().to_lower()
	var stack: Array = [cur]
	while not stack.is_empty():
		var n = stack.pop_back()
		if n is BaseButton and (n as Control).is_visible_in_tree() and not (n as BaseButton).disabled:
			var b := n as BaseButton
			var ok_n := (not want_name.is_empty()) and String(b.name) == want_name
			var ok_t := (not want_text.is_empty()) and (b is Button) and str((b as Button).text).to_lower().contains(want_text)
			if ok_n or ok_t:
				if b.toggle_mode:
					b.button_pressed = not b.button_pressed
				b.pressed.emit()
				return _ok({"clicked": String(b.name), "text": str((b as Button).text) if b is Button else ""})
		for c in n.get_children():
			stack.append(c)
	return _err("Button not found (name='%s', text='%s')" % [want_name, want_text])


func _cmd_qa_set_setting(p: Dictionary) -> Dictionary:
	var key := str(p.get("key", "")).strip_edges()
	if key.is_empty():
		return _err("Missing setting key")
	Settings.ensure_loaded()
	Settings._set_nested(Settings.DATA, key, p.get("value"))
	return _ok({"key": key, "value": p.get("value")})
