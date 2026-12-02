#!/usr/bin/env python3
"""
Comprehensive unit & integration tests for `scripts/factory_scheduler.py`.

All tests run against isolated temporary `GEMINI_DESKTOP_DISPATCH_HOME` and
`GEMINI_SLOTS_ROOT` directories so real `~/gemini-slots`, plugin state,
`Gemini.app` UI, and `127.0.0.1:18890` mounts are never touched.
"""

from __future__ import annotations

import ctypes
import json
import os
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

if sys.platform != "win32":
    import fcntl
else:
    fcntl = None  # type: ignore[assignment]

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import api_pool  # noqa: E402
import dashboard_renderer  # noqa: E402
import dispatcher  # noqa: E402
import factory_scheduler  # noqa: E402
import slot_manager  # noqa: E402

REAL_DETECT_PY = factory_scheduler._resolve_detect_py({})


def _tmp_base_dir() -> str | None:
    """Keep test temps outside /private/var (macOS) and %LOCALAPPDATA%\\Temp (Windows AppData guard)."""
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
    """Windows-safe rmtree that clears read-only bits inside `.git/objects`."""
    if not path.exists():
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


def _init_sample_git_repo(repo_dir: Path, *, buggy: bool = False) -> Path:
    (repo_dir / "tests").mkdir(parents=True, exist_ok=True)
    body = (
        "def add(a: int, b: int) -> int:\n"
        f"    return {'a - b' if buggy else 'a + b'}\n"
    )
    (repo_dir / "calc.py").write_text(body, encoding="utf-8")
    (repo_dir / "tests" / "test_calc.py").write_text(
        "import unittest\n"
        "from calc import add\n\n"
        "class TestCalc(unittest.TestCase):\n"
        "    def test_add(self):\n"
        "        self.assertEqual(add(2, 3), 5)\n\n"
        "if __name__ == '__main__':\n"
        "    unittest.main()\n",
        encoding="utf-8",
    )
    slot_manager._run_slot_git(repo_dir, ["init", "-b", "main"])
    slot_manager._run_slot_git(repo_dir, ["config", "user.name", "Factory Test"])
    slot_manager._run_slot_git(repo_dir, ["config", "user.email", "factory-test@local"])
    slot_manager._run_slot_git(repo_dir, ["add", "."])
    rc, _, err = slot_manager._run_slot_git(repo_dir, ["commit", "-m", "init"])
    assert rc == 0, f"git commit failed: {err}"
    return repo_dir


def _assert_factory_lock_unlocked(test_case: unittest.TestCase, state_home: Path) -> None:
    """Proves both in-process flag AND OS file lock on `factory.lock` are NOT held."""
    test_case.assertFalse(factory_scheduler.is_factory_lock_held_by_current_thread())
    lock_file = state_home / "factory" / "factory.lock"
    if fcntl is not None and lock_file.exists():
        with lock_file.open("a+", encoding="utf-8") as fh:
            try:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as exc:
                test_case.fail(f"factory.lock MUST NOT be held during external subprocess call: {exc}")
            finally:
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


class _IsolatedFactoryTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp_raw = Path(tempfile.mkdtemp(prefix="gdd_factory_test_", dir=_tmp_base_dir()))
        self.tmp_root = self._tmp_raw.resolve()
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
        slot_manager.init_slots(count=4, slots_root=self.slots_root, state_root=self.state_home)

    def tearDown(self) -> None:
        self.env_patch.stop()
        _rmtree_readonly_safe(self.tmp_root)


class TestConcurrencyStaggerAndLockDiscipline(_IsolatedFactoryTestCase):
    def test_config_validation_and_bounds(self) -> None:
        cfg = factory_scheduler.get_config()["config"]
        self.assertEqual(cfg["concurrency"], 2)
        self.assertEqual(cfg["max_concurrency"], 4)
        self.assertEqual(cfg["stagger_sec"], 12.0)
        self.assertEqual(cfg["desktop_wait_slice_sec"], 45.0)
        self.assertEqual(cfg["max_rework"], 1)

        updated = factory_scheduler.update_config(concurrency=3, stagger_sec=15.0, max_rework=2)["config"]
        self.assertEqual(updated["concurrency"], 3)
        self.assertEqual(updated["stagger_sec"], 15.0)
        self.assertEqual(updated["max_rework"], 2)

        for bad_c in (0, 5, -1, True):
            with self.assertRaises(ValueError):
                factory_scheduler.update_config(concurrency=bad_c)  # type: ignore[arg-type]

    def test_staggered_concurrency_cap_and_lock_released_during_dispatch(self) -> None:
        factory_scheduler.update_config(concurrency=2, stagger_sec=12.0)
        enq = factory_scheduler.enqueue_tasks(
            [
                {"task_id": "t-1", "title": "桌面任务一", "prompt": "Task 1", "engine": "desktop", "slot_mode": "pack"},
                {"task_id": "t-2", "title": "桌面任务二", "prompt": "Task 2", "engine": "desktop", "slot_mode": "pack"},
                {"task_id": "t-3", "title": "桌面任务三", "prompt": "Task 3", "engine": "desktop", "slot_mode": "pack"},
            ]
        )
        self.assertEqual(enq["enqueued_count"], 3)

        launch_calls: list[dict[str, Any]] = []

        def fake_invoke(args: list[str], *, stdin_text: str | None = None, **_kwargs: Any) -> dict[str, Any]:
            _assert_factory_lock_unlocked(self, self.state_home)
            if args[0] == "run":
                idx = len(launch_calls) + 1
                launch_calls.append({"args": args, "stdin": stdin_text})
                return {
                    "ok": True,
                    "job_id": f"job-run-{idx}",
                    "status": "running",
                    "model": "Carbon",
                    "tasks": [
                        {
                            "index": 1,
                            "title": f"Task {idx}",
                            "conv_id": f"sidebar.conversation.c_00{idx}",
                            "model": "Carbon",
                            "status": "running",
                        }
                    ],
                }
            if args[0] == "wait":
                job_id = args[args.index("--job-id") + 1]
                return {
                    "ok": True,
                    "job_id": job_id,
                    "status": "running",
                    "tasks": [{"index": 1, "status": "running"}],
                }
            raise AssertionError(f"Unexpected dispatcher args: {args}")

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            # Tick 1: launches ONLY t-1 because t-2 is blocked by 12s stagger window
            r1 = factory_scheduler.tick(max_wait_sec=5.0, check_api=False)
            self.assertEqual(len(launch_calls), 1)
            self.assertGreater(r1["stagger_wait_sec"], 0.0)
            self.assertEqual(r1["summary"]["running"], 1)
            self.assertEqual(r1["summary"]["queued"], 2)

            # Tick 2 immediately: still within 12s stagger window -> t-2 still queued
            r2 = factory_scheduler.tick(max_wait_sec=5.0, check_api=False)
            self.assertEqual(len(launch_calls), 1)
            self.assertGreater(r2["stagger_wait_sec"], 0.0)
            self.assertEqual(r2["summary"]["running"], 1)

            # Simulate 15 seconds elapsed since last launch
            qpath = self.state_home / "factory" / "queue.json"
            qdata = json.loads(qpath.read_text(encoding="utf-8"))
            qdata["last_desktop_launch_epoch"] -= 15.0
            qpath.write_text(json.dumps(qdata, ensure_ascii=False), encoding="utf-8")

            # Tick 3: launches t-2 (now 2 active == concurrency cap 2), t-3 remains queued
            r3 = factory_scheduler.tick(max_wait_sec=5.0, check_api=False)
            self.assertEqual(len(launch_calls), 2)
            self.assertEqual(r3["summary"]["running"], 2)
            self.assertEqual(r3["summary"]["queued"], 1)

            # Even after another 20 seconds, concurrency cap=2 blocks t-3 until a slot finishes
            qdata = json.loads(qpath.read_text(encoding="utf-8"))
            qdata["last_desktop_launch_epoch"] -= 20.0
            qpath.write_text(json.dumps(qdata, ensure_ascii=False), encoding="utf-8")
            r4 = factory_scheduler.tick(max_wait_sec=5.0, check_api=False)
            self.assertEqual(len(launch_calls), 2)
            self.assertEqual(r4["summary"]["running"], 2)
            self.assertEqual(r4["summary"]["queued"], 1)


