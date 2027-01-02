#!/usr/bin/env python3
"""Agent-vs-Agent Total War Match Runner (WEGO Stepped & Real-Time Modes).

Launches one Godot battle instance with `MCPBridge` enabled and pits two
independent commanders — Blue (Team 0) vs. Red (Team 1) — against each other
with strict team-ownership isolation.

Supports:
  * WEGO simultaneous turns (default): both commanders inspect state and issue
    orders while paused, then Godot advances `--step-seconds` live on screen.
  * Real-time mode (`--mode realtime`): Godot runs continuously at `--speed`
    while both commanders poll and issue live orders every `--step-seconds`.
  * Built-in tactical commander policies (`hammer_and_anvil`, `defensive_volley`,
    `aggressive_flank`) OR custom external agent commands (`cmd:<command>`),
    which read `{team, turn, state, tactical_map, events}` JSON on stdin and
    output `{"orders": [{"tool": "issue_move", "args": {...}}, ...]}` on stdout.

Example:
    python tools/agent_arena.py --mode wego --blue hammer_and_anvil --red defensive_volley
    python tools/agent_arena.py --mode realtime --speed 1.5 --headless --max-turns 12
"""

from __future__ import annotations

import argparse
import json
import math
import os
import subprocess
import sys
import time
from typing import Any, Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tw_mcp_client import DEFAULT_PROJECT_DIR, GodotBridgeClient


TEAM_TOOLS = {"issue_move", "issue_attack", "set_stance", "use_ability", "manage_squad"}


def _dist2(a: List[float], b: List[float]) -> float:
    return (a[0] - b[0]) ** 2 + (a[1] - b[1]) ** 2


def _nearest_enemy(pos: List[float], enemies: List[Dict[str, Any]], prefer_types: Optional[set] = None) -> Optional[Dict[str, Any]]:
    best = None
    best_d = 1e18
    for e in enemies:
        d = _dist2(pos, e["pos"])
        if prefer_types and e.get("type") in prefer_types:
            d *= 0.45
        if d < best_d:
            best_d = d
            best = e
    return best


def _policy_hammer_and_anvil(team: int, turn: int, state: Dict[str, Any]) -> List[Dict[str, Any]]:
    """Infantry pins enemy center, archers volley, cavalry flanks wide around the wings."""
    units = state.get("units", [])
    mine = [u for u in units if u["team"] == team and not u.get("routed")]
    enemies = [u for u in units if u["team"] != team]
    if not mine or not enemies:
        return []

    orders: List[Dict[str, Any]] = []
    cx = sum(e["pos"][0] for e in enemies) / len(enemies)
    cz = sum(e["pos"][1] for e in enemies) / len(enemies)
    sign = 1.0 if team == 0 else -1.0

    infantry = [u for u in mine if u["type"] in ("sword", "spear", "pike", "axemen")]
    ranged = [u for u in mine if u["type"] in ("archer", "javelin")]
    cavalry = [u for u in mine if u["type"] == "cavalry"]

    if turn == 0:
        # Deploy / opening line formation
        if infantry:
            orders.append({
                "tool": "issue_move",
                "args": {
                    "unit_ids": [u["id"] for u in infantry],
                    "target": [-sign * 14.0, -14.0],
                    "line_end": [-sign * 14.0, 14.0],
                },
            })
        if ranged:
            orders.append({"tool": "set_stance", "args": {"unit_ids": [u["id"] for u in ranged], "stance": "volley"}})
            orders.append({
                "tool": "issue_move",
                "args": {
                    "unit_ids": [u["id"] for u in ranged],
                    "target": [-sign * 24.0, -10.0],
                    "line_end": [-sign * 24.0, 10.0],
                },
            })
        if cavalry:
            orders.append({
                "tool": "issue_move",
                "args": {"unit_ids": [u["id"] for u in cavalry], "target": [0.0, 26.0 * sign]},
            })
        return orders

    # Infantry engages closest front-line threat
    if infantry:
        t_front = _nearest_enemy([cx, cz], enemies, {"sword", "spear", "pike"})
        if t_front:
            orders.append({
                "tool": "issue_attack",
                "args": {"unit_ids": [u["id"] for u in infantry], "target_unit_id": t_front["id"]},
            })
        ready_inf = [u["id"] for u in infantry if u.get("ability_ready")]
        if ready_inf and turn >= 2:
            orders.append({"tool": "use_ability", "args": {"unit_ids": ready_inf}})

    # Ranged focuses enemy archers/cavalry while holding volley stance
    if ranged:
        t_rng = _nearest_enemy([cx, cz], enemies, {"archer", "javelin", "cavalry"})
        if t_rng:
            orders.append({
                "tool": "issue_attack",
                "args": {"unit_ids": [u["id"] for u in ranged], "target_unit_id": t_rng["id"], "ranged_mode": "volley"},
            })

    # Cavalry swings wide on turn 1, then charges enemy ranged rear from turn 2+
    if cavalry:
        if turn == 1:
            orders.append({
                "tool": "issue_move",
                "args": {"unit_ids": [u["id"] for u in cavalry], "target": [cx + sign * 8.0, cz + 22.0 * sign]},
            })
        else:
            t_rear = _nearest_enemy([cx, cz], enemies, {"archer", "javelin"})
            if t_rear:
                orders.append({
                    "tool": "issue_attack",
                    "args": {"unit_ids": [u["id"] for u in cavalry], "target_unit_id": t_rear["id"]},
                })
            ready_cav = [u["id"] for u in cavalry if u.get("ability_ready")]
            if ready_cav:
                orders.append({"tool": "use_ability", "args": {"unit_ids": ready_cav}})
    return orders


