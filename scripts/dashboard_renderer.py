#!/usr/bin/env python3
"""
Static HTML + atomic `state.json` dashboard renderer & optional local preview mounter
for gemini-desktop-dispatch.

Zero third-party Python dependencies. Renders into `STATE_ROOT/dashboard`
(`~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/dashboard`, outside
Desktop/Documents/Downloads so optional local preview tools like `agy-html-preview`
can serve directly from primary with `Cache-Control: no-cache`).
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import html as html_lib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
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
    import api_pool as _api_pool
except Exception:
    _api_pool = None


IS_WINDOWS = sys.platform == "win32"

DASHBOARD_STATE_SCHEMA = "gdd-dashboard-state/v1"
DEFAULT_DASHBOARD_ALIAS = "gemini-factory"
DEFAULT_DASHBOARD_TITLE = "Gemini 工坊"
DEFAULT_PREVIEW_PORT = 18890
DEFAULT_PREVIEW_BIN = Path.home() / ".local" / "bin" / "agy-html-preview"
DEFAULT_SLOT_COUNT = 4

_SLOT_NUM_RE = re.compile(r"(\d+)$")


def _subprocess_creationflags() -> int:
    return int(getattr(subprocess, "CREATE_NO_WINDOW", 0)) if IS_WINDOWS else 0


def _configure_windows_stdio() -> None:
    if IS_WINDOWS:
        for stream in (sys.stdin, sys.stdout, sys.stderr):
            with contextlib.suppress(Exception):
                stream.reconfigure(encoding="utf-8", errors="replace")  # type: ignore[attr-defined]


def get_default_preview_port() -> int:
    raw = os.environ.get("AGY_HTML_PREVIEW_PORT", "").strip()
    if raw:
        try:
            port_val = int(raw)
            if 1 <= port_val <= 65535:
                return port_val
        except ValueError:
            pass
    return DEFAULT_PREVIEW_PORT


def get_state_root(state_root: Path | str | None = None) -> Path:
    if state_root is not None and str(state_root).strip():
        return Path(str(state_root)).expanduser()
    env_home = os.environ.get("GEMINI_DESKTOP_DISPATCH_HOME", "").strip()
    if env_home:
        return Path(env_home).expanduser()
    if _dispatcher is not None and hasattr(_dispatcher, "STATE_ROOT"):
        return Path(_dispatcher.STATE_ROOT)
    return Path.home() / ".gemini" / "antigravity" / "plugin_data" / "gemini-desktop-dispatch"


def get_dashboard_dir(
    dashboard_dir: Path | str | None = None,
    *,
    state_root: Path | str | None = None,
) -> Path:
    if dashboard_dir is not None and str(dashboard_dir).strip():
        return Path(str(dashboard_dir)).expanduser().resolve()
    return (get_state_root(state_root) / "dashboard").resolve()


def get_slots_root(slots_root: Path | str | None = None) -> Path:
    if slots_root is not None and str(slots_root).strip():
        return Path(str(slots_root)).expanduser().resolve()
    env_slots = os.environ.get("GEMINI_SLOTS_ROOT", "").strip()
    if env_slots:
        return Path(env_slots).expanduser().resolve()
    return (Path.home() / "gemini-slots").resolve()


def now_iso() -> str:
    if _dispatcher is not None and hasattr(_dispatcher, "now_iso"):
        return str(_dispatcher.now_iso())
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def _atomic_write_json(path: Path, payload: Any) -> None:
    content = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    _atomic_write_text(path, content)


def _read_json_safe(path: Path) -> Any:
    if not path.exists() or not path.is_file():
        return None
    try:
        raw = path.read_text(encoding="utf-8").strip()
        if not raw:
            return None
        return json.loads(raw)
    except Exception:
        return None


def _parse_iso_epoch(raw: Any) -> float | None:
    if isinstance(raw, (int, float)) and raw > 0:
        return float(raw)
    if not isinstance(raw, str) or not raw.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(raw.strip().replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.datetime.now().astimezone().tzinfo)
        return parsed.timestamp()
    except ValueError:
        return None


def _slot_sort_key(slot_id: str) -> tuple[int, str]:
    m = _SLOT_NUM_RE.search(str(slot_id or ""))
    return (int(m.group(1)) if m else 999, str(slot_id or ""))


def _normalize_slots(
    registry_raw: Any,
    slots_root: Path,
    task_by_slot: dict[str, dict[str, Any]],
    task_by_id: dict[str, dict[str, Any]],
    now_epoch: float,
) -> dict[str, Any]:
    initialized = False
    raw_items: list[dict[str, Any]] = []
    reg_slots_root = str(slots_root)

    if isinstance(registry_raw, dict):
        if registry_raw.get("slots_root"):
            reg_slots_root = str(registry_raw["slots_root"])
        slots_node = registry_raw.get("slots")
        if isinstance(slots_node, dict):
            initialized = len(slots_node) > 0
            for sid, rec in slots_node.items():
                if isinstance(rec, dict):
                    item = dict(rec)
                    item.setdefault("slot_id", str(sid))
                    raw_items.append(item)
        elif isinstance(slots_node, list):
            initialized = len(slots_node) > 0
            for rec in slots_node:
                if isinstance(rec, dict):
                    raw_items.append(dict(rec))
    elif isinstance(registry_raw, list):
        initialized = len(registry_raw) > 0
        for rec in registry_raw:
            if isinstance(rec, dict):
                raw_items.append(dict(rec))

    if not raw_items:
        for idx in range(1, DEFAULT_SLOT_COUNT + 1):
            sid = f"slot-{idx}"
            slot_path = slots_root / sid
            exists_on_disk = slot_path.is_dir()
            raw_items.append(
                {
                    "slot_id": sid,
                    "path": str(slot_path),
                    "status": "idle" if exists_on_disk else "uninitialized",
                    "lease_id": None,
                    "mode": None,
                    "git_strategy": None,
                    "owner": None,
                    "task_id": None,
                    "source_repo": None,
                    "base_ref": None,
                    "branch": None,
                    "work_dir": None,
                    "acquired_at": None,
                    "acquired_epoch": None,
                    "ttl_sec": None,
                    "expires_at": None,
                    "expires_epoch": None,
                    "job_id": None,
                    "conv_id": None,
                    "harvested_at": None,
                }
            )
        initialized = any(item["status"] != "uninitialized" for item in raw_items)

    raw_items.sort(key=lambda r: _slot_sort_key(str(r.get("slot_id") or "")))

    counts = {
        "total": len(raw_items),
        "idle": 0,
        "leased": 0,
        "harvested": 0,
        "dirty": 0,
        "uninitialized": 0,
    }
    normalized: list[dict[str, Any]] = []

    for rec in raw_items:
        sid = str(rec.get("slot_id") or "slot-?")
        status = str(rec.get("status") or "idle").strip().lower()
        if status not in ("idle", "leased", "harvested", "dirty", "uninitialized"):
            status = "dirty"
        counts[status] = counts.get(status, 0) + 1

        task_id = rec.get("task_id")
        linked_task = None
        if task_id and str(task_id) in task_by_id:
            linked_task = task_by_id[str(task_id)]
        elif sid in task_by_slot:
            linked_task = task_by_slot[sid]

        task_title = rec.get("task_title")
        if not task_title and isinstance(linked_task, dict):
            task_title = linked_task.get("title")

        acquired_epoch = _parse_iso_epoch(rec.get("acquired_epoch")) or _parse_iso_epoch(rec.get("acquired_at"))
        expires_epoch = _parse_iso_epoch(rec.get("expires_epoch")) or _parse_iso_epoch(rec.get("expires_at"))
        elapsed_sec = None
        if status in ("leased", "harvested") and acquired_epoch is not None:
            elapsed_sec = max(0, int(round(now_epoch - acquired_epoch)))
        expired = bool(status in ("leased", "harvested") and expires_epoch is not None and expires_epoch <= now_epoch)

        normalized.append(
            {
                "slot_id": sid,
                "path": str(rec.get("path") or (slots_root / sid)),
                "status": status,
                "lease_id": rec.get("lease_id"),
                "mode": rec.get("mode"),
                "git_strategy": rec.get("git_strategy"),
                "owner": rec.get("owner"),
                "task_id": task_id,
                "task_title": task_title,
                "task_status": linked_task.get("status") if isinstance(linked_task, dict) else None,
                "source_repo": rec.get("source_repo"),
                "base_ref": rec.get("base_ref"),
                "branch": rec.get("branch"),
                "work_dir": rec.get("work_dir"),
                "acquired_at": rec.get("acquired_at"),
                "acquired_epoch": acquired_epoch,
                "ttl_sec": rec.get("ttl_sec"),
                "expires_at": rec.get("expires_at"),
                "expired": expired,
                "elapsed_sec": elapsed_sec,
                "job_id": rec.get("job_id") or (linked_task.get("job_id") if isinstance(linked_task, dict) else None),
                "conv_id": rec.get("conv_id") or (linked_task.get("conv_id") if isinstance(linked_task, dict) else None),
                "harvested_at": rec.get("harvested_at"),
            }
        )

    active_count = counts["leased"] + counts["harvested"]
    utilization_pct = round((active_count / counts["total"]) * 100.0, 1) if counts["total"] > 0 else 0.0
    counts["active"] = active_count
    counts["utilization_pct"] = utilization_pct

    return {
        "initialized": initialized,
        "slots_root": reg_slots_root,
        "updated_at": registry_raw.get("updated_at") if isinstance(registry_raw, dict) else None,
        "summary": counts,
        "items": normalized,
    }


def _normalize_qc_info(task: dict[str, Any]) -> dict[str, Any]:
    qc_cfg = task.get("qc") if isinstance(task.get("qc"), dict) else {}
    qc_res = task.get("qc_result") if isinstance(task.get("qc_result"), dict) else {}

    qc_type = str(qc_res.get("type") or qc_cfg.get("type") or task.get("qc_type") or "none").strip().lower()
    if not qc_type:
        qc_type = "none"

    if qc_res:
        if qc_res.get("skipped"):
            state = "skipped"
        elif qc_res.get("passed") is True:
            state = "passed"
        elif qc_res.get("passed") is False:
            state = "failed"
        else:
            state = "pending"
    elif qc_type == "none":
        state = "none"
    else:
        state = "pending"

    summary = str(qc_res.get("summary") or qc_res.get("reason") or "").strip()
    return {
        "type": qc_type,
        "state": state,
        "passed": qc_res.get("passed") if qc_res else None,
        "skipped": bool(qc_res.get("skipped")) if qc_res else False,
        "summary": summary[:160],
    }


def _extract_deliverables(task: dict[str, Any]) -> list[str]:
    paths: list[str] = []
    seen: set[str] = set()

    def _add(val: Any) -> None:
        if isinstance(val, str):
            s = val.strip()
            if s and s not in seen:
                seen.add(s)
                paths.append(s)

    for key in ("archive_dir", "archive_path", "saved_to", "output_file", "patch_path"):
        _add(task.get(key))

    for list_key in ("deliverables", "artifacts", "output_files"):
        arr = task.get(list_key)
        if isinstance(arr, list):
            for item in arr:
                if isinstance(item, str):
                    _add(item)
                elif isinstance(item, dict):
                    _add(item.get("path") or item.get("saved_to") or item.get("file"))

    harvest = task.get("harvest") or task.get("last_harvest")
    if isinstance(harvest, dict):
        _add(harvest.get("archive_dir") or harvest.get("export_dir") or harvest.get("patch_path"))
        for item in harvest.get("files") or harvest.get("artifacts") or []:
            if isinstance(item, str):
                _add(item)
            elif isinstance(item, dict):
                _add(item.get("path"))

    return paths[:8]


def _normalize_factory_tasks(queue_raw: Any, config_raw: Any) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    cfg_src = config_raw if isinstance(config_raw, dict) else {}
    if isinstance(queue_raw, dict) and isinstance(queue_raw.get("config"), dict):
        merged_cfg = dict(queue_raw["config"])
        merged_cfg.update(cfg_src)
        cfg_src = merged_cfg

    raw_conc = cfg_src.get("concurrency")
    if raw_conc is None:
        raw_conc = cfg_src.get("default_concurrency")
    concurrency_cap = int(raw_conc) if raw_conc is not None else 2
    raw_max_conc = cfg_src.get("max_concurrency")
    max_concurrency = int(raw_max_conc) if raw_max_conc is not None else 4
    raw_stagger = cfg_src.get("stagger_sec")
    stagger_sec = float(raw_stagger) if raw_stagger is not None else 12.0
    raw_max_rework = cfg_src.get("max_rework")
    default_max_rework = int(raw_max_rework) if raw_max_rework is not None else 1

    raw_tasks: list[dict[str, Any]] = []
    if isinstance(queue_raw, dict):
        tnode = queue_raw.get("tasks")
        if isinstance(tnode, list):
            raw_tasks = [dict(t) for t in tnode if isinstance(t, dict)]
        elif isinstance(tnode, dict):
            for tid, tval in tnode.items():
                if isinstance(tval, dict):
                    item = dict(tval)
                    item.setdefault("task_id", str(tid))
                    raw_tasks.append(item)
    elif isinstance(queue_raw, list):
        raw_tasks = [dict(t) for t in queue_raw if isinstance(t, dict)]

    summary_counts: dict[str, int] = {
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

    tasks_out: list[dict[str, Any]] = []
    for idx, t in enumerate(raw_tasks, start=1):
        task_id = str(t.get("task_id") or t.get("id") or f"task-{idx}")
        status = str(t.get("status") or "queued").strip().lower()
        summary_counts[status] = summary_counts.get(status, 0) + 1

        engine = str(t.get("selected_engine") or t.get("engine") or "auto").strip().lower()
        model = str(t.get("model") or "").strip() or None
        rework_count = int(t.get("rework_count") or 0)
        max_rework = int(t.get("max_rework") if t.get("max_rework") is not None else default_max_rework)

        buttons_raw = t.get("approval_buttons")
        approval_buttons = (
            [str(b) for b in buttons_raw if str(b).strip()]
            if isinstance(buttons_raw, list)
            else []
        )

        # Explicitly omit raw prompt / secret content from public dashboard state.json.
        tasks_out.append(
            {
                "task_id": task_id,
                "title": str(t.get("title") or task_id),
                "status": status,
                "engine": engine,
                "engine_reason": str(t.get("engine_reason") or "").strip() or None,
                "model": model,
                "slot_id": t.get("slot_id"),
                "slot_mode": t.get("slot_mode") or t.get("mode"),
                "lease_id": t.get("lease_id"),
                "folder": t.get("folder") or t.get("work_dir"),
                "branch": t.get("branch"),
                "job_id": t.get("job_id"),
                "conv_id": t.get("conv_id"),
                "interaction_id": t.get("interaction_id"),
                "qc": _normalize_qc_info(t),
                "rework_count": rework_count,
                "max_rework": max_rework,
                "approval_prompt": str(t.get("approval_prompt") or "").strip() or None,
                "approval_buttons": approval_buttons,
                "archive_dir": t.get("archive_dir") or t.get("archive_path"),
                "deliverables": _extract_deliverables(t),
                "preview_url": t.get("preview_url"),
                "error": str(t.get("error") or "").strip()[:240] or None,
                "created_at": t.get("created_at"),
                "started_at": t.get("started_at"),
                "updated_at": t.get("updated_at"),
                "completed_at": t.get("completed_at"),
                "duration_sec": t.get("duration_sec"),
            }
        )

    factory_info = {
        "config": {
            "concurrency_cap": concurrency_cap,
            "max_concurrency": max_concurrency,
            "stagger_sec": stagger_sec,
            "max_rework": default_max_rework,
        },
        "updated_at": queue_raw.get("updated_at") if isinstance(queue_raw, dict) else None,
        "summary": summary_counts,
        "tasks": tasks_out,
    }
    return factory_info, tasks_out


def _collect_approvals(
    factory_tasks: list[dict[str, Any]],
    state_root: Path,
) -> list[dict[str, Any]]:
    approvals: list[dict[str, Any]] = []
    seen_keys: set[str] = set()
    py_cmd = "python" if IS_WINDOWS else "python3"

    for t in factory_tasks:
        if t.get("status") != "needs_approval":
            continue
        job_id = t.get("job_id")
        task_id = t.get("task_id")
        conv_id = t.get("conv_id")
        dedup = f"job:{job_id}:{conv_id}" if job_id else f"task:{task_id}"
        if dedup in seen_keys:
            continue
        seen_keys.add(dedup)

        if job_id:
            resume_cmd = f"{py_cmd} scripts/dispatcher.py wait --job-id {job_id} --timeout 180"
            mcp_hint = f'gemini_desktop_wait(job_id="{job_id}")'
        else:
            resume_cmd = f"{py_cmd} scripts/factory_scheduler.py tick --max-wait 45"
            mcp_hint = 'gemini_desktop_factory(action="tick")'

        approvals.append(
            {
                "source": "factory",
                "task_id": task_id,
                "job_id": job_id,
                "conv_id": conv_id,
                "slot_id": t.get("slot_id"),
                "folder": t.get("folder"),
                "title": t.get("title") or task_id,
                "approval_prompt": t.get("approval_prompt") or "桌面端 Gemini 正在等待您在窗口内点击确认按钮。",
                "approval_buttons": t.get("approval_buttons") or [],
                "resume_command": resume_cmd,
                "mcp_hint": mcp_hint,
                "updated_at": t.get("updated_at"),
            }
        )

    # Also scan recent raw dispatcher jobs so standalone approval waits appear on the banner.
    jobs_dir = state_root / "jobs"
    if jobs_dir.is_dir():
        try:
            job_files = sorted(
                (p for p in jobs_dir.glob("*.json") if p.is_file()),
                key=lambda p: p.stat().st_mtime,
                reverse=True,
            )[:25]
        except OSError:
            job_files = []

        for jf in job_files:
            job = _read_json_safe(jf)
            if not isinstance(job, dict) or job.get("status") != "needs_approval":
                continue
            job_id = str(job.get("job_id") or jf.stem)
            for t in job.get("tasks") or []:
                if not isinstance(t, dict) or t.get("status") != "needs_approval":
                    continue
                conv_id = t.get("conv_id")
                dedup = f"job:{job_id}:{conv_id}"
                if dedup in seen_keys:
                    continue
                seen_keys.add(dedup)
                buttons_raw = t.get("approval_buttons")
                buttons = [str(b) for b in buttons_raw if str(b).strip()] if isinstance(buttons_raw, list) else []
                approvals.append(
                    {
                        "source": "job",
                        "task_id": f"{job_id}#{t.get('index', 1)}",
                        "job_id": job_id,
                        "conv_id": conv_id,
                        "slot_id": None,
                        "folder": t.get("folder") or job.get("folder"),
                        "title": str(t.get("title") or f"批次 {job_id}"),
                        "approval_prompt": str(t.get("approval_prompt") or "").strip()
                        or "桌面端 Gemini 正在等待人工确认后继续执行。",
                        "approval_buttons": buttons,
                        "resume_command": f"{py_cmd} scripts/dispatcher.py wait --job-id {job_id} --timeout 180",
                        "mcp_hint": f'gemini_desktop_wait(job_id="{job_id}")',
                        "updated_at": job.get("updated_at"),
                    }
                )

    return approvals


def collect_state(
    slots_root: Path | str | None = None,
    *,
    state_root: Path | str | None = None,
    check_api: bool = True,
    api_status_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Collect live state snapshot from slots registry, factory queue, jobs, and API pool.

    Handles missing or empty files cleanly so the dashboard works before any task is queued.
    """
    resolved_state_root = get_state_root(state_root)
    resolved_slots_root = get_slots_root(slots_root)
    now_epoch = time.time()

    registry_raw = _read_json_safe(resolved_state_root / "slots" / "registry.json")
    queue_raw = _read_json_safe(resolved_state_root / "factory" / "queue.json")
    config_raw = _read_json_safe(resolved_state_root / "factory" / "config.json")

    factory_info, factory_tasks = _normalize_factory_tasks(queue_raw, config_raw)

    active_statuses = {"acquiring_slot", "running", "needs_approval", "qc_running", "reworking", "archiving"}
    task_by_id: dict[str, dict[str, Any]] = {}
    task_by_slot: dict[str, dict[str, Any]] = {}
    for t in factory_tasks:
        tid = str(t.get("task_id") or "")
        if tid:
            task_by_id[tid] = t
        sid = t.get("slot_id")
        if sid and t.get("status") in active_statuses:
            task_by_slot[str(sid)] = t

    slots_info = _normalize_slots(
        registry_raw,
        resolved_slots_root,
        task_by_slot,
        task_by_id,
        now_epoch,
    )
    approvals = _collect_approvals(factory_tasks, resolved_state_root)

    if api_status_override is not None:
        api_status = dict(api_status_override)
    elif check_api and _api_pool is not None:
        api_status = _api_pool.check_api_status()
    else:
        api_status = {
            "ok": True,
            "installed": False,
            "bin_path": None,
            "authenticated": False,
            "auth_required": True,
            "auth_source": "unchecked",
            "default_model": "gemini-4-hydrogen",
            "setup_hint": getattr(_api_pool, "AUTH_SETUP_HINT_ZH", "请先配置官方接口池 (gemini-api) 鉴权。"),
        }

    if _api_pool is not None:
        usage_7d = _api_pool.summarize_usage(days=7, recent_limit=8, state_root=resolved_state_root)
    else:
        usage_7d = {
            "ok": True,
            "days": 7,
            "total_calls": 0,
            "success_calls": 0,
            "failed_calls": 0,
            "success_rate": 0.0,
            "success_rate_pct": 0.0,
            "input_tokens": 0,
            "output_tokens": 0,
            "thought_tokens": 0,
            "total_tokens": 0,
            "avg_duration_sec": 0.0,
            "by_model": {},
            "by_error_code": {},
            "recent": [],
        }

    slot_summary = slots_info["summary"]
    cfg = factory_info["config"]

    return {
        "schema": DASHBOARD_STATE_SCHEMA,
        "generated_at": now_iso(),
        "generated_epoch_ms": int(now_epoch * 1000),
        "state_root": str(resolved_state_root),
        "slots_root": slots_info["slots_root"],
        "approvals": approvals,
        "slots": slots_info,
        "engines": {
            "desktop": {
                "active_slots": slot_summary["active"],
                "idle_slots": slot_summary["idle"],
                "total_slots": slot_summary["total"],
                "concurrency_cap": cfg["concurrency_cap"],
                "max_concurrency": cfg["max_concurrency"],
                "stagger_sec": cfg["stagger_sec"],
                "utilization_pct": slot_summary["utilization_pct"],
            },
            "api_pool": {
                "status": api_status,
                "usage_7d": usage_7d,
            },
        },
        "factory": factory_info,
    }


