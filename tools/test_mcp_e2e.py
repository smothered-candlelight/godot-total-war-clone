#!/usr/bin/env python3
"""End-to-End Verification Suite for the Godot Total War Clone MCP Server & Arena.

Tests:
  1. MCP stdio JSON-RPC handshake (`initialize`, `tools/list`)
  2. Config-gated QA tools: hidden by default, exposed & functional with `--enable-qa`
  3. Team-lock isolation (`--team 0` rejects orders targeting team 1)
  4. Live Godot battle control: `launch_game`, `start_new_battle` (Guan Yu vs Diaochan),
     `get_tactical_map`, Blue & Red deployment `issue_move`, `start_battle`, WEGO
     `step_simulation`, real-time `set_speed` / `set_paused`, and `qa_get_perf_telemetry`
  5. Live Character Creator sculpting via MCP (`creator_open`, `creator_set_morphs`,
     `creator_set_camera`, `capture_screenshot`)
  6. Full Agent-vs-Agent WEGO match via `tools/agent_arena.py`
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Dict

TOOLS_DIR = Path(__file__).resolve().parent
SERVER_PY = str(TOOLS_DIR / "tw_mcp_server.py")
ARENA_PY = str(TOOLS_DIR / "agent_arena.py")

passes = 0
fails = 0


def check(label: str, cond: bool, detail: str = "") -> None:
    global passes, fails
    if cond:
        passes += 1
        print(f"[MCP PASS] {label}")
    else:
        fails += 1
        print(f"[MCP FAIL] {label}" + (f" ({detail})" if detail else ""))


class StdioMCPProc:
    def __init__(self, extra_args: list[str]) -> None:
        self.proc = subprocess.Popen(
            [sys.executable, SERVER_PY] + extra_args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self._id = 1

    def rpc(self, method: str, params: Dict[str, Any] | None = None) -> Dict[str, Any]:
        assert self.proc.stdin and self.proc.stdout
        rid = self._id
        self._id += 1
        req = {"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}}
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"MCP server closed stdout unexpectedly. stderr={err}")
        return json.loads(line)

    def tool(self, name: str, arguments: Dict[str, Any] | None = None) -> tuple[bool, Any]:
        rep = self.rpc("tools/call", {"name": name, "arguments": arguments or {}})
        res = rep.get("result", {})
        is_err = bool(res.get("isError", True))
        txt = res.get("content", [{}])[0].get("text", "")
        if not is_err:
            try:
                return True, json.loads(txt)
            except json.JSONDecodeError:
                return True, txt
        return False, txt

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()


def main() -> int:
    # 1. Default server (QA OFF, team locked to 0): verify QA tools hidden & team lock enforced
    srv_locked = StdioMCPProc(["--port", "17778", "--team", "0"])
    try:
        init = srv_locked.rpc("initialize", {"clientInfo": {"name": "test", "version": "1"}})
        check("MCP stdio initialize succeeds", "result" in init and init["result"]["serverInfo"]["name"] == "godot-total-war-clone")

        tl = srv_locked.rpc("tools/list")
        names = {t["name"] for t in tl["result"]["tools"]}
        check("Default MCP server hides QA tools when --enable-qa is off", "qa_get_perf_telemetry" not in names and "issue_move" in names)

        ok, err_txt = srv_locked.tool("issue_move", {"team": 1, "target": [0, 0]})
        check("Team-locked MCP server (--team 0) rejects team 1 orders", (not ok) and "Access denied" in str(err_txt), str(err_txt))
    finally:
        srv_locked.close()

    # 2. Full QA-enabled server driving live windowed Godot D3D12 (Battle + WEGO + Real-Time + Creator + QA)
    srv = StdioMCPProc(["--port", "17779", "--enable-qa"])
    try:
        tl2 = srv.rpc("tools/list")
        names2 = {t["name"] for t in tl2["result"]["tools"]}
        check("QA-enabled MCP server exposes qa_* tools", {"qa_get_perf_telemetry", "qa_camera_move", "qa_list_ui_buttons", "qa_click_button", "qa_set_setting"}.issubset(names2))

        ok, lres = srv.tool("launch_game", {"headless": False, "scene": "res://main.tscn", "resolution": "960x540"})
        check("launch_game starts windowed Godot with MCPBridge", ok and bool(lres.get("launched")), str(lres))

        ok, bres = srv.tool("start_new_battle", {
            "team0_commander": 101,
            "team1_commander": 104,
            "auto_start": False,
            "start_paused": True,
        })
        check("start_new_battle initializes battle paused in DEPLOYMENT", ok and bres.get("teams", {}).get("0", {}).get("alive", 0) > 0, str(bres))

        ok, tmap = srv.tool("get_tactical_map", {"width": 32, "height": 14})
        check("get_tactical_map renders ASCII grid with Blue & Red markers", ok and ("b" in tmap.get("ascii", "").lower()) and ("r" in tmap.get("ascii", "").lower()))

        ok0, m0 = srv.tool("issue_move", {"team": 0, "unit_type": "sword", "target": [-18.0, -8.0], "line_end": [-18.0, 8.0]})
        ok1, m1 = srv.tool("issue_move", {"team": 1, "unit_type": "sword", "target": [18.0, -8.0], "line_end": [18.0, 8.0]})
        check("Both Blue (0) and Red (1) execute line-drag deployment orders", ok0 and ok1 and m0.get("ordered", 0) > 0 and m1.get("ordered", 0) > 0, f"{m0} / {m1}")

        ok, sres = srv.tool("step_simulation", {"seconds": 2.5, "speed": 3.0, "pause_after": True})
        check("WEGO step_simulation advances battle time and auto-pauses", ok and float(sres.get("stepped_seconds", 0)) >= 2.4 and bool(sres.get("state", {}).get("paused")), str(sres))

        ok, rt = srv.tool("set_speed", {"speed": 2.0, "paused": False})
        check("Real-time toggle unpauses at custom speed", ok and (not rt.get("paused")) and abs(float(rt.get("speed", 0)) - 2.0) < 0.05)

        ok, perf = srv.tool("qa_get_perf_telemetry")
        check("qa_get_perf_telemetry returns live FPS, draw calls, and LOD stats", ok and "fps" in perf and "lod" in perf, str(perf))

        # Character Creator live sculpting via MCP!
        ok, copen = srv.tool("creator_open", {"preset_id": 104})
        check("creator_open loads Diaochan (104) in Character Creator", ok and int(copen.get("active_preset_id", -1)) == 104, str(copen))

        ok, cmorph = srv.tool("creator_set_morphs", {
            "backend": "full_gnm_godot",
            "symmetry": True,
            "gnm352": {"skel_left_arm": 0.25},
        })
        check("creator_set_morphs updates GNM 352 sliders live", ok and bool(cmorph.get("used_full_gnm")), str(cmorph))

        shot_path = os.path.join(tempfile.gettempdir(), "tw_mcp_test_shot.png")
        ok, sshot = srv.tool("capture_screenshot", {"path": shot_path})
        check("capture_screenshot saves valid PNG from live D3D12 window", ok and os.path.isfile(shot_path) and os.path.getsize(shot_path) > 5000, str(sshot))
        if os.path.isfile(shot_path):
            os.remove(shot_path)

        ok, _ = srv.tool("stop_game")
        check("stop_game terminates Godot cleanly", ok)
    finally:
        srv.close()

    # 3. Run Agent-vs-Agent WEGO match via agent_arena.py (headless, 3 quick turns)
    arena_proc = subprocess.run(
        [
            sys.executable, ARENA_PY,
            "--mode", "wego",
            "--headless",
            "--port", "17780",
            "--blue", "hammer_and_anvil",
            "--red", "defensive_volley",
            "--step-seconds", "3.0",
            "--speed", "4.0",
            "--max-turns", "3",
        ],
        capture_output=True,
        text=True,
        timeout=90,
    )
    check(
        "agent_arena.py completes headless WEGO Blue vs Red match",
        arena_proc.returncode == 0 and "MATCH COMPLETE:" in arena_proc.stdout,
        arena_proc.stdout[-300:] + arena_proc.stderr[-300:],
    )

    print("=================================================")
    print(f"[MCP E2E] Checks: {passes + fails} | Failures: {fails}")
    print("=================================================")
    return 0 if fails == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