def _policy_defensive_volley(team: int, turn: int, state: Dict[str, Any]) -> List[Dict[str, Any]]:
    """Holds a tight pike/spear defensive wall protecting massed volley archers."""
    units = state.get("units", [])
    mine = [u for u in units if u["team"] == team and not u.get("routed")]
    enemies = [u for u in units if u["team"] != team]
    if not mine or not enemies:
        return []

    orders: List[Dict[str, Any]] = []
    sign = 1.0 if team == 0 else -1.0
    front = [u for u in mine if u["type"] in ("pike", "spear", "sword", "axemen")]
    ranged = [u for u in mine if u["type"] in ("archer", "javelin")]
    cav = [u for u in mine if u["type"] == "cavalry"]

    if turn <= 1:
        if front:
            orders.append({
                "tool": "issue_move",
                "args": {
                    "unit_ids": [u["id"] for u in front],
                    "target": [-sign * 20.0, -12.0],
                    "line_end": [-sign * 20.0, 12.0],
                },
            })
        if ranged:
            orders.append({"tool": "set_stance", "args": {"unit_ids": [u["id"] for u in ranged], "stance": "volley"}})
            orders.append({
                "tool": "issue_move",
                "args": {
                    "unit_ids": [u["id"] for u in ranged],
                    "target": [-sign * 30.0, -10.0],
                    "line_end": [-sign * 30.0, 10.0],
                },
            })
    if ranged:
        r_cx = sum(u["pos"][0] for u in ranged) / len(ranged)
        r_cz = sum(u["pos"][1] for u in ranged) / len(ranged)
        t_close = _nearest_enemy([r_cx, r_cz], enemies, {"cavalry", "axemen"})
        if t_close:
            orders.append({
                "tool": "issue_attack",
                "args": {"unit_ids": [u["id"] for u in ranged], "target_unit_id": t_close["id"], "ranged_mode": "volley"},
            })
        ready_r = [u["id"] for u in ranged if u.get("ability_ready")]
        if ready_r and turn >= 1:
            orders.append({"tool": "use_ability", "args": {"unit_ids": ready_r}})
    if turn >= 2 and front:
        f_cx = sum(u["pos"][0] for u in front) / len(front)
        f_cz = sum(u["pos"][1] for u in front) / len(front)
        t_near = _nearest_enemy([f_cx, f_cz], enemies)
        if t_near and _dist2([f_cx, f_cz], t_near["pos"]) < 28.0 ** 2:
            orders.append({"tool": "issue_attack", "args": {"unit_ids": [u["id"] for u in front], "target_unit_id": t_near["id"]}})
    if cav:
        c_cx = sum(u["pos"][0] for u in cav) / len(cav)
        c_cz = sum(u["pos"][1] for u in cav) / len(cav)
        t_cav = _nearest_enemy([c_cx, c_cz], enemies, {"cavalry", "archer"})
        if t_cav:
            orders.append({"tool": "issue_attack", "args": {"unit_ids": [u["id"] for u in cav], "target_unit_id": t_cav["id"]}})
    return orders


def _policy_aggressive_flank(team: int, turn: int, state: Dict[str, Any]) -> List[Dict[str, Any]]:
    """All-out enveloping assault with double-wing pincer and abilities on cooldown."""
    units = state.get("units", [])
    mine = [u for u in units if u["team"] == team and not u.get("routed")]
    enemies = [u for u in units if u["team"] != team]
    if not mine or not enemies:
        return []
    orders: List[Dict[str, Any]] = []
    ready = [u["id"] for u in mine if u.get("ability_ready")]
    if ready and turn >= 1:
        orders.append({"tool": "use_ability", "args": {"unit_ids": ready}})
    cx = sum(u["pos"][0] for u in mine) / len(mine)
    cz = sum(u["pos"][1] for u in mine) / len(mine)
    t_main = _nearest_enemy([cx, cz], enemies)
    if t_main:
        orders.append({"tool": "issue_attack", "args": {"unit_ids": [u["id"] for u in mine], "target_unit_id": t_main["id"]}})
    return orders