class TestCodeTestQcAndAutoRework(_IsolatedFactoryTestCase):
    def test_code_test_pass_direct_archive_and_slot_release(self) -> None:
        repo = _init_sample_git_repo(self.tmp_root / "repo_pass", buggy=False)
        slot1_ino_before = (self.slots_root / "slot-1").stat().st_ino

        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        enq = factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "code-pass-1",
                    "title": "直接通过单测",
                    "prompt": "Add a docstring to calc.py",
                    "engine": "desktop",
                    "slot_mode": "git",
                    "preferred_slot": "slot-1",
                    "source_repo": str(repo),
                    "qc": {"type": "code_test"},
                }
            ]
        )
        tid = enq["task_ids"][0]

        def fake_invoke(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            _assert_factory_lock_unlocked(self, self.state_home)
            if args[0] == "run":
                # Simulate Gemini.app editing workspace/calc.py cleanly
                ws_calc = self.slots_root / "slot-1" / "workspace" / "calc.py"
                ws_calc.write_text(
                    '"""Clean calc."""\ndef add(a: int, b: int) -> int:\n    return a + b\n',
                    encoding="utf-8",
                )
                return {
                    "ok": True,
                    "job_id": "job-pass-1",
                    "status": "running",
                    "model": "Carbon",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_pass1", "status": "running", "model": "Carbon"}],
                }
            return {
                "ok": True,
                "job_id": "job-pass-1",
                "status": "completed",
                "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_pass1", "status": "completed", "markdown": "Done."}],
            }

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # launch
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # complete -> qc -> archive -> release

        st = factory_scheduler.get_factory_status(task_id=tid)["task"]
        self.assertEqual(st["status"], "completed")
        self.assertEqual(st["rework_count"], 0)
        self.assertTrue(st["qc_result"]["passed"])
        archive_dir = Path(st["archive_dir"])
        self.assertTrue((archive_dir / "manifest.json").is_file())
        self.assertTrue((archive_dir / "qc_report.json").is_file())
        self.assertTrue((archive_dir / "changes.patch").is_file())

        slot1 = slot_manager.get_slots_status(slot="slot-1")["slot"]
        self.assertEqual(slot1["status"], "idle")
        self.assertEqual((self.slots_root / "slot-1").stat().st_ino, slot1_ino_before)
        # Harvested branch exists in source repo
        rc_b, _, _ = slot_manager._run_slot_git(repo, ["rev-parse", "--verify", f"refs/heads/{st['branch']}"])
        self.assertEqual(rc_b, 0)

    def test_code_test_fail_triggers_1_round_rework_then_passes(self) -> None:
        repo = _init_sample_git_repo(self.tmp_root / "repo_rework_ok", buggy=True)
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        enq = factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "code-rework-pass",
                    "title": "单测失败返工修复",
                    "prompt": "UNIQUE_INITIAL_BACKGROUND_MARKER_XYZ Fix calc.py",
                    "engine": "desktop",
                    "slot_mode": "git",
                    "preferred_slot": "slot-1",
                    "source_repo": str(repo),
                    "qc": {"type": "code_test"},
                    "max_rework": 1,
                }
            ]
        )
        tid = enq["task_ids"][0]
        run_payloads: list[list[dict[str, Any]]] = []

        def fake_invoke(args: list[str], *, stdin_text: str | None = None, **_kwargs: Any) -> dict[str, Any]:
            _assert_factory_lock_unlocked(self, self.state_home)
            if args[0] == "run":
                payload = json.loads(stdin_text or "[]")
                run_payloads.append(payload)
                call_n = len(run_payloads)
                if call_n == 2:
                    # Round 2 (rework): fix the bug in workspace!
                    ws_calc = self.slots_root / "slot-1" / "workspace" / "calc.py"
                    ws_calc.write_text("def add(a: int, b: int) -> int:\n    return a + b\n", encoding="utf-8")
                return {
                    "ok": True,
                    "job_id": f"job-rw-{call_n}",
                    "status": "running",
                    "model": "Carbon",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_rw1", "status": "running", "model": "Carbon"}],
                }
            job_id = args[args.index("--job-id") + 1]
            return {
                "ok": True,
                "job_id": job_id,
                "status": "completed",
                "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_rw1", "status": "completed", "markdown": "Updated."}],
            }

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # launch round 1
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # round 1 done -> QC fail -> rework round 2 dispatched
            mid = factory_scheduler.get_factory_status(task_id=tid)["task"]
            self.assertEqual(mid["status"], "running")
            self.assertEqual(mid["rework_count"], 1)
            self.assertEqual(mid["job_id"], "job-rw-2")

            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # round 2 done -> QC pass -> archive -> release

        self.assertEqual(len(run_payloads), 2)
        rework_spec = run_payloads[1][0]
        self.assertEqual(rework_spec["conv_id"], "sidebar.conversation.c_rw1")
        # Surgical error-only prompt: includes failure info and NEVER re-sends original background!
        self.assertNotIn("UNIQUE_INITIAL_BACKGROUND_MARKER_XYZ", rework_spec["prompt"])
        self.assertIn("自动返工", rework_spec["prompt"])

        final = factory_scheduler.get_factory_status(task_id=tid)["task"]
        self.assertEqual(final["status"], "completed")
        self.assertEqual(final["rework_count"], 1)
        self.assertTrue(final["qc_result"]["passed"])
        qc_rep = json.loads((Path(final["archive_dir"]) / "qc_report.json").read_text(encoding="utf-8"))
        self.assertEqual(len(qc_rep["history"]), 2)
        self.assertFalse(qc_rep["history"][0]["passed"])
        self.assertTrue(qc_rep["history"][1]["passed"])
        self.assertEqual(slot_manager.get_slots_status(slot="slot-1")["slot"]["status"], "idle")

    def test_code_test_still_failing_after_rework_becomes_completed_qc_warn(self) -> None:
        repo = _init_sample_git_repo(self.tmp_root / "repo_rework_warn", buggy=True)
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        enq = factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "code-rework-warn",
                    "title": "二轮仍失败归档提醒",
                    "prompt": "Try fixing calc.py",
                    "engine": "desktop",
                    "slot_mode": "git",
                    "preferred_slot": "slot-2",
                    "source_repo": str(repo),
                    "qc": {"type": "code_test"},
                    "max_rework": 1,
                }
            ]
        )
        tid = enq["task_ids"][0]
        run_count = 0

        def fake_invoke(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            nonlocal run_count
            if args[0] == "run":
                run_count += 1
                # Leave bug unfixed on both rounds
                return {
                    "ok": True,
                    "job_id": f"job-warn-{run_count}",
                    "status": "running",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_warn", "status": "running"}],
                }
            return {
                "ok": True,
                "job_id": args[args.index("--job-id") + 1],
                "status": "completed",
                "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_warn", "status": "completed", "markdown": "Still broken."}],
            }

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # launch 1
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # fail QC -> dispatch rework 1
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)  # fail QC round 2 -> completed_qc_warn + release

        # Never loops beyond 1 rework round (total 2 runs)
        self.assertEqual(run_count, 2)
        final = factory_scheduler.get_factory_status(task_id=tid)["task"]
        self.assertEqual(final["status"], "completed_qc_warn")
        self.assertEqual(final["rework_count"], 1)
        self.assertFalse(final["qc_result"]["passed"])
        self.assertTrue((Path(final["archive_dir"]) / "manifest.json").is_file())
        self.assertEqual(slot_manager.get_slots_status(slot="slot-2")["slot"]["status"], "idle")


class TestHtmlCheckQc(_IsolatedFactoryTestCase):
    def test_html_check_pass_and_fail_cases(self) -> None:
        out_ok = self.tmp_root / "html_ok"
        out_ok.mkdir(parents=True)
        (out_ok / "style.css").write_text("body { color: #111; }\n", encoding="utf-8")
        (out_ok / "index.html").write_text(
            "<!DOCTYPE html>\n"
            "<html lang='zh-CN'>\n"
            "<head><meta charset='utf-8'><link rel='stylesheet' href='./style.css'><style>h1{margin:0;}</style></head>\n"
            "<body><h1>报告就绪</h1><script>const ok = 1 + 2; console.log(ok);</script></body>\n"
            "</html>\n",
            encoding="utf-8",
        )
        res_ok = factory_scheduler.run_local_qc({"qc": {"type": "html_check"}}, work_dir=out_ok)
        self.assertTrue(res_ok["passed"], msg=res_ok)
        self.assertTrue(res_ok["node_checked"])
        self.assertEqual(res_ok["issues"], [])

        # Broken HTML: missing doctype, TODO + {{var}}, missing local img, broken inline JS syntax
        out_bad = self.tmp_root / "html_bad"
        out_bad.mkdir(parents=True)
        (out_bad / "broken.html").write_text(
            "<html><head><style>body{color:red;</head>\n"
            "<body><p>TODO: fill {{metric}}</p><img src='assets/missing.png'>"
            "<script>function oops( { return 1;</script></body></html>",
            encoding="utf-8",
        )
        res_bad = factory_scheduler.run_local_qc({"qc": {"type": "html_check"}}, work_dir=out_bad)
        self.assertFalse(res_bad["passed"])
        rules = {iss["rule"] for iss in res_bad["issues"]}
        self.assertIn("missing_doctype", rules)
        self.assertIn("unbalanced_style_tags", rules)
        self.assertIn("dangling_placeholder", rules)
        self.assertIn("missing_local_ref", rules)
        if shutil.which("node"):
            self.assertIn("inline_script_syntax", rules)