def build_dashboard_html(title: str = DEFAULT_DASHBOARD_TITLE) -> str:
    """Build self-contained minimalist sage-green dark/light HTML dashboard (zero CDN links)."""
    safe_title = html_lib.escape(str(title or DEFAULT_DASHBOARD_TITLE))
    return f"""<!DOCTYPE html>
<html lang="zh-CN" data-theme="dark">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<meta name="color-scheme" content="dark light" />
<title>{safe_title}</title>
<script>
try {{
  var _t = localStorage.getItem("gdd-dashboard-theme");
  if (_t === "light" || _t === "dark") {{
    document.documentElement.setAttribute("data-theme", _t);
    var _m = document.querySelector('meta[name="color-scheme"]');
    if (_m) _m.setAttribute("content", _t);
  }}
}} catch (_e) {{}}
</script>
<style>
  :root {{
    color-scheme: dark;
    --bg: #131411;
    --header-bg: #0F100D;
    --surface: #1B1D1B;
    --surface-hover: #212420;
    --fg: #F5F6F3;
    --fg-muted: #9DA398;
    --fg-dim: #848B80;
    --accent: #98BF58;
    --accent-text: #98BF58;
    --accent-solid: #3C6117;
    --accent-soft: rgba(152, 191, 88, 0.10);
    --border: #262A24;
    --border-strong: #363C33;
    --ok: #98BF58;
    --info: #7AB8F5;
    --warn: #E5A93B;
    --warn-bg: rgba(229, 169, 59, 0.07);
    --warn-border: rgba(229, 169, 59, 0.42);
    --err: #E86B6B;
    --err-bg: rgba(232, 107, 107, 0.08);
    --err-border: rgba(232, 107, 107, 0.42);
    --radius: 12px;
    --radius-sm: 7px;
    --font-sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
    --font-mono: ui-monospace, "SF Mono", Menlo, Monaco, Consolas, monospace;
  }}

  html[data-theme="light"] {{
    color-scheme: light;
    --bg: #FFFFFF;
    --header-bg: #FFFFFF;
    --surface: #F7F8F5;
    --surface-hover: #EFF2EB;
    --fg: #1B1D1B;
    --fg-muted: #5C6358;
    --fg-dim: #666D62;
    --accent: #708D3D;
    --accent-text: #5B762D;
    --accent-solid: #708D3D;
    --accent-soft: rgba(112, 141, 61, 0.10);
    --border: #E3E7DE;
    --border-strong: #CBD2C2;
    --ok: #5B762D;
    --info: #2563A6;
    --warn: #9A6700;
    --warn-bg: rgba(229, 169, 59, 0.08);
    --warn-border: rgba(154, 103, 0, 0.36);
    --err: #B42318;
    --err-bg: rgba(180, 35, 24, 0.06);
    --err-border: rgba(180, 35, 24, 0.36);
  }}

  * {{
    box-sizing: border-box;
  }}

  html, body {{
    margin: 0;
    padding: 0;
    background: var(--bg);
    color: var(--fg);
    font-family: var(--font-sans);
    font-size: 14px;
    line-height: 1.55;
    -webkit-font-smoothing: antialiased;
  }}

  .topbar {{
    position: sticky;
    top: 0;
    z-index: 20;
    background: var(--header-bg);
    border-bottom: 1px solid var(--border);
  }}

  .topbar-inner {{
    max-width: 1120px;
    margin: 0 auto;
    height: 54px;
    padding: 0 28px;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 16px;
  }}

  .brand {{
    display: flex;
    align-items: center;
    gap: 10px;
    min-width: 0;
  }}

  .brand-dot {{
    width: 8px;
    height: 8px;
    border-radius: 50%;
    background: var(--accent);
    flex-shrink: 0;
  }}

  .brand-title {{
    margin: 0;
    font-size: 15px;
    font-weight: 600;
    letter-spacing: -0.01em;
    white-space: nowrap;
  }}

  .controls {{
    display: flex;
    align-items: center;
    gap: 6px;
  }}

  .live-chip {{
    display: inline-flex;
    align-items: center;
    gap: 6px;
    font-size: 12px;
    color: var(--fg-muted);
    font-variant-numeric: tabular-nums;
    margin-right: 6px;
    white-space: nowrap;
  }}

  .dot {{
    width: 6px;
    height: 6px;
    border-radius: 50%;
    display: inline-block;
    flex-shrink: 0;
    background: var(--fg-dim);
  }}

  .dot-ok {{ background: var(--ok); }}
  .dot-info {{ background: var(--info); }}
  .dot-warn {{ background: var(--warn); }}
  .dot-err {{ background: var(--err); }}

  .btn {{
    appearance: none;
    border: 1px solid transparent;
    background: transparent;
    color: var(--fg-muted);
    font-family: inherit;
    font-size: 12.5px;
    font-weight: 500;
    padding: 5px 10px;
    border-radius: var(--radius-sm);
    cursor: pointer;
    transition: background-color 0.14s ease, color 0.14s ease, border-color 0.14s ease;
    white-space: nowrap;
  }}

  .btn:hover {{
    background: var(--surface);
    color: var(--fg);
  }}

  .btn-outline {{
    border-color: var(--border);
    background: var(--surface);
    color: var(--fg);
  }}

  .btn-outline:hover {{
    border-color: var(--border-strong);
    background: var(--surface-hover);
  }}

  .btn-sm {{
    font-size: 12px;
    padding: 4px 9px;
  }}

  .main {{
    max-width: 1120px;
    margin: 0 auto;
    padding: 24px 28px 40px;
    display: flex;
    flex-direction: column;
    gap: 24px;
  }}

  .section-head {{
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: 12px;
    margin-bottom: 12px;
  }}

  .section-title {{
    margin: 0;
    font-size: 15px;
    font-weight: 600;
    letter-spacing: -0.01em;
    color: var(--fg);
  }}

  .section-sub {{
    font-size: 12.5px;
    color: var(--fg-muted);
    font-variant-numeric: tabular-nums;
  }}

  /* Callouts: strictly uniform 1px border on all 4 sides */
  .callout {{
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: var(--surface);
    padding: 18px 20px;
  }}

  .callout-warn {{
    border-color: var(--warn-border);
    background: var(--warn-bg);
  }}

  .callout-err {{
    border-color: var(--err-border);
    background: var(--err-bg);
  }}

  .callout-head {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    margin-bottom: 12px;
  }}

  .callout-heading {{
    display: inline-flex;
    align-items: center;
    gap: 8px;
    margin: 0;
    font-size: 14px;
    font-weight: 600;
    color: var(--warn);
  }}

  .callout-err .callout-heading {{
    color: var(--err);
  }}

  .approval-list {{
    display: flex;
    flex-direction: column;
  }}

  .approval-item {{
    padding-top: 12px;
    margin-top: 12px;
    border-top: 1px solid var(--warn-border);
  }}

  .approval-item:first-child {{
    padding-top: 0;
    margin-top: 0;
    border-top: none;
  }}

  .approval-row {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    flex-wrap: wrap;
  }}

  .approval-title-group {{
    display: flex;
    align-items: center;
    gap: 8px;
    flex-wrap: wrap;
  }}

  .approval-title {{
    font-size: 14.5px;
    font-weight: 600;
    color: var(--fg);
  }}

  .approval-msg {{
    margin: 8px 0 0;
    font-size: 13.5px;
    color: var(--fg);
    line-height: 1.6;
    white-space: pre-wrap;
    word-break: break-word;
  }}

  .approval-actions-hint {{
    margin-top: 8px;
    font-size: 12.5px;
    color: var(--fg-muted);
    display: flex;
    align-items: center;
    gap: 8px;
    flex-wrap: wrap;
  }}

  /* Quiet status tags */
  .tag {{
    display: inline-flex;
    align-items: center;
    gap: 5px;
    font-size: 12px;
    font-weight: 500;
    color: var(--fg-muted);
    padding: 2px 8px;
    border-radius: 999px;
    border: 1px solid var(--border);
    background: var(--bg);
    white-space: nowrap;
  }}

  .tag-ok {{ color: var(--ok); border-color: var(--border); }}
  .tag-info {{ color: var(--info); border-color: var(--border); }}
  .tag-warn {{ color: var(--warn); border-color: var(--warn-border); }}
  .tag-err {{ color: var(--err); border-color: var(--err-border); }}

  /* 4-slot minimalist grid */
  .slot-grid {{
    display: grid;
    grid-template-columns: repeat(4, minmax(0, 1fr));
    gap: 14px;
  }}

  .slot-card {{
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: var(--surface);
    padding: 18px 20px;
    display: flex;
    flex-direction: column;
    gap: 10px;
    min-height: 98px;
    transition: border-color 0.16s ease, background-color 0.16s ease;
  }}

  .slot-card.is-active {{
    border-color: var(--accent);
  }}

  .slot-card.is-warn {{
    border-color: var(--warn-border);
  }}

  .slot-card.is-err {{
    border-color: var(--err-border);
  }}

  .slot-top {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }}

  .slot-name {{
    font-size: 16px;
    font-weight: 600;
    letter-spacing: -0.01em;
    color: var(--fg);
  }}

  .status-inline {{
    display: inline-flex;
    align-items: center;
    gap: 6px;
    font-size: 12.5px;
    font-weight: 500;
    color: var(--fg-muted);
    white-space: nowrap;
  }}

  .status-inline.ok {{ color: var(--ok); }}
  .status-inline.info {{ color: var(--info); }}
  .status-inline.warn {{ color: var(--warn); }}
  .status-inline.err {{ color: var(--err); }}

  .slot-idle-hint {{
    font-size: 13px;
    color: var(--fg-dim);
    margin-top: auto;
  }}

  .slot-task {{
    font-size: 14px;
    font-weight: 600;
    color: var(--fg);
    line-height: 1.45;
    display: -webkit-box;
    -webkit-line-clamp: 2;
    -webkit-box-orient: vertical;
    overflow: hidden;
  }}

  .slot-foot {{
    margin-top: auto;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    font-size: 12px;
    color: var(--fg-muted);
  }}

  .slot-timer {{
    font-family: var(--font-mono);
    font-variant-numeric: tabular-nums;
    font-size: 12.5px;
    font-weight: 600;
    color: var(--fg);
  }}

  .slot-extra {{
    font-size: 11.5px;
    color: var(--fg-dim);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }}

  /* Unified dual-engine horizontal overview strip */
  .overview-strip {{
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: var(--surface);
    display: grid;
    grid-template-columns: minmax(0, 1fr) 1px minmax(0, 1fr);
  }}

  .overview-divider {{
    background: var(--border);
  }}

  .overview-col {{
    padding: 20px 24px;
    display: flex;
    flex-direction: column;
    gap: 10px;
    min-width: 0;
  }}

  .overview-head {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
  }}

  .overview-label {{
    font-size: 13px;
    font-weight: 500;
    color: var(--fg-muted);
  }}

  .big-metric {{
    display: flex;
    align-items: baseline;
    gap: 10px;
  }}

  .big-num {{
    font-size: 28px;
    font-weight: 600;
    letter-spacing: -0.02em;
    line-height: 1.15;
    font-variant-numeric: tabular-nums;
    color: var(--fg);
  }}

  .big-num-quiet {{
    font-size: 22px;
    color: var(--fg-muted);
  }}

  .big-unit {{
    font-size: 13px;
    color: var(--fg-muted);
  }}

  .meter-track {{
    width: 100%;
    height: 4px;
    border-radius: 999px;
    background: var(--border);
    overflow: hidden;
  }}

  .meter-fill {{
    height: 100%;
    border-radius: 999px;
    background: var(--accent);
    transition: width 0.28s ease;
  }}

  .meta-line {{
    font-size: 12.5px;
    color: var(--fg-muted);
    display: flex;
    align-items: center;
    gap: 10px;
    flex-wrap: wrap;
    font-variant-numeric: tabular-nums;
  }}

  .meta-sep {{
    color: var(--fg-dim);
  }}

  /* Progressive disclosure */
  .disclosure {{
    margin-top: 8px;
    font-size: 12.5px;
    color: var(--fg-muted);
  }}

  .disclosure summary {{
    cursor: pointer;
    color: var(--fg-muted);
    user-select: none;
    list-style: none;
    display: inline-flex;
    align-items: center;
    gap: 6px;
  }}

  .disclosure summary::-webkit-details-marker {{
    display: none;
  }}

  .disclosure summary::before {{
    content: "▸";
    font-size: 11px;
    color: var(--fg-dim);
    transition: transform 0.14s ease;
  }}

  .disclosure[open] summary::before {{
    transform: rotate(90deg);
  }}

  .disclosure summary:hover {{
    color: var(--fg);
  }}

  .disclosure-body {{
    margin-top: 10px;
    padding-top: 10px;
    border-top: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    gap: 6px;
    font-size: 12px;
    color: var(--fg-muted);
  }}

  .mono {{
    font-family: var(--font-mono);
    font-size: 12px;
    word-break: break-all;
  }}

  .cmd-line {{
    display: flex;
    align-items: center;
    gap: 8px;
    flex-wrap: wrap;
    margin-top: 2px;
  }}

  .cmd-code {{
    font-family: var(--font-mono);
    font-size: 11.5px;
    color: var(--fg);
    background: var(--bg);
    border: 1px solid var(--border);
    border-radius: var(--radius-sm);
    padding: 4px 8px;
    word-break: break-all;
  }}

  /* Queue toolbar & clean table */
  .toolbar-row {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    flex-wrap: wrap;
    margin-bottom: 12px;
  }}

  .filter-pills {{
    display: flex;
    align-items: center;
    gap: 4px;
    flex-wrap: wrap;
  }}

  .pill-btn {{
    appearance: none;
    border: 1px solid transparent;
    background: transparent;
    color: var(--fg-muted);
    font-family: inherit;
    font-size: 12.5px;
    font-weight: 500;
    padding: 5px 11px;
    border-radius: 999px;
    cursor: pointer;
    transition: background-color 0.14s ease, color 0.14s ease, border-color 0.14s ease;
  }}

  .pill-btn:hover {{
    color: var(--fg);
    background: var(--surface);
  }}

  .pill-btn.active {{
    border-color: var(--accent);
    background: var(--accent-soft);
    color: var(--accent-text);
  }}

  .search-input {{
    min-width: 280px;
    max-width: 360px;
    flex: 0 1 300px;
    padding: 6px 12px;
    border-radius: var(--radius-sm);
    border: 1px solid var(--border);
    background: var(--surface);
    color: var(--fg);
    font-family: inherit;
    font-size: 12.5px;
    outline: none;
  }}

  .search-input:focus {{
    border-color: var(--accent);
  }}

  .search-input::placeholder {{
    color: var(--fg-dim);
  }}

  .empty-card {{
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: var(--surface);
    padding: 26px 24px;
    text-align: center;
  }}

  .empty-title {{
    font-size: 14.5px;
    font-weight: 500;
    color: var(--fg);
    margin: 0 0 6px;
  }}

  .empty-sub {{
    font-size: 13px;
    color: var(--fg-muted);
    margin: 0;
  }}

  .table-wrap {{
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: var(--surface);
    overflow-x: auto;
  }}

  table {{
    width: 100%;
    border-collapse: collapse;
    font-size: 13px;
  }}

  thead th {{
    text-align: left;
    font-weight: 500;
    font-size: 12px;
    color: var(--fg-muted);
    padding: 11px 16px;
    border-bottom: 1px solid var(--border);
    white-space: nowrap;
  }}

  tbody td {{
    padding: 14px 16px;
    border-bottom: 1px solid var(--border);
    vertical-align: top;
  }}

  tbody tr:last-child td {{
    border-bottom: none;
  }}

  tbody tr:hover {{
    background: var(--surface-hover);
  }}

  .task-title {{
    font-size: 13.5px;
    font-weight: 600;
    color: var(--fg);
    line-height: 1.45;
  }}

  .sub-meta {{
    font-size: 12px;
    color: var(--fg-muted);
    margin-top: 3px;
    word-break: break-word;
  }}

  .sub-dim {{
    font-size: 11.5px;
    color: var(--fg-dim);
    margin-top: 2px;
    word-break: break-all;
  }}

  .deliverable-list {{
    display: flex;
    flex-direction: column;
    gap: 5px;
  }}

  .deliverable-item {{
    display: inline-flex;
    align-items: center;
    gap: 6px;
    flex-wrap: wrap;
  }}

  .path-link {{
    color: var(--accent-text);
    text-decoration: none;
    font-size: 12.5px;
    word-break: break-all;
  }}

  .path-link:hover {{
    text-decoration: underline;
  }}

  .footer-meta {{
    border-top: 1px solid var(--border);
    padding-top: 16px;
  }}

  .footer-grid {{
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 8px 24px;
  }}

  .hidden {{
    display: none !important;
  }}

  .toast {{
    position: fixed;
    right: 22px;
    bottom: 22px;
    padding: 8px 14px;
    border-radius: var(--radius-sm);
    border: 1px solid var(--accent);
    background: var(--surface);
    color: var(--fg);
    font-size: 12.5px;
    opacity: 0;
    pointer-events: none;
    transition: opacity 0.16s ease;
    z-index: 50;
  }}

  .toast.show {{
    opacity: 1;
  }}

  @media (max-width: 960px) {{
    .slot-grid {{
      grid-template-columns: repeat(2, minmax(0, 1fr));
    }}
    .overview-strip {{
      grid-template-columns: 1fr;
    }}
    .overview-divider {{
      height: 1px;
    }}
    .footer-grid {{
      grid-template-columns: 1fr;
    }}
  }}

  @media (max-width: 600px) {{
    .topbar-inner {{
      height: auto;
      min-height: 54px;
      padding-top: 8px;
      padding-bottom: 8px;
      flex-wrap: wrap;
      gap: 8px 12px;
    }}
    .controls {{
      flex-wrap: wrap;
    }}
    .topbar-inner, .main {{
      padding-left: 16px;
      padding-right: 16px;
    }}
    .slot-grid {{
      grid-template-columns: 1fr;
    }}
    .search-input {{
      min-width: 0;
      width: 100%;
      max-width: none;
      flex: 1 1 100%;
    }}
  }}
</style>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="brand">
        <span class="brand-dot" aria-hidden="true"></span>
        <h1 class="brand-title">{safe_title}</h1>
      </div>
      <div class="controls">
        <span class="live-chip" id="poll-meta">
          <span class="dot dot-ok" id="poll-dot" aria-hidden="true"></span>
          <span id="poll-status-text">实时刷新</span>
          <span id="last-updated-clock">--:--:--</span>
        </span>
        <button type="button" class="btn" id="btn-toggle-poll">暂停</button>
        <button type="button" class="btn" id="btn-refresh">刷新</button>
        <button type="button" class="btn btn-outline" id="btn-theme">浅色</button>
      </div>
    </div>
  </header>

  <main class="main">
    <section id="fetch-error-section" class="callout callout-err hidden" aria-live="polite">
      <div class="callout-head">
        <h2 class="callout-heading"><span class="dot dot-err" aria-hidden="true"></span>状态读取失败</h2>
      </div>
      <div id="fetch-error-text" class="sub-meta"></div>
    </section>

    <section id="approval-section" class="callout callout-warn hidden" aria-live="polite">
      <div class="callout-head">
        <h2 class="callout-heading" id="approval-heading"><span class="dot dot-warn" aria-hidden="true"></span>需要去桌面端 Gemini 点一下确认</h2>
        <span class="tag tag-warn" id="approval-count-badge">0 项</span>
      </div>
      <div class="approval-list" id="approval-list"></div>
    </section>

    <section aria-labelledby="slots-heading">
      <div class="section-head">
        <h2 class="section-title" id="slots-heading">四个工位</h2>
        <span class="section-sub" id="slots-summary-text">读取中…</span>
      </div>
      <div class="slot-grid" id="slot-grid"></div>
    </section>

    <section aria-labelledby="engines-heading">
      <div class="section-head">
        <h2 class="section-title" id="engines-heading">运行概览</h2>
      </div>
      <div class="overview-strip">
        <div class="overview-col" id="desktop-engine-card">
          <div class="overview-head">
            <span class="overview-label">桌面端四工位</span>
            <span class="section-sub" id="desktop-util-badge">占用 0%</span>
          </div>
          <div class="big-metric" id="desktop-metric-main">
            <span class="big-num">0 / 4</span>
            <span class="big-unit">运行中</span>
          </div>
          <div class="meter-track" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="0" id="desktop-meter-bar">
            <div class="meter-fill" id="desktop-meter-fill" style="width: 0%;"></div>
          </div>
          <div class="meta-line" id="desktop-kpi-row"></div>
        </div>

        <div class="overview-divider" aria-hidden="true"></div>

        <div class="overview-col" id="api-engine-card">
          <div class="overview-head">
            <span class="overview-label">官方接口池</span>
            <span class="status-inline" id="api-auth-badge">检测中</span>
          </div>
          <div id="api-kpi-row"></div>
          <div id="api-setup-note" class="hidden"></div>
        </div>
      </div>
    </section>

    <section aria-labelledby="factory-heading">
      <div class="section-head">
        <h2 class="section-title" id="factory-heading">任务记录</h2>
        <span class="section-sub" id="factory-summary-text">暂无任务</span>
      </div>

      <div class="empty-card" id="factory-empty-card">
        <p class="empty-title">暂无后台任务</p>
        <p class="empty-sub">在对话里发消息带 @g，重活会自动排入工坊并在这里显示进度。</p>
      </div>

      <div id="factory-active-view" class="hidden">
        <div class="toolbar-row" id="factory-toolbar">
          <div class="filter-pills" id="queue-filters">
            <button type="button" class="pill-btn active" data-filter="all">全部</button>
            <button type="button" class="pill-btn" data-filter="active">进行中</button>
            <button type="button" class="pill-btn" data-filter="needs_approval">待确认</button>
            <button type="button" class="pill-btn" data-filter="completed">已完成</button>
            <button type="button" class="pill-btn" data-filter="failed">失败</button>
          </div>
          <input type="search" class="search-input" id="queue-search" placeholder="搜索任务、分支或编号…" />
        </div>
        <div class="table-wrap">
          <table>
            <thead>
              <tr>
                <th>任务</th>
                <th>状态</th>
                <th>工位与引擎</th>
                <th>质检与返工</th>
                <th>成果</th>
              </tr>
            </thead>
            <tbody id="factory-tbody"></tbody>
          </table>
        </div>
      </div>
    </section>

    <footer class="footer-meta">
      <details class="disclosure">
        <summary>运行目录与系统参数</summary>
        <div class="disclosure-body footer-grid" id="system-meta-grid">
          <div id="state-root-text">状态目录：--</div>
          <div id="api-meta-list">接口模型：--</div>
        </div>
      </details>
    </footer>
  </main>

  <div class="toast" id="toast" role="status" aria-live="polite"></div>

<script>
(function () {{
  "use strict";

  var POLL_INTERVAL_MS = 3000;
  var state = null;
  var pollPaused = false;
  var pollTimer = null;
  var activeFilter = "all";
  var searchQuery = "";
  var toastTimer = null;
  var lastApprovalsSig = null;
  var lastApiSetupSig = null;

  var SLOT_STATUS_MAP = {{
    idle: {{ label: "空闲", dot: "dot-ok", textCls: "ok", cardCls: "" }},
    leased: {{ label: "运行中", dot: "dot-ok", textCls: "ok", cardCls: "is-active" }},
    harvested: {{ label: "待回收", dot: "dot-warn", textCls: "warn", cardCls: "is-warn" }},
    dirty: {{ label: "待清理", dot: "dot-err", textCls: "err", cardCls: "is-err" }},
    uninitialized: {{ label: "未初始化", dot: "", textCls: "", cardCls: "" }}
  }};

  var SLOT_MODE_MAP = {{
    git: "代码工位",
    pack: "文档工包"
  }};

  var GIT_STRATEGY_MAP = {{
    worktree: "工作树",
    clone: "独立副本"
  }};

  var TASK_STATUS_MAP = {{
    queued: {{ label: "排队中", dot: "", cls: "" }},
    acquiring_slot: {{ label: "分配工位", dot: "dot-info", cls: "info" }},
    running: {{ label: "执行中", dot: "dot-info", cls: "info" }},
    needs_approval: {{ label: "待确认", dot: "dot-warn", cls: "warn" }},
    qc_running: {{ label: "质检中", dot: "dot-info", cls: "info" }},
    reworking: {{ label: "自动返工", dot: "dot-warn", cls: "warn" }},
    archiving: {{ label: "归档中", dot: "dot-info", cls: "info" }},
    completed: {{ label: "已完成", dot: "dot-ok", cls: "ok" }},
    completed_qc_warn: {{ label: "完成·含提醒", dot: "dot-warn", cls: "warn" }},
    failed: {{ label: "失败", dot: "dot-err", cls: "err" }},
    cancelled: {{ label: "已取消", dot: "", cls: "" }}
  }};

  var ENGINE_MAP = {{
    desktop: "桌面端工坊",
    api: "官方接口池",
    auto: "自动分流"
  }};

  var QC_TYPE_MAP = {{
    code_test: "代码测试",
    html_check: "页面核验",
    ai_tone: "去 AI 味检测",
    none: "免检"
  }};

  var QC_STATE_MAP = {{
    passed: {{ label: "通过", cls: "ok" }},
    failed: {{ label: "未通过", cls: "err" }},
    skipped: {{ label: "已跳过", cls: "" }},
    pending: {{ label: "待检测", cls: "info" }},
    none: {{ label: "免检", cls: "" }}
  }};

  var AUTH_SOURCE_MAP = {{
    unset: "未配置",
    missing_binary: "未安装命令行",
    unchecked: "未检测",
    "api-key:env": "环境变量密钥",
    "api-key:keyring": "系统钥匙串密钥",
    "api-key:config": "本地配置文件密钥",
    "api-key:flag": "命令行参数密钥",
    "access-token:env": "环境变量令牌",
    "access-token:keyring": "系统钥匙串令牌",
    "access-token:config": "本地配置文件令牌"
  }};

  var ACTIVE_TASK_STATUSES = {{
    queued: true,
    acquiring_slot: true,
    running: true,
    qc_running: true,
    reworking: true,
    archiving: true
  }};

  function mapGet(obj, key) {{
    if (!obj || key == null) return undefined;
    var k = String(key);
    return Object.prototype.hasOwnProperty.call(obj, k) ? obj[k] : undefined;
  }}

  function esc(val) {{
    return String(val == null ? "" : val)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }}

  function fmtSlotName(slotId) {{
    var s = String(slotId || "");
    var m = s.match(/(\d+)$/);
    return m ? ("工位 " + m[1]) : ("工位 " + s);
  }}

  function fmtDuration(sec) {{
    if (sec == null || isNaN(sec) || sec < 0) return "--";
    var s = Math.floor(sec);
    var h = Math.floor(s / 3600);
    var m = Math.floor((s % 3600) / 60);
    var r = s % 60;
    var pad = function (n) {{ return n < 10 ? "0" + n : String(n); }};
    return h > 0 ? (pad(h) + ":" + pad(m) + ":" + pad(r)) : (pad(m) + ":" + pad(r));
  }}

  function fmtNumber(n) {{
    var num = Number(n || 0);
    if (!isFinite(num)) return "0";
    return num.toLocaleString("zh-CN");
  }}

  function fmtClock(dateObj) {{
    var pad = function (n) {{ return n < 10 ? "0" + n : String(n); }};
    return pad(dateObj.getHours()) + ":" + pad(dateObj.getMinutes()) + ":" + pad(dateObj.getSeconds());
  }}

  function captureOpenDetails(rootEl) {{
    var openMap = Object.create(null);
    if (!rootEl || !rootEl.querySelectorAll) return openMap;
    var nodes = rootEl.querySelectorAll("details[data-detail-key]");
    for (var i = 0; i < nodes.length; i++) {{
      var node = nodes[i];
      var key = node.getAttribute ? node.getAttribute("data-detail-key") : "";
      if (key && (node.open || (node.hasAttribute && node.hasAttribute("open")))) {{
        openMap[key] = true;
      }}
    }}
    return openMap;
  }}

  function toSafeFileHref(rawPath) {{
    var s = String(rawPath || "").trim();
    if (!s) return "";
    if (/^https?:\\/\\//i.test(s)) return s;
    if (/^file:\\/\\//i.test(s)) return s;
    if (/^[A-Za-z]:[\\\\\\/]/.test(s)) {{
      return "file:///" + encodeURI(s.replace(/\\\\/g, "/"));
    }}
    if (s.charAt(0) === "/") {{
      return "file://" + encodeURI(s);
    }}
    return "";
  }}

  function shortDisplayPath(rawPath) {{
    var s = String(rawPath || "");
    var parts = s.split(/[\\\\\\/]/).filter(Boolean);
    return parts.slice(-2).join("/") || s;
  }}

  function cleanButtonLabel(raw) {{
    return String(raw || "")
      .replace(/^按钮[：:]\s*/, "")
      .replace(/[，,]\s*键盘快捷键为.*$/, "")
      .trim() || String(raw || "");
  }}

  function showToast(msg) {{
    var el = document.getElementById("toast");
    if (!el) return;
    el.textContent = msg;
    el.classList.add("show");
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(function () {{
      el.classList.remove("show");
    }}, 1800);
  }}

  function copyText(text, label) {{
    var content = String(text || "");
    if (!content) return;
    if (navigator.clipboard && navigator.clipboard.writeText) {{
      navigator.clipboard.writeText(content).then(function () {{
        showToast("已复制" + (label || "内容"));
      }}).catch(function () {{
        fallbackCopy(content, label);
      }});
    }} else {{
      fallbackCopy(content, label);
    }}
  }}

  function fallbackCopy(content, label) {{
    try {{
      var ta = document.createElement("textarea");
      ta.value = content;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      document.body.removeChild(ta);
      showToast("已复制" + (label || "内容"));
    }} catch (_e) {{
      showToast("复制失败，请手动选中复制");
    }}
  }}

  function applyTheme(theme) {{
    var t = theme === "light" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", t);
    var meta = document.querySelector && document.querySelector('meta[name="color-scheme"]');
    if (meta) meta.setAttribute("content", t);
    var btn = document.getElementById("btn-theme");
    if (btn) {{
      btn.textContent = t === "dark" ? "浅色" : "深色";
    }}
    try {{
      localStorage.setItem("gdd-dashboard-theme", t);
    }} catch (_e) {{}}
  }}

  function initTheme() {{
    var saved = "dark";
    try {{
      var v = localStorage.getItem("gdd-dashboard-theme");
      if (v === "light" || v === "dark") saved = v;
    }} catch (_e) {{}}
    applyTheme(saved);
  }}

  function renderApprovals(approvals) {{
    var section = document.getElementById("approval-section");
    var listEl = document.getElementById("approval-list");
    var countBadge = document.getElementById("approval-count-badge");
    if (!section || !listEl || !countBadge) return;

    var items = approvals || [];
    if (items.length === 0) {{
      section.classList.add("hidden");
      if (lastApprovalsSig !== "") {{
        listEl.innerHTML = "";
        lastApprovalsSig = "";
      }}
      return;
    }}

    section.classList.remove("hidden");
    countBadge.textContent = items.length + " 项待处理";

    var sig = JSON.stringify(items);
    if (sig === lastApprovalsSig) {{
      return;
    }}
    var openKeys = captureOpenDetails(listEl);
    lastApprovalsSig = sig;

    listEl.innerHTML = items.map(function (item, idx) {{
      var scopeLabel = item.slot_id ? fmtSlotName(item.slot_id) : "独立派单";
      var cleanBtns = (item.approval_buttons || []).map(cleanButtonLabel).filter(Boolean);
      var btnHint = cleanBtns.length
        ? '<div class="approval-actions-hint"><span>可选操作：</span>' + cleanBtns.map(function (b) {{
            return '<span class="tag tag-warn">' + esc(b) + "</span>";
          }}).join("") + "</div>"
        : "";
      var detailParts = [];
      if (item.folder) detailParts.push('<div>挂载目录：<span class="mono">' + esc(item.folder) + "</span></div>");
      if (item.job_id) detailParts.push('<div>批次编号：<span class="mono">' + esc(item.job_id) + "</span></div>");
      if (item.conv_id) detailParts.push('<div>对话编号：<span class="mono">' + esc(item.conv_id) + "</span></div>");
      if (item.resume_command) {{
        detailParts.push(
          '<div class="cmd-line"><span>恢复命令：</span><code class="cmd-code">' + esc(item.resume_command) + "</code></div>"
        );
      }}
      var detailKey = "approval:" + String(item.job_id || item.task_id || idx) + ":" + String(item.conv_id || "");
      var openAttr = openKeys[detailKey] ? " open" : "";

      return (
        '<div class="approval-item">' +
          '<div class="approval-row">' +
            '<div class="approval-title-group">' +
              '<span class="approval-title">' + esc(item.title || item.task_id) + "</span>" +
              '<span class="tag tag-warn">' + esc(scopeLabel) + "</span>" +
            "</div>" +
            (item.resume_command
              ? '<button type="button" class="btn btn-outline btn-sm" data-copy="' + esc(item.resume_command) + '" data-copy-label="恢复命令">复制恢复命令</button>'
              : "") +
          "</div>" +
          '<p class="approval-msg">' + esc(item.approval_prompt) + "</p>" +
          btnHint +
          (detailParts.length
            ? '<details class="disclosure" data-detail-key="' + esc(detailKey) + '"' + openAttr + '><summary>查看目录与技术编号</summary><div class="disclosure-body">' + detailParts.join("") + "</div></details>"
            : "") +
        "</div>"
      );
    }}).join("");
  }}

  function renderSlots(slotsData) {{
    var grid = document.getElementById("slot-grid");
    var summaryEl = document.getElementById("slots-summary-text");
    if (!grid || !summaryEl) return;

    var items = (slotsData && slotsData.items) || [];
    var s = (slotsData && slotsData.summary) || {{}};
    var parts = [];
    if (s.leased) parts.push("运行中 " + s.leased);
    parts.push("空闲 " + (s.idle != null ? s.idle : 0));
    if (s.harvested) parts.push("待回收 " + s.harvested);
    if (s.dirty) parts.push("待清理 " + s.dirty);
    summaryEl.textContent = parts.join(" · ");

    var nowEpoch = Date.now() / 1000;
    grid.innerHTML = items.map(function (slot) {{
      var stMeta = mapGet(SLOT_STATUS_MAP, slot.status) || {{ label: "未知状态 " + slot.status, dot: "", textCls: "", cardCls: "" }};
      var isIdle = slot.status === "idle" && !slot.task_title && !slot.task_id;
      var slotHeading = fmtSlotName(slot.slot_id);

      if (isIdle) {{
        return (
          '<article class="slot-card">' +
            '<div class="slot-top">' +
              '<span class="slot-name">' + esc(slotHeading) + "</span>" +
              '<span class="status-inline ' + stMeta.textCls + '"><span class="dot ' + stMeta.dot + '" aria-hidden="true"></span>' + esc(stMeta.label) + "</span>" +
            "</div>" +
            '<div class="slot-idle-hint">随时可接单</div>' +
          "</article>"
        );
      }}

      var modeMapped = slot.mode ? mapGet(SLOT_MODE_MAP, slot.mode) : undefined;
      var modeLabel = modeMapped || (slot.mode ? ("模式 " + slot.mode) : "");
      var stratMapped = slot.git_strategy ? mapGet(GIT_STRATEGY_MAP, slot.git_strategy) : undefined;
      var modeLine = modeLabel + (stratMapped ? (" · " + stratMapped) : "");
      var taskDisplay = slot.task_title || slot.task_id || "运行中任务";
      var elapsed = null;
      if ((slot.status === "leased" || slot.status === "harvested") && slot.acquired_epoch) {{
        elapsed = Math.max(0, Math.floor(nowEpoch - Number(slot.acquired_epoch)));
      }} else if (slot.elapsed_sec != null) {{
        elapsed = Number(slot.elapsed_sec);
      }}
      var timerAttr = (slot.status === "leased" || slot.status === "harvested") && slot.acquired_epoch
        ? ' data-acquired-epoch="' + esc(slot.acquired_epoch) + '"'
        : "";

      var extraBits = [];
      if (slot.branch) extraBits.push("分支 " + slot.branch);
      if (slot.conv_id) extraBits.push("对话编号 " + slot.conv_id);
      var extraText = extraBits.join(" · ");

      return (
        '<article class="slot-card ' + stMeta.cardCls + '">' +
          '<div class="slot-top">' +
            '<span class="slot-name">' + esc(slotHeading) + "</span>" +
            '<span class="status-inline ' + stMeta.textCls + '"><span class="dot ' + stMeta.dot + '" aria-hidden="true"></span>' + esc(stMeta.label) + "</span>" +
          "</div>" +
          '<div class="slot-task">' + esc(taskDisplay) + "</div>" +
          (extraText ? '<div class="slot-extra mono" title="' + esc(extraText) + '">' + esc(extraText) + "</div>" : "") +
          '<div class="slot-foot">' +
            "<span>" + esc(modeLine || "执行中") + "</span>" +
            '<span class="slot-timer"' + timerAttr + ">" + esc(fmtDuration(elapsed)) + "</span>" +
          "</div>" +
        "</article>"
      );
    }}).join("");
  }}

  function renderEngines(engines, stateRoot, slotsRoot) {{
    var rootEl = document.getElementById("state-root-text");
    if (rootEl) {{
      rootEl.innerHTML =
        '<div>状态目录：<span class="mono">' + esc(stateRoot || "--") + "</span></div>" +
        (slotsRoot ? '<div style="margin-top:4px;">槽位目录：<span class="mono">' + esc(slotsRoot) + "</span></div>" : "");
    }}

    var desk = (engines && engines.desktop) || {{}};
    var activeSlots = desk.active_slots != null ? desk.active_slots : 0;
    var totalSlots = desk.total_slots != null ? desk.total_slots : 4;
    var idleSlots = desk.idle_slots != null ? desk.idle_slots : 0;
    var concCap = desk.concurrency_cap != null ? desk.concurrency_cap : 2;
    var maxConc = desk.max_concurrency != null ? desk.max_concurrency : 4;
    var staggerSec = desk.stagger_sec != null ? desk.stagger_sec : 12;
    var rawUtil = Number(desk.utilization_pct);
    var utilPct = isFinite(rawUtil) ? Math.max(0, Math.min(100, rawUtil)) : 0;

    var utilBadge = document.getElementById("desktop-util-badge");
    var metricMain = document.getElementById("desktop-metric-main");
    var meterBar = document.getElementById("desktop-meter-bar");
    var meterFill = document.getElementById("desktop-meter-fill");
    var deskKpi = document.getElementById("desktop-kpi-row");

    if (utilBadge) utilBadge.textContent = "占用 " + utilPct.toFixed(0) + "%";
    if (metricMain) {{
      metricMain.innerHTML =
        '<span class="big-num">' + esc(activeSlots) + " / " + esc(totalSlots) + "</span>" +
        '<span class="big-unit">运行中</span>';
    }}
    if (meterBar) meterBar.setAttribute("aria-valuenow", String(Math.round(utilPct)));
    if (meterFill) meterFill.style.width = utilPct + "%";
    if (deskKpi) {{
      deskKpi.innerHTML =
        "<span>并发上限 <strong>" + esc(concCap) + " / " + esc(maxConc) + "</strong></span>" +
        '<span class="meta-sep">·</span>' +
        "<span>错峰间隔 <strong>" + esc(staggerSec) + "s</strong></span>" +
        '<span class="meta-sep">·</span>' +
        "<span>空闲 <strong>" + esc(idleSlots) + "</strong></span>";
    }}

    var api = (engines && engines.api_pool) || {{}};
    var st = api.status || {{}};
    var usage = api.usage_7d || {{}};
    var authBadge = document.getElementById("api-auth-badge");
    var apiKpi = document.getElementById("api-kpi-row");
    var apiMeta = document.getElementById("api-meta-list");
    var setupNote = document.getElementById("api-setup-note");

    if (authBadge) {{
      if (st.authenticated) {{
        authBadge.className = "status-inline ok";
        authBadge.innerHTML = '<span class="dot dot-ok" aria-hidden="true"></span>已就绪';
      }} else if (st.installed === false) {{
        authBadge.className = "status-inline err";
        authBadge.innerHTML = '<span class="dot dot-err" aria-hidden="true"></span>未安装';
      }} else {{
        authBadge.className = "status-inline";
        authBadge.innerHTML = '<span class="dot" aria-hidden="true"></span>未启用';
      }}
    }}

    if (apiKpi) {{
      if (st.authenticated) {{
        var avgDur = usage.avg_duration_sec != null ? usage.avg_duration_sec : 0;
        var ratePct = usage.success_rate_pct != null ? Number(usage.success_rate_pct).toFixed(1) : "0.0";
        apiKpi.innerHTML =
          '<div class="big-metric">' +
            '<span class="big-num">' + esc(fmtNumber(usage.total_calls)) + "</span>" +
            '<span class="big-unit">近 7 天调用</span>' +
          "</div>" +
          '<div class="meta-line" style="margin-top:8px;">' +
            "<span>成功率 <strong>" + esc(ratePct) + "%</strong></span>" +
            '<span class="meta-sep">·</span>' +
            "<span>令牌 <strong>" + esc(fmtNumber(usage.total_tokens)) + "</strong></span>" +
            '<span class="meta-sep">·</span>' +
            "<span>平均 <strong>" + esc(avgDur) + "s</strong></span>" +
          "</div>";
      }} else {{
        apiKpi.innerHTML =
          '<div class="big-metric"><span class="big-num big-num-quiet">按需启用</span></div>' +
          '<div class="meta-line" style="margin-top:6px;">未配置密钥前，所有任务自动走桌面端四工位。</div>';
      }}
    }}

    if (setupNote) {{
      if (!st.authenticated) {{
        setupNote.classList.remove("hidden");
        var setupHintText = String(st.setup_hint || "在 Google AI Studio 创建密钥后，于终端执行配置命令即可启用。");
        var setupSig = "unauth:" + setupHintText;
        if (setupSig !== lastApiSetupSig) {{
          var openSetup = captureOpenDetails(setupNote);
          var setupOpenAttr = openSetup["api-setup"] ? " open" : "";
          lastApiSetupSig = setupSig;
          setupNote.innerHTML =
            '<details class="disclosure" data-detail-key="api-setup"' + setupOpenAttr + ">" +
              "<summary>如何启用官方接口池 (gemini-api)</summary>" +
              '<div class="disclosure-body">' +
                "<div>" + esc(setupHintText) + "</div>" +
                '<div class="cmd-line"><code class="cmd-code">gemini-api configure</code><button type="button" class="btn btn-outline btn-sm" data-copy="gemini-api configure" data-copy-label="接口配置命令">复制命令</button></div>' +
              "</div>" +
            "</details>";
        }}
      }} else {{
        setupNote.classList.add("hidden");
        if (lastApiSetupSig !== "auth") {{
          setupNote.innerHTML = "";
          lastApiSetupSig = "auth";
        }}
      }}
    }}

    if (apiMeta) {{
      var rawAuthSrc = String(st.auth_source || "unset");
      var authSrcLabel = mapGet(AUTH_SOURCE_MAP, rawAuthSrc) || ("外部凭据 " + rawAuthSrc);
      apiMeta.innerHTML =
        '<div>默认接口模型：<span class="mono">' + esc(st.default_model || "gemini-4-hydrogen") + "</span></div>" +
        '<div style="margin-top:4px;">接口凭据来源：' + esc(authSrcLabel) + "</div>";
    }}
  }}

  function renderFactoryTable(factory) {{
    var emptyCard = document.getElementById("factory-empty-card");
    var activeView = document.getElementById("factory-active-view");
    var tbody = document.getElementById("factory-tbody");
    var summaryEl = document.getElementById("factory-summary-text");
    if (!tbody || !summaryEl) return;

    var tasks = (factory && factory.tasks) || [];
    var s = (factory && factory.summary) || {{}};

    if (tasks.length === 0) {{
      summaryEl.textContent = "暂无任务";
      if (emptyCard) emptyCard.classList.remove("hidden");
      if (activeView) activeView.classList.add("hidden");
      tbody.innerHTML = "";
      return;
    }}

    if (emptyCard) emptyCard.classList.add("hidden");
    if (activeView) activeView.classList.remove("hidden");

    var sumParts = ["共 " + (s.total || tasks.length) + " 条"];
    var inFlight =
      (s.queued || 0) +
      (s.acquiring_slot || 0) +
      (s.running || 0) +
      (s.qc_running || 0) +
      (s.reworking || 0) +
      (s.archiving || 0);
    if (inFlight) sumParts.push("进行中 " + inFlight);
    if (s.needs_approval) sumParts.push("待确认 " + s.needs_approval);
    var doneCnt = (s.completed || 0) + (s.completed_qc_warn || 0);
    if (doneCnt) sumParts.push("已完成 " + doneCnt);
    if (s.failed) sumParts.push("失败 " + s.failed);
    if (s.cancelled) sumParts.push("已取消 " + s.cancelled);
    summaryEl.textContent = sumParts.join(" · ");

    var filtered = tasks.filter(function (t) {{
      if (activeFilter === "active" && !mapGet(ACTIVE_TASK_STATUSES, t.status)) return false;
      if (activeFilter === "needs_approval" && t.status !== "needs_approval") return false;
      if (activeFilter === "completed" && t.status !== "completed" && t.status !== "completed_qc_warn") return false;
      if (activeFilter === "failed" && t.status !== "failed") return false;
      if (searchQuery) {{
        var q = searchQuery.toLowerCase();
        var hay = (
          String(t.title || "") + " " +
          String(t.task_id || "") + " " +
          String(t.slot_id || "") + " " +
          String(t.branch || "") + " " +
          String(t.conv_id || "")
        ).toLowerCase();
        if (hay.indexOf(q) === -1) return false;
      }}
      return true;
    }});

    if (filtered.length === 0) {{
      tbody.innerHTML = '<tr><td colspan="5" style="text-align:center;color:var(--fg-muted);padding:24px;">没有符合当前筛选条件的任务。</td></tr>';
      return;
    }}

    tbody.innerHTML = filtered.map(function (t) {{
      var st = mapGet(TASK_STATUS_MAP, t.status) || {{ label: "未知状态 " + t.status, dot: "", cls: "" }};
      var engLabel = mapGet(ENGINE_MAP, t.engine) || ("引擎 " + t.engine);
      var qc = t.qc || {{ type: "none", state: "none" }};
      var qcTypeLabel = mapGet(QC_TYPE_MAP, qc.type) || ("质检 " + qc.type);
      var qcSt = mapGet(QC_STATE_MAP, qc.state) || {{ label: "待检测", cls: "" }};
      var reworkCount = t.rework_count != null ? t.rework_count : 0;
      var maxRework = t.max_rework != null ? t.max_rework : 1;
      var reworkText = String(reworkCount) + "/" + String(maxRework);

      var linksHtml = "";
      if (t.preview_url && /^https?:\\/\\//i.test(t.preview_url)) {{
        linksHtml +=
          '<div class="deliverable-item">' +
            '<a class="path-link" href="' + esc(t.preview_url) + '" target="_blank" rel="noopener noreferrer">打开预览页</a>' +
          "</div>";
      }}
      var delivs = t.deliverables || [];
      delivs.forEach(function (p) {{
        var href = toSafeFileHref(p);
        var shortName = shortDisplayPath(p);
        linksHtml +=
          '<div class="deliverable-item">' +
            (href ? '<a class="path-link" href="' + esc(href) + '" title="' + esc(p) + '">' + esc(shortName) + "</a>" : '<span class="mono">' + esc(shortName) + "</span>") +
            '<button type="button" class="btn btn-outline btn-sm" data-copy="' + esc(p) + '" data-copy-label="路径">复制</button>' +
          "</div>";
      }});
      if (!linksHtml) {{
        linksHtml = '<span class="sub-dim">暂无成果</span>';
      }}

      var slotModelParts = [];
      if (t.slot_id) slotModelParts.push(fmtSlotName(t.slot_id));
      if (t.model) slotModelParts.push(String(t.model));

      var metaLines = '<div class="sub-dim mono">单号 ' + esc(t.task_id) + "</div>";
      if (t.conv_id) metaLines += '<div class="sub-dim mono">对话编号 ' + esc(t.conv_id) + "</div>";
      if (t.error) metaLines += '<div class="sub-meta" style="color: var(--err);">异常：' + esc(t.error) + "</div>";

      var branchLine = t.branch
        ? '<div class="sub-dim mono">分支 ' + esc(t.branch) + "</div>"
        : "";

      return (
        "<tr>" +
          "<td>" +
            '<div class="task-title">' + esc(t.title) + "</div>" +
            metaLines +
          "</td>" +
          '<td><span class="status-inline ' + st.cls + '"><span class="dot ' + st.dot + '" aria-hidden="true"></span>' + esc(st.label) + "</span></td>" +
          "<td>" +
            "<div>" + esc(engLabel) + "</div>" +
            (slotModelParts.length ? '<div class="sub-meta">' + esc(slotModelParts.join(" · ")) + "</div>" : "") +
            branchLine +
          "</td>" +
          "<td>" +
            '<div class="status-inline ' + qcSt.cls + '">' + esc(qcTypeLabel) + " · " + esc(qcSt.label) + "</div>" +
            '<div class="sub-dim mono">返工 ' + esc(reworkText) + (qc.summary ? (" · " + esc(qc.summary)) : "") + "</div>" +
          "</td>" +
          '<td><div class="deliverable-list">' + linksHtml + "</div></td>" +
        "</tr>"
      );
    }}).join("");
  }}

  function renderAll(data) {{
    state = data;
    var errSec = document.getElementById("fetch-error-section");
    if (errSec) errSec.classList.add("hidden");

    renderApprovals(data.approvals || []);
    renderSlots(data.slots || {{}});
    renderEngines(data.engines || {{}}, data.state_root || "", data.slots_root || "");
    renderFactoryTable(data.factory || {{}});

    var clockEl = document.getElementById("last-updated-clock");
    if (clockEl) {{
      clockEl.textContent = fmtClock(new Date());
    }}
    updatePollIndicator(false);
  }}

  function updatePollIndicator(hasError) {{
    var dot = document.getElementById("poll-dot");
    var txt = document.getElementById("poll-status-text");
    var btn = document.getElementById("btn-toggle-poll");
    if (!dot || !txt || !btn) return;
    dot.className = "dot " + (hasError ? "dot-err" : (pollPaused ? "dot-warn" : "dot-ok"));
    txt.textContent = hasError ? "刷新异常" : (pollPaused ? "已暂停" : "实时刷新");
    btn.textContent = pollPaused ? "继续" : "暂停";
  }}

  function fetchState() {{
    var url = "./state.json?t=" + Date.now();
    return fetch(url, {{ cache: "no-store" }})
      .then(function (resp) {{
        if (!resp.ok) {{
          throw new Error("HTTP " + resp.status);
        }}
        return resp.json();
      }})
      .then(function (data) {{
        renderAll(data);
      }})
      .catch(function (err) {{
        var errSec = document.getElementById("fetch-error-section");
        var errTxt = document.getElementById("fetch-error-text");
        if (errSec && errTxt) {{
          errSec.classList.remove("hidden");
          errTxt.textContent = "读取状态文件失败：" + (err && err.message ? err.message : String(err));
        }}
        updatePollIndicator(true);
      }});
  }}

  function tickSlotTimers() {{
    var nodes = document.querySelectorAll(".slot-timer[data-acquired-epoch]");
    if (!nodes || nodes.length === 0) return;
    var nowEpoch = Date.now() / 1000;
    for (var i = 0; i < nodes.length; i++) {{
      var ep = Number(nodes[i].getAttribute("data-acquired-epoch"));
      if (isFinite(ep) && ep > 0) {{
        nodes[i].textContent = fmtDuration(Math.max(0, Math.floor(nowEpoch - ep)));
      }}
    }}
  }}

  function startPolling() {{
    if (pollTimer) clearInterval(pollTimer);
    pollTimer = setInterval(function () {{
      if (!pollPaused) {{
        fetchState();
      }}
    }}, POLL_INTERVAL_MS);
  }}

  document.addEventListener("click", function (ev) {{
    var target = ev.target;
    if (!target || !target.getAttribute) return;

    var copyVal = target.getAttribute("data-copy");
    if (copyVal !== null) {{
      copyText(copyVal, target.getAttribute("data-copy-label") || "内容");
      return;
    }}

    var filterVal = target.getAttribute("data-filter");
    if (filterVal !== null) {{
      activeFilter = filterVal;
      var pills = document.querySelectorAll("#queue-filters .pill-btn");
      for (var i = 0; i < pills.length; i++) {{
        pills[i].classList.toggle("active", pills[i].getAttribute("data-filter") === activeFilter);
      }}
      if (state) renderFactoryTable(state.factory || {{}});
    }}
  }});

  var toggleBtn = document.getElementById("btn-toggle-poll");
  if (toggleBtn) {{
    toggleBtn.addEventListener("click", function () {{
      pollPaused = !pollPaused;
      updatePollIndicator(false);
      if (!pollPaused) fetchState();
    }});
  }}

  var refreshBtn = document.getElementById("btn-refresh");
  if (refreshBtn) {{
    refreshBtn.addEventListener("click", function () {{
      fetchState();
    }});
  }}

  var themeBtn = document.getElementById("btn-theme");
  if (themeBtn) {{
    themeBtn.addEventListener("click", function () {{
      var cur = document.documentElement.getAttribute("data-theme") || "dark";
      applyTheme(cur === "dark" ? "light" : "dark");
    }});
  }}

  var searchEl = document.getElementById("queue-search");
  if (searchEl) {{
    searchEl.addEventListener("input", function () {{
      searchQuery = String(searchEl.value || "").trim();
      if (state) renderFactoryTable(state.factory || {{}});
    }});
  }}

  initTheme();
  fetchState();
  startPolling();
  setInterval(tickSlotTimers, 1000);
}})();
</script>
</body>
</html>
"""

