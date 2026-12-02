#!/usr/bin/env python3
"""End-to-end integration tests for v1.4.0 MCP tools (`gemini_desktop_factory`,
`gemini_api_run`), CLI delegation (`dispatcher.py slot|factory|api|dashboard`),
and version consistency.

All tests run strictly isolated inside temporary `GEMINI_DESKTOP_DISPATCH_HOME`
and `GEMINI_SLOTS_ROOT` directories without touching the live user environment
or `Gemini.app`.
"""

from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
DISPATCHER_PY = SCRIPTS_DIR / "dispatcher.py"
MCP_SERVER_MJS = SCRIPTS_DIR / "mcp-server.mjs"

if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import dispatcher  # noqa: E402

FAKE_REDACTED_KEY = "AIza" + "SyFakeTestKeyNotReal00001"


def _tmp_base_dir() -> str | None:
    # macOS puts default TMPDIR under /private/var (blocked by FORBIDDEN_MOUNT_TREES);
    # Windows puts default TEMP under %LOCALAPPDATA%\Temp (blocked by AppData security guard).
    if sys.platform == "darwin" and Path("/tmp").is_dir():
        return "/tmp"
    if sys.platform == "win32":
        default_tmp = tempfile.gettempdir()
        try:
            dispatcher._check_windows_forbidden_dir(default_tmp)
            return None
        except ValueError:
            candidates = [
                Path(os.environ.get("SystemDrive", "C:") + "\\Temp"),
                Path.home() / ".gdd_test_tmp",
            ]
            for cand in candidates:
                try:
                    cand.mkdir(parents=True, exist_ok=True)
                    probe = cand / f".probe_{os.getpid()}"
                    probe.write_text("ok", encoding="utf-8")
                    probe.unlink(missing_ok=True)
                    return str(cand)
                except OSError:
                    continue
    return None


def _rmtree_readonly_safe(path: Path) -> None:
    """Windows-safe rmtree that clears read-only bits inside .git/objects on Python 3.9-3.11."""
    if not path.exists() and not path.is_symlink():
        return
    if path.is_symlink() or path.is_file():
        try:
            path.unlink(missing_ok=True)
        except OSError:
            try:
                os.chmod(path, stat.S_IWRITE | stat.S_IREAD)
            except OSError:
                pass
            path.unlink(missing_ok=True)
        return

    def _handle_err(func: Any, target: str, _exc: Any) -> None:
        try:
            os.chmod(target, stat.S_IWRITE | stat.S_IREAD)
        except OSError:
            pass
        func(target)

    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=_handle_err)
    else:
        shutil.rmtree(path, onerror=_handle_err)


FAKE_GEMINI_API_SCRIPT = """#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
mode = os.environ.get("FAKE_GEMINI_API_AUTH", "ok")

if args and args[0] == "whoami":
    if mode == "unset":
        print(json.dumps({"credentials": {"api-key": {"source": "unset"}}, "message": "API key not configured"}))
        sys.exit(3)
    print(json.dumps({"credentials": {"api-key": {"source": "env"}}, "project": "test-proj"}))
    sys.exit(0)

if args and args[0] in ("generate", "analyze", "image", "agent"):
    stdin_data = ""
    if "--stdin" in args:
        stdin_data = sys.stdin.read()
    if "--dry-run" in args:
        print(
            json.dumps(
                {
                    "method": "POST",
                    "url": "https://generativelanguage.googleapis.com/v1beta/interactions",
                    "headers": {
                        "x-goog-api-key": "AIza" + "SyFakeTestKeyNotReal00001",
                        "Content-Type": "application/json",
                    },
                    "body": {
                        "argv": args,
                        "stdin": stdin_data,
                    },
                }
            )
        )
        sys.exit(0)
    print(
        json.dumps(
            {
                "id": "inter_test_001",
                "status": "completed",
                "steps": [{"type": "model_output", "text": f"ECHO:{stdin_data.strip()}"}],
                "usage": {
                    "input_tokens": 12,
                    "output_tokens": 8,
                    "thought_tokens": 0,
                    "total_tokens": 20,
                },
            }
        )
    )
    sys.exit(0)

print(json.dumps({"error": {"message": f"unexpected args: {args}"}}))
sys.exit(2)
"""


