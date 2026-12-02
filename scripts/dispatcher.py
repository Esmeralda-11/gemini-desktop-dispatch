#!/usr/bin/env python3
r"""
Zero-token headless parallel dispatcher v1.4.0 for desktop Gemini (`macOS` Gemini.app & `Windows 11` Gemini.exe).

v1.4.0 Upgrades (4-Slot Autonomous Coding Factory, Dual-Engine API Pool & Static Live Dashboard):
1. Persistent 4-slot pool (`slot_manager.py`, `~/gemini-slots/slot-1..4`) supporting `git` (`clone`/`worktree`)
   and `pack` modes, `.env.{example,sample,template}` template exemptions, and 7 Seatbelt toolchain dir guards.
2. Async QC & 1-round auto-rework factory scheduler (`factory_scheduler.py`) with `clone` Seatbelt default,
   local QC hooks (`code_test` / `html_check` / `ai_tone`), and `smoke-m2` verification helper.
3. Official `gemini-api` dual-engine router & redacted usage ledger (`api_pool.py`), plus sage-green minimalist
   static status dashboard (`dashboard_renderer.py`, optional local preview service on default port `18890`).
4. Thin CLI delegation subcommands `slot`, `factory`, `api`, `dashboard` and off-queue MCP tools.

v1.3.2 Upgrades (Windows 11 ARM64 Live Verification Fixes):
1. Fix Windows PowerShell 5.1 `ConvertFrom-Json` nested-array bug in `_win_invoke_button` and
   `_win_set_textfield_via_uia` so send/action button clicks succeed reliably on Windows 11.
2. Strip UTF-8 BOM from `--tasks-stdin`, `--tasks-file`, and `--tasks-json` for native PowerShell 5.1 pipes.
3. Harden `validate_output_file_path` and `build_prompt_with_context_files` with pre-resolve UNC/device
   blocking, Windows forbidden directory guards, and PowerShell profile protection.
4. Add Chinese Win11 Edit UIA name (`为 Gemini 输入提示`) to textfield/probe allowlists and official
   `%LOCALAPPDATA%\Google\Gemini\Gemini.exe` to Windows background auto-launch candidates.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import copy
import json
import ntpath
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from datetime import datetime
from pathlib import Path, PurePosixPath
from typing import Any

IS_MACOS = sys.platform == "darwin"
IS_WINDOWS = sys.platform == "win32"

if IS_WINDOWS:
    import ctypes
    import msvcrt

    for _stream in (sys.stdin, sys.stdout, sys.stderr):
        with contextlib.suppress(Exception):
            if hasattr(_stream, "reconfigure"):
                _stream.reconfigure(encoding="utf-8", errors="replace")  # type: ignore[attr-defined]
else:
    import fcntl


def resolve_agent_desktop_bin() -> str:
    env_bin = os.environ.get("AGENT_DESKTOP_BIN", "").strip()
    if env_bin and Path(env_bin).expanduser().is_file():
        return str(Path(env_bin).expanduser().resolve())
    if IS_WINDOWS:
        import platform

        appdata = os.environ.get("APPDATA", "")
        arch = "arm64" if "arm" in platform.machine().lower() else "x64"
        if appdata:
            native_exe = (
                Path(appdata)
                / "npm"
                / "node_modules"
                / "agent-desktop"
                / "bin"
                / f"agent-desktop-win32-{arch}.exe"
            )
            if native_exe.is_file():
                return str(native_exe)
    for bin_name in ("agent-desktop.exe", "agent-desktop", "agent-desktop.cmd"):
        which_hit = shutil.which(bin_name)
        if which_hit:
            return which_hit
    candidates = [
        Path.home() / ".local" / "bin" / "agent-desktop",
        Path("/opt/homebrew/bin/agent-desktop"),
        Path("/usr/local/bin/agent-desktop"),
    ]
    appdata = os.environ.get("APPDATA")
    if appdata:
        candidates.append(Path(appdata) / "npm" / "agent-desktop.cmd")
        candidates.append(Path(appdata) / "npm" / "agent-desktop.exe")
    for cand in candidates:
        if cand.is_file():
            return str(cand)
    return "agent-desktop"


def resolve_gemini_app_path() -> str:
    for cand in [
        Path("/Applications/Gemini.app"),
        Path.home() / "Applications" / "Gemini.app",
    ]:
        if cand.exists():
            return str(cand)
    return "/Applications/Gemini.app"


AGENT_DESKTOP = resolve_agent_desktop_bin()
GEMINI_APP_PATH = resolve_gemini_app_path()
STATE_ROOT = Path(
    os.environ.get(
        "GEMINI_DESKTOP_DISPATCH_HOME",
        str(Path.home() / ".gemini" / "antigravity" / "plugin_data" / "gemini-desktop-dispatch"),
    )
)
JOBS_DIR = STATE_ROOT / "jobs"
LOCK_FILE = STATE_ROOT / "ui.lock"
DISPATCHER_VERSION = "1.4.0"
MAX_PARALLEL_TASKS = 4
MAX_CONTEXT_CHARS_PER_TASK = 120_000
MAX_CONTEXT_FILE_READ_BYTES = 2 * 1024 * 1024
MAX_REPO_FILES = 60
MAX_REPO_FILE_CHARS = 24_000
MAX_REPO_TREE_ENTRIES = 250
MAX_REPO_TREE_CHARS = 8_000
MAX_GIT_DIFF_CHARS = 45_000
JOB_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
GIT_REF_RE = re.compile(r"^[A-Za-z0-9_@][A-Za-z0-9_./~^@-]{0,127}$")
GIT_DIFF_PATH_BATCH_SIZE = 80

IGNORED_REPO_DIRS = {
    ".git",
    ".hg",
    ".svn",
    "node_modules",
    "bower_components",
    "vendor",
    "venv",
    ".venv",
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    ".tox",
    "dist",
    "build",
    "out",
    "target",
    ".next",
    ".nuxt",
    ".svelte-kit",
    ".turbo",
    ".cache",
    ".parcel-cache",
    ".gradle",
    ".idea",
    ".vscode",
    "coverage",
    ".nyc_output",
    "Pods",
    "DerivedData",
    "obj",
    ".terraform",
    ".dart_tool",
    ".pub-cache",
}

IGNORED_REPO_FILENAMES = {
    ".DS_Store",
    "Thumbs.db",
    "package-lock.json",
    "yarn.lock",
    "pnpm-lock.yaml",
    "Cargo.lock",
    "poetry.lock",
    "composer.lock",
    "Gemfile.lock",
    "uv.lock",
}

IGNORED_REPO_EXTS = {
    ".png",
    ".jpg",
    ".jpeg",
    ".gif",
    ".webp",
    ".ico",
    ".bmp",
    ".tiff",
    ".svg",
    ".pdf",
    ".zip",
    ".tar",
    ".gz",
    ".tgz",
    ".bz2",
    ".xz",
    ".7z",
    ".rar",
    ".exe",
    ".dll",
    ".so",
    ".dylib",
    ".bin",
    ".wasm",
    ".pyc",
    ".pyo",
    ".class",
    ".jar",
    ".war",
    ".mp3",
    ".mp4",
    ".mov",
    ".avi",
    ".mkv",
    ".wav",
    ".flac",
    ".ttf",
    ".otf",
    ".woff",
    ".woff2",
    ".eot",
    ".sqlite",
    ".sqlite3",
    ".db",
    ".psd",
    ".ai",
    ".sketch",
    ".fig",
    ".map",
}

SENSITIVE_PATH_PATTERNS = re.compile(
    r"(^|[\\/])(\.ssh|\.gnupg|\.aws|\.kube|\.docker[\\/]config\.json|\.gcloud)([\\/]|$)|"
    r"(^|[\\/])(\.git[\\/]config$|\.gitconfig$|\.env(?=$|[\\/]|\.(?!(?:example|sample|template)$))|\.envrc$|[^\\/]+\.env$|"
    r"\.npmrc$|\.pypirc$|\.netrc$|\.git-credentials$|auth\.json$|"
    r"credentials?(\.[^\\/]+)?$|terraform\.tfstate(\.backup)?$|"
    r"(gh|github cli)[\\/]hosts\.yml$)|"
    r"(^|[\\/])(id_rsa|id_dsa|id_ecdsa|id_ed25519)(\.|$)|"
    r"\.(pem|key|p12|pfx|kdbx|keystore|jks)$|"
    r"(^|[\\/])(etc[\\/](passwd|shadow|sudoers))|"
    r"(^|[\\/_.-])(secret|secrets|api_?key|private_?key|access_?token|auth_?token|refresh_?token|service[_-]?account|keychain)($|[\\/_.-])",
    re.IGNORECASE,
)


def _is_sensitive_path(path_str: str) -> bool:
    """Returns True if path matches credential/secret redlines (exempting leaf .env.{example,sample,template})."""
    raw = str(path_str or "").strip()
    if not raw:
        return False
    return bool(SENSITIVE_PATH_PATTERNS.search(raw))

_WINDOWS_FORBIDDEN_SUBTREES = (
    "windows",
    "program files",
    "program files (x86)",
    "programdata",
)
_WINDOWS_FORBIDDEN_EXACT_NAMES = ("users",)
_WINDOWS_DYNAMIC_ENV_KEYS = (
    "SystemRoot",
    "ProgramData",
    "ProgramFiles",
    "ProgramFiles(x86)",
    "APPDATA",
    "LOCALAPPDATA",
)

FORBIDDEN_OUTPUT_PATTERNS = re.compile(
    r"(^|[\\/])(\.zshrc|\.zprofile|\.zshenv|\.bashrc|\.bash_profile|\.profile|\.gitconfig|\.ssh|"
    r"Microsoft\.PowerShell_profile\.ps1|Microsoft\.VSCode_profile\.ps1|profile\.ps1|"
    r"Library[\\/]LaunchAgents|Library[\\/]LaunchDaemons|"
    r"Start Menu[\\/]Programs[\\/]Startup)([\\/]|$)",
    re.IGNORECASE,
)

FORBIDDEN_MOUNT_TREES = (
    "/System",
    "/etc",
    "/private/etc",
    "/var",
    "/private/var",
    "/usr",
    "/bin",
    "/sbin",
    "/Library",
)

FORBIDDEN_MOUNT_EXACT = {
    "/",
    "/Users",
    "/Volumes",
    "/Applications",
}

FORBIDDEN_HOME_SUBDIRS = (
    ".local",
    ".npm",
    ".nvm",
    ".cache",
    ".cargo",
    ".bun",
    ".deno",
)

MODEL_ALIASES: dict[str, tuple[str, ...]] = {
    "auto": ("自动", "auto"),
    "hydrogen": ("hydrogen", "4 hydrogen", "日常帮助"),
    "neon": ("neon", "4 neon", "更深入的分析"),
    "carbon": ("carbon", "4 carbon", "代码和复杂工作"),
}


def _is_subpath(child: Path, parent: Path) -> bool:
    try:
        child.relative_to(parent)
        return True
    except ValueError:
        return False


def _paths_overlap(path_a: str, path_b: str) -> bool:
    """Returns True if two resolved directory paths are identical or one is nested inside the other."""
    raw_a = str(path_a or "").strip()
    raw_b = str(path_b or "").strip()
    if not raw_a or not raw_b:
        return False
    if IS_WINDOWS or IS_MACOS:
        norm_a = os.path.normcase(os.path.normpath(raw_a)).lower()
        norm_b = os.path.normcase(os.path.normpath(raw_b)).lower()
        sep = os.sep
        return (
            norm_a == norm_b
            or norm_a.startswith(norm_b.rstrip(sep) + sep)
            or norm_b.startswith(norm_a.rstrip(sep) + sep)
        )
    pa = Path(raw_a)
    pb = Path(raw_b)
    return pa == pb or _is_subpath(pa, pb) or _is_subpath(pb, pa)


def validate_job_id(job_id: str) -> str:
    cleaned = str(job_id or "").strip()
    if not cleaned or not JOB_ID_RE.fullmatch(cleaned):
        raise ValueError(f"无效的任务批次编号 job_id: {job_id!r}")
    return cleaned


def _is_windows_unc_or_device_path(path_str: str) -> bool:
    cleaned = str(path_str or "").strip()
    if not cleaned:
        return False
    norm_slash = cleaned.replace("/", "\\")
    if norm_slash.lower().startswith("\\\\?\\unc\\"):
        return True
    if norm_slash.startswith("\\\\.\\"):
        return True
    # Allow extended-length local drive path (\\?\C:\...) to continue to drive-root/subtree checks,
    # but reject all other UNC/network/device paths (\\host\share, //host/share, \\?\Volume{...}).
    if norm_slash.startswith("\\\\?\\"):
        tail = norm_slash[4:]
        return not bool(re.match(r"^[A-Za-z]:\\", tail))
    return norm_slash.startswith("\\\\")


def _normalize_windows_path(path_str: str) -> str:
    cleaned = str(path_str or "").strip()
    if not cleaned:
        return ""
    if cleaned.startswith(("\\\\?\\", "//?/")):
        cleaned = cleaned[4:]
        if cleaned[:4].lower() in ("unc\\", "unc/"):
            cleaned = "\\\\" + cleaned[4:]
    return ntpath.normpath(cleaned).rstrip("\\").lower()


def _is_windows_subpath_or_eq(norm_path: str, target_norm: str) -> bool:
    return norm_path == target_norm or norm_path.startswith(target_norm + "\\")


def _check_windows_forbidden_dir(path_str: str, action: str = "挂载") -> None:
    if _is_windows_unc_or_device_path(path_str):
        raise ValueError(f"安全红线拦截：禁止{action}网络共享（UNC）或系统设备路径 ({path_str})")

    norm = _normalize_windows_path(path_str)
    if not norm:
        return

    # 任意盘符根（含 C:\、C:/、C: -> ntpath.normpath("C:") == "C:."、\\?\D:\ 等）
    if re.fullmatch(r"[a-z]:\.?", norm):
        raise ValueError(f"安全红线拦截：禁止直接{action}系统根目录或磁盘根 ({path_str})")

    drive_match = re.match(r"^([a-z]:)\\", norm)
    if drive_match:
        drive = drive_match.group(1)
        for sub in _WINDOWS_FORBIDDEN_SUBTREES:
            if _is_windows_subpath_or_eq(norm, f"{drive}\\{sub}"):
                raise ValueError(f"安全红线拦截：禁止{action} Windows 系统关键目录 ({path_str})")
        for exact_name in _WINDOWS_FORBIDDEN_EXACT_NAMES:
            if norm == f"{drive}\\{exact_name}":
                raise ValueError(f"安全红线拦截：禁止直接{action} Windows 用户根目录 ({path_str})")
        if re.match(r"^[a-z]:\\users\\[^\\]+\\appdata(\\|$)", norm):
            raise ValueError(f"安全红线拦截：禁止{action} Windows 用户应用配置与凭据目录 AppData ({path_str})")

    if IS_WINDOWS:
        for env_key in _WINDOWS_DYNAMIC_ENV_KEYS:
            env_raw = os.environ.get(env_key, "").strip()
            if not env_raw:
                continue
            env_norm = _normalize_windows_path(env_raw)
            if env_norm and _is_windows_subpath_or_eq(norm, env_norm):
                raise ValueError(f"安全红线拦截：禁止{action} Windows 系统或用户配置关键目录 ({path_str})")


def validate_mount_folder_path(resolved_path: str) -> str:
    raw = str(resolved_path or "").strip()
    if not raw:
        raise ValueError("挂载目录路径不能为空")
    _check_windows_forbidden_dir(raw, action="挂载")
    p = Path(raw).expanduser().resolve()
    p_str = str(p)
    _check_windows_forbidden_dir(p_str, action="挂载")
    home_resolved = Path.home().resolve()
    if p == home_resolved or p.parent == p or p_str in FORBIDDEN_MOUNT_EXACT:
        raise ValueError(f"安全红线拦截：禁止直接挂载系统根目录、用户主目录或卷根 ({p_str})")
    for root in FORBIDDEN_MOUNT_TREES:
        root_p = Path(root)
        if p == root_p or _is_subpath(p, root_p):
            raise ValueError(f"安全红线拦截：禁止挂载系统关键目录 ({p_str})")
    for home_sub in FORBIDDEN_HOME_SUBDIRS:
        for blocked_p in (home_resolved / home_sub, (home_resolved / home_sub).resolve()):
            if IS_WINDOWS or IS_MACOS:
                norm_p = os.path.normpath(p_str).lower()
                norm_b = os.path.normpath(str(blocked_p)).lower()
                if norm_p == norm_b or norm_p.startswith(norm_b.rstrip(os.sep) + os.sep):
                    raise ValueError(f"安全红线拦截：禁止挂载用户工具链或缓存敏感目录 ({p_str})")
            elif p == blocked_p or _is_subpath(p, blocked_p):
                raise ValueError(f"安全红线拦截：禁止挂载用户工具链或缓存敏感目录 ({p_str})")
    if _is_sensitive_path(p_str):
        raise ValueError(f"安全红线拦截：禁止挂载疑似凭据或密钥目录 ({p_str})")
    return p_str


def validate_output_file_path(out_path_raw: str) -> Path:
    raw = str(out_path_raw or "").strip()
    if not raw:
        raise ValueError("output_file 路径不能为空")
    _check_windows_forbidden_dir(raw, action="写入")
    if _is_sensitive_path(raw) or FORBIDDEN_OUTPUT_PATTERNS.search(raw):
        raise ValueError(f"安全红线拦截：禁止覆盖疑似敏感路径或系统启动/配置文件 ({raw})")
    resolved = Path(raw).expanduser().resolve()
    p_str = str(resolved)
    _check_windows_forbidden_dir(p_str, action="写入")
    if _is_sensitive_path(p_str) or FORBIDDEN_OUTPUT_PATTERNS.search(p_str):
        raise ValueError(f"安全红线拦截：禁止覆盖疑似敏感路径或系统启动/配置文件 ({resolved})")
    for root in FORBIDDEN_MOUNT_TREES:
        root_p = Path(root)
        if resolved == root_p or _is_subpath(resolved, root_p):
            raise ValueError(f"安全红线拦截：禁止写入系统关键目录 ({resolved})")
    if resolved.exists() and resolved.is_dir():
        raise ValueError(f"output_file 指向的是目录而非文件路径: {resolved}")
    return resolved


def now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def atomic_write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        tmp.write_text(
            json.dumps(payload, ensure_ascii=False, indent=2, allow_nan=False) + "\n",
            encoding="utf-8",
        )
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def _safe_job_path(job_id: str) -> Path:
    safe_id = validate_job_id(job_id)
    jobs_root = JOBS_DIR.resolve()
    job_path = (jobs_root / f"{safe_id}.json").resolve()
    if job_path.parent != jobs_root:
        raise ValueError(f"非法的任务批次路径: {job_id!r}")
    return job_path


def load_job(job_id: str) -> dict[str, Any]:
    job_path = _safe_job_path(job_id)
    if not job_path.exists():
        raise ValueError(f"未找到任务批次记录: {job_id}")
    return json.loads(job_path.read_text(encoding="utf-8"))


def save_job(job: dict[str, Any]) -> None:
    job["updated_at"] = now_iso()
    atomic_write_json(_safe_job_path(str(job["job_id"])), job)


@contextlib.contextmanager
def ui_lock(timeout_sec: float = 150.0):
    STATE_ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with LOCK_FILE.open("a+", encoding="utf-8") as fh:
        deadline = time.monotonic() + timeout_sec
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
                    raise TimeoutError("等待桌面端 Gemini 界面互斥锁超时")
                time.sleep(0.2)
        try:
            yield
        finally:
            with contextlib.suppress(OSError):
                if IS_WINDOWS:
                    fh.seek(0)
                    msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
                else:
                    fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def run_ad(*args: str, timeout_sec: float = 15.0) -> dict[str, Any]:
    if not shutil.which(AGENT_DESKTOP) and not Path(AGENT_DESKTOP).is_file():
        raise RuntimeError(
            "未检测到桌面无障碍工具 agent-desktop。请先安装 agent-desktop 并在系统无障碍权限中放行。"
        )
    proc = subprocess.run(
        [AGENT_DESKTOP, *args],
        text=True,
        encoding="utf-8",
        errors="replace",
        capture_output=True,
        timeout=timeout_sec,
        creationflags=subprocess.CREATE_NO_WINDOW if IS_WINDOWS else 0,  # type: ignore[attr-defined]
    )
    raw = (proc.stdout or "").strip()
    if not raw:
        raise RuntimeError(f"agent-desktop 无输出 (exit={proc.returncode}): {proc.stderr.strip()}")
    return json.loads(raw)


def _is_gemini_window(w: dict[str, Any]) -> bool:
    app = str(w.get("app_name") or "").strip().lower()
    if IS_WINDOWS:
        return app in ("gemini.exe", "gemini")
    return app == "gemini"


def find_main_gemini_window(allow_minimized: bool = False) -> dict[str, Any] | None:
    res = _run_ad_read_retry("list-windows", attempts=2)
    if not res.get("ok"):
        return None
    for w in res.get("data", []):
        if not _is_gemini_window(w):
            continue
        if IS_WINDOWS and allow_minimized and w.get("minimized"):
            return w
        bounds = w.get("bounds") or {}
        if (
            w.get("visible")
            and (IS_WINDOWS or w.get("accessible"))
            and float(bounds.get("width", 0)) >= 400
            and float(bounds.get("height", 0)) >= 300
        ):
            return w
    return None


def focused_app_summary() -> str:
    res = _run_ad_read_retry("list-windows", attempts=2)
    for w in res.get("data", []):
        if w.get("is_focused"):
            return f"{w.get('app_name')} ({w.get('id')})"
    return "unknown"


def _win_hwnd_from_id(win_id: str) -> int:
    raw = str(win_id).strip()
    if raw.startswith("w-"):
        raw = raw[2:]
    return int(raw)


@contextlib.contextmanager
def _win_preserve_foreground(win_id: str):
    if not IS_WINDOWS:
        yield
        return
    prev_hwnd = 0
    gem_hwnd = 0
    with contextlib.suppress(Exception):
        gem_hwnd = _win_hwnd_from_id(win_id)
        prev_hwnd = int(ctypes.windll.user32.GetForegroundWindow())
    try:
        yield
    finally:
        if prev_hwnd and prev_hwnd != gem_hwnd:
            with contextlib.suppress(Exception):
                cur_hwnd = int(ctypes.windll.user32.GetForegroundWindow())
                if cur_hwnd == gem_hwnd:
                    ctypes.windll.user32.SetForegroundWindow(prev_hwnd)


def _win_uia_ps(
    win_id: str,
    ps_body: str,
    timeout_sec: float = 15.0,
    env_vars: dict[str, str] | None = None,
) -> str | None:
    hwnd = _win_hwnd_from_id(win_id)
    script = (
        "$ErrorActionPreference = 'Stop'\n"
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n"
        "Add-Type -AssemblyName UIAutomationClient\n"
        "Add-Type -AssemblyName UIAutomationTypes\n"
        f"$root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]{hwnd})\n"
        "if ($null -eq $root) { Write-Output 'ERR:NO_ROOT'; exit 1 }\n"
        + ps_body
    )
    enc = base64.b64encode(script.encode("utf-16le")).decode("ascii")
    env = os.environ.copy()
    if env_vars:
        env.update(env_vars)
    try:
        proc = subprocess.run(
            ["powershell", "-NoProfile", "-NonInteractive", "-EncodedCommand", enc],
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            timeout=timeout_sec,
            env=env,
            creationflags=subprocess.CREATE_NO_WINDOW if IS_WINDOWS else 0,  # type: ignore[attr-defined]
        )
    except (subprocess.TimeoutExpired, OSError):
        return None
    if proc.returncode != 0:
        return None
    return (proc.stdout or "").strip()


def _win_invoke_link_by_url(win_id: str, target_url: str) -> bool:
    out = _win_uia_ps(
        win_id,
        """
