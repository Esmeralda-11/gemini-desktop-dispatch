#!/usr/bin/env python3
"""
Dual-engine API pool router and `gemini-api` CLI adapter for gemini-desktop-dispatch.

Zero third-party Python dependencies. Integrates cleanly with local `gemini-api`
(default `~/.local/bin/gemini-api`, overridable via `GEMINI_API_BIN`),
enforces secret/path redlines, routes between desktop Gemini 4-slot factory and
official API pool, and appends strictly redacted telemetry to
`STATE_ROOT/api_pool/usage.jsonl`.
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.parse
import uuid
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

try:
    import dispatcher as _dispatcher
except Exception:
    _dispatcher = None

try:
    import fcntl as _fcntl
except ImportError:
    _fcntl = None

try:
    import msvcrt as _msvcrt
except ImportError:
    _msvcrt = None


IS_WINDOWS = sys.platform == "win32"

DEFAULT_GEMINI_API_BIN = Path.home() / ".local" / "bin" / ("gemini-api.exe" if IS_WINDOWS else "gemini-api")
DEFAULT_API_MODEL = "gemini-4-hydrogen"
DEFAULT_IMAGE_MODEL = "gemini-nano-banana-2.1"
DEFAULT_DEEP_RESEARCH_AGENT = "deep-research-preview-04-2026"


def _subprocess_creationflags() -> int:
    return int(getattr(subprocess, "CREATE_NO_WINDOW", 0)) if IS_WINDOWS else 0


def _configure_windows_stdio() -> None:
    if IS_WINDOWS:
        for stream in (sys.stdin, sys.stdout, sys.stderr):
            with contextlib.suppress(Exception):
                stream.reconfigure(encoding="utf-8", errors="replace")  # type: ignore[attr-defined]

API_PREFERRED_KINDS = frozenset(
    {
        "api_batch",
        "multimodal",
        "deep_research",
        "quick_draft",
        "image_gen",
        "media_analyze",
        "transcribe",
    }
)
API_PREFERRED_COMMANDS = frozenset({"analyze", "image", "deep_research", "agent"})
LOCAL_WRITE_SLOT_MODES = frozenset({"git", "pack"})

_FALLBACK_SENSITIVE_PATH_PATTERNS = re.compile(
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

_FALLBACK_FORBIDDEN_OUTPUT_PATTERNS = re.compile(
    r"(^|[\\/])(\.zshrc|\.zprofile|\.zshenv|\.bashrc|\.bash_profile|\.profile|\.gitconfig|\.ssh|"
    r"Microsoft\.PowerShell_profile\.ps1|Microsoft\.VSCode_profile\.ps1|profile\.ps1|"
    r"Library[\\/]LaunchAgents|Library[\\/]LaunchDaemons|"
    r"Start Menu[\\/]Programs[\\/]Startup)([\\/]|$)",
    re.IGNORECASE,
)

_FALLBACK_FORBIDDEN_TREES = (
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

_SECRET_TEXT_REDACT_RE = re.compile(
    r"(AIza[0-9A-Za-z\-_]{16,}|Bearer\s+[0-9A-Za-z\-._~+/]+=*|x-goog-api-key\s*[:=]\s*\S+|"
    r"ya29\.[0-9A-Za-z\-_]+|sk-[0-9A-Za-z\-_]{16,})",
    re.IGNORECASE,
)

_FILES_API_URI_RE = re.compile(r"^files/[A-Za-z0-9._-]{1,128}$")
_YOUTUBE_HOSTS = frozenset({"youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "music.youtube.com"})

AUTH_SETUP_HINT_ZH = (
    "尚未配置官方接口池 (gemini-api) 鉴权。请由您本人在 Google AI Studio 手动创建接口密钥 (API Key)，"
    "并在终端执行配置命令 (gemini-api configure) 或导出环境变量 (GEMINI_API_KEY)；"
    "系统不会自动执行配置命令 (gemini-api configure)。"
)


def get_state_root(state_root: Path | str | None = None) -> Path:
    if state_root is not None and str(state_root).strip():
        return Path(str(state_root)).expanduser()
    env_home = os.environ.get("GEMINI_DESKTOP_DISPATCH_HOME", "").strip()
    if env_home:
        return Path(env_home).expanduser()
    if _dispatcher is not None and hasattr(_dispatcher, "STATE_ROOT"):
        return Path(_dispatcher.STATE_ROOT)
    return Path.home() / ".gemini" / "antigravity" / "plugin_data" / "gemini-desktop-dispatch"


def get_usage_ledger_path(state_root: Path | str | None = None) -> Path:
    return get_state_root(state_root) / "api_pool" / "usage.jsonl"


def now_iso() -> str:
    if _dispatcher is not None and hasattr(_dispatcher, "now_iso"):
        return str(_dispatcher.now_iso())
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def _sanitize_text(text: str, max_len: int = 400) -> str:
    cleaned = _SECRET_TEXT_REDACT_RE.sub("[REDACTED]", str(text or "")).strip()
    if len(cleaned) > max_len:
        return cleaned[: max_len - 3] + "..."
    return cleaned


def _redact_preview_headers(obj: Any) -> Any:
    """Recursively redact sensitive HTTP headers or credential fields in dry-run previews."""
    if isinstance(obj, dict):
        out: dict[str, Any] = {}
        for k, v in obj.items():
            kl = str(k).lower()
            if kl in ("authorization", "x-goog-api-key", "api-key", "api_key", "access-token", "access_token"):
                out[k] = "[REDACTED]"
            else:
                out[k] = _redact_preview_headers(v)
        return out
    if isinstance(obj, list):
        return [_redact_preview_headers(x) for x in obj]
    if isinstance(obj, str):
        return _SECRET_TEXT_REDACT_RE.sub("[REDACTED]", obj)
    return obj


def _is_sensitive_path(path_str: str) -> bool:
    if _dispatcher is not None and hasattr(_dispatcher, "_is_sensitive_path"):
        return bool(_dispatcher._is_sensitive_path(path_str))
    raw = str(path_str or "").strip()
    if not raw:
        return False
    return bool(_FALLBACK_SENSITIVE_PATH_PATTERNS.search(raw))


def _is_windows_unc_or_device_path(path_str: str) -> bool:
    if _dispatcher is not None and hasattr(_dispatcher, "_is_windows_unc_or_device_path"):
        return bool(_dispatcher._is_windows_unc_or_device_path(path_str))
    cleaned = str(path_str or "").strip()
    if not cleaned:
        return False
    norm_slash = cleaned.replace("/", "\\")
    if norm_slash.lower().startswith("\\\\?\\unc\\"):
        return True
    if norm_slash.startswith("\\\\.\\"):
        return True
    if norm_slash.startswith("\\\\?\\"):
        tail = norm_slash[4:]
        return not bool(re.match(r"^[A-Za-z]:\\", tail))
    return norm_slash.startswith("\\\\")


def validate_output_file_path(out_path_raw: str) -> Path:
    if _dispatcher is not None and hasattr(_dispatcher, "validate_output_file_path"):
        return _dispatcher.validate_output_file_path(out_path_raw)
    raw = str(out_path_raw or "").strip()
    if not raw:
        raise ValueError("输出文件路径 (output_file) 不能为空")
    if _is_windows_unc_or_device_path(raw):
        raise ValueError(f"安全红线拦截：禁止写入网络共享（UNC）或系统设备路径 ({raw})")
    if _is_sensitive_path(raw) or _FALLBACK_FORBIDDEN_OUTPUT_PATTERNS.search(raw):
        raise ValueError(f"安全红线拦截：禁止写入疑似敏感路径或系统配置文件 ({raw})")
    resolved = Path(raw).expanduser().resolve()
    p_str = str(resolved)
    if _is_sensitive_path(p_str) or _FALLBACK_FORBIDDEN_OUTPUT_PATTERNS.search(p_str):
        raise ValueError(f"安全红线拦截：禁止写入疑似敏感路径或系统配置文件 ({resolved})")
    for root in _FALLBACK_FORBIDDEN_TREES:
        root_p = Path(root)
        try:
            resolved.relative_to(root_p)
            raise ValueError(f"安全红线拦截：禁止写入系统关键目录 ({resolved})")
        except ValueError as exc:
            if "安全红线拦截" in str(exc):
                raise
    if resolved.exists() and resolved.is_dir():
        raise ValueError(f"输出文件路径 (output_file) 指向目录而非文件: {resolved}")
    return resolved


def validate_input_files(input_files: list[str] | None) -> list[str]:
    """Validate input files/URIs before passing to gemini-api.

    Blocks Windows UNC/device paths and secrets/credentials (both raw path and
    symlink-resolved target), while safely allowing `.env.example`, `.env.sample`,
    and `.env.template`. Also accepts valid `files/<id>` Gemini Files API URIs
    and YouTube URLs.
    """
    if not input_files:
        return []
    if not isinstance(input_files, (list, tuple)):
        raise ValueError("输入文件列表 (input_files) 必须为路径数组")

    validated: list[str] = []
    for item in input_files:
        raw = str(item or "").strip()
        if not raw:
            continue
        if "\x00" in raw or "\n" in raw or "\r" in raw:
            raise ValueError("安全红线拦截：输入文件路径包含非法控制字符")

        if raw.startswith("files/"):
            if not _FILES_API_URI_RE.fullmatch(raw):
                raise ValueError(f"无效的云端文件标识 (files/<id>): {raw}")
            validated.append(raw)
            continue

        if raw.startswith(("http://", "https://")):
            parsed = urllib.parse.urlparse(raw)
            host = (parsed.hostname or "").lower()
            if host in _YOUTUBE_HOSTS:
                validated.append(raw)
                continue
            raise ValueError(f"安全红线拦截：输入 URL 仅允许受支持的 YouTube 链接 ({raw})")

        if _is_windows_unc_or_device_path(raw):
            raise ValueError(f"安全红线拦截：禁止将网络共享（UNC）或系统设备路径传入接口池 ({raw})")

        if _is_sensitive_path(raw):
            raise ValueError(f"安全红线拦截：禁止将疑似凭据或密钥文件传入接口池 ({raw})")

        p_raw = Path(raw).expanduser()
        resolved = p_raw.resolve()
        resolved_str = str(resolved)
        if _is_sensitive_path(resolved_str):
            raise ValueError(f"安全红线拦截：输入文件解析后命中疑似凭据或密钥路径 ({resolved_str})")
        if not resolved.exists():
            raise ValueError(f"输入文件不存在: {raw}")
        if not resolved.is_file():
            raise ValueError(f"输入路径必须是文件而非目录: {raw}")
        validated.append(resolved_str)
    return validated


def _is_executable_file(path: Path) -> bool:
    try:
        return path.is_file() and os.access(path, os.X_OK)
    except OSError:
        return False


def _resolve_bin_candidate(raw_spec: str) -> str | None:
    cleaned = str(raw_spec or "").strip()
    if not cleaned:
        return None
    has_sep = ("/" in cleaned) or ("\\" in cleaned) or cleaned.startswith("~")
    if not has_sep:
        which_hit = shutil.which(cleaned)
        if which_hit and _is_executable_file(Path(which_hit)):
            return which_hit
        return None
    cand = Path(cleaned).expanduser()
    if _is_executable_file(cand):
        return str(cand)
    return None


def resolve_gemini_api_bin() -> str | None:
    env_bin = os.environ.get("GEMINI_API_BIN", "").strip()
    if env_bin:
        return _resolve_bin_candidate(env_bin)

    which_names = ("gemini-api.exe", "gemini-api", "gemini-api.cmd") if IS_WINDOWS else ("gemini-api",)
    for name in which_names:
        which_hit = shutil.which(name)
        if which_hit and _is_executable_file(Path(which_hit)):
            return which_hit

    candidates: list[Path] = []
    if IS_WINDOWS:
        candidates.extend(
            [
                Path.home() / ".local" / "bin" / "gemini-api.exe",
                Path.home() / ".local" / "bin" / "gemini-api.cmd",
                Path.home() / ".local" / "bin" / "gemini-api",
            ]
        )
        appdata = os.environ.get("APPDATA", "").strip()
        if appdata:
            candidates.append(Path(appdata) / "npm" / "gemini-api.cmd")
            candidates.append(Path(appdata) / "npm" / "gemini-api.exe")
    else:
        candidates.extend(
            [
                Path.home() / ".local" / "bin" / "gemini-api",
                Path("/opt/homebrew/bin/gemini-api"),
                Path("/usr/local/bin/gemini-api"),
            ]
        )

    for cand in candidates:
        if _is_executable_file(cand):
            return str(cand)
    return None


def _parse_json_output(raw_stdout: str) -> tuple[dict[str, Any] | None, list[dict[str, Any]]]:
    """Parse either a single JSON object or NDJSON event lines from gemini-api stdout."""
    text = (raw_stdout or "").strip()
    if not text:
        return None, []
    try:
        parsed = json.loads(text)
        if isinstance(parsed, dict):
            return parsed, [parsed]
        return {"value": parsed}, []
    except json.JSONDecodeError:
        pass

    events: list[dict[str, Any]] = []
    for line in text.splitlines():
        s = line.strip()
        if not s:
            continue
        try:
            obj = json.loads(s)
            if isinstance(obj, dict):
                events.append(obj)
        except json.JSONDecodeError:
            continue
    if events:
        return events[-1], events
    return None, []


def _extract_model_text(payload: dict[str, Any] | None, events: list[dict[str, Any]] | None = None) -> str:
    """Extract reply text from Interactions API `.steps[]` (`type == 'model_output'`) or fallbacks."""
    if not isinstance(payload, dict):
        return ""

    chunks: list[str] = []

    # 1. Interactions API v1beta `.steps[]` with `type == "model_output"`
    steps = payload.get("steps")
    if isinstance(steps, list):
        for step in steps:
            if not isinstance(step, dict):
                continue
            if str(step.get("type") or "").strip().lower() != "model_output":
                continue
            content = step.get("content")
            if isinstance(content, list):
                for part in content:
                    if isinstance(part, dict):
                        ptype = str(part.get("type") or "text").strip().lower()
                        if ptype in ("text", "output_text", "") and isinstance(part.get("text"), str):
                            chunks.append(part["text"])
                    elif isinstance(part, str):
                        chunks.append(part)
            elif isinstance(content, str) and content:
                chunks.append(content)
            elif isinstance(step.get("text"), str) and step["text"]:
                chunks.append(step["text"])
        if chunks:
            return "".join(chunks)

    # 2. Interactions API `.outputs[]`
    outputs = payload.get("outputs")
    if isinstance(outputs, list):
        for out in outputs:
            if isinstance(out, dict):
                otype = str(out.get("type") or "text").strip().lower()
                if otype in ("text", "output_text", "") and isinstance(out.get("text"), str):
                    chunks.append(out["text"])
                elif isinstance(out.get("content"), str):
                    chunks.append(out["content"])
        if chunks:
            return "".join(chunks)

    # 3. Direct fallback fields
    for key in ("text", "output_text", "markdown", "response", "answer"):
        val = payload.get(key)
        if isinstance(val, str) and val:
            return val

    # 4. GenerateContent `.candidates[0].content.parts[].text`
    candidates = payload.get("candidates")
    if isinstance(candidates, list) and candidates:
        first = candidates[0]
        if isinstance(first, dict):
            content = first.get("content")
            if isinstance(content, dict) and isinstance(content.get("parts"), list):
                for part in content["parts"]:
                    if isinstance(part, dict) and isinstance(part.get("text"), str):
                        chunks.append(part["text"])
                if chunks:
                    return "".join(chunks)

    # 5. NDJSON streaming delta fallback
    if events:
        for ev in events:
            data = ev.get("data") if isinstance(ev.get("data"), dict) else ev
            delta = data.get("delta") if isinstance(data.get("delta"), dict) else None
            if delta and isinstance(delta.get("text"), str):
                chunks.append(delta["text"])
            elif isinstance(data.get("text"), str):
                chunks.append(data["text"])
        if chunks:
            return "".join(chunks)

    return ""


def _int_or_zero(val: Any) -> int:
    try:
        return max(0, int(val))
    except (TypeError, ValueError):
        return 0


def _extract_usage(payload: dict[str, Any] | None) -> dict[str, int]:
    raw = None
    if isinstance(payload, dict):
        for k in ("usage", "usageMetadata", "usage_metadata"):
            if isinstance(payload.get(k), dict):
                raw = payload[k]
                break
    if not isinstance(raw, dict):
        return {"input_tokens": 0, "output_tokens": 0, "thought_tokens": 0, "total_tokens": 0}

    input_tokens = _int_or_zero(
        raw.get("total_input_tokens")
        or raw.get("input_tokens")
        or raw.get("prompt_tokens")
        or raw.get("promptTokenCount")
    )
    output_tokens = _int_or_zero(
        raw.get("total_output_tokens")
        or raw.get("output_tokens")
        or raw.get("candidates_tokens")
        or raw.get("candidatesTokenCount")
    )
    thought_tokens = _int_or_zero(
        raw.get("total_thought_tokens")
        or raw.get("thought_tokens")
        or raw.get("thoughtsTokenCount")
    )
    total_tokens = _int_or_zero(raw.get("total_tokens") or raw.get("totalTokenCount"))
    if total_tokens == 0 and (input_tokens or output_tokens or thought_tokens):
        total_tokens = input_tokens + output_tokens + thought_tokens

    return {
        "input_tokens": input_tokens,
        "output_tokens": output_tokens,
        "thought_tokens": thought_tokens,
        "total_tokens": total_tokens,
    }


def _extract_interaction_id(payload: dict[str, Any] | None) -> str | None:
    if not isinstance(payload, dict):
        return None
    for key in ("id", "interaction_id", "response_id"):
        val = payload.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    return None


@contextlib.contextmanager
def _usage_file_lock(lock_path: Path, timeout_sec: float = 10.0):
    lock_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    deadline = time.monotonic() + timeout_sec
    locked = False
    try:
        while True:
            try:
                if _fcntl is not None:
                    _fcntl.flock(fd, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
                elif _msvcrt is not None:
                    _msvcrt.locking(fd, _msvcrt.LK_NBLCK, 1)
                locked = True
                break
            except OSError:
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"等待接口池账本锁超时 ({lock_path})")
                time.sleep(0.05)
        yield
    finally:
        if locked:
            try:
                if _fcntl is not None:
                    _fcntl.flock(fd, _fcntl.LOCK_UN)
                elif _msvcrt is not None:
                    _msvcrt.locking(fd, _msvcrt.LK_UNLCK, 1)
            except OSError:
                pass
        os.close(fd)


def _append_usage_row(
    *,
    task_id: str | None,
    command: str,
    model: str,
    ok: bool,
    duration_sec: float,
    usage: dict[str, int],
    error_code: str | None,
    interaction_id: str | None = None,
) -> None:
    """Append a strictly redacted telemetry row (zero secrets, zero prompts) to usage.jsonl."""
    ledger_path = get_usage_ledger_path()
    lock_path = ledger_path.with_name("usage.lock")
    row = {
        "timestamp": now_iso(),
        "task_id": str(task_id) if task_id else None,
        "command": str(command or "generate"),
        "model": str(model or DEFAULT_API_MODEL),
        "ok": bool(ok),
        "duration_sec": round(max(0.0, float(duration_sec)), 3),
        "interaction_id": str(interaction_id) if interaction_id else None,
        "usage": {
            "input_tokens": _int_or_zero(usage.get("input_tokens")),
            "output_tokens": _int_or_zero(usage.get("output_tokens")),
            "thought_tokens": _int_or_zero(usage.get("thought_tokens")),
            "total_tokens": _int_or_zero(usage.get("total_tokens")),
        },
        "error_code": str(error_code) if error_code else None,
    }
    line = json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n"
    with _usage_file_lock(lock_path):
        ledger_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with ledger_path.open("a", encoding="utf-8") as fh:
            fh.write(line)
            fh.flush()


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def check_api_status(*, bin_path: str | None = None, timeout_sec: float = 15.0) -> dict[str, Any]:
    """Check local `gemini-api` binary availability and authentication readiness.

    NEVER runs `gemini-api configure` and NEVER returns or logs API key / token values.
    """
    resolved_bin = _resolve_bin_candidate(bin_path) if bin_path else resolve_gemini_api_bin()
    if not resolved_bin or not _is_executable_file(Path(resolved_bin)):
        return {
            "ok": False,
            "installed": False,
            "bin_path": resolved_bin,
            "authenticated": False,
            "auth_required": True,
            "auth_source": "missing_binary",
            "default_model": DEFAULT_API_MODEL,
            "setup_hint": "未找到可执行的 gemini-api 命令行工具，请先安装或通过 GEMINI_API_BIN 指定路径。",
            "error": f"gemini-api 可执行文件不存在或不可执行: {resolved_bin or bin_path or '(not found)'}",
        }

    argv = [resolved_bin, "whoami", "--no-interactive", "-o", "json"]
    try:
        proc = subprocess.run(
            argv,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            creationflags=_subprocess_creationflags(),
            timeout=timeout_sec,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return {
            "ok": False,
            "installed": True,
            "bin_path": resolved_bin,
            "authenticated": False,
            "auth_required": True,
            "auth_source": "timeout",
            "default_model": DEFAULT_API_MODEL,
            "setup_hint": AUTH_SETUP_HINT_ZH,
            "error": f"执行 gemini-api whoami 超时 ({timeout_sec}s)",
        }
    except OSError as exc:
        return {
            "ok": False,
            "installed": False,
            "bin_path": resolved_bin,
            "authenticated": False,
            "auth_required": True,
            "auth_source": "exec_error",
            "default_model": DEFAULT_API_MODEL,
            "setup_hint": AUTH_SETUP_HINT_ZH,
            "error": _sanitize_text(str(exc)),
        }

    payload, _ = _parse_json_output(proc.stdout)
    combined_lower = (proc.stdout + "\n" + proc.stderr).lower()

    if proc.returncode == 3:
        return {
            "ok": True,
            "installed": True,
            "bin_path": resolved_bin,
            "authenticated": False,
            "auth_required": True,
            "auth_source": "unset",
            "default_model": DEFAULT_API_MODEL,
            "setup_hint": AUTH_SETUP_HINT_ZH,
        }

    if proc.returncode == 0 and isinstance(payload, dict):
        creds = payload.get("credentials") if isinstance(payload.get("credentials"), dict) else {}
        api_key_obj = creds.get("api-key") or creds.get("api_key") or {}
        token_obj = creds.get("access-token") or creds.get("access_token") or {}
        api_key_src = str(api_key_obj.get("source") if isinstance(api_key_obj, dict) else "unset").strip().lower()
        token_src = str(token_obj.get("source") if isinstance(token_obj, dict) else "unset").strip().lower()

        if api_key_src and api_key_src not in ("unset", "none", "null"):
            authenticated = True
            auth_source = f"api-key:{api_key_src}"
        elif token_src and token_src not in ("unset", "none", "null"):
            authenticated = True
            auth_source = f"access-token:{token_src}"
        else:
            authenticated = False
            auth_source = "unset"

        result: dict[str, Any] = {
            "ok": True,
            "installed": True,
            "bin_path": resolved_bin,
            "authenticated": authenticated,
            "auth_required": not authenticated,
            "auth_source": auth_source,
            "default_model": DEFAULT_API_MODEL,
        }
        if not authenticated:
            result["setup_hint"] = AUTH_SETUP_HINT_ZH
        return result

    if "no api key found" in combined_lower or "authentication_error" in combined_lower:
        return {
            "ok": True,
            "installed": True,
            "bin_path": resolved_bin,
            "authenticated": False,
            "auth_required": True,
            "auth_source": "unset",
            "default_model": DEFAULT_API_MODEL,
            "setup_hint": AUTH_SETUP_HINT_ZH,
        }

    return {
        "ok": False,
        "installed": True,
        "bin_path": resolved_bin,
        "authenticated": False,
        "auth_required": True,
        "auth_source": "error",
        "default_model": DEFAULT_API_MODEL,
        "setup_hint": AUTH_SETUP_HINT_ZH,
        "error": _sanitize_text(proc.stderr or proc.stdout or f"gemini-api whoami 异常退出 (exit={proc.returncode})"),
    }


def choose_engine(
    task_spec: dict[str, Any],
    *,
    api_authenticated: bool,
    free_desktop_slots: int,
) -> tuple[str, str]:
    """Choose execution engine (`"desktop"` or `"api"`) and return `(engine, reason)`.

    Rules:
    1. Local writes (`folder` / `workspace_dir` / `slot_mode in ("git", "pack")` / `source_repo`)
       ALWAYS route to `"desktop"`.
    2. Explicit `engine="api"` or `engine="desktop"` is respected (when not a local write).
    3. `engine="auto"` routes `api_batch` / `multimodal` / `deep_research` / `quick_draft`
       (or pure text when desktop slots are full) to `"api"` when `api_authenticated=True`,
       otherwise cleanly falls back to `"desktop"`.
    """
    spec = task_spec if isinstance(task_spec, dict) else {}
    folder = str(spec.get("folder") or spec.get("workspace_dir") or "").strip()
    slot_mode = str(spec.get("slot_mode") or "").strip().lower()
    mode_field = str(spec.get("mode") or "").strip().lower()
    source_repo = str(spec.get("source_repo") or "").strip()
    has_local_write = bool(
        folder
        or slot_mode in LOCAL_WRITE_SLOT_MODES
        or mode_field in LOCAL_WRITE_SLOT_MODES
        or source_repo
        or spec.get("local_write")
    )

    if has_local_write:
        return (
            "desktop",
            "本地目录或槽位写入任务（folder / slot_mode=git|pack）固定路由至桌面端四槽位工坊 (desktop)",
        )

    requested = str(spec.get("engine") or "auto").strip().lower()
    if requested == "desktop":
        return ("desktop", "任务显式指定桌面端工坊引擎 (desktop)")
    if requested == "api":
        if api_authenticated:
            return ("api", "任务显式指定官方接口池引擎 (api) 且鉴权已就绪")
        return ("api", "任务显式指定官方接口池引擎 (api)，当前尚未完成鉴权 (auth_required)")
    if requested not in ("", "auto"):
        raise ValueError(f"不支持的执行引擎选项 (engine): {requested!r}，可选值为 auto / desktop / api")

    kind = str(spec.get("kind") or spec.get("task_kind") or spec.get("type") or "").strip().lower()
    cmd = str(spec.get("command") or "").strip().lower()
    is_api_preferred = (kind in API_PREFERRED_KINDS) or (cmd in API_PREFERRED_COMMANDS)

    if api_authenticated:
        if is_api_preferred:
            tag = kind or cmd
            return (
                "api",
                f"自动路由：任务类型 ({tag}) 适合官方接口池 (gemini-api) 且鉴权已就绪，直走官方接口池 (api)",
            )
        if int(free_desktop_slots) <= 0:
            return (
                "api",
                "自动路由：桌面端空闲槽位为 0，纯文本任务自动分流至官方接口池 (api)",
            )
        return (
            "desktop",
            f"自动路由：桌面端仍有 {int(free_desktop_slots)} 个空闲槽位，常规任务优先使用桌面端工坊 (desktop)",
        )

    return (
        "desktop",
        "自动路由回退：官方接口池 (gemini-api) 尚未完成鉴权，自动回退至桌面端工坊 (desktop)",
    )


def run_api_task(
    prompt: str,
    *,
    model: str = DEFAULT_API_MODEL,
    command: str = "generate",
    system: str | None = None,
    input_files: list[str] | None = None,
    previous_interaction_id: str | None = None,
    output_file: str | None = None,
    timeout_sec: float = 180.0,
    dry_run: bool = False,
    task_id: str | None = None,
    agent: str | None = None,
    extra_args: list[str] | None = None,
    bin_path: str | None = None,
    check_auth_preflight: bool = True,
) -> dict[str, Any]:
    """Execute one API task via local `gemini-api` CLI and record redacted telemetry.

    Note: In `gemini-api 0.5.0`, `--usage` dumps the CLI KDL usage spec rather than
    requesting token usage, whereas `--stream=false -o json` returns `{id, status, steps, usage}`
    directly. Therefore `--usage` is deliberately omitted from subprocess invocations.
    """
    cmd = str(command or "generate").strip().lower()
    if cmd not in ("generate", "analyze", "image", "deep_research", "agent"):
        raise ValueError(f"不支持的官方接口子命令 (command): {command!r}")

    prompt_str = str(prompt or "")
    validated_inputs = validate_input_files(input_files)
    if cmd == "analyze" and not validated_inputs:
        raise ValueError("多模态分析命令 (analyze) 至少需要提供一个输入文件 (input_files)")
    if cmd != "analyze" and not prompt_str.strip():
        raise ValueError("接口池任务提示词 (prompt) 不能为空")

    validated_output: Path | None = None
    if output_file is not None and str(output_file).strip():
        validated_output = validate_output_file_path(str(output_file))

    active_model = str(model or DEFAULT_API_MODEL).strip() or DEFAULT_API_MODEL
    if cmd == "image" and active_model == DEFAULT_API_MODEL:
        active_model = DEFAULT_IMAGE_MODEL
    elif cmd == "deep_research":
        active_model = str(agent or DEFAULT_DEEP_RESEARCH_AGENT).strip()

    resolved_bin = _resolve_bin_candidate(bin_path) if bin_path else resolve_gemini_api_bin()
    t0 = time.monotonic()

    if not resolved_bin or not _is_executable_file(Path(resolved_bin)):
        duration_sec = round(time.monotonic() - t0, 3)
        empty_usage = _extract_usage(None)
        if not dry_run:
            _append_usage_row(
                task_id=task_id,
                command=cmd,
                model=active_model,
                ok=False,
                duration_sec=duration_sec,
                usage=empty_usage,
                error_code="binary_missing",
            )
        return {
            "ok": False,
            "engine": "api",
            "command": cmd,
            "model": active_model,
            "dry_run": dry_run,
            "task_id": task_id,
            "interaction_id": None,
            "text": "",
            "usage": empty_usage,
            "duration_sec": duration_sec,
            "saved_to": None,
            "auth_required": False,
            "error_code": "binary_missing",
            "error": f"未找到可执行的 gemini-api 工具: {resolved_bin or bin_path or '(not found)'}",
        }

    # Pre-flight local auth check avoids unnecessary HTTP 403 round-trips when unset.
    if not dry_run and check_auth_preflight:
        status = check_api_status(bin_path=resolved_bin, timeout_sec=min(15.0, float(timeout_sec)))
        if status.get("ok") and status.get("auth_required"):
            duration_sec = round(time.monotonic() - t0, 3)
            empty_usage = _extract_usage(None)
            _append_usage_row(
                task_id=task_id,
                command=cmd,
                model=active_model,
                ok=False,
                duration_sec=duration_sec,
                usage=empty_usage,
                error_code="auth_required",
            )
            return {
                "ok": False,
                "engine": "api",
                "command": cmd,
                "model": active_model,
                "dry_run": False,
                "task_id": task_id,
                "interaction_id": None,
                "text": "",
                "usage": empty_usage,
                "duration_sec": duration_sec,
                "saved_to": None,
                "auth_required": True,
                "error_code": "auth_required",
                "error": AUTH_SETUP_HINT_ZH,
                "setup_hint": AUTH_SETUP_HINT_ZH,
            }

    argv: list[str]
    stdin_text: str | None = None

    if cmd == "generate":
        argv = [
            resolved_bin,
            "generate",
            "--no-interactive",
            "--stream=false",
            "-o",
            "json",
            "-m",
            active_model,
        ]
        if system:
            argv += ["--system", str(system)]
        if previous_interaction_id:
            argv += ["--previous-interaction-id", str(previous_interaction_id)]
        for inp in validated_inputs:
            argv += ["-i", inp]
        if dry_run:
            argv.append("--dry-run")
        if extra_args:
            argv.extend(str(a) for a in extra_args)
        argv.append("--stdin")
        stdin_text = prompt_str
    elif cmd == "analyze":
        argv = [
            resolved_bin,
            "analyze",
            "--no-interactive",
            "-o",
            "json",
            "-m",
            active_model,
        ]
        if system:
            argv += ["--system", str(system)]
        for inp in validated_inputs:
            argv += ["-i", inp]
        if dry_run:
            argv.append("--dry-run")
        if extra_args:
            argv.extend(str(a) for a in extra_args)
        if prompt_str.strip():
            argv += ["--", prompt_str]
    elif cmd == "image":
        argv = [
            resolved_bin,
            "image",
            "--no-interactive",
            "-o",
            "json",
            "-m",
            active_model,
        ]
        if previous_interaction_id:
            argv += ["--previous-interaction-id", str(previous_interaction_id)]
        for inp in validated_inputs:
            argv += ["-i", inp]
        if validated_output is not None and not dry_run:
            validated_output.parent.mkdir(parents=True, exist_ok=True)
            argv += ["--out", str(validated_output)]
        elif validated_output is not None and dry_run:
            argv += ["--out", str(validated_output)]
        if dry_run:
            argv.append("--dry-run")
        if extra_args:
            argv.extend(str(a) for a in extra_args)
        argv.append("--stdin")
        stdin_text = prompt_str
    else:  # deep_research or agent
        argv = [resolved_bin, "agent", "run", "--no-interactive", "-o", "json"]
        if cmd == "deep_research":
            argv += ["--agent", str(agent or DEFAULT_DEEP_RESEARCH_AGENT), "--background"]
        elif agent:
            argv += ["--agent", str(agent), "--stream=false"]
        else:
            argv += ["--stream=false", "-m", active_model]
        if previous_interaction_id:
            argv += ["--previous-interaction-id", str(previous_interaction_id)]
        for inp in validated_inputs:
            argv += ["-i", inp]
        if dry_run:
            argv.append("--dry-run")
        if extra_args:
            argv.extend(str(a) for a in extra_args)
        argv += ["--", prompt_str]

    try:
        proc = subprocess.run(
            argv,
            input=stdin_text,
            stdin=subprocess.DEVNULL if stdin_text is None else None,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            creationflags=_subprocess_creationflags(),
            timeout=float(timeout_sec),
            check=False,
        )
    except subprocess.TimeoutExpired:
        duration_sec = round(time.monotonic() - t0, 3)
        empty_usage = _extract_usage(None)
        if not dry_run:
            _append_usage_row(
                task_id=task_id,
                command=cmd,
                model=active_model,
                ok=False,
                duration_sec=duration_sec,
                usage=empty_usage,
                error_code="timeout",
            )
        return {
            "ok": False,
            "engine": "api",
            "command": cmd,
            "model": active_model,
            "dry_run": dry_run,
            "task_id": task_id,
            "interaction_id": None,
            "text": "",
            "usage": empty_usage,
            "duration_sec": duration_sec,
            "saved_to": None,
            "auth_required": False,
            "error_code": "timeout",
            "error": f"官方接口池执行超时 ({timeout_sec}s)",
        }
    except OSError as exc:
        duration_sec = round(time.monotonic() - t0, 3)
        empty_usage = _extract_usage(None)
        if not dry_run:
            _append_usage_row(
                task_id=task_id,
                command=cmd,
                model=active_model,
                ok=False,
                duration_sec=duration_sec,
                usage=empty_usage,
                error_code="exec_error",
            )
        return {
            "ok": False,
            "engine": "api",
            "command": cmd,
            "model": active_model,
            "dry_run": dry_run,
            "task_id": task_id,
            "interaction_id": None,
            "text": "",
            "usage": empty_usage,
            "duration_sec": duration_sec,
            "saved_to": None,
            "auth_required": False,
            "error_code": "exec_error",
            "error": _sanitize_text(f"调用 gemini-api 进程失败: {exc}"),
        }

    duration_sec = round(time.monotonic() - t0, 3)
    payload, events = _parse_json_output(proc.stdout)
    usage = _extract_usage(payload)
    interaction_id = _extract_interaction_id(payload)

    if proc.returncode != 0:
        auth_required = proc.returncode == 3 or (
            isinstance(payload, dict) and str(payload.get("error_type") or "") == "authentication_error"
        )
        if auth_required:
            error_code = "auth_required"
        elif proc.returncode == 2:
            error_code = "usage_error"
        else:
            error_code = f"exit_{proc.returncode}"

        err_msg = ""
        if isinstance(payload, dict):
            err_obj = payload.get("error")
            if isinstance(err_obj, dict) and err_obj.get("message"):
                err_msg = str(err_obj["message"])
            elif payload.get("message"):
                err_msg = str(payload["message"])
        if not err_msg:
            err_msg = proc.stderr or proc.stdout or f"gemini-api 返回非零退出码 {proc.returncode}"
        err_msg = _sanitize_text(err_msg)

        if not dry_run:
            _append_usage_row(
                task_id=task_id,
                command=cmd,
                model=active_model,
                ok=False,
                duration_sec=duration_sec,
                usage=usage,
                error_code=error_code,
                interaction_id=interaction_id,
            )
        out_err: dict[str, Any] = {
            "ok": False,
            "engine": "api",
            "command": cmd,
            "model": active_model,
            "dry_run": dry_run,
            "task_id": task_id,
            "interaction_id": interaction_id,
            "text": "",
            "usage": usage,
            "duration_sec": duration_sec,
            "saved_to": None,
            "auth_required": auth_required,
            "error_code": error_code,
            "error": err_msg,
        }
        if auth_required:
            out_err["setup_hint"] = AUTH_SETUP_HINT_ZH
        return out_err

    if payload is None:
        if not dry_run:
            _append_usage_row(
                task_id=task_id,
                command=cmd,
                model=active_model,
                ok=False,
                duration_sec=duration_sec,
                usage=usage,
                error_code="invalid_json",
                interaction_id=None,
            )
        return {
            "ok": False,
            "engine": "api",
            "command": cmd,
            "model": active_model,
            "dry_run": dry_run,
            "task_id": task_id,
            "interaction_id": None,
            "text": "",
            "usage": usage,
            "duration_sec": duration_sec,
            "saved_to": None,
            "auth_required": False,
            "error_code": "invalid_json",
            "error": _sanitize_text(
                proc.stderr or proc.stdout or "gemini-api 返回空内容或非法 JSON，未写入输出文件"
            ),
        }

    if dry_run:
        return {
            "ok": True,
            "engine": "api",
            "command": cmd,
            "model": active_model,
            "dry_run": True,
            "task_id": task_id,
            "interaction_id": None,
            "text": "",
            "usage": usage,
            "duration_sec": duration_sec,
            "saved_to": None,
            "auth_required": False,
            "error_code": None,
            "dry_run_request": _redact_preview_headers(payload),
        }

    text = _extract_model_text(payload, events)
    saved_to: str | None = None
    if cmd == "image":
        raw_img_path = payload.get("path") if isinstance(payload, dict) else None
        if isinstance(raw_img_path, str) and raw_img_path.strip():
            saved_to = raw_img_path.strip()
        elif validated_output is not None and validated_output.is_file():
            saved_to = str(validated_output)
    elif validated_output is not None:
        _atomic_write_text(validated_output, text)
        saved_to = str(validated_output)

    _append_usage_row(
        task_id=task_id,
        command=cmd,
        model=active_model,
        ok=True,
        duration_sec=duration_sec,
        usage=usage,
        error_code=None,
        interaction_id=interaction_id,
    )

    return {
        "ok": True,
        "engine": "api",
        "command": cmd,
        "model": active_model,
        "dry_run": False,
        "task_id": task_id,
        "interaction_id": interaction_id,
        "text": text,
        "usage": usage,
        "duration_sec": duration_sec,
        "saved_to": saved_to,
        "auth_required": False,
        "error_code": None,
    }


def _parse_iso_dt(raw: str | None) -> dt.datetime | None:
    if not raw or not isinstance(raw, str):
        return None
    try:
        parsed = dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.datetime.now().astimezone().tzinfo)
        return parsed
    except ValueError:
        return None


def summarize_usage(
    days: int = 7,
    *,
    recent_limit: int = 10,
    state_root: Path | str | None = None,
) -> dict[str, Any]:
    """Aggregate call count, success rate, total tokens, and recent redacted rows."""
    ledger_path = get_usage_ledger_path(state_root=state_root)
    now_dt = dt.datetime.now().astimezone()
    cutoff = now_dt - dt.timedelta(days=int(days)) if int(days) > 0 else None

    rows: list[dict[str, Any]] = []
    if ledger_path.exists():
        try:
            with ledger_path.open("r", encoding="utf-8") as fh:
                for line in fh:
                    s = line.strip()
                    if not s:
                        continue
                    try:
                        obj = json.loads(s)
                    except json.JSONDecodeError:
                        continue
                    if not isinstance(obj, dict):
                        continue
                    if cutoff is not None:
                        ts = _parse_iso_dt(obj.get("timestamp"))
                        if ts is not None and ts < cutoff:
                            continue
                    rows.append(obj)
        except OSError:
            rows = []

    total_calls = len(rows)
    success_calls = 0
    failed_calls = 0
    input_tokens = 0
    output_tokens = 0
    thought_tokens = 0
    total_tokens = 0
    duration_sum = 0.0
    by_model: dict[str, dict[str, int]] = {}
    by_error_code: dict[str, int] = {}

    for r in rows:
        ok_flag = bool(r.get("ok"))
        if ok_flag:
            success_calls += 1
        else:
            failed_calls += 1
            ec = str(r.get("error_code") or "unknown")
            by_error_code[ec] = by_error_code.get(ec, 0) + 1

        usage = r.get("usage") if isinstance(r.get("usage"), dict) else {}
        inp = _int_or_zero(usage.get("input_tokens"))
        out = _int_or_zero(usage.get("output_tokens"))
        tho = _int_or_zero(usage.get("thought_tokens"))
        tot = _int_or_zero(usage.get("total_tokens"))
        if tot == 0 and (inp or out or tho):
            tot = inp + out + tho

        input_tokens += inp
        output_tokens += out
        thought_tokens += tho
        total_tokens += tot

        try:
            duration_sum += max(0.0, float(r.get("duration_sec") or 0.0))
        except (TypeError, ValueError):
            pass

        mdl = str(r.get("model") or "unknown")
        mstat = by_model.setdefault(mdl, {"calls": 0, "ok": 0, "failed": 0, "total_tokens": 0})
        mstat["calls"] += 1
        if ok_flag:
            mstat["ok"] += 1
        else:
            mstat["failed"] += 1
        mstat["total_tokens"] += tot

    success_rate = round(success_calls / total_calls, 4) if total_calls > 0 else 0.0
    avg_duration_sec = round(duration_sum / total_calls, 3) if total_calls > 0 else 0.0

    recent: list[dict[str, Any]] = []
    limit = max(0, int(recent_limit))
    if limit > 0 and rows:
        for r in reversed(rows[-limit:]):
            u = r.get("usage") if isinstance(r.get("usage"), dict) else {}
            recent.append(
                {
                    "timestamp": r.get("timestamp"),
                    "task_id": r.get("task_id"),
                    "command": r.get("command") or "generate",
                    "model": r.get("model") or DEFAULT_API_MODEL,
                    "ok": bool(r.get("ok")),
                    "duration_sec": r.get("duration_sec", 0.0),
                    "total_tokens": _int_or_zero(u.get("total_tokens")),
                    "error_code": r.get("error_code"),
                }
            )

    return {
        "ok": True,
        "days": int(days),
        "ledger_path": str(ledger_path),
        "total_calls": total_calls,
        "success_calls": success_calls,
        "failed_calls": failed_calls,
        "success_rate": success_rate,
        "success_rate_pct": round(success_rate * 100.0, 1),
        "input_tokens": input_tokens,
        "output_tokens": output_tokens,
        "thought_tokens": thought_tokens,
        "total_tokens": total_tokens,
        "avg_duration_sec": avg_duration_sec,
        "by_model": by_model,
        "by_error_code": by_error_code,
        "recent": recent,
    }


def _parse_bool_flag(raw: str | None) -> bool | None:
    if raw is None:
        return None
    s = str(raw).strip().lower()
    if s in ("1", "true", "yes", "y", "on"):
        return True
    if s in ("0", "false", "no", "n", "off"):
        return False
    raise ValueError(f"无法解析布尔参数: {raw!r}")


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Gemini 官方接口池 (gemini-api) 路由与执行工具"
    )
    sub = parser.add_subparsers(dest="subcmd", required=True)

    p_status = sub.add_parser("status", help="检测 gemini-api 安装与鉴权状态")
    p_status.add_argument("--timeout", type=float, default=15.0)

    p_run = sub.add_parser("run", help="通过 gemini-api 执行一次接口池任务")
    p_run.add_argument("--prompt", default="", help="提示词正文")
    p_run.add_argument("--prompt-stdin", action="store_true", help="从标准输入读取提示词")
    p_run.add_argument("--model", default=DEFAULT_API_MODEL, help="模型名称")
    p_run.add_argument(
        "--command",
        default="generate",
        choices=("generate", "analyze", "image", "deep_research", "agent"),
        help="调用子命令",
    )
    p_run.add_argument("--system", default=None, help="系统指令")
    p_run.add_argument("--input", dest="input_files", action="append", default=[], help="输入文件或 URI（可重复）")
    p_run.add_argument("--previous-interaction-id", default=None, help="续接上一轮交互编号")
    p_run.add_argument("--output-file", default=None, help="将输出写入指定安全路径")
    p_run.add_argument("--timeout", type=float, default=180.0, help="执行超时秒数")
    p_run.add_argument("--dry-run", action="store_true", help="仅做离线请求构造校验")
    p_run.add_argument("--task-id", default=None, help="关联任务编号")
    p_run.add_argument("--agent", default=None, help="托管智能体标识（deep_research/agent 使用）")

    p_usage = sub.add_parser("usage", help="汇总官方接口池调用与 Token 账本")
    p_usage.add_argument("--days", type=int, default=7, help="统计最近天数（0 表示全部）")
    p_usage.add_argument("--recent", type=int, default=10, help="返回最近记录条数")

    p_route = sub.add_parser("route", help="测试双引擎路由决策")
    p_route.add_argument("--engine", default="auto", choices=("auto", "desktop", "api"))
    p_route.add_argument("--kind", default="", help="任务类型（如 api_batch / multimodal / deep_research / quick_draft）")
    p_route.add_argument("--command", default="", help="接口子命令（如 analyze / image）")
    p_route.add_argument("--folder", default="", help="本地挂载目录（非空则固定走桌面端）")
    p_route.add_argument("--slot-mode", default="", help="槽位模式（git / pack 固定走桌面端）")
    p_route.add_argument("--free-slots", type=int, default=2, help="当前桌面端空闲槽位数")
    p_route.add_argument(
        "--api-authenticated",
        default=None,
        help="显式覆盖接口池鉴权状态（true/false）；省略时自动调用 status 检测",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    _configure_windows_stdio()
    parser = _build_arg_parser()
    args = parser.parse_args(argv)
    try:
        if args.subcmd == "status":
            res = check_api_status(timeout_sec=args.timeout)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1

        if args.subcmd == "run":
            prompt_text = args.prompt
            if args.prompt_stdin or (not prompt_text and not sys.stdin.isatty()):
                prompt_text = sys.stdin.read()
            res = run_api_task(
                prompt_text,
                model=args.model,
                command=args.command,
                system=args.system,
                input_files=args.input_files,
                previous_interaction_id=args.previous_interaction_id,
                output_file=args.output_file,
                timeout_sec=args.timeout,
                dry_run=args.dry_run,
                task_id=args.task_id,
                agent=args.agent,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            if res.get("ok"):
                return 0
            return 3 if res.get("auth_required") else 1

        if args.subcmd == "usage":
            res = summarize_usage(days=args.days, recent_limit=args.recent)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0

        if args.subcmd == "route":
            auth_override = _parse_bool_flag(args.api_authenticated)
            if auth_override is None:
                api_authenticated = bool(check_api_status().get("authenticated"))
            else:
                api_authenticated = auth_override
            task_spec = {
                "engine": args.engine,
                "kind": args.kind,
                "command": args.command,
                "folder": args.folder,
                "slot_mode": args.slot_mode,
            }
            engine, reason = choose_engine(
                task_spec,
                api_authenticated=api_authenticated,
                free_desktop_slots=args.free_slots,
            )
            print(
                json.dumps(
                    {
                        "ok": True,
                        "engine": engine,
                        "reason": reason,
                        "api_authenticated": api_authenticated,
                        "free_desktop_slots": int(args.free_slots),
                    },
                    ensure_ascii=False,
                    indent=2,
                )
            )
            return 0
    except ValueError as exc:
        print(
            json.dumps(
                {"ok": False, "error_code": "validation_error", "error": _sanitize_text(str(exc))},
                ensure_ascii=False,
                indent=2,
            )
        )
        return 2
    except Exception as exc:
        print(
            json.dumps(
                {"ok": False, "error_code": "unexpected_error", "error": _sanitize_text(str(exc))},
                ensure_ascii=False,
                indent=2,
            )
        )
        return 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
