#!/usr/bin/env python3
"""
Async QC / Auto-Rework Factory Scheduler (M3) for `gemini-desktop-dispatch`.

Zero third-party Python dependencies. Orchestrates:
- Persistent 4-slot desktop workspaces (`slot_manager.py`, `git` or `pack` mode)
- Dual-engine routing (`api_pool.py`: Mac `Gemini.app` desktop vs official `gemini-api` pool)
- Concurrency cap (default 2, configurable 1..4, hard cap 4) + desktop launch staggering (12s)
- Bounded desktop wait slices (45s) with immediate `needs_approval` surfacing to Dashboard `state.json`
- Local QC hooks (`code_test`, `html_check`, `ai_tone` via `lieflat-less-ai-tone/scripts/detect.py`, `none`)
- 1-round surgical auto-rework (desktop `conv_id` follow-up / API `previous_interaction_id`)
- Archive (`STATE_ROOT/factory/archives/<YYYYMMDD>/<task_id>/`) + slot release + dashboard refresh
- Background daemon (`worker.pid`, SIGTERM graceful stop, optional macOS `caffeinate -di -w <pid>`, `--idle-exit-sec`)
- CLI subcommands (`enqueue`, `tick`, `daemon`, `status`, `cancel`, `config`, `smoke-m2`) + `--json-stdin` RPC mode.

Locking invariant:
- Uses dedicated `STATE_ROOT/factory/factory.lock`.
- NEVER holds `factory.lock` while invoking `dispatcher.py` / `ui_lock`, `slot_manager`, `api_pool`,
  QC subprocesses, or `dashboard_renderer`.
"""

from __future__ import annotations

import argparse
import contextlib
import ctypes
import json
import math
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from typing import Any

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import api_pool  # noqa: E402
import dashboard_renderer  # noqa: E402
import dispatcher  # noqa: E402
import slot_manager  # noqa: E402

IS_WINDOWS = dispatcher.IS_WINDOWS
IS_MACOS = dispatcher.IS_MACOS

if IS_WINDOWS:
    import msvcrt
else:
    import fcntl

FACTORY_CONFIG_SCHEMA = "gdd-factory-config/v1"
FACTORY_QUEUE_SCHEMA = "gdd-factory-queue/v1"
FACTORY_ARCHIVE_SCHEMA = "gdd-factory-archive/v1"
FACTORY_QC_SCHEMA = "gdd-factory-qc/v1"

DEFAULT_CONCURRENCY = 2
MIN_CONCURRENCY = 1
MAX_CONCURRENCY = 4
DEFAULT_STAGGER_SEC = 12.0
DEFAULT_DESKTOP_WAIT_SLICE_SEC = 45.0
DEFAULT_MAX_REWORK = 1
MAX_REWORK_CAP = 3
DEFAULT_QC_TIMEOUT_SEC = 120.0
DEFAULT_API_TIMEOUT_SEC = 180.0
DEFAULT_SLOT_TTL_SEC = 3600
DEFAULT_DESKTOP_MODEL = "carbon"
DEFAULT_API_MODEL = api_pool.DEFAULT_API_MODEL
DEFAULT_GIT_STRATEGY = "clone"
DEFAULT_MAX_A_HITS = 3
DEFAULT_MAX_B_HITS = 5
MAX_API_TASKS_PER_TICK = 2

DEFAULT_DETECT_PY = (
    Path.home() / ".gemini" / "config" / "skills" / "lieflat-less-ai-tone" / "scripts" / "detect.py"
)
SECONDARY_DETECT_PY = (
    Path.home() / ".agents" / "skills" / "lieflat-less-ai-tone" / "scripts" / "detect.py"
)
DISPATCHER_SCRIPT = SCRIPTS_DIR / "dispatcher.py"

NON_REWORKABLE_QC_REASONS: frozenset[str] = frozenset(
    {
        "detect_py_missing",
        "detect_timeout",
        "detect_invalid_json",
        "no_test_command_detected",
        "missing_work_dir",
        "unsafe_target_path",
        "unsafe_html_path",
        "qc_exec_error",
    }
)

TASK_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$")

ACTIVE_TASK_STATUSES = frozenset(
    {"acquiring_slot", "running", "needs_approval", "qc_running", "reworking", "archiving"}
)
NON_TERMINAL_STATUSES = frozenset({"queued"} | ACTIVE_TASK_STATUSES)
TERMINAL_STATUSES = frozenset({"completed", "completed_qc_warn", "failed", "cancelled"})

VALID_QC_TYPES = frozenset({"code_test", "html_check", "ai_tone", "none"})
VALID_ENGINES = frozenset({"auto", "desktop", "api"})
VALID_SLOT_MODES = frozenset({"git", "pack", "none"})

# Exact A-level and B-level regex keys in `lieflat-less-ai-tone/scripts/detect.py`.
# C-level (structure), X-level (vetoed), H-level (human review), and F-level (fingerprints)
# MUST NEVER trigger QC failure.
AI_TONE_A_KEYS: tuple[str, ...] = (
    "翻案腔",
    "提示语冒号",
    "起手式",
    "当…时从句",
    "前置话题壳",
    "句首连接词",
)
AI_TONE_B_KEYS: tuple[str, ...] = (
    "顿号并列≥3",
    "过长前置定语",
)
AI_TONE_RULE_HINTS: dict[str, str] = {
    "翻案腔": "正面直陈：删掉「不是A，而是B」的否定前半句，直接写核心结论",
    "提示语冒号": "删掉「一句话总结：/核心是：/重点：」等提示语壳子，直接陈述内容",
    "起手式": "删掉「说白了，/说穿了，/先说结论，」，直接给判断",
    "当…时从句": "删掉「当……时，」，改为自然前置分句",
    "前置话题壳": "删掉「对于……来说 / 在……方面」壳子，让对象直接作主语",
    "句首连接词": "把「然而/因此/此外/与此同时/总而言之」移到主语后，或改用更口语的过渡",
    "顿号并列≥3": "概括合并过密的三项以上顿号并列，或拆开打破同质罗列",
    "过长前置定语": "把超过 15 字的「一个/一种/这种……的XX」拆成两个短分句",
}

_HTML_COMMENT_RE = re.compile(r"<!--[\s\S]*?-->")
_HTML_PLACEHOLDER_RE = re.compile(r"\b(?:TODO|TBD)\b|\{\{")
_HTML_SCRIPT_OPEN_RE = re.compile(r"<script\b([^>]*)>", re.IGNORECASE)
_HTML_SCRIPT_CLOSE_RE = re.compile(r"</script\s*>", re.IGNORECASE)
_HTML_STYLE_OPEN_RE = re.compile(r"<style\b[^>]*>", re.IGNORECASE)
_HTML_STYLE_CLOSE_RE = re.compile(r"</style\s*>", re.IGNORECASE)
_HTML_SCRIPT_BLOCK_RE = re.compile(r"<script\b([^>]*?)(?<!/)>([\s\S]*?)</script\s*>", re.IGNORECASE)
_HTML_STYLE_BLOCK_RE = re.compile(r"<style\b([^>]*?)(?<!/)>([\s\S]*?)</style\s*>", re.IGNORECASE)
_HTML_ATTR_URL_RE = re.compile(
    r"""\b(?:src|href)\s*=\s*(?:"([^"]*)"|'([^']*)')""",
    re.IGNORECASE,
)
_HTML_SRC_ATTR_RE = re.compile(r"""\bsrc\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)""", re.IGNORECASE)
_HTML_TYPE_ATTR_RE = re.compile(r"""\btype\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))""", re.IGNORECASE)
_NON_JS_SCRIPT_TYPES = frozenset(
    {
        "application/json",
        "application/ld+json",
        "importmap",
        "speculationrules",
        "text/plain",
        "text/html",
        "text/template",
        "text/x-template",
    }
)

_LOCK_STATE = threading.local()
_PROCESS_LOCKS_GUARD = threading.Lock()
_PROCESS_LOCKS: dict[str, threading.Lock] = {}


def _get_process_lock(path: Path) -> threading.Lock:
    key = str(path.resolve())
    with _PROCESS_LOCKS_GUARD:
        lk = _PROCESS_LOCKS.get(key)
        if lk is None:
            lk = threading.Lock()
            _PROCESS_LOCKS[key] = lk
        return lk


def _coerce_text(val: str | bytes | None) -> str:
    if val is None:
        return ""
    if isinstance(val, bytes):
        return val.decode("utf-8", errors="replace")
    return str(val)


def _validate_finite_float(
    val: Any,
    *,
    name: str,
    min_val: float | None = None,
    max_val: float | None = None,
) -> float:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        raise ValueError(f"{name} 必须为有限数字，实际收到 {val!r}")
    fval = float(val)
    if not math.isfinite(fval):
        raise ValueError(f"{name} 必须为有限数字（禁止 NaN / Inf），实际收到 {val!r}")
    if min_val is not None and fval < min_val:
        if max_val is not None:
            raise ValueError(f"{name} 必须在 {min_val:g}..{max_val:g} 秒之间，实际收到 {val!r}")
        raise ValueError(f"{name} 必须为非负有限数字 (>= {min_val:g})，实际收到 {val!r}")
    if max_val is not None and fval > max_val:
        if min_val is not None:
            raise ValueError(f"{name} 必须在 {min_val:g}..{max_val:g} 秒之间，实际收到 {val!r}")
        raise ValueError(f"{name} 必须 <= {max_val:g}，实际收到 {val!r}")
    return fval


def _coerce_finite_float(
    val: Any,
    default: float,
    *,
    min_val: float,
    max_val: float | None = None,
) -> float:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return default
    fval = float(val)
    if not math.isfinite(fval):
        return default
    if fval < min_val:
        fval = min_val
    if max_val is not None and fval > max_val:
        fval = max_val
    return fval


def _rmtree_readonly_safe(path: Path) -> None:
    """Windows-safe rmtree clearing read-only attributes (e.g. `.git/objects`)."""
    if not path.exists():
        return

    def _handle_err(func: Any, target: str, _exc: Any) -> None:
        with contextlib.suppress(OSError):
            os.chmod(target, stat.S_IWRITE | stat.S_IREAD)
        func(target)

    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=_handle_err)
    else:
        shutil.rmtree(path, onerror=_handle_err)