class TestAiToneQcRealDetectPy(_IsolatedFactoryTestCase):
    @unittest.skipUnless(REAL_DETECT_PY.is_file(), "Real lieflat-less-ai-tone detect.py not found")
    def test_ai_tone_short_text_skips_gracefully(self) -> None:
        short_md = self.tmp_root / "short.md"
        short_md.write_text("# 短文\n\n这是一段只有二十个汉字的简短说明，不足五百字。\n", encoding="utf-8")
        res = factory_scheduler.run_local_qc(
            {"qc": {"type": "ai_tone", "target_file": str(short_md)}},
            work_dir=self.tmp_root,
        )
        self.assertTrue(res["passed"])
        self.assertTrue(res["skipped"])
        self.assertEqual(res["reason"], "text_too_short_<500_hanzi")

    @unittest.skipUnless(REAL_DETECT_PY.is_file(), "Real lieflat-less-ai-tone detect.py not found")
    def test_ai_tone_ignores_c_x_h_f_levels_and_passes_clean_long_text(self) -> None:
        # >= 600 Hanzi with heavy X-level (vetoed), H-level, C-level, and F-level markers,
        # but ZERO A-level or B-level hits -> MUST PASS!
        para_x = (
            "## 一、运营复盘数据说明\n\n"
            "今年第三季度我们在城东片区投放了十二辆纯电代步车，后台订单日志记录了每日早晚高峰的真实取还车轨迹。"
            "这意味着调度员不再需要反复核对纸质台账，这说明新排班表确实落到了实处。"
            "团队在七月和八月实现了显著提升——日均单车周转率从一点八次涨到三点四次；"
            "充电补能也带来了大幅改善，海量历史工单里的积压问题逐条消化完毕，众多一线运维人员反馈交接顺畅。"
            "老周在站里就像一位导师，带着新人检查轮胎气压与雨刮器状态。"
            "每周五下午三点我们都会把电池健康度曲线导出来核对一遍，重点盯住续航衰减偏快的那几台旧车，"
            "确认维修厂备件到位后直接安排夜班换件，第二天清晨六点前重新上线接客。\n\n"
        )
        long_clean = para_x * 4
        clean_md = self.tmp_root / "clean_with_xchf.md"
        clean_md.write_text(long_clean, encoding="utf-8")

        res = factory_scheduler.run_local_qc(
            {"qc": {"type": "ai_tone", "target_file": str(clean_md), "max_a_hits": 3, "max_b_hits": 5}},
            work_dir=self.tmp_root,
        )
        self.assertTrue(res["passed"], msg=res)
        self.assertFalse(res["skipped"])
        self.assertEqual(res["a_hits_total"], 0)
        self.assertEqual(res["b_hits_total"], 0)

    @unittest.skipUnless(REAL_DETECT_PY.is_file(), "Real lieflat-less-ai-tone detect.py not found")
    def test_ai_tone_high_a_b_hits_fail_and_api_rework_fixes(self) -> None:
        # >= 600 Hanzi loaded with A-level + B-level hits
        ai_heavy_para = (
            "先说结论，这套流程不是简单的工具升级，而是底层认知的彻底跃迁。"
            "一句话总结：对于传统运营团队来说，当业务规模扩大时，旧做法必然失效。"
            "然而，我们还需要兼顾安全、稳定、可靠、敏捷四个维度。"
            "说白了，这是一个融合了自动化调度与全链路闭环管理的复杂系统，能够覆盖前端、中台、后台、运维、客服五个环节。"
            "核心是：在日常执行方面，我们需要建立统一口径与清晰边界。\n\n"
        )
        ai_heavy_text = ai_heavy_para * 6

        clean_para = (
            "第三季度我们在城东站点做了三轮排班调整。早班七点交车前先查胎压和电量，"
            "午间低谷把电量低于三成的车辆集中拉回快充桩补电，晚班九点收车后核对车门落锁状态。"
            "调整落地六周后，高峰期缺车投诉从每周十九起降到四起，单车日均有效营收多了二十六元。"
            "站长每天只需花十分钟看一眼异常工单清单，就能直接安排维修师傅上门处理。\n\n"
        )
        clean_text = clean_para * 6

        out_md = self.tmp_root / "article.md"
        api_calls: list[dict[str, Any]] = []

        def fake_api_run(prompt: str, **kwargs: Any) -> dict[str, Any]:
            _assert_factory_lock_unlocked(self, self.state_home)
            api_calls.append({"prompt": prompt, **kwargs})
            n = len(api_calls)
            text = ai_heavy_text if n == 1 else clean_text
            if kwargs.get("output_file"):
                Path(kwargs["output_file"]).write_text(text, encoding="utf-8")
            return {
                "ok": True,
                "engine": "api",
                "model": kwargs.get("model") or "gemini-4-hydrogen",
                "interaction_id": f"v1_inter_{n}",
                "text": text,
                "saved_to": kwargs.get("output_file"),
                "usage": {"input_tokens": 100, "output_tokens": 200, "thought_tokens": 0, "total_tokens": 300},
            }

        auth_ok = {"ok": True, "installed": True, "authenticated": True, "auth_required": False, "auth_source": "api-key:env"}

        enq = factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "ai-tone-api-1",
                    "title": "长文去 AI 味自动返工",
                    "prompt": "Write a 600-char operations review.",
                    "engine": "api",
                    "output_file": str(out_md),
                    "qc": {"type": "ai_tone", "max_a_hits": 3, "max_b_hits": 5},
                    "max_rework": 1,
                }
            ]
        )
        tid = enq["task_ids"][0]

        with mock.patch.object(api_pool, "run_api_task", side_effect=fake_api_run):
            factory_scheduler.tick(max_wait_sec=5.0, api_status_override=auth_ok)

        self.assertEqual(len(api_calls), 2)
        self.assertEqual(api_calls[1]["previous_interaction_id"], "v1_inter_1")
        self.assertIn("去 AI 味质检超阈值", api_calls[1]["prompt"])

        final = factory_scheduler.get_factory_status(task_id=tid)["task"]
        self.assertEqual(final["status"], "completed")
        self.assertEqual(final["rework_count"], 1)
        self.assertTrue(final["qc_result"]["passed"])
        self.assertEqual(final["slot_id"], None)  # API task never occupied a desktop slot!
        qc_rep = json.loads((Path(final["archive_dir"]) / "qc_report.json").read_text(encoding="utf-8"))
        self.assertFalse(qc_rep["history"][0]["passed"])
        self.assertGreater(qc_rep["history"][0]["a_hits_total"], 3)
        self.assertTrue(qc_rep["history"][1]["passed"])

    @unittest.skipUnless(REAL_DETECT_PY.is_file(), "Real lieflat-less-ai-tone detect.py not found")
    def test_ai_tone_b_level_only_exceeds_threshold(self) -> None:
        # >= 600 Hanzi with ZERO A-level hits, but >5 B-level (`顿号并列≥3`) hits -> MUST FAIL!
        b_heavy_para = (
            "本周巡检覆盖了城东、城西、城南、城北四个片区的全部网点，"
            "我们逐项核查了胎压、刹车、灯光、雨刮四组安全件，"
            "并同步更新了电池、电机、电控、充电口四类档案记录。"
            "站长每天早上七点准时在群里同步车辆状态与维修排期，确保早高峰用车供应稳定，不让通勤用户扑空。\n\n"
        )
        b_md = self.tmp_root / "b_heavy.md"
        b_md.write_text(b_heavy_para * 6, encoding="utf-8")
        res = factory_scheduler.run_local_qc(
            {"qc": {"type": "ai_tone", "target_file": str(b_md), "max_a_hits": 3, "max_b_hits": 5}},
            work_dir=self.tmp_root,
        )
        self.assertFalse(res["passed"], msg=res)
        self.assertEqual(res["a_hits_total"], 0)
        self.assertGreater(res["b_hits_total"], 5)
        self.assertIn("B类=", res["summary"])


class TestApprovalDashboardAndDualEngine(_IsolatedFactoryTestCase):
    def test_needs_approval_surfaces_to_dashboard_then_resumes_and_archives(self) -> None:
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        enq = factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "approval-flow-1",
                    "title": "需人工审批的桌面任务",
                    "prompt": "Generate summary inside pack/outputs/",
                    "engine": "desktop",
                    "slot_mode": "pack",
                    "preferred_slot": "slot-3",
                    "qc": {"type": "none"},
                }
            ]
        )
        tid = enq["task_ids"][0]
        wait_step = 0

        def fake_invoke(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            nonlocal wait_step
            _assert_factory_lock_unlocked(self, self.state_home)
            if args[0] == "run":
                return {
                    "ok": True,
                    "job_id": "job-appr-1",
                    "status": "running",
                    "model": "Carbon",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_appr", "status": "running", "model": "Carbon"}],
                }
            wait_step += 1
            if wait_step == 1:
                return {
                    "ok": True,
                    "job_id": "job-appr-1",
                    "status": "needs_approval",
                    "tasks": [
                        {
                            "index": 1,
                            "conv_id": "sidebar.conversation.c_appr",
                            "status": "needs_approval",
                            "approval_prompt": "是否允许在 slot-3 执行 shell 命令？",
                            "approval_buttons": ["允许一次", "始终允许", "拒绝"],
                        }
                    ],
                }
            if wait_step == 2:
                return {
                    "ok": True,
                    "job_id": "job-appr-1",
                    "status": "running",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_appr", "status": "running"}],
                }
            # Step 3: write deliverable and complete
            out_dir = self.slots_root / "slot-3" / "pack" / "outputs"
            out_dir.mkdir(parents=True, exist_ok=True)
            (out_dir / "deliverable.md").write_text("# Final Deliverable\n\nAll good.\n", encoding="utf-8")
            return {
                "ok": True,
                "job_id": "job-appr-1",
                "status": "completed",
                "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_appr", "status": "completed", "markdown": "Done."}],
            }

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            # Tick 1: launch
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)
            # Tick 2: hits needs_approval -> immediately refreshes dashboard state.json!
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)

            state_path = self.state_home / "dashboard" / "state.json"
            self.assertTrue(state_path.is_file())
            dash_state = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(len(dash_state["approvals"]), 1)
            appr = dash_state["approvals"][0]
            self.assertEqual(appr["slot_id"], "slot-3")
            self.assertEqual(appr["job_id"], "job-appr-1")
            self.assertEqual(appr["approval_prompt"], "是否允许在 slot-3 执行 shell 命令？")
            self.assertEqual(appr["approval_buttons"], ["允许一次", "始终允许", "拒绝"])

            # Tick 3: user clicked Approve -> resumes to running -> banner clears!
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)
            dash_state2 = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(dash_state2["approvals"], [])
            self.assertEqual(factory_scheduler.get_factory_status(task_id=tid)["task"]["status"], "running")

            # Tick 4: completes -> archives deliverable -> releases slot-3 to idle!
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)

        final = factory_scheduler.get_factory_status(task_id=tid)["task"]
        self.assertEqual(final["status"], "completed")
        self.assertTrue((Path(final["archive_dir"]) / "deliverable.md").is_file())
        self.assertEqual(slot_manager.get_slots_status(slot="slot-3")["slot"]["status"], "idle")

    def test_dual_engine_routing_spills_auto_to_api_without_slot_contention(self) -> None:
        auth_ok = {"ok": True, "installed": True, "authenticated": True, "auth_required": False, "auth_source": "api-key:keyring"}
        enq = factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "auto-api-batch",
                    "title": "纯文本批量摘要",
                    "prompt": "Summarize these 3 bullets.",
                    "engine": "auto",
                    "kind": "api_batch",
                    "qc": {"type": "none"},
                }
            ]
        )
        tid = enq["task_ids"][0]

        def fake_api_run(prompt: str, **kwargs: Any) -> dict[str, Any]:
            _assert_factory_lock_unlocked(self, self.state_home)
            return {
                "ok": True,
                "engine": "api",
                "model": "gemini-4-hydrogen",
                "interaction_id": "v1_batch_42",
                "text": "# Summary\n- A\n- B\n",
                "saved_to": None,
                "usage": {"input_tokens": 20, "output_tokens": 15, "thought_tokens": 0, "total_tokens": 35},
            }

        with (
            mock.patch.object(api_pool, "run_api_task", side_effect=fake_api_run),
            mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=AssertionError("Must not touch desktop")),
        ):
            res = factory_scheduler.tick(max_wait_sec=5.0, api_status_override=auth_ok)

        self.assertTrue(res["ok"])
        st = factory_scheduler.get_factory_status(task_id=tid)["task"]
        self.assertEqual(st["status"], "completed")
        self.assertEqual(st["engine"], "api")
        self.assertIsNone(st["slot_id"])
        self.assertEqual(st["interaction_id"], "v1_batch_42")
        self.assertTrue((Path(st["archive_dir"]) / "response.md").is_file())
        # All 4 desktop slots remain completely untouched / idle
        self.assertEqual(slot_manager.get_slots_status()["summary"]["idle"], 4)


