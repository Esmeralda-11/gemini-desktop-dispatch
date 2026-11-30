#!/usr/bin/env python3
"""
Zero-token headless parallel dispatcher v1.1 for macOS Gemini.app (`com.google.GeminiMacOS`).

v1.1 Upgrades:
1. O(1) Top-K Sidebar Slicing: Drills only the top N `treeitem` rows instead of scanning the entire
   sidebar history, cutting UI overhead by ~70% and staying constant-time even with 500+ chats.
2. Zero-Token Local File Attachment & Direct Disk Output (`context_files` + `output_file`): Reads
   local reference files in Python (with sensitive-file redline checks) and writes long Markdown
   outputs directly to disk so Antigravity spends 0 tokens copying large documents back and forth.
3. Ephemeral Single-Task Mode (`tempChat_button`): Single-task dispatches default to Temporary Chat
   ("阅后即焚") so automated checks never clutter the user's Gemini.app sidebar (`keep_history` overrides).
4. In-Place Multi-Turn Follow-Up (`conv_id`): Supports continuing an existing `sidebar.conversation.c_*`
   thread and accurately harvesting the latest turn's assistant response (`rows[last_user_idx + 1]`).
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import uuid
from datetime import datetime
from pathlib import Path
from typing import Any

IS_MACOS = sys.platform == "darwin"
IS_WINDOWS = sys.platform == "win32"

if IS_WINDOWS:
    import msvcrt
else:
    import fcntl


def resolve_agent_desktop_bin() -> str:
    env_bin = os.environ.get("AGENT_DESKTOP_BIN", "").strip()
    if env_bin and Path(env_bin).expanduser().is_file():
        return str(Path(env_bin).expanduser().resolve())
    for bin_name in ("agent-desktop", "agent-desktop.cmd", "agent-desktop.exe"):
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
MAX_PARALLEL_TASKS = 4
MAX_CONTEXT_CHARS_PER_TASK = 120_000

SENSITIVE_PATH_PATTERNS = re.compile(
    r"(^|/)\.ssh(/|$)|(^|/)\.gnupg(/|$)|(^|/)\.aws(/|$)|(^|/)\.env($|\.)|"
    r"auth\.json$|credentials|secret|token|id_rsa|id_ed25519|keychain",
    re.IGNORECASE,
)


def now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def atomic_write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def load_job(job_id: str) -> dict[str, Any]:
    job_path = JOBS_DIR / f"{job_id}.json"
    if not job_path.exists():
        raise ValueError(f"未找到任务批次记录: {job_id}")
    return json.loads(job_path.read_text(encoding="utf-8"))


def save_job(job: dict[str, Any]) -> None:
    job["updated_at"] = now_iso()
    atomic_write_json(JOBS_DIR / f"{job['job_id']}.json", job)


@contextlib.contextmanager
def ui_lock(timeout_sec: float = 60.0):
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
    )
    raw = (proc.stdout or "").strip()
    if not raw:
        raise RuntimeError(f"agent-desktop 无输出 (exit={proc.returncode}): {proc.stderr.strip()}")
    return json.loads(raw)


def _is_gemini_window(w: dict[str, Any]) -> bool:
    app = str(w.get("app_name") or "").strip().lower()
    title = str(w.get("title") or "").strip().lower()
    if IS_WINDOWS:
        return app in ("gemini.exe", "gemini") or title == "gemini"
    return app == "gemini"


def find_main_gemini_window(allow_minimized: bool = False) -> dict[str, Any] | None:
    res = run_ad("list-windows")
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
    res = run_ad("list-windows")
    for w in res.get("data", []):
        if w.get("is_focused"):
            return f"{w.get('app_name')} ({w.get('id')})"
    return "unknown"


def get_window_skeleton(win_id: str) -> dict[str, Any]:
    if IS_WINDOWS:
        res = run_ad(
            "snapshot", "--window-id", win_id, "--max-depth", "36", "--timeout-ms", "22000",
            timeout_sec=30.0,
        )
    else:
        res = run_ad("snapshot", "--window-id", win_id, "--skeleton", "--timeout-ms", "8000")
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
                toggle_btn = (
                    find_ref_by_name(skel, "打开边栏", role="menubutton")
                    or find_ref_by_name(skel, "Open sidebar", role="menubutton")
                    or find_ref_by_name(skel, "打开/关闭边栏", role="button")
                    or find_ref_by_name(skel, "Toggle sidebar", role="button")
                )
                if toggle_btn:
                    run_ad("click", toggle_btn)
                    time.sleep(0.45)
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
            if n.get("name") == "侧边导航栏" and n.get("role") == "group":
                return
            if n.get("role") in ("statictext", "heading") and n.get("name"):
                texts.append(str(n["name"]))
            for c in n.get("children", []):
                walk_win(c)

        walk_win(skel)
        return any(
            t == "临时对话" or "Temporary chat" in t or "不会出现在近期对话" in t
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
            if "选择模型" in nm or "select model" in nm.lower():
                return nm.replace("，选择模型", "").replace(", select model", "").strip() or nm
        for c in n.get("children", []):
            found = find_model_btn(c)
            if found:
                return found
        return None

    return find_model_btn(skel) or "unknown"


def _list_windows_sidebar_convs(
    skel: dict[str, Any],
    limit: int = 5,
    target_conv_id: str | None = None,
) -> list[dict[str, Any]]:
    recent_grp = _find_node_by_name(skel, "近期对话", role="group") or _find_node_by_name(
        skel, "Recent", role="group"
    )
    if not recent_grp:
        return []
    items: list[dict[str, Any]] = []
    max_scan = 22 if target_conv_id else max(limit + 3, 6)
    for row in (recent_grp.get("children") or [])[:max_scan]:
        link = None
        for ch in row.get("children", []):
            if ch.get("role") == "link" and ch.get("name") and ch.get("ref_id"):
                link = ch
                break
        if not link:
            continue
        title = str(link["name"]).strip()
        cid = f"win:{title}"
        states = link.get("states") or []
        entry = {
            "conv_id": cid,
            "title": title,
            "ref_id": link.get("ref_id"),
            "selected": "selected" in states or "current" in states,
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

    d1_res = run_ad("snapshot", "--root", outline_ref, "--max-depth", "1", "--timeout-ms", "6000")
    if not d1_res.get("ok"):
        return []

    treeitems = (d1_res["data"]["tree"].get("children") or [])
    items: list[dict[str, Any]] = []
    # Top ~6 rows are static nav buttons (库/图片/已排定/学生/更多/笔记本); start at index 6, cap scan at 28 rows max
    max_row_idx = min(len(treeitems), 6 + max(limit + 6, 22 if target_conv_id else limit + 5))

    for ti in treeitems[6:max_row_idx]:
        ti_ref = ti.get("ref_id")
        if not ti_ref:
            continue
        sub_res = run_ad("snapshot", "--root", str(ti_ref), "--max-depth", "3", "--timeout-ms", "3000")
        if not sub_res.get("ok"):
            continue
        found_in_row = False
        for c1 in sub_res["data"]["tree"].get("children", []):
            for c2 in c1.get("children", []):
                nid = (c2.get("native_id") or {}).get("value", "")
                if nid.startswith("sidebar.conversation.") and c2.get("role") == "button":
                    states = c2.get("states") or []
                    name = str(c2.get("name") or "")
                    entry = {
                        "conv_id": nid,
                        "title": name,
                        "ref_id": c2.get("ref_id"),
                        "selected": "selected" in states,
                        "ready_badge": name.endswith("，准备就绪") or name.endswith(", ready"),
                    }
                    items.append(entry)
                    found_in_row = True
                    if target_conv_id and nid == target_conv_id:
                        return items
        if not target_conv_id and len(items) >= limit:
            break
        _ = found_in_row

    return items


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

        resolved = Path(raw_path).expanduser().resolve()
        path_str = str(resolved)
        if SENSITIVE_PATH_PATTERNS.search(path_str):
            raise ValueError(f"安全红线拦截：禁止将疑似凭据或密钥文件拼入外派提示词 ({resolved.name})")
        if not resolved.exists() or not resolved.is_file():
            raise ValueError(f"参考文件不存在或不是普通文件: {path_str}")

        text = resolved.read_text(encoding="utf-8", errors="replace")
        if start_line is not None or end_line is not None:
            lines = text.splitlines()
            s_idx = max(0, int(start_line or 1) - 1)
            e_idx = int(end_line) if end_line is not None else len(lines)
            text = "\n".join(lines[s_idx:e_idx])

        remaining = MAX_CONTEXT_CHARS_PER_TASK - total_chars
        if remaining <= 0:
            break
        if len(text) > remaining:
            text = text[:remaining] + "\n...[后文因单次长度上限截断]..."
        total_chars += len(text)
        attached_paths.append(path_str)
        sections.append(f"### 参考文件：{resolved.name}\n````text\n{text}\n````")

    merged = (
        f"{base_prompt.rstrip()}\n\n"
        "---\n"
        "以下为本地参考文件原文，请严格基于这些材料完成上述任务：\n\n"
        + "\n\n".join(sections)
    )
    return merged, attached_paths


def _find_textfield_ref(win_id: str, skel: dict[str, Any]) -> str:
    for label in ("问问 Gemini", "Ask Gemini", "向 Gemini 输入提示"):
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


def fill_and_click_send(win_id: str, skel: dict[str, Any], full_prompt: str) -> None:
    tf_ref = _find_textfield_ref(win_id, skel)

    if IS_WINDOWS:
        with contextlib.suppress(Exception):
            run_ad("focus", tf_ref)
            time.sleep(0.15)
    set_res = run_ad("set-value", tf_ref, full_prompt)
    if not set_res.get("ok"):
        raise RuntimeError(f"无感写入提示词失败: {set_res.get('error')}")

    if IS_WINDOWS:
        time.sleep(0.25)
        press_res = run_ad("press", "Enter", "--window-id", win_id)
        if not press_res.get("ok"):
            raise RuntimeError(f"Windows 端回车提交失败: {press_res.get('error')}")
        return

    skel_after = get_window_skeleton(win_id)
    send_hit = find_ref_by_native_id(skel_after, "send_button")
    send_ref = send_hit[0] if send_hit else (
        find_ref_by_name(skel_after, "提交", role="button")
        or find_ref_by_name(skel_after, "Send", role="button")
    )
    if not send_ref:
        raise RuntimeError("未找到桌面端 Gemini『提交』按钮")
    run_ad("click", send_ref)


def _extract_windows_turns(tree: dict[str, Any]) -> list[dict[str, Any]]:
    """Extracts conversation turns from Windows Electron UIA tree.
    Each turn starts at a `statictext` node named `你说 ...` / `You said ...`,
    and ends at the `复制回答` / `Copy response` action bar (if completed).
    """
    turns: list[dict[str, Any]] = []
    cur: dict[str, Any] | None = None
    in_assistant = False
    in_action_bar = False
    seen_texts: set[str] = set()

    def walk(n: dict[str, Any]) -> None:
        nonlocal cur, in_assistant, in_action_bar, seen_texts
        role = n.get("role", "")
        name = str(n.get("name") or "")

        if role == "group" and name == "侧边导航栏":
            return

        if role == "statictext" and (name.startswith("你说 ") or name.startswith("You said ")):
            if cur is not None:
                turns.append(cur)
            prompt_text = name.split(" ", 1)[1] if " " in name else name
            cur = {"prompt": prompt_text.strip(), "completed": False, "parts": []}
            in_assistant = False
            in_action_bar = False
            seen_texts = set()
            return

        if cur is None:
            for c in n.get("children", []):
                walk(c)
            return

        if role == "group" and name in ("复制提示", "Copy prompt"):
            in_assistant = True
            in_action_bar = False
            return

        if role == "group" and name in ("复制回答", "Copy response"):
            cur["completed"] = True
            in_action_bar = True
            return

        if role == "button" and name in ("复制", "Copy", "Copy response"):
            cur["completed"] = True
            in_action_bar = True
            return

        if role == "button" and name in ("好", "不好", "重新生成", "更多", "Good response", "Bad response", "Regenerate"):
            in_action_bar = True
            return

        if in_assistant and not in_action_bar:
            if role in ("statictext", "heading") and name.strip():
                txt = name.strip()
                if txt not in ("Gemini 说", "Gemini said") and txt not in seen_texts and txt != cur["prompt"]:
                    seen_texts.add(txt)
                    cur["parts"].append(txt)
            for c in n.get("children", []):
                walk(c)
            return

        for c in n.get("children", []):
            walk(c)

    walk(tree)
    if cur is not None:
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
) -> tuple[str, str, int]:
    """Submits a task under ui_lock in one of 3 modes:
    1. In-place multi-turn follow-up (`followup_conv_id` provided)
    2. Ephemeral Temporary Chat (`ephemeral=True`, zero sidebar history left behind)
    3. Standard parallel-trackable conversation (`ephemeral=False`, returns new `sidebar.conversation.c_*` or `win:<title>`)
    Returns `(conv_id, active_model, min_expected_headings)`.
    """
    with ui_lock():
        if followup_conv_id:
            win_id, skel = ensure_window(need_sidebar=True)
            active_model = detect_current_model(skel)
            convs = list_top_sidebar_convs(win_id, limit=18, skel=skel, target_conv_id=followup_conv_id)
            if not select_sidebar_conversation(win_id, followup_conv_id, cached_list=convs):
                raise ValueError(f"未在侧边栏近期会话中找到指定续聊编号: {followup_conv_id}")
            skel_sel = get_window_skeleton(win_id)
            prior_headings = count_open_headings(win_id, skel=skel_sel)
            fill_and_click_send(win_id, skel_sel, full_prompt)
            return followup_conv_id, active_model, prior_headings + 1

        if ephemeral:
            win_id, skel = ensure_window(need_sidebar=False)
            active_model = detect_current_model(skel)
            new_chat_ref = find_new_chat_ref(skel)
            if new_chat_ref:
                run_ad("click", new_chat_ref)
                time.sleep(0.3)
                skel = get_window_skeleton(win_id)

            if not is_temp_chat_active(skel):
                tc_hit = find_temp_chat_ref(skel)
                if tc_hit:
                    run_ad("click", tc_hit[0])
                    time.sleep(0.35)
                    skel = get_window_skeleton(win_id)
                else:
                    # Fallback to standard trackable chat if Temporary Chat button is unavailable
                    ephemeral = False

            if ephemeral:
                fill_and_click_send(win_id, skel, full_prompt)
                return "ephemeral", active_model, 1

        # Standard trackable mode (for 2..4 concurrent tasks or keep_history=True)
        win_id, skel = ensure_window(need_sidebar=True)
        active_model = detect_current_model(skel)
        before_ids = {c["conv_id"] for c in list_top_sidebar_convs(win_id, limit=2, skel=skel)}

        skel_fresh = get_window_skeleton(win_id)
        new_chat_ref = find_new_chat_ref(skel_fresh)
        if not new_chat_ref:
            raise RuntimeError("未找到桌面端 Gemini『发起新对话』按钮")
        run_ad("click", new_chat_ref)
        time.sleep(0.3)

        skel_ready = get_window_skeleton(win_id)
        if is_temp_chat_active(skel_ready):
            tc_hit = find_temp_chat_ref(skel_ready)
            if tc_hit:
                run_ad("click", tc_hit[0])
                time.sleep(0.3)
                skel_ready = get_window_skeleton(win_id)

        fill_and_click_send(win_id, skel_ready, full_prompt)

        deadline = time.monotonic() + 12.0
        while time.monotonic() < deadline:
            time.sleep(0.6)
            recent = list_top_sidebar_convs(win_id, limit=3)
            for item in recent:
                if item["conv_id"] not in before_ids:
                    return item["conv_id"], active_model, 1
        raise RuntimeError("提示词已提交，但 12 秒内未在侧边栏顶部捕获到新会话编号")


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
    ref_id = target.get("ref_id")
    if not ref_id:
        return False
    run_ad("click", str(ref_id))
    time.sleep(0.35)
    return True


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
    if expected_prompt_prefix:
        first_line = expected_prompt_prefix.strip().splitlines()[0][:18]
        if first_line and first_line not in last["prompt"]:
            return {"completed": False, "mismatch": True}
    if not last["completed"]:
        return {"completed": False}
    md = "\n\n".join(last["parts"]).strip()
    return {"completed": bool(md), "markdown": md}


def inspect_open_conversation(
    win_id: str,
    expected_prompt_prefix: str = "",
    min_headings: int = 1,
) -> dict[str, Any]:
    """Checks whether the latest turn in the open conversation has completed (`copy-button` present
    inside `rows[last_user_idx + 1]`), and extracts lossless raw Markdown without touching clipboard.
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
    sub_res = run_ad("snapshot", "--root", msg_sa_ref, "--max-depth", "25", "--timeout-ms", "10000")
    if not sub_res.get("ok"):
        return {"completed": False}

    tree = sub_res["data"]["tree"]
    inner_groups = [c for c in tree.get("children", []) if c.get("role") == "group"]
    rows = inner_groups[0].get("children", []) if inner_groups else []
    if len(rows) < 2:
        return {"completed": False}

    def find_heading_in_node(node: dict[str, Any]) -> str | None:
        if node.get("role") == "heading" and node.get("name"):
            return str(node["name"])
        for ch in node.get("children", []):
            found = find_heading_in_node(ch)
            if found:
                return found
        return None

    user_rows: list[tuple[int, str]] = []
    for r_idx, row in enumerate(rows):
        h = find_heading_in_node(row)
        if h:
            user_rows.append((r_idx, h))

    if len(user_rows) < min_headings:
        return {"completed": False}

    last_user_idx, last_heading = user_rows[-1]
    if expected_prompt_prefix:
        first_line = expected_prompt_prefix.strip().splitlines()[0][:18]
        if first_line and first_line not in last_heading:
            return {"completed": False, "mismatch": True}

    if last_user_idx + 1 >= len(rows):
        return {"completed": False}

    asst_row = rows[last_user_idx + 1]

    def has_copy_btn(node: dict[str, Any]) -> bool:
        nid = (node.get("native_id") or {}).get("value", "")
        if node.get("role") == "button" and (nid == "copy-button" or node.get("name") == "Copy response"):
            return True
        return any(has_copy_btn(ch) for ch in node.get("children", []))

    if not has_copy_btn(asst_row):
        return {"completed": False}

    def is_action_bar_group(node: dict[str, Any]) -> bool:
        for ch in node.get("children", []):
            nid = (ch.get("native_id") or {}).get("value", "")
            nm = ch.get("name") or ""
            if nid in ("copy-button", "thumb-up-unselected", "thumb-down-unselected") or nm in (
                "Copy response",
                "Good response",
                "Regenerate",
            ):
                return True
        return False

    assistant_markdown_parts: list[str] = []
    cells = [c for c in asst_row.get("children", []) if c.get("role") == "cell"]
    if cells:
        cell = cells[0]
        content_groups = [c for c in cell.get("children", []) if c.get("role") == "group"]
        if content_groups:
            for item in content_groups[0].get("children", []):
                if item.get("role") == "group" and is_action_bar_group(item):
                    continue
                raw_md = item.get("description") or item.get("name") or item.get("value") or ""
                cleaned = str(raw_md).strip()
                if cleaned:
                    assistant_markdown_parts.append(cleaned)
        if not assistant_markdown_parts and cell.get("name"):
            assistant_markdown_parts.append(str(cell["name"]).strip())

    markdown = "\n\n".join(assistant_markdown_parts).strip()
    return {"completed": bool(markdown), "markdown": markdown}