def _is_pid_alive(pid: int) -> bool:
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        return False
    if IS_WINDOWS:
        # Windows: os.kill(pid, 0) sends CTRL_C_EVENT or fails with WinError 87.
        # Query process exit code via Win32 OpenProcess + GetExitCodeProcess.
        PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
        STILL_ACTIVE = 259
        ERROR_ACCESS_DENIED = 5
        kernel32 = getattr(getattr(ctypes, "windll", None), "kernel32", None)
        if kernel32 is None:
            return False
        cdll_type = getattr(ctypes, "CDLL", None)
        if cdll_type is not None and isinstance(kernel32, cdll_type):
            with contextlib.suppress(Exception):
                kernel32.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
                kernel32.OpenProcess.restype = ctypes.c_void_p
                kernel32.GetExitCodeProcess.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
                kernel32.GetExitCodeProcess.restype = ctypes.c_int
                kernel32.CloseHandle.argtypes = [ctypes.c_void_p]
                kernel32.CloseHandle.restype = ctypes.c_int
        handle = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, int(pid))
        if not handle:
            err = 0
            if hasattr(kernel32, "GetLastError"):
                with contextlib.suppress(Exception):
                    err = int(kernel32.GetLastError() or 0)
            if not err and hasattr(ctypes, "get_last_error"):
                with contextlib.suppress(Exception):
                    err = int(ctypes.get_last_error() or 0)
            return err == ERROR_ACCESS_DENIED
        try:
            exit_code = ctypes.c_uint32(0)
            if not kernel32.GetExitCodeProcess(handle, ctypes.byref(exit_code)):
                return False
            return int(exit_code.value) == STILL_ACTIVE
        finally:
            with contextlib.suppress(Exception):
                kernel32.CloseHandle(handle)
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _terminate_process_tree(proc: subprocess.Popen[Any]) -> None:
    """Terminate a child process and its entire descendant process tree cleanly."""
    if proc.poll() is not None:
        return
    if IS_WINDOWS:
        with contextlib.suppress(Exception):
            subprocess.run(
                ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=10.0,
                check=False,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
        with contextlib.suppress(Exception):
            if proc.poll() is None:
                proc.kill()
        return

    # POSIX: spawned with start_new_session=True so pgid == proc.pid
    with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
        os.killpg(proc.pid, signal.SIGTERM)
    try:
        proc.wait(timeout=1.5)
        return
    except subprocess.TimeoutExpired:
        pass
    with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
        os.killpg(proc.pid, signal.SIGKILL)
    with contextlib.suppress(Exception):
        if proc.poll() is None:
            proc.kill()


def _reconfigure_windows_stdio() -> None:
    if not IS_WINDOWS:
        return
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        reconfig = getattr(stream, "reconfigure", None)
        if callable(reconfig):
            with contextlib.suppress(Exception):
                reconfig(encoding="utf-8", errors="replace")


def _now_iso() -> str:
    return dispatcher.now_iso()


def _epoch_to_iso(ts: float) -> str:
    return datetime.fromtimestamp(ts, tz=timezone.utc).astimezone().isoformat(timespec="seconds")


def get_state_root(state_root: str | Path | None = None) -> Path:
    if state_root is not None and str(state_root).strip():
        return Path(state_root).expanduser().resolve()
    env_home = os.environ.get("GEMINI_DESKTOP_DISPATCH_HOME", "").strip()
    if env_home:
        return Path(env_home).expanduser().resolve()
    return dispatcher.STATE_ROOT.resolve()


def get_slots_root(slots_root: str | Path | None = None) -> Path:
    return slot_manager.get_slots_root(slots_root)


def _factory_dir(state_root: Path) -> Path:
    return state_root / "factory"


def _lock_path(state_root: Path) -> Path:
    return _factory_dir(state_root) / "factory.lock"


def _tick_lock_path(state_root: Path) -> Path:
    return _factory_dir(state_root) / "tick.lock"


def _daemon_lock_path(state_root: Path) -> Path:
    return _factory_dir(state_root) / "daemon.lock"


def _config_path(state_root: Path) -> Path:
    return _factory_dir(state_root) / "config.json"


def _queue_path(state_root: Path) -> Path:
    return _factory_dir(state_root) / "queue.json"


def _logs_dir(state_root: Path) -> Path:
    return _factory_dir(state_root) / "logs"


def _archives_dir(state_root: Path) -> Path:
    return _factory_dir(state_root) / "archives"


def _pid_path(state_root: Path) -> Path:
    return _factory_dir(state_root) / "worker.pid"


def is_factory_lock_held_by_current_thread() -> bool:
    return bool(getattr(_LOCK_STATE, "depth", 0) > 0)


def _assert_factory_lock_not_held(op_name: str) -> None:
    if is_factory_lock_held_by_current_thread():
        raise RuntimeError(f"架构红线违反：严禁在持有 factory.lock 期间执行外部阻塞操作 ({op_name})")


@contextlib.contextmanager
def _factory_lock(state_root: Path, timeout_sec: float = 30.0):
    fdir = _factory_dir(state_root)
    fdir.mkdir(mode=0o700, parents=True, exist_ok=True)
    lf = _lock_path(state_root)
    proc_lock = _get_process_lock(lf)
    deadline = time.monotonic() + max(1.0, float(timeout_sec))
    if not proc_lock.acquire(timeout=max(0.05, deadline - time.monotonic())):
        raise TimeoutError(f"等待异步工坊队列互斥锁 (factory.lock) 超时: {lf}")
    try:
        with lf.open("a+", encoding="utf-8") as fh:
            while True:
                try:
                    if IS_WINDOWS:
                        fh.seek(0)
                        msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
                    else:
                        fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except OSError:
                    if time.monotonic() >= deadline:
                        raise TimeoutError(f"等待异步工坊队列互斥锁 (factory.lock) 超时: {lf}")
                    time.sleep(0.05)
            _LOCK_STATE.depth = getattr(_LOCK_STATE, "depth", 0) + 1
            try:
                yield
            finally:
                _LOCK_STATE.depth = max(0, getattr(_LOCK_STATE, "depth", 1) - 1)
                with contextlib.suppress(OSError):
                    if IS_WINDOWS:
                        fh.seek(0)
                        msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
                    else:
                        fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
    finally:
        proc_lock.release()


@contextlib.contextmanager
def _try_file_lock(lock_file: Path, *, timeout_sec: float = 0.0):
    """Acquire a dedicated inter-thread + inter-process file lock.

    When `timeout_sec <= 0`, acquisition is strictly non-blocking.
    Yields `True` if acquired, `False` if already held elsewhere.
    """
    lock_file.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    proc_lock = _get_process_lock(lock_file)
    wait_sec = max(0.0, float(timeout_sec)) if math.isfinite(float(timeout_sec)) else 0.0
    deadline = time.monotonic() + wait_sec

    if wait_sec <= 0.0:
        got_proc = proc_lock.acquire(blocking=False)
    else:
        got_proc = proc_lock.acquire(timeout=max(0.01, deadline - time.monotonic()))
    if not got_proc:
        yield False
        return

    fh = None
    got_file = False
    try:
        fh = lock_file.open("a+", encoding="utf-8")
        while True:
            try:
                if IS_WINDOWS:
                    fh.seek(0)
                    msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
                else:
                    fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                got_file = True
                break
            except OSError:
                if wait_sec <= 0.0 or time.monotonic() >= deadline:
                    break
                time.sleep(0.05)
        yield got_file
    finally:
        if got_file and fh is not None:
            with contextlib.suppress(OSError):
                if IS_WINDOWS:
                    fh.seek(0)
                    msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
                else:
                    fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
        if fh is not None:
            with contextlib.suppress(OSError):
                fh.close()
        proc_lock.release()


@contextlib.contextmanager
def _try_tick_lock(state_root: Path, *, timeout_sec: float = 0.0):
    with _try_file_lock(_tick_lock_path(state_root), timeout_sec=timeout_sec) as acquired:
        yield acquired


@contextlib.contextmanager
def _try_daemon_lock(state_root: Path):
    with _try_file_lock(_daemon_lock_path(state_root), timeout_sec=0.0) as acquired:
        yield acquired


def _sanitize_text(text: str, max_len: int = 400) -> str:
    return api_pool._sanitize_text(str(text or ""), max_len=max_len)


def _validate_task_id(task_id: str) -> str:
    raw = str(task_id or "").strip()
    if (
        not raw
        or raw in (".", "..")
        or ".." in raw
        or "/" in raw
        or "\\" in raw
        or "\x00" in raw
        or not TASK_ID_RE.fullmatch(raw)
    ):
        raise ValueError(f"非法的任务编号 (task_id): {task_id!r}")
    return raw


def _safe_log_path(state_root: Path, task_id: str) -> Path:
    clean_tid = _validate_task_id(task_id)
    ldir = _logs_dir(state_root).resolve()
    target = (ldir / f"{clean_tid}.jsonl").resolve()
    if not dispatcher._is_subpath(target, ldir) or target == ldir or target.parent != ldir:
        raise ValueError(f"安全拦截：任务日志路径越界 ({target})")
    return target


def _safe_archive_dir(state_root: Path, task_id: str, day_str: str | None = None) -> Path:
    clean_tid = _validate_task_id(task_id)
    day = day_str or datetime.now().strftime("%Y%m%d")
    if not re.fullmatch(r"\d{8}", day):
        raise ValueError(f"非法的归档日期目录: {day!r}")
    parent = (_archives_dir(state_root) / day).resolve()
    target = (parent / clean_tid).resolve()
    if not dispatcher._is_subpath(target, parent) or target == parent or target.parent != parent:
        raise ValueError(f"安全拦截：任务归档目录越界 ({target})")
    return target


def _append_task_log(
    state_root: Path,
    task_id: str,
    event: str,
    *,
    status: str | None = None,
    detail: dict[str, Any] | None = None,
) -> None:
    log_path = _safe_log_path(state_root, task_id)
    clean_tid = _validate_task_id(task_id)
    log_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    row: dict[str, Any] = {
        "timestamp": _now_iso(),
        "task_id": clean_tid,
        "event": str(event),
    }
    if status is not None:
        row["status"] = str(status)
    if detail:
        row["detail"] = api_pool._redact_preview_headers(detail)
    line = json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n"
    with log_path.open("a", encoding="utf-8") as fh:
        fh.write(line)
        fh.flush()


def _default_config() -> dict[str, Any]:
    return {
        "schema": FACTORY_CONFIG_SCHEMA,
        "concurrency": DEFAULT_CONCURRENCY,
        "default_concurrency": DEFAULT_CONCURRENCY,
        "max_concurrency": MAX_CONCURRENCY,
        "stagger_sec": DEFAULT_STAGGER_SEC,
        "desktop_wait_slice_sec": DEFAULT_DESKTOP_WAIT_SLICE_SEC,
        "max_rework": DEFAULT_MAX_REWORK,
        "qc_timeout_sec": DEFAULT_QC_TIMEOUT_SEC,
        "api_timeout_sec": DEFAULT_API_TIMEOUT_SEC,
        "default_desktop_model": DEFAULT_DESKTOP_MODEL,
        "default_api_model": DEFAULT_API_MODEL,
        "updated_at": _now_iso(),
    }


def _load_config_unlocked(state_root: Path) -> dict[str, Any]:
    cfg = _default_config()
    cpath = _config_path(state_root)
    if cpath.is_file():
        with contextlib.suppress(Exception):
            raw = json.loads(cpath.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                cfg.update(raw)
    # Clamp concurrency defensively to [1, MAX_CONCURRENCY]
    conc = cfg.get("concurrency")
    if conc is None:
        conc = cfg.get("default_concurrency", DEFAULT_CONCURRENCY)
    try:
        conc_int = int(conc)
    except (TypeError, ValueError):
        conc_int = DEFAULT_CONCURRENCY
    conc_int = max(MIN_CONCURRENCY, min(MAX_CONCURRENCY, conc_int))
    cfg["concurrency"] = conc_int
    cfg["default_concurrency"] = conc_int
    cfg["max_concurrency"] = MAX_CONCURRENCY
    cfg["stagger_sec"] = _coerce_finite_float(cfg.get("stagger_sec"), DEFAULT_STAGGER_SEC, min_val=0.0)
    cfg["desktop_wait_slice_sec"] = _coerce_finite_float(
        cfg.get("desktop_wait_slice_sec"),
        DEFAULT_DESKTOP_WAIT_SLICE_SEC,
        min_val=1.0,
        max_val=180.0,
    )
    raw_mr = cfg.get("max_rework", DEFAULT_MAX_REWORK)
    try:
        mr_int = DEFAULT_MAX_REWORK if isinstance(raw_mr, bool) else int(raw_mr)
    except (TypeError, ValueError):
        mr_int = DEFAULT_MAX_REWORK
    cfg["max_rework"] = max(0, min(MAX_REWORK_CAP, mr_int))
    cfg["qc_timeout_sec"] = _coerce_finite_float(
        cfg.get("qc_timeout_sec"),
        DEFAULT_QC_TIMEOUT_SEC,
        min_val=5.0,
        max_val=600.0,
    )
    cfg["api_timeout_sec"] = _coerce_finite_float(
        cfg.get("api_timeout_sec"),
        DEFAULT_API_TIMEOUT_SEC,
        min_val=5.0,
        max_val=600.0,
    )
    cfg["schema"] = FACTORY_CONFIG_SCHEMA
    return cfg


def _save_config_unlocked(state_root: Path, cfg: dict[str, Any]) -> None:
    cfg["schema"] = FACTORY_CONFIG_SCHEMA
    cfg["updated_at"] = _now_iso()
    dispatcher.atomic_write_json(_config_path(state_root), cfg)


def get_config(*, state_root: str | Path | None = None) -> dict[str, Any]:
    st_root = get_state_root(state_root)
    with _factory_lock(st_root):
        cfg = _load_config_unlocked(st_root)
    return {"ok": True, "action": "config", "config": cfg, "config_path": str(_config_path(st_root))}


def update_config(
    *,
    concurrency: int | None = None,
    stagger_sec: float | None = None,
    desktop_wait_slice_sec: float | None = None,
    max_rework: int | None = None,
    qc_timeout_sec: float | None = None,
    api_timeout_sec: float | None = None,
    default_desktop_model: str | None = None,
    default_api_model: str | None = None,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
    refresh_dashboard: bool = True,
) -> dict[str, Any]:
    if concurrency is not None:
        if isinstance(concurrency, bool) or not isinstance(concurrency, int):
            raise ValueError(f"并发上限 (concurrency) 必须为整数，实际收到 {concurrency!r}")
        if concurrency < MIN_CONCURRENCY or concurrency > MAX_CONCURRENCY:
            raise ValueError(
                f"并发上限 (concurrency) 必须在 {MIN_CONCURRENCY}..{MAX_CONCURRENCY} 之间（推荐 2..3，硬上限 4），实际收到 {concurrency}"
            )
    if stagger_sec is not None:
        stagger_sec = _validate_finite_float(
            stagger_sec,
            name="错峰启动间隔 (stagger_sec)",
            min_val=0.0,
        )
    if desktop_wait_slice_sec is not None:
        desktop_wait_slice_sec = _validate_finite_float(
            desktop_wait_slice_sec,
            name="桌面端单轮等待切片 (desktop_wait_slice_sec)",
            min_val=1.0,
            max_val=180.0,
        )
    if max_rework is not None:
        if isinstance(max_rework, bool) or not isinstance(max_rework, int) or not (0 <= max_rework <= MAX_REWORK_CAP):
            raise ValueError(f"最大自动返工轮次 (max_rework) 必须在 0..{MAX_REWORK_CAP} 之间，实际收到 {max_rework!r}")
    if qc_timeout_sec is not None:
        qc_timeout_sec = _validate_finite_float(
            qc_timeout_sec,
            name="质检超时 (qc_timeout_sec)",
            min_val=5.0,
            max_val=600.0,
        )
    if api_timeout_sec is not None:
        api_timeout_sec = _validate_finite_float(
            api_timeout_sec,
            name="接口池超时 (api_timeout_sec)",
            min_val=5.0,
            max_val=600.0,
        )

    st_root = get_state_root(state_root)
    with _factory_lock(st_root):
        cfg = _load_config_unlocked(st_root)
        if concurrency is not None:
            cfg["concurrency"] = int(concurrency)
            cfg["default_concurrency"] = int(concurrency)
        if stagger_sec is not None:
            cfg["stagger_sec"] = round(float(stagger_sec), 3)
        if desktop_wait_slice_sec is not None:
            cfg["desktop_wait_slice_sec"] = round(float(desktop_wait_slice_sec), 3)
        if max_rework is not None:
            cfg["max_rework"] = int(max_rework)
        if qc_timeout_sec is not None:
            cfg["qc_timeout_sec"] = round(float(qc_timeout_sec), 3)
        if api_timeout_sec is not None:
            cfg["api_timeout_sec"] = round(float(api_timeout_sec), 3)
        if default_desktop_model is not None and str(default_desktop_model).strip():
            cfg["default_desktop_model"] = str(default_desktop_model).strip()
        if default_api_model is not None and str(default_api_model).strip():
            cfg["default_api_model"] = str(default_api_model).strip()
        _save_config_unlocked(st_root, cfg)

    if refresh_dashboard:
        _safe_refresh_dashboard(state_root=st_root, slots_root=slots_root, check_api=False)

    return {
        "ok": True,
        "action": "config",
        "config": cfg,
        "config_path": str(_config_path(st_root)),
    }


def _load_queue_unlocked(state_root: Path) -> dict[str, Any]:
    qpath = _queue_path(state_root)
    if qpath.is_file():
        with contextlib.suppress(Exception):
            raw = json.loads(qpath.read_text(encoding="utf-8"))
            if isinstance(raw, dict) and isinstance(raw.get("tasks"), list):
                raw.setdefault("schema", FACTORY_QUEUE_SCHEMA)
                raw.setdefault("last_desktop_launch_epoch", 0.0)
                return raw
    return {
        "schema": FACTORY_QUEUE_SCHEMA,
        "updated_at": _now_iso(),
        "last_desktop_launch_epoch": 0.0,
        "tasks": [],
    }


def _save_queue_unlocked(state_root: Path, queue: dict[str, Any]) -> None:
    queue["schema"] = FACTORY_QUEUE_SCHEMA
    queue["updated_at"] = _now_iso()
    dispatcher.atomic_write_json(_queue_path(state_root), queue)


def _find_task_in_queue(queue: dict[str, Any], task_id: str) -> dict[str, Any] | None:
    tid = str(task_id or "").strip()
    for t in queue.get("tasks") or []:
        if isinstance(t, dict) and str(t.get("task_id") or "") == tid:
            return t
    return None


def _safe_refresh_dashboard(
    *,
    state_root: Path | None = None,
    slots_root: str | Path | None = None,
    check_api: bool = False,
    api_status_override: dict[str, Any] | None = None,
) -> dict[str, Any] | None:
    _assert_factory_lock_not_held("dashboard_renderer.refresh_state")
    try:
        dash_dir = (state_root / "dashboard") if state_root is not None else None
        return dashboard_renderer.refresh_state(
            dashboard_dir=dash_dir,
            slots_root=slots_root,
            state_root=state_root,
            check_api=check_api,
            api_status_override=api_status_override,
        )
    except Exception:
        return None


def _public_task_view(task: dict[str, Any]) -> dict[str, Any]:
    """Redacted task view (omits raw prompt & large response body)."""
    return {
        "task_id": task.get("task_id"),
        "title": task.get("title"),
        "status": task.get("status"),
        "engine": task.get("selected_engine") or task.get("engine") or "auto",
        "requested_engine": task.get("engine") or "auto",
        "engine_reason": task.get("engine_reason"),
        "kind": task.get("kind"),
        "model": task.get("model"),
        "agent": task.get("agent"),
        "slot_id": task.get("slot_id"),
        "slot_mode": task.get("slot_mode"),
        "git_strategy": task.get("git_strategy"),
        "lease_id": task.get("lease_id"),
        "folder": task.get("folder"),
        "work_dir": task.get("work_dir"),
        "branch": task.get("branch"),
        "job_id": task.get("job_id"),
        "conv_id": task.get("conv_id"),
        "interaction_id": task.get("interaction_id"),
        "approval_prompt": task.get("approval_prompt"),
        "approval_buttons": task.get("approval_buttons") or [],
        "qc": task.get("qc"),
        "qc_result": task.get("qc_result"),
        "rework_count": task.get("rework_count", 0),
        "max_rework": task.get("max_rework", DEFAULT_MAX_REWORK),
        "archive_dir": task.get("archive_dir"),
        "deliverables": task.get("deliverables") or [],
        "saved_to": task.get("saved_to"),
        "preview_url": task.get("preview_url"),
        "error": task.get("error"),
        "error_code": task.get("error_code"),
        "created_at": task.get("created_at"),
        "started_at": task.get("started_at"),
        "updated_at": task.get("updated_at"),
        "completed_at": task.get("completed_at"),
        "duration_sec": task.get("duration_sec"),
    }


def _normalize_qc_spec(raw_qc: Any, *, default_type: str = "none") -> dict[str, Any]:
    if raw_qc is None:
        return {"type": default_type, "max_a_hits": DEFAULT_MAX_A_HITS, "max_b_hits": DEFAULT_MAX_B_HITS}
    if isinstance(raw_qc, str):
        qtype = raw_qc.strip().lower() or default_type
        if qtype not in VALID_QC_TYPES:
            raise ValueError(f"不支持的质检类型 (qc.type): {raw_qc!r}，可选: code_test / html_check / ai_tone / none")
        return {"type": qtype, "max_a_hits": DEFAULT_MAX_A_HITS, "max_b_hits": DEFAULT_MAX_B_HITS}
    if not isinstance(raw_qc, dict):
        raise ValueError(f"质检配置 (qc) 必须为对象或字符串，实际收到 {type(raw_qc).__name__}")
    qtype = str(raw_qc.get("type") or default_type).strip().lower() or "none"
    if qtype not in VALID_QC_TYPES:
        raise ValueError(f"不支持的质检类型 (qc.type): {qtype!r}，可选: code_test / html_check / ai_tone / none")
    max_a = raw_qc.get("max_a_hits", DEFAULT_MAX_A_HITS)
    max_b = raw_qc.get("max_b_hits", DEFAULT_MAX_B_HITS)
    if isinstance(max_a, bool) or not isinstance(max_a, int) or max_a < 0:
        raise ValueError(f"qc.max_a_hits 必须为非负整数，实际收到 {max_a!r}")
    if isinstance(max_b, bool) or not isinstance(max_b, int) or max_b < 0:
        raise ValueError(f"qc.max_b_hits 必须为非负整数，实际收到 {max_b!r}")
    spec: dict[str, Any] = {
        "type": qtype,
        "max_a_hits": max_a,
        "max_b_hits": max_b,
    }
    if raw_qc.get("command") is not None:
        spec["command"] = raw_qc["command"]
    if raw_qc.get("timeout_sec") is not None:
        spec["timeout_sec"] = round(
            _validate_finite_float(
                raw_qc["timeout_sec"],
                name="qc.timeout_sec",
                min_val=5.0,
                max_val=600.0,
            ),
            3,
        )
    if raw_qc.get("target_file") is not None and str(raw_qc["target_file"]).strip():
        spec["target_file"] = str(raw_qc["target_file"]).strip()
    if raw_qc.get("detect_py") is not None and str(raw_qc["detect_py"]).strip():
        spec["detect_py"] = str(raw_qc["detect_py"]).strip()
    return spec


def _normalize_enqueue_item(raw: Any, cfg: dict[str, Any], existing_ids: set[str]) -> dict[str, Any]:
    if isinstance(raw, str):
        item: dict[str, Any] = {"prompt": raw}
    elif isinstance(raw, dict):
        item = dict(raw)
    else:
        raise ValueError(f"任务条目必须为 JSON 对象或提示词字符串，实际收到 {type(raw).__name__}")

    prompt = str(item.get("prompt") or "").strip()
    if not prompt:
        raise ValueError("入队任务必须包含非空提示词 (prompt)")

    raw_tid = str(item.get("task_id") or "").strip()
    if raw_tid:
        raw_tid = _validate_task_id(raw_tid)
        if raw_tid in existing_ids:
            raise ValueError(f"任务编号 (task_id) 已存在于队列中: {raw_tid!r}")
        task_id = raw_tid
    else:
        while True:
            cand = f"ftask-{datetime.now().strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:6]}"
            if cand not in existing_ids:
                task_id = cand
                break
    existing_ids.add(task_id)

    title = str(item.get("title") or task_id).strip() or task_id

    engine = str(item.get("engine") or "auto").strip().lower() or "auto"
    if engine not in VALID_ENGINES:
        raise ValueError(f"不支持的执行引擎 (engine): {engine!r}，可选: auto / desktop / api")

    source_repo = str(item.get("source_repo") or "").strip() or None
    if source_repo:
        dispatcher.validate_mount_folder_path(source_repo)

    raw_slot_mode = item.get("slot_mode")
    slot_mode: str | None = None
    if raw_slot_mode is not None and str(raw_slot_mode).strip():
        slot_mode = str(raw_slot_mode).strip().lower()
        if slot_mode not in VALID_SLOT_MODES:
            raise ValueError(f"不支持的槽位模式 (slot_mode): {slot_mode!r}，可选: git / pack / none")
    elif source_repo:
        slot_mode = "git"

    preferred_slot = str(item.get("slot_id") or item.get("preferred_slot") or item.get("slot") or "").strip() or None
    if preferred_slot:
        preferred_slot = slot_manager._validate_slot_id(preferred_slot)

    git_strategy = str(item.get("git_strategy") or DEFAULT_GIT_STRATEGY).strip().lower() or DEFAULT_GIT_STRATEGY
    if git_strategy not in ("worktree", "clone"):
        raise ValueError(f"不支持的 Git 隔离策略 (git_strategy): {git_strategy!r}，可选: worktree / clone")

    base_ref = str(item.get("base_ref") or "HEAD").strip() or "HEAD"
    if slot_mode == "git":
        slot_manager._validate_base_ref(base_ref)
    branch_name = str(item.get("branch") or item.get("branch_name") or "").strip() or None
    if branch_name:
        branch_name = slot_manager._validate_branch_name(branch_name)

    output_file = str(item.get("output_file") or "").strip() or None
    if output_file:
        dispatcher.validate_output_file_path(output_file)

    input_files = item.get("input_files")
    if input_files is None:
        norm_inputs: list[str] = []
    elif isinstance(input_files, list):
        norm_inputs = [str(x).strip() for x in input_files if str(x).strip()]
    else:
        raise ValueError(f"input_files 必须为路径列表，实际收到 {type(input_files).__name__}")

    expected_outputs = item.get("expected_outputs")
    if expected_outputs is None:
        norm_expected: list[str] = []
    elif isinstance(expected_outputs, list):
        norm_expected = [str(x).strip() for x in expected_outputs if str(x).strip()]
    else:
        raise ValueError(f"expected_outputs 必须为列表，实际收到 {type(expected_outputs).__name__}")

    max_rework_raw = item.get("max_rework")
    if max_rework_raw is None:
        max_rework = int(cfg.get("max_rework", DEFAULT_MAX_REWORK))
    else:
        if isinstance(max_rework_raw, bool) or not isinstance(max_rework_raw, int) or not (0 <= max_rework_raw <= MAX_REWORK_CAP):
            raise ValueError(f"max_rework 必须为 0..{MAX_REWORK_CAP} 的整数，实际收到 {max_rework_raw!r}")
        max_rework = int(max_rework_raw)

    slot_ttl_raw = item.get("slot_ttl_sec", item.get("ttl_sec", DEFAULT_SLOT_TTL_SEC))
    if isinstance(slot_ttl_raw, bool) or not isinstance(slot_ttl_raw, int) or slot_ttl_raw < 1:
        raise ValueError(f"slot_ttl_sec 必须为正整数，实际收到 {slot_ttl_raw!r}")

    default_qc_type = "code_test" if slot_mode == "git" else "none"
    qc_spec = _normalize_qc_spec(item.get("qc"), default_type=default_qc_type)

    desktop_mode = str(item.get("desktop_mode") or "task").strip().lower() or "task"
    if desktop_mode not in ("task", "ask", "current"):
        raise ValueError(f"desktop_mode 必须为 task / ask / current，实际收到 {desktop_mode!r}")

    now_ep = time.time()
    now_str = _epoch_to_iso(now_ep)

    return {
        "task_id": task_id,
        "title": title,
        "prompt": prompt,
        "system": str(item["system"]) if item.get("system") is not None else None,
        "status": "queued",
        "engine": engine,
        "selected_engine": None,
        "engine_reason": None,
        "kind": str(item.get("kind") or item.get("task_kind") or "").strip().lower() or None,
        "command": str(item.get("command") or "").strip().lower() or None,
        "model": str(item.get("model") or "").strip() or None,
        "agent": str(item.get("agent") or "").strip() or None,
        "desktop_mode": desktop_mode,
        "slot_mode": slot_mode,
        "preferred_slot": preferred_slot,
        "slot_id": None,
        "lease_id": None,
        "folder": str(item.get("folder") or item.get("workspace_dir") or "").strip() or None,
        "work_dir": None,
        "source_repo": source_repo,
        "base_ref": base_ref,
        "branch": branch_name,
        "git_strategy": git_strategy,
        "brief_md": str(item["brief_md"]) if item.get("brief_md") is not None else (str(item["brief"]) if item.get("brief") is not None else None),
        "brief_file": str(item["brief_file"]).strip() if item.get("brief_file") else None,
        "input_files": norm_inputs,
        "expected_outputs": norm_expected,
        "output_file": output_file,
        "saved_to": None,
        "slot_ttl_sec": int(slot_ttl_raw),
        "raw_prompt_passthrough": bool(item.get("raw_prompt_passthrough", False)),
        "local_write": bool(item.get("local_write", False)),
        "job_id": None,
        "conv_id": None,
        "interaction_id": None,
        "approval_prompt": None,
        "approval_buttons": [],
        "qc": qc_spec,
        "qc_result": None,
        "qc_history": [],
        "rework_count": 0,
        "max_rework": max_rework,
        "rework_prompts": [],
        "last_response_text": None,
        "harvest": None,
        "archive_dir": None,
        "deliverables": [],
        "preview_url": str(item.get("preview_url") or "").strip() or None,
        "error": None,
        "error_code": None,
        "created_at": now_str,
        "created_epoch": now_ep,
        "started_at": None,
        "started_epoch": None,
        "updated_at": now_str,
        "completed_at": None,
        "duration_sec": None,
    }


def enqueue_tasks(
    tasks: list[dict[str, Any] | str],
    *,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
    refresh_dashboard: bool = True,
) -> dict[str, Any]:
    if not isinstance(tasks, list) or not tasks:
        raise ValueError("入队参数 (tasks) 必须为非空列表")

    st_root = get_state_root(state_root)
    added_views: list[dict[str, Any]] = []

    with _factory_lock(st_root):
        cfg = _load_config_unlocked(st_root)
        queue = _load_queue_unlocked(st_root)
        existing_ids = {str(t.get("task_id") or "") for t in queue["tasks"] if isinstance(t, dict)}
        new_records: list[dict[str, Any]] = []
        for raw in tasks:
            rec = _normalize_enqueue_item(raw, cfg, existing_ids)
            new_records.append(rec)
        queue["tasks"].extend(new_records)
        _save_queue_unlocked(st_root, queue)
        for rec in new_records:
            _append_task_log(
                st_root,
                rec["task_id"],
                "enqueued",
                status="queued",
                detail={
                    "title": rec["title"],
                    "engine": rec["engine"],
                    "slot_mode": rec["slot_mode"],
                    "qc_type": rec["qc"]["type"],
                    "max_rework": rec["max_rework"],
                },
            )
            added_views.append(_public_task_view(rec))

    if refresh_dashboard:
        _safe_refresh_dashboard(state_root=st_root, slots_root=slots_root, check_api=False)

    return {
        "ok": True,
        "action": "enqueue",
        "enqueued_count": len(added_views),
        "task_ids": [v["task_id"] for v in added_views],
        "tasks": added_views,
    }


def _invoke_dispatcher(
    args: list[str],
    *,
    stdin_text: str | None = None,
    timeout_sec: float = 180.0,
    state_root: Path | None = None,
    slots_root: Path | None = None,
) -> dict[str, Any]:
    """Invoke `scripts/dispatcher.py` as an isolated subprocess OUTSIDE `factory.lock`."""
    _assert_factory_lock_not_held(f"dispatcher.py {' '.join(args[:2])}")
    env = os.environ.copy()
    if state_root is not None:
        env["GEMINI_DESKTOP_DISPATCH_HOME"] = str(state_root)
    if slots_root is not None:
        env["GEMINI_SLOTS_ROOT"] = str(slots_root)
    cmd = [sys.executable, str(DISPATCHER_SCRIPT), *args]
    try:
        proc = subprocess.run(
            cmd,
            input=stdin_text,
            stdin=subprocess.DEVNULL if stdin_text is None else None,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=float(timeout_sec),
            env=env,
            check=False,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if IS_WINDOWS else 0,
        )
    except subprocess.TimeoutExpired:
        return {
            "ok": False,
            "status": "failed",
            "error": f"调用桌面端调度器 (dispatcher.py) 超时 ({timeout_sec:.0f}s)",
            "error_code": "dispatcher_timeout",
        }
    except OSError as exc:
        return {
            "ok": False,
            "status": "failed",
            "error": _sanitize_text(f"启动桌面端调度器 (dispatcher.py) 失败: {exc}", 300),
            "error_code": "dispatcher_os_error",
        }

    parsed: dict[str, Any] | None = None
    raw_out = (proc.stdout or "").strip()
    if raw_out:
        with contextlib.suppress(json.JSONDecodeError):
            obj = json.loads(raw_out)
            if isinstance(obj, dict):
                parsed = obj
    if parsed is not None:
        if proc.returncode != 0 and "ok" not in parsed:
            parsed["ok"] = False
        return parsed

    err_msg = _sanitize_text(proc.stderr or raw_out or f"dispatcher.py 非零退出 (exit={proc.returncode})")
    return {
        "ok": False,
        "status": "failed",
        "error": err_msg,
        "error_code": f"dispatcher_exit_{proc.returncode}",
    }


# ---------------------------------------------------------------------------
# Local QC Hooks (`code_test`, `html_check`, `ai_tone`, `none`)
# ---------------------------------------------------------------------------


def _detect_code_test_command(work_dir: Path) -> list[str] | None:
    tests_dir = work_dir / "tests"
    if tests_dir.is_dir() and any(tests_dir.rglob("*.py")):
        return [sys.executable, "-B", "-m", "unittest", "discover", "-s", "tests", "-v"]
    if any(work_dir.glob("test_*.py")):
        return [sys.executable, "-B", "-m", "unittest", "discover", "-s", ".", "-p", "test_*.py", "-v"]
    pytest_bin = shutil.which("pytest")
    if pytest_bin and (
        (work_dir / "pytest.ini").is_file()
        or (work_dir / "pyproject.toml").is_file()
        or any(work_dir.rglob("test_*.py"))
    ):
        return [pytest_bin, "-q"]
    pkg_json = work_dir / "package.json"
    if pkg_json.is_file():
        with contextlib.suppress(Exception):
            pkg = json.loads(pkg_json.read_text(encoding="utf-8"))
            scripts = pkg.get("scripts") if isinstance(pkg, dict) else None
            if isinstance(scripts, dict) and scripts.get("test"):
                npm_bin = shutil.which("npm")
                if npm_bin:
                    return [npm_bin, "test"]
    return None


def _run_qc_code_test(
    task: dict[str, Any],
    work_dir: Path | None,
    *,
    default_timeout_sec: float = DEFAULT_QC_TIMEOUT_SEC,
) -> dict[str, Any]:
    t0 = time.monotonic()
    qc = task.get("qc") if isinstance(task.get("qc"), dict) else {}
    wd = work_dir
    if wd is None and task.get("work_dir"):
        wd = Path(str(task["work_dir"]))
    if wd is None and task.get("source_repo"):
        wd = Path(str(task["source_repo"]))
    if wd is None or not wd.is_dir():
        return {
            "type": "code_test",
            "passed": False,
            "skipped": False,
            "reason": "missing_work_dir",
            "summary": f"工作目录不存在，无法运行代码测试: {wd}",
            "returncode": None,
            "duration_sec": round(time.monotonic() - t0, 3),
            "output_tail": "",
            "checked_at": _now_iso(),
        }

    raw_qc_timeout = qc.get("timeout_sec")
    fallback_timeout = _coerce_finite_float(
        default_timeout_sec,
        DEFAULT_QC_TIMEOUT_SEC,
        min_val=0.05,
        max_val=600.0,
    )
    timeout_sec = (
        _coerce_finite_float(raw_qc_timeout, fallback_timeout, min_val=0.05, max_val=600.0)
        if raw_qc_timeout is not None
        else fallback_timeout
    )
    raw_cmd = qc.get("command")
    use_shell = False
    if isinstance(raw_cmd, list) and raw_cmd:
        cmd: Any = [str(c) for c in raw_cmd]
        cmd_display = " ".join(cmd)
    elif isinstance(raw_cmd, str) and raw_cmd.strip():
        cmd = raw_cmd.strip()
        cmd_display = cmd
        use_shell = True
    else:
        detected = _detect_code_test_command(wd)
        if not detected:
            return {
                "type": "code_test",
                "passed": False,
                "skipped": False,
                "reason": "no_test_command_detected",
                "summary": "未检测到可执行测试命令（tests / pytest / npm test）",
                "returncode": None,
                "duration_sec": round(time.monotonic() - t0, 3),
                "output_tail": "",
                "checked_at": _now_iso(),
            }
        cmd = detected
        cmd_display = " ".join(detected)

    env = os.environ.copy()
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    existing_py = env.get("PYTHONPATH", "")
    env["PYTHONPATH"] = f"{wd}{os.pathsep}{existing_py}" if existing_py else str(wd)

    popen_kwargs: dict[str, Any] = {
        "shell": use_shell,
        "cwd": str(wd),
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.PIPE,
        "stderr": subprocess.PIPE,
        "text": True,
        "encoding": "utf-8",
        "errors": "replace",
        "env": env,
    }
    if IS_WINDOWS:
        popen_kwargs["creationflags"] = (
            getattr(subprocess, "CREATE_NO_WINDOW", 0)
            | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        )
    else:
        popen_kwargs["start_new_session"] = True

    proc: subprocess.Popen[str] | None = None
    try:
        proc = subprocess.Popen(cmd, **popen_kwargs)
        stdout_txt, stderr_txt = proc.communicate(timeout=timeout_sec)
        returncode = int(proc.returncode or 0)
    except subprocess.TimeoutExpired as exc:
        dur = round(time.monotonic() - t0, 3)
        raw_out = _coerce_text(exc.stdout)
        raw_err = _coerce_text(exc.stderr)
        if proc is not None:
            _terminate_process_tree(proc)
            try:
                tail_out, tail_err = proc.communicate(timeout=2.0)
                tail_out_s = _coerce_text(tail_out)
                tail_err_s = _coerce_text(tail_err)
                if tail_out_s:
                    raw_out = (
                        tail_out_s
                        if (not raw_out or tail_out_s.startswith(raw_out))
                        else (raw_out + tail_out_s)
                    )
                if tail_err_s:
                    raw_err = (
                        tail_err_s
                        if (not raw_err or tail_err_s.startswith(raw_err))
                        else (raw_err + tail_err_s)
                    )
            except Exception:
                with contextlib.suppress(Exception):
                    proc.kill()
                with contextlib.suppress(Exception):
                    proc.wait(timeout=1.0)
            finally:
                for pipe in (proc.stdout, proc.stderr):
                    if pipe is not None:
                        with contextlib.suppress(Exception):
                            pipe.close()
        partial = (raw_out + ("\n" + raw_err if raw_err else "")).strip()
        return {
            "type": "code_test",
            "passed": False,
            "skipped": False,
            "reason": "timeout",
            "summary": f"代码测试超时 ({timeout_sec:.0f}s): {cmd_display[:60]}",
            "command": cmd_display,
            "returncode": -1,
            "duration_sec": dur,
            "output_tail": _sanitize_text(partial[-4000:], max_len=4000),
            "checked_at": _now_iso(),
        }
    except OSError as exc:
        dur = round(time.monotonic() - t0, 3)
        return {
            "type": "code_test",
            "passed": False,
            "skipped": False,
            "reason": "qc_exec_error",
            "summary": _sanitize_text(f"启动代码测试命令失败: {exc}", 160),
            "command": cmd_display,
            "returncode": None,
            "duration_sec": dur,
            "output_tail": _sanitize_text(str(exc), max_len=4000),
            "checked_at": _now_iso(),
        }

    dur = round(time.monotonic() - t0, 3)
    out_s = _coerce_text(stdout_txt)
    err_s = _coerce_text(stderr_txt)
    combined = (out_s + ("\n" + err_s if err_s else "")).strip()
    output_tail = combined[-4000:] if len(combined) > 4000 else combined
    passed = returncode == 0
    if passed:
        summary = f"测试通过 (exit=0, {dur}s)"
    else:
        last_line = ""
        for line in reversed(output_tail.splitlines()):
            s = line.strip()
            if s:
                last_line = s[:90]
                break
        summary = f"测试失败 (exit={returncode}, {dur}s)" + (f": {last_line}" if last_line else "")

    return {
        "type": "code_test",
        "passed": passed,
        "skipped": False,
        "reason": None if passed else f"exit_{returncode}",
        "summary": summary[:160],
        "command": cmd_display,
        "returncode": returncode,
        "duration_sec": dur,
        "output_tail": _sanitize_text(output_tail, max_len=4000),
        "checked_at": _now_iso(),
    }


def _collect_qc_allowed_roots(
    work_dir: Path | None,
    harvested: dict[str, Any] | None,
) -> list[Path]:
    roots: list[Path] = []
    seen: set[Path] = set()
    for cand in (
        work_dir,
        Path(str(harvested["harvest_outputs_dir"])) if isinstance(harvested, dict) and harvested.get("harvest_outputs_dir") else None,
        Path(str(harvested["export_dir"])) if isinstance(harvested, dict) and harvested.get("export_dir") else None,
    ):
        if cand is not None:
            rp = cand.expanduser().resolve()
            if rp not in seen:
                seen.add(rp)
                roots.append(rp)
    return roots


def _has_symlink_component(path_obj: Path, *, stop_at: Path | None = None) -> bool:
    """Checks whether `path_obj` or any parent component down from `stop_at` is a symlink/junction."""
    if dispatcher._is_link_or_junction(path_obj):
        return True
    if stop_at is None:
        return False
    stop_res = stop_at.resolve()
    cur = path_obj
    for _ in range(64):
        if cur == stop_res or cur.parent == cur:
            break
        if dispatcher._is_link_or_junction(cur):
            return True
        cur = cur.parent
    return False


def _resolve_target_path_checked(
    raw_target: str,
    work_dir: Path | None,
    allowed_roots: list[Path],
) -> tuple[Path | None, str | None]:
    """Resolves `qc.target_file` safely: blocks sensitive paths, symlinks, and escapes outside `allowed_roots`."""
    raw = str(raw_target or "").strip()
    if not raw or "\x00" in raw:
        return None, "invalid_target_path"
    if dispatcher._is_windows_unc_or_device_path(raw):
        return None, "unsafe_target_path"
    if dispatcher._is_sensitive_path(raw):
        return None, "sensitive_target_path"

    p = Path(raw).expanduser()
    if p.is_absolute():
        cand_raw = p
    elif work_dir is not None:
        wd_res = work_dir.resolve()
        cand_out = wd_res / "outputs" / p
        cand_wd = wd_res / p
        cand_raw = cand_out if (cand_out.exists() or cand_out.is_symlink()) else cand_wd
    else:
        cand_raw = p

    if dispatcher._is_link_or_junction(cand_raw):
        return None, "symlink_target_path"
    if work_dir is not None and not p.is_absolute():
        if _has_symlink_component(cand_raw, stop_at=work_dir):
            return None, "symlink_target_path"

    try:
        resolved = cand_raw.resolve()
    except OSError:
        return None, "invalid_target_path"

    if dispatcher._is_sensitive_path(str(resolved)):
        return None, "sensitive_target_path"

    if allowed_roots:
        if not any(dispatcher._is_subpath(resolved, root) for root in allowed_roots):
            return None, "target_path_escape"
        for root in allowed_roots:
            if dispatcher._is_subpath(resolved, root):
                try:
                    rel_posix = resolved.relative_to(root).as_posix()
                except ValueError:
                    return None, "target_path_escape"
                if dispatcher._is_sensitive_path(rel_posix):
                    return None, "sensitive_target_path"
                break

    return resolved, None


def _check_discovered_qc_file(
    raw_file: Path,
    scan_root: Path | None,
    allowed_roots: list[Path],
) -> tuple[Path | None, str | None]:
    """Validates a discovered QC candidate file WITHOUT reading it."""
    if dispatcher._is_sensitive_path(str(raw_file)):
        return None, "sensitive_path"
    if dispatcher._is_link_or_junction(raw_file):
        return None, "symlink_path"
    if scan_root is not None and _has_symlink_component(raw_file, stop_at=scan_root):
        return None, "symlink_path"
    try:
        resolved = raw_file.resolve()
    except OSError:
        return None, "unresolvable_path"
    if dispatcher._is_sensitive_path(str(resolved)):
        return None, "sensitive_path"
    if scan_root is not None:
        sr = scan_root.resolve()
        if not dispatcher._is_subpath(resolved, sr):
            return None, "path_escape"
        rel_p = resolved.relative_to(sr).as_posix()
        if dispatcher._is_sensitive_path(rel_p):
            return None, "sensitive_path"
    elif allowed_roots:
        if not any(dispatcher._is_subpath(resolved, r) for r in allowed_roots):
            return None, "path_escape"
    return resolved, None


def _discover_html_files(
    task: dict[str, Any],
    work_dir: Path | None,
    harvested: dict[str, Any] | None,
) -> tuple[list[Path], list[dict[str, Any]]]:
    qc = task.get("qc") if isinstance(task.get("qc"), dict) else {}
    allowed_roots = _collect_qc_allowed_roots(work_dir, harvested)
    found: list[Path] = []
    issues: list[dict[str, Any]] = []
    seen: set[Path] = set()

    def _try_add(raw_p: Path, scan_root: Path | None, *, rule_name: str = "unsafe_html_path") -> None:
        checked, err = _check_discovered_qc_file(raw_p, scan_root, allowed_roots)
        if err is not None:
            issues.append(
                {
                    "file": raw_p.name,
                    "rule": rule_name,
                    "detail": f"安全拦截：拒绝读取越界路径、符号链接或敏感文件 ({err})",
                }
            )
            return
        if checked is not None and checked.is_file() and checked not in seen:
            seen.add(checked)
            found.append(checked)

    if qc.get("target_file"):
        raw_t = str(qc["target_file"])
        tp, err = _resolve_target_path_checked(raw_t, work_dir, allowed_roots)
        if err is not None or tp is None:
            issues.append(
                {
                    "file": Path(raw_t).name or "(target_file)",
                    "rule": "unsafe_target_path",
                    "detail": f"安全拦截：qc.target_file 越界、为符号链接或命中敏感路径 ({err})，拒绝读取",
                }
            )
            return found, issues
        if tp.is_file():
            _try_add(tp, tp.parent, rule_name="unsafe_target_path")
        elif tp.is_dir():
            for dirpath, dirnames, filenames in os.walk(tp, followlinks=False):
                dp = Path(dirpath)
                safe_dirs: list[str] = []
                for d in sorted(dirnames):
                    if d in (".git", "node_modules", "__pycache__"):
                        continue
                    sub_d = dp / d
                    if dispatcher._is_link_or_junction(sub_d):
                        issues.append(
                            {
                                "file": d,
                                "rule": "unsafe_html_path",
                                "detail": f"安全拦截：目录内包含符号链接子目录 ({d})",
                            }
                        )
                        continue
                    safe_dirs.append(d)
                dirnames[:] = safe_dirs
                for fn in sorted(filenames):
                    if fn.lower().endswith((".html", ".htm")):
                        _try_add(dp / fn, tp, rule_name="unsafe_html_path")
        return found, issues

    if isinstance(harvested, dict):
        h_out = harvested.get("harvest_outputs_dir") or harvested.get("export_dir")
        if h_out and Path(str(h_out)).is_dir():
            h_root = Path(str(h_out)).resolve()
            for dirpath, dirnames, filenames in os.walk(h_root, followlinks=False):
                dp = Path(dirpath)
                dirnames[:] = [d for d in sorted(dirnames) if not dispatcher._is_link_or_junction(dp / d)]
                for fn in sorted(filenames):
                    if fn.lower().endswith((".html", ".htm")):
                        _try_add(dp / fn, h_root)

    if not found and not issues and work_dir is not None and work_dir.is_dir():
        outputs_dir = work_dir / "outputs"
        scan_root = (outputs_dir if outputs_dir.is_dir() else work_dir).resolve()
        for dirpath, dirnames, filenames in os.walk(scan_root, followlinks=False):
            dp = Path(dirpath)
            safe_dirs = []
            for d in sorted(dirnames):
                if d in (".git", "node_modules", "__pycache__"):
                    continue
                sub_d = dp / d
                if dispatcher._is_link_or_junction(sub_d):
                    issues.append(
                        {
                            "file": d,
                            "rule": "unsafe_html_path",
                            "detail": f"安全拦截：扫描目录包含符号链接子目录 ({d})",
                        }
                    )
                    continue
                safe_dirs.append(d)
            dirnames[:] = safe_dirs
            for fn in sorted(filenames):
                if fn.lower().endswith((".html", ".htm")):
                    _try_add(dp / fn, scan_root)

    for key in ("saved_to", "output_file"):
        val = task.get(key)
        if val and str(val).lower().endswith((".html", ".htm")):
            p = Path(str(val)).expanduser()
            if p.exists() or p.is_symlink():
                _try_add(p, None, rule_name="unsafe_target_path")

    return found, issues


def _validate_single_html_file(html_path: Path, *, node_bin: str | None) -> list[dict[str, Any]]:
    issues: list[dict[str, Any]] = []
    fname = html_path.name
    try:
        raw_bytes = html_path.read_bytes()
    except OSError as exc:
        return [{"file": fname, "rule": "read_error", "detail": str(exc)}]

    if not raw_bytes.strip():
        return [{"file": fname, "rule": "empty_file", "detail": "HTML 文件内容为空"}]

    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        return [{"file": fname, "rule": "invalid_utf8", "detail": f"非有效 UTF-8 编码: {exc}"}]

    lower = text.lower()
    if "<!doctype html" not in lower:
        issues.append({"file": fname, "rule": "missing_doctype", "detail": "缺少 <!DOCTYPE html> 声明"})
    if "<html" not in lower or "</html>" not in lower:
        issues.append({"file": fname, "rule": "missing_html_tags", "detail": "缺少完整的 <html>...</html> 根标签"})

    # Strip HTML comments before tag balance & script/reference scanning
    text_no_comments = _HTML_COMMENT_RE.sub("", text)

    # Strip matched non-self-closing <script>...</script> blocks so `<script>` inside JS strings
    # does not trigger false positives; any remaining open/close tag indicates real imbalance.
    scripts_stripped = _HTML_SCRIPT_BLOCK_RE.sub("", text_no_comments)
    leftover_script_opens = [
        m for m in _HTML_SCRIPT_OPEN_RE.finditer(scripts_stripped) if not m.group(0).rstrip().endswith("/>")
    ]
    leftover_script_closes = list(_HTML_SCRIPT_CLOSE_RE.finditer(scripts_stripped))
    scripts_balanced = len(leftover_script_opens) == 0 and len(leftover_script_closes) == 0
    if not scripts_balanced:
        issues.append(
            {
                "file": fname,
                "rule": "unbalanced_script_tags",
                "detail": (
                    f"<script> 标签不匹配（未闭合开始标签 {len(leftover_script_opens)} 个，"
                    f"多余结束标签 {len(leftover_script_closes)} 个）"
                ),
            }
        )

    styles_stripped = _HTML_STYLE_BLOCK_RE.sub("", text_no_comments)
    leftover_style_opens = [
        m for m in _HTML_STYLE_OPEN_RE.finditer(styles_stripped) if not m.group(0).rstrip().endswith("/>")
    ]
    leftover_style_closes = list(_HTML_STYLE_CLOSE_RE.finditer(styles_stripped))
    if len(leftover_style_opens) != 0 or len(leftover_style_closes) != 0:
        issues.append(
            {
                "file": fname,
                "rule": "unbalanced_style_tags",
                "detail": (
                    f"<style> 标签不匹配（未闭合开始标签 {len(leftover_style_opens)} 个，"
                    f"多余结束标签 {len(leftover_style_closes)} 个）"
                ),
            }
        )

    # Check dangling placeholders (`TODO`, `TBD`, `{{`)
    placeholder_hits: list[str] = []
    for lineno, line in enumerate(text.splitlines(), start=1):
        m = _HTML_PLACEHOLDER_RE.search(line)
        if m:
            placeholder_hits.append(f"L{lineno}:{m.group(0)} ({line.strip()[:50]})")
            if len(placeholder_hits) >= 5:
                break
    if placeholder_hits:
        issues.append(
            {
                "file": fname,
                "rule": "dangling_placeholder",
                "detail": "存在未替换占位符 (TODO/TBD/{{): " + "; ".join(placeholder_hits),
            }
        )

    # Check relative local src/href references (strip comments and script/style bodies first)
    html_only = _HTML_STYLE_BLOCK_RE.sub("", _HTML_SCRIPT_BLOCK_RE.sub("", text_no_comments))
    base_dir = html_path.parent.resolve()
    for m in _HTML_ATTR_URL_RE.finditer(html_only):
        raw_ref = (m.group(1) if m.group(1) is not None else m.group(2) or "").strip()
        if not raw_ref:
            continue
        low_ref = raw_ref.lower()
        if low_ref.startswith(
            ("http://", "https://", "//", "data:", "mailto:", "tel:", "javascript:", "#", "blob:", "file://", "?")
        ):
            continue
        # Strip query string and fragment, then percent-decode (`%2e%2e` traversal & `%20` spaces)
        rel_no_q = raw_ref.split("#", 1)[0].split("?", 1)[0].strip()
        rel_clean = urllib.parse.unquote(rel_no_q).strip()
        if not rel_clean:
            continue
        if "\x00" in rel_clean or "\\" in rel_clean or re.match(r"^[A-Za-z]:", rel_clean):
            issues.append(
                {
                    "file": fname,
                    "rule": "unsafe_local_ref",
                    "detail": f"相对引用包含非法或越界路径: {raw_ref}",
                }
            )
            continue
        if rel_clean.startswith("/"):
            if ".." in PurePosixPath(rel_clean).parts:
                issues.append(
                    {
                        "file": fname,
                        "rule": "unsafe_local_ref",
                        "detail": f"绝对路径引用包含越界父目录片段: {raw_ref}",
                    }
                )
            # Root-relative URL (e.g. /assets/...) cannot be checked reliably without webroot
            continue
        cand_raw = base_dir / rel_clean
        try:
            cand = cand_raw.resolve()
        except OSError:
            issues.append(
                {
                    "file": fname,
                    "rule": "unsafe_local_ref",
                    "detail": f"相对引用无法解析: {raw_ref}",
                }
            )
            continue
        if not dispatcher._is_subpath(cand, base_dir) or dispatcher._is_sensitive_path(str(cand)):
            issues.append(
                {
                    "file": fname,
                    "rule": "unsafe_local_ref",
                    "detail": f"相对引用越界逃逸输出目录或指向敏感路径: {raw_ref}",
                }
            )
            continue
        if not cand.exists():
            issues.append(
                {
                    "file": fname,
                    "rule": "missing_local_ref",
                    "detail": f"本地相对资源不存在: {raw_ref}",
                }
            )

    # Syntax-check inline <script> blocks via `node --check`
    if node_bin and scripts_balanced:
        for idx, blk in enumerate(_HTML_SCRIPT_BLOCK_RE.finditer(text_no_comments), start=1):
            attrs = blk.group(1) or ""
            body = blk.group(2) or ""
            if not body.strip():
                continue
            if _HTML_SRC_ATTR_RE.search(attrs):
                continue
            stype_m = _HTML_TYPE_ATTR_RE.search(attrs)
            stype = ""
            if stype_m:
                stype = (stype_m.group(1) or stype_m.group(2) or stype_m.group(3) or "").strip().lower()
            if stype in _NON_JS_SCRIPT_TYPES:
                continue
            suffix = ".mjs" if stype == "module" else ".js"
            tmp_js: Path | None = None
            try:
                with tempfile.NamedTemporaryFile(
                    mode="w", suffix=suffix, encoding="utf-8", delete=False
                ) as tf:
                    tf.write(body)
                    tmp_js = Path(tf.name)
                cp = subprocess.run(
                    [node_bin, "--check", str(tmp_js)],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=15.0,
                    check=False,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if IS_WINDOWS else 0,
                )
                if cp.returncode != 0:
                    err_lines = [ln.strip() for ln in (cp.stderr or cp.stdout or "").splitlines() if ln.strip()]
                    short_err = " | ".join(err_lines[:4])[:220]
                    issues.append(
                        {
                            "file": fname,
                            "rule": "inline_script_syntax",
                            "detail": f"第 {idx} 段内联 <script> JS 语法错误: {short_err}",
                        }
                    )
            except subprocess.TimeoutExpired:
                issues.append(
                    {
                        "file": fname,
                        "rule": "inline_script_syntax",
                        "detail": f"第 {idx} 段内联 <script> node --check 校验超时",
                    }
                )
            except OSError as exc:
                issues.append(
                    {
                        "file": fname,
                        "rule": "qc_exec_error",
                        "detail": _sanitize_text(f"第 {idx} 段内联 <script> 执行 node --check 失败: {exc}", 220),
                    }
                )
            finally:
                if tmp_js is not None:
                    tmp_js.unlink(missing_ok=True)

    return issues


def _run_qc_html_check(
    task: dict[str, Any],
    work_dir: Path | None,
    harvested: dict[str, Any] | None,
) -> dict[str, Any]:
    t0 = time.monotonic()
    html_files, security_issues = _discover_html_files(task, work_dir, harvested)
    temp_html: Path | None = None
    try:
        if not html_files and not security_issues and isinstance(task.get("last_response_text"), str):
            raw_resp = task["last_response_text"].strip()
            if "<html" in raw_resp.lower() or "<!doctype html" in raw_resp.lower():
                with tempfile.NamedTemporaryFile(
                    mode="w", suffix=".html", encoding="utf-8", delete=False
                ) as tf:
                    tf.write(raw_resp)
                    temp_html = Path(tf.name)
                html_files = [temp_html]

        if not html_files and not security_issues:
            return {
                "type": "html_check",
                "passed": False,
                "skipped": False,
                "reason": "no_html_files",
                "summary": "未找到可核查的 HTML 输出文件",
                "checked_files": [],
                "issues": [{"file": "(none)", "rule": "no_html_files", "detail": "未在产物目录中找到 .html 文件"}],
                "duration_sec": round(time.monotonic() - t0, 3),
                "checked_at": _now_iso(),
            }

        node_bin = shutil.which("node")
        all_issues: list[dict[str, Any]] = list(security_issues)
        for hf in html_files:
            all_issues.extend(_validate_single_html_file(hf, node_bin=node_bin))

        passed = len(all_issues) == 0
        dur = round(time.monotonic() - t0, 3)
        if passed:
            summary = f"HTML 核查通过（{len(html_files)} 个文件，{dur}s）"
            reason = None
        else:
            first_msg = all_issues[0]["detail"][:80]
            summary = f"HTML 核查未通过（{len(all_issues)} 处问题）：{first_msg}"
            if security_issues:
                reason = str(security_issues[0]["rule"])
            elif any(iss.get("rule") == "qc_exec_error" for iss in all_issues):
                reason = "qc_exec_error"
            else:
                reason = "html_validation_failed"

        return {
            "type": "html_check",
            "passed": passed,
            "skipped": False,
            "reason": reason,
            "summary": summary[:160],
            "checked_files": [str(p) for p in html_files],
            "node_checked": bool(node_bin),
            "issues": all_issues,
            "duration_sec": dur,
            "checked_at": _now_iso(),
        }
    finally:
        if temp_html is not None:
            temp_html.unlink(missing_ok=True)


def _scan_safe_md_dir(scan_root: Path, allowed_roots: list[Path], *, exclude_brief: bool = False) -> tuple[list[Path], str | None]:
    safe_files: list[Path] = []
    root_res = scan_root.resolve()
    for dirpath, dirnames, filenames in os.walk(root_res, followlinks=False):
        dp = Path(dirpath)
        safe_dirs: list[str] = []
        for d in sorted(dirnames):
            if d in (".git", "node_modules", "__pycache__"):
                continue
            if dispatcher._is_link_or_junction(dp / d):
                return [], "unsafe_target_path"
            safe_dirs.append(d)
        dirnames[:] = safe_dirs
        for fn in sorted(filenames):
            if not fn.lower().endswith((".md", ".txt")):
                continue
            if exclude_brief and fn.upper() == "BRIEF.MD":
                continue
            checked, err = _check_discovered_qc_file(dp / fn, root_res, allowed_roots)
            if err is not None:
                return [], "unsafe_target_path"
            if checked is not None and checked.is_file():
                safe_files.append(checked)
    return safe_files, None


def _discover_ai_tone_target(
    task: dict[str, Any],
    work_dir: Path | None,
    harvested: dict[str, Any] | None,
) -> tuple[Path | None, Path | None, dict[str, Any] | None]:
    """Returns `(target_path, temp_file_to_cleanup, security_error)` for `detect.py`."""
    qc = task.get("qc") if isinstance(task.get("qc"), dict) else {}
    allowed_roots = _collect_qc_allowed_roots(work_dir, harvested)

    if qc.get("target_file"):
        raw_t = str(qc["target_file"])
        tp, err = _resolve_target_path_checked(raw_t, work_dir, allowed_roots)
        if err is not None or tp is None:
            return (
                None,
                None,
                {
                    "reason": "unsafe_target_path",
                    "summary": f"安全拦截：ai_tone 目标路径越界、为符号链接或命中敏感路径 ({err})，拒绝读取",
                },
            )
        if tp.is_dir():
            md_files, dir_err = _scan_safe_md_dir(tp, allowed_roots)
            if dir_err:
                return (
                    None,
                    None,
                    {
                        "reason": "unsafe_target_path",
                        "summary": "安全拦截：ai_tone 目标目录内包含越界符号链接或敏感文件，拒绝读取",
                    },
                )
            if md_files:
                return tp, None, None
            return None, None, None
        if tp.is_file():
            return tp, None, None
        return None, None, None

    for key in ("saved_to", "output_file"):
        val = task.get(key)
        if val and str(val).lower().endswith((".md", ".txt")):
            p = Path(str(val)).expanduser()
            if p.exists() or p.is_symlink():
                checked, err = _check_discovered_qc_file(p, None, allowed_roots)
                if err is not None:
                    return (
                        None,
                        None,
                        {
                            "reason": "unsafe_target_path",
                            "summary": f"安全拦截：输出文稿路径不安全 ({err})，拒绝检测",
                        },
                    )
                if checked is not None and checked.is_file():
                    return checked, None, None

    if isinstance(harvested, dict):
        h_out = harvested.get("harvest_outputs_dir") or harvested.get("export_dir")
        if h_out and Path(str(h_out)).is_dir():
            md_files, dir_err = _scan_safe_md_dir(Path(str(h_out)), allowed_roots)
            if dir_err:
                return (
                    None,
                    None,
                    {"reason": "unsafe_target_path", "summary": "安全拦截：回收目录包含不安全符号链接或敏感文件"},
                )
            if len(md_files) == 1:
                return md_files[0], None, None
            if len(md_files) > 1:
                return Path(str(h_out)).resolve(), None, None

    if work_dir is not None and work_dir.is_dir():
        outputs_dir = work_dir / "outputs"
        if outputs_dir.is_dir():
            md_files, dir_err = _scan_safe_md_dir(outputs_dir, allowed_roots)
            if dir_err:
                return (
                    None,
                    None,
                    {"reason": "unsafe_target_path", "summary": "安全拦截：outputs 目录包含越界符号链接或敏感文件"},
                )
            if len(md_files) == 1:
                return md_files[0], None, None
            if len(md_files) > 1:
                return outputs_dir.resolve(), None, None
        else:
            md_files = []
            for f in sorted(work_dir.glob("*")):
                if not f.name.lower().endswith((".md", ".txt")) or f.name.upper() == "BRIEF.MD":
                    continue
                checked, err = _check_discovered_qc_file(f, work_dir, allowed_roots)
                if err is not None:
                    return (
                        None,
                        None,
                        {"reason": "unsafe_target_path", "summary": "安全拦截：工作目录包含越界符号链接或敏感文件"},
                    )
                if checked is not None and checked.is_file():
                    md_files.append(checked)
            if len(md_files) == 1:
                return md_files[0], None, None

    if isinstance(task.get("last_response_text"), str) and task["last_response_text"].strip():
        with tempfile.NamedTemporaryFile(mode="w", suffix=".md", encoding="utf-8", delete=False) as tf:
            tf.write(task["last_response_text"])
            tmp_md = Path(tf.name)
        return tmp_md, tmp_md, None

    return None, None, None


def _resolve_detect_py(qc: dict[str, Any]) -> Path:
    detect_py_raw = qc.get("detect_py") or os.environ.get("LIEFLAT_DETECT_PY", "").strip()
    if detect_py_raw:
        return Path(str(detect_py_raw)).expanduser().resolve()
    if DEFAULT_DETECT_PY.is_file():
        return DEFAULT_DETECT_PY
    if SECONDARY_DETECT_PY.is_file():
        return SECONDARY_DETECT_PY
    return DEFAULT_DETECT_PY


def _run_qc_ai_tone(
    task: dict[str, Any],
    work_dir: Path | None,
    harvested: dict[str, Any] | None,
) -> dict[str, Any]:
    t0 = time.monotonic()
    qc = task.get("qc") if isinstance(task.get("qc"), dict) else {}
    max_a_hits = int(qc.get("max_a_hits", DEFAULT_MAX_A_HITS))
    max_b_hits = int(qc.get("max_b_hits", DEFAULT_MAX_B_HITS))

    detect_py = _resolve_detect_py(qc)
    if not detect_py.is_file():
        return {
            "type": "ai_tone",
            "passed": False,
            "skipped": False,
            "reason": "detect_py_missing",
            "summary": f"未找到去 AI 味检测脚本 (detect.py): {detect_py}（可通过 LIEFLAT_DETECT_PY 指定）",
            "duration_sec": round(time.monotonic() - t0, 3),
            "checked_at": _now_iso(),
        }

    target_path, temp_md, security_err = _discover_ai_tone_target(task, work_dir, harvested)
    if security_err is not None:
        return {
            "type": "ai_tone",
            "passed": False,
            "skipped": False,
            "reason": security_err["reason"],
            "summary": security_err["summary"][:160],
            "a_hits_total": 0,
            "b_hits_total": 0,
            "duration_sec": round(time.monotonic() - t0, 3),
            "checked_at": _now_iso(),
        }
    if target_path is None:
        return {
            "type": "ai_tone",
            "passed": True,
            "skipped": True,
            "reason": "no_markdown_target",
            "summary": "未找到可检测的 Markdown/TXT 文稿，已跳过检测",
            "a_hits_total": 0,
            "b_hits_total": 0,
            "duration_sec": round(time.monotonic() - t0, 3),
            "checked_at": _now_iso(),
        }

    try:
        proc = subprocess.run(
            [sys.executable, str(detect_py), str(target_path), "--json"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60.0,
            check=False,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if IS_WINDOWS else 0,
        )
    except subprocess.TimeoutExpired:
        return {
            "type": "ai_tone",
            "passed": False,
            "skipped": False,
            "reason": "detect_timeout",
            "summary": "去 AI 味检测脚本 (detect.py) 运行超时",
            "duration_sec": round(time.monotonic() - t0, 3),
            "checked_at": _now_iso(),
        }
    except OSError as exc:
        return {
            "type": "ai_tone",
            "passed": False,
            "skipped": False,
            "reason": "qc_exec_error",
            "summary": _sanitize_text(f"启动去 AI 味检测脚本失败: {exc}", 160),
            "duration_sec": round(time.monotonic() - t0, 3),
            "checked_at": _now_iso(),
        }
    finally:
        if temp_md is not None:
            temp_md.unlink(missing_ok=True)

    dur = round(time.monotonic() - t0, 3)
    stderr_text = (proc.stderr or "").strip()

    # Gracefully skip when < 500 Hanzi (detect.py exits 1 with "汉字过少（<500），检测无意义")
    if proc.returncode == 1 and ("汉字过少" in stderr_text or "<500" in stderr_text):
        return {
            "type": "ai_tone",
            "passed": True,
            "skipped": True,
            "reason": "text_too_short_<500_hanzi",
            "summary": "中文正文不足 500 汉字，已跳过检测 (text_too_short_<500_hanzi)",
            "a_hits_total": 0,
            "b_hits_total": 0,
            "max_a_hits": max_a_hits,
            "max_b_hits": max_b_hits,
            "duration_sec": dur,
            "checked_at": _now_iso(),
        }

    if proc.returncode != 0:
        return {
            "type": "ai_tone",
            "passed": False,
            "skipped": False,
            "reason": f"detect_exit_{proc.returncode}",
            "summary": f"detect.py 运行失败 (exit={proc.returncode}): {stderr_text[:80]}",
            "duration_sec": dur,
            "checked_at": _now_iso(),
        }

    try:
        report = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        return {
            "type": "ai_tone",
            "passed": False,
            "skipped": False,
            "reason": "detect_invalid_json",
            "summary": f"detect.py 输出非合法 JSON: {exc}",
            "duration_sec": dur,
            "checked_at": _now_iso(),
        }

    hits = report.get("hits") if isinstance(report.get("hits"), dict) else {}
    a_counts: dict[str, int] = {}
    b_counts: dict[str, int] = {}
    a_details: list[dict[str, Any]] = []
    b_details: list[dict[str, Any]] = []

    for key in AI_TONE_A_KEYS:
        items = hits.get(key) or []
        a_counts[key] = len(items)
        for it in items[:8]:
            if isinstance(it, dict):
                a_details.append(
                    {
                        "level": "A",
                        "category": key,
                        "file": it.get("file"),
                        "line": it.get("line"),
                        "excerpt": it.get("excerpt"),
                    }
                )

    for key in AI_TONE_B_KEYS:
        items = hits.get(key) or []
        b_counts[key] = len(items)
        for it in items[:8]:
            if isinstance(it, dict):
                b_details.append(
                    {
                        "level": "B",
                        "category": key,
                        "file": it.get("file"),
                        "line": it.get("line"),
                        "excerpt": it.get("excerpt"),
                    }
                )

    a_total = sum(a_counts.values())
    b_total = sum(b_counts.values())
    # Strictly fail ONLY on A-level or B-level thresholds; NEVER on C/X/H/F!
    passed = (a_total <= max_a_hits) and (b_total <= max_b_hits)

    if passed:
        summary = f"去 AI 味通过 (A={a_total}/{max_a_hits}, B={b_total}/{max_b_hits})"
    else:
        breaches = []
        if a_total > max_a_hits:
            breaches.append(f"A类={a_total}>{max_a_hits}")
        if b_total > max_b_hits:
            breaches.append(f"B类={b_total}>{max_b_hits}")
        summary = f"去 AI 味超阈值（{'，'.join(breaches)}）"

    return {
        "type": "ai_tone",
        "passed": passed,
        "skipped": False,
        "reason": None if passed else "ai_tone_threshold_exceeded",
        "summary": summary[:160],
        "target": str(target_path),
        "meta": report.get("meta"),
        "a_hits_total": a_total,
        "b_hits_total": b_total,
        "max_a_hits": max_a_hits,
        "max_b_hits": max_b_hits,
        "a_counts": a_counts,
        "b_counts": b_counts,
        "a_details": a_details,
        "b_details": b_details,
        # Informational only (never causes failure)
        "syn_hits_count": len(report.get("syn_hits") or []),
        "structure": report.get("structure"),
        "duration_sec": dur,
        "checked_at": _now_iso(),
    }


def run_local_qc(
    task: dict[str, Any],
    work_dir: str | Path | None = None,
    harvested: dict[str, Any] | None = None,
    *,
    default_timeout_sec: float = DEFAULT_QC_TIMEOUT_SEC,
) -> dict[str, Any]:
    """Execute configured local QC hook OUTSIDE `factory.lock`."""
    _assert_factory_lock_not_held("run_local_qc")
    qc = task.get("qc") if isinstance(task.get("qc"), dict) else {}
    qtype = str(qc.get("type") or "none").strip().lower() or "none"
    wd = Path(str(work_dir)).resolve() if work_dir else (Path(str(task["work_dir"])).resolve() if task.get("work_dir") else None)

    if qtype == "none":
        return {
            "type": "none",
            "passed": True,
            "skipped": False,
            "reason": None,
            "summary": "免检直接通过 (none)",
            "duration_sec": 0.0,
            "checked_at": _now_iso(),
        }
    if qtype == "code_test":
        return _run_qc_code_test(task, wd, default_timeout_sec=default_timeout_sec)
    if qtype == "html_check":
        return _run_qc_html_check(task, wd, harvested)
    if qtype == "ai_tone":
        return _run_qc_ai_tone(task, wd, harvested)
    return {
        "type": qtype,
        "passed": False,
        "skipped": False,
        "reason": "unsupported_qc_type",
        "summary": f"不支持的本地质检类型: {qtype}",
        "duration_sec": 0.0,
        "checked_at": _now_iso(),
    }


# ---------------------------------------------------------------------------
# Surgical 1-Round Auto-Rework
# ---------------------------------------------------------------------------


def build_rework_prompt(task: dict[str, Any], qc_result: dict[str, Any]) -> str:
    """Craft a concise, surgical error-only rework prompt (never re-sending full background)."""
    next_round = int(task.get("rework_count") or 0) + 1
    max_rework = int(task.get("max_rework") if task.get("max_rework") is not None else DEFAULT_MAX_REWORK)
    qtype = str(qc_result.get("type") or "none")

    lines = [
        f"【自动返工第 {next_round}/{max_rework} 轮 · 仅修复下方本地质检失败项】",
        "请勿重做已完成部分，不要引入任何密钥或敏感文件，直接基于当前工作成果完成最小精确修正：",
        "",
    ]

    if qtype == "code_test":
        lines.append(f"- 失败命令: `{qc_result.get('command') or '(auto)'}` (退出码 {qc_result.get('returncode')})")
        tail = str(qc_result.get("output_tail") or "").strip()
        if len(tail) > 2400:
            tail = "...(截断)...\n" + tail[-2400:]
        lines.append("- 测试失败日志片段:")
        lines.append("```text")
        lines.append(tail or "(无输出)")
        lines.append("```")
        lines.append("请仅修复上述失败用例对应的源码逻辑（不要删除或跳过测试），修复后确保测试全部通过。")

    elif qtype == "html_check":
        issues = qc_result.get("issues") or []
        lines.append(f"- HTML 校验共发现 {len(issues)} 处问题:")
        for idx, iss in enumerate(issues[:15], start=1):
            lines.append(f"  {idx}. [{iss.get('file')}] ({iss.get('rule')}): {iss.get('detail')}")
        lines.append("请逐项修复上述 HTML 结构、占位符（TODO/TBD/{{）、失效相对路径或内联 JS 语法错误，并原地更新对应 HTML 文件。")

    elif qtype == "ai_tone":
        a_tot = qc_result.get("a_hits_total", 0)
        b_tot = qc_result.get("b_hits_total", 0)
        max_a = qc_result.get("max_a_hits", DEFAULT_MAX_A_HITS)
        max_b = qc_result.get("max_b_hits", DEFAULT_MAX_B_HITS)
        lines.append(
            f"- 去 AI 味质检超阈值：A 类机械改命中 {a_tot} 处（上限 {max_a}），B 类建议改命中 {b_tot} 处（上限 {max_b}）。"
        )
        lines.append("- 仅清理下列 A/B 类命中句（保留全部事实、数字与原有语气，严禁改动未列出的 C/X 类段落结构）：")
        details = list(qc_result.get("a_details") or []) + list(qc_result.get("b_details") or [])
        seen_cats: list[str] = []
        for idx, d in enumerate(details[:16], start=1):
            cat = str(d.get("category") or "")
            if cat and cat not in seen_cats:
                seen_cats.append(cat)
            lines.append(
                f"  {idx}. [{d.get('level')}·{cat}] {d.get('file')}:{d.get('line')} -> 「{d.get('excerpt')}」"
            )
        if seen_cats:
            lines.append("- 对应改写规则:")
            for cat in seen_cats:
                hint = AI_TONE_RULE_HINTS.get(cat)
                if hint:
                    lines.append(f"  · {cat}：{hint}")
        if task.get("selected_engine") == "api":
            lines.append("请直接输出修改后的完整最终正文（不要附带额外解释前后缀）。")
        else:
            lines.append("请原地更新对应的输出文档，保留所有事实与数据准确不变。")
    else:
        lines.append(f"- 质检摘要: {qc_result.get('summary') or qc_result.get('reason') or '未知失败'}")
        lines.append("请针对该问题完成最小精确修正。")

    return "\n".join(lines).strip()


def _compose_desktop_initial_prompt(task: dict[str, Any]) -> str:
    raw_prompt = str(task.get("prompt") or "").strip()
    if task.get("raw_prompt_passthrough"):
        return raw_prompt
    smode = task.get("slot_mode")
    if smode == "git":
        prefix = (
            "【槽位执行说明】当前挂载目录为已授权持久化槽位，仓库代码位于子目录 `workspace/` 内。"
            "请直接在 `workspace/` 中完成修改与自测，不要修改或删除槽位根目录的 `.slot_lease.json`，"
            "也不要向仓库写入 `.env` 或任何凭据文件。\n\n"
        )
        return prefix + raw_prompt
    if smode == "pack":
        prefix = (
            "【槽位工作包说明】当前挂载目录为已授权持久化槽位，工作包位于 `pack/` 子目录："
            "需求见 `pack/BRIEF.md`，输入文件在 `pack/inputs/`，请将最终交付物写入 `pack/outputs/` 并更新 `pack/STATUS.json`。"
            "不要修改槽位根目录的 `.slot_lease.json`。\n\n"
        )
        return prefix + raw_prompt
    return raw_prompt


def _ensure_pack_response_fallback(task: dict[str, Any]) -> None:
    """If a pack-mode desktop task only replied in chat Markdown with empty `pack/outputs/`, save `response.md`."""
    if task.get("slot_mode") != "pack" or not task.get("work_dir"):
        return
    resp_text = task.get("last_response_text")
    if not isinstance(resp_text, str) or not resp_text.strip():
        return
    outputs_dir = Path(str(task["work_dir"])) / "outputs"
    outputs_dir.mkdir(parents=True, exist_ok=True)
    existing = [p for p in outputs_dir.rglob("*") if p.is_file()]
    if existing:
        return
    ext = ".html" if ("<!doctype html" in resp_text.lower() or "<html" in resp_text.lower()) else ".md"
    fallback_file = outputs_dir / f"response{ext}"
    fallback_file.write_text(resp_text, encoding="utf-8")


def _update_task_atomic(
    state_root: Path,
    task_id: str,
    mutator: Any,
    *,
    log_event: str | None = None,
    log_detail: dict[str, Any] | None = None,
    update_launch_epoch: float | None = None,
    respect_cancelled: bool = True,
    expected_statuses: set[str] | frozenset[str] | tuple[str, ...] | None = None,
) -> tuple[dict[str, Any] | None, bool]:
    """Re-acquires `factory.lock`, merges task update cleanly, saves `queue.json` atomically.

    Returns `(updated_task_copy, applied)`. Enforces optional `expected_statuses` CAS guard and
    never overwrites `"cancelled"` when `respect_cancelled=True`.
    """
    with _factory_lock(state_root):
        queue = _load_queue_unlocked(state_root)
        task = _find_task_in_queue(queue, task_id)
        if task is None:
            return None, False
        cur_status = str(task.get("status") or "")
        if respect_cancelled and cur_status == "cancelled":
            return dict(task), False
        if expected_statuses is not None and cur_status not in expected_statuses:
            return dict(task), False
        mutator(task)
        task["updated_at"] = _now_iso()
        if update_launch_epoch is not None:
            queue["last_desktop_launch_epoch"] = float(update_launch_epoch)
        _save_queue_unlocked(state_root, queue)
        if log_event:
            _append_task_log(state_root, task_id, log_event, status=task.get("status"), detail=log_detail)
        return dict(task), True


def _archive_and_finalize_task(
    task_snapshot: dict[str, Any],
    *,
    final_status: str,
    qc_result: dict[str, Any] | None,
    state_root: Path,
    slots_root: Path | None,
    api_status_override: dict[str, Any] | None = None,
    error_msg: str | None = None,
    error_code: str | None = None,
) -> dict[str, Any]:
    """Harvests slot outputs (if any), writes archive `manifest.json` + `qc_report.json`,
    releases slot, updates queue atomically, and refreshes dashboard. Executed OUTSIDE `factory.lock`.
    """
    _assert_factory_lock_not_held("_archive_and_finalize_task")
    task_id = _validate_task_id(str(task_snapshot.get("task_id") or ""))
    archive_dir = _safe_archive_dir(state_root, task_id)
    archive_dir.mkdir(mode=0o700, parents=True, exist_ok=True)

    # Mark archiving state if not already failed (CAS prevents duplicate archive on already-terminal tasks)
    if final_status in ("completed", "completed_qc_warn"):
        arch_updated, arch_applied = _update_task_atomic(
            state_root,
            task_id,
            lambda t: t.__setitem__("status", "archiving"),
            log_event="archiving_started",
            log_detail={"archive_dir": str(archive_dir)},
            expected_statuses=ACTIVE_TASK_STATUSES,
        )
        if arch_updated is not None and not arch_applied:
            return arch_updated

    harvest_info: dict[str, Any] | None = None
    deliverables: list[str] = [str(archive_dir)]
    release_warnings: list[str] = []
    lease_or_slot = task_snapshot.get("lease_id") or task_snapshot.get("slot_id")

    if lease_or_slot:
        harvested_ok = False
        try:
            harv_res = slot_manager.harvest_slot(
                str(lease_or_slot),
                export_dir=archive_dir,
                commit_message=f"gdd(factory): {task_id} - {str(task_snapshot.get('title') or '')[:60]}",
                slots_root=slots_root,
                state_root=state_root,
            )
            harvest_info = harv_res.get("harvest")
            harvested_ok = True
            if isinstance(harvest_info, dict):
                if harvest_info.get("exported_patch_path"):
                    deliverables.append(str(harvest_info["exported_patch_path"]))
                elif harvest_info.get("patch_path"):
                    deliverables.append(str(harvest_info["patch_path"]))
                for rel_out in harvest_info.get("output_files") or []:
                    cand = archive_dir / PurePosixPath(str(rel_out))
                    if cand.is_file():
                        deliverables.append(str(cand))
        except Exception as exc:
            release_warnings.append(f"harvest_failed: {_sanitize_text(str(exc), 200)}")

        try:
            slot_manager.release_slot(
                str(lease_or_slot),
                force=not harvested_ok,
                delete_branch=False,
                slots_root=slots_root,
                state_root=state_root,
            )
        except Exception as exc:
            release_warnings.append(f"release_failed: {_sanitize_text(str(exc), 200)}")
    else:
        # API or slotless desktop task: copy saved_to or write last_response_text into archive_dir
        saved_to = task_snapshot.get("saved_to")
        if saved_to and Path(str(saved_to)).is_file():
            src_p = Path(str(saved_to)).resolve()
            if not dispatcher._is_subpath(src_p, archive_dir):
                dst_p = archive_dir / src_p.name
                shutil.copy2(src_p, dst_p)
                deliverables.append(str(dst_p))
            deliverables.append(str(src_p))
        elif isinstance(task_snapshot.get("last_response_text"), str) and task_snapshot["last_response_text"].strip():
            resp_txt = task_snapshot["last_response_text"]
            ext = ".html" if ("<!doctype html" in resp_txt.lower() or "<html" in resp_txt.lower()) else ".md"
            resp_path = archive_dir / f"response{ext}"
            resp_path.write_text(resp_txt, encoding="utf-8")
            deliverables.append(str(resp_path))

    # Deduplicate deliverables preserving order
    dedup_deliverables: list[str] = []
    for d in deliverables:
        if d and d not in dedup_deliverables:
            dedup_deliverables.append(d)

    completed_ep = time.time()
    completed_iso = _epoch_to_iso(completed_ep)
    started_ep = task_snapshot.get("started_epoch")
    duration_sec = round(max(0.0, completed_ep - float(started_ep)), 3) if started_ep else None

    qc_report = {
        "schema": FACTORY_QC_SCHEMA,
        "generated_at": completed_iso,
        "task_id": task_id,
        "rework_count": int(task_snapshot.get("rework_count") or 0),
        "max_rework": int(task_snapshot.get("max_rework") if task_snapshot.get("max_rework") is not None else DEFAULT_MAX_REWORK),
        "final_qc": qc_result,
        "history": task_snapshot.get("qc_history") or ([qc_result] if qc_result else []),
    }
    qc_report_path = archive_dir / "qc_report.json"
    dispatcher.atomic_write_json(qc_report_path, qc_report)

    manifest = {
        "schema": FACTORY_ARCHIVE_SCHEMA,
        "archived_at": completed_iso,
        "task_id": task_id,
        "title": task_snapshot.get("title"),
        "final_status": final_status,
        "engine": task_snapshot.get("selected_engine") or task_snapshot.get("engine"),
        "engine_reason": task_snapshot.get("engine_reason"),
        "model": task_snapshot.get("model"),
        "slot_id": task_snapshot.get("slot_id"),
        "slot_mode": task_snapshot.get("slot_mode"),
        "lease_id": task_snapshot.get("lease_id"),
        "branch": task_snapshot.get("branch"),
        "job_id": task_snapshot.get("job_id"),
        "conv_id": task_snapshot.get("conv_id"),
        "interaction_id": task_snapshot.get("interaction_id"),
        "rework_count": int(task_snapshot.get("rework_count") or 0),
        "max_rework": int(task_snapshot.get("max_rework") if task_snapshot.get("max_rework") is not None else DEFAULT_MAX_REWORK),
        "qc_passed": qc_result.get("passed") if isinstance(qc_result, dict) else None,
        "qc_summary": qc_result.get("summary") if isinstance(qc_result, dict) else None,
        "harvest": harvest_info,
        "deliverables": dedup_deliverables,
        "qc_report_path": str(qc_report_path),
        "error": error_msg,
        "error_code": error_code,
        "release_warnings": release_warnings,
        "created_at": task_snapshot.get("created_at"),
        "started_at": task_snapshot.get("started_at"),
        "completed_at": completed_iso,
        "duration_sec": duration_sec,
    }
    manifest_path = archive_dir / "manifest.json"
    dispatcher.atomic_write_json(manifest_path, manifest)

    def _apply_final(t: dict[str, Any]) -> None:
        t["status"] = final_status
        t["approval_prompt"] = None
        t["approval_buttons"] = []
        if qc_result is not None:
            t["qc_result"] = qc_result
        t["harvest"] = harvest_info
        t["archive_dir"] = str(archive_dir)
        t["deliverables"] = dedup_deliverables
        t["completed_at"] = completed_iso
        t["duration_sec"] = duration_sec
        if error_msg is not None:
            t["error"] = _sanitize_text(error_msg, 300)
        if error_code is not None:
            t["error_code"] = str(error_code)

    updated, _ = _update_task_atomic(
        state_root,
        task_id,
        _apply_final,
        log_event=f"finalized_{final_status}",
        log_detail={
            "archive_dir": str(archive_dir),
            "qc_passed": qc_result.get("passed") if isinstance(qc_result, dict) else None,
            "rework_count": task_snapshot.get("rework_count", 0),
            "release_warnings": release_warnings,
        },
        expected_statuses=NON_TERMINAL_STATUSES,
    )

    _safe_refresh_dashboard(
        state_root=state_root,
        slots_root=slots_root,
        check_api=False,
        api_status_override=api_status_override,
    )
    return updated or task_snapshot


def trigger_auto_rework(
    task_snapshot: dict[str, Any],
    qc_result: dict[str, Any],
    *,
    cfg: dict[str, Any],
    state_root: Path,
    slots_root: Path | None,
    api_status_override: dict[str, Any] | None = None,
) -> tuple[bool, dict[str, Any]]:
    """Triggers 1-round surgical auto-rework for desktop (`conv_id`) or API (`previous_interaction_id`).

    Returns `(rework_started_or_completed, updated_task_snapshot)`.
    - For desktop: returns `(True, task)` with `status="running"` (will be polled on subsequent tick).
    - For API: executes synchronously, returns `(True, task)` with `status="qc_running"` ready for round-2 QC.
    - If rework cannot be dispatched (e.g. missing `conv_id` or API error), returns `(False, task)`.
    """
    _assert_factory_lock_not_held("trigger_auto_rework")
    task_id = str(task_snapshot["task_id"])
    rework_prompt = build_rework_prompt(task_snapshot, qc_result)
    next_round = int(task_snapshot.get("rework_count") or 0) + 1
    engine = str(task_snapshot.get("selected_engine") or task_snapshot.get("engine") or "desktop")

    def _mark_reworking(t: dict[str, Any]) -> None:
        t["status"] = "reworking"
        t["rework_count"] = next_round
        hist = list(t.get("rework_prompts") or [])
        hist.append(_sanitize_text(rework_prompt, 500))
        t["rework_prompts"] = hist

    updated, applied = _update_task_atomic(
        state_root,
        task_id,
        _mark_reworking,
        log_event="rework_triggered",
        log_detail={"round": next_round, "engine": engine, "qc_summary": qc_result.get("summary")},
        expected_statuses={"qc_running"},
    )
    if not applied or updated is None:
        return False, updated or task_snapshot

    _safe_refresh_dashboard(
        state_root=state_root,
        slots_root=slots_root,
        check_api=False,
        api_status_override=api_status_override,
    )

    if engine == "api":
        api_model = str(updated.get("model") or cfg.get("default_api_model") or DEFAULT_API_MODEL)
        try:
            api_res = api_pool.run_api_task(
                rework_prompt,
                model=api_model,
                command=str(updated.get("command") or "generate"),
                system=updated.get("system"),
                previous_interaction_id=updated.get("interaction_id"),
                output_file=updated.get("output_file"),
                timeout_sec=float(cfg.get("api_timeout_sec", DEFAULT_API_TIMEOUT_SEC)),
                task_id=task_id,
                agent=updated.get("agent"),
            )
        except Exception as exc:
            _update_task_atomic(
                state_root,
                task_id,
                lambda t: t.update(
                    {
                        "error": _sanitize_text(f"API 自动返工异常: {exc}", 260),
                        "error_code": "rework_api_exception",
                    }
                ),
                log_event="rework_api_exception",
                log_detail={"error": _sanitize_text(str(exc), 200)},
                expected_statuses={"reworking"},
            )
            return False, updated
        if not api_res.get("ok"):
            _update_task_atomic(
                state_root,
                task_id,
                lambda t: t.update(
                    {
                        "error": _sanitize_text(str(api_res.get("error") or "API 自动返工失败"), 260),
                        "error_code": api_res.get("error_code"),
                    }
                ),
                log_event="rework_api_failed",
                log_detail={"error_code": api_res.get("error_code")},
                expected_statuses={"reworking"},
            )
            return False, updated

        def _after_api_rework(t: dict[str, Any]) -> None:
            t["status"] = "qc_running"
            t["interaction_id"] = api_res.get("interaction_id") or t.get("interaction_id")
            t["last_response_text"] = api_res.get("text")
            if api_res.get("saved_to"):
                t["saved_to"] = api_res["saved_to"]
            t["model"] = api_res.get("model") or t.get("model")

        updated2, applied2 = _update_task_atomic(
            state_root,
            task_id,
            _after_api_rework,
            log_event="rework_api_completed",
            log_detail={"round": next_round, "interaction_id": api_res.get("interaction_id")},
            expected_statuses={"reworking"},
        )
        return applied2, updated2 or updated

    # Desktop engine follow-up via `conv_id`
    conv_id = updated.get("conv_id")
    if not conv_id or conv_id == "ephemeral":
        _append_task_log(
            state_root,
            task_id,
            "rework_skipped_no_conv_id",
            status="reworking",
            detail={"reason": "缺少可续聊的桌面端对话编号 conv_id"},
        )
        return False, updated

    followup_spec: dict[str, Any] = {
        "title": f"{updated.get('title') or task_id} [自动返工 #{next_round}]",
        "prompt": rework_prompt,
        "conv_id": conv_id,
        "keep_history": True,
    }
    if updated.get("model"):
        followup_spec["model"] = updated["model"]
    if updated.get("output_file"):
        followup_spec["output_file"] = updated["output_file"]

    try:
        disp_res = _invoke_dispatcher(
            ["run", "--tasks-stdin", "--no-wait", "--keep-history"],
            stdin_text=json.dumps([followup_spec], ensure_ascii=False),
            timeout_sec=180.0,
            state_root=state_root,
            slots_root=slots_root,
        )
    except Exception as exc:
        _append_task_log(
            state_root,
            task_id,
            "rework_desktop_submit_exception",
            status="reworking",
            detail={"error": _sanitize_text(str(exc), 200)},
        )
        return False, updated
    if not disp_res.get("ok") or not disp_res.get("job_id"):
        _append_task_log(
            state_root,
            task_id,
            "rework_desktop_submit_failed",
            status="reworking",
            detail={"error": _sanitize_text(str(disp_res.get("error") or "dispatcher follow-up failed"), 200)},
        )
        return False, updated

    new_job_id = str(disp_res["job_id"])
    first_task = (disp_res.get("tasks") or [{}])[0] if isinstance(disp_res.get("tasks"), list) else {}
    new_conv_id = str(first_task.get("conv_id") or conv_id)
    new_status = "needs_approval" if disp_res.get("status") == "needs_approval" else "running"

    lease_or_slot = updated.get("lease_id") or updated.get("slot_id")
    if lease_or_slot:
        with contextlib.suppress(Exception):
            slot_manager.bind_slot_job(
                str(lease_or_slot),
                job_id=new_job_id,
                conv_id=new_conv_id,
                task_id=task_id,
                slots_root=slots_root,
                state_root=state_root,
            )

    def _after_desktop_rework(t: dict[str, Any]) -> None:
        t["status"] = new_status
        t["job_id"] = new_job_id
        t["conv_id"] = new_conv_id
        t["approval_prompt"] = first_task.get("approval_prompt") if new_status == "needs_approval" else None
        t["approval_buttons"] = (first_task.get("approval_buttons") or []) if new_status == "needs_approval" else []

    updated2, applied2 = _update_task_atomic(
        state_root,
        task_id,
        _after_desktop_rework,
        log_event="rework_desktop_dispatched",
        log_detail={"round": next_round, "job_id": new_job_id, "conv_id": new_conv_id},
        expected_statuses={"reworking"},
    )
    _safe_refresh_dashboard(
        state_root=state_root,
        slots_root=slots_root,
        check_api=False,
        api_status_override=api_status_override,
    )
    return applied2, updated2 or updated


def _process_qc_and_post_steps(
    task_snapshot: dict[str, Any],
    *,
    cfg: dict[str, Any],
    state_root: Path,
    slots_root: Path | None,
    api_status_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Runs local QC, triggers 1-round auto-rework if needed (and if API, runs round 2 QC immediately),
    otherwise proceeds directly to archive & slot release. Executed OUTSIDE `factory.lock`.
    """
    _assert_factory_lock_not_held("_process_qc_and_post_steps")
    current = dict(task_snapshot)
    task_id = str(current["task_id"])

    while True:
        _ensure_pack_response_fallback(current)
        # Ensure status is qc_running (CAS guard prevents duplicate QC on transitioned tasks)
        updated, applied = _update_task_atomic(
            state_root,
            task_id,
            lambda t: t.__setitem__("status", "qc_running"),
            log_event="qc_started",
            log_detail={"qc_type": (current.get("qc") or {}).get("type", "none"), "rework_count": current.get("rework_count", 0)},
            expected_statuses={"qc_running"},
        )
        if not applied or updated is None:
            return updated or current
        current = updated

        qc_res = run_local_qc(
            current,
            work_dir=current.get("work_dir"),
            default_timeout_sec=float(cfg.get("qc_timeout_sec", DEFAULT_QC_TIMEOUT_SEC)),
        )

        def _record_qc(t: dict[str, Any]) -> None:
            t["qc_result"] = qc_res
            hist = list(t.get("qc_history") or [])
            hist.append(qc_res)
            t["qc_history"] = hist

        updated_qc, applied_qc = _update_task_atomic(
            state_root,
            task_id,
            _record_qc,
            log_event="qc_finished",
            log_detail={
                "type": qc_res.get("type"),
                "passed": qc_res.get("passed"),
                "skipped": qc_res.get("skipped"),
                "summary": qc_res.get("summary"),
                "rework_count": current.get("rework_count", 0),
            },
            expected_statuses={"qc_running"},
        )
        if not applied_qc or updated_qc is None:
            return updated_qc or current
        current = updated_qc

        passed = bool(qc_res.get("passed"))
        rework_count = int(current.get("rework_count") or 0)
        max_rework = int(current.get("max_rework") if current.get("max_rework") is not None else DEFAULT_MAX_REWORK)
        qc_reason = str(qc_res.get("reason") or "")

        if not passed and qc_reason in NON_REWORKABLE_QC_REASONS:
            _append_task_log(
                state_root,
                task_id,
                "rework_skipped_non_reworkable_qc",
                status="qc_running",
                detail={"reason": qc_reason, "summary": qc_res.get("summary")},
            )
        elif not passed and rework_count < max_rework:
            started, after_rework = trigger_auto_rework(
                current,
                qc_res,
                cfg=cfg,
                state_root=state_root,
                slots_root=slots_root,
                api_status_override=api_status_override,
            )
            if started:
                if after_rework.get("selected_engine") == "api" and after_rework.get("status") == "qc_running":
                    # API rework completed inline; loop immediately for round-2 QC -> archive
                    current = after_rework
                    continue
                # Desktop rework dispatched asynchronously; return and let next tick poll it
                return after_rework
            if after_rework.get("status") == "cancelled":
                return after_rework

        # QC passed OR rework exhausted (or could not start rework) -> unconditionally archive & release!
        final_status = "completed" if passed else "completed_qc_warn"
        return _archive_and_finalize_task(
            current,
            final_status=final_status,
            qc_result=qc_res,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
        )


def _poll_desktop_task(
    task_snapshot: dict[str, Any],
    *,
    wait_slice_sec: float,
    cfg: dict[str, Any],
    state_root: Path,
    slots_root: Path | None,
    api_status_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    _assert_factory_lock_not_held("_poll_desktop_task")
    task_id = str(task_snapshot["task_id"])
    job_id = str(task_snapshot.get("job_id") or "")
    if not job_id:
        return _archive_and_finalize_task(
            task_snapshot,
            final_status="failed",
            qc_result=None,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
            error_msg="运行中的桌面端任务缺少 job_id",
            error_code="missing_job_id",
        )

    try:
        disp_res = _invoke_dispatcher(
            ["wait", "--job-id", job_id, "--timeout", str(max(1.0, float(wait_slice_sec)))],
            timeout_sec=max(45.0, float(wait_slice_sec) + 45.0),
            state_root=state_root,
            slots_root=slots_root,
        )
    except Exception as exc:
        return _archive_and_finalize_task(
            task_snapshot,
            final_status="failed",
            qc_result=None,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
            error_msg=f"轮询桌面端任务异常: {exc}",
            error_code="desktop_wait_exception",
        )

    job_status = str(disp_res.get("status") or "").strip().lower()
    tasks_list = disp_res.get("tasks") if isinstance(disp_res.get("tasks"), list) else []
    first_t = tasks_list[0] if tasks_list and isinstance(tasks_list[0], dict) else {}
    t_status = str(first_t.get("status") or job_status or "").strip().lower()

    if not disp_res.get("ok") and t_status not in ("needs_approval", "running", "completed"):
        err_msg = str(disp_res.get("error") or first_t.get("error") or "桌面端任务执行失败")
        return _archive_and_finalize_task(
            task_snapshot,
            final_status="failed",
            qc_result=None,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
            error_msg=err_msg,
            error_code=str(disp_res.get("error_code") or "desktop_job_failed"),
        )

    if t_status == "needs_approval" or job_status == "needs_approval":
        approval_req = (disp_res.get("approval_required") or [{}])[0] if isinstance(disp_res.get("approval_required"), list) and disp_res.get("approval_required") else {}
        ap_prompt = (
            first_t.get("approval_prompt")
            or approval_req.get("approval_prompt")
            or "桌面端 Gemini.app 正在等待您在窗口内点击确认按钮。"
        )
        ap_buttons = first_t.get("approval_buttons") or approval_req.get("approval_buttons") or []

        def _mark_approval(t: dict[str, Any]) -> None:
            t["status"] = "needs_approval"
            t["approval_prompt"] = str(ap_prompt)
            t["approval_buttons"] = [str(b) for b in ap_buttons if str(b).strip()]
            if first_t.get("conv_id"):
                t["conv_id"] = str(first_t["conv_id"])
            if first_t.get("model"):
                t["model"] = str(first_t["model"])

        updated, _ = _update_task_atomic(
            state_root,
            task_id,
            _mark_approval,
            log_event="needs_approval",
            log_detail={"job_id": job_id, "approval_buttons": ap_buttons},
            expected_statuses={"running", "needs_approval"},
        )
        # Immediately refresh dashboard so 18890 surfaces the approval alert banner!
        _safe_refresh_dashboard(
            state_root=state_root,
            slots_root=slots_root,
            check_api=False,
            api_status_override=api_status_override,
        )
        return updated or task_snapshot

    if t_status == "running" or job_status == "running":
        was_approval = task_snapshot.get("status") == "needs_approval"

        def _mark_running(t: dict[str, Any]) -> None:
            t["status"] = "running"
            t["approval_prompt"] = None
            t["approval_buttons"] = []
            if first_t.get("conv_id"):
                t["conv_id"] = str(first_t["conv_id"])
            if first_t.get("model"):
                t["model"] = str(first_t["model"])

        updated, _ = _update_task_atomic(
            state_root,
            task_id,
            _mark_running,
            log_event="resumed_running" if was_approval else None,
            log_detail={"job_id": job_id} if was_approval else None,
            expected_statuses={"running", "needs_approval"},
        )
        if was_approval:
            _safe_refresh_dashboard(
                state_root=state_root,
                slots_root=slots_root,
                check_api=False,
                api_status_override=api_status_override,
            )
        return updated or task_snapshot

    if t_status == "completed" or job_status == "completed":
        def _mark_done_running(t: dict[str, Any]) -> None:
            t["status"] = "qc_running"
            t["approval_prompt"] = None
            t["approval_buttons"] = []
            if first_t.get("conv_id"):
                t["conv_id"] = str(first_t["conv_id"])
            if first_t.get("model"):
                t["model"] = str(first_t["model"])
            if first_t.get("saved_to"):
                t["saved_to"] = str(first_t["saved_to"])
            if first_t.get("markdown") is not None:
                t["last_response_text"] = str(first_t["markdown"])

        updated, applied = _update_task_atomic(
            state_root,
            task_id,
            _mark_done_running,
            log_event="desktop_completed",
            log_detail={"job_id": job_id, "conv_id": first_t.get("conv_id")},
            expected_statuses={"running", "needs_approval"},
        )
        if not applied or updated is None:
            return updated or task_snapshot
        return _process_qc_and_post_steps(
            updated,
            cfg=cfg,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
        )

    # Failed / partial_error / unknown terminal
    err_msg = str(first_t.get("error") or disp_res.get("error") or f"桌面端任务异常状态: {t_status or job_status}")
    return _archive_and_finalize_task(
        task_snapshot,
        final_status="failed",
        qc_result=None,
        state_root=state_root,
        slots_root=slots_root,
        api_status_override=api_status_override,
        error_msg=err_msg,
        error_code="desktop_task_failed",
    )


def _launch_desktop_task(
    task_snapshot: dict[str, Any],
    *,
    engine_reason: str,
    cfg: dict[str, Any],
    state_root: Path,
    slots_root: Path | None,
    api_status_override: dict[str, Any] | None = None,
) -> tuple[bool, dict[str, Any]]:
    """Acquires slot (outside `factory.lock`), launches `dispatcher.py run --no-wait`,
    binds `job_id`/`conv_id` to slot, updates `last_desktop_launch_epoch`, and refreshes dashboard.
    Returns `(launched_ok, updated_task)`.
    """
    _assert_factory_lock_not_held("_launch_desktop_task")
    task_id = str(task_snapshot["task_id"])
    now_ep = time.time()
    now_str = _epoch_to_iso(now_ep)

    # Atomically claim queued -> acquiring_slot under lock while re-verifying concurrency cap & stagger window
    claimed = False
    prev_launch_epoch = 0.0
    claim_launch_epoch = 0.0
    with _factory_lock(state_root):
        live_cfg = _load_config_unlocked(state_root)
        queue = _load_queue_unlocked(state_root)
        t = _find_task_in_queue(queue, task_id)
        if t is not None and t.get("status") == "queued":
            active_desktop_count = sum(
                1
                for item in queue.get("tasks") or []
                if isinstance(item, dict)
                and (item.get("selected_engine") or item.get("engine")) == "desktop"
                and item.get("status") in ACTIVE_TASK_STATUSES
            )
            concurrency_cap = int(live_cfg["concurrency"])
            stagger_sec = float(live_cfg["stagger_sec"])
            last_launch_ep = float(queue.get("last_desktop_launch_epoch") or 0.0)
            claim_now = time.time()
            stagger_ok = (
                last_launch_ep <= 0.0
                or stagger_sec <= 0.0
                or (claim_now - last_launch_ep) >= stagger_sec
            )
            if active_desktop_count < concurrency_cap and stagger_ok:
                claim_iso = _epoch_to_iso(claim_now)
                t["status"] = "acquiring_slot"
                t["selected_engine"] = "desktop"
                t["engine_reason"] = engine_reason
                t["started_at"] = t.get("started_at") or claim_iso
                t["started_epoch"] = t.get("started_epoch") or claim_now
                t["updated_at"] = claim_iso
                prev_launch_epoch = last_launch_ep
                claim_launch_epoch = claim_now
                queue["last_desktop_launch_epoch"] = claim_now
                _save_queue_unlocked(state_root, queue)
                _append_task_log(
                    state_root,
                    task_id,
                    "acquiring_slot",
                    status="acquiring_slot",
                    detail={"engine_reason": engine_reason},
                )
                task_snapshot = dict(t)
                claimed = True
    if not claimed:
        return False, task_snapshot

    slot_mode = task_snapshot.get("slot_mode")
    if not slot_mode:
        slot_mode = "git" if task_snapshot.get("source_repo") else "pack"

    acq: dict[str, Any] | None = None
    slot_path: str | None = None
    work_dir: str | None = None
    lease_id: str | None = None
    slot_id: str | None = None
    branch: str | None = task_snapshot.get("branch")

    if slot_mode in ("git", "pack"):
        try:
            brief_md = task_snapshot.get("brief_md")
            if slot_mode == "pack" and not brief_md and not task_snapshot.get("brief_file"):
                brief_md = (
                    f"# {task_snapshot.get('title') or task_id}\n\n"
                    f"- Task ID: `{task_id}`\n\n"
                    f"## Task Prompt\n\n{task_snapshot.get('prompt') or ''}\n"
                )
            acq = slot_manager.acquire_slot(
                mode=slot_mode,
                slot_id=task_snapshot.get("preferred_slot"),
                owner="factory",
                task_id=task_id,
                ttl_sec=int(task_snapshot.get("slot_ttl_sec") or DEFAULT_SLOT_TTL_SEC),
                reclaim_expired=True,
                source_repo=task_snapshot.get("source_repo"),
                base_ref=str(task_snapshot.get("base_ref") or "HEAD"),
                branch_name=task_snapshot.get("branch"),
                git_strategy=str(task_snapshot.get("git_strategy") or DEFAULT_GIT_STRATEGY),
                brief_md=brief_md,
                brief_file=task_snapshot.get("brief_file"),
                input_files=task_snapshot.get("input_files") or None,
                expected_outputs=task_snapshot.get("expected_outputs") or None,
                slots_root=slots_root,
                state_root=state_root,
            )
            slot_id = str(acq["slot_id"])
            lease_id = str(acq["lease_id"])
            slot_path = str(acq["slot_path"])
            work_dir = str(acq["work_dir"])
            branch = acq.get("branch") or branch
        except RuntimeError as exc:
            msg = str(exc)
            if "全部已占用" in msg or "不可重复借出" in msg:
                # Transient slot contention: revert to queued cleanly and restore stagger epoch if unchanged
                with _factory_lock(state_root):
                    queue = _load_queue_unlocked(state_root)
                    t = _find_task_in_queue(queue, task_id)
                    if t is not None and t.get("status") == "acquiring_slot":
                        t["status"] = "queued"
                        t["updated_at"] = _now_iso()
                        if queue.get("last_desktop_launch_epoch") == claim_launch_epoch:
                            queue["last_desktop_launch_epoch"] = prev_launch_epoch
                        _save_queue_unlocked(state_root, queue)
                        _append_task_log(
                            state_root,
                            task_id,
                            "slot_busy_requeued",
                            status="queued",
                            detail={"reason": msg},
                        )
                        return False, dict(t)
                return False, task_snapshot
            updated = _archive_and_finalize_task(
                task_snapshot,
                final_status="failed",
                qc_result=None,
                state_root=state_root,
                slots_root=slots_root,
                api_status_override=api_status_override,
                error_msg=msg,
                error_code="slot_acquire_failed",
            )
            return False, updated
        except Exception as exc:
            updated = _archive_and_finalize_task(
                task_snapshot,
                final_status="failed",
                qc_result=None,
                state_root=state_root,
                slots_root=slots_root,
                api_status_override=api_status_override,
                error_msg=str(exc),
                error_code="slot_acquire_failed",
            )
            return False, updated

        # Persist slot metadata (and check if cancelled mid-acquire!)
        def _bind_slot_meta(t: dict[str, Any]) -> None:
            t["slot_id"] = slot_id
            t["lease_id"] = lease_id
            t["slot_mode"] = slot_mode
            t["folder"] = slot_path
            t["work_dir"] = work_dir
            t["branch"] = branch

        updated_meta, applied = _update_task_atomic(
            state_root,
            task_id,
            _bind_slot_meta,
            log_event="slot_acquired",
            log_detail={"slot_id": slot_id, "lease_id": lease_id, "slot_mode": slot_mode, "branch": branch},
            expected_statuses={"acquiring_slot"},
        )
        if not applied:
            # Cancelled while acquiring slot: release immediately so no slot leaks!
            with contextlib.suppress(Exception):
                slot_manager.release_slot(str(lease_id), force=True, slots_root=slots_root, state_root=state_root)
            _safe_refresh_dashboard(
                state_root=state_root,
                slots_root=slots_root,
                check_api=False,
                api_status_override=api_status_override,
            )
            return False, updated_meta or task_snapshot
        task_snapshot = updated_meta or task_snapshot
    else:
        # slot_mode == "none"
        slot_path = task_snapshot.get("folder")

    # Build and execute dispatcher `run --no-wait` guarded so any post-acquire exception releases `lease_id`
    def _fail_and_release_lease(err_msg: str, err_code: str) -> tuple[bool, dict[str, Any]]:
        if lease_id:
            with contextlib.suppress(Exception):
                slot_manager.release_slot(lease_id, force=True, slots_root=slots_root, state_root=state_root)
        failed_snap = dict(task_snapshot)
        failed_snap["lease_id"] = None
        failed_snap["slot_id"] = None
        updated_fail = _archive_and_finalize_task(
            failed_snap,
            final_status="failed",
            qc_result=None,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
            error_msg=err_msg,
            error_code=err_code,
        )
        return False, updated_fail

    try:
        desktop_mode = str(task_snapshot.get("desktop_mode") or "task")
        model = str(task_snapshot.get("model") or cfg.get("default_desktop_model") or DEFAULT_DESKTOP_MODEL)
        prompt_to_send = _compose_desktop_initial_prompt(task_snapshot)

        disp_task: dict[str, Any] = {
            "title": str(task_snapshot.get("title") or task_id),
            "prompt": prompt_to_send,
            "mode": desktop_mode,
            "model": model,
            "keep_history": True,
        }
        if slot_path:
            disp_task["folder"] = slot_path
        if task_snapshot.get("output_file"):
            disp_task["output_file"] = task_snapshot["output_file"]

        argv = ["run", "--tasks-stdin", "--no-wait", "--keep-history", "--mode", desktop_mode]
        if model:
            argv += ["--model", model]
        if slot_path:
            argv += ["--folder", slot_path]

        launch_epoch = time.time()
        disp_res = _invoke_dispatcher(
            argv,
            stdin_text=json.dumps([disp_task], ensure_ascii=False),
            timeout_sec=180.0,
            state_root=state_root,
            slots_root=slots_root,
        )
    except Exception as exc:
        return _fail_and_release_lease(f"桌面端派单启动异常: {exc}", "desktop_launch_exception")

    if not disp_res.get("ok") or not disp_res.get("job_id"):
        err_msg = str(disp_res.get("error") or "桌面端派单启动失败 (dispatcher run --no-wait)")
        return _fail_and_release_lease(err_msg, str(disp_res.get("error_code") or "desktop_launch_failed"))

    try:
        job_id = str(disp_res["job_id"])
        tasks_list = disp_res.get("tasks") if isinstance(disp_res.get("tasks"), list) else []
        first_t = tasks_list[0] if tasks_list and isinstance(tasks_list[0], dict) else {}
        conv_id = str(first_t.get("conv_id") or "") or None
        active_model = str(first_t.get("model") or disp_res.get("model") or model)
        disp_status = str(first_t.get("status") or disp_res.get("status") or "running").lower()

        if lease_id:
            with contextlib.suppress(Exception):
                slot_manager.bind_slot_job(
                    lease_id,
                    job_id=job_id,
                    conv_id=conv_id,
                    task_id=task_id,
                    slots_root=slots_root,
                    state_root=state_root,
                )

        next_status = "needs_approval" if disp_status == "needs_approval" else "running"

        def _mark_launched(t: dict[str, Any]) -> None:
            t["status"] = next_status
            t["job_id"] = job_id
            t["conv_id"] = conv_id
            t["model"] = active_model
            if next_status == "needs_approval":
                t["approval_prompt"] = first_t.get("approval_prompt") or "桌面端 Gemini.app 正在等待人工确认。"
                t["approval_buttons"] = [str(b) for b in (first_t.get("approval_buttons") or []) if str(b).strip()]
            else:
                t["approval_prompt"] = None
                t["approval_buttons"] = []

        updated, applied = _update_task_atomic(
            state_root,
            task_id,
            _mark_launched,
            log_event="desktop_launched",
            log_detail={
                "slot_id": slot_id,
                "lease_id": lease_id,
                "job_id": job_id,
                "conv_id": conv_id,
                "model": active_model,
                "status": next_status,
            },
            update_launch_epoch=launch_epoch,
            expected_statuses={"acquiring_slot"},
        )
    except Exception as exc:
        return _fail_and_release_lease(f"桌面端派单后状态持久化异常: {exc}", "desktop_launch_exception")

    if not applied:
        # Task was cancelled concurrently while `dispatcher.py run` was in flight: release slot so it never leaks!
        if lease_id:
            with contextlib.suppress(Exception):
                slot_manager.release_slot(lease_id, force=True, slots_root=slots_root, state_root=state_root)
        _safe_refresh_dashboard(
            state_root=state_root,
            slots_root=slots_root,
            check_api=False,
            api_status_override=api_status_override,
        )
        return False, updated or task_snapshot

    _safe_refresh_dashboard(
        state_root=state_root,
        slots_root=slots_root,
        check_api=False,
        api_status_override=api_status_override,
    )
    return True, updated or task_snapshot


def _run_api_factory_task(
    task_snapshot: dict[str, Any],
    *,
    engine_reason: str,
    cfg: dict[str, Any],
    state_root: Path,
    slots_root: Path | None,
    api_status_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Executes an API-routed task via `api_pool.run_api_task` without occupying any desktop slot or `ui.lock`."""
    _assert_factory_lock_not_held("_run_api_factory_task")
    task_id = str(task_snapshot["task_id"])
    now_ep = time.time()
    now_str = _epoch_to_iso(now_ep)

    claimed = False
    with _factory_lock(state_root):
        queue = _load_queue_unlocked(state_root)
        t = _find_task_in_queue(queue, task_id)
        if t is not None and t.get("status") == "queued":
            t["status"] = "running"
            t["selected_engine"] = "api"
            t["engine_reason"] = engine_reason
            t["started_at"] = t.get("started_at") or now_str
            t["started_epoch"] = t.get("started_epoch") or now_ep
            t["updated_at"] = now_str
            _save_queue_unlocked(state_root, queue)
            _append_task_log(
                state_root,
                task_id,
                "api_started",
                status="running",
                detail={"engine_reason": engine_reason},
            )
            task_snapshot = dict(t)
            claimed = True
    if not claimed:
        return task_snapshot

    _safe_refresh_dashboard(
        state_root=state_root,
        slots_root=slots_root,
        check_api=False,
        api_status_override=api_status_override,
    )

    api_model = str(task_snapshot.get("model") or cfg.get("default_api_model") or DEFAULT_API_MODEL)
    api_cmd = str(task_snapshot.get("command") or "generate")
    try:
        api_res = api_pool.run_api_task(
            str(task_snapshot.get("prompt") or ""),
            model=api_model,
            command=api_cmd,
            system=task_snapshot.get("system"),
            input_files=task_snapshot.get("input_files") or None,
            output_file=task_snapshot.get("output_file"),
            timeout_sec=float(cfg.get("api_timeout_sec", DEFAULT_API_TIMEOUT_SEC)),
            task_id=task_id,
            agent=task_snapshot.get("agent"),
        )
    except Exception as exc:
        return _archive_and_finalize_task(
            task_snapshot,
            final_status="failed",
            qc_result=None,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
            error_msg=str(exc),
            error_code="api_validation_error",
        )

    if not api_res.get("ok"):
        return _archive_and_finalize_task(
            task_snapshot,
            final_status="failed",
            qc_result=None,
            state_root=state_root,
            slots_root=slots_root,
            api_status_override=api_status_override,
            error_msg=str(api_res.get("error") or "官方接口池执行失败"),
            error_code=str(api_res.get("error_code") or "api_failed"),
        )

    def _after_api_ok(t: dict[str, Any]) -> None:
        t["status"] = "qc_running"
        t["interaction_id"] = api_res.get("interaction_id")
        t["last_response_text"] = api_res.get("text")
        t["model"] = api_res.get("model") or api_model
        if api_res.get("saved_to"):
            t["saved_to"] = api_res["saved_to"]

    updated, applied = _update_task_atomic(
        state_root,
        task_id,
        _after_api_ok,
        log_event="api_completed",
        log_detail={
            "model": api_res.get("model"),
            "interaction_id": api_res.get("interaction_id"),
            "usage": api_res.get("usage"),
        },
        expected_statuses={"running"},
    )
    if not applied or updated is None:
        return updated or task_snapshot

    return _process_qc_and_post_steps(
        updated,
        cfg=cfg,
        state_root=state_root,
        slots_root=slots_root,
        api_status_override=api_status_override,
    )


def tick(
    *,
    max_wait_sec: float | None = None,
    check_api: bool = True,
    api_status_override: dict[str, Any] | None = None,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
    max_api_tasks: int = MAX_API_TASKS_PER_TICK,
    tick_lock_timeout_sec: float = 0.0,
) -> dict[str, Any]:
    """Single bounded scheduling step:
    1. Advance any pending `qc_running` / `archiving` tasks (crash recovery)
    2. Poll active desktop tasks (`running`, `needs_approval`) with bounded wait slices
    3. Route & launch `queued` tasks respecting concurrency cap, stagger spacing, API per-tick cap, and dual-engine routing
    4. Refresh Dashboard `state.json` atomically.
    """
    _assert_factory_lock_not_held("tick")
    t0 = time.monotonic()
    st_root = get_state_root(state_root)
    resolved_slots_root = get_slots_root(slots_root) if slots_root is not None else None
    max_api_limit = max(0, int(max_api_tasks))

    with _try_tick_lock(st_root, timeout_sec=tick_lock_timeout_sec) as got_tick_lock:
        if not got_tick_lock:
            status_out = get_factory_status(
                include_archived=True,
                slots_root=resolved_slots_root,
                state_root=st_root,
            )
            has_work = any(t.get("status") in NON_TERMINAL_STATUSES for t in status_out.get("tasks") or [])
            return {
                "ok": True,
                "action": "tick",
                "skipped": True,
                "reason": "tick_in_progress",
                "duration_sec": round(time.monotonic() - t0, 3),
                "actions": [],
                "stagger_wait_sec": 0.0,
                "has_work": has_work,
                "summary": status_out["summary"],
                "config": status_out["config"],
            }

        quarantined_leases: list[str] = []
        actions_taken: list[dict[str, Any]] = []
        with _factory_lock(st_root):
            cfg = _load_config_unlocked(st_root)
            queue_snap = _load_queue_unlocked(st_root)
            tampered_changed = False
            for t in queue_snap.get("tasks") or []:
                if not isinstance(t, dict) or t.get("status") in TERMINAL_STATUSES:
                    continue
                try:
                    _validate_task_id(str(t.get("task_id") or ""))
                except ValueError:
                    t["status"] = "failed"
                    t["error"] = "安全拦截：队列中的任务编号 (task_id) 非法，已隔离以防路径穿越"
                    t["error_code"] = "invalid_task_id"
                    t["completed_at"] = _now_iso()
                    t["updated_at"] = _now_iso()
                    if t.get("lease_id") or t.get("slot_id"):
                        quarantined_leases.append(str(t.get("lease_id") or t.get("slot_id")))
                    tampered_changed = True
                    actions_taken.append({"action": "quarantined_invalid_task_id", "status": "failed"})
            if tampered_changed:
                _save_queue_unlocked(st_root, queue_snap)
            tasks_snap = [dict(t) for t in queue_snap.get("tasks") or [] if isinstance(t, dict)]

        for ql in quarantined_leases:
            with contextlib.suppress(Exception):
                slot_manager.release_slot(ql, force=True, slots_root=resolved_slots_root, state_root=st_root)

        budget_sec = float(max_wait_sec) if max_wait_sec is not None else float(cfg["desktop_wait_slice_sec"])
        wait_slice_cfg = float(cfg["desktop_wait_slice_sec"])

        # Determine API readiness once per tick (outside factory.lock)
        if api_status_override is not None:
            api_status = dict(api_status_override)
        elif check_api:
            api_status = api_pool.check_api_status()
        else:
            api_status = {
                "ok": True,
                "installed": False,
                "bin_path": None,
                "authenticated": False,
                "auth_required": True,
                "auth_source": "unchecked",
                "default_model": DEFAULT_API_MODEL,
            }
        api_authenticated = bool(api_status.get("authenticated"))

        stagger_wait_sec = 0.0

        # Phase 1: Recover any interrupted `qc_running` or `archiving` tasks
        for t in tasks_snap:
            if t.get("status") == "qc_running":
                res_t = _process_qc_and_post_steps(
                    t,
                    cfg=cfg,
                    state_root=st_root,
                    slots_root=resolved_slots_root,
                    api_status_override=api_status,
                )
                actions_taken.append({"action": "qc_advance", "task_id": t["task_id"], "status": res_t.get("status")})
            elif t.get("status") == "archiving":
                prev_qc = t.get("qc_result") if isinstance(t.get("qc_result"), dict) else None
                fin_st = "completed" if (not prev_qc or prev_qc.get("passed")) else "completed_qc_warn"
                res_t = _archive_and_finalize_task(
                    t,
                    final_status=fin_st,
                    qc_result=prev_qc,
                    state_root=st_root,
                    slots_root=resolved_slots_root,
                    api_status_override=api_status,
                )
                actions_taken.append({"action": "archive_recover", "task_id": t["task_id"], "status": res_t.get("status")})

        # Phase 2: Poll active desktop tasks (`running`, `needs_approval`)
        with _factory_lock(st_root):
            queue_snap = _load_queue_unlocked(st_root)
            active_desktop_to_poll = [
                dict(t)
                for t in queue_snap.get("tasks") or []
                if isinstance(t, dict)
                and (t.get("selected_engine") or t.get("engine")) == "desktop"
                and t.get("status") in ("running", "needs_approval")
                and t.get("job_id")
            ]

        if active_desktop_to_poll:
            n_running = sum(1 for t in active_desktop_to_poll if t.get("status") == "running")
            per_running_slice = min(wait_slice_cfg, max(1.0, budget_sec / max(1, n_running)))
            for t in active_desktop_to_poll:
                elapsed = time.monotonic() - t0
                rem = max(1.0, budget_sec - elapsed) if budget_sec > 0 else 1.0
                if t.get("status") == "needs_approval":
                    # Short non-blocking probe so approval banner stays responsive and resumes once user clicks
                    slice_for_task = min(5.0, rem, per_running_slice)
                else:
                    slice_for_task = min(per_running_slice, rem)
                res_t = _poll_desktop_task(
                    t,
                    wait_slice_sec=slice_for_task,
                    cfg=cfg,
                    state_root=st_root,
                    slots_root=resolved_slots_root,
                    api_status_override=api_status,
                )
                actions_taken.append({"action": "poll_desktop", "task_id": t["task_id"], "status": res_t.get("status")})

        # Phase 3: Launch queued tasks respecting concurrency cap, stagger spacing, API cap & dual-engine routing
        with _factory_lock(st_root):
            cfg = _load_config_unlocked(st_root)
            queue_snap = _load_queue_unlocked(st_root)
            all_tasks = [dict(t) for t in queue_snap.get("tasks") or [] if isinstance(t, dict)]
            last_launch_ep = float(queue_snap.get("last_desktop_launch_epoch") or 0.0)

        queued_tasks = [t for t in all_tasks if t.get("status") == "queued"]
        active_desktop_count = sum(
            1
            for t in all_tasks
            if (t.get("selected_engine") or t.get("engine")) == "desktop" and t.get("status") in ACTIVE_TASK_STATUSES
        )
        concurrency_cap = int(cfg["concurrency"])
        stagger_sec = float(cfg["stagger_sec"])
        api_tasks_executed = 0

        if queued_tasks:
            slot_st = slot_manager.get_slots_status(slots_root=resolved_slots_root, state_root=st_root)
            idle_slots = int((slot_st.get("summary") or {}).get("idle", 0))

            for t in queued_tasks:
                desktop_budget = max(0, concurrency_cap - active_desktop_count)
                effective_free_slots = min(idle_slots, desktop_budget)

                routing_spec = {
                    "engine": t.get("engine") or "auto",
                    "kind": t.get("kind"),
                    "command": t.get("command"),
                    "folder": t.get("folder"),
                    "slot_mode": t.get("slot_mode") if t.get("slot_mode") in ("git", "pack") else None,
                    "source_repo": t.get("source_repo"),
                    "local_write": t.get("local_write"),
                }
                chosen_engine, engine_reason = api_pool.choose_engine(
                    routing_spec,
                    api_authenticated=api_authenticated,
                    free_desktop_slots=effective_free_slots,
                )

                if chosen_engine == "api":
                    if api_tasks_executed >= max_api_limit:
                        continue
                    api_tasks_executed += 1
                    res_t = _run_api_factory_task(
                        t,
                        engine_reason=engine_reason,
                        cfg=cfg,
                        state_root=st_root,
                        slots_root=resolved_slots_root,
                        api_status_override=api_status,
                    )
                    actions_taken.append({"action": "run_api", "task_id": t["task_id"], "status": res_t.get("status")})
                    continue

                # Desktop engine: enforce concurrency cap, free slot availability, and stagger spacing
                if active_desktop_count >= concurrency_cap:
                    continue
                want_slot = (t.get("slot_mode") or ("git" if t.get("source_repo") else "pack")) in ("git", "pack")
                if want_slot and idle_slots <= 0:
                    continue

                now_ep = time.time()
                if last_launch_ep > 0.0 and stagger_sec > 0.0:
                    since_last = now_ep - last_launch_ep
                    if since_last < stagger_sec:
                        stagger_wait_sec = max(stagger_wait_sec, round(stagger_sec - since_last, 3))
                        continue

                launched, res_t = _launch_desktop_task(
                    t,
                    engine_reason=engine_reason,
                    cfg=cfg,
                    state_root=st_root,
                    slots_root=resolved_slots_root,
                    api_status_override=api_status,
                )
                if launched:
                    active_desktop_count += 1
                    if want_slot:
                        idle_slots = max(0, idle_slots - 1)
                    last_launch_ep = time.time()
                    actions_taken.append(
                        {
                            "action": "launch_desktop",
                            "task_id": t["task_id"],
                            "slot_id": res_t.get("slot_id"),
                            "job_id": res_t.get("job_id"),
                            "status": res_t.get("status"),
                        }
                    )
                else:
                    actions_taken.append(
                        {"action": "launch_desktop_skipped", "task_id": t["task_id"], "status": res_t.get("status")}
                    )

        # Final atomic status snapshot & dashboard refresh
        status_out = get_factory_status(
            include_archived=True,
            slots_root=resolved_slots_root,
            state_root=st_root,
        )
        _safe_refresh_dashboard(
            state_root=st_root,
            slots_root=resolved_slots_root,
            check_api=False,
            api_status_override=api_status,
        )

        has_work = any(t.get("status") in NON_TERMINAL_STATUSES for t in status_out.get("tasks") or [])
        return {
            "ok": True,
            "action": "tick",
            "duration_sec": round(time.monotonic() - t0, 3),
            "actions": actions_taken,
            "stagger_wait_sec": stagger_wait_sec,
            "has_work": has_work,
            "summary": status_out["summary"],
            "config": status_out["config"],
        }


def _read_daemon_info(state_root: Path) -> dict[str, Any]:
    pp = _pid_path(state_root)
    if not pp.is_file():
        return {"running": False, "pid": None, "pid_file": str(pp)}
    try:
        raw = pp.read_text(encoding="utf-8").strip()
        if raw.startswith("{"):
            meta = json.loads(raw)
            pid = int(meta.get("pid"))
        else:
            meta = {}
            pid = int(raw)
    except Exception:
        return {"running": False, "pid": None, "stale": True, "pid_file": str(pp)}

    alive = _is_pid_alive(pid)
    return {
        "running": alive,
        "pid": pid,
        "stale": not alive,
        "started_at": meta.get("started_at"),
        "caffeinate_pid": meta.get("caffeinate_pid"),
        "pid_file": str(pp),
    }


def get_factory_status(
    *,
    task_id: str | None = None,
    include_archived: bool = False,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    st_root = get_state_root(state_root)
    with _factory_lock(st_root):
        cfg = _load_config_unlocked(st_root)
        queue = _load_queue_unlocked(st_root)
        raw_tasks = [dict(t) for t in queue.get("tasks") or [] if isinstance(t, dict)]
        last_launch = float(queue.get("last_desktop_launch_epoch") or 0.0)

    if task_id:
        for t in raw_tasks:
            if str(t.get("task_id") or "") == str(task_id).strip():
                return {
                    "ok": True,
                    "action": "status",
                    "state_root": str(st_root),
                    "task": _public_task_view(t),
                }
        raise ValueError(f"未找到指定任务编号 (task_id): {task_id!r}")

    summary: dict[str, int] = {
        "total": len(raw_tasks),
        "queued": 0,
        "acquiring_slot": 0,
        "running": 0,
        "needs_approval": 0,
        "qc_running": 0,
        "reworking": 0,
        "archiving": 0,
        "completed": 0,
        "completed_qc_warn": 0,
        "failed": 0,
        "cancelled": 0,
    }
    for t in raw_tasks:
        st = str(t.get("status") or "queued")
        summary[st] = summary.get(st, 0) + 1

    filtered = (
        raw_tasks
        if include_archived
        else [t for t in raw_tasks if t.get("status") not in TERMINAL_STATUSES]
    )
    views = [_public_task_view(t) for t in filtered]
    slot_st = slot_manager.get_slots_status(slots_root=slots_root, state_root=st_root)

    return {
        "ok": True,
        "action": "status",
        "state_root": str(st_root),
        "queue_path": str(_queue_path(st_root)),
        "config": cfg,
        "last_desktop_launch_epoch": last_launch,
        "daemon": _read_daemon_info(st_root),
        "slots_summary": slot_st.get("summary"),
        "summary": summary,
        "tasks": views,
    }


def cancel_task(
    task_id: str,
    *,
    force_release_slot: bool = False,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
    refresh_dashboard: bool = True,
) -> dict[str, Any]:
    st_root = get_state_root(state_root)
    tid = str(task_id or "").strip()
    if not tid:
        raise ValueError("必须指定要取消的任务编号 (task_id)")

    lease_to_release: str | None = None
    already_terminal = False
    view: dict[str, Any]

    with _factory_lock(st_root):
        queue = _load_queue_unlocked(st_root)
        t = _find_task_in_queue(queue, tid)
        if t is None:
            raise ValueError(f"未找到指定任务编号 (task_id): {tid!r}")
        prev_status = str(t.get("status") or "")
        if prev_status in TERMINAL_STATUSES:
            already_terminal = True
            view = _public_task_view(t)
        else:
            lease_to_release = t.get("lease_id") or t.get("slot_id")
            now_str = _now_iso()
            t["status"] = "cancelled"
            t["approval_prompt"] = None
            t["approval_buttons"] = []
            t["completed_at"] = now_str
            t["updated_at"] = now_str
            t["error"] = "任务已手动取消 (cancelled)"
            if t.get("started_epoch"):
                t["duration_sec"] = round(max(0.0, time.time() - float(t["started_epoch"])), 3)
            _save_queue_unlocked(st_root, queue)
            _append_task_log(
                st_root,
                tid,
                "cancelled",
                status="cancelled",
                detail={"previous_status": prev_status, "force_release_slot": bool(force_release_slot)},
            )
            view = _public_task_view(t)

    slot_released = False
    release_warning: str | None = None
    if not already_terminal and lease_to_release and force_release_slot:
        try:
            slot_manager.release_slot(
                str(lease_to_release),
                force=True,
                slots_root=slots_root,
                state_root=st_root,
            )
            slot_released = True
        except Exception as exc:
            release_warning = str(exc)

    if refresh_dashboard and not already_terminal:
        _safe_refresh_dashboard(state_root=st_root, slots_root=slots_root, check_api=False)

    out: dict[str, Any] = {
        "ok": True,
        "action": "cancel",
        "task_id": tid,
        "already_terminal": already_terminal,
        "slot_released": slot_released,
        "slot_still_leased": bool(lease_to_release and not slot_released and not already_terminal),
        "task": view,
    }
    if release_warning:
        out["release_warning"] = release_warning
    return out


# ---------------------------------------------------------------------------
# Background Daemon (`worker.pid`, SIGTERM, macOS `caffeinate`, `--idle-exit-sec`)
# ---------------------------------------------------------------------------


def run_daemon(
    *,
    poll_interval_sec: float = 5.0,
    max_wait_sec: float | None = None,
    idle_exit_sec: float | None = None,
    prevent_sleep: bool = False,
    check_api: bool = True,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    st_root = get_state_root(state_root)
    fdir = _factory_dir(st_root)
    fdir.mkdir(mode=0o700, parents=True, exist_ok=True)
    pid_file = _pid_path(st_root)

    with _try_daemon_lock(st_root) as got_daemon_lock:
        if not got_daemon_lock:
            existing = _read_daemon_info(st_root)
            existing_pid = existing.get("pid")
            raise RuntimeError(
                f"后台工坊守护进程已在运行中 (PID={existing_pid or 'unknown'}，文件 {pid_file})"
            )

        existing = _read_daemon_info(st_root)
        if existing.get("running") and existing.get("pid") != os.getpid():
            raise RuntimeError(f"后台工坊守护进程已在运行中 (PID={existing['pid']}，文件 {pid_file})")

        stop_event = threading.Event()
        prev_sigterm = None
        prev_sigint = None
        sigbreak = getattr(signal, "SIGBREAK", None)
        prev_sigbreak = None
        signals_installed = False
        caffeinate_proc: subprocess.Popen[bytes] | None = None
        is_main_thread = threading.current_thread() is threading.main_thread()

        def _handle_signal(_signum: int, _frame: Any) -> None:
            stop_event.set()

        ticks = 0
        idle_since: float | None = None
        exit_reason = "signal"
        t_start = time.monotonic()

        try:
            if is_main_thread:
                prev_sigterm = signal.getsignal(signal.SIGTERM)
                prev_sigint = signal.getsignal(signal.SIGINT)
                signal.signal(signal.SIGTERM, _handle_signal)
                signal.signal(signal.SIGINT, _handle_signal)
                if sigbreak is not None:
                    prev_sigbreak = signal.getsignal(sigbreak)
                    signal.signal(sigbreak, _handle_signal)
                signals_installed = True

            if prevent_sleep and IS_MACOS:
                caff_bin = shutil.which("caffeinate")
                if caff_bin:
                    caffeinate_proc = subprocess.Popen(
                        [caff_bin, "-di", "-w", str(os.getpid())],
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )

            pid_payload = {
                "pid": os.getpid(),
                "started_at": _now_iso(),
                "poll_interval_sec": float(poll_interval_sec),
                "idle_exit_sec": float(idle_exit_sec) if idle_exit_sec is not None else None,
                "prevent_sleep": bool(prevent_sleep and caffeinate_proc is not None),
                "caffeinate_pid": caffeinate_proc.pid if caffeinate_proc is not None else None,
            }
            dispatcher.atomic_write_json(pid_file, pid_payload)

            while not stop_event.is_set():
                if caffeinate_proc is not None:
                    caffeinate_proc.poll()
                res = tick(
                    max_wait_sec=max_wait_sec,
                    check_api=check_api,
                    slots_root=slots_root,
                    state_root=st_root,
                )
                ticks += 1
                if res.get("has_work"):
                    idle_since = None
                else:
                    if idle_since is None:
                        idle_since = time.monotonic()
                    if idle_exit_sec is not None and (time.monotonic() - idle_since) >= float(idle_exit_sec):
                        exit_reason = "idle_exit"
                        break

                sleep_for = max(0.05, float(poll_interval_sec))
                stagger_rem = float(res.get("stagger_wait_sec") or 0.0)
                if stagger_rem > 0.0:
                    sleep_for = min(sleep_for, max(0.1, stagger_rem))
                if idle_exit_sec is not None and idle_since is not None:
                    rem_idle = float(idle_exit_sec) - (time.monotonic() - idle_since)
                    if rem_idle <= 0:
                        exit_reason = "idle_exit"
                        break
                    sleep_for = min(sleep_for, max(0.05, rem_idle))

                stop_event.wait(timeout=sleep_for)
        finally:
            if caffeinate_proc is not None:
                with contextlib.suppress(Exception):
                    if caffeinate_proc.poll() is None:
                        caffeinate_proc.terminate()
                        try:
                            caffeinate_proc.wait(timeout=3.0)
                        except subprocess.TimeoutExpired:
                            caffeinate_proc.kill()
                            with contextlib.suppress(Exception):
                                caffeinate_proc.wait(timeout=2.0)
            with contextlib.suppress(OSError):
                if pid_file.is_file():
                    recorded_pid: int | None = None
                    with contextlib.suppress(Exception):
                        raw = pid_file.read_text(encoding="utf-8").strip()
                        if raw.startswith("{"):
                            recorded_pid = int(json.loads(raw).get("pid"))
                        elif raw:
                            recorded_pid = int(raw)
                    if recorded_pid == os.getpid():
                        pid_file.unlink(missing_ok=True)
            if is_main_thread and signals_installed:
                if prev_sigterm is not None:
                    with contextlib.suppress(Exception):
                        signal.signal(signal.SIGTERM, prev_sigterm)
                if prev_sigint is not None:
                    with contextlib.suppress(Exception):
                        signal.signal(signal.SIGINT, prev_sigint)
                if sigbreak is not None and prev_sigbreak is not None:
                    with contextlib.suppress(Exception):
                        signal.signal(sigbreak, prev_sigbreak)

    return {
        "ok": True,
        "action": "daemon",
        "exit_reason": exit_reason,
        "ticks": ticks,
        "duration_sec": round(time.monotonic() - t_start, 3),
        "prevent_sleep_active": bool(caffeinate_proc is not None),
    }


# ---------------------------------------------------------------------------
# M2 Live / Dry-Run Smoke Verification Helper (`smoke-m2`)
# ---------------------------------------------------------------------------


def _create_disposable_smoke_repo(state_root: Path) -> Path:
    stamp = f"{datetime.now().strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:6]}"
    repo_dir = (_factory_dir(state_root) / "smoke-m2" / f"repo-{stamp}").resolve()
    (repo_dir / "tests").mkdir(parents=True, exist_ok=True)

    (repo_dir / "app.py").write_text(
        '"""Disposable M2 smoke target module."""\n\n\n'
        "def add(a: int, b: int) -> int:\n"
        "    # Intentional bug for M2 live smoke verification: should return a + b\n"
        "    return a - b\n\n\n"
        "def greet(name: str) -> str:\n"
        '    return f"Hello, {name}!"\n',
        encoding="utf-8",
    )
    (repo_dir / "tests" / "test_app.py").write_text(
        "import unittest\n"
        "from app import add, greet\n\n\n"
        "class TestSmokeApp(unittest.TestCase):\n"
        "    def test_add(self) -> None:\n"
        "        self.assertEqual(add(2, 3), 5)\n"
        "        self.assertEqual(add(-1, 4), 3)\n\n"
        "    def test_greet(self) -> None:\n"
        '        self.assertEqual(greet("Gemini"), "Hello, Gemini!")\n\n\n'
        'if __name__ == "__main__":\n'
        "    unittest.main()\n",
        encoding="utf-8",
    )
    (repo_dir / ".env.example").write_text("APP_ENV=smoke_m2\n", encoding="utf-8")

    rc_init, _, err_init = slot_manager._run_slot_git(repo_dir, ["init", "-b", "main"])
    if rc_init != 0:
        rc_init2, _, err_init2 = slot_manager._run_slot_git(repo_dir, ["init"])
        if rc_init2 != 0:
            raise RuntimeError(f"初始化临时烟测 Git 仓库失败: {err_init or err_init2}")
    slot_manager._run_slot_git(repo_dir, ["config", "user.name", "Gemini M2 Smoke"])
    slot_manager._run_slot_git(repo_dir, ["config", "user.email", "smoke-m2@local"])
    rc_add, _, err_add = slot_manager._run_slot_git(repo_dir, ["add", "."])
    if rc_add != 0:
        raise RuntimeError(f"暂存临时烟测仓库文件失败: {err_add}")
    rc_cm, _, err_cm = slot_manager._run_slot_git(repo_dir, ["commit", "-m", "chore: initial smoke-m2 baseline"])
    if rc_cm != 0:
        raise RuntimeError(f"提交临时烟测仓库初始版本失败: {err_cm}")
    return repo_dir


def run_smoke_m2(
    *,
    repo: str | None = None,
    slot: str = "slot-1",
    model: str = DEFAULT_DESKTOP_MODEL,
    git_strategy: str = DEFAULT_GIT_STRATEGY,
    timeout_sec: float = 240.0,
    dry_run: bool = False,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    """End-to-end M2 smoke verification helper (`--dry-run` safe for offline/CI tests;
    live mode executes 1 autonomous code-edit + test-pass + git-branch job on Mac Gemini.app).
    """
    _assert_factory_lock_not_held("run_smoke_m2")
    st_root = get_state_root(state_root)
    s_root = get_slots_root(slots_root)
    clean_slot = slot_manager._validate_slot_id(slot)

    # Ensure persistent slots exist (idempotent, preserves inodes)
    slot_manager.init_slots(slots_root=s_root, state_root=st_root)

    disposable_repo = False
    if repo and str(repo).strip():
        repo_path = Path(dispatcher.validate_mount_folder_path(str(repo).strip())).resolve()
    else:
        repo_path = _create_disposable_smoke_repo(st_root)
        disposable_repo = True

    smoke_prompt = (
        "请在 `workspace/` 目录中排查并修复 `app.py` 里的函数缺陷，使单元测试 "
        "`python3 -m unittest discover -s tests -v` 全部通过。"
        "要求：仅修改源码 `workspace/app.py`，不要修改 `tests/test_app.py`，"
        "不要创建或写入任何 `.env` 或凭据文件，完成后简要汇报修改内容和测试结果。"
    )
    qc_cmd = [sys.executable, "-m", "unittest", "discover", "-s", "tests", "-v"]

    if dry_run:
        lease_id: str | None = None
        released_ok = False
        try:
            acq = slot_manager.acquire_slot(
                mode="git",
                slot_id=clean_slot,
                owner="smoke-m2-dry-run",
                task_id=f"smoke-m2-dry-{uuid.uuid4().hex[:6]}",
                source_repo=str(repo_path),
                base_ref="HEAD",
                git_strategy=git_strategy,
                slots_root=s_root,
                state_root=st_root,
            )
            slot_path = str(acq["slot_path"])
            work_dir = Path(str(acq["work_dir"]))
            branch = str(acq["branch"])
            lease_id = str(acq["lease_id"])
            ino_before = Path(slot_path).stat().st_ino

            initial_qc = run_local_qc(
                {"qc": {"type": "code_test", "command": qc_cmd}, "work_dir": str(work_dir)},
                work_dir=work_dir,
            )

            planned_argv = [
                sys.executable,
                str(DISPATCHER_SCRIPT),
                "run",
                "--tasks-stdin",
                "--no-wait",
                "--keep-history",
                "--mode",
                "task",
                "--model",
                model,
                "--folder",
                slot_path,
            ]
            planned_payload = [
                {
                    "title": f"M2 实测烟测 ({clean_slot})",
                    "prompt": _compose_desktop_initial_prompt({"prompt": smoke_prompt, "slot_mode": "git"}),
                    "mode": "task",
                    "model": model,
                    "folder": slot_path,
                    "keep_history": True,
                }
            ]

            harv = slot_manager.harvest_slot(
                lease_id,
                slots_root=s_root,
                state_root=st_root,
            )
            rel = slot_manager.release_slot(
                lease_id,
                force=False,
                delete_branch=True,
                slots_root=s_root,
                state_root=st_root,
            )
            released_ok = bool(rel.get("ok"))
            ino_after = Path(slot_path).stat().st_ino
            _safe_refresh_dashboard(state_root=st_root, slots_root=s_root, check_api=False)

            return {
                "ok": True,
                "action": "smoke-m2",
                "dry_run": True,
                "disposable_repo": disposable_repo,
                "repo_path": str(repo_path),
                "slot_id": clean_slot,
                "slot_path": slot_path,
                "work_dir": str(work_dir),
                "branch": branch,
                "git_strategy": git_strategy,
                "planned_dispatcher_argv": planned_argv,
                "planned_task_payload": planned_payload,
                "initial_qc_check": initial_qc,
                "harvest_ok": bool(harv.get("ok")),
                "released": released_ok,
                "inode_preserved": ino_before == ino_after,
            }
        finally:
            if lease_id and not released_ok:
                with contextlib.suppress(Exception):
                    slot_manager.release_slot(
                        lease_id,
                        force=True,
                        delete_branch=True,
                        slots_root=s_root,
                        state_root=st_root,
                    )
                with contextlib.suppress(Exception):
                    _safe_refresh_dashboard(state_root=st_root, slots_root=s_root, check_api=False)
            if disposable_repo:
                with contextlib.suppress(Exception):
                    _rmtree_readonly_safe(repo_path)

    # Live M2 run through the real factory scheduler pipeline
    task_id: str | None = None
    timed_out = False
    try:
        enq = enqueue_tasks(
            [
                {
                    "title": f"M2 实测闭环烟测 ({clean_slot})",
                    "prompt": smoke_prompt,
                    "engine": "desktop",
                    "desktop_mode": "task",
                    "model": model,
                    "slot_mode": "git",
                    "preferred_slot": clean_slot,
                    "source_repo": str(repo_path),
                    "base_ref": "HEAD",
                    "git_strategy": git_strategy,
                    "qc": {"type": "code_test", "command": qc_cmd},
                    "max_rework": 1,
                }
            ],
            slots_root=s_root,
            state_root=st_root,
        )
        task_id = enq["task_ids"][0]
        deadline = time.monotonic() + max(30.0, float(timeout_sec))

        last_task: dict[str, Any] = enq["tasks"][0]
        while time.monotonic() < deadline:
            remaining = max(5.0, deadline - time.monotonic())
            tick(
                max_wait_sec=min(45.0, remaining),
                check_api=False,
                slots_root=s_root,
                state_root=st_root,
            )
            st = get_factory_status(task_id=task_id, slots_root=s_root, state_root=st_root)
            last_task = st["task"]
            t_status = str(last_task.get("status") or "")
            if t_status == "needs_approval":
                return {
                    "ok": False,
                    "action": "smoke-m2",
                    "dry_run": False,
                    "status": "needs_approval",
                    "repo_path": str(repo_path),
                    "task_id": task_id,
                    "slot_id": last_task.get("slot_id"),
                    "job_id": last_task.get("job_id"),
                    "approval_prompt": last_task.get("approval_prompt"),
                    "approval_buttons": last_task.get("approval_buttons") or [],
                    "next_action": "请在桌面端 Gemini.app 点击确认后运行: python3 scripts/factory_scheduler.py tick --max-wait 60",
                }
            if t_status in TERMINAL_STATUSES:
                break
            time.sleep(1.5)
        else:
            timed_out = True

        if timed_out and str(last_task.get("status") or "") not in TERMINAL_STATUSES:
            with contextlib.suppress(Exception):
                cancel_res = cancel_task(
                    task_id,
                    force_release_slot=True,
                    slots_root=s_root,
                    state_root=st_root,
                )
                if isinstance(cancel_res.get("task"), dict):
                    last_task = cancel_res["task"]
            if disposable_repo:
                with contextlib.suppress(Exception):
                    _rmtree_readonly_safe(repo_path)
    except Exception:
        if task_id:
            with contextlib.suppress(Exception):
                cancel_task(
                    task_id,
                    force_release_slot=True,
                    slots_root=s_root,
                    state_root=st_root,
                )
        if disposable_repo:
            with contextlib.suppress(Exception):
                _rmtree_readonly_safe(repo_path)
        raise

    branch = last_task.get("branch")
    branch_verified = False
    if branch and repo_path.is_dir():
        rc_b, _, _ = slot_manager._run_slot_git(repo_path, ["rev-parse", "--verify", f"refs/heads/{branch}"])
        branch_verified = rc_b == 0
    slot_after = slot_manager.get_slots_status(slot=clean_slot, slots_root=s_root, state_root=st_root).get("slot")

    ok = last_task.get("status") == "completed" and branch_verified and (slot_after or {}).get("status") == "idle"
    result: dict[str, Any] = {
        "ok": ok,
        "action": "smoke-m2",
        "dry_run": False,
        "disposable_repo": disposable_repo,
        "repo_path": str(repo_path),
        "task_id": task_id,
        "status": last_task.get("status"),
        "branch": branch,
        "branch_verified_in_repo": branch_verified,
        "qc_result": last_task.get("qc_result"),
        "rework_count": last_task.get("rework_count"),
        "archive_dir": last_task.get("archive_dir"),
        "deliverables": last_task.get("deliverables"),
        "slot_status_after": (slot_after or {}).get("status"),
        "task": last_task,
    }
    if timed_out:
        result["timed_out"] = True
    return result


# ---------------------------------------------------------------------------
# RPC (`--json-stdin`) & CLI
# ---------------------------------------------------------------------------


def _execute_rpc_payload(payload: dict[str, Any]) -> dict[str, Any]:
    if not isinstance(payload, dict):
        raise ValueError("JSON 输入必须是对象")
    action = str(payload.get("action") or "").strip().lower()
    slots_root = payload.get("slots_root")
    state_root = payload.get("state_root")

    if action == "enqueue":
        tasks = payload.get("tasks")
        if tasks is None and payload.get("prompt"):
            tasks = [payload]
        return enqueue_tasks(tasks, slots_root=slots_root, state_root=state_root)
    if action == "tick":
        return tick(
            max_wait_sec=payload.get("max_wait_sec"),
            check_api=bool(payload.get("check_api", True)),
            slots_root=slots_root,
            state_root=state_root,
        )
    if action == "status":
        return get_factory_status(
            task_id=payload.get("task_id"),
            include_archived=bool(payload.get("include_archived", False)),
            slots_root=slots_root,
            state_root=state_root,
        )
    if action == "cancel":
        return cancel_task(
            str(payload.get("task_id") or ""),
            force_release_slot=bool(payload.get("force_release_slot", False)),
            slots_root=slots_root,
            state_root=state_root,
        )
    if action == "config":
        update_keys = (
            "concurrency",
            "stagger_sec",
            "desktop_wait_slice_sec",
            "max_rework",
            "qc_timeout_sec",
            "api_timeout_sec",
            "default_desktop_model",
            "default_api_model",
        )
        if any(payload.get(k) is not None for k in update_keys):
            return update_config(
                concurrency=payload.get("concurrency"),
                stagger_sec=payload.get("stagger_sec"),
                desktop_wait_slice_sec=payload.get("desktop_wait_slice_sec"),
                max_rework=payload.get("max_rework"),
                qc_timeout_sec=payload.get("qc_timeout_sec"),
                api_timeout_sec=payload.get("api_timeout_sec"),
                default_desktop_model=payload.get("default_desktop_model"),
                default_api_model=payload.get("default_api_model"),
                slots_root=slots_root,
                state_root=state_root,
            )
        return get_config(state_root=state_root)
    if action == "dashboard":
        st_root = get_state_root(state_root)
        dash_dir = st_root / "dashboard"
        if payload.get("mount"):
            return dashboard_renderer.mount_dashboard(
                alias=str(payload.get("alias") or dashboard_renderer.DEFAULT_DASHBOARD_ALIAS),
                title=str(payload.get("title") or dashboard_renderer.DEFAULT_DASHBOARD_TITLE),
                dashboard_dir=dash_dir,
                slots_root=slots_root,
                state_root=st_root,
                check_api=bool(payload.get("check_api", True)),
            )
        ref = dashboard_renderer.refresh_state(
            dashboard_dir=dash_dir,
            slots_root=slots_root,
            state_root=st_root,
            check_api=bool(payload.get("check_api", True)),
        )
        return {k: v for k, v in ref.items() if k != "state"}
    if action in ("smoke-m2", "smoke_m2"):
        return run_smoke_m2(
            repo=payload.get("repo"),
            slot=str(payload.get("slot") or "slot-1"),
            model=str(payload.get("model") or DEFAULT_DESKTOP_MODEL),
            git_strategy=str(payload.get("git_strategy") or DEFAULT_GIT_STRATEGY),
            timeout_sec=float(payload.get("timeout_sec") or 240.0),
            dry_run=bool(payload.get("dry_run", False)),
            slots_root=slots_root,
            state_root=state_root,
        )
    raise ValueError(
        f"不支持的 factory action={action!r}，可选: enqueue / tick / status / cancel / config / dashboard / smoke-m2"
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Async QC/Rework Factory Scheduler for gemini-desktop-dispatch"
    )
    parser.add_argument(
        "--json-stdin",
        action="store_true",
        help="Read single RPC JSON object {action, ...} from stdin (for MCP wiring)",
    )
    sub = parser.add_subparsers(dest="action")

    p_enq = sub.add_parser("enqueue", help="Enqueue one or more factory tasks")
    p_enq.add_argument("--tasks-json", help="JSON array (or single object) of task specs")
    p_enq.add_argument("--tasks-file", help="Path to JSON file containing tasks")
    p_enq.add_argument("--tasks-stdin", action="store_true", help="Read tasks JSON from stdin")
    p_enq.add_argument("--title", help="Quick single-task title")
    p_enq.add_argument("--prompt", help="Quick single-task prompt")
    p_enq.add_argument("--engine", default="auto", choices=["auto", "desktop", "api"])
    p_enq.add_argument("--model", help="Target model")
    p_enq.add_argument("--agent", help="[api] Target agent name (e.g. deep-research-pro-preview-12-2025)")
    p_enq.add_argument("--slot-mode", choices=["git", "pack", "none"])
    p_enq.add_argument("--slot", help="Preferred slot_id (slot-1..4)")
    p_enq.add_argument("--source-repo", help="[git] Source Git repository path")
    p_enq.add_argument("--git-strategy", default=DEFAULT_GIT_STRATEGY, choices=["worktree", "clone"])
    p_enq.add_argument("--qc-type", choices=["code_test", "html_check", "ai_tone", "none"])
    p_enq.add_argument("--qc-command", help="[code_test] Explicit test command")
    p_enq.add_argument("--max-rework", type=int, help="Max auto-rework rounds (default: 1)")
    p_enq.add_argument("--output-file", help="Optional output file path")
    p_enq.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT")

    p_tick = sub.add_parser("tick", help="Run one bounded scheduling step")
    p_tick.add_argument("--max-wait", type=float, default=None, help="Max seconds to wait on desktop polling")
    p_tick.add_argument("--skip-api-check", action="store_true", help="Skip gemini-api whoami probe")
    p_tick.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT")

    p_daemon = sub.add_parser("daemon", help="Run unattended factory worker loop")
    p_daemon.add_argument("--poll-interval", type=float, default=5.0, help="Seconds between ticks (default: 5)")
    p_daemon.add_argument("--max-wait", type=float, default=None, help="Max wait seconds per tick")
    p_daemon.add_argument("--idle-exit-sec", type=float, default=None, help="Exit cleanly after idle for N seconds")
    p_daemon.add_argument(
        "--prevent-sleep",
        action="store_true",
        help="On macOS, spawn `caffeinate -di -w <pid>` while daemon runs",
    )
    p_daemon.add_argument("--skip-api-check", action="store_true")
    p_daemon.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT")

    p_st = sub.add_parser("status", help="Inspect factory queue, config, daemon, and slot summary")
    p_st.add_argument("--task-id", help="Inspect a single task_id")
    p_st.add_argument("--include-archived", action="store_true", help="Include completed/failed/cancelled tasks")
    p_st.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT")

    p_cancel = sub.add_parser("cancel", help="Cancel a queued or active task")
    p_cancel.add_argument("--task-id", required=True, help="Task ID to cancel")
    p_cancel.add_argument(
        "--force-release-slot",
        action="store_true",
        help="Also force-release the leased slot (discarding unharvested slot files)",
    )
    p_cancel.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT")

    p_cfg = sub.add_parser("config", help="View or update factory scheduler configuration")
    p_cfg.add_argument("--concurrency", type=int, help="Desktop concurrency cap (1..4, recommended 2..3)")
    p_cfg.add_argument("--stagger-sec", type=float, help="Minimum seconds between consecutive desktop launches")
    p_cfg.add_argument("--desktop-wait-slice-sec", type=float, help="Bounded wait slice seconds per tick")
    p_cfg.add_argument("--max-rework", type=int, help="Default max auto-rework rounds (0..3)")
    p_cfg.add_argument("--qc-timeout-sec", type=float, help="Local QC command timeout seconds")
    p_cfg.add_argument("--api-timeout-sec", type=float, help="API pool execution timeout seconds")
    p_cfg.add_argument("--default-desktop-model", help="Default desktop model (e.g. carbon)")
    p_cfg.add_argument("--default-api-model", help="Default API model (e.g. gemini-4-hydrogen)")
    p_cfg.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT")

    p_smoke = sub.add_parser(
        "smoke-m2",
        help="Run 1-command M2 live or --dry-run verification (disposable git repo -> slot-1 -> Gemini.app -> QC -> harvest -> release)",
    )
    p_smoke.add_argument("--repo", help="Optional existing git repo path (default: create disposable smoke repo)")
    p_smoke.add_argument("--slot", default="slot-1", help="Target slot (default: slot-1)")
    p_smoke.add_argument("--model", default=DEFAULT_DESKTOP_MODEL, help="Desktop model (default: carbon)")
    p_smoke.add_argument("--git-strategy", default=DEFAULT_GIT_STRATEGY, choices=["worktree", "clone"])
    p_smoke.add_argument("--timeout", type=float, default=240.0, help="Total live timeout seconds")
    p_smoke.add_argument("--dry-run", action="store_true", help="Prepare repo+slot+QC plan without calling Gemini.app")
    p_smoke.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT")
    return parser


def main(argv: list[str] | None = None) -> int:
    _reconfigure_windows_stdio()
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.json_stdin:
            raw_stdin = sys.stdin.read().lstrip("\ufeff")
            if not raw_stdin.strip():
                raise ValueError("--json-stdin 未收到任何 JSON 输入")
            res = _execute_rpc_payload(json.loads(raw_stdin))
        elif args.action == "enqueue":
            if args.tasks_stdin:
                raw_obj = json.loads(sys.stdin.read().lstrip("\ufeff"))
            elif args.tasks_file:
                raw_obj = json.loads(Path(args.tasks_file).expanduser().read_text(encoding="utf-8-sig"))
            elif args.tasks_json:
                raw_obj = json.loads(str(args.tasks_json).lstrip("\ufeff"))
            elif args.prompt:
                item: dict[str, Any] = {
                    "title": args.title or "工坊单笔任务",
                    "prompt": args.prompt,
                    "engine": args.engine,
                    "git_strategy": args.git_strategy,
                }
                if args.model:
                    item["model"] = args.model
                if args.agent:
                    item["agent"] = args.agent
                if args.slot_mode:
                    item["slot_mode"] = args.slot_mode
                if args.slot:
                    item["preferred_slot"] = args.slot
                if args.source_repo:
                    item["source_repo"] = args.source_repo
                if args.qc_type or args.qc_command:
                    item["qc"] = {"type": args.qc_type or "code_test"}
                    if args.qc_command:
                        item["qc"]["command"] = args.qc_command
                if args.max_rework is not None:
                    item["max_rework"] = args.max_rework
                if args.output_file:
                    item["output_file"] = args.output_file
                raw_obj = [item]
            else:
                raise ValueError("enqueue 必须提供 --tasks-stdin / --tasks-json / --tasks-file / --prompt 之一")
            tasks_list = raw_obj if isinstance(raw_obj, list) else [raw_obj]
            res = enqueue_tasks(tasks_list, slots_root=args.slots_root)
        elif args.action == "tick":
            res = tick(
                max_wait_sec=args.max_wait,
                check_api=not bool(args.skip_api_check),
                slots_root=args.slots_root,
            )
        elif args.action == "daemon":
            res = run_daemon(
                poll_interval_sec=args.poll_interval,
                max_wait_sec=args.max_wait,
                idle_exit_sec=args.idle_exit_sec,
                prevent_sleep=bool(args.prevent_sleep),
                check_api=not bool(args.skip_api_check),
                slots_root=args.slots_root,
            )
        elif args.action == "status":
            res = get_factory_status(
                task_id=args.task_id,
                include_archived=bool(args.include_archived),
                slots_root=args.slots_root,
            )
        elif args.action == "cancel":
            res = cancel_task(
                args.task_id,
                force_release_slot=bool(args.force_release_slot),
                slots_root=args.slots_root,
            )
        elif args.action == "config":
            has_update = any(
                v is not None
                for v in (
                    args.concurrency,
                    args.stagger_sec,
                    args.desktop_wait_slice_sec,
                    args.max_rework,
                    args.qc_timeout_sec,
                    args.api_timeout_sec,
                    args.default_desktop_model,
                    args.default_api_model,
                )
            )
            if has_update:
                res = update_config(
                    concurrency=args.concurrency,
                    stagger_sec=args.stagger_sec,
                    desktop_wait_slice_sec=args.desktop_wait_slice_sec,
                    max_rework=args.max_rework,
                    qc_timeout_sec=args.qc_timeout_sec,
                    api_timeout_sec=args.api_timeout_sec,
                    default_desktop_model=args.default_desktop_model,
                    default_api_model=args.default_api_model,
                    slots_root=args.slots_root,
                )
            else:
                res = get_config()
        elif args.action == "smoke-m2":
            res = run_smoke_m2(
                repo=args.repo,
                slot=args.slot,
                model=args.model,
                git_strategy=args.git_strategy,
                timeout_sec=args.timeout,
                dry_run=bool(args.dry_run),
                slots_root=args.slots_root,
            )
        else:
            parser.print_help(sys.stderr)
            return 2

        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok", True) else 1
    except Exception as exc:
        print(json.dumps({"ok": False, "error": _sanitize_text(str(exc), 500)}, ensure_ascii=False, indent=2))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