class TestCancelDaemonRpcAndSmokeM2(_IsolatedFactoryTestCase):
    def test_cancel_queued_and_active_tasks(self) -> None:
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        factory_scheduler.enqueue_tasks(
            [
                {"task_id": "cancel-q", "title": "排队取消", "prompt": "queued", "engine": "desktop", "slot_mode": "pack"},
                {"task_id": "cancel-run", "title": "运行取消", "prompt": "running", "engine": "desktop", "slot_mode": "pack", "preferred_slot": "slot-4"},
            ]
        )
        c1 = factory_scheduler.cancel_task("cancel-q")
        self.assertTrue(c1["ok"])
        self.assertEqual(c1["task"]["status"], "cancelled")

        def fake_invoke(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            return {
                "ok": True,
                "job_id": "job-crun",
                "status": "running",
                "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_crun", "status": "running"}],
            }

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)

        self.assertEqual(slot_manager.get_slots_status(slot="slot-4")["slot"]["status"], "leased")
        # First test cancel without force_release_slot on a separate task -> preserves slot lease
        factory_scheduler.enqueue_tasks(
            [
                {"task_id": "cancel-keep", "title": "取消保留槽位", "prompt": "keep", "engine": "desktop", "slot_mode": "pack", "preferred_slot": "slot-3"},
            ]
        )
        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            factory_scheduler.tick(max_wait_sec=5.0, check_api=False)
        c_keep = factory_scheduler.cancel_task("cancel-keep", force_release_slot=False)
        self.assertTrue(c_keep["ok"])
        self.assertTrue(c_keep["slot_still_leased"])
        self.assertFalse(c_keep["slot_released"])
        self.assertEqual(slot_manager.get_slots_status(slot="slot-3")["slot"]["status"], "leased")

        # Cancel with force_release_slot=True releases slot-4 immediately
        c2 = factory_scheduler.cancel_task("cancel-run", force_release_slot=True)
        self.assertTrue(c2["ok"])
        self.assertEqual(c2["task"]["status"], "cancelled")
        self.assertTrue(c2["slot_released"])
        self.assertEqual(slot_manager.get_slots_status(slot="slot-4")["slot"]["status"], "idle")

    def test_daemon_sigterm_graceful_shutdown_and_prevent_sleep(self) -> None:
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)
        pid_file = self.state_home / "factory" / "worker.pid"
        popen_kwargs: dict[str, Any] = {
            "env": env,
            "stdout": subprocess.PIPE,
            "stderr": subprocess.PIPE,
            "text": True,
            "encoding": "utf-8",
            "errors": "replace",
        }
        if sys.platform == "win32":
            popen_kwargs["creationflags"] = getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        proc = subprocess.Popen(
            [
                sys.executable,
                str(SCRIPTS_DIR / "factory_scheduler.py"),
                "daemon",
                "--poll-interval",
                "10.0",
                "--prevent-sleep",
                "--skip-api-check",
            ],
            **popen_kwargs,
        )
        try:
            deadline = time.monotonic() + 8.0
            while not pid_file.is_file() and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertTrue(pid_file.is_file(), "daemon did not write worker.pid in time")
            pid_meta = json.loads(pid_file.read_text(encoding="utf-8"))
            self.assertEqual(pid_meta["pid"], proc.pid)
            if sys.platform == "darwin" and shutil.which("caffeinate"):
                self.assertTrue(pid_meta["prevent_sleep"])
                self.assertIsInstance(pid_meta["caffeinate_pid"], int)

            if sys.platform == "win32":
                proc.send_signal(signal.CTRL_BREAK_EVENT)
            else:
                proc.terminate()
            stdout, stderr = proc.communicate(timeout=10.0)
            self.assertEqual(proc.returncode, 0, msg=f"stderr={stderr}\nstdout={stdout}")
            out = json.loads(stdout)
            self.assertTrue(out["ok"])
            self.assertEqual(out["exit_reason"], "signal")
            self.assertFalse(pid_file.exists())
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5.0)

    def test_daemon_idle_exit_and_pid_cleanup(self) -> None:
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)
        cp = subprocess.run(
            [
                sys.executable,
                str(SCRIPTS_DIR / "factory_scheduler.py"),
                "daemon",
                "--poll-interval",
                "0.05",
                "--idle-exit-sec",
                "0.12",
                "--skip-api-check",
            ],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=15.0,
            check=False,
        )
        self.assertEqual(cp.returncode, 0, msg=f"stderr={cp.stderr}\nstdout={cp.stdout}")
        out = json.loads(cp.stdout)
        self.assertTrue(out["ok"])
        self.assertEqual(out["exit_reason"], "idle_exit")
        self.assertGreaterEqual(out["ticks"], 1)
        self.assertFalse((self.state_home / "factory" / "worker.pid").exists())

    def test_json_stdin_rpc_mode_for_mcp_wiring(self) -> None:
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)

        def call_rpc(payload: dict[str, Any]) -> dict[str, Any]:
            cp = subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "factory_scheduler.py"), "--json-stdin"],
                input=json.dumps(payload, ensure_ascii=False),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=15.0,
                check=False,
            )
            self.assertEqual(cp.returncode, 0, msg=f"payload={payload}\nstderr={cp.stderr}\nstdout={cp.stdout}")
            return json.loads(cp.stdout)

        r_cfg = call_rpc({"action": "config", "concurrency": 3, "stagger_sec": 10.0})
        self.assertEqual(r_cfg["config"]["concurrency"], 3)

        r_enq = call_rpc(
            {
                "action": "enqueue",
                "tasks": [{"task_id": "rpc-1", "title": "RPC任务", "prompt": "Hello RPC"}],
            }
        )
        self.assertEqual(r_enq["task_ids"], ["rpc-1"])

        r_st = call_rpc({"action": "status", "task_id": "rpc-1"})
        self.assertEqual(r_st["task"]["status"], "queued")

        r_can = call_rpc({"action": "cancel", "task_id": "rpc-1"})
        self.assertEqual(r_can["task"]["status"], "cancelled")

        r_dash = call_rpc({"action": "dashboard", "check_api": False})
        self.assertTrue(r_dash["ok"])
        self.assertTrue(Path(r_dash["state_path"]).is_file())

    def test_smoke_m2_dry_run_cli_and_inode_preserved(self) -> None:
        slot1_ino_before = (self.slots_root / "slot-1").stat().st_ino
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)

        cp = subprocess.run(
            [
                sys.executable,
                str(SCRIPTS_DIR / "factory_scheduler.py"),
                "smoke-m2",
                "--slot",
                "slot-1",
                "--dry-run",
            ],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30.0,
            check=False,
        )
        self.assertEqual(cp.returncode, 0, msg=f"stderr={cp.stderr}\nstdout={cp.stdout}")
        res = json.loads(cp.stdout)
        self.assertTrue(res["ok"])
        self.assertTrue(res["dry_run"])
        self.assertTrue(res["disposable_repo"])
        self.assertFalse(Path(res["repo_path"]).exists(), "dry-run must clean up disposable repo")
        self.assertEqual(res["slot_id"], "slot-1")
        self.assertTrue(res["released"])
        self.assertTrue(res["inode_preserved"])
        # Initial disposable smoke repo intentionally fails test_add until Gemini.app fixes it
        self.assertFalse(res["initial_qc_check"]["passed"])
        self.assertIn("--mode", res["planned_dispatcher_argv"])
        self.assertIn("task", res["planned_dispatcher_argv"])
        self.assertIn("carbon", res["planned_dispatcher_argv"])
        self.assertIn(str((self.slots_root / "slot-1").resolve()), res["planned_dispatcher_argv"])

        slot1_after = slot_manager.get_slots_status(slot="slot-1")["slot"]
        self.assertEqual(slot1_after["status"], "idle")
        self.assertEqual((self.slots_root / "slot-1").stat().st_ino, slot1_ino_before)
        self.assertEqual(res["git_strategy"], "clone")