def write_output_file_if_needed(task: dict[str, Any], markdown: str) -> None:
    out_path_raw = task.get("output_file")
    if not out_path_raw:
        return
    resolved = Path(str(out_path_raw)).expanduser().resolve()
    if SENSITIVE_PATH_PATTERNS.search(str(resolved)):
        raise ValueError(f"安全红线拦截：禁止覆盖疑似敏感路径 ({resolved})")
    resolved.parent.mkdir(parents=True, exist_ok=True)
    resolved.write_text(markdown + "\n", encoding="utf-8")
    task["saved_to"] = str(resolved)


def reset_ephemeral_screen(win_id: str) -> None:
    with contextlib.suppress(Exception):
        skel = get_window_skeleton(win_id)
        new_btn = find_new_chat_ref(skel)
        if new_btn:
            run_ad("click", new_btn)


def wait_for_job(job: dict[str, Any], timeout_sec: float) -> dict[str, Any]:
    deadline = time.monotonic() + max(5.0, timeout_sec)
    is_single_ephemeral = (
        len(job["tasks"]) == 1 and job["tasks"][0].get("conv_id") == "ephemeral"
    )

    while time.monotonic() < deadline:
        pending = [t for t in job["tasks"] if t["status"] == "running"]
        if not pending:
            job["status"] = "completed"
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
                if snap.get("completed"):
                    md = snap["markdown"]
                    t["status"] = "completed"
                    t["markdown"] = md
                    t["completed_at"] = now_iso()
                    t["duration_sec"] = round(time.time() - t["started_epoch"], 2)
                    write_output_file_if_needed(t, md)
                    reset_ephemeral_screen(win_id)
                    progressed = True
                    save_job(job)
            else:
                win_id, skel = ensure_window(need_sidebar=True)
                scan_limit = max(6, len(job["tasks"]) + 3)
                sidebar_list = list_top_sidebar_convs(win_id, limit=scan_limit, skel=skel)
                sidebar = {c["conv_id"]: c for c in sidebar_list}

                ordered_pending = sorted(
                    pending,
                    key=lambda t: (
                        0 if sidebar.get(t["conv_id"], {}).get("selected") else 1,
                        0 if sidebar.get(t["conv_id"], {}).get("ready_badge") else 1,
                        t["index"],
                    ),
                )

                for task in ordered_pending:
                    cid = task["conv_id"]
                    info = sidebar.get(cid)
                    if not info:
                        extra = list_top_sidebar_convs(win_id, limit=18, target_conv_id=cid)
                        for e in extra:
                            sidebar[e["conv_id"]] = e
                        info = sidebar.get(cid)

                    should_inspect = bool(
                        info and (info["selected"] or info["ready_badge"] or task == ordered_pending[0])
                    )
                    if not should_inspect:
                        continue

                    saved_title = (
                        info["title"].replace("，准备就绪", "").strip("“”") if info else None
                    )
                    if not select_sidebar_conversation(win_id, cid, cached_list=list(sidebar.values())):
                        continue
                    snap = inspect_open_conversation(
                        win_id,
                        expected_prompt_prefix=task["prompt"],
                        min_headings=task.get("min_headings", 1),
                    )
                    if snap.get("completed"):
                        md = snap["markdown"]
                        task["status"] = "completed"
                        task["markdown"] = md
                        task["completed_at"] = now_iso()
                        task["duration_sec"] = round(time.time() - task["started_epoch"], 2)
                        if saved_title:
                            task["gemini_title"] = saved_title
                        write_output_file_if_needed(task, md)
                        progressed = True
                        save_job(job)
                        break
                    break

        if all(t["status"] == "completed" for t in job["tasks"]):
            job["status"] = "completed"
            save_job(job)
            return job

        if not progressed:
            time.sleep(1.8)

    job["status"] = "running" if any(t["status"] == "running" for t in job["tasks"]) else "completed"
    save_job(job)
    return job