BUILTIN_POLICIES = {
    "hammer_and_anvil": _policy_hammer_and_anvil,
    "defensive_volley": _policy_defensive_volley,
    "aggressive_flank": _policy_aggressive_flank,
}


def run_commander(
    policy_spec: str,
    team: int,
    turn: int,
    state: Dict[str, Any],
    tactical_map: Dict[str, Any],
    events: List[Dict[str, Any]],
) -> List[Dict[str, Any]]:
    if policy_spec in BUILTIN_POLICIES:
        return BUILTIN_POLICIES[policy_spec](team, turn, state)
    if policy_spec.startswith("cmd:"):
        cmd = policy_spec[4:].strip()
        payload = json.dumps({
            "team": team,
            "turn": turn,
            "state": state,
            "tactical_map": tactical_map,
            "events": events,
        })
        proc = subprocess.run(cmd, input=payload, text=True, shell=True, capture_output=True, timeout=60)
        if proc.returncode != 0:
            raise RuntimeError(f"Commander command failed (team={team}): {proc.stderr.strip()}")
        parsed = json.loads(proc.stdout.strip() or "{}")
        return list(parsed.get("orders", []))
    raise ValueError(f"Unknown policy '{policy_spec}'. Choose from {list(BUILTIN_POLICIES)} or 'cmd:<shell>'")


def apply_team_orders(client: GodotBridgeClient, team: int, orders: List[Dict[str, Any]]) -> Tuple[int, List[str]]:
    applied = 0
    errors: List[str] = []
    for order in orders:
        tool = str(order.get("tool", ""))
        args = dict(order.get("args") or {})
        if tool not in TEAM_TOOLS:
            errors.append(f"Rejected non-team tool '{tool}'")
            continue
        # Strictly force team ownership so neither agent can command enemy units!
        args["team"] = team
        try:
            client.call(tool, args)
            applied += 1
        except Exception as exc:
            errors.append(f"{tool}: {exc}")
    return applied, errors