$targetUrl = $env:GDD_TARGET_URL
$cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Hyperlink
)
foreach ($el in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
    $val = ''
    try {
        $val = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    } catch {
        continue
    }
    if ($val -eq $targetUrl) {
        $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Write-Output 'OK'
        exit 0
    }
}
Write-Output 'MISS'
""",
        env_vars={"GDD_TARGET_URL": str(target_url)},
    )
    return bool(out and out.endswith("OK"))


def _win_invoke_button(win_id: str, names: tuple[str, ...], pick_last: bool = True) -> bool:
    out = _win_uia_ps(
        win_id,
        f"""
$targets = @()
foreach ($item in ($env:GDD_BUTTON_NAMES_JSON | ConvertFrom-Json)) {{
    if ($null -ne $item) {{ $targets += [string]$item }}
}}
$cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Button
)
$hit = $null
foreach ($el in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {{
    if (-not $el.Current.IsOffscreen -and $el.Current.IsEnabled -and ($targets -contains $el.Current.Name)) {{
        $hit = $el
        if (-not {'$true' if pick_last else '$false'}) {{ break }}
    }}
}}
if ($null -ne $hit) {{
    try {{
        $hit.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Write-Output 'OK'
        exit 0
    }} catch {{}}
    try {{
        $hit.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
        Write-Output 'OK'
        exit 0
    }} catch {{}}
    try {{
        $hit.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
        Write-Output 'OK'
        exit 0
    }} catch {{}}
}}
Write-Output 'MISS'
""",
        env_vars={"GDD_BUTTON_NAMES_JSON": json.dumps(list(names), ensure_ascii=False)},
    )
    return bool(out and out.endswith("OK"))


def _win_set_textfield_via_uia(win_id: str, text: str) -> bool:
    """Writes arbitrarily long UTF-8 prompts on Windows via UIA ValuePattern using a temp file,
    completely bypassing Windows CreateProcessW 32KB command-line length limits.
    """
    tmp_path = ""
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", suffix=".txt", prefix="gdd-prompt-", delete=False
        ) as tf:
            tf.write(text)
            tmp_path = tf.name
        preferred = json.dumps(["问问 Gemini", "Ask Gemini", "向 Gemini 输入提示", "为 Gemini 输入提示"], ensure_ascii=False)
        out = _win_uia_ps(
            win_id,
            """
$content = [System.IO.File]::ReadAllText($env:GDD_PROMPT_FILE, [System.Text.Encoding]::UTF8)
$preferred = @()
foreach ($item in ($env:GDD_TF_NAMES_JSON | ConvertFrom-Json)) {
    if ($null -ne $item) { $preferred += [string]$item }
}
$cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Edit
)
$all = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
$target = $null
foreach ($el in $all) {
    if (-not $el.Current.IsOffscreen -and $el.Current.IsEnabled) {
        if ($preferred -contains $el.Current.Name) {
            $target = $el
            break
        }
        if ($null -eq $target) {
            $target = $el
        }
    }
}
if ($null -eq $target) { Write-Output 'NO_EDIT'; exit 0 }
try {
    $vp = $target.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    $vp.SetValue($content)
    Write-Output 'OK'
} catch {
    Write-Output 'ERR_SET'
}
""",
            timeout_sec=25.0,
            env_vars={"GDD_PROMPT_FILE": tmp_path, "GDD_TF_NAMES_JSON": preferred},
        )
        return bool(out and out.endswith("OK"))
    finally:
        if tmp_path:
            with contextlib.suppress(OSError):
                os.unlink(tmp_path)


def _run_ad_read_retry(
    *args: str,
    timeout_sec: float = 15.0,
    attempts: int = 3,
) -> dict[str, Any]:
    """Retries transient read-only AX/UIA errors (e.g. macOS AXError -25204 APP_UNRESPONSIVE)."""
    last_res: dict[str, Any] = {}
    for attempt in range(max(1, attempts)):
        res = run_ad(*args, timeout_sec=timeout_sec)
        if res.get("ok"):
            return res
        last_res = res
        err = res.get("error") if isinstance(res.get("error"), dict) else {}
        code = str(err.get("code") or "")
        retryable = bool((err.get("recovery") or {}).get("retryable"))
        if attempt + 1 < attempts and (retryable or code in ("APP_UNRESPONSIVE", "TIMEOUT")):
            wait_ms = int((err.get("recovery") or {}).get("retry_after_ms") or 0)
            delay = max(0.35 * (attempt + 1), min(2.0, wait_ms / 1000.0))
            time.sleep(delay)
            continue
        return res
    return last_res


def get_window_skeleton(win_id: str) -> dict[str, Any]:
    if IS_WINDOWS:
        res = _run_ad_read_retry(
            "snapshot", "--window-id", win_id, "--max-depth", "50", "--timeout-ms", "25000",
            timeout_sec=32.0,
            attempts=2,
        )
    else:
        res = _run_ad_read_retry(
            "snapshot", "--window-id", win_id, "--skeleton", "--timeout-ms", "15000",
            timeout_sec=22.0,
            attempts=3,
        )
    if not res.get("ok"):
        raise RuntimeError(f"读取 Gemini 窗口骨架失败: {res.get('error')}")
    return res["data"]["tree"]


def _launch_gemini_background() -> None:
    if IS_MACOS:
        subprocess.run(["open", "-g", "-a", GEMINI_APP_PATH], check=False)
        return
    if IS_WINDOWS:
        local_app = os.environ.get("LOCALAPPDATA", "")
        candidates = [
            Path(local_app) / "Google" / "Gemini" / "Gemini.exe",
            Path(local_app) / "Programs" / "Gemini" / "Gemini.exe",
            Path(local_app) / "Gemini" / "Gemini.exe",
        ]
        for exe in candidates:
            if exe.is_file():
                subprocess.Popen([str(exe)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                return


def ensure_window(need_sidebar: bool = True) -> tuple[str, dict[str, Any]]:
    win = find_main_gemini_window(allow_minimized=IS_WINDOWS)
    if not win:
        _launch_gemini_background()
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            time.sleep(0.6)
            win = find_main_gemini_window(allow_minimized=IS_WINDOWS)
            if win:
                break
    if not win:
        raise RuntimeError("无法在后台唤醒桌面端 Gemini 主窗口，请确认应用已安装并已登录账号。")

    if IS_WINDOWS and win.get("minimized") and win.get("app_name"):
        with contextlib.suppress(Exception):
            run_ad("restore", "--app", str(win["app_name"]), timeout_sec=10.0)
            time.sleep(0.8)
        win = find_main_gemini_window(allow_minimized=False) or win

    win_id = str(win["id"])
    skel = get_window_skeleton(win_id)
    if need_sidebar:
        if IS_WINDOWS:
            if not _find_node_by_name(skel, "近期对话", role="group") and not _find_node_by_name(
                skel, "Recent", role="group"
            ):
                opened = _win_invoke_button(
                    win_id, ("打开边栏", "主菜单", "Open sidebar", "Main menu"), pick_last=False
                )
                if not opened:
                    toggle_btn = (
                        find_ref_by_name(skel, "打开边栏", role="menubutton")
                        or find_ref_by_name(skel, "Open sidebar", role="menubutton")
                        or find_ref_by_name(skel, "主菜单", role="button")
                    )
                    if toggle_btn:
                        run_ad("click", toggle_btn)
                time.sleep(0.5)
                skel = get_window_skeleton(win_id)
        elif not find_outline_ref(skel):
            toggle_btn = (
                find_ref_by_name(skel, "打开/关闭边栏", role="button")
                or find_ref_by_name(skel, "Toggle sidebar", role="button")
                or find_ref_by_name(skel, "Open/close sidebar", role="button")
            )
            if toggle_btn:
                run_ad("click", toggle_btn)
                time.sleep(0.35)
                skel = get_window_skeleton(win_id)
    return win_id, skel


def _find_node_by_name(node: dict[str, Any], name: str, role: str | None = None) -> dict[str, Any] | None:
    if node.get("name") == name and (role is None or node.get("role") == role):
        return node
    for child in node.get("children", []):
        found = _find_node_by_name(child, name, role)
        if found:
            return found
    return None


def find_ref_by_name(node: dict[str, Any], name: str, role: str | None = None) -> str | None:
    if node.get("name") == name and (role is None or node.get("role") == role) and node.get("ref_id"):
        return str(node["ref_id"])
    for child in node.get("children", []):
        found = find_ref_by_name(child, name, role)
        if found:
            return found
    return None


def find_ref_by_native_id(node: dict[str, Any], native_val: str) -> tuple[str, dict[str, Any]] | None:
    nid = (node.get("native_id") or {}).get("value")
    if nid == native_val and node.get("ref_id"):
        return str(node["ref_id"]), node
    for child in node.get("children", []):
        found = find_ref_by_native_id(child, native_val)
        if found:
            return found
    return None


def find_new_chat_ref(skel: dict[str, Any]) -> str | None:
    for role in ("button", "link"):
        for label in ("发起新对话", "New chat"):
            ref = find_ref_by_name(skel, label, role=role)
            if ref:
                return ref
    return None


def find_temp_chat_ref(skel: dict[str, Any]) -> tuple[str, dict[str, Any]] | None:
    hit = find_ref_by_native_id(skel, "tempChat_button")
    if hit:
        return hit
    for label in ("开启临时对话", "关闭临时对话", "Temporary chat", "Exit temporary chat"):
        node = _find_node_by_name(skel, label, role="button")
        if node and node.get("ref_id"):
            return str(node["ref_id"]), node
    return None


def find_outline_ref(node: dict[str, Any]) -> str | None:
    if node.get("role") == "outline" and node.get("ref_id"):
        return str(node["ref_id"])
    for child in node.get("children", []):
        found = find_outline_ref(child)
        if found:
            return found
    return None


def find_right_pane_group(node: dict[str, Any]) -> dict[str, Any] | None:
    children = node.get("children", [])
    for idx, child in enumerate(children):
        if child.get("role") == "splitter" and idx + 1 < len(children):
            return children[idx + 1]
        found = find_right_pane_group(child)
        if found:
            return found
    return None


def is_temp_chat_active(skel: dict[str, Any]) -> bool:
    if IS_WINDOWS:
        if _find_node_by_name(skel, "关闭临时对话", role="button") or _find_node_by_name(
            skel, "Exit temporary chat", role="button"
        ):
            return True
        texts: list[str] = []

        def walk_win(n: dict[str, Any]) -> None:
            if n.get("role") == "group" and n.get("name") in ("侧边导航栏", "Side navigation", "Navigation", "Sidebar"):
                return
            if n.get("role") in ("statictext", "heading") and n.get("name"):
                texts.append(str(n["name"]))
            for c in n.get("children", []):
                walk_win(c)

        walk_win(skel)
        return any(
            t == "临时对话"
            or "Temporary chat" in t
            or "不会出现在近期对话" in t
            or "不会显示在近期对话" in t
            for t in texts
        )

    rp = find_right_pane_group(skel)
    if not rp:
        return False
    texts = []

    def walk(n: dict[str, Any]) -> None:
        if n.get("role") in ("statictext", "heading") and n.get("name"):
            texts.append(str(n["name"]))
        for c in n.get("children", []):
            walk(c)

    walk(rp)
    return any(
        t == "临时对话" or "Temporary chats" in t or "不会出现在近期对话" in t
        for t in texts
    )


def detect_current_model(skel: dict[str, Any]) -> str:
    hit = find_ref_by_native_id(skel, "tab_stop_model_selector")
    if hit:
        raw_name = str(hit[1].get("name") or "")
        return raw_name.replace("，选择模型", "").replace(", select model", "").strip() or raw_name

    def find_model_btn(n: dict[str, Any]) -> str | None:
        if n.get("role") == "menubutton" and n.get("name"):
            nm = str(n["name"])
            m_zh = re.search(r"当前模式为[“\"]([^”\"]+)[”\"]", nm)
            if m_zh:
                return m_zh.group(1).strip()
            m_en = re.search(r"current mode is [“\"']?([^”\"']+)[”\"']?", nm, re.IGNORECASE)
            if m_en:
                return m_en.group(1).strip()
            if "选择模型" in nm or "select model" in nm.lower():
                return nm.replace("，选择模型", "").replace(", select model", "").strip() or nm
        for c in n.get("children", []):
            found = find_model_btn(c)
            if found:
                return found
        return None

    return find_model_btn(skel) or "unknown"


def normalize_mode_arg(raw_mode: str | None, has_folder: bool) -> str:
    if raw_mode is None or str(raw_mode).strip() == "":
        if has_folder:
            return "task"
        return "ask" if IS_MACOS else "current"
    s = str(raw_mode).strip().lower()
    if s in ("ask", "chat", "对话", "对话模式", "聊天"):
        if has_folder:
            raise ValueError("挂载本地文件夹（folder）仅支持任务模式（mode='task'），不能与对话模式同时使用")
        return "ask"
    if s in ("task", "work", "assign", "agent", "任务", "任务模式", "工作", "工作模式"):
        if not IS_MACOS:
            raise ValueError("任务模式（mode='task'）目前仅支持 macOS 版 Gemini.app")
        return "task"
    if s in ("current", "keep", "保持", "当前"):
        if has_folder:
            if not IS_MACOS:
                raise ValueError("挂载本地文件夹（folder）目前仅支持 macOS 版 Gemini.app 任务模式")
            return "task"
        return "current"
    raise ValueError(f"不支持的模式参数 mode={raw_mode!r}，可选：ask（对话）/ task（任务）/ current（保持当前）")


def detect_current_mode(skel: dict[str, Any]) -> str:
    if not IS_MACOS:
        return "ask"
    assign_hit = find_ref_by_native_id(skel, "chat-input-mode-assign")
    if assign_hit and "selected" in (assign_hit[1].get("states") or []):
        return "task"
    ask_hit = find_ref_by_native_id(skel, "chat-input-mode-ask")
    if ask_hit and "selected" in (ask_hit[1].get("states") or []):
        return "ask"
    if assign_hit or ask_hit:
        return "ask"
    return "unknown"


def switch_mode_macos(
    win_id: str,
    target_mode: str,
    skel: dict[str, Any] | None = None,
) -> tuple[str, dict[str, Any]]:
    if skel is None:
        skel = get_window_skeleton(win_id)
    cur = detect_current_mode(skel)
    if not IS_MACOS or target_mode == "current" or cur == target_mode:
        return cur, skel

    nid = "chat-input-mode-assign" if target_mode == "task" else "chat-input-mode-ask"
    hit = find_ref_by_native_id(skel, nid)
    if not hit:
        labels = ("任务", "Task", "Assign") if target_mode == "task" else ("对话", "Ask", "Chat")
        ref = None
        for label in labels:
            ref = find_ref_by_name(skel, label, role="button")
            if ref:
                break
        if not ref:
            if target_mode == "task":
                raise RuntimeError("当前桌面端 Gemini 界面未检测到「任务」模式切换按钮（chat-input-mode-assign）")
            return cur, skel
    else:
        ref = hit[0]

    res = run_ad("click", ref)
    if not res.get("ok"):
        raise RuntimeError(f"切换桌面端模式到 {target_mode} 失败: {res.get('error')}")
    time.sleep(0.35)
    skel_after = get_window_skeleton(win_id)
    new_mode = detect_current_mode(skel_after)
    if new_mode != target_mode:
        raise RuntimeError(f"已点击模式切换按钮，但桌面端仍处于 {new_mode} 模式（目标：{target_mode}）")
    return new_mode, skel_after


def _canonical_model_key(raw: str) -> str:
    s = str(raw or "").strip().lower()
    for canon, aliases in MODEL_ALIASES.items():
        if s == canon or any(a == s or a in s for a in aliases):
            return canon
    return s


def _model_matches(display_name: str, target_model: str) -> bool:
    if not target_model:
        return True
    disp_low = str(display_name or "").strip().lower()
    targ_low = str(target_model).strip().lower()
    if not disp_low:
        return False
    if disp_low == targ_low or (len(targ_low) >= 2 and targ_low in disp_low):
        return True
    c_disp = _canonical_model_key(disp_low)
    c_targ = _canonical_model_key(targ_low)
    return bool(c_targ and c_disp == c_targ)


def _has_popover_descendant(node: dict[str, Any]) -> bool:
    if node.get("role") == "popover":
        return True
    return any(_has_popover_descendant(c) for c in node.get("children", []) if isinstance(c, dict))


def switch_model_macos(
    win_id: str,
    target_model: str | None,
    skel: dict[str, Any] | None = None,
) -> tuple[str, dict[str, Any]]:
    if skel is None:
        skel = get_window_skeleton(win_id)
    cur_model = detect_current_model(skel)
    if not target_model or not str(target_model).strip():
        return cur_model, skel
    wanted = str(target_model).strip()
    if _model_matches(cur_model, wanted):
        return cur_model, skel

    if not IS_MACOS:
        return cur_model, skel

    hit = find_ref_by_native_id(skel, "tab_stop_model_selector")
    if not hit:
        raise RuntimeError("未找到桌面端 Gemini 模型选择器控件（tab_stop_model_selector）")
    ms_ref, ms_node = hit

    opened_here = False
    if not _has_popover_descendant(ms_node):
        click_open = run_ad("click", ms_ref)
        if not click_open.get("ok"):
            raise RuntimeError(f"打开模型选择器失败: {click_open.get('error')}")
        opened_here = True
        time.sleep(0.35)

    try:
        sub_res = _run_ad_read_retry(
            "snapshot", "--root", ms_ref, "--max-depth", "5", "--timeout-ms", "8000",
            timeout_sec=15.0,
            attempts=2,
        )
        if not sub_res.get("ok"):
            raise RuntimeError(f"读取模型列表失败: {sub_res.get('error')}")

        candidates: list[dict[str, Any]] = []

        def walk_pop(n: dict[str, Any], in_popover: bool = False) -> None:
            role = n.get("role")
            if role == "popover":
                in_popover = True
            if in_popover and role == "button" and n.get("ref_id"):
                nm = str(n.get("name") or "").strip()
                if nm and nm not in ("思考等级", "Thinking level"):
                    candidates.append({"name": nm, "ref_id": str(n["ref_id"]), "states": n.get("states") or []})
            for c in n.get("children", []):
                walk_pop(c, in_popover)

        walk_pop(sub_res["data"]["tree"], False)
        matched = next((c for c in candidates if _model_matches(c["name"], wanted)), None)
        if not matched:
            avail = " / ".join(c["name"] for c in candidates) or "无可用选项"
            cur_mode = detect_current_mode(skel)
            raise ValueError(
                f"未在当前模式（{cur_mode}）的模型列表中找到 {wanted!r}；当前可选模型：{avail}"
            )

        pick_res = run_ad("click", matched["ref_id"])
        if not pick_res.get("ok"):
            raise RuntimeError(f"选择模型 {matched['name']!r} 失败: {pick_res.get('error')}")
        opened_here = False
    except Exception:
        if opened_here:
            with contextlib.suppress(Exception):
                run_ad("click", ms_ref)
        raise

    time.sleep(0.4)
    skel_after = get_window_skeleton(win_id)
    new_model = detect_current_model(skel_after)
    if new_model != "unknown" and not _model_matches(new_model, wanted):
        raise RuntimeError(f"已点击模型 {matched['name']!r}，但当前模型仍为 {new_model!r}（可能受账号权限或额度限制）")
    return new_model, skel_after


def _collect_right_pane_buttons(skel: dict[str, Any]) -> list[dict[str, Any]]:
    rp = find_right_pane_group(skel)
    if not rp:
        return []
    btns: list[dict[str, Any]] = []

    def walk(n: dict[str, Any]) -> None:
        if n.get("role") == "button":
            btns.append(n)
        for c in n.get("children", []):
            walk(c)

    walk(rp)
    return btns


def detect_attached_folder(skel: dict[str, Any]) -> str | None:
    if not IS_MACOS:
        return None
    btns = _collect_right_pane_buttons(skel)
    for idx, b in enumerate(btns):
        nm = str(b.get("name") or "")
        if nm in ("移除", "Remove") and idx + 1 < len(btns):
            nxt = str(btns[idx + 1].get("name") or "").strip()
            if nxt and nxt not in ("共享屏幕", "Share screen", "文件夹", "Folder", "附加", "Attach"):
                return nxt
    return None


def detach_folder_macos(win_id: str, skel: dict[str, Any] | None = None) -> dict[str, Any]:
    if skel is None:
        skel = get_window_skeleton(win_id)
    if not IS_MACOS:
        return skel
    for b in _collect_right_pane_buttons(skel):
        if str(b.get("name") or "") in ("移除", "Remove") and b.get("ref_id"):
            run_ad("click", str(b["ref_id"]))
            time.sleep(0.35)
            return get_window_skeleton(win_id)
    return skel


def _parse_folder_menu_entries(menu_tree: dict[str, Any]) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []

    def walk(n: dict[str, Any]) -> None:
        if n.get("role") == "menuitem" and n.get("ref_id"):
            nid = (n.get("native_id") or {}).get("value", "")
            states = n.get("states") or []
            val = str(n.get("value") or "").strip()
            nm = str(n.get("name") or "").strip()
            if (
                nid != "performAction"
                and "disabled" not in states
                and val
                and (val.startswith("/") or val.startswith("~"))
            ):
                resolved = str(Path(val).expanduser().resolve())
                entries.append(
                    {
                        "name": nm or Path(resolved).name,
                        "value": val,
                        "resolved": resolved,
                        "ref_id": str(n["ref_id"]),
                    }
                )
        for c in n.get("children", []):
            if isinstance(c, dict):
                walk(c)

    walk(menu_tree)
    return entries


def _dismiss_folder_menu_macos(
    proc: subprocess.Popen[str],
    win_id: str,
    skel: dict[str, Any],
) -> None:
    with contextlib.suppress(Exception):
        assign_hit = find_ref_by_native_id(skel, "chat-input-mode-assign")
        if assign_hit:
            run_ad("click", assign_hit[0], timeout_sec=5.0)
    with contextlib.suppress(Exception):
        proc.communicate(timeout=4.0)
    if proc.poll() is None:
        with contextlib.suppress(Exception):
            proc.kill()
            proc.communicate(timeout=2.0)


def _open_folder_menu_macos(
    win_id: str,
    skel: dict[str, Any],
) -> tuple[subprocess.Popen[str], list[dict[str, Any]]]:
    for attempt in range(2):
        if attempt > 0:
            time.sleep(0.5)
            skel = get_window_skeleton(win_id)
        folder_btn = next(
            (
                b
                for b in _collect_right_pane_buttons(skel)
                if str(b.get("name") or "") in ("文件夹", "Folder", "Folders") and b.get("ref_id")
            ),
            None,
        )
        if not folder_btn:
            raise RuntimeError("当前界面未找到「文件夹」按钮，请确认已切换至 macOS 任务模式且处于新建任务界面")

        proc = subprocess.Popen(
            [AGENT_DESKTOP, "click", str(folder_btn["ref_id"])],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        menu_tree: dict[str, Any] | None = None
        for _ in range(14):
            time.sleep(0.25)
            res = run_ad("snapshot", "--app", "Gemini", "--surface", "menu", "--timeout-ms", "2500")
            if res.get("ok") and (res.get("data") or {}).get("tree"):
                menu_tree = res["data"]["tree"]
                break
            if proc.poll() is not None:
                break
        if menu_tree:
            # Brief settle + fresh snapshot so dynamic scrollarea menuitems do not go STALE_REF
            time.sleep(0.25)
            settled = run_ad("snapshot", "--app", "Gemini", "--surface", "menu", "--timeout-ms", "2500")
            if settled.get("ok") and (settled.get("data") or {}).get("tree"):
                menu_tree = settled["data"]["tree"]
            return proc, _parse_folder_menu_entries(menu_tree)
        _dismiss_folder_menu_macos(proc, win_id, skel)

    raise RuntimeError("点击「文件夹」按钮后未检测到原生文件夹列表菜单")


def list_authorized_folders_macos(
    win_id: str,
    skel: dict[str, Any] | None = None,
) -> tuple[list[dict[str, str]], str | None]:
    if not IS_MACOS:
        return [], "仅 macOS 版 Gemini.app 支持任务模式本地文件夹列表"
    if skel is None:
        skel = get_window_skeleton(win_id)
    orig_mode = detect_current_mode(skel)
    orig_folder = detect_attached_folder(skel)
    if orig_folder:
        return (
            [],
            f"当前界面已挂载文件夹「{orig_folder}」；为不打扰当前会话，未自动移除挂载。切至空白任务页后再次自检可列出完整已授权文件夹清单。",
        )
    if orig_mode == "unknown":
        return (
            [],
            "当前窗口停留在已有对话页，界面无「任务/文件夹」入口；为不打扰当前阅读内容，未自动跳转。切至新对话页后再次自检即可列出已授权清单。",
        )
    switched = False
    try:
        if orig_mode != "task":
            _, skel = switch_mode_macos(win_id, "task", skel=skel)
            switched = True
        proc, entries = _open_folder_menu_macos(win_id, skel)
        _dismiss_folder_menu_macos(proc, win_id, skel)
        return [{"name": e["name"], "value": e["value"], "resolved": e["resolved"]} for e in entries], None
    except Exception as exc:
        return [], f"未能无感读取文件夹菜单（{exc}）"
    finally:
        if switched and orig_mode in ("ask", "task"):
            with contextlib.suppress(Exception):
                switch_mode_macos(win_id, orig_mode)


def attach_folder_macos(
    win_id: str,
    target_folder: str | None,
    skel: dict[str, Any] | None = None,
    disallowed_folders: list[str] | None = None,
) -> tuple[str | None, dict[str, Any]]:
    if skel is None:
        skel = get_window_skeleton(win_id)
    if not IS_MACOS:
        if target_folder:
            raise ValueError("挂载本地文件夹（folder）目前仅支持 macOS 版 Gemini.app 任务模式")
        return None, skel

    # Detach any existing folder chip first so we always mount the exact target cleanly
    if detect_attached_folder(skel):
        skel = detach_folder_macos(win_id, skel=skel)

    if not target_folder or not str(target_folder).strip():
        return None, skel

    raw_target = str(target_folder).strip()
    is_path_like = ("/" in raw_target) or raw_target.startswith("~")
    resolved_target = ""

    if is_path_like:
        resolved_target = validate_mount_folder_path(raw_target)
        if not Path(resolved_target).exists() or not Path(resolved_target).is_dir():
            raise ValueError(f"目标文件夹不存在或不是目录: {resolved_target}")

    def find_match(items: list[dict[str, Any]]) -> dict[str, Any] | None:
        for entry in items:
            if is_path_like and entry["resolved"] == resolved_target:
                return entry
            if not is_path_like and entry["name"].lower() == raw_target.lower():
                return entry
        return None

    last_err: Any = None
    for attempt in range(2):
        proc, entries = _open_folder_menu_macos(win_id, skel)
        matched = find_match(entries)

        if not matched:
            _dismiss_folder_menu_macos(proc, win_id, skel)
            avail = "、".join(f"{e['name']} ({e['value']})" for e in entries) or "无"
            parent_hint = ""
            if is_path_like:
                parent_match = next(
                    (e for e in entries if resolved_target.startswith(e["resolved"].rstrip("/") + "/")),
                    None,
                )
                if parent_match:
                    parent_hint = (
                        f"；提示：该路径位于已授权目录 {parent_match['value']} 下，可改挂该父目录并在提示词中指定子路径，"
                    )
            raise ValueError(
                f"目标目录 {raw_target!r} 尚未在桌面端 Gemini.app 中授权。当前已授权目录：{avail}。{parent_hint}"
                "请先在 Gemini.app 任务模式点击「文件夹 → 添加新文件夹…」手动授权一次，之后即可全自动无感挂载。"
            )

        # Always validate resolved path even when matched by short folder name
        try:
            safe_resolved = validate_mount_folder_path(matched["resolved"])
            for prev_folder in disallowed_folders or []:
                if _paths_overlap(safe_resolved, prev_folder):
                    raise ValueError(
                        f"安全红线拦截：目标目录 {safe_resolved} 与同批前序任务已挂载目录 {prev_folder} 存在相同或父子包含关系，已中止挂载以防并发写冲突"
                    )
        except ValueError:
            _dismiss_folder_menu_macos(proc, win_id, skel)
            raise

        click_res = run_ad("click", matched["ref_id"])
        if not click_res.get("ok") and (click_res.get("error") or {}).get("code") == "STALE_REF":
            # Menu may still be open with refreshed refs; try once on live menu before reopening
            live_m = run_ad("snapshot", "--app", "Gemini", "--surface", "menu", "--timeout-ms", "2000")
            if live_m.get("ok") and (live_m.get("data") or {}).get("tree"):
                m2 = find_match(_parse_folder_menu_entries(live_m["data"]["tree"]))
                if m2:
                    click_res = run_ad("click", m2["ref_id"])

        with contextlib.suppress(Exception):
            proc.communicate(timeout=4.0)
        if proc.poll() is None:
            with contextlib.suppress(Exception):
                proc.kill()
                proc.communicate(timeout=2.0)

        if click_res.get("ok"):
            # SwiftUI folder chip rendering can lag ~0.8-1.5s after menu click; poll up to ~3.2s
            for _ in range(8):
                time.sleep(0.4)
                skel_after = get_window_skeleton(win_id)
                attached = detect_attached_folder(skel_after)
                if attached:
                    return safe_resolved, skel_after
            last_err = "已点击文件夹但未检测到挂载标签"
        else:
            last_err = click_res.get("error")

        if attempt == 0:
            time.sleep(0.4)
            skel = get_window_skeleton(win_id)
            if detect_attached_folder(skel):
                return safe_resolved, skel

    raise RuntimeError(f"点击已授权文件夹 {raw_target!r} 失败: {last_err}")


def _get_windows_doc_url(node: dict[str, Any]) -> str:
    if node.get("role") == "document" and str(node.get("value") or "").startswith("https://gemini.google.com"):
        return str(node["value"]).strip()
    for c in node.get("children", []):
        if isinstance(c, dict):
            hit = _get_windows_doc_url(c)
            if hit:
                return hit
    return ""


def _list_windows_sidebar_convs(
    skel: dict[str, Any],
    limit: int = 5,
    target_conv_id: str | None = None,
) -> list[dict[str, Any]]:
    cur_doc_url = _get_windows_doc_url(skel)
    recent_grp = _find_node_by_name(skel, "近期对话", role="group") or _find_node_by_name(
        skel, "Recent", role="group"
    )
    if not recent_grp:
        return []
    items: list[dict[str, Any]] = []
    max_scan = 24 if target_conv_id else max(limit + 3, 8)
    for row in (recent_grp.get("children") or [])[:max_scan]:
        link = None
        for ch in row.get("children", []):
            if ch.get("role") == "link" and (ch.get("value") or ch.get("name")):
                link = ch
                break
        if not link:
            continue
        title = str(link.get("name") or "").strip()
        url = str(link.get("value") or "").strip()
        m_hex = re.search(r"/app/([0-9a-fA-F]+)", url)
        if m_hex:
            cid = f"sidebar.conversation.c_{m_hex.group(1)}"
        elif url:
            cid = f"win:{url}"
        elif title:
            cid = f"win:{title}"
        else:
            continue
        states = link.get("states") or []
        is_sel = bool((cur_doc_url and url and cur_doc_url == url) or "selected" in states or "current" in states)
        entry = {
            "conv_id": cid,
            "url": url,
            "title": title or "新对话",
            "ref_id": link.get("ref_id"),
            "selected": is_sel,
            "ready_badge": title.endswith("，准备就绪") or title.endswith(", ready"),
        }
        items.append(entry)
        if target_conv_id and cid == target_conv_id:
            return items
        if not target_conv_id and len(items) >= limit:
            break
    return items


def list_top_sidebar_convs(
    win_id: str,
    limit: int = 5,
    skel: dict[str, Any] | None = None,
    target_conv_id: str | None = None,
) -> list[dict[str, Any]]:
    """O(1) constant-time top-K sidebar conversation reader.
    Reads depth-1 `treeitem`s on `outline` (macOS) or `近期对话` group (Windows).
    """
    if skel is None:
        skel = get_window_skeleton(win_id)
    if IS_WINDOWS:
        return _list_windows_sidebar_convs(skel, limit=limit, target_conv_id=target_conv_id)
    outline_ref = find_outline_ref(skel)
    if not outline_ref:
        return []

    d1_res = _run_ad_read_retry(
        "snapshot", "--root", outline_ref, "--max-depth", "1", "--timeout-ms", "10000",
        timeout_sec=16.0,
        attempts=2,
    )
    if not d1_res.get("ok"):
        return []

    treeitems = (d1_res["data"]["tree"].get("children") or [])
    items: list[dict[str, Any]] = []
    seen_ids: set[str] = set()

    def scan_row(ti: dict[str, Any]) -> bool:
        ti_ref = ti.get("ref_id")
        if not ti_ref:
            return False
        sub_res = run_ad("snapshot", "--root", str(ti_ref), "--max-depth", "3", "--timeout-ms", "3000")
        if not sub_res.get("ok"):
            return False
        found = False
        for c1 in sub_res["data"]["tree"].get("children", []):
            for c2 in c1.get("children", []):
                nid = (c2.get("native_id") or {}).get("value", "")
                if nid.startswith("sidebar.conversation.") and c2.get("role") == "button" and nid not in seen_ids:
                    seen_ids.add(nid)
                    states = c2.get("states") or []
                    name = str(c2.get("name") or "")
                    items.append(
                        {
                            "conv_id": nid,
                            "title": name,
                            "ref_id": c2.get("ref_id"),
                            "selected": "selected" in states,
                            "ready_badge": name.endswith("，准备就绪") or name.endswith(", ready"),
                            "needs_attention": name.endswith("，需要注意") or name.endswith(", needs attention"),
                        }
                    )
                    found = True
        return found

    # Fast path: locate the last expanded section header near the top (e.g. "全部/Recent" above conversations)
    # so we skip static nav rows in O(1) without assuming a fixed row count across account tiers.
    expanded_indices = [
        i for i, ti in enumerate(treeitems[:16]) if "expanded" in (ti.get("states") or [])
    ]
    start_idx = (expanded_indices[-1] + 1) if expanded_indices else 0
    window_size = max(limit + 6, 22 if target_conv_id else limit + 4)

    hit_fast = False
    if start_idx > 0 and start_idx < len(treeitems):
        if scan_row(treeitems[start_idx]):
            hit_fast = True
            if target_conv_id and any(it["conv_id"] == target_conv_id for it in items):
                return items
            if not target_conv_id and len(items) >= limit:
                return items
            for ti in treeitems[start_idx + 1 : min(len(treeitems), start_idx + window_size)]:
                scan_row(ti)
                if target_conv_id and any(it["conv_id"] == target_conv_id for it in items):
                    return items
                if not target_conv_id and len(items) >= limit:
                    return items

    if not hit_fast:
        # Universal fallback: scan from index 0 so accounts with fewer nav rows never miss newest chats
        max_fallback = min(len(treeitems), max(28 if target_conv_id else 18, limit + 14))
        for idx, ti in enumerate(treeitems[:max_fallback]):
            if idx == start_idx and start_idx > 0:
                continue
            scan_row(ti)
            if target_conv_id and any(it["conv_id"] == target_conv_id for it in items):
                return items
            if not target_conv_id and len(items) >= limit:
                break

    return items


def _make_safe_fence(text: str) -> str:
    runs = re.findall(r"`+", text)
    max_len = max((len(r) for r in runs), default=3)
    return "`" * max(4, max_len + 1)


def build_prompt_with_context_files(base_prompt: str, context_files: list[Any]) -> tuple[str, list[str]]:
    if not context_files:
        return base_prompt, []

    attached_paths: list[str] = []
    sections: list[str] = []
    total_chars = 0

    for raw_item in context_files:
        if isinstance(raw_item, str):
            raw_path = raw_item
            start_line = None
            end_line = None
        elif isinstance(raw_item, dict):
            raw_path = str(raw_item.get("path") or "")
            start_line = raw_item.get("start_line")
            end_line = raw_item.get("end_line")
        else:
            raise ValueError(f"无效的 context_files 项: {raw_item}")

        raw_path = str(raw_path or "").strip()
        if not raw_path:
            raise ValueError("参考文件路径不能为空")
        if _is_windows_unc_or_device_path(raw_path):
            raise ValueError(f"安全红线拦截：禁止读取网络共享（UNC）或系统设备路径 ({raw_path})")
        if _is_sensitive_path(raw_path):
            raise ValueError(f"安全红线拦截：禁止将疑似凭据或密钥文件拼入外派提示词 ({Path(raw_path).name})")

        resolved = Path(raw_path).expanduser().resolve()
        path_str = str(resolved)
        if _is_windows_unc_or_device_path(path_str):
            raise ValueError(f"安全红线拦截：禁止读取网络共享（UNC）或系统设备路径 ({path_str})")
        if _is_sensitive_path(path_str):
            raise ValueError(f"安全红线拦截：禁止将疑似凭据或密钥文件拼入外派提示词 ({resolved.name})")
        if not resolved.exists() or not resolved.is_file():
            raise ValueError(f"参考文件不存在或不是普通文件: {path_str}")

        with resolved.open("rb") as fh:
            raw_bytes = fh.read(MAX_CONTEXT_FILE_READ_BYTES + 1)
        if b"\x00" in raw_bytes[:8192]:
            raise ValueError(f"不支持将二进制文件拼入文本提示词: {resolved.name}")
        truncated_bytes = len(raw_bytes) > MAX_CONTEXT_FILE_READ_BYTES
        text = raw_bytes[:MAX_CONTEXT_FILE_READ_BYTES].decode("utf-8", errors="replace")
        if truncated_bytes:
            text += "\n...[原文件超过 2MB 读取上限，已自动截断]..."

        if start_line is not None or end_line is not None:
            lines = text.splitlines()
            s_val = int(start_line) if start_line is not None else 1
            if s_val < 1:
                raise ValueError(f"context_files 的 start_line 必须 >= 1 ({resolved.name})")
            e_val = int(end_line) if end_line is not None else len(lines)
            if e_val < s_val:
                raise ValueError(f"context_files 的 end_line ({e_val}) 不能小于 start_line ({s_val})")
            text = "\n".join(lines[s_val - 1 : e_val])

        remaining = MAX_CONTEXT_CHARS_PER_TASK - total_chars
        if remaining <= 0:
            break
        if len(text) > remaining:
            text = text[:remaining] + "\n...[后文因单次长度上限截断]..."
        total_chars += len(text)
        attached_paths.append(path_str)
        fence = _make_safe_fence(text)
        sections.append(f"### 参考文件：{resolved.name}\n{fence}text\n{text}\n{fence}")

    merged = (
        f"{base_prompt.rstrip()}\n\n"
        "---\n"
        "以下为本地参考文件原文，请严格基于这些材料完成上述任务：\n\n"
        + "\n\n".join(sections)
    )
    return merged, attached_paths


_IGNORED_REPO_DIRS_LOWER = {d.lower() for d in IGNORED_REPO_DIRS}
_IGNORED_REPO_FILENAMES_LOWER = {n.lower() for n in IGNORED_REPO_FILENAMES}
_NULL_DEVICE = "NUL" if IS_WINDOWS else "/dev/null"


def _run_git(repo_root: Path, git_args: list[str], timeout_sec: float = 10.0) -> tuple[int, str]:
    git_bin = shutil.which("git")
    if not git_bin:
        return -1, ""
    env = os.environ.copy()
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    try:
        cp = subprocess.run(
            [
                git_bin,
                "--no-optional-locks",
                "--literal-pathspecs",
                "-c",
                "core.quotepath=false",
                "-c",
                "core.fsmonitor=false",
                "-c",
                f"core.hooksPath={_NULL_DEVICE}",
                "-c",
                "diff.external=",
                "-c",
                "core.pager=cat",
                "-c",
                "protocol.file.allow=never",
                "-c",
                "filter.lfs.smudge=",
                "-c",
                "filter.lfs.process=",
                "-C",
                str(repo_root),
                *git_args,
            ],
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            timeout=timeout_sec,
            env=env,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if IS_WINDOWS else 0,
        )
        return cp.returncode, cp.stdout
    except Exception:
        return -1, ""


_IO_REPARSE_TAG_MOUNT_POINT = 0xA0000003
_IO_REPARSE_TAG_SYMLINK = 0xA000000C


def _is_link_or_junction(path: Path) -> bool:
    try:
        if path.is_symlink():
            return True
        isjunction = getattr(os.path, "isjunction", None)
        if isjunction is not None:
            return bool(isjunction(str(path)))
        if IS_WINDOWS:
            st = os.lstat(str(path))
            reparse_tag = getattr(st, "st_reparse_tag", 0)
            return reparse_tag in (_IO_REPARSE_TAG_MOUNT_POINT, _IO_REPARSE_TAG_SYMLINK)
        return False
    except (FileNotFoundError, NotADirectoryError):
        return False
    except OSError:
        return True


def _classify_repo_rel_path(repo_root_resolved: Path, raw_rel: str) -> tuple[str | None, str]:
    rel = str(raw_rel or "").replace("\\", "/")
    while rel.startswith("./"):
        rel = rel[2:]
    rel = rel.rstrip("/")
    if not rel:
        return None, "unsafe"

    posix = PurePosixPath(rel)
    if posix.is_absolute() or re.match(r"^[A-Za-z]:", rel) or ".." in posix.parts:
        return None, "unsafe"

    if _is_sensitive_path(rel):
        return rel, "sensitive"

    candidate = repo_root_resolved / posix
    cur = repo_root_resolved
    has_link = False
    for part in posix.parts:
        cur = cur / part
        if _is_link_or_junction(cur):
            has_link = True
            break

    try:
        resolved = candidate.resolve()
    except OSError:
        return None, "unsafe"

    if has_link or not _is_subpath(resolved, repo_root_resolved):
        if _is_sensitive_path(str(resolved)):
            return rel, "sensitive"
        return None, "unsafe"

    try:
        resolved_rel = resolved.relative_to(repo_root_resolved).as_posix()
    except ValueError:
        return None, "unsafe"

    if _is_sensitive_path(resolved_rel):
        return rel, "sensitive"

    return rel, "ok"


def _is_ignored_repo_file(rel_posix: str) -> bool:
    parts = PurePosixPath(rel_posix).parts
    if any(part.lower() in _IGNORED_REPO_DIRS_LOWER for part in parts[:-1]):
        return True
    name = parts[-1] if parts else rel_posix
    lower_name = name.lower()
    if lower_name in _IGNORED_REPO_FILENAMES_LOWER:
        return True
    if lower_name.endswith((".min.js", ".min.css")):
        return True
    ext = PurePosixPath(lower_name).suffix
    if ext in IGNORED_REPO_EXTS:
        return True
    return False


_GLOB_REGEX_CACHE: dict[str, re.Pattern[str]] = {}


def _glob_to_regex(pat: str) -> re.Pattern[str]:
    # Collapse repeated stars (*** -> **) and adjacent **/ (**/ **/ -> **/) to prevent ReDoS
    norm_pat = re.sub(r"/{2,}", "/", pat)
    norm_pat = re.sub(r"\*{3,}", "**", norm_pat)
    norm_pat = re.sub(r"(?:^|(?<=/))(?:\*\*/){2,}", "**/", norm_pat)

    cached = _GLOB_REGEX_CACHE.get(norm_pat)
    if cached is not None:
        return cached

    n = len(norm_pat)
    i = 0
    parts: list[str] = ["^"]
    while i < n:
        if norm_pat[i:] == "/**":
            # Require at least one slash after prefix so `bin/dispatch/**` does not match plain file `bin/dispatch`
            parts.append("/.*")
            i += 3
            break
        if norm_pat[i : i + 3] == "**/" and (i == 0 or norm_pat[i - 1] == "/"):
            if i + 3 == n:
                parts.append(".*")
            else:
                parts.append("(?:.+/)?")
            i += 3
            continue
        if norm_pat[i : i + 2] == "**":
            parts.append(".*")
            i += 2
            continue
        ch = norm_pat[i]
        if ch == "/" and i == n - 1:
            parts.append("/.*")
            i += 1
        elif ch == "*":
            parts.append("[^/]*")
            i += 1
        elif ch == "?":
            parts.append("[^/]")
            i += 1
        elif ch == "[":
            j = i + 1
            if j < n and norm_pat[j] in ("!", "^"):
                j += 1
            if j < n and norm_pat[j] == "]":
                j += 1
            while j < n and norm_pat[j] != "]":
                j += 1
            if j >= n:
                parts.append(r"\[")
                i += 1
            else:
                raw_stuff = norm_pat[i + 1 : j]
                negated = raw_stuff.startswith(("!", "^"))
                body_stuff = raw_stuff[1:] if negated else raw_stuff
                body_stuff = body_stuff.replace("\\", r"\\").replace("[", r"\[")
                if negated:
                    # Insert '/' right after '^' so a trailing literal '-' (e.g. [!a-]) never becomes a range
                    inner = "^/" + body_stuff if "/" not in body_stuff else "^" + body_stuff
                    candidate = f"[{inner}]"
                else:
                    # Negative lookahead prevents positive ranges like [.-9] from ever matching '/'
                    candidate = f"(?:(?!/)[{body_stuff}])"
                try:
                    re.compile(candidate)
                except re.error:
                    parts.append(re.escape(norm_pat[i : j + 1]))
                else:
                    parts.append(candidate)
                i = j + 1
        else:
            parts.append(re.escape(ch))
            i += 1

    parts.append("$")
    compiled = re.compile("".join(parts))
    _GLOB_REGEX_CACHE[norm_pat] = compiled
    return compiled


def _match_repo_globs(rel_posix: str, globs: list[str]) -> bool:
    if not globs:
        return True
    basename = PurePosixPath(rel_posix).name
    for raw_pat in globs:
        pat = str(raw_pat or "").strip().replace("\\", "/")
        if not pat:
            continue
        pat = re.sub(r"/{2,}", "/", pat)
        if pat in ("/", "./", "."):
            return True
        anchored = pat.startswith("/") or pat.startswith("./")
        while pat.startswith("./") or pat.startswith("/"):
            if pat.startswith("./"):
                pat = pat[2:]
            else:
                pat = pat.lstrip("/")
        if not pat:
            return True
        if pat.endswith("/") and not any(ch in pat for ch in "*?["):
            if rel_posix.startswith(pat):
                return True
            continue
        regex = _glob_to_regex(pat)
        if anchored or "/" in pat:
            if regex.match(rel_posix):
                return True
        else:
            if regex.match(rel_posix) or regex.match(basename):
                return True
    return False


def _repo_file_priority(rel_posix: str, changed_set: set[str]) -> tuple[int, int, str]:
    lower = rel_posix.lower()
    name = PurePosixPath(lower).name
    if rel_posix in changed_set:
        return (0, rel_posix.count("/"), rel_posix)
    if name in ("readme.md", "readme.txt", "agents.md", "package.json", "pyproject.toml", "cargo.toml", "go.mod"):
        return (1, rel_posix.count("/"), rel_posix)
    return (2, rel_posix.count("/"), rel_posix)


def _list_repo_candidate_files(repo_root: Path, is_git: bool) -> tuple[list[str], set[str]]:
    repo_root_resolved = repo_root.resolve()
    raw_rels: list[str] = []
    if is_git:
        rc, out = _run_git(
            repo_root_resolved,
            ["ls-files", "--cached", "--others", "--exclude-standard", "-z"],
        )
        if rc != 0:
            raise RuntimeError(f"无法通过 git ls-files 列出仓库文件（目录: {repo_root_resolved}，退出码: {rc}）")
        for item in out.split("\x00"):
            if item:
                raw_rels.append(item.replace("\\", "/"))
    else:
        for dirpath, dirnames, filenames in os.walk(repo_root_resolved, followlinks=False):
            dp = Path(dirpath)
            dirnames[:] = sorted(
                d
                for d in dirnames
                if d.lower() not in _IGNORED_REPO_DIRS_LOWER
                and d.lower() != ".git"
                and not _is_link_or_junction(dp / d)
            )
            for fname in sorted(filenames):
                full = dp / fname
                try:
                    rel = full.relative_to(repo_root_resolved).as_posix()
                except ValueError:
                    continue
                raw_rels.append(rel)

    eligible: list[str] = []
    skipped_sensitive_paths: set[str] = set()
    seen: set[str] = set()
    for rel in raw_rels:
        if rel in seen or _is_ignored_repo_file(rel):
            continue
        seen.add(rel)
        rel_norm, kind = _classify_repo_rel_path(repo_root_resolved, rel)
        if kind == "sensitive":
            if rel_norm:
                skipped_sensitive_paths.add(rel_norm)
            continue
        if kind != "ok" or not rel_norm:
            continue
        full = (repo_root_resolved / rel_norm).resolve()
        if full.is_file():
            eligible.append(rel_norm)
    return eligible, skipped_sensitive_paths


def _normalize_git_diff_arg(raw_git_diff: Any) -> str | None:
    if raw_git_diff is None or raw_git_diff is False:
        return None
    if raw_git_diff is True:
        return "working"
    val = str(raw_git_diff).strip()
    if not val or val.lower() in ("false", "0", "none", "no"):
        return None
    if val.lower() in ("true", "1", "yes", "working", "worktree"):
        return "working"
    if val.lower() in ("staged", "cached"):
        return "staged"
    if not GIT_REF_RE.fullmatch(val):
        raise ValueError(f"非法的 git_diff 版本范围参数: {val!r}")
    return val


def _collect_git_context(
    repo_root: Path,
    git_diff_spec: str | None,
    repo_globs: list[str] | None = None,
) -> tuple[dict[str, Any], list[str], str]:
    if not shutil.which("git"):
        if git_diff_spec:
            raise ValueError("未检测到 git 可执行文件，无法提取 git_diff 变更差异；请先安装 Git 并加入 PATH")
        meta_no_git: dict[str, Any] = {
            "is_git_repo": False,
            "skipped_sensitive_diff_count": 0,
            "skipped_sensitive_diff_paths": set(),
        }
        if (repo_root / ".git").exists():
            meta_no_git["warning"] = (
                "检测到 .git 目录但系统未安装 git 命令，已降级为普通目录扫描，.gitignore 规则未生效。"
            )
        return meta_no_git, [], ""

    rc_top, top_out = _run_git(repo_root, ["rev-parse", "--is-inside-work-tree"])
    if rc_top != 0 or top_out.strip().lower() != "true":
        if git_diff_spec:
            raise ValueError(f"目录 {repo_root} 不是有效的 Git 仓库，无法提取 git_diff")
        return {
            "is_git_repo": False,
            "skipped_sensitive_diff_count": 0,
            "skipped_sensitive_diff_paths": set(),
        }, [], ""

    repo_root_resolved = repo_root.resolve()
    globs_clean = [str(g).strip() for g in (repo_globs or []) if str(g).strip()]

    rc_branch, branch_out = _run_git(repo_root, ["rev-parse", "--abbrev-ref", "HEAD"])
    branch = branch_out.strip() if rc_branch == 0 else ""
    if not branch or branch == "HEAD":
        rc_sym, sym_out = _run_git(repo_root, ["symbolic-ref", "--short", "HEAD"])
        if rc_sym == 0 and sym_out.strip():
            branch = sym_out.strip()
    branch = branch or "(unborn)"

    rc_head_short, head_short_out = _run_git(repo_root, ["rev-parse", "--short", "HEAD"])
    head_short = head_short_out.strip() if rc_head_short == 0 else "(none)"

    rc_prefix, prefix_out = _run_git(repo_root, ["rev-parse", "--show-prefix"])
    prefix = ""
    if rc_prefix == 0:
        prefix = prefix_out.rstrip("\r\n").replace("\\", "/")
        if prefix in ("", ".", "./"):
            prefix = ""
        elif not prefix.endswith("/"):
            prefix += "/"

    rc_status, status_out = _run_git(repo_root, ["status", "--porcelain=v1", "-z", "-uall", "--", "."])
    changed_files: list[str] = []
    changed_seen: set[str] = set()
    if rc_status == 0 and status_out:
        tokens = status_out.split("\x00")
        idx = 0
        while idx < len(tokens):
            token = tokens[idx]
            if not token or len(token) < 4:
                idx += 1
                continue
            xy = token[:2]
            raw_repo_path = token[3:].replace("\\", "/")
            if "R" in xy or "C" in xy:
                idx += 2
            else:
                idx += 1

            if prefix:
                if not raw_repo_path.startswith(prefix):
                    continue
                rel_candidate = raw_repo_path[len(prefix) :]
            else:
                rel_candidate = raw_repo_path

            rel_norm, kind = _classify_repo_rel_path(repo_root_resolved, rel_candidate)
            if kind != "ok" or not rel_norm or _is_ignored_repo_file(rel_norm):
                continue
            if rel_norm not in changed_seen:
                changed_seen.add(rel_norm)
                changed_files.append(rel_norm)

    meta: dict[str, Any] = {
        "is_git_repo": True,
        "branch": branch,
        "head": head_short,
        "status_count": len(changed_files),
        "git_diff_mode": git_diff_spec,
        "git_diff_included": False,
        "git_diff_truncated": False,
        "skipped_sensitive_diff_count": 0,
        "skipped_sensitive_diff_paths": set(),
    }
    if not git_diff_spec:
        return meta, changed_files, ""

    diff_common_flags = ["--no-color", "--no-ext-diff", "--no-textconv", "--relative"]
    if git_diff_spec == "staged":
        diff_passes: list[list[str]] = [["--cached"]]
        is_custom_ref = False
    elif git_diff_spec == "working":
        rc_head, _ = _run_git(repo_root, ["rev-parse", "--verify", "HEAD"])
        if rc_head == 0:
            diff_passes = [["HEAD"]]
        else:
            diff_passes = [["--cached"], []]
        is_custom_ref = False
    else:
        diff_passes = [[git_diff_spec]]
        is_custom_ref = True

    skipped_sensitive_diff_paths: set[str] = set()
    diff_chunks: list[str] = []
    accumulated_chars = 0
    batch_truncated = False

    for base_args in diff_passes:
        # Use --name-status -z so renames/copies expose BOTH old and new paths for sensitive filtering
        rc_names, names_out = _run_git(
            repo_root,
            ["diff", *diff_common_flags, "--name-status", "-z", *base_args, "--", "."],
        )
        if rc_names != 0:
            if is_custom_ref:
                raise ValueError(
                    f"无法获取 Git 变更差异（git_diff={git_diff_spec!r}），请确认分支或提交编号存在"
                )
            continue

        safe_paths: list[str] = []
        pass_seen: set[str] = set()
        tokens = names_out.split("\x00")
        t_idx = 0
        while t_idx < len(tokens):
            status_tok = tokens[t_idx]
            t_idx += 1
            if not status_tok:
                continue
            status_code = status_tok[0].upper()
            if status_code in ("R", "C"):
                if t_idx + 1 >= len(tokens):
                    break
                old_raw = tokens[t_idx]
                new_raw = tokens[t_idx + 1]
                t_idx += 2
                old_norm, old_kind = _classify_repo_rel_path(repo_root_resolved, old_raw)
                new_norm, new_kind = _classify_repo_rel_path(repo_root_resolved, new_raw)
                if old_kind == "sensitive" or new_kind == "sensitive":
                    if old_kind == "sensitive" and old_norm:
                        skipped_sensitive_diff_paths.add(old_norm)
                    if new_kind == "sensitive" and new_norm:
                        skipped_sensitive_diff_paths.add(new_norm)
                    continue
                if old_kind != "ok" or new_kind != "ok" or not new_norm:
                    continue
                if (old_norm and _is_ignored_repo_file(old_norm)) or _is_ignored_repo_file(new_norm):
                    continue
                if globs_clean and not _match_repo_globs(new_norm, globs_clean):
                    continue
                if new_norm not in pass_seen:
                    pass_seen.add(new_norm)
                    safe_paths.append(new_norm)
                if new_norm not in changed_seen:
                    changed_seen.add(new_norm)
                    changed_files.append(new_norm)
            else:
                if t_idx >= len(tokens):
                    break
                raw_name = tokens[t_idx]
                t_idx += 1
                if not raw_name:
                    continue
                rel_norm, kind = _classify_repo_rel_path(repo_root_resolved, raw_name)
                if kind == "sensitive":
                    if rel_norm:
                        skipped_sensitive_diff_paths.add(rel_norm)
                    continue
                if kind != "ok" or not rel_norm:
                    continue
                if _is_ignored_repo_file(rel_norm):
                    continue
                if globs_clean and not _match_repo_globs(rel_norm, globs_clean):
                    continue
                if rel_norm not in pass_seen:
                    pass_seen.add(rel_norm)
                    safe_paths.append(rel_norm)
                if rel_norm not in changed_seen:
                    changed_seen.add(rel_norm)
                    changed_files.append(rel_norm)

        # 安全路径为空时绝不执行无过滤 diff
        if not safe_paths:
            continue

        for start in range(0, len(safe_paths), GIT_DIFF_PATH_BATCH_SIZE):
            if accumulated_chars >= MAX_GIT_DIFF_CHARS:
                batch_truncated = True
                break
            batch = safe_paths[start : start + GIT_DIFF_PATH_BATCH_SIZE]
            # Global --literal-pathspecs is set in _run_git(), so all paths are treated literally
            rc_diff, chunk = _run_git(
                repo_root,
                ["diff", *diff_common_flags, "--no-renames", *base_args, "--", *batch],
            )
            if rc_diff != 0:
                if is_custom_ref:
                    raise ValueError(
                        f"无法获取 Git 变更差异（git_diff={git_diff_spec!r}），请确认分支或提交编号存在"
                    )
                continue
            cleaned_chunk = chunk.strip("\n")
            if cleaned_chunk:
                diff_chunks.append(cleaned_chunk)
                accumulated_chars += len(cleaned_chunk) + 1

    meta["skipped_sensitive_diff_paths"] = skipped_sensitive_diff_paths
    meta["skipped_sensitive_diff_count"] = len(skipped_sensitive_diff_paths)
    diff_text = "\n".join(diff_chunks).strip()
    if not diff_text:
        return meta, changed_files, ""

    diff_truncated = batch_truncated
    if len(diff_text) > MAX_GIT_DIFF_CHARS:
        diff_text = diff_text[:MAX_GIT_DIFF_CHARS] + "\n...[Git 差异超过长度上限，已自动截断]..."
        diff_truncated = True
    elif batch_truncated:
        diff_text = diff_text + "\n...[Git 差异超过长度上限，其余文件已自动截断]..."

    meta["git_diff_truncated"] = diff_truncated
    return meta, changed_files, diff_text


def _build_fenced_section(
    prefix: str,
    lang: str,
    body: str,
    remaining: int,
    trunc_notice: str,
) -> tuple[str | None, bool]:
    if remaining <= 0:
        return None, True
    full_fence = _make_safe_fence(body)
    full_overhead = len(prefix) + len(full_fence) * 2 + len(lang) + 2
    if len(body) <= remaining - full_overhead:
        return f"{prefix}{full_fence}{lang}\n{body}\n{full_fence}", False

    # When clipping, estimate overhead from a minimum 4-backtick fence so trailing backticks
    # outside the budget do not falsely reject a valid prefix; then enforce exact length <= remaining.
    min_overhead = len(prefix) + 8 + len(lang) + 2
    if remaining <= min_overhead:
        return None, True

    avail = remaining - min_overhead
    if avail > len(trunc_notice):
        clipped = body[: avail - len(trunc_notice)] + trunc_notice
    else:
        clipped = body[:avail]

    for _ in range(3):
        final_fence = _make_safe_fence(clipped)
        rendered = f"{prefix}{final_fence}{lang}\n{clipped}\n{final_fence}"
        if len(rendered) <= remaining:
            return rendered, True
        excess = len(rendered) - remaining
        if len(clipped) <= excess:
            return None, True
        if trunc_notice and clipped.endswith(trunc_notice) and len(clipped) - len(trunc_notice) > excess:
            clipped = clipped[: len(clipped) - len(trunc_notice) - excess] + trunc_notice
        else:
            clipped = clipped[:-excess]
    return None, True


def build_prompt_with_contexts(
    base_prompt: str,
    context_files: list[Any],
    repo_dir: str | None = None,
    repo_globs: list[str] | None = None,
    git_diff: Any = None,
) -> tuple[str, list[str], dict[str, Any] | None]:
    git_diff_spec = _normalize_git_diff_arg(git_diff)
    if git_diff_spec and not repo_dir:
        raise ValueError("启用 git_diff 时必须同时提供 repo_dir（本地代码库目录路径）")

    if not context_files and not repo_dir:
        return base_prompt, [], None

    attached_paths: list[str] = []
    sections: list[str] = []
    total_chars = 0
    repo_summary: dict[str, Any] | None = None

    def _append_section(sec_text: str) -> None:
        nonlocal total_chars
        sep_cost = 2 if sections else 0
        sections.append(sec_text)
        total_chars += len(sec_text) + sep_cost

    def _remaining_budget() -> int:
        sep_cost = 2 if sections else 0
        return MAX_CONTEXT_CHARS_PER_TASK - total_chars - sep_cost

    # 1. Explicit context_files take top priority
    if context_files:
        merged_files, explicit_attached = build_prompt_with_context_files("", context_files)
        marker = "以下为本地参考文件原文，请严格基于这些材料完成上述任务：\n\n"
        idx = merged_files.find(marker)
        if idx >= 0:
            files_body = merged_files[idx + len(marker) :]
            if files_body:
                _append_section(files_body)
            attached_paths.extend(explicit_attached)

    # 2. Cross-platform local directory / Git repo packaging
    if repo_dir:
        validated_dir = validate_mount_folder_path(repo_dir)
        repo_root = Path(validated_dir).resolve()
        if not repo_root.exists() or not repo_root.is_dir():
            raise ValueError(f"代码库目录不存在或不是文件夹: {validated_dir}")

        globs_clean = [str(g).strip() for g in (repo_globs or []) if str(g).strip()]
        git_meta, changed_files, raw_diff_text = _collect_git_context(
            repo_root,
            git_diff_spec,
            repo_globs=globs_clean,
        )
        is_git = bool(git_meta.get("is_git_repo"))
        all_candidates, skipped_sensitive_paths = _list_repo_candidate_files(repo_root, is_git=is_git)
        filtered = [rel for rel in all_candidates if _match_repo_globs(rel, globs_clean)]
        changed_set = set(changed_files)
        filtered.sort(key=lambda r: _repo_file_priority(r, changed_set))

        diff_skipped_paths: set[str] = set(git_meta.get("skipped_sensitive_diff_paths") or set())
        all_skipped_sensitive_paths: set[str] = set(skipped_sensitive_paths) | diff_skipped_paths
        diff_skipped_sensitive = len(diff_skipped_paths)
        truncated_repo = bool(git_meta.get("git_diff_truncated", False))
        git_diff_included = False
        diff_budget_truncated = False
        diff_body_nonempty = False

        # Overview + directory tree
        header_lines = [f"### 关联代码库概览：{repo_root.name}"]
        if is_git:
            header_lines.append(
                f"- Git 分支：`{git_meta.get('branch')}`，当前提交：`{git_meta.get('head')}`，变更文件数：{git_meta.get('status_count', 0)}"
            )
        if git_meta.get("warning"):
            header_lines.append(f"- 注意：{git_meta['warning']}")
        if globs_clean:
            header_lines.append(f"- 过滤规则：`{', '.join(globs_clean)}`")
        header_lines.append(
            f"- 扫描到可用文本文件：{len(filtered)} 个（已自动跳过敏感文件 {len(all_skipped_sensitive_paths)} 个）"
        )

        tree_lines = filtered[:MAX_REPO_TREE_ENTRIES]
        tree_text = "\n".join(tree_lines)
        if len(filtered) > MAX_REPO_TREE_ENTRIES:
            tree_text += f"\n...（其余 {len(filtered) - MAX_REPO_TREE_ENTRIES} 个文件已省略）"
            truncated_repo = True
        if len(tree_text) > MAX_REPO_TREE_CHARS:
            tree_text = tree_text[:MAX_REPO_TREE_CHARS] + "\n...[目录清单已截断]..."
            truncated_repo = True

        remaining = _remaining_budget()
        overview_prefix = "\n".join(header_lines) + "\n\n目录文件清单：\n"
        overview_section, overview_budget_truncated = _build_fenced_section(
            overview_prefix,
            "text",
            tree_text,
            remaining,
            "\n...[目录清单因上下文预算已截断]...",
        )
        if overview_section is not None:
            _append_section(overview_section)
            if overview_budget_truncated:
                truncated_repo = True
        else:
            truncated_repo = True

        # Git diff section (raw_diff_text is un-fenced plain diff text)
        if git_diff_spec:
            diff_body = str(raw_diff_text or "").strip()
            remaining = _remaining_budget()
            if not diff_body:
                if diff_skipped_sensitive > 0:
                    empty_msg = f"当前无可用代码差异（已自动跳过敏感差异文件 {diff_skipped_sensitive} 个）。"
                else:
                    empty_msg = "当前无代码差异。"
                empty_diff_section = f"### Git 变更差异（{git_diff_spec}）\n{empty_msg}"
                if remaining >= len(empty_diff_section):
                    _append_section(empty_diff_section)
            else:
                diff_body_nonempty = True
                if len(diff_body) > MAX_GIT_DIFF_CHARS:
                    diff_body = diff_body[:MAX_GIT_DIFF_CHARS] + "\n...[Git 差异超过长度上限，已自动截断]..."
                    diff_budget_truncated = True
                    truncated_repo = True
                diff_prefix = f"### Git 变更差异（{git_diff_spec}）\n"
                diff_section, sec_truncated = _build_fenced_section(
                    diff_prefix,
                    "diff",
                    diff_body,
                    remaining,
                    "\n...[Git 差异因上下文预算已截断]...",
                )
                if diff_section is not None:
                    _append_section(diff_section)
                    git_diff_included = True
                    if sec_truncated:
                        diff_budget_truncated = True
                        truncated_repo = True
                else:
                    diff_budget_truncated = True
                    truncated_repo = True

        packed_files: list[str] = []
        skipped_binary = 0
        explicit_set = set(attached_paths)
        max_repo_read_bytes = min(MAX_CONTEXT_FILE_READ_BYTES, MAX_REPO_FILE_CHARS * 4)

        for rel in filtered:
            rel_norm, kind = _classify_repo_rel_path(repo_root, rel)
            if kind == "sensitive":
                if rel_norm:
                    all_skipped_sensitive_paths.add(rel_norm)
                continue
            if kind != "ok" or not rel_norm:
                continue
            full = (repo_root / rel_norm).resolve()
            if str(full) in explicit_set:
                continue
            if len(packed_files) >= MAX_REPO_FILES:
                truncated_repo = True
                break
            remaining = _remaining_budget()
            if remaining <= 400:
                truncated_repo = True
                break
            try:
                with full.open("rb") as fh:
                    raw_bytes = fh.read(max_repo_read_bytes + 1)
            except OSError:
                continue
            if b"\x00" in raw_bytes[:8192]:
                skipped_binary += 1
                continue
            text = raw_bytes[:max_repo_read_bytes].decode("utf-8", errors="replace")
            file_truncated = False
            if len(raw_bytes) > max_repo_read_bytes:
                text += "\n...[单文件超过读取上限已截断]..."
                file_truncated = True
            if len(text) > MAX_REPO_FILE_CHARS:
                text = text[:MAX_REPO_FILE_CHARS] + "\n...[单文件因上下文预算已截断]..."
                file_truncated = True

            sec, file_budget_truncated = _build_fenced_section(
                f"### 仓库文件：{rel_norm}\n",
                "text",
                text,
                remaining,
                "\n...[单文件因上下文预算已截断]...",
            )
            if sec is None:
                truncated_repo = True
                break
            if file_truncated or file_budget_truncated:
                truncated_repo = True
            _append_section(sec)
            packed_files.append(rel_norm)
            attached_paths.append(str(full))

        git_diff_was_truncated = (
            bool(git_meta.get("git_diff_truncated", False))
            or diff_budget_truncated
            or (diff_body_nonempty and not git_diff_included)
        )
        repo_summary = {
            "repo_dir": str(repo_root),
            "is_git_repo": is_git,
            "branch": git_meta.get("branch"),
            "head": git_meta.get("head"),
            "git_diff_mode": git_diff_spec,
            "git_diff_included": git_diff_included,
            "git_diff_truncated": git_diff_was_truncated,
            "skipped_sensitive_diff_count": diff_skipped_sensitive,
            "packed_files_count": len(packed_files),
            "total_matched_files": len(filtered),
            "skipped_sensitive_count": len(all_skipped_sensitive_paths),
            "skipped_binary_count": skipped_binary,
            "truncated": truncated_repo,
            "total_context_chars": total_chars,
        }
        if git_meta.get("warning"):
            repo_summary["warning"] = git_meta["warning"]

    if not sections:
        return base_prompt, attached_paths, repo_summary

    merged = (
        f"{base_prompt.rstrip()}\n\n"
        "---\n"
        "以下为本地参考文件与关联代码库上下文，请严格基于这些材料完成上述任务：\n\n"
        + "\n\n".join(sections)
    )
    return merged, attached_paths, repo_summary


def _find_textfield_ref(win_id: str, skel: dict[str, Any]) -> str:
    for label in (
        "问问 Gemini",
        "Ask Gemini",
        "分配任务",
        "Assign a task",
        "接下来做什么？",
        "What's next?",
        "向 Gemini 输入提示",
        "为 Gemini 输入提示",
    ):
        ref = find_ref_by_name(skel, label, role="textfield")
        if ref:
            return ref

    def walk_tf(n: dict[str, Any]) -> str | None:
        if n.get("role") == "textfield" and n.get("ref_id"):
            return str(n["ref_id"])
        for c in n.get("children", []):
            hit = walk_tf(c)
            if hit:
                return hit
        return None

    ref = walk_tf(skel)
    if ref:
        return ref
    find_res = run_ad("find", "--window-id", win_id, "--role", "textfield", "--timeout-ms", "6000")
    matches = (find_res.get("data") or {}).get("matches") or []
    if not matches:
        raise RuntimeError("未找到桌面端 Gemini 输入框控件")
    return str(matches[0]["ref_id"])


def _click_new_chat(win_id: str, skel: dict[str, Any]) -> bool:
    if IS_WINDOWS:
        if _win_invoke_link_by_url(win_id, "https://gemini.google.com/app"):
            return True
        if _win_invoke_link_by_url(win_id, "https://gemini.google.com/"):
            return True
        return _win_invoke_button(win_id, ("发起新对话", "New chat"), pick_last=False)
    new_chat_ref = find_new_chat_ref(skel)
    if not new_chat_ref:
        return False
    res = run_ad("click", new_chat_ref)
    return bool(res.get("ok"))


def _toggle_temp_chat(win_id: str, skel: dict[str, Any], want_active: bool) -> bool:
    if IS_WINDOWS:
        targets = (
            ("开启临时对话", "Temporary chat")
            if want_active
            else ("关闭临时对话", "Exit temporary chat", "开启临时对话", "Temporary chat")
        )
        if _win_invoke_button(win_id, targets, pick_last=False):
            return True
    tc_hit = find_temp_chat_ref(skel)
    if not tc_hit:
        return False
    res = run_ad("click", tc_hit[0])
    return bool(res.get("ok"))


def _win_has_send_button(win_id: str) -> bool | None:
    out = _win_uia_ps(
        win_id,
        """