def refresh_state(
    dashboard_dir: Path | str | None = None,
    slots_root: Path | str | None = None,
    *,
    state_root: Path | str | None = None,
    check_api: bool = True,
    api_status_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Atomically write `state.json` into the dashboard directory."""
    out_dir = get_dashboard_dir(dashboard_dir, state_root=state_root)
    out_dir.mkdir(mode=0o755, parents=True, exist_ok=True)
    state_data = collect_state(
        slots_root=slots_root,
        state_root=state_root,
        check_api=check_api,
        api_status_override=api_status_override,
    )
    state_path = out_dir / "state.json"
    _atomic_write_json(state_path, state_data)
    return {
        "ok": True,
        "dashboard_dir": str(out_dir),
        "state_path": str(state_path),
        "generated_at": state_data["generated_at"],
        "approvals_count": len(state_data["approvals"]),
        "state": state_data,
    }


def render_dashboard(
    dashboard_dir: Path | str | None = None,
    slots_root: Path | str | None = None,
    *,
    state_root: Path | str | None = None,
    title: str = DEFAULT_DASHBOARD_TITLE,
    check_api: bool = True,
    api_status_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Atomically write self-contained `index.html` and `state.json` into `dashboard_dir`."""
    out_dir = get_dashboard_dir(dashboard_dir, state_root=state_root)
    out_dir.mkdir(mode=0o755, parents=True, exist_ok=True)

    html_path = out_dir / "index.html"
    state_path = out_dir / "state.json"

    html_content = build_dashboard_html(title=title)
    _atomic_write_text(html_path, html_content)

    state_data = collect_state(
        slots_root=slots_root,
        state_root=state_root,
        check_api=check_api,
        api_status_override=api_status_override,
    )
    _atomic_write_json(state_path, state_data)

    return {
        "ok": True,
        "title": title,
        "dashboard_dir": str(out_dir),
        "html_path": str(html_path),
        "state_path": str(state_path),
        "generated_at": state_data["generated_at"],
        "approvals_count": len(state_data["approvals"]),
        "state": state_data,
    }


def _probe_local_http(url: str, timeout_sec: float = 5.0) -> dict[str, Any]:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(url, method="GET")
    try:
        with opener.open(req, timeout=timeout_sec) as resp:
            body = resp.read(2048)
            return {
                "ok": resp.status == 200,
                "status": int(resp.status),
                "preview_source": resp.headers.get("X-Preview-Source"),
                "cache_control": resp.headers.get("Cache-Control"),
                "content_type": resp.headers.get("Content-Type"),
                "sample_bytes": len(body),
            }
    except urllib.error.HTTPError as exc:
        return {"ok": False, "status": int(exc.code), "error": str(exc)}
    except Exception as exc:
        return {"ok": False, "status": None, "error": str(exc)}


def resolve_preview_bin(preview_bin: str | None = None) -> str:
    if preview_bin and str(preview_bin).strip():
        raw = str(preview_bin).strip()
        if "/" not in raw and "\\" not in raw and not raw.startswith("~"):
            hit = shutil.which(raw)
            if hit:
                return hit
        return str(Path(raw).expanduser())
    env_bin = os.environ.get("AGY_HTML_PREVIEW_BIN", "").strip()
    if env_bin:
        if "/" not in env_bin and "\\" not in env_bin and not env_bin.startswith("~"):
            hit = shutil.which(env_bin)
            if hit:
                return hit
        return str(Path(env_bin).expanduser())
    if DEFAULT_PREVIEW_BIN.is_file():
        return str(DEFAULT_PREVIEW_BIN)
    which_hit = shutil.which("agy-html-preview")
    if which_hit:
        return which_hit
    return str(DEFAULT_PREVIEW_BIN)


def mount_dashboard(
    alias: str = DEFAULT_DASHBOARD_ALIAS,
    title: str = DEFAULT_DASHBOARD_TITLE,
    *,
    dashboard_dir: Path | str | None = None,
    slots_root: Path | str | None = None,
    state_root: Path | str | None = None,
    preview_bin: str | None = None,
    port: int | None = None,
    check_api: bool = True,
) -> dict[str, Any]:
    """Render dashboard files and optionally mount via `agy-html-preview` (graceful degradation if absent)."""
    rendered = render_dashboard(
        dashboard_dir=dashboard_dir,
        slots_root=slots_root,
        state_root=state_root,
        title=title,
        check_api=check_api,
    )
    html_path = Path(rendered["html_path"])
    state_path = Path(rendered["state_path"])
    clean_alias = str(alias or DEFAULT_DASHBOARD_ALIAS).strip().strip("/")
    effective_port = int(port) if port is not None else get_default_preview_port()
    resolved_preview = resolve_preview_bin(preview_bin)

    py_cmd = "python" if IS_WINDOWS else "python3"
    fallback_cmd = f'{py_cmd} -m http.server --directory "{rendered["dashboard_dir"]}" {effective_port}'
    fallback_url = f"http://127.0.0.1:{effective_port}/index.html"
    fallback_hint = (
        "未安装可选本地预览工具 agy-html-preview，已生成静态看板文件；"
        f"因浏览器禁止 file:// 读取 state.json，可运行 {fallback_cmd} 后访问 {fallback_url}"
    )

    if not Path(resolved_preview).is_file():
        return {
            "ok": True,
            "mounted": False,
            "degraded": True,
            "alias": clean_alias,
            "title": title,
            "port": effective_port,
            "dashboard_dir": rendered["dashboard_dir"],
            "html_path": str(html_path),
            "state_path": str(state_path),
            "fallback_command": fallback_cmd,
            "fallback_url": fallback_url,
            "hint": fallback_hint,
        }

    argv = [
        resolved_preview,
        "mount",
        str(html_path),
        "--alias",
        clean_alias,
        "--title",
        title,
        "--port",
        str(effective_port),
    ]
    try:
        proc = subprocess.run(
            argv,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            creationflags=_subprocess_creationflags(),
            timeout=20.0,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return {
            "ok": False,
            "mounted": False,
            "degraded": False,
            "alias": clean_alias,
            "title": title,
            "port": effective_port,
            "dashboard_dir": rendered["dashboard_dir"],
            "html_path": str(html_path),
            "state_path": str(state_path),
            "fallback_command": fallback_cmd,
            "fallback_url": fallback_url,
            "hint": fallback_hint,
            "error": f"执行可选预览工具 agy-html-preview mount 超时 (20.0s): {resolved_preview}",
        }
    except OSError as exc:
        return {
            "ok": False,
            "mounted": False,
            "degraded": False,
            "alias": clean_alias,
            "title": title,
            "port": effective_port,
            "dashboard_dir": rendered["dashboard_dir"],
            "html_path": str(html_path),
            "state_path": str(state_path),
            "fallback_command": fallback_cmd,
            "fallback_url": fallback_url,
            "hint": fallback_hint,
            "error": f"调用可选预览工具 agy-html-preview 失败: {exc}",
        }

    if proc.returncode != 0:
        return {
            "ok": False,
            "mounted": False,
            "degraded": False,
            "alias": clean_alias,
            "title": title,
            "port": effective_port,
            "dashboard_dir": rendered["dashboard_dir"],
            "html_path": str(html_path),
            "state_path": str(state_path),
            "fallback_command": fallback_cmd,
            "fallback_url": fallback_url,
            "hint": fallback_hint,
            "error": (proc.stderr or proc.stdout or f"agy-html-preview mount 失败 (exit={proc.returncode})").strip(),
        }

    quoted_alias = urllib.parse.quote(clean_alias)
    index_url = f"http://127.0.0.1:{effective_port}/{quoted_alias}/index.html"
    state_url = f"http://127.0.0.1:{effective_port}/{quoted_alias}/state.json"

    probe_index = _probe_local_http(index_url)
    probe_state = _probe_local_http(state_url)
    both_ok = bool(probe_index.get("ok") and probe_state.get("ok"))

    result: dict[str, Any] = {
        "ok": both_ok,
        "mounted": both_ok,
        "degraded": False,
        "alias": clean_alias,
        "title": title,
        "port": effective_port,
        "dashboard_dir": rendered["dashboard_dir"],
        "html_path": str(html_path),
        "state_path": str(state_path),
        "url": index_url,
        "state_url": state_url,
        "http_checks": {
            "index_html": probe_index,
            "state_json": probe_state,
        },
        "preview_source": probe_state.get("preview_source") or probe_index.get("preview_source"),
        "cache_control": probe_state.get("cache_control") or probe_index.get("cache_control"),
    }
    if not both_ok:
        result["error"] = "看板文件已渲染，但本地预览服务 HTTP 200 校验未通过"
        result["fallback_command"] = fallback_cmd
        result["fallback_url"] = fallback_url
    return result


def get_dashboard_status(
    alias: str = DEFAULT_DASHBOARD_ALIAS,
    *,
    dashboard_dir: Path | str | None = None,
    state_root: Path | str | None = None,
    port: int | None = None,
) -> dict[str, Any]:
    out_dir = get_dashboard_dir(dashboard_dir, state_root=state_root)
    html_path = out_dir / "index.html"
    state_path = out_dir / "state.json"
    clean_alias = str(alias or DEFAULT_DASHBOARD_ALIAS).strip().strip("/")
    effective_port = int(port) if port is not None else get_default_preview_port()
    quoted_alias = urllib.parse.quote(clean_alias)
    index_url = f"http://127.0.0.1:{effective_port}/{quoted_alias}/index.html"
    state_url = f"http://127.0.0.1:{effective_port}/{quoted_alias}/state.json"

    probe_index = _probe_local_http(index_url, timeout_sec=2.0)
    probe_state = _probe_local_http(state_url, timeout_sec=2.0)

    state_meta = _read_json_safe(state_path)
    return {
        "ok": True,
        "alias": clean_alias,
        "port": effective_port,
        "dashboard_dir": str(out_dir),
        "html_exists": html_path.is_file(),
        "state_exists": state_path.is_file(),
        "state_generated_at": state_meta.get("generated_at") if isinstance(state_meta, dict) else None,
        "url": index_url,
        "state_url": state_url,
        "mounted_and_reachable": bool(probe_index.get("ok") and probe_state.get("ok")),
        "http_checks": {
            "index_html": probe_index,
            "state_json": probe_state,
        },
    }


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Gemini 四槽位自治工坊静态看板渲染与可选本地预览挂载工具"
    )
    sub = parser.add_subparsers(dest="subcmd", required=True)

    p_render = sub.add_parser("render", help="渲染 index.html 并原子刷新 state.json")
    p_render.add_argument("--dashboard-dir", default=None)
    p_render.add_argument("--slots-root", default=None)
    p_render.add_argument("--state-root", default=None)
    p_render.add_argument("--title", default=DEFAULT_DASHBOARD_TITLE)
    p_render.add_argument("--skip-api-check", action="store_true")

    p_refresh = sub.add_parser("refresh", help="仅原子刷新 state.json")
    p_refresh.add_argument("--dashboard-dir", default=None)
    p_refresh.add_argument("--slots-root", default=None)
    p_refresh.add_argument("--state-root", default=None)
    p_refresh.add_argument("--skip-api-check", action="store_true")

    p_mount = sub.add_parser("mount", help="渲染并可选挂载至本机预览服务（默认端口 18890，未安装时优雅降级）")
    p_mount.add_argument("--alias", default=DEFAULT_DASHBOARD_ALIAS)
    p_mount.add_argument("--title", default=DEFAULT_DASHBOARD_TITLE)
    p_mount.add_argument("--dashboard-dir", default=None)
    p_mount.add_argument("--slots-root", default=None)
    p_mount.add_argument("--state-root", default=None)
    p_mount.add_argument("--port", type=int, default=None)
    p_mount.add_argument("--skip-api-check", action="store_true")

    p_status = sub.add_parser("status", help="查看静态看板文件与可选本地预览服务可达性")
    p_status.add_argument("--alias", default=DEFAULT_DASHBOARD_ALIAS)
    p_status.add_argument("--dashboard-dir", default=None)
    p_status.add_argument("--state-root", default=None)
    p_status.add_argument("--port", type=int, default=None)
    return parser


def main(argv: list[str] | None = None) -> int:
    _configure_windows_stdio()
    parser = _build_arg_parser()
    args = parser.parse_args(argv)
    try:
        if args.subcmd == "render":
            res = render_dashboard(
                dashboard_dir=args.dashboard_dir,
                slots_root=args.slots_root,
                state_root=args.state_root,
                title=args.title,
                check_api=not args.skip_api_check,
            )
            out = {k: v for k, v in res.items() if k != "state"}
            print(json.dumps(out, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1

        if args.subcmd == "refresh":
            res = refresh_state(
                dashboard_dir=args.dashboard_dir,
                slots_root=args.slots_root,
                state_root=args.state_root,
                check_api=not args.skip_api_check,
            )
            out = {k: v for k, v in res.items() if k != "state"}
            print(json.dumps(out, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1

        if args.subcmd == "mount":
            res = mount_dashboard(
                alias=args.alias,
                title=args.title,
                dashboard_dir=args.dashboard_dir,
                slots_root=args.slots_root,
                state_root=args.state_root,
                port=args.port,
                check_api=not args.skip_api_check,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1

        if args.subcmd == "status":
            res = get_dashboard_status(
                alias=args.alias,
                dashboard_dir=args.dashboard_dir,
                state_root=args.state_root,
                port=args.port,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
