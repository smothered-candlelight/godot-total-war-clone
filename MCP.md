# Game MCP Server & Agent-vs-Agent Arena

This project includes a zero-dependency **Model Context Protocol (MCP)** server
(`tools/tw_mcp_server.py`), an opt-in Godot localhost TCP bridge autoload
(`scripts/mcp_bridge.gd`), and an **Agent-vs-Agent Match Runner**
(`tools/agent_arena.py`) so AI agents can:

- Play full tactical battles (deployment, line-drag formations, focused attacks,
  volley/charge/snipe stances, active abilities, and 1v1 duels) in **WEGO
  stepped** or **real-time** mode.
- Pit two isolated subagents (**Blue / Team 0** vs. **Red / Team 1**) against
  each other on one live Godot battlefield.
- Sculpt characters live in the 3D **Character Creator** (35 curated morphs,
  352 Full GNM sliders with L↔R symmetry, 8 outfit slots, poses, screenshots).
- Optionally run **Automated Playtest & QA** tools (camera control, live
  FPS/draw-call/LOD telemetry, UI button discovery & clicking, live settings)
  when enabled via config.

---

## Architecture

1. **`scripts/mcp_bridge.gd` (`MCPBridge` autoload)**:
   - Completely dormant during normal play (zero sockets, zero per-frame work).
   - Activates only when `TW_MCP_PORT=<port>` or `--mcp-port=<port>` is set,
     listening strictly on `127.0.0.1:<port>`.
2. **`tools/tw_mcp_server.py` (Python 3.9+ stdlib MCP stdio server)**:
   - Implements MCP JSON-RPC 2.0 over `stdin`/`stdout` with zero `pip`
     dependencies.
   - Supports optional team locking (`--team 0` or `--team 1`) and config-gated
     QA tools (`--enable-qa` or `TW_MCP_ENABLE_QA=1`).
3. **`tools/agent_arena.py` (WEGO & Real-Time Match Runner)**:
   - Runs Blue vs. Red commanders (built-in tactical policies or external
     agent commands) in WEGO stepped mode (default) or real-time mode.

---

## MCP Client Configuration Examples

### Standard Tactical & Character Creator Server
```json
{
  "mcpServers": {
    "total-war-clone": {
      "command": "python",
      "args": ["tools/tw_mcp_server.py", "--port", "7777"],
      "cwd": "C:/Users/LT8ZH/Desktop/Lambert/Godot/godot-total-war-clone"
    }
  }
}
```

### With Automated Playtest / QA Tools Enabled (Config Option)
Pass `--enable-qa` (or set `"TW_MCP_ENABLE_QA": "1"` in `env`) to expose
`qa_camera_move`, `qa_get_perf_telemetry`, `qa_list_ui_buttons`,
`qa_click_button`, and `qa_set_setting`:

```json
{
  "mcpServers": {
    "total-war-clone-qa": {
      "command": "python",
      "args": ["tools/tw_mcp_server.py", "--port", "7777", "--enable-qa"],
      "cwd": "C:/Users/LT8ZH/Desktop/Lambert/Godot/godot-total-war-clone",
      "env": {
        "TW_MCP_ENABLE_QA": "1"
      }
    }
  }
}
```

### Two Subagents Playing Against Each Other (Team-Locked Config)
Launch one Godot instance with `TW_MCP_PORT=7777`, then connect two isolated
team-locked MCP servers to the same localhost bridge:
- **Blue General (Team 0):** `python tools/tw_mcp_server.py --port 7777 --team 0`
- **Red General (Team 1):** `python tools/tw_mcp_server.py --port 7777 --team 1`

Any attempt by Team 0 to order Team 1 units (or vice versa) is rejected cleanly.

---

## Running an Agent-vs-Agent Match Directly

Watch two AI commanders clash live in a windowed D3D12 WEGO match (Guan Yu vs.
Diaochan):
```bash
python tools/agent_arena.py --mode wego --blue hammer_and_anvil --red defensive_volley --step-seconds 5 --speed 2.0
```

Run a fast headless real-time match with JSON transcript output:
```bash
python tools/agent_arena.py --mode realtime --headless --blue aggressive_flank --red hammer_and_anvil --speed 3.0 --out-json match_log.json
```

Plug in any external LLM / subagent script as a commander (`cmd:<shell>` reads
the turn JSON on `stdin` and prints `{"orders": [...]}` on `stdout`):
```bash
python tools/agent_arena.py --blue "cmd:python my_blue_agent.py" --red "cmd:python my_red_agent.py"
```

---

## Available MCP Tools

| Category | Tools |
| :--- | :--- |
| **Game & Match Control** | `launch_game`, `stop_game`, `list_maps`, `start_new_battle`, `start_battle`, `step_simulation` (WEGO), `set_paused`, `set_speed` |
| **Battle Observation** | `get_battle_state`, `get_tactical_map` (compact ASCII grid), `get_events`, `capture_screenshot`, `focus_duel` |
| **Team-Scoped Orders** | `issue_move` (point or line-drag formation), `issue_attack`, `set_stance` (`halt`, `free_roam`, `retreat`, `volley`, `charge`, `snipe`, `at_will`), `use_ability`, `manage_squad` |
| **Character Creator** | `creator_open`, `creator_list_presets`, `creator_load_preset`, `creator_set_morphs`, `creator_set_outfits`, `creator_set_camera`, `creator_save_preset` |
| **Playtest / QA *(opt-in `--enable-qa`)*** | `qa_camera_move`, `qa_get_perf_telemetry`, `qa_list_ui_buttons`, `qa_click_button`, `qa_set_setting` |
