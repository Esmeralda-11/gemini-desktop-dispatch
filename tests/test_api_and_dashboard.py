#!/usr/bin/env python3
"""
Unit & integration tests for `scripts/api_pool.py` and `scripts/dashboard_renderer.py`.

All tests run against isolated temporary `GEMINI_DESKTOP_DISPATCH_HOME` directories
so real plugin state and `127.0.0.1:18890` mounts are never mutated during test runs.
"""

from __future__ import annotations

import contextlib
import datetime as dt
import functools
import http.server
import io
import json
import os
import re
import shutil
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import api_pool  # noqa: E402
import dashboard_renderer  # noqa: E402
import dispatcher  # noqa: E402

REAL_GEMINI_API_BIN = Path.home() / ".local" / "bin" / ("gemini-api.exe" if sys.platform == "win32" else "gemini-api")

FAKE_KEY_WHOAMI = "AIza" + "FakeTestKeyWhoami001"
FAKE_KEY_DRYRUN = "AIza" + "FakeTestKeyDryRun002"
FAKE_KEY_LEAK = "AIza" + "FakeTestKeyLeak00003"


def _tmp_base_dir() -> str | None:
    """Use /tmp on macOS (outside /private/var) and non-AppData dir on Windows."""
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
    """Windows-safe rmtree that clears read-only bits before unlinking."""
    if not path.exists():
        return

    def _handle_err(func: object, target: str, _exc: object) -> None:
        try:
            os.chmod(target, stat.S_IWRITE | stat.S_IREAD)
        except OSError:
            pass
        if callable(func):
            func(target)

    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=_handle_err)
    else:
        shutil.rmtree(path, onerror=_handle_err)