def normalize_tasks_input(raw_tasks: list[Any], global_keep_history: bool = False) -> list[dict[str, Any]]:
    if not isinstance(raw_tasks, list) or len(raw_tasks) == 0:
        raise ValueError("至少需要提供 1 个任务")
    if len(raw_tasks) > MAX_PARALLEL_TASKS:
        raise ValueError(f"单批并发上限为 {MAX_PARALLEL_TASKS} 个任务（避免触发谷歌单账号并发限制）")

    is_single = len(raw_tasks) == 1
    normalized: list[dict[str, Any]] = []

    for idx, item in enumerate(raw_tasks, start=1):
        if isinstance(item, str):
            prompt = item.strip()
            title = f"任务 {idx}"
            context_files: list[Any] = []
            output_file = None
            return_full_text = None
            conv_id = None
            keep_history = global_keep_history
        elif isinstance(item, dict):
            prompt = str(item.get("prompt") or "").strip()
            title = str(item.get("title") or f"任务 {idx}").strip()
            context_files = list(item.get("context_files") or [])
            output_file = str(item["output_file"]).strip() if item.get("output_file") else None
            return_full_text = item.get("return_full_text")
            conv_id = str(item["conv_id"]).strip() if item.get("conv_id") else None
            keep_history = bool(item.get("keep_history", global_keep_history))
        else:
            raise ValueError(f"第 {idx} 个任务格式无效")

        if not prompt:
            raise ValueError(f"第 {idx} 个任务的 prompt 不能为空")
        if conv_id and not is_single:
            raise ValueError("指定 conv_id 做原地二轮追问时，单批请只提交该 1 个任务")

        ephemeral = bool(is_single and not keep_history and not conv_id)
        full_prompt, attached = build_prompt_with_context_files(prompt, context_files)
        normalized.append(
            {
                "title": title,
                "base_prompt": prompt,
                "full_prompt": full_prompt,
                "attached_files": attached,
                "output_file": output_file,
                "return_full_text": (
                    bool(return_full_text) if return_full_text is not None else (output_file is None)
                ),
                "followup_conv_id": conv_id,
                "ephemeral": ephemeral,
            }
        )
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
            "conv_id": t["conv_id"],
            "ephemeral": bool(t.get("ephemeral")),
            "gemini_title": t.get("gemini_title"),
            "status": t["status"],
            "duration_sec": t.get("duration_sec"),
        }
        if t.get("attached_files"):
            entry["attached_files"] = t["attached_files"]
        if t.get("saved_to"):
            entry["saved_to"] = t["saved_to"]
        if md is not None:
            entry["char_count"] = len(md)
            entry["line_count"] = len(md.splitlines())
            if return_full or not t.get("saved_to"):
                entry["markdown"] = md
            else:
                entry["preview"] = build_compact_preview(md)
        out_tasks.append(entry)

    return {
        "ok": True,
        "version": "1.1.0",
        "job_id": job["job_id"],
        "status": job["status"],
        "model": job.get("model"),
        "focus_preserved": job.get("focus_preserved", True),
        "completed_count": sum(1 for t in job["tasks"] if t["status"] == "completed"),
        "total_count": len(job["tasks"]),
        "tasks": out_tasks,
    }