class TestSecurityAndHardeningRegressions(_IsolatedFactoryTestCase):
    def test_defect1_task_id_traversal_blocked_in_logs_archives_and_tampered_queue(self) -> None:
        bad_ids = ("..", ".", "../escaped", "foo/bar", "a..b", "x\\y", "")
        for bad_id in bad_ids:
            with self.assertRaises(ValueError, msg=f"enqueue should reject {bad_id!r}"):
                factory_scheduler.enqueue_tasks([{"task_id": bad_id or "..", "prompt": "hi"}])
            with self.assertRaises(ValueError, msg=f"_append_task_log should reject {bad_id!r}"):
                factory_scheduler._append_task_log(self.state_home, bad_id, "evt")
            with self.assertRaises(ValueError, msg=f"_safe_archive_dir should reject {bad_id!r}"):
                factory_scheduler._safe_archive_dir(self.state_home, bad_id)
            with self.assertRaises(ValueError, msg=f"_archive_and_finalize_task should reject {bad_id!r}"):
                factory_scheduler._archive_and_finalize_task(
                    {"task_id": bad_id, "title": "evil"},
                    final_status="completed",
                    qc_result=None,
                    state_root=self.state_home,
                    slots_root=self.slots_root,
                )

        # Ensure NO files escaped into archives/ or logs/
        self.assertFalse((self.state_home / "factory" / "archives" / "manifest.json").exists())
        self.assertFalse((self.state_home / "factory" / "logs" / "...jsonl").exists())

        # Simulate tampered queue.json on disk with `task_id=".."` & `task_id="."` -> tick quarantines safely
        fdir = self.state_home / "factory"
        fdir.mkdir(parents=True, exist_ok=True)
        (fdir / "queue.json").write_text(
            json.dumps(
                {
                    "schema": "gdd-factory-queue/v1",
                    "updated_at": factory_scheduler._now_iso(),
                    "last_desktop_launch_epoch": 0.0,
                    "tasks": [
                        {"task_id": "..", "title": "tampered1", "status": "archiving", "engine": "api"},
                        {"task_id": ".", "title": "tampered2", "status": "qc_running", "engine": "api"},
                    ],
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
        res = factory_scheduler.tick(max_wait_sec=2.0, check_api=False)
        self.assertTrue(res["ok"])
        self.assertEqual(res["summary"]["failed"], 2)
        self.assertFalse((fdir / "archives" / "manifest.json").exists())
        self.assertFalse((fdir / "logs" / "...jsonl").exists())

    def test_defect2_slot_leak_prevented_on_dispatcher_oserror_rework_exception_and_cancel_race(self) -> None:
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)

        # 2a. `_invoke_dispatcher` catches subprocess OSError directly
        with mock.patch.object(subprocess, "run", side_effect=OSError("mock spawn ENOENT")):
            dres = factory_scheduler._invoke_dispatcher(["status"], state_root=self.state_home)
        self.assertFalse(dres["ok"])
        self.assertEqual(dres["error_code"], "dispatcher_os_error")

        # 2b. `_invoke_dispatcher` raising OSError after `acquire_slot` releases slot & finalizes failed
        factory_scheduler.enqueue_tasks(
            [{"task_id": "leak-oserr", "title": "启动异常", "prompt": "boom", "engine": "desktop", "slot_mode": "pack", "preferred_slot": "slot-1"}]
        )
        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=OSError("spawn failed")):
            r = factory_scheduler.tick(max_wait_sec=2.0, check_api=False)
        self.assertTrue(r["ok"])
        st = factory_scheduler.get_factory_status(task_id="leak-oserr")["task"]
        self.assertEqual(st["status"], "failed")
        self.assertEqual(st["error_code"], "desktop_launch_exception")
        self.assertEqual(slot_manager.get_slots_status()["summary"]["idle"], 4)

        # 2c. Exception inside desktop `trigger_auto_rework` falls through to archive + slot release (no stranded reworking)
        repo = _init_sample_git_repo(self.tmp_root / "repo_rework_exc", buggy=True)
        factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "rework-exc-1",
                    "title": "返工抛异常不泄漏槽位",
                    "prompt": "fix",
                    "engine": "desktop",
                    "slot_mode": "git",
                    "preferred_slot": "slot-2",
                    "source_repo": str(repo),
                    "qc": {"type": "code_test"},
                    "max_rework": 1,
                }
            ]
        )
        run_calls = 0

        def fake_rework_boom(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            nonlocal run_calls
            if args[0] == "run":
                run_calls += 1
                if run_calls == 2:
                    raise OSError("rework spawn boom")
                return {
                    "ok": True,
                    "job_id": "job-rw-exc",
                    "status": "running",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_exc", "status": "running"}],
                }
            return {
                "ok": True,
                "job_id": "job-rw-exc",
                "status": "completed",
                "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_exc", "status": "completed", "markdown": "done"}],
            }

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_rework_boom):
            factory_scheduler.tick(max_wait_sec=2.0, check_api=False)  # launch
            factory_scheduler.tick(max_wait_sec=2.0, check_api=False)  # complete -> QC fail -> rework raises -> archive + release

        st_rw = factory_scheduler.get_factory_status(task_id="rework-exc-1")["task"]
        self.assertEqual(st_rw["status"], "completed_qc_warn")
        self.assertTrue((Path(st_rw["archive_dir"]) / "manifest.json").is_file())
        self.assertEqual(slot_manager.get_slots_status()["summary"]["idle"], 4)

        # 2d. Concurrent cancel DURING `_invoke_dispatcher` honors `applied=False` and releases leased slot
        factory_scheduler.enqueue_tasks(
            [{"task_id": "cancel-race-1", "title": "并发取消不漏槽位", "prompt": "race", "engine": "desktop", "slot_mode": "pack", "preferred_slot": "slot-3"}]
        )

        def fake_launch_with_concurrent_cancel(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            # User cancels while `dispatcher.py run` is in flight (without force_release_slot)
            factory_scheduler.cancel_task("cancel-race-1", force_release_slot=False, refresh_dashboard=False)
            return {
                "ok": True,
                "job_id": "job-race-1",
                "status": "running",
                "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_race", "status": "running"}],
            }

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_launch_with_concurrent_cancel):
            factory_scheduler.tick(max_wait_sec=2.0, check_api=False)

        st_race = factory_scheduler.get_factory_status(task_id="cancel-race-1")["task"]
        self.assertEqual(st_race["status"], "cancelled")
        self.assertEqual(slot_manager.get_slots_status(slot="slot-3")["slot"]["status"], "idle")

    def test_defect3_html_check_and_ai_tone_path_confinement_and_url_unquote(self) -> None:
        outside_dir = self.tmp_root / "outside"
        outside_dir.mkdir(parents=True)
        outside_html = outside_dir / "outside.html"
        outside_html.write_text("<!DOCTYPE html><html><body>OUTSIDE_SECRET_HTML</body></html>", encoding="utf-8")
        outside_env = outside_dir / ".env"
        outside_env.write_text("SECRET_KEY=DO_NOT_LEAK_ENV_999\n", encoding="utf-8")

        work_dir = self.tmp_root / "confined_work"
        outputs_dir = work_dir / "outputs"
        outputs_dir.mkdir(parents=True)

        # 3a. Symlink inside outputs/ pointing outside work_dir -> blocked as unsafe_html_path
        link_created = False
        try:
            (outputs_dir / "link.html").symlink_to(outside_html)
            link_created = True
        except OSError:
            if sys.platform != "win32":
                raise
        if link_created:
            res_sym = factory_scheduler.run_local_qc({"qc": {"type": "html_check"}}, work_dir=work_dir)
            self.assertFalse(res_sym["passed"])
            self.assertEqual(res_sym["reason"], "unsafe_html_path")
            self.assertNotIn("OUTSIDE_SECRET_HTML", json.dumps(res_sym, ensure_ascii=False))
            (outputs_dir / "link.html").unlink()

        # 3b. `qc.target_file="../../outside/.env"` blocked WITHOUT reading `.env` in BOTH html_check & ai_tone
        for qtype in ("html_check", "ai_tone"):
            res_env = factory_scheduler.run_local_qc(
                {"qc": {"type": qtype, "target_file": "../../outside/.env"}},
                work_dir=work_dir,
            )
            self.assertFalse(res_env["passed"], msg=f"qtype={qtype}")
            self.assertEqual(res_env["reason"], "unsafe_target_path", msg=f"qtype={qtype} res={res_env}")
            self.assertNotIn("DO_NOT_LEAK_ENV_999", json.dumps(res_env, ensure_ascii=False))

        # 3c. Percent-encoded traversal `%2e%2e/%2e%2e/etc/passwd` caught as unsafe_local_ref, while `%20` space passes
        (outputs_dir / "my style.css").write_text("body { margin: 0; }\n", encoding="utf-8")
        (outputs_dir / "pct_ok.html").write_text(
            '<!DOCTYPE html><html><head><link rel="stylesheet" href="my%20style.css"></head><body>ok</body></html>',
            encoding="utf-8",
        )
        res_space = factory_scheduler.run_local_qc(
            {"qc": {"type": "html_check", "target_file": "pct_ok.html"}},
            work_dir=work_dir,
        )
        self.assertTrue(res_space["passed"], msg=res_space)

        (outputs_dir / "pct_evil.html").write_text(
            '<!DOCTYPE html><html><body><img src="%2e%2e/%2e%2e/etc/passwd"></body></html>',
            encoding="utf-8",
        )
        res_pct = factory_scheduler.run_local_qc(
            {"qc": {"type": "html_check", "target_file": "pct_evil.html"}},
            work_dir=work_dir,
        )
        self.assertFalse(res_pct["passed"])
        self.assertIn("unsafe_local_ref", {iss["rule"] for iss in res_pct["issues"]})

    def test_defect4_rpc_dashboard_forwards_state_root(self) -> None:
        alt_state = self.tmp_root / "alt_state_home"
        alt_state.mkdir(parents=True, exist_ok=True)
        env = os.environ.copy()
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(self.state_home)
        env["GEMINI_SLOTS_ROOT"] = str(self.slots_root)

        cp = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "factory_scheduler.py"), "--json-stdin"],
            input=json.dumps(
                {
                    "action": "dashboard",
                    "state_root": str(alt_state),
                    "slots_root": str(self.slots_root),
                    "check_api": False,
                },
                ensure_ascii=False,
            ),
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=15.0,
            check=False,
        )
        self.assertEqual(cp.returncode, 0, msg=f"stderr={cp.stderr}\nstdout={cp.stdout}")
        out = json.loads(cp.stdout)
        self.assertTrue(out["ok"])
        expected_state_path = (alt_state / "dashboard" / "state.json").resolve()
        self.assertEqual(Path(out["state_path"]).resolve(), expected_state_path)
        self.assertTrue(expected_state_path.is_file())
        parsed = json.loads(expected_state_path.read_text(encoding="utf-8"))
        self.assertEqual(Path(parsed["state_root"]).resolve(), alt_state.resolve())

    def test_default_git_strategy_is_clone_and_worktree_override_supported(self) -> None:
        repo = _init_sample_git_repo(self.tmp_root / "repo_strategy", buggy=False)
        enq = factory_scheduler.enqueue_tasks(
            [
                {"task_id": "git-default", "prompt": "default clone", "source_repo": str(repo)},
                {"task_id": "git-wt", "prompt": "explicit worktree", "source_repo": str(repo), "git_strategy": "worktree"},
            ]
        )
        self.assertEqual(enq["tasks"][0]["git_strategy"], "clone")
        self.assertEqual(enq["tasks"][1]["git_strategy"], "worktree")

        dry_wt = factory_scheduler.run_smoke_m2(
            repo=str(repo),
            slot="slot-1",
            git_strategy="worktree",
            dry_run=True,
            slots_root=self.slots_root,
            state_root=self.state_home,
        )
        self.assertTrue(dry_wt["ok"])
        self.assertEqual(dry_wt["git_strategy"], "worktree")
        self.assertEqual(slot_manager.get_slots_status(slot="slot-1")["slot"]["status"], "idle")