def _write_executable_python(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    if sys.platform == "win32":
        py_path = path.with_suffix(".py")
        py_path.write_text(body.lstrip("\n"), encoding="utf-8")
        cmd_path = path.with_suffix(".cmd")
        cmd_path.write_text(f'@echo off\r\n"{sys.executable}" "{py_path}" %*\r\n', encoding="utf-8")
        return cmd_path
    script = f"#!{sys.executable}\n{body}"
    path.write_text(script, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return path


class TestApiPoolRouting(unittest.TestCase):
    def test_local_writes_always_route_to_desktop(self) -> None:
        cases = [
            {"folder": "/tmp/work", "engine": "api"},
            {"workspace_dir": "/tmp/work", "engine": "auto", "kind": "api_batch"},
            {"slot_mode": "git", "engine": "api", "kind": "quick_draft"},
            {"slot_mode": "pack", "engine": "api", "kind": "multimodal"},
            {"mode": "git", "engine": "auto"},
            {"source_repo": "/tmp/repo", "engine": "api"},
        ]
        for spec in cases:
            engine, reason = api_pool.choose_engine(
                spec, api_authenticated=True, free_desktop_slots=0
            )
            self.assertEqual(engine, "desktop", msg=f"spec={spec} reason={reason}")
            self.assertIn("desktop", reason)

    def test_explicit_engine_respected_for_non_write_tasks(self) -> None:
        eng, _ = api_pool.choose_engine(
            {"engine": "desktop", "kind": "api_batch"},
            api_authenticated=True,
            free_desktop_slots=0,
        )
        self.assertEqual(eng, "desktop")

        eng_api_ok, _ = api_pool.choose_engine(
            {"engine": "api"},
            api_authenticated=True,
            free_desktop_slots=4,
        )
        self.assertEqual(eng_api_ok, "api")

        eng_api_unauth, reason = api_pool.choose_engine(
            {"engine": "api"},
            api_authenticated=False,
            free_desktop_slots=4,
        )
        self.assertEqual(eng_api_unauth, "api")
        self.assertIn("auth_required", reason)

    def test_auto_routing_when_authenticated(self) -> None:
        for kind in ("api_batch", "multimodal", "deep_research", "quick_draft"):
            eng, _ = api_pool.choose_engine(
                {"engine": "auto", "kind": kind},
                api_authenticated=True,
                free_desktop_slots=4,
            )
            self.assertEqual(eng, "api", msg=f"kind={kind}")

        eng_full, _ = api_pool.choose_engine(
            {"engine": "auto", "kind": "plain_text"},
            api_authenticated=True,
            free_desktop_slots=0,
        )
        self.assertEqual(eng_full, "api")

        eng_free, _ = api_pool.choose_engine(
            {"engine": "auto", "kind": "plain_text"},
            api_authenticated=True,
            free_desktop_slots=2,
        )
        self.assertEqual(eng_free, "desktop")

    def test_auto_routing_falls_back_to_desktop_when_unauthenticated(self) -> None:
        for spec in (
            {"engine": "auto", "kind": "api_batch"},
            {"engine": "auto", "kind": "multimodal"},
            {"engine": "auto", "kind": "deep_research"},
            {"engine": "auto", "kind": "quick_draft"},
            {"engine": "auto"},
        ):
            eng, reason = api_pool.choose_engine(
                spec, api_authenticated=False, free_desktop_slots=0
            )
            self.assertEqual(eng, "desktop")
            self.assertIn("回退", reason)


class TestApiPoolExecutionAndSecurity(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_root = Path(tempfile.mkdtemp(prefix="gdd_api_test_", dir=_tmp_base_dir()))
        self.state_home = self.tmp_root / "state_home"
        self.state_home.mkdir(parents=True, exist_ok=True)
        self.work_dir = self.tmp_root / "work"
        self.work_dir.mkdir(parents=True, exist_ok=True)
        self.env_patch = mock.patch.dict(
            os.environ,
            {"GEMINI_DESKTOP_DISPATCH_HOME": str(self.state_home)},
            clear=False,
        )
        self.env_patch.start()

    def tearDown(self) -> None:
        self.env_patch.stop()
        _rmtree_readonly_safe(self.tmp_root)

    def _make_mock_gemini_api(
        self,
        *,
        auth_mode: str = "keyring",
        response_shape: str = "steps",
        record_file: Path | None = None,
    ) -> Path:
        rec_str = str(record_file) if record_file else ""
        body = f"""
import json, sys
from pathlib import Path

args = sys.argv[1:]
cmd = args[0] if args else ""
record_file = {rec_str!r}
auth_mode = {auth_mode!r}
response_shape = {response_shape!r}

if cmd == "whoami":
    if auth_mode == "exit3":
        print(json.dumps({{"error_type": "authentication_error", "exit_code": 3}}))
        raise SystemExit(3)
    if auth_mode == "unset":
        print(json.dumps({{
            "credentials": {{
                "api-key": {{"source": "unset", "value": "(not set)"}},
                "access-token": {{"source": "unset", "value": "(not set)"}},
            }}
        }}))
        raise SystemExit(0)
    print(json.dumps({{
        "credentials": {{
            "api-key": {{"source": auth_mode, "value": {FAKE_KEY_WHOAMI!r}}},
            "access-token": {{"source": "unset", "value": "(not set)"}},
        }}
    }}))
    raise SystemExit(0)

stdin_data = sys.stdin.read() if "--stdin" in args else ""
if record_file:
    Path(record_file).write_text(json.dumps({{"args": args, "stdin": stdin_data}}), encoding="utf-8")

if "--dry-run" in args:
    print(json.dumps({{
        "dry_run": True,
        "request": {{
            "method": "POST",
            "url": "https://generativelanguage.googleapis.com/v1beta/interactions",
            "headers": {{"x-goog-api-key": {FAKE_KEY_DRYRUN!r}}},
            "body": {{"input": stdin_data, "stream": False}}
        }}
    }}))
    raise SystemExit(0)

if auth_mode in ("unset", "exit3"):
    print(json.dumps({{"error_type": "authentication_error", "message": "Permission denied", "exit_code": 3}}))
    raise SystemExit(3)

if response_shape == "steps":
    payload = {{
        "id": "v1_mock_interaction_001",
        "status": "completed",
        "steps": [
            {{"type": "thought", "content": [{{"type": "text", "text": "internal thought"}}]}},
            {{"type": "model_output", "content": [{{"type": "text", "text": "Hello from mock steps!"}}]}}
        ],
        "usage": {{
            "total_input_tokens": 120,
            "total_output_tokens": 45,
            "total_thought_tokens": 15,
            "total_tokens": 180
        }}
    }}
elif response_shape == "candidates":
    payload = {{
        "interaction_id": "v1_mock_cand_002",
        "candidates": [
            {{"content": {{"parts": [{{"text": "Fallback candidate text"}}]}}}}
        ],
        "usageMetadata": {{
            "promptTokenCount": 50,
            "candidatesTokenCount": 25,
            "totalTokenCount": 75
        }}
    }}
elif response_shape == "runtime_error":
    print("Runtime boom with key " + {FAKE_KEY_LEAK!r}, file=sys.stderr)
    raise SystemExit(1)
else:
    payload = {{"id": "v1_plain_003", "text": "Plain text fallback", "usage": {{"input_tokens": 10, "output_tokens": 5}}}}

print(json.dumps(payload, ensure_ascii=False))
"""
        return _write_executable_python(self.tmp_root / f"mock-gemini-api-{auth_mode}-{response_shape}", body)

    def test_check_api_status_authenticated_and_never_leaks_key(self) -> None:
        mock_bin = self._make_mock_gemini_api(auth_mode="keyring")
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_bin)}):
            st = api_pool.check_api_status()
        self.assertTrue(st["ok"])
        self.assertTrue(st["installed"])
        self.assertTrue(st["authenticated"])
        self.assertFalse(st["auth_required"])
        self.assertEqual(st["auth_source"], "api-key:keyring")
        self.assertNotIn(FAKE_KEY_WHOAMI, json.dumps(st))

    def test_check_api_status_unset_and_exit3(self) -> None:
        for mode in ("unset", "exit3"):
            mock_bin = self._make_mock_gemini_api(auth_mode=mode)
            with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_bin)}):
                st = api_pool.check_api_status()
            self.assertTrue(st["ok"], msg=f"mode={mode}")
            self.assertFalse(st["authenticated"], msg=f"mode={mode}")
            self.assertTrue(st["auth_required"], msg=f"mode={mode}")
            self.assertIn("setup_hint", st)

    def test_mock_run_extracts_steps_writes_output_and_redacts_ledger(self) -> None:
        rec_file = self.tmp_root / "recorded_call.json"
        mock_bin = self._make_mock_gemini_api(auth_mode="keyring", response_shape="steps", record_file=rec_file)
        sample_env = self.work_dir / ".env.example"
        sample_env.write_text("PORT=8080\n", encoding="utf-8")
        out_md = self.work_dir / "deliverables" / "reply.md"
        secret_prompt = "TOP_SECRET_PROMPT_STRING_DO_NOT_LOG"

        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_bin)}):
            res = api_pool.run_api_task(
                secret_prompt,
                model="gemini-4-hydrogen",
                system="Be exact.",
                input_files=[str(sample_env)],
                previous_interaction_id="v1_prev_999",
                output_file=str(out_md),
                task_id="task-mock-1",
            )

        self.assertTrue(res["ok"])
        self.assertEqual(res["text"], "Hello from mock steps!")
        self.assertEqual(res["interaction_id"], "v1_mock_interaction_001")
        self.assertEqual(res["usage"]["total_tokens"], 180)
        self.assertEqual(res["saved_to"], str(out_md.resolve()))
        self.assertEqual(out_md.read_text(encoding="utf-8"), "Hello from mock steps!")

        recorded = json.loads(rec_file.read_text(encoding="utf-8"))
        self.assertEqual(recorded["stdin"], secret_prompt)
        self.assertIn("--stream=false", recorded["args"])
        self.assertIn("--stdin", recorded["args"])
        self.assertNotIn("--usage", recorded["args"])
        self.assertIn("--previous-interaction-id", recorded["args"])
        self.assertIn("v1_prev_999", recorded["args"])

        ledger_path = api_pool.get_usage_ledger_path()
        self.assertTrue(ledger_path.is_file())
        ledger_raw = ledger_path.read_text(encoding="utf-8")
        self.assertNotIn(secret_prompt, ledger_raw)
        self.assertNotIn("AIzaSy", ledger_raw)
        self.assertNotIn("Hello from mock steps!", ledger_raw)

        # Run a second call (candidates fallback) + a failing call (runtime_error) and verify summarize_usage
        mock_cand = self._make_mock_gemini_api(auth_mode="env", response_shape="candidates")
        mock_err = self._make_mock_gemini_api(auth_mode="env", response_shape="runtime_error")
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_cand)}):
            r2 = api_pool.run_api_task("second prompt", task_id="task-mock-2")
        self.assertTrue(r2["ok"])
        self.assertEqual(r2["text"], "Fallback candidate text")
        self.assertEqual(r2["usage"]["total_tokens"], 75)

        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_err)}):
            r3 = api_pool.run_api_task("third prompt", task_id="task-mock-3")
        self.assertFalse(r3["ok"])
        self.assertEqual(r3["error_code"], "exit_1")
        self.assertNotIn(FAKE_KEY_LEAK, r3["error"])
        self.assertIn("[REDACTED]", r3["error"])

        summary = api_pool.summarize_usage(days=7)
        self.assertEqual(summary["total_calls"], 3)
        self.assertEqual(summary["success_calls"], 2)
        self.assertEqual(summary["failed_calls"], 1)
        self.assertAlmostEqual(summary["success_rate"], round(2 / 3, 4))
        self.assertEqual(summary["total_tokens"], 255)
        self.assertEqual(len(summary["recent"]), 3)
        self.assertEqual(summary["recent"][0]["task_id"], "task-mock-3")

    def test_dry_run_redacts_headers_and_does_not_pollute_usage_ledger(self) -> None:
        mock_bin = self._make_mock_gemini_api(auth_mode="unset", response_shape="steps")
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_bin)}):
            res = api_pool.run_api_task("dry run prompt", dry_run=True)
        self.assertTrue(res["ok"])
        self.assertTrue(res["dry_run"])
        self.assertEqual(
            res["dry_run_request"]["request"]["headers"]["x-goog-api-key"],
            "[REDACTED]",
        )
        self.assertFalse(api_pool.get_usage_ledger_path().exists())

    def test_secret_inputs_blocked_and_env_templates_allowed(self) -> None:
        for safe_name in (".env.example", ".env.sample", ".env.template"):
            p = self.work_dir / safe_name
            p.write_text("KEY=placeholder\n", encoding="utf-8")
            validated = api_pool.validate_input_files([str(p)])
            self.assertEqual(validated, [str(p.resolve())])

        secret_files = []
        for bad_rel in (".env", ".env.local", ".env.production", "credentials.json", "id_rsa"):
            p = self.work_dir / bad_rel
            p.write_text("SECRET=1\n", encoding="utf-8")
            secret_files.append(p)

        ssh_dir = self.work_dir / ".ssh"
        ssh_dir.mkdir(exist_ok=True)
        ssh_example = ssh_dir / ".env.example"
        ssh_example.write_text("tricky\n", encoding="utf-8")
        secret_files.append(ssh_example)

        symlink_escape = self.work_dir / "escape_dir"
        symlink_escape.mkdir(exist_ok=True)
        sym_path = symlink_escape / ".env.example"
        try:
            sym_path.symlink_to(self.work_dir / ".env")
            secret_files.append(sym_path)
        except OSError:
            if sys.platform != "win32":
                raise

        for bad_path in secret_files:
            with self.assertRaises(ValueError, msg=f"expected secret block for {bad_path}"):
                api_pool.run_api_task("should block", input_files=[str(bad_path)], dry_run=True)

        with self.assertRaises(ValueError):
            api_pool.run_api_task("bad output", output_file=str(self.work_dir / ".env"), dry_run=True)
        with self.assertRaises(ValueError):
            api_pool.run_api_task("bad zshrc", output_file=str(self.work_dir / ".zshrc"), dry_run=True)

    @unittest.skipUnless(
        REAL_GEMINI_API_BIN.is_file() and os.access(REAL_GEMINI_API_BIN, os.X_OK),
        "Local ~/.local/bin/gemini-api binary not present",
    )
    def test_live_gemini_api_whoami_and_dry_run(self) -> None:
        env = os.environ.copy()
        env.pop("GEMINI_API_BIN", None)
        with mock.patch.dict(os.environ, env, clear=True):
            os.environ["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
            st = api_pool.check_api_status()
            self.assertTrue(st["ok"])
            self.assertTrue(st["installed"])
            self.assertEqual(st["bin_path"], str(REAL_GEMINI_API_BIN))

            dry = api_pool.run_api_task(
                "live offline dry-run probe",
                model="gemini-4-hydrogen",
                dry_run=True,
            )
            self.assertTrue(dry["ok"])
            self.assertTrue(dry["dry_run"])
            req = dry["dry_run_request"]["request"]
            self.assertEqual(req["method"], "POST")
            self.assertEqual(req["body"]["input"], "live offline dry-run probe")
            self.assertFalse(req["body"]["stream"])

    def test_cli_subcommands(self) -> None:
        mock_bin = self._make_mock_gemini_api(auth_mode="unset")
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
        env["GEMINI_API_BIN"] = str(mock_bin)

        cp_status = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "api_pool.py"), "status"],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp_status.returncode, 0, msg=cp_status.stderr)
        self.assertTrue(json.loads(cp_status.stdout)["auth_required"])

        cp_route = subprocess.run(
            [
                sys.executable,
                str(SCRIPTS_DIR / "api_pool.py"),
                "route",
                "--kind",
                "deep_research",
                "--api-authenticated",
                "true",
                "--free-slots",
                "3",
            ],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp_route.returncode, 0, msg=cp_route.stderr)
        self.assertEqual(json.loads(cp_route.stdout)["engine"], "api")

        cp_dry = subprocess.run(
            [
                sys.executable,
                str(SCRIPTS_DIR / "api_pool.py"),
                "run",
                "--prompt",
                "cli dry run",
                "--dry-run",
            ],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp_dry.returncode, 0, msg=cp_dry.stderr)
        self.assertTrue(json.loads(cp_dry.stdout)["dry_run"])

        cp_usage = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "api_pool.py"), "usage", "--days", "7"],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp_usage.returncode, 0, msg=cp_usage.stderr)
        self.assertEqual(json.loads(cp_usage.stdout)["total_calls"], 0)

    def test_malformed_json_returns_error_preserves_output_and_logs_failure(self) -> None:
        bad_bin = _write_executable_python(
            self.tmp_root / "mock-gemini-api-malformed",
            """
import json, sys
args = sys.argv[1:]
if args and args[0] == "whoami":
    print(json.dumps({"credentials": {"api-key": {"source": "keyring", "value": "(masked)"}}}))
    raise SystemExit(0)
if "--stdin" in args:
    sys.stdin.read()
if "--dry-run" in args:
    sys.stdout.write("")
    raise SystemExit(0)
sys.stdout.write("{truncated")
raise SystemExit(0)
""",
        )
        out_file = self.work_dir / "keep.md"
        out_file.write_text("ORIGINAL_CONTENT_KEEP", encoding="utf-8")

        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(bad_bin)}):
            res_dry = api_pool.run_api_task("dry bad json", dry_run=True)
            self.assertFalse(res_dry["ok"])
            self.assertEqual(res_dry["error_code"], "invalid_json")
            self.assertFalse(api_pool.get_usage_ledger_path().exists())

            res = api_pool.run_api_task(
                "live bad json",
                output_file=str(out_file),
                task_id="task-malformed-1",
            )

        self.assertFalse(res["ok"])
        self.assertEqual(res["error_code"], "invalid_json")
        self.assertIsNone(res["saved_to"])
        self.assertEqual(out_file.read_text(encoding="utf-8"), "ORIGINAL_CONTENT_KEEP")

        summary = api_pool.summarize_usage(days=7)
        self.assertEqual(summary["total_calls"], 1)
        self.assertEqual(summary["failed_calls"], 1)
        self.assertEqual(summary["by_error_code"].get("invalid_json"), 1)

    def test_subprocess_oserror_and_image_missing_path_guard(self) -> None:
        mock_bin = self._make_mock_gemini_api(auth_mode="keyring", response_shape="steps")
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_bin)}):
            with mock.patch.object(api_pool.subprocess, "run", side_effect=OSError("spawn EACCES")):
                res_err = api_pool.run_api_task(
                    "will fail exec",
                    task_id="task-oserror-1",
                    check_auth_preflight=False,
                )
        self.assertFalse(res_err["ok"])
        self.assertEqual(res_err["error_code"], "exec_error")
        self.assertIn("EACCES", res_err["error"])

        img_bin = _write_executable_python(
            self.tmp_root / "mock-gemini-api-image-nopath",
            """
import json, sys
from pathlib import Path
args = sys.argv[1:]
if args and args[0] == "whoami":
    print(json.dumps({"credentials": {"api-key": {"source": "keyring", "value": "(masked)"}}}))
    raise SystemExit(0)
if "--stdin" in args:
    sys.stdin.read()
out_idx = args.index("--out")
Path(args[out_idx + 1]).write_bytes(b"\\x89PNG\\r\\n\\x1a\\nFAKEBIN")
print(json.dumps({"id": "v1_img_001", "status": "completed"}))
""",
        )
        img_out = self.work_dir / "hero.png"
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(img_bin)}):
            res_img = api_pool.run_api_task(
                "draw cat",
                command="image",
                output_file=str(img_out),
                task_id="task-img-1",
            )
        self.assertTrue(res_img["ok"])
        self.assertEqual(res_img["saved_to"], str(img_out.resolve()))
        self.assertEqual(img_out.read_bytes(), b"\x89PNG\r\n\x1a\nFAKEBIN")

    def test_fallback_regex_blocks_dot_env_subdir_and_leading_dash_prompts(self) -> None:
        with mock.patch.object(api_pool, "_dispatcher", None):
            self.assertTrue(api_pool._is_sensitive_path("/tmp/.env/foo.txt"))
            self.assertTrue(api_pool._is_sensitive_path("project/.env.example/bar.txt"))
            self.assertTrue(api_pool._is_sensitive_path("/tmp/.env"))
            self.assertFalse(api_pool._is_sensitive_path("/tmp/.env.example"))
            self.assertFalse(api_pool._is_sensitive_path("/tmp/.env.sample"))
            self.assertFalse(api_pool._is_sensitive_path("/tmp/.env.template"))

        sample_file = self.work_dir / "notes.txt"
        sample_file.write_text("hello", encoding="utf-8")
        dash_prompt = "- item 1\n- item 2"

        rec_analyze = self.tmp_root / "rec_analyze.json"
        mock_analyze = self._make_mock_gemini_api(auth_mode="keyring", record_file=rec_analyze)
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_analyze)}):
            r_an = api_pool.run_api_task(
                dash_prompt,
                command="analyze",
                input_files=[str(sample_file)],
                dry_run=True,
            )
        self.assertTrue(r_an["ok"])
        args_an = json.loads(rec_analyze.read_text(encoding="utf-8"))["args"]
        self.assertEqual(args_an[-2:], ["--", dash_prompt])

        rec_agent = self.tmp_root / "rec_agent.json"
        mock_agent = self._make_mock_gemini_api(auth_mode="keyring", record_file=rec_agent)
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(mock_agent)}):
            r_ag = api_pool.run_api_task(
                dash_prompt,
                command="deep_research",
                dry_run=True,
            )
        self.assertTrue(r_ag["ok"])
        args_ag = json.loads(rec_agent.read_text(encoding="utf-8"))["args"]
        self.assertEqual(args_ag[-2:], ["--", dash_prompt])

        if REAL_GEMINI_API_BIN.is_file() and os.access(REAL_GEMINI_API_BIN, os.X_OK):
            env = os.environ.copy()
            env.pop("GEMINI_API_BIN", None)
            with mock.patch.dict(os.environ, env, clear=True):
                os.environ["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
                live_an = api_pool.run_api_task(
                    dash_prompt,
                    command="analyze",
                    input_files=[str(sample_file)],
                    dry_run=True,
                )
                live_ag = api_pool.run_api_task(
                    dash_prompt,
                    command="deep_research",
                    dry_run=True,
                )
            self.assertTrue(live_an["ok"], msg=json.dumps(live_an, ensure_ascii=False))
            self.assertTrue(live_ag["ok"], msg=json.dumps(live_ag, ensure_ascii=False))

    def test_unc_and_device_paths_blocked_before_resolve(self) -> None:
        unc_samples = [
            r"\\evil-host\share\secret.txt",
            "//evil-host/share/secret.txt",
            r"\\.\pipe\named_pipe",
            r"\\?\UNC\evil-host\share\data.txt",
            r"\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\file.txt",
        ]
        with mock.patch.object(Path, "resolve", side_effect=AssertionError("Path.resolve must not run on UNC paths")):
            for sample in unc_samples:
                with self.assertRaises(ValueError, msg=f"expected UNC/device block for {sample}"):
                    api_pool.validate_input_files([sample])

    def test_resolve_gemini_api_bin_dir_rejection_bare_cmd_and_fallbacks(self) -> None:
        # 1. Directory must never be accepted as GEMINI_API_BIN
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": str(self.tmp_root)}):
            self.assertIsNone(api_pool.resolve_gemini_api_bin())
            st = api_pool.check_api_status()
            self.assertFalse(st["ok"])
            self.assertFalse(st["installed"])
            self.assertEqual(st["auth_source"], "missing_binary")
            res = api_pool.run_api_task("dir bin should fail", dry_run=True)
            self.assertFalse(res["ok"])
            self.assertEqual(res["error_code"], "binary_missing")

        # Also reject directory passed directly as bin_path
        st_direct = api_pool.check_api_status(bin_path=str(self.tmp_root))
        self.assertFalse(st_direct["installed"])
        self.assertEqual(st_direct["auth_source"], "missing_binary")

        # 2. Bare command name in GEMINI_API_BIN resolves via shutil.which
        bin_dir = self.tmp_root / "custom_path_bin"
        bare_mock = _write_executable_python(
            bin_dir / "custom-gemini-api-cli",
            """
import json, sys
print(json.dumps({"credentials": {"api-key": {"source": "env", "value": "(masked)"}}}))
raise SystemExit(0)
""",
        )
        new_path = str(bin_dir) + os.pathsep + os.environ.get("PATH", "")
        with mock.patch.dict(os.environ, {"GEMINI_API_BIN": bare_mock.name, "PATH": new_path}):
            resolved = api_pool.resolve_gemini_api_bin()
            self.assertIsNotNone(resolved)
            self.assertEqual(Path(resolved).resolve(), bare_mock.resolve())
            st_bare = api_pool.check_api_status()
            self.assertTrue(st_bare["ok"])
            self.assertTrue(st_bare["authenticated"])

        # 3. Unset GEMINI_API_BIN checks shutil.which before POSIX/Windows fallback candidates
        fake_which_bin = _write_executable_python(self.tmp_root / "which-hit-gemini-api", "raise SystemExit(0)\n")
        env_clean = os.environ.copy()
        env_clean.pop("GEMINI_API_BIN", None)
        with mock.patch.dict(os.environ, env_clean, clear=True):
            with mock.patch.object(api_pool.shutil, "which", return_value=str(fake_which_bin)) as m_which:
                self.assertEqual(api_pool.resolve_gemini_api_bin(), str(fake_which_bin))
                m_which.assert_called()

            # Simulate Windows lookup ordering when which returns None for .exe and hits .cmd
            fake_cmd = self.tmp_root / "gemini-api.cmd"
            fake_cmd.write_text("@echo off\r\n", encoding="utf-8")
            fake_cmd.chmod(fake_cmd.stat().st_mode | stat.S_IXUSR)
            with (
                mock.patch.object(api_pool, "IS_WINDOWS", True),
                mock.patch.object(
                    api_pool.shutil,
                    "which",
                    side_effect=lambda name: str(fake_cmd) if name == "gemini-api.cmd" else None,
                ),
            ):
                self.assertEqual(api_pool.resolve_gemini_api_bin(), str(fake_cmd))


class TestDashboardRenderer(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_root = Path(tempfile.mkdtemp(prefix="gdd_dash_test_", dir=_tmp_base_dir()))
        self.state_home = self.tmp_root / "state_home"
        self.state_home.mkdir(parents=True, exist_ok=True)
        self.slots_root = self.tmp_root / "gemini-slots"
        self.slots_root.mkdir(parents=True, exist_ok=True)
        self.env_patch = mock.patch.dict(
            os.environ,
            {
                "GEMINI_DESKTOP_DISPATCH_HOME": str(self.state_home),
                "GEMINI_SLOTS_ROOT": str(self.slots_root),
            },
            clear=False,
        )
        self.env_patch.start()

    def tearDown(self) -> None:
        self.env_patch.stop()
        _rmtree_readonly_safe(self.tmp_root)

    def test_empty_state_rendering_and_atomic_files(self) -> None:
        res = dashboard_renderer.render_dashboard(
            slots_root=self.slots_root,
            check_api=False,
        )
        self.assertTrue(res["ok"])
        html_path = Path(res["html_path"])
        state_path = Path(res["state_path"])
        self.assertTrue(html_path.is_file())
        self.assertTrue(state_path.is_file())

        # No leftover atomic .tmp files
        leftovers = list(html_path.parent.glob("*.tmp"))
        self.assertEqual(leftovers, [])

        state = json.loads(state_path.read_text(encoding="utf-8"))
        self.assertEqual(state["schema"], "gdd-dashboard-state/v1")
        self.assertEqual(len(state["slots"]["items"]), 4)
        self.assertEqual(
            [s["slot_id"] for s in state["slots"]["items"]],
            ["slot-1", "slot-2", "slot-3", "slot-4"],
        )
        self.assertEqual(state["approvals"], [])
        self.assertEqual(state["factory"]["tasks"], [])

    def test_populated_state_needs_approval_and_no_secret_leak(self) -> None:
        now_ep = time.time() - 125
        slots_dir = self.state_home / "slots"
        slots_dir.mkdir(parents=True, exist_ok=True)
        (slots_dir / "registry.json").write_text(
            json.dumps(
                {
                    "schema": "gdd-slot-registry/v1",
                    "slots_root": str(self.slots_root),
                    "updated_at": dashboard_renderer.now_iso(),
                    "slots": {
                        "slot-1": {
                            "slot_id": "slot-1",
                            "path": str(self.slots_root / "slot-1"),
                            "status": "leased",
                            "lease_id": "lease-001",
                            "mode": "git",
                            "git_strategy": "worktree",
                            "task_id": "task-approval-1",
                            "branch": "gdd/slot-1-lease-001",
                            "work_dir": str(self.slots_root / "slot-1" / "workspace"),
                            "acquired_epoch": now_ep,
                            "job_id": "job-20261203-abc123",
                        },
                        "slot-2": {
                            "slot_id": "slot-2",
                            "path": str(self.slots_root / "slot-2"),
                            "status": "leased",
                            "lease_id": "lease-002",
                            "mode": "pack",
                            "task_id": "task-rework-2",
                            "work_dir": str(self.slots_root / "slot-2" / "pack"),
                            "acquired_epoch": now_ep,
                        },
                        "slot-3": {
                            "slot_id": "slot-3",
                            "path": str(self.slots_root / "slot-3"),
                            "status": "idle",
                        },
                        "slot-4": {
                            "slot_id": "slot-4",
                            "path": str(self.slots_root / "slot-4"),
                            "status": "dirty",
                        },
                    },
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )

        factory_dir = self.state_home / "factory"
        factory_dir.mkdir(parents=True, exist_ok=True)
        (factory_dir / "config.json").write_text(
            json.dumps({"concurrency": 3, "max_concurrency": 4, "stagger_sec": 15.0, "max_rework": 1}),
            encoding="utf-8",
        )
        (factory_dir / "queue.json").write_text(
            json.dumps(
                {
                    "updated_at": dashboard_renderer.now_iso(),
                    "tasks": [
                        {
                            "task_id": "task-approval-1",
                            "title": "重构结算模块并跑单测",
                            "prompt": "SENSITIVE_RAW_PROMPT_MUST_NOT_APPEAR",
                            "status": "needs_approval",
                            "engine": "desktop",
                            "model": "Carbon",
                            "slot_id": "slot-1",
                            "slot_mode": "git",
                            "folder": str(self.slots_root / "slot-1"),
                            "job_id": "job-20261203-abc123",
                            "conv_id": "sidebar.conversation.c_111",
                            "approval_prompt": "是否允许在槽位目录执行 pytest 测试命令？",
                            "approval_buttons": ["允许一次", "拒绝"],
                            "qc": {"type": "code_test"},
                            "rework_count": 0,
                            "max_rework": 1,
                        },
                        {
                            "task_id": "task-rework-2",
                            "title": "生成产品评审网页稿",
                            "status": "reworking",
                            "engine": "desktop",
                            "model": "Neon",
                            "slot_id": "slot-2",
                            "slot_mode": "pack",
                            "qc": {"type": "html_check"},
                            "qc_result": {"type": "html_check", "passed": False, "summary": "发现 1 处占位符 TODO"},
                            "rework_count": 1,
                            "max_rework": 1,
                            "archive_dir": str(self.state_home / "factory" / "archives" / "20261203" / "task-rework-2"),
                        },
                        {
                            "task_id": "task-api-3",
                            "title": "批量摘要 20 条反馈",
                            "status": "completed",
                            "engine": "api",
                            "model": "gemini-4-hydrogen",
                            "qc": {"type": "ai_tone"},
                            "qc_result": {"type": "ai_tone", "passed": True, "summary": "A=0 B=1"},
                            "rework_count": 0,
                            "max_rework": 1,
                            "saved_to": str(self.tmp_root / "summary.md"),
                        },
                    ],
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )

        # Also add an unlinked standalone job needing approval
        jobs_dir = self.state_home / "jobs"
        jobs_dir.mkdir(parents=True, exist_ok=True)
        (jobs_dir / "standalone-job-9.json").write_text(
            json.dumps(
                {
                    "job_id": "standalone-job-9",
                    "status": "needs_approval",
                    "updated_at": dashboard_renderer.now_iso(),
                    "tasks": [
                        {
                            "index": 1,
                            "title": "独立派单核查",
                            "status": "needs_approval",
                            "folder": str(self.slots_root / "slot-3"),
                            "conv_id": "sidebar.conversation.c_999",
                            "approval_prompt": "需要人工确认权限",
                            "approval_buttons": ["继续"],
                        }
                    ],
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )

        # Add API usage ledger row
        ledger_dir = self.state_home / "api_pool"
        ledger_dir.mkdir(parents=True, exist_ok=True)
        (ledger_dir / "usage.jsonl").write_text(
            json.dumps(
                {
                    "timestamp": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
                    "task_id": "task-api-3",
                    "command": "generate",
                    "model": "gemini-4-hydrogen",
                    "ok": True,
                    "duration_sec": 2.4,
                    "usage": {"input_tokens": 300, "output_tokens": 120, "thought_tokens": 0, "total_tokens": 420},
                    "error_code": None,
                }
            )
            + "\n",
            encoding="utf-8",
        )

        api_override = {
            "ok": True,
            "installed": True,
            "bin_path": str(Path.home() / ".local" / "bin" / "gemini-api"),
            "authenticated": True,
            "auth_required": False,
            "auth_source": "api-key:keyring",
            "default_model": "gemini-4-hydrogen",
        }
        res = dashboard_renderer.render_dashboard(
            slots_root=self.slots_root,
            api_status_override=api_override,
        )
        state_path = Path(res["state_path"])
        raw_state_text = state_path.read_text(encoding="utf-8")
        self.assertNotIn("SENSITIVE_RAW_PROMPT_MUST_NOT_APPEAR", raw_state_text)

        state = json.loads(raw_state_text)
        self.assertEqual(len(state["approvals"]), 2)
        factory_approval = state["approvals"][0]
        self.assertEqual(factory_approval["slot_id"], "slot-1")
        self.assertEqual(factory_approval["approval_buttons"], ["允许一次", "拒绝"])
        self.assertIn("job-20261203-abc123", factory_approval["resume_command"])

        slot1 = state["slots"]["items"][0]
        self.assertEqual(slot1["task_title"], "重构结算模块并跑单测")
        self.assertGreaterEqual(slot1["elapsed_sec"], 120)
        self.assertEqual(state["engines"]["desktop"]["active_slots"], 2)
        self.assertEqual(state["engines"]["desktop"]["concurrency_cap"], 3)
        self.assertEqual(state["engines"]["api_pool"]["usage_7d"]["total_tokens"], 420)

        # Verify refresh_state updates atomically when queue changes
        (factory_dir / "queue.json").write_text(json.dumps({"tasks": []}), encoding="utf-8")
        ref = dashboard_renderer.refresh_state(slots_root=self.slots_root, check_api=False)
        self.assertTrue(ref["ok"])
        updated = json.loads(state_path.read_text(encoding="utf-8"))
        self.assertEqual(updated["factory"]["tasks"], [])

    def test_html_theme_chinese_labels_zero_cdn_and_js_syntax(self) -> None:
        html_doc = dashboard_renderer.build_dashboard_html()

        # Zero external CDN links
        self.assertNotRegex(html_doc, r'<script[^>]+src=["\']https?://')
        self.assertNotRegex(html_doc, r'<link[^>]+href=["\']https?://')

        # Sage-green minimalist dark default & light toggle palette
        self.assertIn('data-theme="dark"', html_doc)
        for token in (
            "#131411",
            "#1B1D1B",
            "#F5F6F3",
            "#848B80",
            "#98BF58",
            "#3C6117",
            "#FFFFFF",
            "#666D62",
            "#708D3D",
            "#5B762D",
        ):
            self.assertIn(token, html_doc)

        # Uniform 1px callout borders (no thick left stripe)
        self.assertNotIn("border-left: 3px", html_doc)
        self.assertNotIn("border-left: 4px", html_doc)

        # Clean minimalist Chinese labels (no redundant developer-noise parenthetical tags)
        for label in (
            "四个工位",
            "运行概览",
            "任务记录",
            "空闲",
            "运行中",
            "待确认",
            "代码工位",
            "文档工包",
            "官方接口池",
            "按需启用",
            "./state.json?t=",
        ):
            self.assertIn(label, html_doc, msg=f"Missing required UI label: {label}")

        for noisy in ("(polling)", "(state_root)", "(factory/queue.json)", "(none)", "(cap)", "(stagger)"):
            self.assertNotIn(noisy, html_doc, msg=f"Unexpected noisy developer tag in UI: {noisy}")

        # Verify all inline <script> blocks pass `node --check`
        node_bin = shutil.which("node")
        self.assertIsNotNone(node_bin, "node is required to syntax-check inline dashboard JS")
        scripts = re.findall(r"<script>([\s\S]*?)</script>", html_doc)
        self.assertGreaterEqual(len(scripts), 1)
        for idx, script_body in enumerate(scripts):
            js_file = self.tmp_root / f"dashboard_inline_{idx}.js"
            js_file.write_text(script_body, encoding="utf-8")
            cp = subprocess.run(
                [node_bin, "--check", str(js_file)],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                check=False,
            )
            self.assertEqual(cp.returncode, 0, msg=f"Inline JS #{idx} syntax error:\n{cp.stderr}")

    def test_mount_dashboard_with_mock_preview_server(self) -> None:
        dash_dir = self.state_home / "dashboard"
        alias = "gemini-factory-test"

        class _PrimaryPreviewHandler(http.server.SimpleHTTPRequestHandler):
            def translate_path(self, path: str) -> str:
                clean = path.split("?", 1)[0]
                prefix = f"/{alias}/"
                if clean.startswith(prefix):
                    rel = clean[len(prefix) :]
                    return str(dash_dir / rel)
                return str(self.directory)

            def end_headers(self) -> None:
                self.send_header("X-Preview-Source", "primary")
                self.send_header("Cache-Control", "no-cache")
                super().end_headers()

            def log_message(self, format: str, *args: object) -> None:
                return

        handler = functools.partial(_PrimaryPreviewHandler, directory=str(dash_dir))
        server = socketserver.TCPServer(("127.0.0.1", 0), handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        mount_record = self.tmp_root / "mount_args.json"
        mock_preview = _write_executable_python(
            self.tmp_root / "mock-agy-html-preview",
            f"""
import json, sys
from pathlib import Path
Path({str(mount_record)!r}).write_text(json.dumps(sys.argv[1:]), encoding="utf-8")
print(json.dumps({{"ok": True}}))
""",
        )

        try:
            res = dashboard_renderer.mount_dashboard(
                alias=alias,
                title="测试看板",
                dashboard_dir=dash_dir,
                slots_root=self.slots_root,
                preview_bin=str(mock_preview),
                port=port,
                check_api=False,
            )
        finally:
            server.shutdown()
            server.server_close()

        self.assertTrue(res["ok"], msg=json.dumps(res, ensure_ascii=False))
        self.assertEqual(res["http_checks"]["index_html"]["status"], 200)
        self.assertEqual(res["http_checks"]["state_json"]["status"], 200)
        self.assertEqual(res["preview_source"], "primary")
        self.assertEqual(res["cache_control"], "no-cache")

        recorded_argv = json.loads(mount_record.read_text(encoding="utf-8"))
        self.assertEqual(recorded_argv[0], "mount")
        self.assertEqual(recorded_argv[1], str((dash_dir / "index.html").resolve()))
        self.assertIn("--alias", recorded_argv)
        self.assertIn(alias, recorded_argv)

    def test_dashboard_cli_render_refresh_status(self) -> None:
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)

        cp_render = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "dashboard_renderer.py"), "render", "--skip-api-check"],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp_render.returncode, 0, msg=cp_render.stderr)
        out_render = json.loads(cp_render.stdout)
        self.assertTrue(out_render["ok"])
        self.assertTrue(Path(out_render["html_path"]).is_file())

        cp_refresh = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "dashboard_renderer.py"), "refresh", "--skip-api-check"],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp_refresh.returncode, 0, msg=cp_refresh.stderr)
        self.assertTrue(json.loads(cp_refresh.stdout)["ok"])

        cp_status = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "dashboard_renderer.py"), "status", "--alias", "nonexistent-test-alias", "--port", "1"],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp_status.returncode, 0, msg=cp_status.stderr)
        st = json.loads(cp_status.stdout)
        self.assertTrue(st["html_exists"])
        self.assertTrue(st["state_exists"])

    def test_dashboard_zero_config_conv_id_branch_and_proto_guard(self) -> None:
        factory_dir = self.state_home / "factory"
        factory_dir.mkdir(parents=True, exist_ok=True)
        (factory_dir / "config.json").write_text(
            json.dumps({"concurrency": 2, "max_concurrency": 4, "stagger_sec": 0, "max_rework": 0}),
            encoding="utf-8",
        )
        (factory_dir / "queue.json").write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "task_id": "task-zero-1",
                            "title": "验证零配置与分支展示 <img src=x onerror=alert(1)>",
                            "status": "needs_approval",
                            "engine": "desktop",
                            "model": "Carbon",
                            "slot_id": "slot-1",
                            "branch": "gdd/slot-1-lease-zero",
                            "conv_id": "sidebar.conversation.c_zero_999",
                            "job_id": "job-zero-1",
                            "approval_prompt": "确认执行？",
                            "approval_buttons": ["继续"],
                            "rework_count": 0,
                        },
                        {
                            "task_id": "task-proto-2",
                            "title": "原型键防御测试",
                            "status": "constructor",
                            "engine": "toString",
                            "qc": {"type": "valueOf", "state": "__proto__"},
                            "rework_count": 0,
                        },
                    ]
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )

        res = dashboard_renderer.render_dashboard(slots_root=self.slots_root, check_api=False)
        state = json.loads(Path(res["state_path"]).read_text(encoding="utf-8"))
        self.assertEqual(state["factory"]["config"]["stagger_sec"], 0.0)
        self.assertEqual(state["factory"]["config"]["max_rework"], 0)
        self.assertEqual(state["engines"]["desktop"]["stagger_sec"], 0.0)
        self.assertEqual(state["factory"]["tasks"][0]["max_rework"], 0)
        self.assertEqual(state["factory"]["tasks"][0]["branch"], "gdd/slot-1-lease-zero")
        self.assertEqual(state["factory"]["tasks"][0]["conv_id"], "sidebar.conversation.c_zero_999")

        html_doc = Path(res["html_path"]).read_text(encoding="utf-8")
        self.assertIn("对话编号", html_doc)
        self.assertIn("分支", html_doc)
        self.assertIn("Object.prototype.hasOwnProperty.call", html_doc)
        self.assertNotIn("desk.stagger_sec || 12", html_doc)

        # Inject exact camelCase prototype keys into statePayload before JS render to exercise mapGet() directly
        state_for_js = json.loads(json.dumps(state))
        state_for_js["factory"]["tasks"][1]["engine"] = "toString"
        state_for_js["factory"]["tasks"][1]["qc"] = {"type": "valueOf", "state": "__proto__"}

        # Execute the main inline JS against a lightweight Node mock DOM to verify runtime rendering
        node_bin = shutil.which("node")
        self.assertIsNotNone(node_bin)
        scripts = re.findall(r"<script>([\s\S]*?)</script>", html_doc)
        self.assertGreaterEqual(len(scripts), 1)
        main_script = scripts[-1]
        harness = f"""
const statePayload = {json.dumps(state_for_js, ensure_ascii=False)};
const elems = Object.create(null);
function makeEl(id) {{
  if (!elems[id]) {{
    elems[id] = {{
      id,
      innerHTML: "",
      textContent: "",
      value: "",
      style: {{}},
      attrs: Object.create(null),
      classList: {{
        add() {{}},
        remove() {{}},
        toggle() {{}}
      }},
      setAttribute(k, v) {{ this.attrs[k] = String(v); }},
      getAttribute(k) {{ return this.attrs[k] || null; }},
      addEventListener() {{}}
    }};
  }}
  return elems[id];
}}
global.document = {{
  documentElement: makeEl("html"),
  getElementById: (id) => makeEl(id),
  querySelector: () => makeEl("meta-cs"),
  querySelectorAll: () => [],
  addEventListener() {{}}
}};
global.localStorage = {{ getItem: () => null, setItem() {{}} }};
global.navigator = {{}};
global.setInterval = () => 1;
global.clearInterval = () => {{}};
global.setTimeout = () => 1;
global.clearTimeout = () => {{}};
global.fetch = () => Promise.resolve({{ ok: true, status: 200, json: () => Promise.resolve(statePayload) }});

{main_script}

setImmediate(() => {{
  const out = {{
    approvalsHtml: elems["approval-list"].innerHTML,
    slotsHtml: elems["slot-grid"].innerHTML,
    desktopKpiHtml: elems["desktop-kpi-row"].innerHTML,
    tbodyHtml: elems["factory-tbody"].innerHTML
  }};
  process.stdout.write(JSON.stringify(out));
  process.exit(0);
}});
"""
        cp = subprocess.run(
            [node_bin, "-e", harness],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp.returncode, 0, msg=f"Node render harness failed:\n{cp.stderr}")
        rendered = json.loads(cp.stdout)

        # Verify conv_id rendered in approvals, slots, and factory table with clean Chinese prefixes
        self.assertIn("对话编号", rendered["approvalsHtml"])
        self.assertIn("sidebar.conversation.c_zero_999", rendered["approvalsHtml"])
        self.assertIn("对话编号 sidebar.conversation.c_zero_999", rendered["slotsHtml"])
        self.assertIn("对话编号 sidebar.conversation.c_zero_999", rendered["tbodyHtml"])
        # Verify branch rendered in factory table
        self.assertIn("分支 gdd/slot-1-lease-zero", rendered["tbodyHtml"])
        # Verify falsy-zero preserved (stagger_sec=0 -> 0s, max_rework=0 -> 0/0)
        self.assertIn("<strong>0s</strong>", rendered["desktopKpiHtml"])
        self.assertIn("返工 0/0", rendered["tbodyHtml"])
        # Verify XSS escaped and prototype keys handled cleanly as unknown
        self.assertNotIn("<img src=x", rendered["tbodyHtml"])
        self.assertIn("&lt;img src=x onerror=alert(1)&gt;", rendered["tbodyHtml"])
        self.assertIn("未知状态 constructor", rendered["tbodyHtml"])
        self.assertIn("引擎 toString", rendered["tbodyHtml"])
        self.assertIn("质检 valueOf", rendered["tbodyHtml"])

    def test_mount_dashboard_graceful_degradation_env_port_and_subprocess_errors(self) -> None:
        missing_bin = self.tmp_root / "no-such-agy-html-preview"
        with mock.patch.dict(
            os.environ,
            {
                "AGY_HTML_PREVIEW_BIN": str(missing_bin),
                "AGY_HTML_PREVIEW_PORT": "19888",
            },
            clear=False,
        ):
            self.assertEqual(dashboard_renderer.get_default_preview_port(), 19888)
            res = dashboard_renderer.mount_dashboard(
                slots_root=self.slots_root,
                check_api=False,
            )
            self.assertTrue(res["ok"], msg=json.dumps(res, ensure_ascii=False))
            self.assertFalse(res["mounted"])
            self.assertTrue(res["degraded"])
            self.assertEqual(res["port"], 19888)
            self.assertTrue(Path(res["html_path"]).is_file())
            self.assertTrue(Path(res["state_path"]).is_file())
            self.assertIn("http.server", res["hint"])
            self.assertIn("file://", res["hint"])
            self.assertIn("19888", res["hint"])

            # CLI exit code is 0 on graceful degradation and prints degraded JSON
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = dashboard_renderer.main(["mount", "--slots-root", str(self.slots_root), "--skip-api-check"])
            self.assertEqual(rc, 0)
            cli_out = json.loads(buf.getvalue())
            self.assertTrue(cli_out["ok"])
            self.assertTrue(cli_out["degraded"])
            self.assertFalse(cli_out["mounted"])

            # get_dashboard_status honors AGY_HTML_PREVIEW_PORT when port is omitted
            st = dashboard_renderer.get_dashboard_status(alias="demo-alias")
            self.assertEqual(st["port"], 19888)
            self.assertIn(":19888/demo-alias/index.html", st["url"])

        # resolve_preview_bin falls back to shutil.which when default binary is absent
        fake_which_preview = self.tmp_root / "which-agy-html-preview"
        fake_which_preview.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        env_no_preview = os.environ.copy()
        env_no_preview.pop("AGY_HTML_PREVIEW_BIN", None)
        with (
            mock.patch.dict(os.environ, env_no_preview, clear=True),
            mock.patch.object(dashboard_renderer, "DEFAULT_PREVIEW_BIN", self.tmp_root / "missing-default-preview"),
            mock.patch.object(dashboard_renderer.shutil, "which", return_value=str(fake_which_preview)),
        ):
            self.assertEqual(dashboard_renderer.resolve_preview_bin(), str(fake_which_preview))

        # OSError & TimeoutExpired during subprocess.run return structured errors instead of raising
        stub_preview = _write_executable_python(self.tmp_root / "stub-preview", "raise SystemExit(0)\n")
        with mock.patch.object(dashboard_renderer.subprocess, "run", side_effect=OSError("spawn failed")):
            res_os = dashboard_renderer.mount_dashboard(
                slots_root=self.slots_root,
                preview_bin=str(stub_preview),
                check_api=False,
            )
            self.assertFalse(res_os["ok"])
            self.assertFalse(res_os["mounted"])
            self.assertIn("spawn failed", res_os["error"])
            self.assertIn("http.server", res_os["hint"])

        with mock.patch.object(
            dashboard_renderer.subprocess,
            "run",
            side_effect=subprocess.TimeoutExpired(cmd=[str(stub_preview)], timeout=20.0),
        ):
            res_to = dashboard_renderer.mount_dashboard(
                slots_root=self.slots_root,
                preview_bin=str(stub_preview),
                check_api=False,
            )
            self.assertFalse(res_to["ok"])
            self.assertFalse(res_to["mounted"])
            self.assertIn("超时", res_to["error"])

    def test_state_root_direct_param_without_env_mutation(self) -> None:
        alt_state = self.tmp_root / "alt_state_home"
        (alt_state / "factory").mkdir(parents=True, exist_ok=True)
        (alt_state / "api_pool").mkdir(parents=True, exist_ok=True)
        (alt_state / "factory" / "queue.json").write_text(
            json.dumps(
                {
                    "tasks": [
                        {
                            "task_id": "alt-task-99",
                            "title": "隔离状态目录直传验证",
                            "status": "queued",
                            "engine": "desktop",
                        }
                    ]
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
        (alt_state / "api_pool" / "usage.jsonl").write_text(
            json.dumps(
                {
                    "timestamp": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
                    "task_id": "alt-api-1",
                    "command": "generate",
                    "model": "gemini-4-hydrogen",
                    "ok": True,
                    "duration_sec": 1.2,
                    "usage": {"input_tokens": 100, "output_tokens": 50, "thought_tokens": 0, "total_tokens": 150},
                    "error_code": None,
                }
            )
            + "\n",
            encoding="utf-8",
        )

        before_env = os.environ.get("GEMINI_DESKTOP_DISPATCH_HOME")
        self.assertEqual(before_env, str(self.state_home))

        collected = dashboard_renderer.collect_state(
            slots_root=self.slots_root,
            state_root=alt_state,
            check_api=False,
        )
        self.assertEqual(collected["state_root"], str(alt_state))
        self.assertEqual([t["task_id"] for t in collected["factory"]["tasks"]], ["alt-task-99"])
        self.assertEqual(collected["engines"]["api_pool"]["usage_7d"]["total_tokens"], 150)

        rendered = dashboard_renderer.render_dashboard(
            slots_root=self.slots_root,
            state_root=alt_state,
            check_api=False,
        )
        self.assertEqual(Path(rendered["dashboard_dir"]), (alt_state / "dashboard").resolve())
        self.assertTrue((alt_state / "dashboard" / "index.html").is_file())
        self.assertFalse((self.state_home / "dashboard" / "index.html").exists())

        refreshed = dashboard_renderer.refresh_state(
            slots_root=self.slots_root,
            state_root=alt_state,
            check_api=False,
        )
        self.assertEqual(Path(refreshed["state_path"]), (alt_state / "dashboard" / "state.json").resolve())

        mounted = dashboard_renderer.mount_dashboard(
            slots_root=self.slots_root,
            state_root=alt_state,
            preview_bin=str(self.tmp_root / "missing-preview-bin"),
            check_api=False,
        )
        self.assertTrue(mounted["ok"])
        self.assertTrue(mounted["degraded"])
        self.assertEqual(Path(mounted["dashboard_dir"]), (alt_state / "dashboard").resolve())
        self.assertEqual(os.environ.get("GEMINI_DESKTOP_DISPATCH_HOME"), before_env)

    def test_dashboard_ux_details_persistence_inflight_windows_paths_and_wcag(self) -> None:
        html_doc = dashboard_renderer.build_dashboard_html()

        # Neutral branding & cross-platform wording
        self.assertNotIn("Ultra 赠金", html_doc)
        self.assertNotIn("需要去 Gemini.app", html_doc)
        self.assertIn("需要去桌面端 Gemini 点一下确认", html_doc)
        self.assertIn("如何启用官方接口池 (gemini-api)", html_doc)

        # WCAG AA contrast tokens & responsive narrow-viewport topbar
        self.assertIn("--fg-dim: #848B80;", html_doc)
        self.assertIn("--fg-dim: #666D62;", html_doc)
        self.assertIn("--accent-text: #5B762D;", html_doc)
        self.assertIn("flex-wrap: wrap;", html_doc)
        self.assertIn('rel="noopener noreferrer"', html_doc)

        node_bin = shutil.which("node")
        self.assertIsNotNone(node_bin)
        scripts = re.findall(r"<script>([\s\S]*?)</script>", html_doc)
        main_script = scripts[-1]

        poll1 = {
            "schema": "gdd-dashboard-state/v1",
            "state_root": r"C:\Users\Alice\gdd",
            "slots_root": r"C:\Users\Alice\gemini-slots",
            "approvals": [
                {
                    "task_id": "t-app-1",
                    "job_id": "job-1",
                    "conv_id": "c-1",
                    "slot_id": "slot-1",
                    "folder": r"C:\Users\Alice\gemini-slots\slot-1",
                    "title": "审批测试任务",
                    "approval_prompt": "请点击继续",
                    "approval_buttons": ["继续"],
                    "resume_command": "python scripts/dispatcher.py wait --job-id job-1 --timeout 180",
                }
            ],
            "slots": {"summary": {"total": 4, "idle": 4, "active": 0, "utilization_pct": 0}, "items": []},
            "engines": {
                "desktop": {
                    "active_slots": 0,
                    "idle_slots": 4,
                    "total_slots": 4,
                    "concurrency_cap": 2,
                    "max_concurrency": 4,
                    "stagger_sec": 12,
                    "utilization_pct": "not-a-number",
                },
                "api_pool": {
                    "status": {
                        "ok": True,
                        "installed": True,
                        "authenticated": False,
                        "setup_hint": "请先配置接口密钥",
                    },
                    "usage_7d": {},
                },
            },
            "factory": {
                "summary": {
                    "total": 7,
                    "queued": 1,
                    "acquiring_slot": 1,
                    "running": 1,
                    "qc_running": 1,
                    "reworking": 1,
                    "archiving": 1,
                    "cancelled": 1,
                },
                "tasks": [
                    {
                        "task_id": "t-win-1",
                        "title": "Windows 路径成果任务",
                        "status": "qc_running",
                        "engine": "desktop",
                        "preview_url": "http://127.0.0.1:18890/demo/index.html",
                        "deliverables": [r"C:\Users\Alice\Work\report.md"],
                        "qc": {"type": "code_test", "state": "pending"},
                        "rework_count": 0,
                        "max_rework": 1,
                    }
                ],
            },
        }
        poll2 = json.loads(json.dumps(poll1))
        poll3 = json.loads(json.dumps(poll1))
        poll3["approvals"].append(
            {
                "task_id": "t-app-2",
                "job_id": "job-2",
                "conv_id": "c-2",
                "slot_id": "slot-2",
                "folder": r"C:\Users\Alice\gemini-slots\slot-2",
                "title": "第二项审批任务",
                "approval_prompt": "再次确认",
                "approval_buttons": ["允许"],
                "resume_command": "python scripts/dispatcher.py wait --job-id job-2 --timeout 180",
            }
        )

        harness = f"""
const payloads = {json.dumps([poll1, poll2, poll3], ensure_ascii=False)};
let pollIdx = 0;
let pollCb = null;
const elems = Object.create(null);

function makeEl(id) {{
  if (!elems[id]) {{
    let _html = "";
    const el = {{
      id,
      htmlWrites: 0,
      textContent: "",
      value: "",
      style: {{}},
      attrs: Object.create(null),
      mockOpenDetails: [],
      classList: {{ add() {{}}, remove() {{}}, toggle() {{}} }},
      setAttribute(k, v) {{ this.attrs[k] = String(v); }},
      getAttribute(k) {{ return this.attrs[k] || null; }},
      addEventListener() {{}},
      querySelectorAll(sel) {{
        if (sel === "details[data-detail-key]") return this.mockOpenDetails;
        return [];
      }},
      get innerHTML() {{ return _html; }},
      set innerHTML(v) {{ _html = String(v); this.htmlWrites += 1; }}
    }};
    elems[id] = el;
  }}
  return elems[id];
}}

global.document = {{
  documentElement: makeEl("html"),
  getElementById: (id) => makeEl(id),
  querySelector: () => makeEl("meta-cs"),
  querySelectorAll: () => [],
  addEventListener() {{}}
}};
global.localStorage = {{ getItem: () => null, setItem() {{}} }};
global.navigator = {{}};
global.setInterval = (fn, ms) => {{
  if (ms === 3000) pollCb = fn;
  return 1;
}};
global.clearInterval = () => {{}};
global.setTimeout = () => 1;
global.clearTimeout = () => {{}};
global.fetch = () => {{
  const data = payloads[Math.min(pollIdx, payloads.length - 1)];
  pollIdx += 1;
  return Promise.resolve({{ ok: true, status: 200, json: () => Promise.resolve(data) }});
}};

{main_script}

async function waitTick() {{
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
}}

(async () => {{
  await waitTick(); // Poll #1 done
  const writesAfter1 = {{
    approvals: elems["approval-list"].htmlWrites,
    apiSetup: elems["api-setup-note"].htmlWrites
  }};

  // Simulate user expanding both <details> panels
  elems["approval-list"].mockOpenDetails = [
    {{ open: true, getAttribute: () => "approval:job-1:c-1" }}
  ];
  elems["api-setup-note"].mockOpenDetails = [
    {{ open: true, getAttribute: () => "api-setup" }}
  ];

  // Poll #2 with identical payload -> DOM must NOT be rewritten
  pollCb();
  await waitTick();
  const writesAfter2 = {{
    approvals: elems["approval-list"].htmlWrites,
    apiSetup: elems["api-setup-note"].htmlWrites
  }};

  // Poll #3 adds a second approval -> approval-list re-renders preserving open on first item
  pollCb();
  await waitTick();
  const out = {{
    writesAfter1,
    writesAfter2,
    approvalsWritesAfter3: elems["approval-list"].htmlWrites,
    apiSetupWritesAfter3: elems["api-setup-note"].htmlWrites,
    approvalsHtmlAfter3: elems["approval-list"].innerHTML,
    factorySummaryText: elems["factory-summary-text"].textContent,
    tbodyHtml: elems["factory-tbody"].innerHTML,
    desktopUtilText: elems["desktop-util-badge"].textContent
  }};
  process.stdout.write(JSON.stringify(out));
  process.exit(0);
}})();
"""
        cp = subprocess.run(
            [node_bin, "-e", harness],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
        self.assertEqual(cp.returncode, 0, msg=f"UX Node harness failed:\n{cp.stderr}")
        out = json.loads(cp.stdout)

        # Identical poll #2 did NOT rewrite approval-list or api-setup-note
        self.assertEqual(out["writesAfter1"]["approvals"], 1)
        self.assertEqual(out["writesAfter2"]["approvals"], 1)
        self.assertEqual(out["writesAfter1"]["apiSetup"], 1)
        self.assertEqual(out["writesAfter2"]["apiSetup"], 1)
        self.assertEqual(out["apiSetupWritesAfter3"], 1)

        # Poll #3 re-rendered approval-list while keeping first item's <details> open
        self.assertEqual(out["approvalsWritesAfter3"], 2)
        self.assertIn('data-detail-key="approval:job-1:c-1" open>', out["approvalsHtmlAfter3"])
        self.assertIn('data-detail-key="approval:job-2:c-2">', out["approvalsHtmlAfter3"])

        # Summary sums all 6 ACTIVE_TASK_STATUSES and displays cancelled count
        self.assertIn("进行中 6", out["factorySummaryText"])
        self.assertIn("已取消 1", out["factorySummaryText"])

        # Windows path formatting, rel="noopener noreferrer", and non-finite utilPct guard
        self.assertIn('href="file:///C:/Users/Alice/Work/report.md"', out["tbodyHtml"])
        self.assertIn(">Work/report.md</a>", out["tbodyHtml"])
        self.assertIn('rel="noopener noreferrer"', out["tbodyHtml"])
        self.assertEqual(out["desktopUtilText"], "占用 0%")


if __name__ == "__main__":
    unittest.main()