def _write_fake_gemini_api(bin_dir: Path) -> Path:
    bin_dir.mkdir(parents=True, exist_ok=True)
    if sys.platform == "win32":
        py_script = bin_dir / "fake_gemini_api.py"
        py_script.write_text(FAKE_GEMINI_API_SCRIPT, encoding="utf-8")
        wrapper = bin_dir / "gemini-api.cmd"
        wrapper.write_text(f'@echo off\r\n"{sys.executable}" "{py_script}" %*\r\n', encoding="utf-8")
        return wrapper
    script = bin_dir / "gemini-api"
    script.write_text(FAKE_GEMINI_API_SCRIPT, encoding="utf-8")
    script.chmod(script.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return script


class TestFactoryAndApiMcpIntegration(unittest.TestCase):
    def setUp(self) -> None:
        base_tmp = _tmp_base_dir()
        self.temp_root = Path(tempfile.mkdtemp(prefix="gdd_v140_mcp_test_", dir=base_tmp)).resolve()
        self.state_root = self.temp_root / "state"
        self.slots_root = self.temp_root / "slots"
        self.work_files = self.temp_root / "files"
        self.work_files.mkdir(parents=True, exist_ok=True)
        self.fake_api_bin = _write_fake_gemini_api(self.temp_root / "bin")

    def tearDown(self) -> None:
        _rmtree_readonly_safe(self.temp_root)

    def _isolated_env(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_root)
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)
        env["GEMINI_API_BIN"] = str(self.fake_api_bin)
        env["PYTHON_BIN"] = sys.executable
        env["PYTHONUTF8"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        if extra:
            env.update(extra)
        return env

    def _run_mcp(
        self,
        requests: list[dict[str, Any]],
        *,
        extra_env: dict[str, str] | None = None,
        timeout: float = 60.0,
    ) -> list[dict[str, Any]]:
        node_bin = shutil.which("node")
        if not node_bin:
            self.skipTest("node binary not available")
        stdin_blob = "\n".join(json.dumps(req, ensure_ascii=False) for req in requests) + "\n"
        proc = subprocess.run(
            [node_bin, str(MCP_SERVER_MJS)],
            input=stdin_blob,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=self._isolated_env(extra_env),
            timeout=timeout,
            check=False,
        )
        self.assertEqual(
            proc.returncode,
            0,
            msg=f"mcp-server.mjs exited {proc.returncode}\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}",
        )
        responses = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
        responses.sort(key=lambda item: item.get("id", 0))
        return responses

    @staticmethod
    def _parse_tool_json(resp: dict[str, Any]) -> dict[str, Any]:
        text = resp["result"]["content"][0]["text"]
        return json.loads(text)

    # ------------------------------------------------------------------
    # 1. Version & MCP Tool Registry
    # ------------------------------------------------------------------
    def test_version_and_mcp_tool_list(self) -> None:
        plugin_meta = json.loads((REPO_ROOT / "plugin.json").read_text(encoding="utf-8"))
        marketplace_meta = json.loads(
            (REPO_ROOT / ".agents" / "plugins" / "marketplace.json").read_text(encoding="utf-8")
        )
        self.assertEqual(dispatcher.DISPATCHER_VERSION, "1.4.0")
        self.assertEqual(plugin_meta["version"], "1.4.0")
        self.assertEqual(marketplace_meta["plugins"][0]["version"], "1.4.0")

        resps = self._run_mcp(
            [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
            ]
        )
        self.assertEqual(len(resps), 2)
        self.assertEqual(resps[0]["result"]["serverInfo"]["version"], "1.4.0")
        tool_names = [t["name"] for t in resps[1]["result"]["tools"]]
        self.assertEqual(
            tool_names,
            [
                "gemini_desktop_batch",
                "gemini_desktop_followup",
                "gemini_desktop_wait",
                "gemini_desktop_doctor",
                "gemini_desktop_slot",
                "gemini_desktop_factory",
                "gemini_api_run",
            ],
        )
        factory_tool = next(t for t in resps[1]["result"]["tools"] if t["name"] == "gemini_desktop_factory")
        self.assertIn("agy-html-preview", factory_tool["description"])
        self.assertEqual(factory_tool["inputSchema"]["properties"]["max_wait_sec"]["maximum"], 120)
        self.assertEqual(factory_tool["inputSchema"]["properties"]["timeout_sec"]["maximum"], 135)

    # ------------------------------------------------------------------
    # 2. `gemini_desktop_factory` MCP End-to-End Flow
    # ------------------------------------------------------------------
    def test_factory_mcp_status_config_enqueue_cancel_tick_dashboard_smoke(self) -> None:
        # 2.1 status + config read + config update
        r1 = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": {"name": "gemini_desktop_factory", "arguments": {"action": "status"}},
                },
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {"name": "gemini_desktop_factory", "arguments": {"action": "config"}},
                },
            ]
        )
        st_init = self._parse_tool_json(r1[0])
        self.assertTrue(st_init["ok"])
        self.assertEqual(st_init["summary"]["total"], 0)
        self.assertEqual(Path(st_init["state_root"]).resolve(), self.state_root.resolve())

        cfg_init = self._parse_tool_json(r1[1])
        self.assertTrue(cfg_init["ok"])
        self.assertEqual(cfg_init["config"]["concurrency"], 2)
        self.assertEqual(cfg_init["config"]["max_rework"], 1)

        # Update config
        r_cfg = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {
                            "action": "config",
                            "concurrency": 3,
                            "stagger_sec": 5,
                            "max_rework": 1,
                        },
                    },
                }
            ]
        )[0]
        cfg_updated = self._parse_tool_json(r_cfg)
        self.assertTrue(cfg_updated["ok"])
        self.assertEqual(cfg_updated["config"]["concurrency"], 3)
        self.assertEqual(cfg_updated["config"]["stagger_sec"], 5.0)

        # 2.2 enqueue -> status -> cancel -> status(include_archived=True)
        r_enq = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {
                            "action": "enqueue",
                            "tasks": [
                                {
                                    "task_id": "mcp-pack-01",
                                    "title": "MCP 集成测试工单",
                                    "prompt": "生成一份简明说明",
                                    "engine": "desktop",
                                    "slot_mode": "pack",
                                    "qc": {"type": "none"},
                                }
                            ],
                        },
                    },
                }
            ]
        )[0]
        enq_data = self._parse_tool_json(r_enq)
        self.assertTrue(enq_data["ok"])
        self.assertEqual(enq_data["task_ids"], ["mcp-pack-01"])

        r_cancel = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {
                            "action": "cancel",
                            "task_id": "mcp-pack-01",
                            "force_release_slot": False,
                        },
                    },
                }
            ]
        )[0]
        cancel_data = self._parse_tool_json(r_cancel)
        self.assertTrue(cancel_data["ok"])
        self.assertEqual(cancel_data["task"]["status"], "cancelled")

        # 2.3 tick on idle queue (no active tasks left)
        r_tick = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 6,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {
                            "action": "tick",
                            "max_wait_sec": 1,
                            "check_api": False,
                        },
                    },
                }
            ]
        )[0]
        tick_data = self._parse_tool_json(r_tick)
        self.assertTrue(tick_data["ok"])
        self.assertFalse(tick_data["has_work"])
        self.assertEqual(tick_data["summary"]["cancelled"], 1)

        # 2.4 dashboard refresh (isolated inside temp state_root)
        r_dash = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {
                            "action": "dashboard",
                            "mount": False,
                            "check_api": False,
                        },
                    },
                }
            ]
        )[0]
        dash_data = self._parse_tool_json(r_dash)
        self.assertTrue(dash_data["ok"])
        state_json_path = Path(dash_data["state_path"]).resolve()
        self.assertTrue(state_json_path.is_file())
        self.assertTrue(str(state_json_path).startswith(str(self.state_root.resolve())))
        rendered_state = json.loads(state_json_path.read_text(encoding="utf-8"))
        self.assertEqual(rendered_state["factory"]["summary"]["cancelled"], 1)

        # 2.5 smoke_m2 dry-run (default clone strategy, inode preserved)
        r_smoke = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 8,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {
                            "action": "smoke_m2",
                            "slot": "slot-1",
                            "dry_run": True,
                        },
                    },
                }
            ]
        )[0]
        smoke_data = self._parse_tool_json(r_smoke)
        self.assertTrue(smoke_data["ok"])
        self.assertTrue(smoke_data["dry_run"])
        self.assertEqual(smoke_data["git_strategy"], "clone")
        self.assertTrue(smoke_data["harvest_ok"])
        self.assertTrue(smoke_data["released"])
        self.assertTrue(smoke_data["inode_preserved"])
        self.assertFalse(smoke_data["initial_qc_check"]["passed"])

    def test_factory_mcp_validation_and_nul_guards(self) -> None:
        resps = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {"action": "drop_all"},
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {
                            "action": "enqueue",
                            "tasks": [{"title": "bad", "prompt": "hi\u0000nul"}],
                        },
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_factory",
                        "arguments": {"action": "tick", "max_wait_sec": -5},
                    },
                },
            ]
        )
        for r in resps:
            self.assertTrue(r["result"].get("isError"))
        self.assertIn("NUL", resps[1]["result"]["content"][0]["text"])
        self.assertIn("max_wait_sec", resps[2]["result"]["content"][0]["text"])

    # ------------------------------------------------------------------
    # 3. `gemini_api_run` MCP End-to-End Flow
    # ------------------------------------------------------------------
    def test_api_mcp_status_route_usage_and_run_dry_run(self) -> None:
        env_example = self.work_files / ".env.example"
        env_example.write_text("APP_MODE=demo\n", encoding="utf-8")
        real_env = self.work_files / ".env"
        real_env.write_text("SECRET_KEY=TOP_SECRET\n", encoding="utf-8")

        # 3.1 status (authenticated via fake binary) + route decisions + usage empty
        resps = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": {"name": "gemini_api_run", "arguments": {"action": "status"}},
                },
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {
                            "action": "route",
                            "engine": "auto",
                            "kind": "api_batch",
                            "api_authenticated": True,
                            "free_slots": 2,
                        },
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {
                            "action": "route",
                            "engine": "auto",
                            "kind": "api_batch",
                            "slot_mode": "git",
                            "api_authenticated": True,
                            "free_slots": 2,
                        },
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {
                            "action": "route",
                            "engine": "auto",
                            "kind": "api_batch",
                            "api_authenticated": False,
                            "free_slots": 2,
                        },
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {"action": "usage", "days": 7, "recent": 5},
                    },
                },
            ]
        )
        st = self._parse_tool_json(resps[0])
        self.assertTrue(st["ok"])
        self.assertTrue(st["authenticated"])

        route_api = self._parse_tool_json(resps[1])
        self.assertEqual(route_api["engine"], "api")

        route_git = self._parse_tool_json(resps[2])
        self.assertEqual(route_git["engine"], "desktop")

        route_fallback = self._parse_tool_json(resps[3])
        self.assertEqual(route_fallback["engine"], "desktop")

        usage_empty = self._parse_tool_json(resps[4])
        self.assertTrue(usage_empty["ok"])
        self.assertEqual(usage_empty["total_calls"], 0)

        # 3.2 run dry-run with leading-dash Markdown prompt, leading-dash system, and .env.example allowed
        r_dry = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 6,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {
                            "action": "run",
                            "prompt": "- 第一条需求\n- 第二条需求",
                            "system": "- 使用简洁中文回答",
                            "model": "gemini-4-hydrogen",
                            "command": "generate",
                            "input_files": [str(env_example)],
                            "dry_run": True,
                            "task_id": "dry-mcp-01",
                        },
                    },
                }
            ]
        )[0]
        self.assertFalse(r_dry["result"].get("isError", False))
        dry_data = self._parse_tool_json(r_dry)
        self.assertTrue(dry_data["ok"])
        self.assertTrue(dry_data["dry_run"])
        self.assertEqual(dry_data["dry_run_request"]["body"]["stdin"], "- 第一条需求\n- 第二条需求")
        # Secret header from fake CLI must be redacted!
        self.assertNotIn(FAKE_REDACTED_KEY, json.dumps(dry_data))
        self.assertEqual(dry_data["dry_run_request"]["headers"]["x-goog-api-key"], "[REDACTED]")

        # 3.2b status when auth is unset returns auth_required=True cleanly
        r_unset = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 60,
                    "method": "tools/call",
                    "params": {"name": "gemini_api_run", "arguments": {"action": "status"}},
                }
            ],
            extra_env={"FAKE_GEMINI_API_AUTH": "unset"},
        )[0]
        unset_data = self._parse_tool_json(r_unset)
        self.assertTrue(unset_data["ok"])
        self.assertFalse(unset_data["authenticated"])
        self.assertTrue(unset_data["auth_required"])

        # 3.3 run with real .env MUST be blocked + NUL byte blocked + bad action blocked
        r_bad = self._run_mcp(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {
                            "action": "run",
                            "prompt": "read secret",
                            "input_files": [str(real_env)],
                            "dry_run": True,
                        },
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 8,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {"action": "run", "prompt": "bad\u0000nul", "dry_run": True},
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 9,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_api_run",
                        "arguments": {"action": "configure"},
                    },
                },
            ]
        )
        for item in r_bad:
            self.assertTrue(item["result"].get("isError"))
        self.assertEqual(self._parse_tool_json(r_bad[0])["error_code"], "validation_error")
        self.assertIn("NUL", r_bad[1]["result"]["content"][0]["text"])

    # ------------------------------------------------------------------
    # 4. `dispatcher.py` Thin CLI Subcommand Delegation
    # ------------------------------------------------------------------
    def test_dispatcher_cli_delegation_help_and_commands(self) -> None:
        env = self._isolated_env()

        # Root --help lists all 4 delegated subcommands and v1.4.0
        root_help = subprocess.run(
            [sys.executable, str(DISPATCHER_PY), "--help"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=20,
            check=False,
        )
        self.assertEqual(root_help.returncode, 0, msg=root_help.stderr)
        normalized_help = " ".join(root_help.stdout.split())
        self.assertIn("v1.4.0", normalized_help)
        self.assertIn("18890", normalized_help)
        self.assertIn("optional local preview service", normalized_help)
        for sub in ("slot", "factory", "api", "dashboard"):
            self.assertIn(sub, root_help.stdout)

        # Each delegated `--help` exits cleanly with its target module help
        expected_markers = {
            "slot": "slot",
            "factory": "Factory Scheduler",
            "api": "gemini-api",
            "dashboard": "18890",
        }
        for sub, marker in expected_markers.items():
            proc = subprocess.run(
                [sys.executable, str(DISPATCHER_PY), sub, "--help"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                env=env,
                timeout=20,
                check=False,
            )
            self.assertEqual(
                proc.returncode,
                0,
                msg=f"dispatcher.py {sub} --help failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}",
            )
            self.assertIn(marker, proc.stdout)

        # Live isolated subcommand execution through dispatcher.py
        fac_st = subprocess.run(
            [sys.executable, str(DISPATCHER_PY), "factory", "status"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=20,
            check=False,
        )
        self.assertEqual(fac_st.returncode, 0, msg=fac_st.stderr)
        self.assertTrue(json.loads(fac_st.stdout)["ok"])

        api_usage = subprocess.run(
            [sys.executable, str(DISPATCHER_PY), "api", "usage", "--days", "7"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=20,
            check=False,
        )
        self.assertEqual(api_usage.returncode, 0, msg=api_usage.stderr)
        self.assertTrue(json.loads(api_usage.stdout)["ok"])

        dash_render = subprocess.run(
            [sys.executable, str(DISPATCHER_PY), "dashboard", "render", "--skip-api-check"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=20,
            check=False,
        )
        self.assertEqual(dash_render.returncode, 0, msg=dash_render.stderr)
        dash_obj = json.loads(dash_render.stdout)
        self.assertTrue(dash_obj["ok"])
        self.assertTrue(Path(dash_obj["html_path"]).is_file())
        self.assertTrue(Path(dash_obj["state_path"]).is_file())


if __name__ == "__main__":
    unittest.main()
