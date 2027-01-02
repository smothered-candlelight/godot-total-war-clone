"""Shared localhost TCP client & Godot launcher for the Total War Clone MCP Bridge.

Zero external dependencies (Python 3.9+ stdlib only). Used by both:
  * `tools/tw_mcp_server.py` (standard MCP JSON-RPC server over stdio)
  * `tools/agent_arena.py`   (Agent-vs-Agent WEGO / real-time battle runner)
"""

from __future__ import annotations

import json
import os
import shutil
import socket
import subprocess
import time
from pathlib import Path
from typing import Any, Dict, Optional


DEFAULT_PROJECT_DIR = str(Path(__file__).resolve().parent.parent)


def find_godot_binary(explicit: Optional[str] = None) -> Optional[str]:
    """Locate the Godot 4.8+ executable from explicit arg, env, PATH, or sibling dirs."""
    candidates = []
    if explicit:
        candidates.append(explicit)
    env_bin = os.environ.get("TW_GODOT_BIN", "").strip()
    if env_bin:
        candidates.append(env_bin)
    proj = Path(DEFAULT_PROJECT_DIR)
    # Check sibling folder pattern used in local dev setup
    parent = proj.parent
    if parent.exists():
        for p in sorted(parent.glob("Godot_v4*"), reverse=True):
            for exe in ("Godot_v4.8-stable_mono_win64_console.exe", "Godot_v4.8-stable_mono_win64.exe"):
                candidates.append(str(p / exe))
            for exe_p in p.glob("*console*.exe"):
                candidates.append(str(exe_p))
            for exe_p in p.glob("Godot*.exe"):
                candidates.append(str(exe_p))
    for name in ("godot", "godot4", "godot-mono"):
        found = shutil.which(name)
        if found:
            candidates.append(found)
    for c in candidates:
        if c and os.path.isfile(c):
            return c
    return None


class GodotBridgeClient:
    """Line-delimited JSON-RPC client for Godot's `MCPBridge` localhost TCP server."""

    def __init__(
        self,
        host: str = "127.0.0.1",
        port: int = 7777,
        godot_bin: Optional[str] = None,
        project_dir: str = DEFAULT_PROJECT_DIR,
        enable_qa: bool = False,
    ) -> None:
        self.host = host
        self.port = int(port)
        self.godot_bin = find_godot_binary(godot_bin)
        self.project_dir = os.path.abspath(project_dir)
        self.enable_qa = bool(enable_qa)
        self._sock: Optional[socket.socket] = None
        self._buf = bytearray()
        self._next_id = 1
        self._proc: Optional[subprocess.Popen] = None

    def is_connected(self) -> bool:
        return self._sock is not None

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
            self._buf.clear()

    def connect(self, timeout: float = 15.0) -> Dict[str, Any]:
        self.close()
        deadline = time.monotonic() + timeout
        last_err: Optional[Exception] = None
        while time.monotonic() < deadline:
            try:
                s = socket.create_connection((self.host, self.port), timeout=2.0)
                s.settimeout(30.0)
                self._sock = s
                return self.call("ping")
            except OSError as exc:
                last_err = exc
                time.sleep(0.25)
        raise ConnectionError(f"Could not connect to Godot MCPBridge at {self.host}:{self.port}: {last_err}")

    def launch_game(
        self,
        headless: bool = False,
        scene: str = "res://main.tscn",
        resolution: str = "1280x720",
        map_path: str = "",
        enable_qa: Optional[bool] = None,
        wait_timeout: float = 20.0,
    ) -> Dict[str, Any]:
        """Launch Godot with `TW_MCP_PORT` enabled and wait until MCPBridge answers ping."""
        if not self.godot_bin:
            raise FileNotFoundError(
                "Godot executable not found. Pass --godot-bin or set TW_GODOT_BIN."
            )
        self.stop_game()
        qa_flag = self.enable_qa if enable_qa is None else bool(enable_qa)
        env = os.environ.copy()
        env["TW_MCP_PORT"] = str(self.port)
        env["TW_MCP_ENABLE_QA"] = "1" if qa_flag else "0"
        if map_path:
            env["TW_MAP"] = map_path

        cmd = [self.godot_bin, "--path", self.project_dir]
        if headless:
            cmd.append("--headless")
        else:
            cmd.extend(["--windowed", "--resolution", resolution])
        if scene:
            cmd.append(scene)
        cmd.extend(["--", f"--mcp-port={self.port}"])
        if qa_flag:
            cmd.append("--enable-qa")

        self._proc = subprocess.Popen(
            cmd,
            cwd=self.project_dir,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        pong = self.connect(timeout=wait_timeout)
        return {"launched": True, "pid": self._proc.pid, "port": self.port, "headless": headless, "bridge": pong}

    def stop_game(self) -> Dict[str, Any]:
        self.close()
        stopped = False
        if self._proc is not None:
            try:
                if self._proc.poll() is None:
                    self._proc.terminate()
                    try:
                        self._proc.wait(timeout=4.0)
                    except subprocess.TimeoutExpired:
                        self._proc.kill()
                stopped = True
            except OSError:
                pass
            self._proc = None
        return {"stopped": stopped}

    def call(self, method: str, params: Optional[Dict[str, Any]] = None, timeout: float = 90.0) -> Any:
        if self._sock is None:
            self.connect(timeout=5.0)
        assert self._sock is not None
        req_id = self._next_id
        self._next_id += 1
        payload = json.dumps({"id": req_id, "method": method, "params": params or {}}) + "\n"
        self._sock.settimeout(timeout)
        try:
            self._sock.sendall(payload.encode("utf-8"))
        except OSError:
            # Retry once on stale connection
            self.connect(timeout=5.0)
            self._sock.settimeout(timeout)
            self._sock.sendall(payload.encode("utf-8"))

        while True:
            nl = self._buf.find(b"\n")
            if nl >= 0:
                line = self._buf[:nl].decode("utf-8", errors="replace").strip()
                del self._buf[: nl + 1]
                if not line:
                    continue
                msg = json.loads(line)
                if msg.get("id") != req_id:
                    continue
                if msg.get("ok"):
                    return msg.get("result")
                raise RuntimeError(str(msg.get("error", "Unknown MCPBridge error")))
            chunk = self._sock.recv(65536)
            if not chunk:
                self.close()
                raise ConnectionError("Godot MCPBridge closed the connection")
            self._buf.extend(chunk)