def cmd_doctor(_args: argparse.Namespace) -> int:
    status_res = run_ad("status")
    perms = (status_res.get("data") or {}).get("permissions") or {}
    fg_before = focused_app_summary()
    with ui_lock():
        win_id, skel = ensure_window(need_sidebar=True)
        model = detect_current_model(skel)
        t0 = time.monotonic()
        top2 = list_top_sidebar_convs(win_id, limit=2, skel=skel)
        slice_sec = round(time.monotonic() - t0, 2)
    fg_after = focused_app_summary()
    out = {
        "ok": True,
        "version": "1.1.0",
        "gemini_window_id": win_id,
        "active_model": model,
        "sidebar_top2_slice_sec": slice_sec,
        "sidebar_sample_count": len(top2),
        "accessibility_permission": (perms.get("accessibility") or {}).get("state"),
        "focused_app_before": fg_before,
        "focused_app_after": fg_after,
        "focus_preserved": fg_before == fg_after,
        "max_parallel_tasks": MAX_PARALLEL_TASKS,
        "state_root": str(STATE_ROOT),
    }
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    if args.tasks_file:
        raw_tasks = json.loads(Path(args.tasks_file).expanduser().read_text(encoding="utf-8"))
    elif args.tasks_json:
        raw_tasks = json.loads(args.tasks_json)
    elif args.prompt:
        raw_tasks = [{"title": "单笔委派任务", "prompt": p} for p in args.prompt]
    else:
        raise ValueError("必须提供 --tasks-json、--tasks-file 或 --prompt")

    specs = normalize_tasks_input(raw_tasks, global_keep_history=bool(args.keep_history))
    job_id = datetime.now().strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
    fg_before = focused_app_summary()

    job: dict[str, Any] = {
        "job_id": job_id,
        "created_at": now_iso(),
        "updated_at": now_iso(),
        "status": "running",
        "model": "unknown",
        "focused_app_before": fg_before,
        "tasks": [],
    }

    for idx, spec in enumerate(specs, start=1):
        t0 = time.time()
        conv_id, active_model, min_headings = submit_task_to_gemini(
            spec["full_prompt"],
            ephemeral=spec["ephemeral"],
            followup_conv_id=spec["followup_conv_id"],
        )
        job["model"] = active_model
        job["tasks"].append(
            {
                "index": idx,
                "title": spec["title"],
                "prompt": spec["base_prompt"],
                "attached_files": spec["attached_files"],
                "output_file": spec["output_file"],
                "return_full_text": spec["return_full_text"],
                "ephemeral": spec["ephemeral"],
                "min_headings": min_headings,
                "conv_id": conv_id,
                "status": "running",
                "started_at": now_iso(),
                "started_epoch": t0,
                "markdown": None,
                "duration_sec": None,
            }
        )
        save_job(job)
        if idx < len(specs):
            time.sleep(0.6)

    if args.no_wait:
        job["focused_app_after"] = focused_app_summary()
        job["focus_preserved"] = job["focused_app_before"] == job["focused_app_after"]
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
    job = wait_for_job(job, timeout_sec=float(args.timeout))
    job["focused_app_after"] = focused_app_summary()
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
        d = json.loads(f.read_text(encoding="utf-8"))
        summary.append(
            {
                "job_id": d.get("job_id"),
                "status": d.get("status"),
                "model": d.get("model"),
                "created_at": d.get("created_at"),
                "task_count": len(d.get("tasks", [])),
                "completed_count": sum(1 for t in d.get("tasks", []) if t.get("status") == "completed"),
            }
        )
    print(json.dumps({"ok": True, "version": "1.1.0", "recent_jobs": summary}, ensure_ascii=False, indent=2))
    return 0


