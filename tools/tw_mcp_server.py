#!/usr/bin/env python3
"""Godot Total War Clone — Model Context Protocol (MCP) Server (Pure Python Stdlib).

Speaks standard MCP JSON-RPC 2.0 over stdin/stdout so any MCP-compatible AI agent
or subagent can play full tactical battles, compete in Agent-vs-Agent WEGO or
real-time matches, sculpt characters live in the Character Creator, and (when
enabled via config) run automated QA & performance telemetry.

Usage:
    python tools/tw_mcp_server.py [--port 7777] [--team 0|1] [--enable-qa] [--godot-bin PATH]

Environment options (alternative to CLI flags for MCP client JSON configs):
    TW_MCP_PORT       Localhost port for Godot's MCPBridge (default: 7777)
    TW_MCP_TEAM       Optional team lock ("0" = Blue only, "1" = Red only)
    TW_MCP_ENABLE_QA  Set "1" to expose QA / Playtest tools (camera, perf, UI click)
    TW_GODOT_BIN      Optional explicit path to Godot 4.8 executable
    TW_PROJECT_DIR    Optional explicit path to Godot project directory
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from typing import Any, Dict, List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tw_mcp_client import DEFAULT_PROJECT_DIR, GodotBridgeClient


PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "godot-total-war-clone", "version": "1.0.0"}


def _build_tool_defs(enable_qa: bool, locked_team: Optional[int]) -> List[Dict[str, Any]]:
    team_note = (
        f" (Locked to team {locked_team} by server config.)"
        if locked_team is not None
        else " (0 = Blue/Player, 1 = Red/Enemy)."
    )

    tools: List[Dict[str, Any]] = [
        {
            "name": "launch_game",
            "description": "Launch the Godot Total War Clone with MCPBridge enabled (windowed so you can watch live, or headless for fast simulation).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "headless": {"type": "boolean", "default": False},
                    "scene": {"type": "string", "default": "res://main.tscn"},
                    "resolution": {"type": "string", "default": "1280x720"},
                    "map_path": {"type": "string", "default": ""},
                },
            },
        },
        {
            "name": "stop_game",
            "description": "Stop the Godot game instance launched by this MCP server.",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "name": "list_maps",
            "description": "List all available battlefield maps (core + enabled mods).",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "name": "start_new_battle",
            "description": "Configure map, army compositions, and commanders, load main.tscn, and prepare a fresh battle (paused by default for WEGO or deployment).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "map_path": {"type": "string"},
                    "map_size": {"type": "string", "enum": ["small", "standard", "large", "huge", "epic", "colossal", "titanic"]},
                    "nightfall_minutes": {"type": "number"},
                    "team0_comp": {
                        "type": "array",
                        "items": {"type": "object", "properties": {"type": {"type": "string"}, "count": {"type": "integer"}}},
                    },
                    "team1_comp": {
                        "type": "array",
                        "items": {"type": "object", "properties": {"type": {"type": "string"}, "count": {"type": "integer"}}},
                    },
                    "team0_commander": {"type": "integer", "description": "Character preset_id (e.g. 101 Guan Yu, 102 Cao Cao, 103 Zhuge Liang, 104 Diaochan)"},
                    "team1_commander": {"type": "integer"},
                    "auto_start": {"type": "boolean", "default": False},
                    "start_paused": {"type": "boolean", "default": True},
                },
            },
        },
        {
            "name": "start_battle",
            "description": "End deployment phase and begin active battle simulation.",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "name": "step_simulation",
            "description": "WEGO stepper: unpause for `seconds` of battle time (watching live on screen) and automatically re-pause, returning new battle events (kills, duels) and updated state.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "seconds": {"type": "number", "default": 5.0},
                    "speed": {"type": "number", "description": "Optional battle speed multiplier (0.25 to 4.0)"},
                    "pause_after": {"type": "boolean", "default": True},
                },
            },
        },
        {
            "name": "set_paused",
            "description": "Pause or unpause the battle (use paused=false for continuous real-time mode).",
            "inputSchema": {
                "type": "object",
                "required": ["paused"],
                "properties": {"paused": {"type": "boolean"}},
            },
        },
        {
            "name": "set_speed",
            "description": "Set real-time battle speed multiplier (0.25x to 4.0x) and optional pause state.",
            "inputSchema": {
                "type": "object",
                "required": ["speed"],
                "properties": {
                    "speed": {"type": "number"},
                    "paused": {"type": "boolean"},
                },
            },
        },
        {
            "name": "get_battle_state",
            "description": "Get structured battlefield state: phase, elapsed time, per-team totals/morale, squad summaries, active 1v1 duels, and optional unit list.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "team": {"type": "integer", "description": "Optional filter for unit list (0 or 1; -1 for both)"},
                    "include_units": {"type": "boolean", "default": True},
                },
            },
        },
        {
            "name": "get_tactical_map",
            "description": "Get a compact ASCII tactical map of terrain (roads, rivers, hills, buildings), Blue/Red formations, melee clashes, and active duels.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "width": {"type": "integer", "default": 40},
                    "height": {"type": "integer", "default": 20},
                },
            },
        },
        {
            "name": "get_events",
            "description": "Fetch chronological battle events (duels started/ended, casualties, battle end) since `since_id`.",
            "inputSchema": {
                "type": "object",
                "properties": {"since_id": {"type": "integer", "default": 0}},
            },
        },
        {
            "name": "issue_move",
            "description": f"Order units or a squad to move to [x, z] or form a line between target and line_end.{team_note}",
            "inputSchema": {
                "type": "object",
                "required": ["target"],
                "properties": {
                    "team": {"type": "integer", "default": 0},
                    "unit_ids": {"type": "array", "items": {"type": "integer"}},
                    "squad_id": {"type": "integer"},
                    "unit_type": {"type": "string"},
                    "target": {"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 2},
                    "line_end": {"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 2},
                },
            },
        },
        {
            "name": "issue_attack",
            "description": f"Order units or a squad to attack a target enemy unit or enemy squad.{team_note}",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "team": {"type": "integer", "default": 0},
                    "unit_ids": {"type": "array", "items": {"type": "integer"}},
                    "squad_id": {"type": "integer"},
                    "unit_type": {"type": "string"},
                    "target_unit_id": {"type": "integer"},
                    "target_squad_id": {"type": "integer"},
                    "ranged_mode": {"type": "string", "enum": ["volley", "charge"]},
                },
            },
        },
        {
            "name": "set_stance",
            "description": f"Change unit/squad stance: halt, free_roam, retreat, volley, charge, snipe, or at_will.{team_note}",
            "inputSchema": {
                "type": "object",
                "required": ["stance"],
                "properties": {
                    "team": {"type": "integer", "default": 0},
                    "unit_ids": {"type": "array", "items": {"type": "integer"}},
                    "squad_id": {"type": "integer"},
                    "unit_type": {"type": "string"},
                    "stance": {"type": "string", "enum": ["halt", "free_roam", "retreat", "volley", "charge", "snipe", "at_will"]},
                },
            },
        },
        {
            "name": "use_ability",
            "description": f"Trigger special unit abilities (Salvo, Shield Wall, Thunder Charge, Frenzy, etc.) on matching units.{team_note}",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "team": {"type": "integer", "default": 0},
                    "unit_ids": {"type": "array", "items": {"type": "integer"}},
                    "squad_id": {"type": "integer"},
                    "unit_type": {"type": "string"},
                    "ability_id": {"type": "string"},
                },
            },
        },
        {
            "name": "manage_squad",
            "description": f"Create or disband squads, or apply a preset formation (line, column, wedge, square, loose).{team_note}",
            "inputSchema": {
                "type": "object",
                "required": ["action"],
                "properties": {
                    "team": {"type": "integer", "default": 0},
                    "action": {"type": "string", "enum": ["create", "disband", "formation"]},
                    "unit_ids": {"type": "array", "items": {"type": "integer"}},
                    "squad_id": {"type": "integer"},
                    "unit_type": {"type": "string"},
                    "formation": {"type": "string", "enum": ["line", "column", "wedge", "square", "loose"]},
                },
            },
        },
        {
            "name": "focus_duel",
            "description": "Move the battle camera to view an active 1v1 duel.",
            "inputSchema": {
                "type": "object",
                "properties": {"duel_id": {"type": "integer"}},
            },
        },
        {
            "name": "capture_screenshot",
            "description": "Capture a PNG screenshot of the live game window (optionally moving camera first).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "cam_pos": {"type": "array", "items": {"type": "number"}, "minItems": 3, "maxItems": 3},
                    "look_at": {"type": "array", "items": {"type": "number"}, "minItems": 3, "maxItems": 3},
                },
            },
        },
        # --- Character Creator Live Sculpting Tools ---
        {
            "name": "creator_open",
            "description": "Open the live 3D Character Creator scene (optionally loading a specific preset_id).",
            "inputSchema": {
                "type": "object",
                "properties": {"preset_id": {"type": "integer"}},
            },
        },
        {
            "name": "creator_list_presets",
            "description": "List all historical and custom character presets with their preset_id, backend, and gender.",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "name": "creator_load_preset",
            "description": "Load a character preset by preset_id in the open Character Creator.",
            "inputSchema": {
                "type": "object",
                "required": ["preset_id"],
                "properties": {"preset_id": {"type": "integer"}},
            },
        },
        {
            "name": "creator_set_morphs",
            "description": "Adjust curated 35 morphs, Full GNM 352 sliders (with optional L<->R symmetry), backend, gender, and colors in real time.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "backend": {"type": "string", "enum": ["fast_curated", "full_gnm_godot"]},
                    "gender": {"type": "string", "enum": ["male", "neutral", "female"]},
                    "symmetry": {"type": "boolean"},
                    "curated": {"type": "object"},
                    "gnm352": {"type": "object"},
                    "colors": {"type": "object"},
                },
            },
        },
        {
            "name": "creator_set_outfits",
            "description": "Equip outfit items across any of the 8 slots (hair, beard, helmet, torso, legs, cloak, main_weapon, offhand_shield).",
            "inputSchema": {
                "type": "object",
                "required": ["slots"],
                "properties": {"slots": {"type": "object"}},
            },
        },
        {
            "name": "creator_set_camera",
            "description": "Orbit/zoom the Character Creator turntable camera and switch animation pose (a_pose, t_pose, idle, walk, etc.).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "yaw": {"type": "number"},
                    "pitch": {"type": "number"},
                    "dist": {"type": "number"},
                    "focus_y": {"type": "number"},
                    "anim": {"type": "string"},
                },
            },
        },
        {
            "name": "creator_save_preset",
            "description": "Save the sculpted character to user://custom_characters.json via Copy-on-Write and optionally assign as team commander.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "display_name": {"type": "string"},
                    "set_as_commander_team": {"type": "integer", "enum": [0, 1]},
                },
            },
        },
    ]

    if enable_qa:
        tools.extend([
            {
                "name": "qa_camera_move",
                "description": "[QA Config Option] Reposition the active 3D camera to exact world coordinates and optional look_at target.",
                "inputSchema": {
                    "type": "object",
                    "required": ["pos"],
                    "properties": {
                        "pos": {"type": "array", "items": {"type": "number"}, "minItems": 3, "maxItems": 3},
                        "look_at": {"type": "array", "items": {"type": "number"}, "minItems": 3, "maxItems": 3},
                        "yaw_deg": {"type": "number"},
                        "pitch_deg": {"type": "number"},
                    },
                },
            },
            {
                "name": "qa_get_perf_telemetry",
                "description": "[QA Config Option] Read live FPS, draw calls, primitives, LOD 0/1/2/3 breakdown, and Mega-Sim status.",
                "inputSchema": {"type": "object", "properties": {}},
            },
            {
                "name": "qa_list_ui_buttons",
                "description": "[QA Config Option] List visible interactive UI buttons in the active Godot scene.",
                "inputSchema": {"type": "object", "properties": {}},
            },
            {
                "name": "qa_click_button",
                "description": "[QA Config Option] Click a visible UI button by node name or button text.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "name": {"type": "string"},
                        "text": {"type": "string"},
                    },
                },
            },
            {
                "name": "qa_set_setting",
                "description": "[QA Config Option] Override a live Settings key (e.g. character.morph_backend, sim.mega_sim_threshold).",
                "inputSchema": {
                    "type": "object",
                    "required": ["key", "value"],
                    "properties": {
                        "key": {"type": "string"},
                        "value": {},
                    },
                },
            },
        ])

    return tools


TEAM_SCOPED_TOOLS = {"issue_move", "issue_attack", "set_stance", "use_ability", "manage_squad"}


class TotalWarMCPServer:
    def __init__(self, client: GodotBridgeClient, enable_qa: bool, locked_team: Optional[int]) -> None:
        self.client = client
        self.enable_qa = enable_qa
        self.locked_team = locked_team
        self.tools = _build_tool_defs(enable_qa, locked_team)
        self.tool_names = {t["name"] for t in self.tools}

    def handle_message(self, msg: Dict[str, Any]) -> Optional[Dict[str, Any]]:
        method = msg.get("method", "")
        req_id = msg.get("id")
        params = msg.get("params") or {}

        if method == "notifications/initialized":
            return None
        if method == "initialize":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                },
            }
        if method == "ping":
            return {"jsonrpc": "2.0", "id": req_id, "result": {}}
        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": self.tools}}
        if method == "tools/call":
            return self._handle_tool_call(req_id, params)

        if req_id is None:
            return None
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }

    def _handle_tool_call(self, req_id: Any, params: Dict[str, Any]) -> Dict[str, Any]:
        name = str(params.get("name", ""))
        args = dict(params.get("arguments") or {})
        if name not in self.tool_names:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "isError": True,
                    "content": [{"type": "text", "text": f"Tool '{name}' is not enabled or does not exist."}],
                },
            }

        # Enforce optional team lock for fair Agent-vs-Agent battles
        if self.locked_team is not None and name in TEAM_SCOPED_TOOLS:
            req_team = args.get("team", self.locked_team)
            if int(req_team) != self.locked_team:
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "isError": True,
                        "content": [{
                            "type": "text",
                            "text": f"Access denied: this MCP server is locked to team {self.locked_team} (attempted team {req_team}).",
                        }],
                    },
                }
            args["team"] = self.locked_team

        try:
            if name == "launch_game":
                res = self.client.launch_game(
                    headless=bool(args.get("headless", False)),
                    scene=str(args.get("scene", "res://main.tscn")),
                    resolution=str(args.get("resolution", "1280x720")),
                    map_path=str(args.get("map_path", "")),
                    enable_qa=self.enable_qa,
                )
            elif name == "stop_game":
                res = self.client.stop_game()
            else:
                res = self.client.call(name, args)
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "isError": False,
                    "content": [{"type": "text", "text": json.dumps(res, indent=2)}],
                },
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "isError": True,
                    "content": [{"type": "text", "text": f"Error calling '{name}': {exc}"}],
                },
            }

    def run_stdio(self) -> None:
        try:
            for raw_line in sys.stdin:
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError as exc:
                    err = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": str(exc)}}
                    sys.stdout.write(json.dumps(err) + "\n")
                    sys.stdout.flush()
                    continue
                reply = self.handle_message(msg)
                if reply is not None:
                    sys.stdout.write(json.dumps(reply) + "\n")
                    sys.stdout.flush()
        finally:
            self.client.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="Godot Total War Clone MCP Server (stdio)")
    parser.add_argument("--port", type=int, default=int(os.environ.get("TW_MCP_PORT", "7777")))
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--godot-bin", default=os.environ.get("TW_GODOT_BIN", ""))
    parser.add_argument("--project", default=os.environ.get("TW_PROJECT_DIR", DEFAULT_PROJECT_DIR))
    parser.add_argument("--team", type=int, default=None, help="Optional team lock (0=Blue, 1=Red)")
    parser.add_argument("--enable-qa", action="store_true", help="Expose automated playtest / QA tools")
    args = parser.parse_args()

    env_qa = os.environ.get("TW_MCP_ENABLE_QA", "").strip().lower() in ("1", "true", "yes")
    enable_qa = bool(args.enable_qa or env_qa)
    locked_team = args.team
    if locked_team is None and os.environ.get("TW_MCP_TEAM", "").strip() in ("0", "1"):
        locked_team = int(os.environ["TW_MCP_TEAM"].strip())

    client = GodotBridgeClient(
        host=args.host,
        port=args.port,
        godot_bin=args.godot_bin or None,
        project_dir=args.project,
        enable_qa=enable_qa,
    )
    server = TotalWarMCPServer(client=client, enable_qa=enable_qa, locked_team=locked_team)
    server.run_stdio()


if __name__ == "__main__":
    main()