class TestAuditHardeningRegressions(_IsolatedFactoryTestCase):
    def test_h1_is_pid_alive_windows_mock(self) -> None:
        # Invalid PIDs & bools always return False
        self.assertFalse(factory_scheduler._is_pid_alive(0))
        self.assertFalse(factory_scheduler._is_pid_alive(-10))
        self.assertFalse(factory_scheduler._is_pid_alive(True))  # type: ignore[arg-type]

        # POSIX path with current process PID
        if not factory_scheduler.IS_WINDOWS:
            self.assertTrue(factory_scheduler._is_pid_alive(os.getpid()))

        class _FakeKernel32:
            def __init__(self, *, handle: int, exit_code: int = 259, get_exit_ok: int = 1, last_err: int = 0) -> None:
                self.handle = handle
                self.exit_code = exit_code
                self.get_exit_ok = get_exit_ok
                self.last_err = last_err
                self.closed_handles: list[int] = []
                self.open_calls: list[tuple[int, bool, int]] = []

            def OpenProcess(self, access: int, inherit: bool, pid: int) -> int:
                self.open_calls.append((access, inherit, pid))
                return self.handle

            def GetExitCodeProcess(self, _handle: int, out_ptr: Any) -> int:
                out_ptr._obj.value = self.exit_code
                return self.get_exit_ok

            def CloseHandle(self, handle: int) -> int:
                self.closed_handles.append(handle)
                return 1

            def GetLastError(self) -> int:
                return self.last_err

        # 1. STILL_ACTIVE (259) -> alive + CloseHandle called
        k_alive = _FakeKernel32(handle=42, exit_code=259)
        fake_windll = types.SimpleNamespace(kernel32=k_alive)
        with (
            mock.patch.object(factory_scheduler, "IS_WINDOWS", True),
            mock.patch.object(ctypes, "windll", fake_windll, create=True),
        ):
            self.assertTrue(factory_scheduler._is_pid_alive(1234))
        self.assertEqual(k_alive.open_calls, [(0x1000, False, 1234)])
        self.assertEqual(k_alive.closed_handles, [42])

        # 2. Exited process (exit_code == 0) -> False + CloseHandle called
        k_dead = _FakeKernel32(handle=77, exit_code=0)
        with (
            mock.patch.object(factory_scheduler, "IS_WINDOWS", True),
            mock.patch.object(ctypes, "windll", types.SimpleNamespace(kernel32=k_dead), create=True),
        ):
            self.assertFalse(factory_scheduler._is_pid_alive(5678))
        self.assertEqual(k_dead.closed_handles, [77])

        # 3. OpenProcess fails with ERROR_ACCESS_DENIED (5) -> treated as alive
        k_denied = _FakeKernel32(handle=0, last_err=5)
        with (
            mock.patch.object(factory_scheduler, "IS_WINDOWS", True),
            mock.patch.object(ctypes, "windll", types.SimpleNamespace(kernel32=k_denied), create=True),
        ):
            self.assertTrue(factory_scheduler._is_pid_alive(9999))

        # 4. OpenProcess fails with WinError 87 (invalid parameter / gone) -> False
        k_gone = _FakeKernel32(handle=0, last_err=87)
        with (
            mock.patch.object(factory_scheduler, "IS_WINDOWS", True),
            mock.patch.object(ctypes, "windll", types.SimpleNamespace(kernel32=k_gone), create=True),
        ):
            self.assertFalse(factory_scheduler._is_pid_alive(9999))

    def test_h2_m12_code_test_timeout_bytes_coercion_and_process_tree_teardown(self) -> None:
        # Direct _coerce_text verification
        self.assertEqual(factory_scheduler._coerce_text(None), "")
        self.assertEqual(factory_scheduler._coerce_text("hello"), "hello")
        self.assertEqual(factory_scheduler._coerce_text("中文".encode("utf-8")), "中文")
        self.assertIn("\ufffd", factory_scheduler._coerce_text(b"bad-\xff-byte"))

        # Mocked TimeoutExpired carrying raw bytes stdout/stderr -> no TypeError
        wd = self.tmp_root / "qc_timeout_mock"
        wd.mkdir(parents=True)
        fake_proc = mock.MagicMock()
        fake_proc.poll.return_value = 0
        fake_proc.communicate.side_effect = [
            subprocess.TimeoutExpired(cmd=["pytest"], timeout=0.5, output=b"partial-out-bytes\n", stderr=b"partial-err-\xff\n"),
            ("", ""),
        ]
        with mock.patch.object(subprocess, "Popen", return_value=fake_proc):
            res_mock = factory_scheduler.run_local_qc(
                {"qc": {"type": "code_test", "command": ["pytest"], "timeout_sec": 0.5}},
                work_dir=wd,
            )
        self.assertFalse(res_mock["passed"])
        self.assertEqual(res_mock["reason"], "timeout")
        self.assertIn("partial-out-bytes", res_mock["output_tail"])
        self.assertIn("partial-err-", res_mock["output_tail"])

        # Live timeout with non-empty stdout/stderr + grandchild process torn down
        child_pid_file = wd / "grandchild.pid"
        script = (
            "import subprocess, sys, time\n"
            "from pathlib import Path\n"
            f"c = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
            f"Path({str(child_pid_file)!r}).write_text(str(c.pid), encoding='utf-8')\n"
            "print('LIVE_TIMEOUT_STDOUT_中文', flush=True)\n"
            "print('LIVE_TIMEOUT_STDERR_LINE', file=sys.stderr, flush=True)\n"
            "time.sleep(30)\n"
        )
        res_live = factory_scheduler.run_local_qc(
            {"qc": {"type": "code_test", "command": [sys.executable, "-c", script], "timeout_sec": 0.5}},
            work_dir=wd,
        )
        self.assertFalse(res_live["passed"])
        self.assertEqual(res_live["reason"], "timeout")
        self.assertIn("LIVE_TIMEOUT_STDOUT_中文", res_live["output_tail"])
        self.assertIn("LIVE_TIMEOUT_STDERR_LINE", res_live["output_tail"])
        if child_pid_file.is_file():
            gc_pid = int(child_pid_file.read_text(encoding="utf-8").strip())
            # Give OS a short beat to finish reaping the killed process group
            deadline = time.monotonic() + 2.0
            while factory_scheduler._is_pid_alive(gc_pid) and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertFalse(factory_scheduler._is_pid_alive(gc_pid), f"grandchild PID {gc_pid} was orphaned!")

    def test_h2_missing_qc_binary_oserror_across_all_runners(self) -> None:
        wd = self.tmp_root / "qc_oserror"
        wd.mkdir(parents=True)

        # 1. code_test missing binary
        res_code = factory_scheduler.run_local_qc(
            {"qc": {"type": "code_test", "command": ["nonexistent_gdd_binary_xyz_99999"]}},
            work_dir=wd,
        )
        self.assertFalse(res_code["passed"])
        self.assertEqual(res_code["reason"], "qc_exec_error")

        # 2. html_check OSError when invoking node --check
        html_file = wd / "index.html"
        html_file.write_text(
            "<!DOCTYPE html><html><body><script>const x = 1;</script></body></html>",
            encoding="utf-8",
        )
        with (
            mock.patch.object(shutil, "which", return_value="/nonexistent/node_xyz"),
            mock.patch.object(subprocess, "run", side_effect=FileNotFoundError("node missing")),
        ):
            res_html = factory_scheduler.run_local_qc(
                {"qc": {"type": "html_check", "target_file": "index.html"}},
                work_dir=wd,
            )
        self.assertFalse(res_html["passed"])
        self.assertEqual(res_html["reason"], "qc_exec_error")
        self.assertIn("qc_exec_error", {iss["rule"] for iss in res_html["issues"]})

        # 3. ai_tone OSError when executing detect.py
        fake_detect = wd / "fake_detect.py"
        fake_detect.write_text("# stub\n", encoding="utf-8")
        sample_md = wd / "doc.md"
        sample_md.write_text("测试文本内容" * 120, encoding="utf-8")
        with mock.patch.object(subprocess, "run", side_effect=OSError("mock exec denied")):
            res_ai = factory_scheduler.run_local_qc(
                {"qc": {"type": "ai_tone", "detect_py": str(fake_detect), "target_file": "doc.md"}},
                work_dir=wd,
            )
        self.assertFalse(res_ai["passed"])
        self.assertEqual(res_ai["reason"], "qc_exec_error")

    def test_h3_m5_detect_py_missing_skips_rework_and_secondary_default_path(self) -> None:
        missing_detect = self.tmp_root / "definitely_missing_detect.py"
        out_md = self.tmp_root / "article_missing_detect.md"
        api_calls: list[dict[str, Any]] = []

        def fake_api_run(prompt: str, **kwargs: Any) -> dict[str, Any]:
            api_calls.append({"prompt": prompt, **kwargs})
            text = "这是一段用于测试的长正文。" * 60
            if kwargs.get("output_file"):
                Path(kwargs["output_file"]).write_text(text, encoding="utf-8")
            return {
                "ok": True,
                "engine": "api",
                "model": "gemini-4-hydrogen",
                "interaction_id": "v1_no_rework_1",
                "text": text,
                "saved_to": kwargs.get("output_file"),
                "usage": {"input_tokens": 10, "output_tokens": 20, "thought_tokens": 0, "total_tokens": 30},
            }

        auth_ok = {"ok": True, "installed": True, "authenticated": True, "auth_required": False}
        factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "ai-missing-detect",
                    "title": "缺失 detect.py 不应盲目返工",
                    "prompt": "Write an article.",
                    "engine": "api",
                    "output_file": str(out_md),
                    "qc": {"type": "ai_tone", "detect_py": str(missing_detect)},
                    "max_rework": 2,
                }
            ]
        )

        with mock.patch.object(api_pool, "run_api_task", side_effect=fake_api_run):
            factory_scheduler.tick(max_wait_sec=5.0, api_status_override=auth_ok)

        self.assertEqual(len(api_calls), 1, "detect_py_missing must skip auto-rework!")
        final = factory_scheduler.get_factory_status(task_id="ai-missing-detect")["task"]
        self.assertEqual(final["status"], "completed_qc_warn")
        self.assertEqual(final["rework_count"], 0)
        self.assertEqual(final["qc_result"]["reason"], "detect_py_missing")
        self.assertTrue((Path(final["archive_dir"]) / "manifest.json").is_file())

        # Verify secondary default path (~/.agents/skills/lieflat-less-ai-tone/scripts/detect.py) fallback
        primary_missing = self.tmp_root / "primary_absent" / "detect.py"
        secondary_present = self.tmp_root / "secondary_present" / "detect.py"
        secondary_present.parent.mkdir(parents=True)
        secondary_present.write_text("# secondary detect\n", encoding="utf-8")
        with (
            mock.patch.dict(os.environ, {"LIEFLAT_DETECT_PY": ""}, clear=False),
            mock.patch.object(factory_scheduler, "DEFAULT_DETECT_PY", primary_missing),
            mock.patch.object(factory_scheduler, "SECONDARY_DETECT_PY", secondary_present),
        ):
            self.assertEqual(factory_scheduler._resolve_detect_py({}), secondary_present)

    def test_h6_concurrent_tick_thread_safety_and_cas_guards(self) -> None:
        # Part A: Overlapping tick() calls from 2 threads serialize via tick.lock (zero duplicate QC / launch)
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        factory_scheduler.enqueue_tasks(
            [
                {"task_id": "conc-qc", "title": "并发质检任务", "prompt": "p1", "engine": "api", "qc": {"type": "none"}},
                {"task_id": "conc-desk", "title": "并发桌面任务", "prompt": "p2", "engine": "desktop", "slot_mode": "pack"},
            ]
        )
        # Put conc-qc directly into qc_running so Phase 1 exercises it
        factory_scheduler._update_task_atomic(
            self.state_home,
            "conc-qc",
            lambda t: t.update({"status": "qc_running", "selected_engine": "api", "last_response_text": "ok"}),
        )

        qc_entered = threading.Event()
        allow_qc_finish = threading.Event()
        qc_calls = 0
        launch_calls = 0
        count_lock = threading.Lock()
        real_run_qc = factory_scheduler.run_local_qc

        def slow_qc(task: dict[str, Any], *args: Any, **kwargs: Any) -> dict[str, Any]:
            nonlocal qc_calls
            with count_lock:
                qc_calls += 1
            qc_entered.set()
            allow_qc_finish.wait(timeout=5.0)
            return real_run_qc(task, *args, **kwargs)

        def fake_invoke(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            nonlocal launch_calls
            if args[0] == "run":
                with count_lock:
                    launch_calls += 1
                return {
                    "ok": True,
                    "job_id": f"job-conc-{launch_calls}",
                    "status": "running",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_conc", "status": "running"}],
                }
            return {"ok": True, "job_id": "job-conc-1", "status": "running", "tasks": [{"index": 1, "status": "running"}]}

        results: list[dict[str, Any]] = []
        errors: list[BaseException] = []

        def worker_a() -> None:
            try:
                results.append(factory_scheduler.tick(max_wait_sec=2.0, check_api=False))
            except BaseException as exc:
                errors.append(exc)

        def worker_b() -> None:
            try:
                qc_entered.wait(timeout=5.0)
                res_b = factory_scheduler.tick(max_wait_sec=2.0, check_api=False)
                results.append(res_b)
            except BaseException as exc:
                errors.append(exc)
            finally:
                allow_qc_finish.set()

        with (
            mock.patch.object(factory_scheduler, "run_local_qc", side_effect=slow_qc),
            mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke),
        ):
            ta = threading.Thread(target=worker_a)
            tb = threading.Thread(target=worker_b)
            ta.start()
            tb.start()
            ta.join(timeout=10.0)
            tb.join(timeout=10.0)

        self.assertEqual(errors, [])
        self.assertEqual(len(results), 2)
        self.assertTrue(all(r.get("ok") for r in results))
        self.assertEqual(qc_calls, 1, "overlapping ticks must NOT duplicate QC")
        self.assertEqual(launch_calls, 1, "overlapping ticks must NOT duplicate desktop launch")
        skipped_ticks = [r for r in results if r.get("skipped")]
        self.assertEqual(len(skipped_ticks), 1)
        self.assertEqual(skipped_ticks[0].get("reason"), "tick_in_progress")

        # Part B: Direct concurrent _launch_desktop_task calls (bypassing tick.lock) enforce concurrency & stagger atomically
        factory_scheduler.cancel_task("conc-desk", force_release_slot=True)
        factory_scheduler.update_config(concurrency=1, stagger_sec=12.0)
        # Reset last_desktop_launch_epoch so stagger starts fresh
        qpath = self.state_home / "factory" / "queue.json"
        qdata = json.loads(qpath.read_text(encoding="utf-8"))
        qdata["last_desktop_launch_epoch"] = 0.0
        qpath.write_text(json.dumps(qdata, ensure_ascii=False), encoding="utf-8")

        enq_direct = factory_scheduler.enqueue_tasks(
            [
                {"task_id": "cas-d1", "title": "D1", "prompt": "d1", "engine": "desktop", "slot_mode": "pack"},
                {"task_id": "cas-d2", "title": "D2", "prompt": "d2", "engine": "desktop", "slot_mode": "pack"},
            ]
        )
        cfg = factory_scheduler.get_config()["config"]
        barrier = threading.Barrier(2)
        direct_launched: list[bool] = []
        direct_errs: list[BaseException] = []

        def launch_worker(snap: dict[str, Any]) -> None:
            try:
                barrier.wait(timeout=5.0)
                ok_l, _ = factory_scheduler._launch_desktop_task(
                    snap,
                    engine_reason="test",
                    cfg=cfg,
                    state_root=self.state_home,
                    slots_root=self.slots_root,
                )
                with count_lock:
                    direct_launched.append(ok_l)
            except BaseException as exc:
                direct_errs.append(exc)

        with mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke):
            t1 = threading.Thread(target=launch_worker, args=(enq_direct["tasks"][0],))
            t2 = threading.Thread(target=launch_worker, args=(enq_direct["tasks"][1],))
            t1.start()
            t2.start()
            t1.join(timeout=10.0)
            t2.join(timeout=10.0)

        self.assertEqual(direct_errs, [])
        self.assertEqual(sum(1 for x in direct_launched if x), 1, "atomic claim must enforce concurrency=1 & stagger")

        # Part C: expected_statuses CAS guard in _update_task_atomic rejects mismatched status
        _, applied_cas = factory_scheduler._update_task_atomic(
            self.state_home,
            "conc-qc",
            lambda t: t.__setitem__("title", "should-not-overwrite"),
            expected_statuses={"running"},
        )
        self.assertFalse(applied_cas)

    def test_h7_smoke_m2_failure_and_timeout_cleanup(self) -> None:
        smoke_root = self.state_home / "factory" / "smoke-m2"

        # 1. Dry-run mid-flight exception releases slot-1 AND removes disposable repo
        with mock.patch.object(factory_scheduler, "run_local_qc", side_effect=RuntimeError("mock qc crash")):
            with self.assertRaisesRegex(RuntimeError, "mock qc crash"):
                factory_scheduler.run_smoke_m2(
                    slot="slot-1",
                    dry_run=True,
                    slots_root=self.slots_root,
                    state_root=self.state_home,
                )
        self.assertEqual(slot_manager.get_slots_status(slot="slot-1")["slot"]["status"], "idle")
        remaining_repos = list(smoke_root.glob("repo-*")) if smoke_root.exists() else []
        self.assertEqual(remaining_repos, [], f"disposable repo leaked on dry-run error: {remaining_repos}")

        # 2. Live mode deadline timeout cancels task, force-releases slot-1, and cleans disposable repo
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        mono_val = [100.0]

        def fake_monotonic() -> float:
            return mono_val[0]

        def fake_invoke_stay_running(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            if args[0] == "run":
                return {
                    "ok": True,
                    "job_id": "job-smoke-to",
                    "status": "running",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_smk", "status": "running"}],
                }
            return {"ok": True, "job_id": "job-smoke-to", "status": "running", "tasks": [{"index": 1, "status": "running"}]}

        real_tick = factory_scheduler.tick

        def tick_then_expire(*args: Any, **kwargs: Any) -> dict[str, Any]:
            r = real_tick(*args, **kwargs)
            mono_val[0] += 999.0  # advance past deadline right after first tick leases slot-1
            return r

        with (
            mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke_stay_running),
            mock.patch.object(factory_scheduler, "tick", side_effect=tick_then_expire),
            mock.patch.object(factory_scheduler.time, "monotonic", side_effect=fake_monotonic),
            mock.patch.object(factory_scheduler.time, "sleep", return_value=None),
        ):
            res_to = factory_scheduler.run_smoke_m2(
                slot="slot-1",
                timeout_sec=30.0,
                dry_run=False,
                slots_root=self.slots_root,
                state_root=self.state_home,
            )

        self.assertFalse(res_to["ok"])
        self.assertTrue(res_to.get("timed_out"))
        self.assertEqual(res_to["status"], "cancelled")
        self.assertEqual(slot_manager.get_slots_status(slot="slot-1")["slot"]["status"], "idle")
        self.assertFalse(Path(res_to["repo_path"]).exists(), "disposable repo must be cleaned on live timeout")

        # 3. Live mode unhandled exception cancels task, force-releases slot-1, and cleans disposable repo
        tick_count = [0]

        def tick_then_boom(*args: Any, **kwargs: Any) -> dict[str, Any]:
            tick_count[0] += 1
            if tick_count[0] == 1:
                return real_tick(*args, **kwargs)
            raise RuntimeError("live tick boom")

        with (
            mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke_stay_running),
            mock.patch.object(factory_scheduler, "tick", side_effect=tick_then_boom),
            mock.patch.object(factory_scheduler.time, "sleep", return_value=None),
        ):
            with self.assertRaisesRegex(RuntimeError, "live tick boom"):
                factory_scheduler.run_smoke_m2(
                    slot="slot-1",
                    timeout_sec=30.0,
                    dry_run=False,
                    slots_root=self.slots_root,
                    state_root=self.state_home,
                )
        self.assertEqual(slot_manager.get_slots_status(slot="slot-1")["slot"]["status"], "idle")
        remaining_repos2 = list(smoke_root.glob("repo-*")) if smoke_root.exists() else []
        self.assertEqual(remaining_repos2, [], f"disposable repo leaked on live exception: {remaining_repos2}")

    def test_h8_daemon_lock_exclusivity_and_caffeinate_escalation(self) -> None:
        # 1. Holding daemon.lock rejects concurrent run_daemon without touching worker.pid
        pid_file = self.state_home / "factory" / "worker.pid"
        pid_file.parent.mkdir(parents=True, exist_ok=True)
        pid_file.write_text(json.dumps({"pid": 999999}), encoding="utf-8")

        with factory_scheduler._try_daemon_lock(self.state_home) as locked:
            self.assertTrue(locked)
            with self.assertRaisesRegex(RuntimeError, "已在运行中"):
                factory_scheduler.run_daemon(
                    poll_interval_sec=0.05,
                    idle_exit_sec=0.05,
                    check_api=False,
                    state_root=self.state_home,
                    slots_root=self.slots_root,
                )
        self.assertTrue(pid_file.is_file(), "rejected daemon start must not delete existing worker.pid")
        pid_file.unlink(missing_ok=True)

        # 2. Failure during atomic_write_json after caffeinate Popen escalates terminate -> kill and restores signals
        fake_caff = mock.MagicMock()
        fake_caff.pid = 42424
        fake_caff.poll.return_value = None
        fake_caff.wait.side_effect = [subprocess.TimeoutExpired(cmd=["caffeinate"], timeout=3.0), 0]
        orig_sigterm = signal.getsignal(signal.SIGTERM)

        with (
            mock.patch.object(factory_scheduler, "IS_MACOS", True),
            mock.patch.object(shutil, "which", return_value="/usr/bin/caffeinate"),
            mock.patch.object(subprocess, "Popen", return_value=fake_caff),
            mock.patch.object(dispatcher, "atomic_write_json", side_effect=OSError("disk full")),
        ):
            with self.assertRaisesRegex(OSError, "disk full"):
                factory_scheduler.run_daemon(
                    poll_interval_sec=0.05,
                    idle_exit_sec=0.05,
                    prevent_sleep=True,
                    check_api=False,
                    state_root=self.state_home,
                    slots_root=self.slots_root,
                )

        fake_caff.terminate.assert_called_once()
        fake_caff.kill.assert_called_once()
        self.assertEqual(signal.getsignal(signal.SIGTERM), orig_sigterm)

        # 3. On exit, run_daemon MUST NOT unlink worker.pid if it now belongs to a different PID
        def overwrite_pid_on_tick(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            pid_file.write_text(json.dumps({"pid": os.getpid() + 77777}), encoding="utf-8")
            return {"ok": True, "has_work": False, "stagger_wait_sec": 0.0}

        with mock.patch.object(factory_scheduler, "tick", side_effect=overwrite_pid_on_tick):
            out = factory_scheduler.run_daemon(
                poll_interval_sec=0.05,
                idle_exit_sec=0.0,
                check_api=False,
                state_root=self.state_home,
                slots_root=self.slots_root,
            )
        self.assertEqual(out["exit_reason"], "idle_exit")
        self.assertTrue(pid_file.is_file(), "daemon finally must NOT unlink worker.pid owned by another PID")
        self.assertEqual(json.loads(pid_file.read_text(encoding="utf-8"))["pid"], os.getpid() + 77777)
        pid_file.unlink(missing_ok=True)

    def test_m6_agent_persisted_and_forwarded_to_api_pool_and_rework(self) -> None:
        auth_ok = {"ok": True, "installed": True, "authenticated": True, "auth_required": False}
        out_html = self.tmp_root / "research_report.html"
        enq = factory_scheduler.enqueue_tasks(
            [
                {
                    "task_id": "agent-forward-1",
                    "title": "深度研究代理透传",
                    "prompt": "Research topic X and output HTML.",
                    "engine": "api",
                    "command": "deep_research",
                    "agent": "deep-research-pro-preview-12-2025",
                    "output_file": str(out_html),
                    "qc": {"type": "html_check"},
                    "max_rework": 1,
                }
            ]
        )
        self.assertEqual(enq["tasks"][0]["agent"], "deep-research-pro-preview-12-2025")
        st0 = factory_scheduler.get_factory_status(task_id="agent-forward-1")["task"]
        self.assertEqual(st0["agent"], "deep-research-pro-preview-12-2025")

        api_calls: list[dict[str, Any]] = []

        def fake_api_run(prompt: str, **kwargs: Any) -> dict[str, Any]:
            api_calls.append({"prompt": prompt, **kwargs})
            n = len(api_calls)
            html_txt = (
                "<html><body>TODO: placeholder</body></html>"
                if n == 1
                else "<!DOCTYPE html><html><head><meta charset='utf-8'></head><body><h1>OK</h1></body></html>"
            )
            if kwargs.get("output_file"):
                Path(kwargs["output_file"]).write_text(html_txt, encoding="utf-8")
            return {
                "ok": True,
                "engine": "api",
                "model": kwargs.get("agent") or "gemini-4-hydrogen",
                "interaction_id": f"v1_agent_{n}",
                "text": html_txt,
                "saved_to": kwargs.get("output_file"),
                "usage": {"input_tokens": 10, "output_tokens": 20, "thought_tokens": 0, "total_tokens": 30},
            }

        with mock.patch.object(api_pool, "run_api_task", side_effect=fake_api_run):
            factory_scheduler.tick(max_wait_sec=5.0, api_status_override=auth_ok)

        self.assertEqual(len(api_calls), 2)
        self.assertEqual(api_calls[0]["agent"], "deep-research-pro-preview-12-2025")
        self.assertEqual(api_calls[1]["agent"], "deep-research-pro-preview-12-2025")
        final = factory_scheduler.get_factory_status(task_id="agent-forward-1")["task"]
        self.assertEqual(final["status"], "completed")
        self.assertEqual(final["rework_count"], 1)

    def test_m7_nan_inf_and_bool_rejected_in_config_and_qc(self) -> None:
        bad_floats: tuple[Any, ...] = (float("nan"), float("inf"), float("-inf"), True, False)
        for bad in bad_floats:
            with self.assertRaises(ValueError, msg=f"stagger_sec should reject {bad!r}"):
                factory_scheduler.update_config(stagger_sec=bad)
            with self.assertRaises(ValueError, msg=f"desktop_wait_slice_sec should reject {bad!r}"):
                factory_scheduler.update_config(desktop_wait_slice_sec=bad)
            with self.assertRaises(ValueError, msg=f"qc_timeout_sec should reject {bad!r}"):
                factory_scheduler.update_config(qc_timeout_sec=bad)
            with self.assertRaises(ValueError, msg=f"api_timeout_sec should reject {bad!r}"):
                factory_scheduler.update_config(api_timeout_sec=bad)
            with self.assertRaises(ValueError, msg=f"qc.timeout_sec should reject {bad!r}"):
                factory_scheduler.enqueue_tasks(
                    [{"prompt": "hi", "qc": {"type": "code_test", "timeout_sec": bad}}]
                )

        # Out-of-bounds qc.timeout_sec rejected (<5.0 or >600.0)
        for oob in (-1.0, 0.0, 4.9, 600.1):
            with self.assertRaises(ValueError, msg=f"qc.timeout_sec should reject {oob!r}"):
                factory_scheduler.enqueue_tasks(
                    [{"prompt": "hi", "qc": {"type": "code_test", "timeout_sec": oob}}]
                )

        # Boundary values 5.0 and 600.0 accepted
        ok_enq = factory_scheduler.enqueue_tasks(
            [
                {"task_id": "qc-to-min", "prompt": "a", "qc": {"type": "code_test", "timeout_sec": 5.0}},
                {"task_id": "qc-to-max", "prompt": "b", "qc": {"type": "code_test", "timeout_sec": 600.0}},
            ]
        )
        self.assertEqual(ok_enq["tasks"][0]["qc"]["timeout_sec"], 5.0)
        self.assertEqual(ok_enq["tasks"][1]["qc"]["timeout_sec"], 600.0)

    def test_l3_max_api_tasks_per_tick_does_not_starve_desktop(self) -> None:
        factory_scheduler.update_config(concurrency=2, stagger_sec=0.0)
        auth_ok = {"ok": True, "installed": True, "authenticated": True, "auth_required": False}
        factory_scheduler.enqueue_tasks(
            [
                {"task_id": "api-1", "prompt": "a1", "engine": "api", "qc": {"type": "none"}},
                {"task_id": "api-2", "prompt": "a2", "engine": "api", "qc": {"type": "none"}},
                {"task_id": "api-3", "prompt": "a3", "engine": "api", "qc": {"type": "none"}},
                {"task_id": "api-4", "prompt": "a4", "engine": "api", "qc": {"type": "none"}},
                {"task_id": "desk-after-api", "prompt": "d1", "engine": "desktop", "slot_mode": "pack"},
            ]
        )
        api_seen: list[str] = []
        desk_seen: list[str] = []

        def fake_api_run(_prompt: str, **kwargs: Any) -> dict[str, Any]:
            api_seen.append(str(kwargs.get("task_id")))
            return {
                "ok": True,
                "engine": "api",
                "model": "gemini-4-hydrogen",
                "interaction_id": f"v1_{kwargs.get('task_id')}",
                "text": "ok",
                "saved_to": None,
                "usage": {"input_tokens": 5, "output_tokens": 5, "thought_tokens": 0, "total_tokens": 10},
            }

        def fake_invoke(args: list[str], **_kwargs: Any) -> dict[str, Any]:
            if args[0] == "run":
                desk_seen.append("run")
                return {
                    "ok": True,
                    "job_id": "job-desk-cap",
                    "status": "running",
                    "tasks": [{"index": 1, "conv_id": "sidebar.conversation.c_cap", "status": "running"}],
                }
            return {"ok": True, "job_id": "job-desk-cap", "status": "running", "tasks": [{"index": 1, "status": "running"}]}

        with (
            mock.patch.object(api_pool, "run_api_task", side_effect=fake_api_run),
            mock.patch.object(factory_scheduler, "_invoke_dispatcher", side_effect=fake_invoke),
        ):
            r1 = factory_scheduler.tick(max_wait_sec=2.0, api_status_override=auth_ok)
            self.assertEqual(len(api_seen), factory_scheduler.MAX_API_TASKS_PER_TICK)
            self.assertEqual(desk_seen, ["run"], "API cap must NOT starve queued desktop tasks")
            self.assertTrue(r1["has_work"])
            self.assertEqual(r1["summary"]["queued"], 2)

            factory_scheduler.tick(max_wait_sec=2.0, api_status_override=auth_ok)
            self.assertEqual(len(api_seen), 4)

    def test_l6_html_check_strips_comments_and_handles_js_script_strings(self) -> None:
        wd = self.tmp_root / "html_comments"
        wd.mkdir(parents=True)
        (wd / "clean_comments.html").write_text(
            "<!DOCTYPE html>\n"
            "<html lang='zh-CN'>\n"
            "<head>\n"
            "  <meta charset='utf-8'>\n"
            "  <!-- <script>unclosed tag inside comment -->\n"
            "  <!-- <style>unclosed style inside comment -->\n"
            "  <!-- <img src='does_not_exist.png'> -->\n"
            "  <style>h1 { margin: 0; } .note::after { content: '<style>'; }</style>\n"
            "</head>\n"
            "<body>\n"
            "  <h1>Clean</h1>\n"
            "  <script>const snippet = '<script>demo'; console.log(snippet);</script>\n"
            "</body>\n"
            "</html>\n",
            encoding="utf-8",
        )
        res_ok = factory_scheduler.run_local_qc(
            {"qc": {"type": "html_check", "target_file": "clean_comments.html"}},
            work_dir=wd,
        )
        self.assertTrue(res_ok["passed"], msg=res_ok)
        self.assertEqual(res_ok["issues"], [])

        # Real unclosed <script> outside comments MUST still fail
        (wd / "real_unclosed.html").write_text(
            "<!DOCTYPE html><html><body><script>const x = 1;</body></html>",
            encoding="utf-8",
        )
        res_bad = factory_scheduler.run_local_qc(
            {"qc": {"type": "html_check", "target_file": "real_unclosed.html"}},
            work_dir=wd,
        )
        self.assertFalse(res_bad["passed"])
        self.assertIn("unbalanced_script_tags", {iss["rule"] for iss in res_bad["issues"]})

    def test_l8_dashboard_refresh_passes_state_root_without_env_mutation(self) -> None:
        alt_state = self.tmp_root / "alt_state_no_env"
        alt_state.mkdir(parents=True)
        observed: list[dict[str, Any]] = []

        def fake_refresh_state(
            dashboard_dir: Path | str | None = None,
            slots_root: Path | str | None = None,
            *,
            state_root: Path | str | None = None,
            check_api: bool = True,
            api_status_override: dict[str, Any] | None = None,
        ) -> dict[str, Any]:
            observed.append(
                {
                    "dashboard_dir": dashboard_dir,
                    "slots_root": slots_root,
                    "state_root": state_root,
                    "env_during_call": os.environ.get("GEMINI_DESKTOP_DISPATCH_HOME"),
                }
            )
            return {"ok": True}

        with mock.patch.object(dashboard_renderer, "refresh_state", new=fake_refresh_state):
            res = factory_scheduler._safe_refresh_dashboard(
                state_root=alt_state,
                slots_root=self.slots_root,
                check_api=False,
            )

        self.assertEqual(res, {"ok": True})
        self.assertEqual(len(observed), 1)
        self.assertEqual(Path(observed[0]["state_root"]).resolve(), alt_state.resolve())
        self.assertEqual(
            observed[0]["env_during_call"],
            str(self.state_home),
            "os.environ MUST NOT be mutated when dashboard_renderer accepts state_root=",
        )


if __name__ == "__main__":
    unittest.main()