SAFE_UI_LABELS = {
    "Gemini", "问问 Gemini", "Ask Gemini", "提交", "Send", "Submit",
    "发起新对话", "New chat", "临时对话", "Temporary chat", "搜索", "Search",
    "打开/关闭边栏", "Toggle sidebar", "附加", "Attach", "共享屏幕", "Share screen",
    "Good response", "Bad response", "Regenerate", "Copy response", "More actions",
    "边栏", "全部", "库", "图片", "已排定", "笔记本", "新建笔记本",
}


def sanitize_probe_node(node: Any, depth: int = 0) -> Any:
    """Recursively strips personal chat titles/messages while keeping roles, actions, states,
    native_ids (with conversation hex anonymized), and short standard UI control names.
    """
    if depth > 22:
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
        s = str(raw_val)
        if s in SAFE_UI_LABELS or any(tok in s for tok in ("选择模型", "select model", "准备就绪", ", ready")):
            out[text_key] = s if len(s) <= 28 else f"{s[:20]}...<len:{len(s)}>"
        elif len(s) <= 8 and "\n" not in s:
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


def require_macos_dispatch_adapter() -> None:
    if not IS_MACOS:
        raise RuntimeError(
            "当前正式派单适配器仅完成 macOS 验证；Windows 版客户端基于 Electron 构建，暂未开启正式派单。"
            "请先在已打开 Gemini 桌面窗口（切勿最小化或被全屏窗口完全遮盖）的状态下运行: "
            "python scripts/dispatcher.py probe-ui ，将生成的脱敏结构文件 gemini-ui-probe.json 发回即可完成适配。"
        )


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
            "所有超过8字符的聊天标题与正文均已在本地脱敏为 <redacted_len:N>，仅保留控件角色与结构特征。"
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
    parser = argparse.ArgumentParser(description="Headless parallel dispatcher v1.1 for Gemini Desktop")
    sub = parser.add_subparsers(dest="subcommand", required=True)

    sub.add_parser("doctor", help="Check Gemini.app headless readiness, model, and O(1) slice speed")

    p_probe = sub.add_parser("probe-ui", help="Export privacy-redacted UI tree snapshot (for Windows/macOS adaptation)")
    p_probe.add_argument(
        "--output",
        default="gemini-ui-probe.json",
        help="Output JSON file path (default: ./gemini-ui-probe.json)",
    )

    p_run = sub.add_parser("run", help="Submit 1..4 prompts to Gemini.app and collect Markdown")
    p_run.add_argument("--tasks-json", help="JSON array of task objects or prompt strings")
    p_run.add_argument("--tasks-file", help="Path to JSON file containing tasks array")
    p_run.add_argument("--prompt", action="append", help="Single prompt string (repeatable up to 4)")
    p_run.add_argument("--keep-history", action="store_true", help="Keep single-task chat in sidebar instead of ephemeral temp chat")
    p_run.add_argument("--timeout", type=float, default=180.0, help="Max seconds to wait in this call")
    p_run.add_argument("--no-wait", action="store_true", help="Return job_id immediately after submission")

    p_wait = sub.add_parser("wait", help="Continue waiting for an existing job_id")
    p_wait.add_argument("--job-id", required=True, help="Job ID returned by run")
    p_wait.add_argument("--timeout", type=float, default=180.0, help="Max seconds to wait")

    p_status = sub.add_parser("status", help="Inspect recent jobs or a specific job_id")
    p_status.add_argument("--job-id", help="Optional specific job_id")
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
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
        return 1
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1


if __name__ == "__main__":
    sys.exit(main())