def run_match(args: argparse.Namespace) -> Dict[str, Any]:
    client = GodotBridgeClient(
        port=args.port,
        godot_bin=args.godot_bin or None,
        project_dir=args.project,
        enable_qa=args.enable_qa,
    )
    transcript: List[Dict[str, Any]] = []
    try:
        if not args.attach:
            client.launch_game(
                headless=args.headless,
                scene="res://main.tscn",
                resolution=args.resolution,
                map_path=args.map_path,
                enable_qa=args.enable_qa,
            )
        else:
            client.connect()

        battle_cfg: Dict[str, Any] = {
            "auto_start": False,
            "start_paused": True,
            "team0_commander": args.blue_commander,
            "team1_commander": args.red_commander,
        }
        if args.map_path:
            battle_cfg["map_path"] = args.map_path
        state = client.call("start_new_battle", battle_cfg)

        # Turn 0: Deployment Phase (both commanders deploy simultaneously!)
        tmap = client.call("get_tactical_map", {"width": 40, "height": 20})
        state_full = client.call("get_battle_state", {"include_units": True})
        b_orders = run_commander(args.blue, 0, 0, state_full, tmap, [])
        r_orders = run_commander(args.red, 1, 0, state_full, tmap, [])
        b_ok, b_err = apply_team_orders(client, 0, b_orders)
        r_ok, r_err = apply_team_orders(client, 1, r_orders)
        print(f"[Turn 0 / DEPLOY] Blue({args.blue})={b_ok} orders | Red({args.red})={r_ok} orders")

        client.call("start_battle")
        if args.mode == "realtime":
            client.call("set_speed", {"speed": args.speed, "paused": False})

        last_ev_id = 0
        for turn in range(1, args.max_turns + 1):
            state_full = client.call("get_battle_state", {"include_units": True})
            if state_full.get("battle_over") or state_full.get("battle_phase") in ("ENDED", "VICTORY_PENDING"):
                break
            tmap = client.call("get_tactical_map", {"width": 40, "height": 20})
            ev_res = client.call("get_events", {"since_id": last_ev_id})
            evs = ev_res.get("events", [])
            last_ev_id = int(ev_res.get("latest_event_id", last_ev_id))

            b_orders = run_commander(args.blue, 0, turn, state_full, tmap, evs)
            r_orders = run_commander(args.red, 1, turn, state_full, tmap, evs)
            b_ok, b_err = apply_team_orders(client, 0, b_orders)
            r_ok, r_err = apply_team_orders(client, 1, r_orders)

            if args.mode == "wego":
                step_res = client.call("step_simulation", {
                    "seconds": args.step_seconds,
                    "speed": args.speed,
                    "pause_after": True,
                })
                new_evs = step_res.get("new_events", [])
                cur_state = step_res.get("state", {})
            else:
                time.sleep(max(args.step_seconds / max(args.speed, 0.25), 0.25))
                cur_state = client.call("get_battle_state", {"include_units": False})
                ev_res2 = client.call("get_events", {"since_id": last_ev_id})
                new_evs = ev_res2.get("events", [])
                last_ev_id = int(ev_res2.get("latest_event_id", last_ev_id))

            t0 = cur_state.get("teams", {}).get("0", {})
            t1 = cur_state.get("teams", {}).get("1", {})
            duels = len(cur_state.get("active_duels", []))
            line = (
                f"[Turn {turn:02d} | t={cur_state.get('elapsed_sim', 0):.1f}s] "
                f"Blue: {t0.get('alive', 0)}/{t0.get('initial', 0)} (morale {t0.get('avg_morale', 0)}) | "
                f"Red: {t1.get('alive', 0)}/{t1.get('initial', 0)} (morale {t1.get('avg_morale', 0)}) | "
                f"Duels: {duels} | Events: {len(new_evs)}"
            )
            print(line)
            transcript.append({
                "turn": turn,
                "elapsed_sim": cur_state.get("elapsed_sim", 0.0),
                "blue_orders": b_ok,
                "red_orders": r_ok,
                "blue_errors": b_err,
                "red_errors": r_err,
                "teams": cur_state.get("teams", {}),
                "new_events": new_evs,
            })
            if cur_state.get("battle_over") or cur_state.get("battle_phase") in ("ENDED", "VICTORY_PENDING"):
                break

        final_state = client.call("get_battle_state", {"include_units": False})
        t0 = final_state.get("teams", {}).get("0", {})
        t1 = final_state.get("teams", {}).get("1", {})
        winner = "DRAW"
        if t0.get("alive", 0) > t1.get("alive", 0):
            winner = f"BLUE ({args.blue})"
        elif t1.get("alive", 0) > t0.get("alive", 0):
            winner = f"RED ({args.red})"
        summary = {
            "mode": args.mode,
            "blue": args.blue,
            "red": args.red,
            "winner": winner,
            "elapsed_sim": final_state.get("elapsed_sim", 0.0),
            "battle_phase": final_state.get("battle_phase", ""),
            "teams": final_state.get("teams", {}),
            "turns_played": len(transcript),
            "transcript": transcript,
        }
        print(f"=== MATCH COMPLETE: {winner} at t={summary['elapsed_sim']:.1f}s ===")
        if args.out_json:
            with open(args.out_json, "w", encoding="utf-8") as f:
                json.dump(summary, f, indent=2)
        return summary
    finally:
        if not args.attach and not args.keep_open:
            client.stop_game()
        else:
            client.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="Godot Total War Clone — Agent-vs-Agent Match Runner")
    parser.add_argument("--mode", choices=["wego", "realtime"], default="wego", help="Pacing mode (default: wego)")
    parser.add_argument("--blue", default="hammer_and_anvil", help="Team 0 commander policy or 'cmd:<shell>'")
    parser.add_argument("--red", default="defensive_volley", help="Team 1 commander policy or 'cmd:<shell>'")
    parser.add_argument("--blue-commander", type=int, default=101, help="Blue character preset_id (default: 101 Guan Yu)")
    parser.add_argument("--red-commander", type=int, default=104, help="Red character preset_id (default: 104 Diaochan)")
    parser.add_argument("--step-seconds", type=float, default=5.0, help="Battle seconds per WEGO step or real-time poll")
    parser.add_argument("--speed", type=float, default=2.0, help="Battle speed multiplier (0.25 - 4.0)")
    parser.add_argument("--max-turns", type=int, default=15, help="Maximum turns to simulate")
    parser.add_argument("--map-path", default="", help="Optional map path (e.g. res://data/maps/highland_pass.json)")
    parser.add_argument("--port", type=int, default=7777)
    parser.add_argument("--headless", action="store_true", help="Run Godot headlessly (faster, no window)")
    parser.add_argument("--resolution", default="1280x720")
    parser.add_argument("--attach", action="store_true", help="Attach to an already-running Godot MCPBridge")
    parser.add_argument("--keep-open", action="store_true", help="Keep Godot window open after match ends")
    parser.add_argument("--enable-qa", action="store_true")
    parser.add_argument("--godot-bin", default="")
    parser.add_argument("--project", default=DEFAULT_PROJECT_DIR)
    parser.add_argument("--out-json", default="", help="Optional path to save full JSON match transcript")
    args = parser.parse_args()
    run_match(args)


if __name__ == "__main__":
    main()
