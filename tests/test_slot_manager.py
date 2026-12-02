#!/usr/bin/env python3
"""Comprehensive regression & concurrency unit tests for M1 `slot_manager.py` and MCP `gemini_desktop_slot`."""

from __future__ import annotations

import concurrent.futures
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import dispatcher  # noqa: E402
import slot_manager  # noqa: E402

HAS_GIT = bool(shutil.which("git"))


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


def _git(cwd: Path, *args: str) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env["GIT_TERMINAL_PROMPT"] = "0"
    return subprocess.run(
        ["git", "-C", str(cwd), *args],
        check=True,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        env=env,
    )


class TestSlotManagerM1(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp_base = _tmp_base_dir()
        self._temp_dirs: list[Path] = []
        self.root = self._make_temp_dir("gdd_m1_")
        self.slots_root = self.root / "gemini-slots"
        self.state_root = self.root / "state"
        self._env_patch = mock.patch.dict(
            os.environ,
            {
                "GEMINI_SLOTS_ROOT": str(self.slots_root),
                "GEMINI_DESKTOP_DISPATCH_HOME": str(self.state_root),
            },
        )
        self._env_patch.start()

    def tearDown(self) -> None:
        self._env_patch.stop()
        for td in reversed(self._temp_dirs):
            _rmtree_readonly_safe(td)

    def _make_temp_dir(self, prefix: str = "gdd_slot_") -> Path:
        p = Path(tempfile.mkdtemp(prefix=prefix, dir=self._tmp_base))
        self._temp_dirs.append(p)
        return p

    def _init_git_repo(self, name: str = "src_repo") -> Path:
        if not HAS_GIT:
            self.skipTest("git binary not installed")
        repo = self.root / name
        repo.mkdir(parents=True, exist_ok=True)
        _git(repo, "init")
        _git(repo, "config", "user.email", "test@example.com")
        _git(repo, "config", "user.name", "Test User")
        (repo / "README.md").write_text("# Demo Repo\n", encoding="utf-8")
        (repo / "src").mkdir()
        (repo / "src" / "app.py").write_text("def greet():\n    return 'hello'\n", encoding="utf-8")
        _git(repo, "add", "README.md", "src/app.py")
        _git(repo, "commit", "-m", "initial commit")
        return repo

    def _run_mcp_requests(self, payloads: list[dict[str, Any]]) -> list[dict[str, Any]]:
        node_bin = shutil.which("node")
        if not node_bin:
            self.skipTest("node binary not available")
        stdin_blob = "\n".join(json.dumps(p, ensure_ascii=False) for p in payloads) + "\n"
        env = os.environ.copy()
        env["PYTHON_BIN"] = sys.executable
        env["PYTHONUTF8"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_root)
        cp = subprocess.run(
            [node_bin, str(REPO_ROOT / "scripts" / "mcp-server.mjs")],
            input=stdin_blob,
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            timeout=30,
            check=True,
            env=env,
        )
        lines = [ln for ln in cp.stdout.splitlines() if ln.strip()]
        return [json.loads(ln) for ln in lines]

    def test_init_idempotent_preserves_inodes_and_active_leases(self) -> None:
        res1 = slot_manager.init_slots()
        self.assertTrue(res1["ok"])
        self.assertEqual(res1["slot_count"], 4)
        self.assertEqual(res1["created"], ["slot-1", "slot-2", "slot-3", "slot-4"])
        inodes_before = {s["slot_id"]: Path(s["path"]).stat().st_ino for s in res1["slots"]}

        # Ensure slots.lock is strictly isolated from ui.lock
        self.assertTrue((self.state_root / "slots" / "slots.lock").exists())
        self.assertFalse((self.state_root / "ui.lock").exists())

        acq = slot_manager.acquire_slot("pack", slot_id="slot-2", brief_md="# Keep me\n")
        self.assertEqual(acq["slot_id"], "slot-2")

        # Re-running init MUST keep all inodes identical AND preserve active slot-2 lease
        res2 = slot_manager.init_slots()
        self.assertEqual(res2["created"], [])
        self.assertEqual(res2["existing"], ["slot-1", "slot-2", "slot-3", "slot-4"])
        inodes_after = {s["slot_id"]: Path(s["path"]).stat().st_ino for s in res2["slots"]}
        self.assertEqual(inodes_before, inodes_after)
        slot2 = next(s for s in res2["slots"] if s["slot_id"] == "slot-2")
        self.assertEqual(slot2["status"], "leased")
        self.assertEqual(slot2["lease_id"], acq["lease_id"])

    def test_git_worktree_lifecycle_sensitive_harvest_and_inode_release(self) -> None:
        repo = self._init_git_repo("wt_repo")
        main_head_before = _git(repo, "rev-parse", "HEAD").stdout.strip()
        slot_manager.init_slots()
        slot1_dir = (self.slots_root / "slot-1").resolve()
        ino_before = slot1_dir.stat().st_ino

        acq = slot_manager.acquire_slot(
            "git",
            slot_id="slot-1",
            owner="m1-test",
            task_id="T-WT-1",
            source_repo=str(repo),
            git_strategy="worktree",
        )
        self.assertTrue(acq["ok"])
        self.assertEqual(acq["git_strategy"], "worktree")
        workspace = Path(acq["work_dir"])
        self.assertTrue(workspace.is_dir())
        self.assertTrue((workspace / ".git").is_file())  # git worktree pointer file

        # Bind job_id & conv_id
        bound = slot_manager.bind_slot_job(
            acq["lease_id"],
            job_id="20261203-003000-abcdef",
            conv_id="sidebar.conversation.c_999",
            extend_ttl_sec=1800,
        )
        self.assertEqual(bound["slot"]["job_id"], "20261203-003000-abcdef")
        self.assertEqual(bound["slot"]["conv_id"], "sidebar.conversation.c_999")

        # Simulate worker edits: safe code + .env.example (allowed) + real .env (pre-staged!) + symlink to .env
        (workspace / "src" / "app.py").write_text("def greet():\n    return 'hello slot'\n", encoding="utf-8")
        (workspace / ".env.example").write_text("APP_PORT=3000\n", encoding="utf-8")
        (workspace / ".env").write_text("TOP_SECRET=never-harvest-me\n", encoding="utf-8")
        _git(workspace, "add", "-f", ".env")
        if sys.platform != "win32":
            (workspace / "sneaky_link").symlink_to(workspace / ".env")

        # Releasing unharvested lease without --force MUST fail
        with self.assertRaises(ValueError) as ctx_unharv:
            slot_manager.release_slot("slot-1")
        self.assertIn("harvest", str(ctx_unharv.exception))

        # Harvest with export_dir
        export_dir = self.root / "exported_wt"
        harv = slot_manager.harvest_slot(acq["lease_id"], export_dir=str(export_dir))
        self.assertTrue(harv["ok"])
        h = harv["harvest"]
        self.assertTrue(h["committed_new"])
        self.assertEqual(h["ahead_commits"], 1)
        self.assertIn("src/app.py", h["changed_files"])
        self.assertIn(".env.example", h["changed_files"])
        self.assertNotIn(".env", h["changed_files"])
        self.assertIn(".env", h["skipped_sensitive"])
        self.assertNotIn("env", h["skipped_sensitive"])
        if sys.platform != "win32":
            self.assertEqual(h["skipped_sensitive"], [".env", "sneaky_link"])
        else:
            self.assertEqual(h["skipped_sensitive"], [".env"])

        patch_text = Path(h["patch_path"]).read_text(encoding="utf-8")
        self.assertIn("hello slot", patch_text)
        self.assertIn("APP_PORT=3000", patch_text)
        self.assertNotIn("never-harvest-me", patch_text)
        self.assertTrue((export_dir / "changes.patch").is_file())

        # Source repo main branch MUST remain untouched
        self.assertEqual(_git(repo, "rev-parse", "HEAD").stdout.strip(), main_head_before)
        self.assertEqual(_git(repo, "status", "--porcelain").stdout.strip(), "")

        # Release cleanly: preserves slot-1 inode, removes children, preserves harvested branch, prunes worktree
        rel = slot_manager.release_slot("slot-1")
        self.assertTrue(rel["ok"])
        self.assertTrue(rel["branch_preserved"])
        self.assertEqual(rel["slot"]["status"], "idle")
        self.assertEqual(slot1_dir.stat().st_ino, ino_before)
        self.assertEqual(list(slot1_dir.iterdir()), [])

        # Verify harvested branch exists in source_repo and contains clean commit without .env
        branch_name = acq["branch"]
        files_in_branch = _git(repo, "ls-tree", "-r", "--name-only", branch_name).stdout.splitlines()
        self.assertIn(".env.example", files_in_branch)
        self.assertNotIn(".env", files_in_branch)
        wt_list = _git(repo, "worktree", "list", "--porcelain").stdout
        self.assertNotIn(str(workspace), wt_list)

    def test_git_clone_fallback_mode_and_delete_branch_on_release(self) -> None:
        repo = self._init_git_repo("clone_repo")
        main_head_before = _git(repo, "rev-parse", "HEAD").stdout.strip()
        slot_manager.init_slots()
        slot2_dir = (self.slots_root / "slot-2").resolve()
        ino_before = slot2_dir.stat().st_ino

        acq = slot_manager.acquire_slot(
            "git",
            slot_id="slot-2",
            source_repo=str(repo),
            git_strategy="clone",
            branch_name="gdd/custom-clone-test",
        )
        workspace = Path(acq["work_dir"])
        self.assertTrue((workspace / ".git").is_dir())  # self-contained .git directory for sandbox!

        # Make a local commit inside clone + uncommitted edit + .env.template + secret credentials.json
        (workspace / "README.md").write_text("# Demo Repo\nCommitted inside clone.\n", encoding="utf-8")
        _git(workspace, "add", "README.md")
        _git(workspace, "-c", "user.name=CloneWorker", "-c", "user.email=w@local", "commit", "-m", "worker commit")
        (workspace / ".env.template").write_text("TEMPLATE_KEY=placeholder\n", encoding="utf-8")
        (workspace / "credentials.json").write_text('{"secret":"blocked-cred"}\n', encoding="utf-8")

        harv = slot_manager.harvest_slot("slot-2")
        h = harv["harvest"]
        self.assertTrue(h["fetched_to_source"])
        self.assertEqual(h["ahead_commits"], 2)
        self.assertIn("README.md", h["changed_files"])
        self.assertIn(".env.template", h["changed_files"])
        self.assertIn("credentials.json", h["skipped_sensitive"])
        patch_text = Path(h["patch_path"]).read_text(encoding="utf-8")
        self.assertIn("Committed inside clone.", patch_text)
        self.assertIn("TEMPLATE_KEY=placeholder", patch_text)
        self.assertNotIn("blocked-cred", patch_text)

        # Source repo main untouched, but harvested branch fetched into source_repo!
        self.assertEqual(_git(repo, "rev-parse", "HEAD").stdout.strip(), main_head_before)
        fetched_sha = _git(repo, "rev-parse", "--verify", "refs/heads/gdd/custom-clone-test").stdout.strip()
        self.assertEqual(fetched_sha, h["head_sha"])

        # Release with delete_branch=True cleans slot & deletes isolated branch while preserving inode
        rel = slot_manager.release_slot("slot-2", delete_branch=True)
        self.assertFalse(rel["branch_preserved"])
        self.assertEqual(slot2_dir.stat().st_ino, ino_before)
        self.assertEqual(list(slot2_dir.iterdir()), [])
        rc = subprocess.run(
            ["git", "-C", str(repo), "show-ref", "--verify", "--quiet", "refs/heads/gdd/custom-clone-test"]
        ).returncode
        self.assertNotEqual(rc, 0)

    def test_pack_mode_staging_security_harvest_and_inode_preservation(self) -> None:
        slot_manager.init_slots()
        slot3_dir = (self.slots_root / "slot-3").resolve()
        ino_before = slot3_dir.stat().st_ino

        src_inputs = self.root / "pack_src"
        src_inputs.mkdir()
        doc_in = src_inputs / "spec.md"
        doc_in.write_text("# Spec Input\n", encoding="utf-8")
        env_ex = src_inputs / ".env.example"
        env_ex.write_text("API_BASE=https://example.test\n", encoding="utf-8")
        env_real = src_inputs / ".env"
        env_real.write_text("SECRET_TOKEN=must-block\n", encoding="utf-8")

        # Acquiring with real .env in input_files MUST fail and leave slot-3 idle & clean
        with self.assertRaises(ValueError):
            slot_manager.acquire_slot("pack", slot_id="slot-3", input_files=[str(env_real)])
        st_after_fail = slot_manager.get_slots_status(slot="slot-3")["slot"]
        self.assertEqual(st_after_fail["status"], "idle")
        self.assertEqual(list(slot3_dir.iterdir()), [])

        # Symlink in input_files MUST also be rejected
        if sys.platform != "win32":
            sym_in = src_inputs / "sym.env.example"
            sym_in.symlink_to(env_real)
            with self.assertRaises(ValueError):
                slot_manager.acquire_slot("pack", slot_id="slot-3", input_files=[str(sym_in)])

        # Valid acquire with spec.md + .env.example
        acq = slot_manager.acquire_slot(
            "pack",
            slot_id="slot-3",
            task_id="PACK-1",
            brief_md="# 产品方案任务\n输出到 outputs/plan.md\n",
            input_files=[str(doc_in), str(env_ex)],
            expected_outputs=["plan.md"],
        )
        pack_dir = Path(acq["pack_dir"])
        self.assertTrue((pack_dir / "BRIEF.md").is_file())
        self.assertTrue((pack_dir / "inputs" / "spec.md").is_file())
        self.assertTrue((pack_dir / "inputs" / ".env.example").is_file())
        self.assertTrue((pack_dir / "outputs").is_dir())
        status_obj = json.loads((pack_dir / "STATUS.json").read_text(encoding="utf-8"))
        self.assertEqual(status_obj["schema"], "gdd-slot-pack/v1")
        self.assertEqual(status_obj["state"], "ready")
        self.assertIn(".env.example", status_obj["inputs"])

        # Simulate Gemini.app writing deliverables + a sensitive .env + an unsafe symlink in outputs/
        (pack_dir / "outputs" / "plan.md").write_text("# Final Plan\nOK\n", encoding="utf-8")
        (pack_dir / "outputs" / "cfg").mkdir()
        (pack_dir / "outputs" / "cfg" / ".env.sample").write_text("SAMPLE=1\n", encoding="utf-8")
        (pack_dir / "outputs" / ".env").write_text("SECRET=leak\n", encoding="utf-8")
        if sys.platform != "win32":
            (pack_dir / "outputs" / "escape.txt").symlink_to(doc_in)

        export_dir = self.root / "pack_export"
        harv = slot_manager.harvest_slot("slot-3", export_dir=str(export_dir))
        h = harv["harvest"]
        self.assertEqual(sorted(h["output_files"]), ["cfg/.env.sample", "plan.md"])
        self.assertIn(".env", h["skipped_sensitive"])
        if sys.platform != "win32":
            self.assertIn("escape.txt", h["skipped_unsafe"])
        self.assertTrue((export_dir / "plan.md").is_file())
        self.assertTrue((export_dir / "cfg" / ".env.sample").is_file())
        self.assertFalse((export_dir / ".env").exists())

        rel = slot_manager.release_slot("slot-3")
        self.assertEqual(rel["slot"]["status"], "idle")
        self.assertEqual(slot3_dir.stat().st_ino, ino_before)
        self.assertEqual(list(slot3_dir.iterdir()), [])

    def test_ttl_expiry_reclaim_and_force_release(self) -> None:
        slot_manager.init_slots()
        inodes_before = {f"slot-{i}": (self.slots_root / f"slot-{i}").stat().st_ino for i in range(1, 5)}

        leases = []
        for i in range(4):
            acq = slot_manager.acquire_slot("pack", task_id=f"T-{i}", ttl_sec=2)
            leases.append(acq)

        # All 4 slots busy -> 5th acquire fails without reclaim_expired
        with self.assertRaises(RuntimeError):
            slot_manager.acquire_slot("pack", task_id="T-overflow")

        # Backdate expires_epoch on slot-1 and slot-2 to simulate expiry deterministically
        reg_path = self.state_root / "slots" / "registry.json"
        reg = json.loads(reg_path.read_text(encoding="utf-8"))
        past = time.time() - 10.0
        reg["slots"]["slot-1"]["expires_epoch"] = past
        reg["slots"]["slot-2"]["expires_epoch"] = past
        reg_path.write_text(json.dumps(reg), encoding="utf-8")

        st = slot_manager.get_slots_status()
        self.assertEqual(st["summary"]["expired"], 2)

        # Acquiring with reclaim_expired=True reclaims slot-1 & slot-2 and leases slot-1
        acq_reclaimed = slot_manager.acquire_slot("pack", task_id="T-new", reclaim_expired=True)
        self.assertEqual(acq_reclaimed["slot_id"], "slot-1")
        self.assertEqual(acq_reclaimed["reclaimed_slots"], ["slot-1", "slot-2"])

        # Force release works on unharvested slot-3
        rel_force = slot_manager.release_slot("slot-3", force=True)
        self.assertEqual(rel_force["slot"]["status"], "idle")

        inodes_after = {f"slot-{i}": (self.slots_root / f"slot-{i}").stat().st_ino for i in range(1, 5)}
        self.assertEqual(inodes_before, inodes_after)

    def test_concurrent_acquire_atomic_locking(self) -> None:
        slot_manager.init_slots()

        def worker(idx: int) -> tuple[bool, str]:
            try:
                res = slot_manager.acquire_slot("pack", owner=f"worker-{idx}", task_id=f"C-{idx}")
                return True, res["slot_id"]
            except Exception as exc:
                return False, str(exc)

        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            results = list(pool.map(worker, range(6)))

        succeeded = [val for ok, val in results if ok]
        failed = [val for ok, val in results if not ok]
        self.assertEqual(len(succeeded), 4, f"Expected exactly 4 leases, got {results}")
        self.assertEqual(sorted(succeeded), ["slot-1", "slot-2", "slot-3", "slot-4"])
        self.assertEqual(len(failed), 2)

        # Verify registry JSON is intact and consistent
        st = slot_manager.get_slots_status()
        self.assertEqual(st["summary"]["leased"], 4)
        self.assertEqual(st["summary"]["idle"], 0)

    def test_multiprocess_concurrent_acquire_and_cli_help_delegation(self) -> None:
        slot_manager.init_slots()
        env = os.environ.copy()
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_root)
        env["PYTHONUTF8"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"

        def spawn_acquire(idx: int) -> dict[str, Any]:
            cp = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "scripts" / "slot_manager.py"),
                    "acquire",
                    "--mode",
                    "pack",
                    "--owner",
                    f"proc-{idx}",
                    "--task-id",
                    f"MP-{idx}",
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
                env=env,
                timeout=30,
            )
            return json.loads(cp.stdout)

        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            results = list(pool.map(spawn_acquire, range(6)))

        ok_slots = sorted(r["slot_id"] for r in results if r.get("ok"))
        failed = [r for r in results if not r.get("ok")]
        self.assertEqual(ok_slots, ["slot-1", "slot-2", "slot-3", "slot-4"])
        self.assertEqual(len(failed), 2)

        # Verify dispatcher.py slot --help forwards cleanly without argparse collision
        cp_help = subprocess.run(
            [sys.executable, str(REPO_ROOT / "scripts" / "dispatcher.py"), "slot", "--help"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            env=env,
            timeout=15,
        )
        self.assertEqual(cp_help.returncode, 0)
        self.assertIn("acquire", cp_help.stdout)
        self.assertIn("harvest", cp_help.stdout)

    def test_dispatcher_slot_cli_delegation_and_mcp_end_to_end(self) -> None:
        env = os.environ.copy()
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_root)
        env["PYTHONUTF8"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"

        # 1) dispatcher.py slot init & status thin CLI delegation
        cp_init = subprocess.run(
            [sys.executable, str(REPO_ROOT / "scripts" / "dispatcher.py"), "slot", "init"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=True,
            env=env,
        )
        init_json = json.loads(cp_init.stdout)
        self.assertTrue(init_json["ok"])
        self.assertEqual(init_json["slot_count"], 4)

        cp_st = subprocess.run(
            [sys.executable, str(REPO_ROOT / "scripts" / "dispatcher.py"), "slot", "status"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=True,
            env=env,
        )
        st_json = json.loads(cp_st.stdout)
        self.assertEqual(st_json["summary"]["idle"], 4)

        # 2) End-to-end MCP server: tools/list + gemini_desktop_slot full lifecycle
        list_resps = self._run_mcp_requests([{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}])
        tool_names = [t["name"] for t in list_resps[0]["result"]["tools"]]
        for expected in (
            "gemini_desktop_batch",
            "gemini_desktop_followup",
            "gemini_desktop_wait",
            "gemini_desktop_doctor",
            "gemini_desktop_slot",
        ):
            self.assertIn(expected, tool_names)

        # Acquire via MCP
        acq_resp = self._run_mcp_requests(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_slot",
                        "arguments": {
                            "action": "acquire",
                            "mode": "pack",
                            "slot": "slot-4",
                            "task_id": "MCP-PACK-1",
                            "brief": "# MCP Brief\nWrite outputs/result.md\n",
                        },
                    },
                }
            ]
        )[0]
        self.assertNotIn("isError", acq_resp["result"])
        acq_payload = json.loads(acq_resp["result"]["content"][0]["text"])
        self.assertTrue(acq_payload["ok"])
        lease_id = acq_payload["lease_id"]
        pack_dir = Path(acq_payload["pack_dir"])
        (pack_dir / "outputs" / "result.md").write_text("# MCP Result\nDone.\n", encoding="utf-8")

        # Verify concurrent off-queue MCP calls (2 acquires + 1 status in one stdin batch) all complete cleanly
        batch_resps = self._run_mcp_requests(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_slot",
                        "arguments": {"action": "acquire", "mode": "pack", "brief": "Batch A"},
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_slot",
                        "arguments": {"action": "acquire", "mode": "pack", "brief": "Batch B"},
                    },
                },
                {
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_slot",
                        "arguments": {"action": "status"},
                    },
                },
            ]
        )
        by_id = {r["id"]: json.loads(r["result"]["content"][0]["text"]) for r in batch_resps}
        self.assertTrue(by_id[3]["ok"])
        self.assertTrue(by_id[4]["ok"])
        self.assertNotEqual(by_id[3]["slot_id"], by_id[4]["slot_id"])
        self.assertNotIn(by_id[3]["slot_id"], ("slot-4",))
        self.assertNotIn(by_id[4]["slot_id"], ("slot-4",))
        self.assertTrue(by_id[5]["ok"])

    def test_mcp_slot_sequential_lifecycle_and_invalid_action_error(self) -> None:
        self._run_mcp_requests(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 10,
                    "method": "tools/call",
                    "params": {"name": "gemini_desktop_slot", "arguments": {"action": "init"}},
                }
            ]
        )
        acq = json.loads(
            self._run_mcp_requests(
                [
                    {
                        "jsonrpc": "2.0",
                        "id": 11,
                        "method": "tools/call",
                        "params": {
                            "name": "gemini_desktop_slot",
                            "arguments": {"action": "acquire", "mode": "pack", "slot": "slot-1", "brief": "Hello"},
                        },
                    }
                ]
            )[0]["result"]["content"][0]["text"]
        )
        self.assertTrue(acq["ok"])
        lease_id = acq["lease_id"]
        (Path(acq["pack_dir"]) / "outputs" / "done.md").write_text("OK\n", encoding="utf-8")

        bind_p = json.loads(
            self._run_mcp_requests(
                [
                    {
                        "jsonrpc": "2.0",
                        "id": 12,
                        "method": "tools/call",
                        "params": {
                            "name": "gemini_desktop_slot",
                            "arguments": {"action": "bind", "slot": lease_id, "job_id": "20261203-004100-abc123"},
                        },
                    }
                ]
            )[0]["result"]["content"][0]["text"]
        )
        self.assertTrue(bind_p["ok"])
        self.assertEqual(bind_p["slot"]["job_id"], "20261203-004100-abc123")

        harv_p = json.loads(
            self._run_mcp_requests(
                [
                    {
                        "jsonrpc": "2.0",
                        "id": 13,
                        "method": "tools/call",
                        "params": {
                            "name": "gemini_desktop_slot",
                            "arguments": {"action": "harvest", "slot": lease_id},
                        },
                    }
                ]
            )[0]["result"]["content"][0]["text"]
        )
        self.assertTrue(harv_p["ok"])
        self.assertEqual(harv_p["harvest"]["output_files"], ["done.md"])

        rel_p = json.loads(
            self._run_mcp_requests(
                [
                    {
                        "jsonrpc": "2.0",
                        "id": 14,
                        "method": "tools/call",
                        "params": {
                            "name": "gemini_desktop_slot",
                            "arguments": {"action": "release", "slot": "slot-1"},
                        },
                    }
                ]
            )[0]["result"]["content"][0]["text"]
        )
        self.assertTrue(rel_p["ok"])
        self.assertEqual(rel_p["slot"]["status"], "idle")

        # Invalid action returns MCP tool error cleanly
        bad_resp = self._run_mcp_requests(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 15,
                    "method": "tools/call",
                    "params": {"name": "gemini_desktop_slot", "arguments": {"action": "drop_table"}},
                }
            ]
        )[0]
        self.assertTrue(bad_resp["result"].get("isError"))

    # ------------------------------------------------------------------
    # Round-2 security regressions (Defects #1 - #6 from m1-verifier)
    # ------------------------------------------------------------------
    def test_defect1_staged_git_mv_env_to_env_example_never_leaks(self) -> None:
        repo = self._init_git_repo("mv_leak_repo")
        (repo / ".env").write_text("TOP_SECRET=LEAKED_BY_RENAME\n", encoding="utf-8")
        _git(repo, "add", "-f", ".env")
        _git(repo, "commit", "-m", "track env for rename test")

        slot_manager.init_slots()
        acq = slot_manager.acquire_slot("git", slot_id="slot-1", source_repo=str(repo))
        ws = Path(acq["work_dir"])

        # Exact repro: staged `git mv .env .env.example` alongside a safe README edit
        _git(ws, "mv", ".env", ".env.example")
        (ws / "README.md").write_text("# Demo Repo\nSafe edit only.\n", encoding="utf-8")

        harv = slot_manager.harvest_slot("slot-1")
        h = harv["harvest"]
        self.assertEqual(h["changed_files"], ["README.md"])
        self.assertNotIn(".env.example", h["changed_files"])
        self.assertEqual(h["skipped_sensitive"], [".env", ".env.example"])
        self.assertNotIn("env", h["skipped_sensitive"])

        patch_text = Path(h["patch_path"]).read_text(encoding="utf-8")
        self.assertIn("Safe edit only.", patch_text)
        self.assertNotIn("LEAKED_BY_RENAME", patch_text)

        # Verify harvested branch tree does NOT contain .env.example
        branch_files = _git(repo, "ls-tree", "-r", "--name-only", acq["branch"]).stdout.splitlines()
        self.assertNotIn(".env.example", branch_files)

        slot_manager.release_slot("slot-1")

    def test_defect2_protected_and_malformed_branch_names_rejected(self) -> None:
        repo = self._init_git_repo("prot_branch_repo")
        slot_manager.init_slots()

        for bad_branch in (
            "main",
            "MAIN",
            "master",
            "HEAD",
            "head",
            "refs/heads/main",
            "REFS/tags/v1",
            "a/./b",
            "a/.hidden",
            "a/b.lock/c",
            "gdd/foo.lock",
        ):
            with self.assertRaises(ValueError, msg=f"Must reject branch {bad_branch!r}"):
                slot_manager.acquire_slot("git", slot_id="slot-1", source_repo=str(repo), branch_name=bad_branch)

        # Defense-in-depth: _teardown_git_workspace refuses `git branch -D` on protected branch even if tampered
        cur_branch = _git(repo, "rev-parse", "--abbrev-ref", "HEAD").stdout.strip()
        warnings = slot_manager._teardown_git_workspace(
            {"source_repo": str(repo), "branch": "main", "git_strategy": "clone"},
            self.slots_root / "slot-1",
            delete_branch=True,
            force=True,
        )
        self.assertTrue(any("拒绝删除受保护或非法分支" in w for w in warnings))
        self.assertEqual(_git(repo, "rev-parse", "--abbrev-ref", "HEAD").stdout.strip(), cur_branch)

    def test_defect3_lease_id_and_slot_path_traversal_blocked(self) -> None:
        slot_manager.init_slots()
        slot_manager.acquire_slot("pack", slot_id="slot-3", brief_md="# Pack\n")

        # 1) Traversal in slot_or_lease rejected immediately
        for bad_ref in ("../../escaped", "slot-1/../slot-2", "lease/bad"):
            with self.assertRaises(ValueError):
                slot_manager.get_slots_status(slot=bad_ref)
            with self.assertRaises(ValueError):
                slot_manager.harvest_slot(bad_ref)
            with self.assertRaises(ValueError):
                slot_manager.release_slot(bad_ref, force=True)

        # 2) Tampered registry lease_id="../../escaped_harvest" blocked on harvest
        reg_path = self.state_root / "slots" / "registry.json"
        reg = json.loads(reg_path.read_text(encoding="utf-8"))
        reg["slots"]["slot-3"]["lease_id"] = "../../escaped_harvest"
        reg_path.write_text(json.dumps(reg), encoding="utf-8")

        with self.assertRaises(ValueError):
            slot_manager.harvest_slot("slot-3")
        self.assertFalse((self.state_root / "escaped_harvest").exists())

        # 3) Tampered registry rec["path"] pointing outside slots_root MUST NOT be wiped on release
        victim_dir = self._make_temp_dir("gdd_victim_dir_")
        sentinel = victim_dir / "precious.txt"
        sentinel.write_text("DO NOT DELETE\n", encoding="utf-8")
        reg["slots"]["slot-3"]["path"] = str(victim_dir)
        reg_path.write_text(json.dumps(reg), encoding="utf-8")

        with self.assertRaises(ValueError):
            slot_manager.release_slot("slot-3", force=True)
        self.assertTrue(sentinel.is_file())
        self.assertEqual(sentinel.read_text(encoding="utf-8"), "DO NOT DELETE\n")

    def test_defect4_export_dir_forbidden_overlap_and_symlink_guards(self) -> None:
        slot_manager.init_slots()
        acq = slot_manager.acquire_slot("pack", slot_id="slot-2", brief_md="# Export test\n")
        pack_dir = Path(acq["pack_dir"])
        (pack_dir / "outputs" / "plan.md").write_text("# Plan\nSafe.\n", encoding="utf-8")

        # 1) Forbidden LaunchAgents path blocked
        fake_home = self._make_temp_dir("gdd_fake_home_exp_")
        la_dir = fake_home / "Library" / "LaunchAgents"
        la_dir.mkdir(parents=True, exist_ok=True)
        with self.assertRaises(ValueError):
            slot_manager.harvest_slot("slot-2", export_dir=str(la_dir))

        # 2) Overlap with slot_dir / pack/outputs / slots_root blocked
        for bad_overlap in (pack_dir / "outputs", self.slots_root / "slot-2" / "sub", self.slots_root):
            with self.assertRaises(ValueError):
                slot_manager.harvest_slot("slot-2", export_dir=str(bad_overlap))

        # 3) Pre-existing symlink target inside export_dir MUST NOT overwrite external victim file
        if sys.platform != "win32":
            victim = self.root / "victim_outside.txt"
            victim.write_text("ORIGINAL_VICTIM\n", encoding="utf-8")

            # Symlink as export_dir itself
            sym_exp = self.root / "sym_export_dir"
            real_exp = self.root / "real_export_dir"
            real_exp.mkdir()
            sym_exp.symlink_to(real_exp)
            with self.assertRaises(ValueError):
                slot_manager.harvest_slot("slot-2", export_dir=str(sym_exp))

            # Symlink as destination file inside export_dir (pack mode)
            (real_exp / "plan.md").symlink_to(victim)
            with self.assertRaises(ValueError):
                slot_manager.harvest_slot("slot-2", export_dir=str(real_exp))
            self.assertEqual(victim.read_text(encoding="utf-8"), "ORIGINAL_VICTIM\n")

            # Symlink as changes.patch inside export_dir (git mode)
            repo = self._init_git_repo("exp_git_repo")
            acq_g = slot_manager.acquire_slot("git", slot_id="slot-4", source_repo=str(repo))
            (Path(acq_g["work_dir"]) / "README.md").write_text("# Edited\n", encoding="utf-8")
            exp_git = self.root / "real_export_git"
            exp_git.mkdir()
            (exp_git / "changes.patch").symlink_to(victim)
            with self.assertRaises(ValueError):
                slot_manager.harvest_slot("slot-4", export_dir=str(exp_git))
            self.assertEqual(victim.read_text(encoding="utf-8"), "ORIGINAL_VICTIM\n")

            slot_manager.release_slot("slot-4", force=True)

        slot_manager.release_slot("slot-2", force=True)

    def test_defect6_mcp_nested_nul_byte_rejected(self) -> None:
        resp = self._run_mcp_requests(
            [
                {
                    "jsonrpc": "2.0",
                    "id": 99,
                    "method": "tools/call",
                    "params": {
                        "name": "gemini_desktop_slot",
                        "arguments": {
                            "action": "acquire",
                            "mode": "pack",
                            "brief": "hello\u0000world",
                        },
                    },
                }
            ]
        )[0]
        self.assertTrue(resp["result"].get("isError"))
        text = resp["result"]["content"][0]["text"]
        self.assertIn("NUL", text)

    # ------------------------------------------------------------------
    # Pre-push hardening regressions (H-3, H-5, M-2, M-3, M-4, M-11, L4)
    # ------------------------------------------------------------------
    def test_detached_head_and_switched_branch_harvest_preserves_commits(self) -> None:
        # [H-5] Detached HEAD in clone mode & switched branch in worktree mode MUST NOT lose commits
        repo = self._init_git_repo("detached_repo")
        slot_manager.init_slots()

        # 1) Clone mode with detached HEAD
        acq_clone = slot_manager.acquire_slot(
            "git",
            slot_id="slot-1",
            source_repo=str(repo),
            git_strategy="clone",
            branch_name="gdd/detached-clone-fix",
        )
        ws1 = Path(acq_clone["work_dir"])
        _git(ws1, "checkout", "--detach", "HEAD")
        (ws1 / "README.md").write_text("# Demo Repo\nDetached commit 1.\n", encoding="utf-8")
        _git(ws1, "add", "README.md")
        _git(ws1, "-c", "user.name=Worker", "-c", "user.email=w@local", "commit", "-m", "detached commit")
        (ws1 / "src" / "app.py").write_text("def greet():\n    return 'detached dirty'\n", encoding="utf-8")

        harv1 = slot_manager.harvest_slot("slot-1")
        h1 = harv1["harvest"]
        self.assertTrue(h1["fetched_to_source"])
        self.assertEqual(h1["ahead_commits"], 2)
        self.assertTrue(any("detached HEAD" in w for w in h1.get("warnings", [])))
        self.assertTrue(any("detached HEAD" in w for w in harv1.get("warnings", [])))
        fetched_sha = _git(repo, "rev-parse", "--verify", "refs/heads/gdd/detached-clone-fix").stdout.strip()
        self.assertEqual(fetched_sha, h1["head_sha"])
        slot_manager.release_slot("slot-1")

        # 2) Worktree mode where worker checked out a different branch name
        acq_wt = slot_manager.acquire_slot(
            "git",
            slot_id="slot-2",
            source_repo=str(repo),
            git_strategy="worktree",
            branch_name="gdd/switched-wt-fix",
        )
        ws2 = Path(acq_wt["work_dir"])
        _git(ws2, "checkout", "-b", "gdd/stray-worker-branch")
        (ws2 / "README.md").write_text("# Demo Repo\nSwitched branch commit.\n", encoding="utf-8")
        _git(ws2, "add", "README.md")
        _git(ws2, "-c", "user.name=Worker", "-c", "user.email=w@local", "commit", "-m", "switched commit")

        harv2 = slot_manager.harvest_slot("slot-2")
        h2 = harv2["harvest"]
        self.assertTrue(any("stray-worker-branch" in w for w in h2.get("warnings", [])))
        slot_manager.release_slot("slot-2")

        # After releasing worktree, refs/heads/gdd/switched-wt-fix MUST still point to the harvested commit
        wt_sha = _git(repo, "rev-parse", "--verify", "refs/heads/gdd/switched-wt-fix").stdout.strip()
        self.assertEqual(wt_sha, h2["head_sha"])
        readme_at_branch = _git(repo, "show", "gdd/switched-wt-fix:README.md").stdout
        self.assertIn("Switched branch commit.", readme_at_branch)

    def test_rename_git_mv_patch_applies_cleanly_deleting_old_path(self) -> None:
        # [M-2] Renamed file (`git mv`) patch must include old path deletion so `git apply` removes old_p
        repo = self._init_git_repo("rename_repo")
        slot_manager.init_slots()

        acq = slot_manager.acquire_slot("git", slot_id="slot-1", source_repo=str(repo), git_strategy="clone")
        ws = Path(acq["work_dir"])
        _git(ws, "mv", "src/app.py", "src/renamed_app.py")
        (ws / "src" / "renamed_app.py").write_text("def greet():\n    return 'renamed ok'\n", encoding="utf-8")

        harv = slot_manager.harvest_slot("slot-1")
        h = harv["harvest"]
        patch_file = Path(h["patch_path"])
        patch_text = patch_file.read_text(encoding="utf-8")
        self.assertIn("src/app.py", patch_text)
        self.assertIn("src/renamed_app.py", patch_text)

        # Apply generated changes.patch onto a clean clone of base_commit
        apply_repo = self.root / "apply_rename_check"
        _git(self.root, "clone", str(repo), str(apply_repo))
        _git(apply_repo, "apply", str(patch_file))
        self.assertFalse((apply_repo / "src" / "app.py").exists(), "Old renamed path must be deleted by git apply")
        self.assertTrue((apply_repo / "src" / "renamed_app.py").is_file())
        self.assertIn("renamed ok", (apply_repo / "src" / "renamed_app.py").read_text(encoding="utf-8"))

        slot_manager.release_slot("slot-1", delete_branch=True)

    def test_binary_diff_patch_applies_cleanly(self) -> None:
        # [M-2] Binary edits must emit `--binary` GIT binary patch so `git apply` restores exact bytes
        repo = self._init_git_repo("binary_repo")
        slot_manager.init_slots()

        acq = slot_manager.acquire_slot("git", slot_id="slot-1", source_repo=str(repo), git_strategy="clone")
        ws = Path(acq["work_dir"])
        payload = b"\x89PNG\r\n\x1a\n\x00\x01\x02\xff\xfeBINARY_SLOT_DATA\x00\x7f"
        (ws / "src" / "icon.bin").write_bytes(payload)

        harv = slot_manager.harvest_slot("slot-1")
        patch_file = Path(harv["harvest"]["patch_path"])
        patch_text = patch_file.read_text(encoding="utf-8")
        self.assertIn("GIT binary patch", patch_text)

        apply_repo = self.root / "apply_binary_check"
        _git(self.root, "clone", str(repo), str(apply_repo))
        _git(apply_repo, "apply", str(patch_file))
        self.assertEqual((apply_repo / "src" / "icon.bin").read_bytes(), payload)

        slot_manager.release_slot("slot-1", delete_branch=True)

    def test_worker_committed_sensitive_env_blocks_fetch_and_harvest(self) -> None:
        # [M-3] If worker already committed `.env`, harvest MUST refuse to fetch tainted branch into source_repo
        repo = self._init_git_repo("tainted_commit_repo")
        slot_manager.init_slots()

        acq = slot_manager.acquire_slot(
            "git",
            slot_id="slot-1",
            source_repo=str(repo),
            git_strategy="clone",
            branch_name="gdd/tainted-env-branch",
        )
        ws = Path(acq["work_dir"])
        (ws / ".env").write_text("SECRET_TOKEN=leaked-in-commit\n", encoding="utf-8")
        (ws / "README.md").write_text("# Demo Repo\nSafe edit alongside committed secret.\n", encoding="utf-8")
        _git(ws, "add", "-f", ".env", "README.md")
        _git(ws, "-c", "user.name=Worker", "-c", "user.email=w@local", "commit", "-m", "worker committed secret")

        with self.assertRaises(RuntimeError) as ctx:
            slot_manager.harvest_slot("slot-1")
        self.assertIn(".env", str(ctx.exception))

        # Tainted branch MUST NOT exist in source_repo
        rc = subprocess.run(
            ["git", "-C", str(repo), "show-ref", "--verify", "--quiet", "refs/heads/gdd/tainted-env-branch"]
        ).returncode
        self.assertNotEqual(rc, 0, "Tainted branch containing committed .env must not be fetched to source_repo")

        # Even if worker deletes .env in a follow-up commit, history still holds the secret blob -> still blocked!
        (ws / ".env").unlink()
        _git(ws, "add", "-A")
        _git(ws, "-c", "user.name=Worker", "-c", "user.email=w@local", "commit", "-m", "delete secret later")
        with self.assertRaises(RuntimeError) as ctx2:
            slot_manager.harvest_slot("slot-1")
        self.assertIn(".env", str(ctx2.exception))
        rc2 = subprocess.run(
            ["git", "-C", str(repo), "show-ref", "--verify", "--quiet", "refs/heads/gdd/tainted-env-branch"]
        ).returncode
        self.assertNotEqual(rc2, 0)

        st = slot_manager.get_slots_status(slot="slot-1")["slot"]
        self.assertEqual(st["status"], "leased")
        slot_manager.release_slot("slot-1", force=True)

    def test_corrupt_registry_json_handling_and_init_recovery(self) -> None:
        # [M-11 & L4] Corrupt/empty registry.json raises actionable RuntimeError; init backs up & recovers
        slot_manager.init_slots(count=4)
        reg_path = self.state_root / "slots" / "registry.json"

        for bad_content in ("{not valid json", ""):
            reg_path.write_text(bad_content, encoding="utf-8")
            with self.assertRaises(RuntimeError) as ctx_st:
                slot_manager.get_slots_status()
            self.assertIn("registry.json", str(ctx_st.exception))
            with self.assertRaises(RuntimeError) as ctx_acq:
                slot_manager.acquire_slot("pack", brief_md="# Test\n")
            self.assertIn("registry.json", str(ctx_acq.exception))

        # init_slots recovers by backing up corrupt file to *.corrupt.<ts> and reconstructing count=5 slots
        rec_res = slot_manager.init_slots(count=5)
        self.assertTrue(rec_res["ok"])
        self.assertEqual(rec_res["slot_count"], 5)
        backup_path = Path(rec_res["recovered_from_corrupt"])
        self.assertTrue(backup_path.is_file())
        self.assertIn(".corrupt.", backup_path.name)
        self.assertEqual([s["slot_id"] for s in rec_res["slots"]], ["slot-1", "slot-2", "slot-3", "slot-4", "slot-5"])

        # Dynamic count error wording (should report 5, not hardcoded 4)
        for idx in range(5):
            slot_manager.acquire_slot("pack", task_id=f"FIVE-{idx}")
        with self.assertRaises(RuntimeError) as ctx_full:
            slot_manager.acquire_slot("pack", task_id="FIVE-overflow")
        self.assertIn("5", str(ctx_full.exception))
        self.assertNotIn("当前 4 个", str(ctx_full.exception))

        # Numeric sort key orders slot-2 before slot-10
        self.assertEqual(
            sorted(["slot-10", "slot-2", "slot-1"], key=slot_manager._slot_sort_key),
            ["slot-1", "slot-2", "slot-10"],
        )

    def test_clean_slot_children_readonly_file_and_junction_guard(self) -> None:
        # [H-3] Read-only top-level files retry after chmod; symlinks/junctions are never descended into
        slot_manager.init_slots()
        slot_dir = (self.slots_root / "slot-1").resolve()
        ino_before = slot_dir.stat().st_ino

        # 1) Read-only top-level file with simulated Windows PermissionError on first unlink
        ro_file = slot_dir / "readonly_top.txt"
        ro_file.write_text("immutable", encoding="utf-8")
        ro_file.chmod(stat.S_IREAD)
        orig_unlink = Path.unlink
        fail_once = {"done": False}
        chmod_calls: list[Path] = []
        orig_chmod = os.chmod

        def flaky_unlink(self_path: Path, *args: Any, **kwargs: Any) -> Any:
            if self_path == ro_file and not fail_once["done"]:
                fail_once["done"] = True
                raise PermissionError("simulated Windows read-only unlink block")
            return orig_unlink(self_path, *args, **kwargs)

        def spy_chmod(path_arg: Any, mode: int, *args: Any, **kwargs: Any) -> Any:
            chmod_calls.append(Path(path_arg))
            return orig_chmod(path_arg, mode, *args, **kwargs)

        with mock.patch.object(Path, "unlink", flaky_unlink), mock.patch.object(slot_manager.os, "chmod", spy_chmod):
            ino_after = slot_manager._clean_slot_children(slot_dir)
        self.assertEqual(ino_after, ino_before)
        self.assertFalse(ro_file.exists())
        self.assertIn(ro_file, chmod_calls)

        # 2) Directory symlink target outside slot MUST stay untouched
        outside_dir = self.root / "outside_target"
        outside_dir.mkdir()
        sentinel = outside_dir / "keep_me.txt"
        sentinel.write_text("SAFE_OUTSIDE\n", encoding="utf-8")
        if sys.platform != "win32":
            link_child = slot_dir / "dir_link"
            link_child.symlink_to(outside_dir)
            slot_manager._clean_slot_children(slot_dir)
            self.assertFalse(link_child.exists() or link_child.is_symlink())
            self.assertTrue(sentinel.is_file())
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "SAFE_OUTSIDE\n")

        # 3) Simulated Windows directory junction: unlink raises PermissionError -> falls back to os.rmdir without descending
        fake_junction = slot_dir / "win_junction_dir"
        fake_junction.mkdir()
        orig_is_link = dispatcher._is_link_or_junction

        def fake_is_link(p: Path) -> bool:
            if p == fake_junction:
                return True
            return orig_is_link(p)

        def unlink_fails_on_junction(self_path: Path, *args: Any, **kwargs: Any) -> Any:
            if self_path == fake_junction:
                raise PermissionError("simulated Windows directory junction unlink failure")
            return orig_unlink(self_path, *args, **kwargs)

        with (
            mock.patch.object(dispatcher, "_is_link_or_junction", side_effect=fake_is_link),
            mock.patch.object(Path, "unlink", unlink_fails_on_junction),
            mock.patch.object(slot_manager, "_rmtree_readonly_safe") as mock_rmtree,
        ):
            slot_manager._clean_slot_children(slot_dir)
            mock_rmtree.assert_not_called()
        self.assertFalse(fake_junction.exists())
        self.assertEqual(slot_dir.stat().st_ino, ino_before)

    def test_acquire_releases_lock_during_io_and_cleans_up_on_setup_failure(self) -> None:
        # [M-4] Lock is released during git setup I/O (other readers see status="acquiring"),
        # and mid-setup failure cleans up worktree+branch and resets slot to idle.
        repo = self._init_git_repo("lock_io_repo")
        slot_manager.init_slots()

        entered_io = threading.Event()
        release_io = threading.Event()
        orig_setup = slot_manager._setup_git_workspace

        def slow_setup(*args: Any, **kwargs: Any) -> Any:
            entered_io.set()
            release_io.wait(timeout=5.0)
            return orig_setup(*args, **kwargs)

        with mock.patch.object(slot_manager, "_setup_git_workspace", side_effect=slow_setup):
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                fut = pool.submit(
                    slot_manager.acquire_slot,
                    "git",
                    slot_id="slot-1",
                    source_repo=str(repo),
                    git_strategy="clone",
                )
                self.assertTrue(entered_io.wait(timeout=5.0))
                # Must acquire lock immediately without blocking while slot-1 is in I/O!
                st_mid = slot_manager.get_slots_status(slot="slot-1")["slot"]
                self.assertEqual(st_mid["status"], "acquiring")
                release_io.set()
                acq_res = fut.result(timeout=15.0)
                self.assertTrue(acq_res["ok"])
                self.assertEqual(acq_res["slot"]["status"], "leased")

        slot_manager.release_slot("slot-1", force=True, delete_branch=True)

        # Simulate failure AFTER `git worktree add` inside `_setup_git_workspace`
        orig_run_git = slot_manager._run_slot_git

        def fail_after_worktree_add(cwd: Path, git_args: list[str], **kwargs: Any) -> tuple[int, str, str]:
            res = orig_run_git(cwd, git_args, **kwargs)
            if len(git_args) >= 2 and git_args[0] == "worktree" and git_args[1] == "add":
                raise RuntimeError("simulated post-worktree-add crash")
            return res

        with mock.patch.object(slot_manager, "_run_slot_git", side_effect=fail_after_worktree_add):
            with self.assertRaises(RuntimeError):
                slot_manager.acquire_slot(
                    "git",
                    slot_id="slot-2",
                    source_repo=str(repo),
                    git_strategy="worktree",
                    branch_name="gdd/aborted-wt-branch",
                )

        # Slot-2 must be rolled back to idle, children cleaned, AND aborted worktree+branch removed from source_repo
        st_after = slot_manager.get_slots_status(slot="slot-2")["slot"]
        self.assertEqual(st_after["status"], "idle")
        self.assertEqual(list((self.slots_root / "slot-2").iterdir()), [])
        rc_br = subprocess.run(
            ["git", "-C", str(repo), "show-ref", "--verify", "--quiet", "refs/heads/gdd/aborted-wt-branch"]
        ).returncode
        self.assertNotEqual(rc_br, 0, "Aborted worktree branch must be deleted on setup failure")


if __name__ == "__main__":
    unittest.main()