$targets = @('发送', '提交', 'Send', 'Send message')
$cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Button
)
foreach ($el in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
    if (-not $el.Current.IsOffscreen -and $el.Current.IsEnabled -and ($targets -contains $el.Current.Name)) {
        Write-Output 'PRESENT'
        exit 0
    }
}
Write-Output 'GONE'
""",
    )
    if out is None:
        return None
    if out.endswith("PRESENT"):
        return True
    if out.endswith("GONE"):
        return False
    return None


def _pick_preferred_textfield(matches: list[dict[str, Any]]) -> str:
    preferred_names = {"问问 Gemini", "Ask Gemini", "向 Gemini 输入提示", "为 Gemini 输入提示"}
    for m in matches:
        if str(m.get("name") or "").strip() in preferred_names and m.get("ref_id"):
            return str(m["ref_id"])
    return str(matches[0]["ref_id"])


def fill_and_click_send(win_id: str, skel: dict[str, Any], full_prompt: str) -> None:
    if IS_WINDOWS:
        with _win_preserve_foreground(win_id):
            wrote_ok = False
            last_err: Any = None
            # Bypass Windows 32KB CreateProcessW argv limit for long prompts via file-backed UIA ValuePattern
            if len(full_prompt) > 6000:
                for attempt in range(3):
                    if _win_set_textfield_via_uia(win_id, full_prompt):
                        wrote_ok = True
                        break
                    last_err = "Windows UIA ValuePattern 写入长文本失败"
                    time.sleep(0.6 + 0.3 * attempt)
            else:
                for attempt in range(3):
                    find_res = run_ad("find", "--window-id", win_id, "--role", "textfield", "--timeout-ms", "15000")
                    matches = (find_res.get("data") or {}).get("matches") or []
                    if not matches:
                        last_err = "未找到桌面端 Gemini 输入框控件"
                        time.sleep(0.5)
                        continue
                    tf_ref = _pick_preferred_textfield(matches)
                    set_res = run_ad("set-value", tf_ref, full_prompt, timeout_sec=20.0)
                    if set_res.get("ok"):
                        wrote_ok = True
                        last_err = None
                        break
                    err = set_res.get("error") or {}
                    last_err = err
                    post_val = str(((err.get("details") or {}).get("post_state") or {}).get("value") or "")
                    stripped = full_prompt.strip()
                    first_tok = stripped.splitlines()[0][:16] if stripped else ""
                    last_tok = stripped.splitlines()[-1][-16:] if stripped else ""
                    if (
                        first_tok
                        and first_tok in post_val
                        and (not last_tok or last_tok in post_val)
                        and len(post_val) >= max(1, int(len(stripped) * 0.85))
                    ):
                        wrote_ok = True
                        last_err = None
                        break
                    time.sleep(0.6 + 0.3 * attempt)
                if not wrote_ok and _win_set_textfield_via_uia(win_id, full_prompt):
                    wrote_ok = True
                    last_err = None

            if not wrote_ok:
                raise RuntimeError(f"无感写入提示词失败: {last_err}")

            invoked_any = False
            for _ in range(8):
                time.sleep(0.35)
                if _win_invoke_button(win_id, ("发送", "提交", "Send", "Send message"), pick_last=True):
                    invoked_any = True
                    time.sleep(0.45)
                    if _win_has_send_button(win_id) is False:
                        return
                elif invoked_any and _win_has_send_button(win_id) is False:
                    return
            raise RuntimeError("Windows 端未能完成『发送』按钮点击确认")

    _mac_submit_prompt_text(win_id, skel, full_prompt)


def _ad_action_delivered_unverified(res: dict[str, Any]) -> bool:
    err = res.get("error")
    if not isinstance(err, dict):
        return False
    details = err.get("details") if isinstance(err.get("details"), dict) else {}
    after_action = details.get("after_action") if isinstance(details.get("after_action"), dict) else {}
    delivery = (
        (err.get("disposition") or {}).get("delivery")
        if isinstance(err.get("disposition"), dict)
        else None
    ) or (
        (after_action.get("disposition") or {}).get("delivery")
        if isinstance(after_action.get("disposition"), dict)
        else None
    )
    steps = after_action.get("steps") if isinstance(after_action.get("steps"), list) else []
    if not steps:
        return False
    last_step = steps[-1]
    step_ok = isinstance(last_step, dict) and last_step.get("outcome") == "succeeded"
    return delivery == "delivered_unverified" and step_ok


def _find_send_button_ref(skel: dict[str, Any]) -> str | None:
    send_hit = find_ref_by_native_id(skel, "send_button")
    if send_hit:
        node = send_hit[1] if isinstance(send_hit, tuple) and len(send_hit) > 1 and isinstance(send_hit[1], dict) else {}
        if "disabled" not in (node.get("states") or []):
            return send_hit[0]
        return None

    def _walk_enabled(n: dict[str, Any]) -> str | None:
        if (
            n.get("role") == "button"
            and n.get("name") in ("提交", "Send")
            and n.get("ref_id")
            and "disabled" not in (n.get("states") or [])
        ):
            return str(n["ref_id"])
        for ch in n.get("children", []):
            hit = _walk_enabled(ch)
            if hit:
                return hit
        return None

    return _walk_enabled(skel)


def _mac_submit_prompt_text(win_id: str, skel: dict[str, Any], full_prompt: str) -> None:
    tf_ref = _find_textfield_ref(win_id, skel)
    set_res = run_ad("set-value", "--timeout-ms", "15000", tf_ref, full_prompt, timeout_sec=25.0)
    if not set_res.get("ok") and not _ad_action_delivered_unverified(set_res):
        raise RuntimeError(f"无感写入提示词失败: {set_res.get('error')}")

    send_ref: str | None = None
    for _ in range(4):
        skel_after = get_window_skeleton(win_id)
        send_ref = _find_send_button_ref(skel_after)
        if send_ref:
            break
        time.sleep(0.35)
    if not send_ref:
        if not set_res.get("ok"):
            raise RuntimeError(f"无感写入提示词失败（提交按钮未出现）: {set_res.get('error')}")
        raise RuntimeError("未找到桌面端 Gemini『提交』按钮")

    click_res = run_ad("click", "--timeout-ms", "15000", send_ref, timeout_sec=25.0)
    if not click_res.get("ok"):
        if not _ad_action_delivered_unverified(click_res):
            raise RuntimeError(f"点击『提交』按钮失败: {click_res.get('error')}")
        submitted = False
        for _ in range(5):
            time.sleep(0.4)
            skel_post = get_window_skeleton(win_id)
            if find_ref_by_native_id(skel_post, "stop_button"):
                submitted = True
                break
            # Only trust absence of send_button when right pane skeleton was genuinely observed
            if find_right_pane_group(skel_post) is not None and not _find_send_button_ref(skel_post):
                submitted = True
                break
        if not submitted:
            raise RuntimeError(f"点击『提交』按钮未确认生效: {click_res.get('error')}")


def _has_descendant_named(node: dict[str, Any], names: tuple[str, ...]) -> bool:
    if str(node.get("name") or "") in names:
        return True
    return any(_has_descendant_named(c, names) for c in node.get("children", []) if isinstance(c, dict))


def _render_win_inline(node: dict[str, Any]) -> str:
    role = node.get("role", "")
    name = str(node.get("name") or "")
    kids = [c for c in node.get("children", []) if isinstance(c, dict)]

    if role == "statictext":
        if name != "":
            return name
        if kids:
            inner = "".join(str(c.get("name") or "") for c in kids)
            if inner and "\n" not in inner and len(inner) <= 120:
                return f"`{inner}`"
            return inner
        return ""

    if role == "link":
        label = name or "".join(_render_win_inline(c) for c in kids)
        url = str(node.get("value") or "").strip()
        if url and label and url != label and url.startswith("http"):
            return f"[{label}]({url})"
        return label

    return "".join(_render_win_inline(c) for c in kids)


def _is_win_code_block_group(node: dict[str, Any]) -> bool:
    if node.get("role") != "group":
        return False
    kids = [c for c in node.get("children", []) if isinstance(c, dict)]
    return (
        len(kids) == 2
        and kids[1].get("role") == "statictext"
        and _has_descendant_named(kids[0], ("复制代码", "Copy code"))
    )


def _render_win_code_block(node: dict[str, Any]) -> str:
    kids = [c for c in node.get("children", []) if isinstance(c, dict)]
    if len(kids) != 2:
        return ""
    header, code_node = kids[0], kids[1]
    lang = ""

    def find_lang(n: dict[str, Any]) -> None:
        nonlocal lang
        if lang:
            return
        nm = str(n.get("name") or "").strip()
        if nm in ("下载代码", "复制代码", "Download code", "Copy code") or n.get("role") == "button":
            return
        if n.get("role") == "statictext" and nm and len(nm) <= 24 and "\n" not in nm:
            lang = nm.lower()
            return
        for c in n.get("children", []):
            if isinstance(c, dict):
                find_lang(c)

    find_lang(header)
    tok_kids = [c for c in code_node.get("children", []) if isinstance(c, dict)]
    if tok_kids:
        body = "".join(str(tok.get("name") or "") for tok in tok_kids).rstrip("\n")
    else:
        body = str(code_node.get("name") or "").rstrip("\n")
    return f"```{lang}\n{body}\n```" if body else ""


def _render_win_blocks(node: dict[str, Any]) -> list[str]:
    role = node.get("role", "")
    name = str(node.get("name") or "")
    kids = [c for c in node.get("children", []) if isinstance(c, dict)]

    if name in ("重做", "复制回答", "更多", "好", "不好", "修改提示", "复制提示", "上传和工具", "共享屏幕", "Copy response", "Regenerate"):
        return []
    if role in ("button", "menubutton", "textfield", "switch"):
        return []

    if role == "heading" and name.strip():
        return [f"### {name.strip()}"]

    if role == "statictext":
        txt_s = name.strip()
        if (
            txt_s
            and txt_s not in ("Gemini 说", "Gemini said", "问问 Gemini", "Ask Gemini", "Gemini")
            and not txt_s.startswith("Gemini 是一款 AI 工具")
            and not txt_s.startswith("Gemini can make mistakes")
        ):
            return [txt_s]
        return []

    if role == "list":
        items: list[str] = []
        for opt in kids:
            txt = _render_win_inline(opt).strip()
            if not txt and opt.get("name"):
                txt = str(opt["name"]).strip()
            if txt:
                items.append(f"- {txt}")
        return ["\n".join(items)] if items else []

    if role == "table":
        rows_md: list[str] = []
        for r_idx, row in enumerate(kids):
            cells = [
                _render_win_inline(cell).strip().replace("\n", " ")
                for cell in row.get("children", [])
                if isinstance(cell, dict)
            ]
            if cells:
                rows_md.append("| " + " | ".join(cells) + " |")
                if r_idx == 0:
                    rows_md.append("| " + " | ".join(["---"] * len(cells)) + " |")
        return ["\n".join(rows_md)] if rows_md else []

    if role == "group":
        if _is_win_code_block_group(node):
            cb = _render_win_code_block(node)
            return [cb] if cb else []

        has_direct_inline = any(c.get("role") in ("statictext", "link") for c in kids)
        has_block_child = any(
            c.get("role") in ("list", "table", "heading")
            or (c.get("role") == "group" and not any(gc.get("role") in ("statictext", "link") for gc in c.get("children", []) if isinstance(gc, dict)))
            for c in kids
        )
        if has_direct_inline and not has_block_child:
            para = "".join(_render_win_inline(c) for c in kids).strip()
            if para and para not in ("Gemini 说", "Gemini said"):
                return [para]
            return []

        blocks: list[str] = []
        for c in kids:
            blocks.extend(_render_win_blocks(c))
        return blocks

    blocks = []
    for c in kids:
        blocks.extend(_render_win_blocks(c))
    return blocks


def _extract_windows_turns(tree: dict[str, Any]) -> list[dict[str, Any]]:
    """Extracts structured Markdown conversation turns from Windows Electron UIA tree."""
    turns: list[dict[str, Any]] = []
    cur: dict[str, Any] | None = None
    after_speaker_label = False
    in_action_bar = False
    is_streaming = False

    def walk(n: dict[str, Any]) -> None:
        nonlocal cur, after_speaker_label, in_action_bar, is_streaming
        role = n.get("role", "")
        name = str(n.get("name") or "")

        if role == "group" and name in ("侧边导航栏", "Side navigation", "Navigation", "Sidebar"):
            return

        if role in ("group", "button") and name in ("停止回答", "Stop response"):
            st = n.get("states") or []
            if "offscreen" not in st and "disabled" not in st:
                is_streaming = True
            return

        if role == "statictext" and (name.startswith("你说 ") or name.startswith("You said ")):
            if cur is not None:
                turns.append(cur)
            if name.startswith("你说 "):
                prompt_text = name[len("你说 ") :]
            else:
                prompt_text = name[len("You said ") :]
            cur = {"prompt": prompt_text.strip(), "completed": False, "parts": []}
            after_speaker_label = False
            in_action_bar = False
            return

        if cur is None:
            for c in n.get("children", []):
                if isinstance(c, dict):
                    walk(c)
            return

        if role == "statictext" and name in ("Gemini 说", "Gemini said"):
            after_speaker_label = True
            in_action_bar = False
            return

        if role in ("group", "button") and name in ("复制回答", "Copy response"):
            cur["completed"] = True
            in_action_bar = True
            return

        if (
            after_speaker_label
            and _has_descendant_named(n, ("复制回答", "Copy response"))
            and not _has_descendant_named(n, ("Gemini 说", "Gemini said"))
            and not _has_descendant_named(n, ("复制代码", "Copy code"))
        ):
            # Only treat leaf action bar containers (without response prose) as action bars
            has_prose = any(
                isinstance(c, dict) and c.get("role") in ("heading", "list", "table")
                for c in n.get("children", [])
            )
            if not has_prose:
                cur["completed"] = True
                in_action_bar = True
                return

        if role == "textfield" or name in ("上传和工具", "共享屏幕", "Upload and tools", "Share screen"):
            in_action_bar = True
            return

        if role in ("group", "button") and name in ("重做", "好", "不好", "重新生成", "更多", "显示更多选项", "Good response", "Bad response", "Regenerate"):
            in_action_bar = True
            return

        if after_speaker_label and not in_action_bar:
            blocks = _render_win_blocks(n)
            for b in blocks:
                if b and b != cur["prompt"] and (not cur["parts"] or cur["parts"][-1] != b):
                    cur["parts"].append(b)
            return

        for c in n.get("children", []):
            if isinstance(c, dict):
                walk(c)

    walk(tree)
    if cur is not None:
        if is_streaming:
            cur["completed"] = False
        turns.append(cur)
    return turns


def count_open_headings(win_id: str, skel: dict[str, Any] | None = None) -> int:
    if skel is None:
        skel = get_window_skeleton(win_id)
    if IS_WINDOWS:
        return len(_extract_windows_turns(skel))
    rp = find_right_pane_group(skel)
    if not rp:
        return 0
    scrollareas = [
        c for c in rp.get("children", []) if c.get("role") == "scrollarea" and c.get("ref_id")
    ]
    if len(scrollareas) < 2:
        return 0
    sub_res = run_ad("snapshot", "--root", str(scrollareas[-1]["ref_id"]), "--max-depth", "8", "--timeout-ms", "6000")
    if not sub_res.get("ok"):
        return 0
    count = 0

    def walk(n: dict[str, Any]) -> None:
        nonlocal count
        if n.get("role") == "heading" and n.get("name"):
            count += 1
        for ch in n.get("children", []):
            walk(ch)

    walk(sub_res["data"]["tree"])
    return count


def submit_task_to_gemini(
    full_prompt: str,
    ephemeral: bool = False,
    followup_conv_id: str | None = None,
    mode: str = "ask",
    model: str | None = None,
    folder: str | None = None,
    disallowed_folders: list[str] | None = None,
) -> tuple[str, str, str, str | None, int]:
    """Submits a task under ui_lock in one of 3 modes:
    1. In-place multi-turn follow-up (`followup_conv_id` provided)
    2. Ephemeral Temporary Chat (`ephemeral=True`, zero sidebar history left behind, Ask mode only)
    3. Standard trackable conversation (`ephemeral=False`, Ask or Task mode with optional folder mount)
    Returns `(conv_id, active_mode, active_model, attached_folder, min_expected_headings)`.
    """
    with ui_lock():
        if followup_conv_id:
            win_id, skel = ensure_window(need_sidebar=True)
            convs = list_top_sidebar_convs(win_id, limit=18, skel=skel, target_conv_id=followup_conv_id)
            if not select_sidebar_conversation(win_id, followup_conv_id, cached_list=convs):
                raise ValueError(f"未在侧边栏近期会话中找到指定续聊编号: {followup_conv_id}")
            skel_sel = get_window_skeleton(win_id)
            active_mode = detect_current_mode(skel_sel)
            active_model, skel_sel = switch_model_macos(win_id, model, skel=skel_sel)
            attached_folder = detect_attached_folder(skel_sel)
            prior_headings = count_open_headings(win_id, skel=skel_sel)
            fill_and_click_send(win_id, skel_sel, full_prompt)
            return followup_conv_id, active_mode, active_model, attached_folder, prior_headings + 1

        if ephemeral and mode != "task" and not folder:
            win_id, skel = ensure_window(need_sidebar=False)
            clicked_new = _click_new_chat(win_id, skel)
            if not clicked_new:
                win_id, skel = ensure_window(need_sidebar=True)
                clicked_new = _click_new_chat(win_id, skel)
            if not clicked_new:
                raise RuntimeError("未找到桌面端 Gemini『发起新对话』按钮，已中止发送以免污染当前对话")
            time.sleep(0.85 if IS_WINDOWS else 0.35)
            skel = get_window_skeleton(win_id)

            if is_temp_chat_active(skel) and model and not _model_matches(detect_current_model(skel), model):
                if _toggle_temp_chat(win_id, skel, want_active=False):
                    time.sleep(0.35)
                    skel = get_window_skeleton(win_id)

            active_mode, skel = switch_mode_macos(win_id, mode, skel=skel)
            # Switch model BEFORE entering Temporary Chat (Temp Chat inherits active model and hides popover children)
            active_model, skel = switch_model_macos(win_id, model, skel=skel)

            if not is_temp_chat_active(skel):
                if _toggle_temp_chat(win_id, skel, want_active=True):
                    time.sleep(0.85 if IS_WINDOWS else 0.35)
                    skel = get_window_skeleton(win_id)
                else:
                    # Fallback to standard trackable chat if Temporary Chat button is unavailable
                    ephemeral = False

            if ephemeral:
                fill_and_click_send(win_id, skel, full_prompt)
                return "ephemeral", active_mode, active_model, None, 1

        # Standard trackable mode (for 2..4 concurrent tasks, keep_history=True, or mode='task')
        win_id, skel = ensure_window(need_sidebar=True)
        before_ids = {c["conv_id"] for c in list_top_sidebar_convs(win_id, limit=8, skel=skel)}

        if not _click_new_chat(win_id, skel):
            skel_fresh = get_window_skeleton(win_id)
            if not _click_new_chat(win_id, skel_fresh):
                raise RuntimeError("未找到桌面端 Gemini『发起新对话』按钮")
        time.sleep(0.85 if IS_WINDOWS else 0.35)

        skel_ready = get_window_skeleton(win_id)
        if is_temp_chat_active(skel_ready):
            if _toggle_temp_chat(win_id, skel_ready, want_active=False):
                time.sleep(0.5 if IS_WINDOWS else 0.3)
                skel_ready = get_window_skeleton(win_id)
            if IS_WINDOWS and is_temp_chat_active(skel_ready):
                existing = list_top_sidebar_convs(win_id, limit=1, skel=skel_ready)
                if existing and existing[0].get("url"):
                    _win_invoke_link_by_url(win_id, str(existing[0]["url"]))
                    time.sleep(0.6)
                    _click_new_chat(win_id, skel_ready)
                    time.sleep(0.8)
                    skel_ready = get_window_skeleton(win_id)

        # IMPORTANT: Mode -> Model -> Folder must happen AFTER _click_new_chat (New chat resets mode to Ask)
        active_mode, skel_ready = switch_mode_macos(win_id, mode, skel=skel_ready)
        active_model, skel_ready = switch_model_macos(win_id, model, skel=skel_ready)
        attached_folder: str | None = None
        if active_mode == "task":
            attached_folder, skel_ready = attach_folder_macos(
                win_id, folder, skel=skel_ready, disallowed_folders=disallowed_folders
            )
        elif folder:
            raise ValueError("挂载本地文件夹（folder）仅支持任务模式（mode='task'）")

        fill_and_click_send(win_id, skel_ready, full_prompt)

        deadline = time.monotonic() + (95.0 if IS_WINDOWS else 45.0)
        while time.monotonic() < deadline:
            time.sleep(0.8)
            skel_poll = get_window_skeleton(win_id)
            if IS_WINDOWS:
                doc_url = _get_windows_doc_url(skel_poll)
                m_doc = re.search(r"/app/([0-9a-fA-F]+)", doc_url)
                if m_doc:
                    doc_cid = f"sidebar.conversation.c_{m_doc.group(1)}"
                    if doc_cid not in before_ids:
                        return doc_cid, active_mode, active_model, attached_folder, 1
            recent = list_top_sidebar_convs(win_id, limit=3, skel=skel_poll)
            for item in recent:
                if item["conv_id"] not in before_ids:
                    return item["conv_id"], active_mode, active_model, attached_folder, 1
        raise RuntimeError("提示词已提交，但未在侧边栏顶部捕获到新会话编号")


def select_sidebar_conversation(
    win_id: str,
    conv_id: str,
    cached_list: list[dict[str, Any]] | None = None,
) -> bool:
    if conv_id == "ephemeral":
        return True
    items = cached_list if cached_list is not None else list_top_sidebar_convs(
        win_id, limit=8, target_conv_id=conv_id
    )
    target = next((c for c in items if c["conv_id"] == conv_id), None)
    if not target:
        return False
    if target["selected"]:
        return True
    if IS_WINDOWS:
        url = str(target.get("url") or "").strip()
        if not url and conv_id.startswith("sidebar.conversation.c_"):
            hex_id = conv_id.split("sidebar.conversation.c_", 1)[1]
            url = f"https://gemini.google.com/app/{hex_id}"
        if url and _win_invoke_link_by_url(win_id, url):
            time.sleep(0.55)
            return True
    ref_id = target.get("ref_id")
    if not ref_id:
        return False
    click_res = run_ad("click", str(ref_id))
    if not click_res.get("ok"):
        err = click_res.get("error") or {}
        disp = err.get("disposition") or {}
        delivery = disp.get("delivery")
        ax_err = (err.get("details") or {}).get("ax_error")
        if delivery in ("delivery_uncertain", "delivered_unverified") or ax_err == -25205:
            time.sleep(0.35)
            verify_items = list_top_sidebar_convs(win_id, limit=8, target_conv_id=conv_id)
            if any(c.get("conv_id") == conv_id and c.get("selected") for c in verify_items):
                return True
        return False
    time.sleep(0.35)
    return True


def _normalize_prompt_match(text: str) -> str:
    return re.sub(r"\s+", " ", str(text or "")).strip()


def _prompt_prefix_matches(expected_prompt: str, observed_heading: str) -> bool:
    if not expected_prompt:
        return True
    first_line = _normalize_prompt_match(expected_prompt.strip().splitlines()[0])
    if not first_line:
        return True
    obs = _normalize_prompt_match(observed_heading)
    if not obs:
        return False
    obs_stem = obs.rstrip("….").strip()
    probe_len = min(len(first_line), max(16, min(24, len(obs_stem))))
    return first_line[:probe_len] in obs or (len(obs_stem) >= 12 and first_line.startswith(obs_stem))


def _inspect_windows_conversation(
    win_id: str,
    expected_prompt_prefix: str = "",
    min_headings: int = 1,
) -> dict[str, Any]:
    tree = get_window_skeleton(win_id)
    turns = _extract_windows_turns(tree)
    if len(turns) < min_headings:
        return {"completed": False}
    last = turns[-1]
    if expected_prompt_prefix and not _prompt_prefix_matches(expected_prompt_prefix, last["prompt"]):
        return {"completed": False, "mismatch": True}
    if not last["completed"]:
        return {"completed": False}
    md = "\n\n".join(last["parts"]).strip()
    return {"completed": bool(md), "markdown": md}


_PURE_UI_BUTTON_LABELS = {
    "复制代码",
    "Copy code",
    "复制",
    "Copy",
    "下载代码",
    "Download code",
    "复制表格",
    "Copy table",
    "显示思考过程",
    "Show thinking",
    "Copy response",
    "Good response",
    "Bad response",
    "Regenerate",
    "More actions",
    "复制回答",
    "好",
    "不好",
    "重做",
    "重新生成",
    "更多",
}


def inspect_open_conversation(
    win_id: str,
    expected_prompt_prefix: str = "",
    min_headings: int = 1,
    expected_conv_id: str | None = None,
) -> dict[str, Any]:
    """Checks whether the latest turn in the open conversation has completed (`copy-button` present
    inside trailing assistant rows), failed (`chat.failedTurnErrorView`), or awaits approval, and
    extracts lossless raw Markdown without touching clipboard.
    """
    if IS_WINDOWS:
        return _inspect_windows_conversation(
            win_id, expected_prompt_prefix=expected_prompt_prefix, min_headings=min_headings
        )
    skel = get_window_skeleton(win_id)
    rp = find_right_pane_group(skel)
    if not rp:
        return {"completed": False}

    scrollareas = [
        c for c in rp.get("children", []) if c.get("role") == "scrollarea" and c.get("ref_id")
    ]
    if len(scrollareas) < 2:
        return {"completed": False}

    msg_sa_ref = str(scrollareas[-1]["ref_id"])
    sub_res = _run_ad_read_retry(
        "snapshot", "--root", msg_sa_ref, "--max-depth", "25", "--timeout-ms", "15000",
        timeout_sec=22.0,
        attempts=2,
    )
    if sub_res.get("ok"):
        tree = sub_res["data"]["tree"]
    else:
        # macOS agent-desktop --root drill-down can fail with observation_incomplete on heavy
        # code-widget replies; fall back to a bounded full-window snapshot (depth 16 covers
        # full-screen/Task-mode wrappers, Markdown content, copy-button, and approval cards).
        full_res = _run_ad_read_retry(
            "snapshot", "--window-id", win_id, "--max-depth", "16", "--timeout-ms", "18000",
            timeout_sec=25.0,
            attempts=2,
        )
        if not full_res.get("ok"):
            return {"completed": False}
        full_rp = find_right_pane_group(full_res["data"]["tree"])
        if not full_rp:
            return {"completed": False}
        full_sas = [c for c in full_rp.get("children", []) if c.get("role") == "scrollarea"]
        if len(full_sas) < 2:
            return {"completed": False}
        tree = full_sas[-1]
    inner_groups = [c for c in tree.get("children", []) if c.get("role") == "group"]
    rows = inner_groups[0].get("children", []) if inner_groups else []
    if len(rows) < 2:
        return {"completed": False}

    def has_copy_btn(node: dict[str, Any]) -> bool:
        nid = (node.get("native_id") or {}).get("value", "")
        nm = str(node.get("name") or "").strip()
        if node.get("role") == "button":
            # Exclude in-body Markdown table copy buttons ("复制表格" / "Copy table"),
            # which also share native_id="copy-button" on macOS Gemini.app.
            if nm in ("Copy table", "复制表格"):
                return False
            if nid == "copy-button" or nm in ("Copy response", "复制回答"):
                return True
        return any(has_copy_btn(ch) for ch in node.get("children", []))

    def has_assistant_markers(node: dict[str, Any]) -> bool:
        nid = (node.get("native_id") or {}).get("value", "")
        nm = str(node.get("name") or "").strip()
        if nid in (
            "thumb-up-unselected",
            "thumb-down-unselected",
            "chat.failedTurnErrorView",
            "thinkingBubbleHeader",
        ):
            return True
        if nid.lower().startswith(
            (
                "task-step",
                "tab_stop_允许",
                "tab_stop_始终允许",
                "tab_stop_批准",
                "tab_stop_继续",
                "tab_stop_停止",
                "tab_stop_allow",
                "tab_stop_approve",
                "tab_stop_continue",
                "tab_stop_stop",
            )
        ):
            return True
        if nm in ("正在等待输入", "Waiting for input") and node.get("role") in ("cell", "statictext", "group"):
            return True
        # Note: a user prompt heading (>64KB / repo_dir) can carry nid="copy-button-copy-button"
        # with role="heading"; restrict merged code-widget/copy-button-* matching to role="button".
        if node.get("role") == "button" and ("code-widget" in nid or nid.startswith("copy-button-")):
            return True
        if has_copy_btn(node):
            return True
        return any(has_assistant_markers(ch) for ch in node.get("children", []))

    def find_heading_in_node(node: dict[str, Any]) -> tuple[bool, str]:
        if node.get("role") == "heading":
            return True, str(node.get("name") or "")
        for ch in node.get("children", []):
            found, text = find_heading_in_node(ch)
            if found:
                return True, text
        return False, ""

    user_rows: list[tuple[int, str]] = []
    for r_idx, row in enumerate(rows):
        # Never treat an assistant response row (containing action bar / code widgets / error view) as a user row
        if has_assistant_markers(row):
            continue
        found_h, h_text = find_heading_in_node(row)
        if found_h:
            user_rows.append((r_idx, h_text))

    if len(user_rows) < min_headings:
        return {"completed": False}

    last_user_idx, last_heading = user_rows[-1]
    if expected_prompt_prefix and last_heading:
        if not _prompt_prefix_matches(expected_prompt_prefix, last_heading):
            return {"completed": False, "mismatch": True}
    elif expected_conv_id:
        # When prompt heading is elided ("" for >64KB prompts) or expected_prompt_prefix
        # was omitted, verify the target sidebar conversation is genuinely selected before
        # trusting the open pane (prevents multi-task cross-talk).
        cur_sidebar = list_top_sidebar_convs(win_id, limit=8, target_conv_id=expected_conv_id)
        matched_sel = any(
            c.get("conv_id") == expected_conv_id and c.get("selected") for c in cur_sidebar
        )
        if not matched_sel:
            return {"completed": False, "mismatch": True}

    trailing_rows = rows[last_user_idx + 1 :]
    if not trailing_rows:
        return {"completed": False}

    def find_failed_turn_error(node: dict[str, Any]) -> str | None:
        nid = (node.get("native_id") or {}).get("value", "")
        if nid == "chat.failedTurnErrorView":
            return str(node.get("name") or node.get("value") or "桌面端 Gemini 回答失败或请求已取消").strip()
        for ch in node.get("children", []):
            hit = find_failed_turn_error(ch)
            if hit:
                return hit
        return None

    def find_approval_info(nodes: list[dict[str, Any]]) -> tuple[list[str], str | None]:
        found_btns: list[str] = []
        prompt_parts: list[str] = []
        waiting_marker = False
        approval_prefixes = (
            "允许",
            "始终允许",
            "批准",
            "继续",
            "运行",
            "确认",
            "Allow",
            "Always allow",
            "Approve",
            "Allow once",
            "Continue",
            "Run",
            "Confirm",
        )
        cancel_prefixes = ("停止", "取消", "拒绝", "Stop", "Cancel", "Deny", "Reject")
        approval_nid_prefixes = (
            "tab_stop_允许",
            "tab_stop_始终允许",
            "tab_stop_批准",
            "tab_stop_继续",
            "tab_stop_运行",
            "tab_stop_allow",
            "tab_stop_approve",
            "tab_stop_continue",
            "tab_stop_run",
        )

        def _strip_shortcut(label: str) -> str:
            for sep in ("，键盘快捷键为", ", keyboard shortcut", "（键盘快捷键", " (keyboard shortcut"):
                if sep in label:
                    return label.split(sep, 1)[0].strip()
            return label.strip()

        def walk_app(n: dict[str, Any], in_alert_group: bool = False) -> None:
            nonlocal waiting_marker
            role = n.get("role")
            nm = str(n.get("name") or "").strip()
            nid = (n.get("native_id") or {}).get("value", "")
            st = n.get("states") or []

            if nm in ("正在等待输入", "Waiting for input") and role in ("cell", "statictext", "group"):
                waiting_marker = True

            # Alert/confirmation card container (e.g., "Backup can't be completed" or command approval card)
            is_alert_here = in_alert_group or (
                role == "group"
                and bool(nm)
                and any(
                    ch.get("role") == "button"
                    and (
                        _strip_shortcut(str(ch.get("name") or "")) in approval_prefixes
                        or str((ch.get("native_id") or {}).get("value", "")).lower().startswith(approval_nid_prefixes)
                    )
                    for ch in n.get("children", [])
                )
            )
            if is_alert_here and role in ("heading", "statictext") and nm and nm not in ("正在等待输入", "Waiting for input"):
                if nm not in prompt_parts:
                    prompt_parts.append(nm)

            if role == "button" and "disabled" not in st:
                base_nm = _strip_shortcut(nm)
                if (
                    base_nm in approval_prefixes
                    or nid.lower().startswith(approval_nid_prefixes)
                    or (is_alert_here and base_nm in cancel_prefixes)
                ):
                    if nm and nm not in found_btns:
                        found_btns.append(nm)

            for ch in n.get("children", []):
                walk_app(ch, in_alert_group=is_alert_here)

        for r_node in nodes:
            walk_app(r_node)

        # Fallback: if Gemini explicitly displays "正在等待输入"/"Waiting for input" with non-empty prompt card
        if not found_btns and waiting_marker:
            found_btns.append("正在等待输入")
        summary = " — ".join(prompt_parts).strip()
        if len(summary) > 280:
            summary = summary[:277] + "..."
        return found_btns, (summary or None)

    failed_err: str | None = None
    for r in trailing_rows:
        failed_err = find_failed_turn_error(r)
        if failed_err:
            break

    if failed_err and not any(has_copy_btn(r) for r in trailing_rows):
        partial_texts: list[str] = []

        def _collect_partial(n: dict[str, Any]) -> None:
            nid = (n.get("native_id") or {}).get("value", "")
            if nid == "chat.failedTurnErrorView":
                return
            if n.get("role") == "statictext":
                txt = str(n.get("name") or "").strip()
                if (
                    txt
                    and not txt.startswith("Gemini 是一款 AI 工具")
                    and not txt.startswith("Gemini can make mistakes")
                ):
                    partial_texts.append(txt)
            for ch in n.get("children", []):
                _collect_partial(ch)

        for r in trailing_rows:
            _collect_partial(r)
        return {
            "completed": False,
            "failed": True,
            "error": f"桌面端 Gemini 对话异常中断: {failed_err}",
            "partial_markdown": "\n\n".join(partial_texts).strip() or None,
        }

    if not any(has_copy_btn(r) for r in trailing_rows):
        approval_btns, approval_prompt = find_approval_info(trailing_rows)
        if approval_btns:
            out_app: dict[str, Any] = {
                "completed": False,
                "needs_approval": True,
                "approval_buttons": approval_btns,
            }
            if approval_prompt:
                out_app["approval_prompt"] = approval_prompt
            return out_app
        return {"completed": False}

    def is_action_bar_group(node: dict[str, Any]) -> bool:
        # A real action bar container holds no long Markdown body text; Markdown content groups
        # with embedded tables contain a child button (nid="copy-button", name="复制表格").
        if len(str(node.get("name") or "").strip()) >= 40:
            return False
        for ch in node.get("children", []):
            nid = (ch.get("native_id") or {}).get("value", "")
            nm = str(ch.get("name") or "").strip()
            if nm in ("Copy table", "复制表格"):
                continue
            if nid in ("copy-button", "thumb-up-unselected", "thumb-down-unselected") or nm in (
                "Copy response",
                "Good response",
                "Bad response",
                "Regenerate",
                "复制回答",
                "好",
                "不好",
                "重做",
                "重新生成",
                "更多",
            ):
                return True
        return False

    def is_pure_ui_text(text: str) -> bool:
        tokens = [tok for tok in re.split(r"\s+", text.strip()) if tok]
        if not tokens:
            return True
        if text.strip() in _PURE_UI_BUTTON_LABELS:
            return True
        return all(tok in _PURE_UI_BUTTON_LABELS for tok in tokens)

    assistant_markdown_parts: list[str] = []
    task_steps: list[str] = []
    for asst_row in trailing_rows:
        cells = [c for c in asst_row.get("children", []) if c.get("role") == "cell"]
        for cell in cells:
            row_parts: list[str] = []
            saw_structured_ui_only = False
            content_groups = [c for c in cell.get("children", []) if c.get("role") == "group"]
            if content_groups:
                for item in content_groups[0].get("children", []):
                    if item.get("role") == "group" and is_action_bar_group(item):
                        saw_structured_ui_only = True
                        continue
                    if item.get("role") == "button":
                        item_nid = str((item.get("native_id") or {}).get("value") or "")
                        item_name = str(item.get("name") or "").strip()
                        item_desc = str(item.get("description") or "").strip()
                        item_val = str(item.get("value") or "").strip()
                        # Pick the longest lossless text (macOS SwiftUI puts full Markdown in name
                        # and may put a short accessibility label like "Copy code" in description).
                        best_text = item_name if len(item_name) >= len(item_desc) else item_desc
                        if not best_text:
                            best_text = item_val
                        if is_pure_ui_text(best_text):
                            saw_structured_ui_only = True
                            continue
                        is_step_nid = item_nid in ("thinkingBubbleHeader",) or item_nid.startswith("task-step")
                        is_merged_markdown_btn = (
                            not is_step_nid
                            and (
                                "code-widget" in item_nid
                                or (item_nid.startswith("copy-button-") and len(best_text) >= 16)
                            )
                        )
                        if not is_merged_markdown_btn:
                            if item_name and item_name not in ("显示思考过程", "Show thinking"):
                                task_steps.append(item_name)
                            saw_structured_ui_only = True
                            continue
                        raw_md = best_text
                    else:
                        cand_desc = str(item.get("description") or "").strip()
                        cand_name = str(item.get("name") or "").strip()
                        cand_val = str(item.get("value") or "").strip()
                        raw_md = cand_name if len(cand_name) >= len(cand_desc) else cand_desc
                        if not raw_md:
                            raw_md = cand_val
                    cleaned = str(raw_md).strip()
                    if (
                        cleaned
                        and not is_pure_ui_text(cleaned)
                        and not cleaned.startswith("Gemini 是一款 AI 工具")
                        and not cleaned.startswith("Gemini can make mistakes")
                    ):
                        row_parts.append(cleaned)
            if not row_parts and not saw_structured_ui_only and cell.get("name"):
                cell_txt = str(cell["name"]).strip()
                if (
                    cell_txt
                    and not is_pure_ui_text(cell_txt)
                    and not cell_txt.startswith("Gemini 是一款 AI 工具")
                    and not cell_txt.startswith("Gemini can make mistakes")
                ):
                    row_parts.append(cell_txt)
            assistant_markdown_parts.extend(row_parts)

    markdown = "\n\n".join(assistant_markdown_parts).strip()
    return {"completed": bool(markdown), "markdown": markdown, "task_steps": task_steps}


def write_output_file_if_needed(task: dict[str, Any], markdown: str) -> None:
    out_path_raw = task.get("output_file")
    if not out_path_raw:
        return
    resolved = validate_output_file_path(str(out_path_raw))
    resolved.parent.mkdir(parents=True, exist_ok=True)
    resolved.write_text(markdown + "\n", encoding="utf-8")
    task["saved_to"] = str(resolved)


def reset_ephemeral_screen(win_id: str) -> None:
    with contextlib.suppress(Exception):
        skel = get_window_skeleton(win_id)
        _click_new_chat(win_id, skel)


def _compute_job_status(tasks: list[dict[str, Any]]) -> str:
    if any(t.get("status") == "needs_approval" for t in tasks):
        return "needs_approval"
    if any(t.get("status") == "running" for t in tasks):
        return "running"
    if tasks and all(t.get("status") == "completed" for t in tasks):
        return "completed"
    if any(t.get("status") == "completed" for t in tasks):
        return "partial_error"
    return "failed"


def _clean_gemini_sidebar_title(raw_title: str | None) -> str | None:
    if not raw_title:
        return None
    cleaned = str(raw_title).strip()
    for suffix in ("，准备就绪", ", ready", "，需要注意", ", needs attention", "，进行中", ", in progress"):
        if cleaned.endswith(suffix):
            cleaned = cleaned[: -len(suffix)].strip()
    cleaned = cleaned.strip("“”\"'")
    return cleaned or None


def _finalize_completed_task(
    job: dict[str, Any],
    task: dict[str, Any],
    snap: dict[str, Any],
    saved_title: str | None = None,
) -> None:
    md = snap["markdown"]
    task["status"] = "completed"
    task["markdown"] = md
    task.pop("approval_buttons", None)
    if snap.get("task_steps"):
        task["task_steps"] = snap["task_steps"]
    task["completed_at"] = now_iso()
    task["duration_sec"] = round(time.time() - task["started_epoch"], 2)
    if saved_title:
        task["gemini_title"] = saved_title
    save_job(job)
    try:
        write_output_file_if_needed(task, md)
    except Exception as exc:
        task["output_file_error"] = str(exc)
        task["return_full_text"] = True
    save_job(job)


def _finalize_failed_task(
    job: dict[str, Any],
    task: dict[str, Any],
    error_msg: str,
    partial_md: str | None = None,
    saved_title: str | None = None,
) -> None:
    task["status"] = "failed"
    task["error"] = error_msg
    task.pop("approval_buttons", None)
    if partial_md:
        task["markdown"] = partial_md
    task["completed_at"] = now_iso()
    task["duration_sec"] = round(time.time() - task["started_epoch"], 2)
    if saved_title:
        task["gemini_title"] = saved_title
    save_job(job)


def wait_for_job(job: dict[str, Any], timeout_sec: float) -> dict[str, Any]:
    deadline = time.monotonic() + max(5.0, timeout_sec)
    is_single_ephemeral = (
        len(job["tasks"]) == 1 and job["tasks"][0].get("conv_id") == "ephemeral"
    )
    poll_cycle = 0

    while time.monotonic() < deadline:
        pending = [t for t in job["tasks"] if t["status"] in ("running", "needs_approval")]
        if not pending:
            job["status"] = _compute_job_status(job["tasks"])
            save_job(job)
            return job

        progressed = False
        with ui_lock():
            if is_single_ephemeral:
                t = pending[0]
                win_id, _ = ensure_window(need_sidebar=False)
                snap = inspect_open_conversation(
                    win_id,
                    expected_prompt_prefix=t["prompt"],
                    min_headings=t.get("min_headings", 1),
                )
                if snap.get("failed"):
                    _finalize_failed_task(
                        job,
                        t,
                        str(snap.get("error") or "桌面端 Gemini 回答异常中断"),
                        partial_md=snap.get("partial_markdown"),
                    )
                    reset_ephemeral_screen(win_id)
                    progressed = True
                elif snap.get("needs_approval"):
                    t["status"] = "needs_approval"
                    t["approval_buttons"] = snap.get("approval_buttons") or []
                    if snap.get("approval_prompt"):
                        t["approval_prompt"] = snap["approval_prompt"]
                    else:
                        t.pop("approval_prompt", None)
                    job["status"] = "needs_approval"
                    save_job(job)
                    return job
                else:
                    if t["status"] == "needs_approval":
                        t["status"] = "running"
                        t.pop("approval_buttons", None)
                        t.pop("approval_prompt", None)
                        save_job(job)
                    if snap.get("completed"):
                        _finalize_completed_task(job, t, snap)
                        reset_ephemeral_screen(win_id)
                        progressed = True
            else:
                win_id, skel = ensure_window(need_sidebar=True)
                scan_limit = max(6, len(job["tasks"]) + 3)
                sidebar_list = list_top_sidebar_convs(win_id, limit=scan_limit, skel=skel)
                sidebar = {c["conv_id"]: c for c in sidebar_list}

                for task in pending:
                    cid = task["conv_id"]
                    if cid not in sidebar:
                        extra = list_top_sidebar_convs(win_id, limit=18, target_conv_id=cid)
                        for e in extra:
                            sidebar[e["conv_id"]] = e

                ready_or_attn = [
                    t
                    for t in pending
                    if sidebar.get(t["conv_id"], {}).get("ready_badge")
                    or sidebar.get(t["conv_id"], {}).get("needs_attention")
                ]
                if ready_or_attn:
                    # Prioritize tasks with ready_badge or needs_attention ahead of still-generating siblings
                    to_inspect = sorted(
                        ready_or_attn,
                        key=lambda t: (0 if sidebar.get(t["conv_id"], {}).get("selected") else 1, t["index"]),
                    )
                else:
                    # Rotate across pending tasks every 2 polls so a slow/stalled selected task never starves siblings
                    selected_tasks = [t for t in pending if sidebar.get(t["conv_id"], {}).get("selected")]
                    if len(pending) == 1:
                        to_inspect = [pending[0]]
                    elif selected_tasks and poll_cycle % 2 == 0:
                        to_inspect = [selected_tasks[0]]
                    else:
                        rr_idx = (poll_cycle // 2) % len(pending)
                        to_inspect = [pending[rr_idx]]

                for task in to_inspect:
                    cid = task["conv_id"]
                    info = sidebar.get(cid)
                    saved_title = _clean_gemini_sidebar_title(info["title"]) if info else None
                    if not select_sidebar_conversation(win_id, cid, cached_list=list(sidebar.values())):
                        continue
                    snap = inspect_open_conversation(
                        win_id,
                        expected_prompt_prefix=task["prompt"],
                        min_headings=task.get("min_headings", 1),
                        expected_conv_id=cid,
                    )
                    if snap.get("failed"):
                        _finalize_failed_task(
                            job,
                            task,
                            str(snap.get("error") or "桌面端 Gemini 回答异常中断"),
                            partial_md=snap.get("partial_markdown"),
                            saved_title=saved_title,
                        )
                        progressed = True
                        break
                    if snap.get("needs_approval"):
                        task["status"] = "needs_approval"
                        task["approval_buttons"] = snap.get("approval_buttons") or []
                        if snap.get("approval_prompt"):
                            task["approval_prompt"] = snap["approval_prompt"]
                        else:
                            task.pop("approval_prompt", None)
                        job["status"] = "needs_approval"
                        save_job(job)
                        return job
                    if task["status"] == "needs_approval":
                        task["status"] = "running"
                        task.pop("approval_buttons", None)
                        task.pop("approval_prompt", None)
                        save_job(job)
                    if snap.get("completed"):
                        _finalize_completed_task(job, task, snap, saved_title=saved_title)
                        progressed = True
                        break

        poll_cycle += 1
        if not any(t["status"] in ("running", "needs_approval") for t in job["tasks"]):
            job["status"] = _compute_job_status(job["tasks"])
            save_job(job)
            return job

        if not progressed:
            time.sleep(1.8)

    job["status"] = _compute_job_status(job["tasks"])
    save_job(job)
    return job


def normalize_tasks_input(
    raw_tasks: list[Any],
    global_keep_history: bool = False,
    global_mode: str | None = None,
    global_model: str | None = None,
    global_folder: str | None = None,
    global_repo_dir: str | None = None,
    global_repo_globs: list[str] | None = None,
    global_git_diff: Any = None,
) -> list[dict[str, Any]]:
    if not isinstance(raw_tasks, list) or len(raw_tasks) == 0:
        raise ValueError("至少需要提供 1 个任务")
    if len(raw_tasks) > MAX_PARALLEL_TASKS:
        raise ValueError(f"单批并发上限为 {MAX_PARALLEL_TASKS} 个任务（避免触发谷歌单账号并发限制）")
    if global_repo_globs is None:
        base_global_repo_globs: list[str] = []
    elif isinstance(global_repo_globs, list):
        base_global_repo_globs = list(global_repo_globs)
    else:
        raise ValueError(
            f"global_repo_globs 必须是列表（list），实际收到 {type(global_repo_globs).__name__}"
        )

    is_single = len(raw_tasks) == 1
    any_task_has_repo_dir = bool(str(global_repo_dir or "").strip()) or any(
        isinstance(it, dict) and bool(str(it.get("repo_dir") or "").strip()) for it in raw_tasks
    )
    normalized: list[dict[str, Any]] = []
    repo_scan_cache: dict[
        tuple[str, tuple[str, ...], str | None],
        tuple[str, list[str], dict[str, Any] | None],
    ] = {}
    emitted_repo_warnings: set[str] = set()

    for idx, item in enumerate(raw_tasks, start=1):
        if isinstance(item, str):
            prompt = item.strip()
            title = f"任务 {idx}"
            context_files: list[Any] = []
            output_file = None
            return_full_text = None
            conv_id = None
            keep_history = global_keep_history
            raw_mode = global_mode
            raw_model = global_model
            raw_folder = global_folder
            raw_repo_dir = global_repo_dir
            raw_repo_globs = list(base_global_repo_globs)
            raw_git_diff = (
                global_git_diff if (str(raw_repo_dir or "").strip() or not any_task_has_repo_dir) else None
            )
        elif isinstance(item, dict):
            prompt = str(item.get("prompt") or "").strip()
            title = str(item.get("title") or f"任务 {idx}").strip()

            raw_context_files = item.get("context_files")
            if raw_context_files is None:
                context_files = []
            elif isinstance(raw_context_files, list):
                context_files = list(raw_context_files)
            else:
                raise ValueError(
                    f"第 {idx} 个任务的 context_files 必须是列表（list），实际收到 {type(raw_context_files).__name__}"
                )

            output_file = str(item["output_file"]).strip() if item.get("output_file") else None
            return_full_text = item.get("return_full_text")
            conv_id = str(item["conv_id"]).strip() if item.get("conv_id") else None
            keep_history = bool(item.get("keep_history", global_keep_history))
            raw_mode = item.get("mode", global_mode)
            raw_model = item.get("model", global_model)

            if "folder" in item:
                raw_folder = item["folder"]
            elif "workspace_dir" in item:
                raw_folder = item["workspace_dir"]
            else:
                raw_folder = global_folder

            if "repo_dir" in item:
                raw_repo_dir = item["repo_dir"]
            else:
                raw_repo_dir = global_repo_dir

            if "repo_globs" in item:
                task_repo_globs = item["repo_globs"]
                if task_repo_globs is None:
                    raw_repo_globs = []
                elif isinstance(task_repo_globs, list):
                    raw_repo_globs = list(task_repo_globs)
                else:
                    raise ValueError(
                        f"第 {idx} 个任务的 repo_globs 必须是列表（list），实际收到 {type(task_repo_globs).__name__}"
                    )
            else:
                raw_repo_globs = list(base_global_repo_globs)

            if "git_diff" in item:
                raw_git_diff = item["git_diff"]
            elif not str(raw_repo_dir or "").strip() and any_task_has_repo_dir:
                # Sibling plain-QA task in a mixed batch should not crash by inheriting global_git_diff
                raw_git_diff = None
            else:
                raw_git_diff = global_git_diff
        else:
            raise ValueError(f"第 {idx} 个任务格式无效")

        if not prompt:
            raise ValueError(f"第 {idx} 个任务的 prompt 不能为空")
        if conv_id and not is_single:
            raise ValueError("指定 conv_id 做原地二轮追问时，单批请只提交该 1 个任务")

        if output_file:
            validate_output_file_path(output_file)

        folder = (str(raw_folder).strip() or None) if raw_folder else None
        repo_dir = (str(raw_repo_dir).strip() or None) if raw_repo_dir else None
        model = (str(raw_model).strip() or None) if raw_model else None
        mode = normalize_mode_arg(raw_mode, has_folder=bool(folder))

        if folder and not IS_MACOS:
            raise ValueError(
                "挂载本地文件夹（folder）仅支持 macOS 版 Gemini.app 任务模式；在 Windows 上请改用 repo_dir 与 git_diff 自动打包项目目录和 Git 变更直塞。"
            )

        warnings: list[str] = []
        if model and not IS_MACOS:
            warnings.append(f"Windows 端暂不支持自动切换模型（已请求 model={model!r}），将沿用桌面端当前模型。")

        ephemeral = bool(is_single and not keep_history and not conv_id and mode != "task" and not folder)

        cache_key: tuple[str, tuple[str, ...], str | None] | None = None
        if repo_dir and not context_files:
            # Always validate repo_dir BEFORE any Path.resolve() to block UNC/SMB handshakes
            validated_repo_dir = validate_mount_folder_path(repo_dir)
            norm_globs = tuple(str(g).strip() for g in raw_repo_globs if str(g).strip())
            norm_diff = _normalize_git_diff_arg(raw_git_diff)
            cache_key = (validated_repo_dir, norm_globs, norm_diff)

        if cache_key is not None and cache_key in repo_scan_cache:
            cached_suffix, cached_attached, cached_repo_ctx = repo_scan_cache[cache_key]
            full_prompt = f"{prompt.rstrip()}{cached_suffix}" if cached_suffix else prompt
            attached = list(cached_attached)
            repo_context = copy.deepcopy(cached_repo_ctx) if cached_repo_ctx is not None else None
        else:
            full_prompt, attached, repo_context = build_prompt_with_contexts(
                prompt,
                context_files,
                repo_dir=repo_dir,
                repo_globs=raw_repo_globs,
                git_diff=raw_git_diff,
            )
            if cache_key is not None:
                stripped_prompt = prompt.rstrip()
                if full_prompt == prompt:
                    repo_scan_cache[cache_key] = (
                        "",
                        list(attached),
                        copy.deepcopy(repo_context) if repo_context is not None else None,
                    )
                elif full_prompt.startswith(f"{stripped_prompt}\n\n---\n"):
                    repo_scan_cache[cache_key] = (
                        full_prompt[len(stripped_prompt) :],
                        list(attached),
                        copy.deepcopy(repo_context) if repo_context is not None else None,
                    )

        if repo_context and repo_context.get("warning"):
            repo_warn = repo_context["warning"]
            warn_items = [str(w) for w in repo_warn if w] if isinstance(repo_warn, list) else [str(repo_warn)]
            for w_msg in warn_items:
                if w_msg not in emitted_repo_warnings:
                    emitted_repo_warnings.add(w_msg)
                    warnings.append(w_msg)

        normalized.append(
            {
                "title": title,
                "base_prompt": prompt,
                "full_prompt": full_prompt,
                "attached_files": attached,
                "repo_context": repo_context,
                "output_file": output_file,
                "return_full_text": (
                    bool(return_full_text) if return_full_text is not None else (output_file is None)
                ),
                "followup_conv_id": conv_id,
                "ephemeral": ephemeral,
                "mode": mode,
                "model": model,
                "folder": folder,
                "warnings": warnings,
            }
        )
    # Multi-task folder overlap guard: allow concurrent Task-mode tasks ONLY on strictly disjoint folders
    seen_folder_raw: list[tuple[int, str]] = []
    seen_folder_resolved: list[tuple[int, str]] = []
    for item_spec in normalized:
        raw_f = item_spec.get("folder")
        if not raw_f:
            continue
        idx_f = len(seen_folder_raw) + 1
        raw_norm = raw_f.strip().rstrip("/\\").lower()
        for prev_idx, prev_raw in seen_folder_raw:
            if raw_norm == prev_raw:
                raise ValueError(
                    f"为避免多路并发写入同一本地文件夹导致文件冲突，同一批次禁止多个任务挂载相同目录 ({raw_f})"
                )
        seen_folder_raw.append((idx_f, raw_norm))
        if ("/" in raw_f) or ("\\" in raw_f) or raw_f.startswith("~"):
            resolved_f = validate_mount_folder_path(raw_f)
            for prev_idx, prev_res in seen_folder_resolved:
                if _paths_overlap(resolved_f, prev_res):
                    raise ValueError(
                        f"为避免多路并发写入冲突，同一批次禁止挂载相同或存在父子包含关系的本地文件夹 ({resolved_f} 与 {prev_res})"
                    )
            seen_folder_resolved.append((idx_f, resolved_f))

    return normalized


def build_compact_preview(md: str) -> str:
    if len(md) <= 600:
        return md
    return f"{md[:380]}\n\n...[中间省略 {len(md) - 560} 字，完整内容见 saved_to 文件]...\n\n{md[-180:]}"


def public_job_view(job: dict[str, Any]) -> dict[str, Any]:
    out_tasks = []
    for t in job["tasks"]:
        md = t.get("markdown")
        return_full = t.get("return_full_text", True)
        entry: dict[str, Any] = {
            "index": t["index"],
            "title": t["title"],
            "conv_id": t.get("conv_id"),
            "mode": t.get("mode"),
            "model": t.get("model"),
            "ephemeral": bool(t.get("ephemeral")),
            "gemini_title": t.get("gemini_title"),
            "status": t["status"],
            "duration_sec": t.get("duration_sec"),
        }
        if t.get("folder"):
            entry["folder"] = t["folder"]
        if t.get("repo_context"):
            entry["repo_context"] = t["repo_context"]
        if t.get("attached_files"):
            entry["attached_files"] = t["attached_files"]
        if t.get("saved_to"):
            entry["saved_to"] = t["saved_to"]
        if t.get("output_file_error"):
            entry["output_file_error"] = t["output_file_error"]
        if t.get("error"):
            entry["error"] = t["error"]
        if t.get("warnings"):
            entry["warnings"] = t["warnings"]
        if t.get("task_steps"):
            entry["task_steps"] = t["task_steps"]
        if t["status"] == "needs_approval" and t.get("approval_buttons"):
            entry["approval_buttons"] = t["approval_buttons"]
            if t.get("approval_prompt"):
                entry["approval_prompt"] = t["approval_prompt"]
            entry["action_required"] = "桌面端 Gemini.app 任务模式正在等待本地权限或继续确认，请在桌面端点击确认后调用 gemini_desktop_wait 继续收齐。"
        if md is not None:
            entry["char_count"] = len(md)
            entry["line_count"] = len(md.splitlines())
            if return_full or not t.get("saved_to"):
                entry["markdown"] = md
            else:
                entry["preview"] = build_compact_preview(md)
        out_tasks.append(entry)

    approval_required = [
        {
            "index": e["index"],
            "title": e["title"],
            "conv_id": e.get("conv_id"),
            "folder": e.get("folder"),
            "approval_buttons": e.get("approval_buttons") or [],
            "approval_prompt": e.get("approval_prompt"),
        }
        for e in out_tasks
        if e["status"] == "needs_approval"
    ]
    distinct_folders = list(dict.fromkeys(e["folder"] for e in out_tasks if e.get("folder")))

    payload: dict[str, Any] = {
        "ok": job.get("status") != "failed",
        "version": DISPATCHER_VERSION,
        "job_id": job["job_id"],
        "status": job["status"],
        "mode": job.get("mode"),
        "model": job.get("model"),
        "folder": job.get("folder"),
        "focus_preserved": job.get("focus_preserved", True),
        "completed_count": sum(1 for t in job["tasks"] if t["status"] == "completed"),
        "total_count": len(job["tasks"]),
        "tasks": out_tasks,
    }
    if len(distinct_folders) > 1:
        payload["folders"] = distinct_folders
    if approval_required:
        payload["approval_required"] = approval_required
        payload["next_action"] = (
            f"请用户在桌面端 Gemini.app 对话中点击对应确认按钮后，调用 gemini_desktop_wait({{\"job_id\": \"{job['job_id']}\"}}) 接力收齐。"
        )
    return payload


def cmd_doctor(args: argparse.Namespace) -> int:
    status_res = run_ad("status")
    perms = (status_res.get("data") or {}).get("permissions") or {}
    fg_before = focused_app_summary()
    authorized_folders: list[dict[str, str]] | None = None
    authorized_folders_note: str | None = None
    with ui_lock():
        win_id, skel = ensure_window(need_sidebar=True)
        mode = detect_current_mode(skel)
        model = detect_current_model(skel)
        attached_folder = detect_attached_folder(skel)
        t0 = time.monotonic()
        top2 = list_top_sidebar_convs(win_id, limit=2, skel=skel)
        slice_sec = round(time.monotonic() - t0, 2)
        if getattr(args, "list_folders", False):
            authorized_folders, authorized_folders_note = list_authorized_folders_macos(win_id, skel=skel)
    fg_after = focused_app_summary()
    out: dict[str, Any] = {
        "ok": True,
        "version": DISPATCHER_VERSION,
        "gemini_window_id": win_id,
        "active_mode": mode,
        "active_model": model,
        "attached_folder": attached_folder,
        "sidebar_top2_slice_sec": slice_sec,
        "sidebar_sample_count": len(top2),
        "accessibility_permission": (perms.get("accessibility") or {}).get("state"),
        "focused_app_before": fg_before,
        "focused_app_after": fg_after,
        "focus_preserved": fg_before == fg_after,
        "max_parallel_tasks": MAX_PARALLEL_TASKS,
        "state_root": str(STATE_ROOT),
    }
    if authorized_folders is not None:
        out["authorized_folders"] = authorized_folders
    if authorized_folders_note:
        out["authorized_folders_note"] = authorized_folders_note
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    if getattr(args, "tasks_stdin", False):
        stdin_raw = sys.stdin.read().lstrip("\ufeff")
        if not stdin_raw.strip():
            raise ValueError("--tasks-stdin 未收到任何 JSON 输入")
        raw_tasks = json.loads(stdin_raw)
    elif args.tasks_file:
        raw_tasks = json.loads(Path(args.tasks_file).expanduser().read_text(encoding="utf-8-sig"))
    elif args.tasks_json:
        raw_tasks = json.loads(str(args.tasks_json).lstrip("\ufeff"))
    elif args.prompt:
        raw_tasks = [{"title": "单笔委派任务", "prompt": p} for p in args.prompt]
    else:
        raise ValueError("必须提供 --tasks-stdin、--tasks-json、--tasks-file 或 --prompt")

    specs = normalize_tasks_input(
        raw_tasks,
        global_keep_history=bool(args.keep_history),
        global_mode=getattr(args, "mode", None),
        global_model=getattr(args, "model", None),
        global_folder=getattr(args, "folder", None),
        global_repo_dir=getattr(args, "repo_dir", None),
        global_repo_globs=getattr(args, "repo_glob", None),
        global_git_diff=getattr(args, "git_diff", None),
    )
    job_id = datetime.now().strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
    fg_before = focused_app_summary()

    job: dict[str, Any] = {
        "job_id": job_id,
        "created_at": now_iso(),
        "updated_at": now_iso(),
        "status": "running",
        "mode": "unknown",
        "model": "unknown",
        "folder": None,
        "focused_app_before": fg_before,
        "tasks": [],
    }

    submitted_any = False
    mounted_folders_in_batch: list[str] = []
    observed_modes: list[str] = []
    observed_models: list[str] = []
    for idx, spec in enumerate(specs, start=1):
        t0 = time.time()
        try:
            conv_id, active_mode, active_model, attached_folder, min_headings = submit_task_to_gemini(
                spec["full_prompt"],
                ephemeral=spec["ephemeral"],
                followup_conv_id=spec["followup_conv_id"],
                mode=spec["mode"],
                model=spec["model"],
                folder=spec["folder"],
                disallowed_folders=list(mounted_folders_in_batch),
            )
            submitted_any = True
            if active_mode and active_mode not in observed_modes:
                observed_modes.append(active_mode)
            if active_model and active_model not in observed_models:
                observed_models.append(active_model)
            job["mode"] = observed_modes[0] if len(observed_modes) == 1 else ("mixed" if observed_modes else "unknown")
            job["model"] = observed_models[0] if len(observed_models) == 1 else ("mixed" if observed_models else "unknown")
            if attached_folder:
                mounted_folders_in_batch.append(attached_folder)
                job["folder"] = attached_folder if len(mounted_folders_in_batch) == 1 else None
            task_rec: dict[str, Any] = {
                "index": idx,
                "title": spec["title"],
                "prompt": spec["base_prompt"],
                "mode": active_mode,
                "model": active_model,
                "folder": attached_folder,
                "repo_context": spec.get("repo_context"),
                "attached_files": spec["attached_files"],
                "output_file": spec["output_file"],
                "return_full_text": spec["return_full_text"],
                "ephemeral": conv_id == "ephemeral",
                "min_headings": min_headings,
                "conv_id": conv_id,
                "status": "running",
                "started_at": now_iso(),
                "started_epoch": t0,
                "markdown": None,
                "duration_sec": None,
            }
            if spec.get("warnings"):
                task_rec["warnings"] = spec["warnings"]
            job["tasks"].append(task_rec)
            save_job(job)
        except Exception as exc:
            if not submitted_any:
                raise
            # Preserve already-submitted tasks & job_id rather than orphaning them
            job["tasks"].append(
                {
                    "index": idx,
                    "title": spec["title"],
                    "prompt": spec["base_prompt"],
                    "mode": spec["mode"],
                    "model": spec["model"],
                    "folder": spec["folder"],
                    "repo_context": spec.get("repo_context"),
                    "attached_files": spec["attached_files"],
                    "output_file": spec["output_file"],
                    "return_full_text": spec["return_full_text"],
                    "ephemeral": False,
                    "min_headings": 1,
                    "conv_id": None,
                    "status": "failed",
                    "error": str(exc),
                    "started_at": now_iso(),
                    "started_epoch": t0,
                    "markdown": None,
                    "duration_sec": round(time.time() - t0, 2),
                }
            )
            save_job(job)
        if idx < len(specs):
            time.sleep(0.6)

    if args.no_wait:
        job["status"] = _compute_job_status(job["tasks"])
        job["focused_app_after"] = focused_app_summary()
        job["focus_preserved"] = job["focused_app_before"] == job["focused_app_after"]
        save_job(job)
        print(json.dumps(public_job_view(job), ensure_ascii=False, indent=2))
        return 0

    job = wait_for_job(job, timeout_sec=float(args.timeout))
    job["focused_app_after"] = focused_app_summary()
    job["focus_preserved"] = job["focused_app_before"] == job["focused_app_after"]
    save_job(job)
    print(json.dumps(public_job_view(job), ensure_ascii=False, indent=2))
    return 0


def cmd_wait(args: argparse.Namespace) -> int:
    job = load_job(args.job_id)
    fg_before = focused_app_summary()
    job = wait_for_job(job, timeout_sec=float(args.timeout))
    fg_after = focused_app_summary()
    job["focused_app_after"] = fg_after
    job["focus_preserved"] = fg_before == fg_after
    save_job(job)
    print(json.dumps(public_job_view(job), ensure_ascii=False, indent=2))
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    if args.job_id:
        job = load_job(args.job_id)
        print(json.dumps(public_job_view(job), ensure_ascii=False, indent=2))
        return 0
    JOBS_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    files = sorted(JOBS_DIR.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True)[:10]
    summary = []
    for f in files:
        try:
            d = json.loads(f.read_text(encoding="utf-8"))
        except Exception:
            continue
        summary.append(
            {
                "job_id": d.get("job_id"),
                "status": d.get("status"),
                "mode": d.get("mode"),
                "model": d.get("model"),
                "folder": d.get("folder"),
                "created_at": d.get("created_at"),
                "task_count": len(d.get("tasks", [])),
                "completed_count": sum(1 for t in d.get("tasks", []) if t.get("status") == "completed"),
            }
        )
    print(json.dumps({"ok": True, "version": DISPATCHER_VERSION, "recent_jobs": summary}, ensure_ascii=False, indent=2))
    return 0


SAFE_UI_LABELS = {
    "Gemini", "问问 Gemini", "Ask Gemini", "分配任务", "Assign a task",
    "接下来做什么？", "What's next?", "向 Gemini 输入提示", "为 Gemini 输入提示",
    "提交", "发送", "Send", "Send message", "Submit",
    "发起新对话", "New chat", "临时对话", "Temporary chat",
    "开启临时对话", "关闭临时对话", "Exit temporary chat",
    "搜索", "搜索对话内容", "Search",
    "打开/关闭边栏", "打开边栏", "关闭边栏", "Toggle sidebar", "Open sidebar", "Open/close sidebar",
    "主菜单", "Main menu", "侧边导航栏", "Side navigation", "近期对话", "Recent",
    "对话", "任务", "Ask", "Task", "Assign",
    "文件夹", "Folder", "Folders", "移除", "Remove",
    "附加", "Attach", "上传和工具", "Upload and tools", "共享屏幕", "Share screen",
    "Good response", "Bad response", "Regenerate", "Copy response", "More actions",
    "好", "不好", "重做", "重新生成", "复制回答", "复制代码", "下载代码", "复制", "更多",
    "过滤", "设置", "最小化", "最大化", "恢复", "关闭",
    "边栏", "全部", "库", "图片", "已排定", "学生", "笔记本", "新建笔记本",
    "思考等级", "Thinking level", "显示思考过程", "Show thinking",
    "停止回答", "Stop response", "Gemini 说", "Gemini said",
    "允许", "始终允许", "批准", "Allow", "Always allow", "Approve", "Allow once",
    "Hydrogen", "Neon", "Carbon", "自动", "Auto",
}


def sanitize_probe_node(node: Any, depth: int = 0) -> Any:
    """Recursively strips ALL personal chat titles/messages/folder names while keeping roles,
    actions, states, native_ids (with conversation hex anonymized), and explicit standard UI labels.
    """
    if depth > 42:
        return {"truncated_at_depth": depth}
    if not isinstance(node, dict):
        return node
    out: dict[str, Any] = {}
    for k in ("role", "available_actions", "states", "children_count", "subtree_truncated"):
        if k in node and node[k] is not None:
            out[k] = node[k]
    if "native_id" in node and isinstance(node["native_id"], dict):
        nid_val = str(node["native_id"].get("value") or "")
        nid_val = re.sub(r"(c_)[0-9a-fA-F]{8,}", r"\1<hex>", nid_val)
        out["native_id"] = {"kind": node["native_id"].get("kind"), "value": nid_val}
    for text_key in ("name", "description", "value"):
        raw_val = node.get(text_key)
        if raw_val is None or raw_val == "":
            continue
        s = str(raw_val).strip()
        if s in SAFE_UI_LABELS:
            out[text_key] = s
        elif any(tok in s for tok in ("选择模型", "select model", "当前模式为", "current mode is")):
            out[text_key] = s if len(s) <= 40 else f"{s[:28]}...<len:{len(s)}>"
        elif s.endswith("，准备就绪") or s.endswith(", ready"):
            badge = "，准备就绪" if s.endswith("，准备就绪") else ", ready"
            out[text_key] = f"<redacted_len:{len(s)}>{badge}"
        elif s.startswith("https://gemini.google.com/app/"):
            out[text_key] = "https://gemini.google.com/app/<hex>"
        elif s in ("https://gemini.google.com/app", "https://gemini.google.com/"):
            out[text_key] = s
        else:
            out[text_key] = f"<redacted_len:{len(s)}>"
    if isinstance(node.get("children"), list):
        # Cap sibling repetition at 12 items so huge chat lists stay compact
        kids = node["children"]
        sliced = [sanitize_probe_node(ch, depth + 1) for ch in kids[:12]]
        if len(kids) > 12:
            sliced.append({"omitted_siblings": len(kids) - 12})
        out["children"] = sliced
    return out


def cmd_probe_ui(args: argparse.Namespace) -> int:
    """Cross-platform read-only UI structure collector (privacy-redacted) for Windows & macOS."""
    status_res = run_ad("status", timeout_sec=15.0)
    wins_res = run_ad("list-windows", timeout_sec=15.0)
    all_wins = wins_res.get("data") or []
    gemini_wins = [
        w for w in all_wins
        if "gemini" in str(w.get("app_name") or "").lower()
        or "gemini" in str(w.get("title") or "").lower()
    ]

    # Restore minimized Gemini window on Windows if needed (minimized windows return offscreen in UIA)
    for gw in gemini_wins:
        if gw.get("minimized") and gw.get("app_name"):
            with contextlib.suppress(Exception):
                run_ad("restore", "--app", str(gw["app_name"]), timeout_sec=10.0)
                time.sleep(1.0)
            wins_res = run_ad("list-windows", timeout_sec=15.0)
            all_wins = wins_res.get("data") or []
            gemini_wins = [
                w for w in all_wins
                if "gemini" in str(w.get("app_name") or "").lower()
                or "gemini" in str(w.get("title") or "").lower()
            ]
            break

    probes: list[dict[str, Any]] = []
    for gw in gemini_wins:
        bounds = gw.get("bounds") or {}
        if float(bounds.get("width", 0)) < 200 or float(bounds.get("height", 0)) < 150:
            continue
        wid = str(gw["id"])
        # On Windows Chromium/Electron, first contact triggers UIA tree build (needs up to 20s settle + fresh 2nd read)
        timeout_ms = "22000" if IS_WINDOWS else "8000"
        first_skel = run_ad("snapshot", "--window-id", wid, "--skeleton", "--timeout-ms", timeout_ms, timeout_sec=30.0)
        if IS_WINDOWS:
            time.sleep(2.0)
        settled = run_ad("snapshot", "--window-id", wid, "--max-depth", "16", "--timeout-ms", timeout_ms, timeout_sec=30.0)
        probes.append(
            {
                "window": {
                    "id": wid,
                    "app_name": gw.get("app_name"),
                    "visible": gw.get("visible"),
                    "minimized": gw.get("minimized"),
                    "is_focused": gw.get("is_focused"),
                    "bounds": bounds,
                },
                "skeleton_ok": first_skel.get("ok"),
                "settled_ok": settled.get("ok"),
                "settled_ref_count": (settled.get("data") or {}).get("ref_count"),
                "sanitized_tree": sanitize_probe_node((settled.get("data") or {}).get("tree") or {}),
            }
        )

    report = {
        "ok": len(probes) > 0,
        "schema": "gemini-desktop-dispatch-probe/v1",
        "captured_at": now_iso(),
        "platform": sys.platform,
        "python_version": sys.version.split()[0],
        "agent_desktop_status": {
            "version": (status_res.get("data") or {}).get("version"),
            "platform": (status_res.get("data") or {}).get("platform"),
            "permissions": (status_res.get("data") or {}).get("permissions"),
        },
        "gemini_window_count": len(probes),
        "note": (
            "所有非标准系统控件文本（含聊天标题、正文与个人文件夹名称）均已在本地脱敏为 <redacted_len:N>，仅保留控件角色与结构特征。"
            if probes
            else "未检测到打开的 Gemini 桌面窗口！请先打开官方 Gemini 桌面客户端（保持窗口可见、不要最小化且不要被全屏窗口完全遮挡），再重新运行本命令。"
        ),
        "probes": probes,
    }

    out_file = Path(args.output).expanduser().resolve()
    out_file.parent.mkdir(parents=True, exist_ok=True)
    out_file.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(
        json.dumps(
            {
                "ok": report["ok"],
                "platform": sys.platform,
                "gemini_window_count": len(probes),
                "saved_to": str(out_file),
                "note": report["note"],
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0 if report["ok"] else 1


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Headless parallel dispatcher v1.4.0 for Gemini Desktop")
    sub = parser.add_subparsers(dest="subcommand", required=True)

    p_doc = sub.add_parser("doctor", help="Check Gemini Desktop headless readiness, mode, model, folder, and O(1) slice speed")
    p_doc.add_argument("--list-folders", action="store_true", help="Also list macOS Task-mode authorized folders")

    p_probe = sub.add_parser("probe-ui", help="Export privacy-redacted UI tree snapshot (for Windows/macOS adaptation)")
    p_probe.add_argument(
        "--output",
        default="gemini-ui-probe.json",
        help="Output JSON file path (default: ./gemini-ui-probe.json)",
    )

    p_run = sub.add_parser("run", help="Submit 1..4 prompts to Gemini Desktop and collect Markdown")
    p_run.add_argument("--tasks-stdin", action="store_true", help="Read tasks JSON array from stdin (avoids Windows 32KB argv limit)")
    p_run.add_argument("--tasks-json", help="JSON array of task objects or prompt strings")
    p_run.add_argument("--tasks-file", help="Path to JSON file containing tasks array")
    p_run.add_argument("--prompt", action="append", help="Single prompt string (repeatable up to 4)")
    p_run.add_argument("--mode", help="Dispatch mode: ask (对话) | task (仅 macOS 任务) | current (保持当前)")
    p_run.add_argument("--model", help="Target model (macOS): auto | hydrogen | neon | carbon | substring")
    p_run.add_argument("--folder", help="Authorized macOS local folder path or name (auto-enables task mode, single task only)")
    p_run.add_argument("--repo-dir", help="Cross-platform local project or Git repository directory to auto-package into prompt context")
    p_run.add_argument("--repo-glob", action="append", help="Optional glob filter for --repo-dir (repeatable, e.g. src/**/*.py)")
    p_run.add_argument("--git-diff", help="Optional Git diff mode for --repo-dir: working | staged | <rev/range>")
    p_run.add_argument("--keep-history", action="store_true", help="Keep single-task chat in sidebar instead of ephemeral temp chat")
    p_run.add_argument("--timeout", type=float, default=180.0, help="Max seconds to wait in this call")
    p_run.add_argument("--no-wait", action="store_true", help="Return job_id immediately after submission")

    p_wait = sub.add_parser("wait", help="Continue waiting for an existing job_id")
    p_wait.add_argument("--job-id", required=True, help="Job ID returned by run")
    p_wait.add_argument("--timeout", type=float, default=180.0, help="Max seconds to wait")

    p_status = sub.add_parser("status", help="Inspect recent jobs or a specific job_id")
    p_status.add_argument("--job-id", help="Optional specific job_id")

    p_slot = sub.add_parser(
        "slot",
        help="Manage persistent Gemini.app task slots (delegates to slot_manager.py)",
        add_help=False,
    )
    p_slot.add_argument("slot_args", nargs=argparse.REMAINDER)

    p_factory = sub.add_parser(
        "factory",
        help="Run async QC/rework factory scheduler (delegates to factory_scheduler.py)",
        add_help=False,
    )
    p_factory.add_argument("factory_args", nargs=argparse.REMAINDER)

    p_api = sub.add_parser(
        "api",
        help="Run dual-engine gemini-api pool commands (delegates to api_pool.py)",
        add_help=False,
    )
    p_api.add_argument("api_args", nargs=argparse.REMAINDER)

    p_dashboard = sub.add_parser(
        "dashboard",
        help="Render static status dashboard or mount via optional local preview service (default port 18890; delegates to dashboard_renderer.py)",
        add_help=False,
    )
    p_dashboard.add_argument("dashboard_args", nargs=argparse.REMAINDER)
    return parser


def _dispatch_delegate_subcommand(module_name: str, sub_args: list[str]) -> int:
    scripts_dir = str(Path(__file__).resolve().parent)
    if scripts_dir not in sys.path:
        sys.path.insert(0, scripts_dir)
    if module_name == "slot_manager":
        import slot_manager

        return slot_manager.main(sub_args)
    if module_name == "factory_scheduler":
        import factory_scheduler

        return factory_scheduler.main(sub_args)
    if module_name == "api_pool":
        import api_pool

        return api_pool.main(sub_args)
    if module_name == "dashboard_renderer":
        import dashboard_renderer

        return dashboard_renderer.main(sub_args)
    raise ValueError(f"Unsupported delegate module: {module_name}")


def _dispatch_slot_subcommand(slot_args: list[str]) -> int:
    return _dispatch_delegate_subcommand("slot_manager", slot_args)


def main(argv: list[str] | None = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    delegate_map = {
        "slot": "slot_manager",
        "factory": "factory_scheduler",
        "api": "api_pool",
        "dashboard": "dashboard_renderer",
    }
    if raw_argv and raw_argv[0] in delegate_map:
        if raw_argv[0] == "slot":
            return _dispatch_slot_subcommand(raw_argv[1:])
        return _dispatch_delegate_subcommand(delegate_map[raw_argv[0]], raw_argv[1:])
    parser = build_parser()
    args = parser.parse_args(raw_argv)
    try:
        if args.subcommand == "probe-ui":
            return cmd_probe_ui(args)
        if args.subcommand == "doctor":
            return cmd_doctor(args)
        if args.subcommand == "run":
            return cmd_run(args)
        if args.subcommand == "wait":
            return cmd_wait(args)
        if args.subcommand == "status":
            return cmd_status(args)
        if args.subcommand == "slot":
            return _dispatch_slot_subcommand(list(getattr(args, "slot_args", []) or []))
        if args.subcommand == "factory":
            return _dispatch_delegate_subcommand("factory_scheduler", list(getattr(args, "factory_args", []) or []))
        if args.subcommand == "api":
            return _dispatch_delegate_subcommand("api_pool", list(getattr(args, "api_args", []) or []))
        if args.subcommand == "dashboard":
            return _dispatch_delegate_subcommand("dashboard_renderer", list(getattr(args, "dashboard_args", []) or []))
        return 1
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1


if __name__ == "__main__":
    sys.exit(main())
