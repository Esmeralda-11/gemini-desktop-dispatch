#!/usr/bin/env python3
"""
Persistent 4-slot workspace manager (M1) for `gemini-desktop-dispatch`.

Manages persistent internal-APFS slot directories (`~/gemini-slots/slot-1..4` by default,
configurable via `GEMINI_SLOTS_ROOT`) with atomic lease locking in `STATE_ROOT/slots/`
(`slots.lock` + `registry.json`, completely isolated from `ui.lock`).

Supports two workspace modes per slot:
1. `git` mode (`slot-<k>/workspace/`):
   - `git_strategy="worktree"` (default): isolated branch `gdd/slot-<k>-<lease_id>` via `git worktree add`.
   - `git_strategy="clone"`: sandbox-isolated fallback with self-contained `.git` inside `slot-<k>/workspace/`
     whose harvested branch is fetched back into `source_repo` without modifying `main`.
2. `pack` mode (`slot-<k>/pack/`):
   - `BRIEF.md`, `inputs/` (validated via `dispatcher._is_sensitive_path`), `outputs/`, and atomic `STATUS.json`
     (`schema: "gdd-slot-pack/v1"`).

Critical macOS invariant: NEVER delete or rename `slot-<k>/` itself — only its children — so the
directory inode and Gemini.app security-scoped bookmark authorization remain valid across leases.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from typing import Any

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import dispatcher  # noqa: E402

IS_WINDOWS = dispatcher.IS_WINDOWS
IS_MACOS = dispatcher.IS_MACOS

if IS_WINDOWS:
    import msvcrt
else:
    import fcntl

SLOT_REGISTRY_SCHEMA = "gdd-slot-registry/v1"
SLOT_PACK_SCHEMA = "gdd-slot-pack/v1"
DEFAULT_SLOT_COUNT = 4
MIN_SLOT_COUNT = 1
MAX_SLOT_COUNT = 8
DEFAULT_TTL_SEC = 3600
SLOT_ID_RE = re.compile(r"^slot-([1-9][0-9]?)$")
LEASE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,80}$")
SAFE_BRANCH_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$")
_NULL_DEVICE = "NUL" if IS_WINDOWS else "/dev/null"


def _epoch_to_iso(ts: float) -> str:
    return datetime.fromtimestamp(ts, tz=timezone.utc).astimezone().isoformat(timespec="seconds")


def get_state_root(state_root: str | Path | None = None) -> Path:
    if state_root is not None:
        return Path(state_root).expanduser().resolve()
    env_home = os.environ.get("GEMINI_DESKTOP_DISPATCH_HOME", "").strip()
    if env_home:
        return Path(env_home).expanduser().resolve()
    return dispatcher.STATE_ROOT.resolve()


def get_slots_root(slots_root: str | Path | None = None) -> Path:
    if slots_root is not None and str(slots_root).strip():
        raw = str(slots_root).strip()
    else:
        raw = os.environ.get("GEMINI_SLOTS_ROOT", "").strip() or str(Path.home() / "gemini-slots")
    validated = dispatcher.validate_mount_folder_path(raw)
    return Path(validated).resolve()


def _slots_meta_dir(state_root: Path) -> Path:
    return state_root / "slots"


def _registry_path(state_root: Path) -> Path:
    return _slots_meta_dir(state_root) / "registry.json"


def _lock_path(state_root: Path) -> Path:
    return _slots_meta_dir(state_root) / "slots.lock"


def _harvests_root(state_root: Path) -> Path:
    return _slots_meta_dir(state_root) / "harvests"


@contextlib.contextmanager
def _slots_lock(state_root: Path, timeout_sec: float = 30.0):
    meta_dir = _slots_meta_dir(state_root)
    meta_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_file = _lock_path(state_root)
    with lock_file.open("a+", encoding="utf-8") as fh:
        deadline = time.monotonic() + max(1.0, timeout_sec)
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
                    raise TimeoutError("等待槽位注册表互斥锁 (slots.lock) 超时")
                time.sleep(0.05)
        try:
            yield
        finally:
            with contextlib.suppress(OSError):
                if IS_WINDOWS:
                    fh.seek(0)
                    msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
                else:
                    fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def _remove_link_or_junction(path: Path) -> None:
    """Remove a symlink or Windows directory junction without ever descending into its target."""
    try:
        path.unlink(missing_ok=True)
        return
    except OSError as unlink_err:
        try:
            os.rmdir(path)
            return
        except FileNotFoundError:
            return
        except OSError:
            raise unlink_err


def _unlink_file_readonly_safe(path: Path) -> None:
    try:
        path.unlink(missing_ok=True)
    except OSError:
        with contextlib.suppress(OSError):
            os.chmod(path, stat.S_IWRITE | stat.S_IREAD)
        path.unlink(missing_ok=True)


def _rmtree_readonly_safe(path: Path) -> None:
    if dispatcher._is_link_or_junction(path):
        _remove_link_or_junction(path)
        return
    if not path.exists():
        return
    if path.is_file():
        _unlink_file_readonly_safe(path)
        return

    if IS_WINDOWS:
        for dirpath, dirnames, _filenames in os.walk(path, topdown=True, followlinks=False):
            dp = Path(dirpath)
            kept: list[str] = []
            for dname in dirnames:
                sub = dp / dname
                if dispatcher._is_link_or_junction(sub):
                    _remove_link_or_junction(sub)
                else:
                    kept.append(dname)
            dirnames[:] = kept

    def _handle_err(func: Any, target: str, _exc: Any) -> None:
        with contextlib.suppress(OSError):
            os.chmod(target, stat.S_IWRITE | stat.S_IREAD)
        func(target)

    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=_handle_err)
    else:
        shutil.rmtree(path, onerror=_handle_err)


def _clean_slot_children(slot_dir: Path) -> int:
    """Removes all children inside `slot_dir` WITHOUT ever deleting or renaming `slot_dir` itself."""
    slot_dir.mkdir(parents=True, exist_ok=True)
    ino_before = slot_dir.stat().st_ino
    for child in list(slot_dir.iterdir()):
        if dispatcher._is_link_or_junction(child):
            _remove_link_or_junction(child)
        elif child.is_dir():
            _rmtree_readonly_safe(child)
        else:
            _unlink_file_readonly_safe(child)
    ino_after = slot_dir.stat().st_ino
    if ino_before != ino_after:
        raise RuntimeError(f"槽位目录 inode 异常变化: {slot_dir} ({ino_before} -> {ino_after})")
    return ino_after


def _run_slot_git(
    cwd: Path,
    git_args: list[str],
    *,
    timeout_sec: float = 30.0,
    allow_local_transport: bool = False,
) -> tuple[int, str, str]:
    git_bin = shutil.which("git")
    if not git_bin:
        raise RuntimeError("未检测到 git 可执行文件，无法执行 git 模式槽位操作")
    env = os.environ.copy()
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    protocol_allow = "always" if allow_local_transport else "never"
    cmd = [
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
        f"protocol.file.allow={protocol_allow}",
        "-c",
        "filter.lfs.smudge=",
        "-c",
        "filter.lfs.process=",
        "-C",
        str(cwd),
        *git_args,
    ]
    cp = subprocess.run(
        cmd,
        text=True,
        encoding="utf-8",
        errors="replace",
        capture_output=True,
        timeout=timeout_sec,
        env=env,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if IS_WINDOWS else 0,
    )
    return cp.returncode, cp.stdout, cp.stderr


PROTECTED_BRANCH_NAMES = frozenset({"main", "master", "head"})


def _validate_branch_name(branch: str) -> str:
    cleaned = str(branch or "").strip()
    if (
        not cleaned
        or not SAFE_BRANCH_RE.fullmatch(cleaned)
        or ".." in cleaned
        or "//" in cleaned
        or "@{" in cleaned
        or cleaned.endswith("/")
        or cleaned.endswith(".")
        or cleaned.endswith(".lock")
        or cleaned.startswith("-")
        or cleaned.lower() in PROTECTED_BRANCH_NAMES
        or cleaned.lower().startswith("refs/")
    ):
        raise ValueError(f"非法的或受保护的 Git 分支名: {branch!r}")
    for seg in cleaned.split("/"):
        if not seg or seg == "." or seg.startswith(".") or seg.endswith(".lock"):
            raise ValueError(f"非法的 Git 分支路径段: {branch!r}")
    return cleaned


def _validate_base_ref(base_ref: str) -> str:
    cleaned = str(base_ref or "HEAD").strip() or "HEAD"
    if cleaned.startswith("-") or not dispatcher.GIT_REF_RE.fullmatch(cleaned):
        raise ValueError(f"非法的 Git 基准引用 base_ref: {base_ref!r}")
    return cleaned


def _slot_sort_key(slot_id: str) -> tuple[int, str]:
    m = SLOT_ID_RE.fullmatch(str(slot_id or "").strip().lower())
    return (int(m.group(1)), str(slot_id)) if m else (9999, str(slot_id))


def _validate_slot_id(slot_id: str) -> str:
    cleaned = str(slot_id or "").strip().lower()
    if not SLOT_ID_RE.fullmatch(cleaned):
        raise ValueError(f"非法的槽位编号 slot_id（期望 slot-1..slot-{MAX_SLOT_COUNT}）: {slot_id!r}")
    return cleaned


def _validate_lease_id(lease_id: str) -> str:
    cleaned = str(lease_id or "").strip()
    if not cleaned or not LEASE_ID_RE.fullmatch(cleaned):
        raise ValueError(f"非法的租约编号 lease_id: {lease_id!r}")
    return cleaned


def _safe_harvest_dir(state_root: Path, lease_id: str) -> Path:
    safe_lid = _validate_lease_id(lease_id)
    root = _harvests_root(state_root).resolve()
    cand = (root / safe_lid).resolve()
    if cand.parent != root or not dispatcher._is_subpath(cand, root):
        raise ValueError(f"安全红线拦截：harvest 目录越界 ({lease_id!r})")
    return cand


def _safe_slot_dir(slots_root: Path, slot_id: str, raw_path: str | None = None) -> Path:
    sid = _validate_slot_id(slot_id)
    root_resolved = slots_root.resolve()
    expected = (root_resolved / sid).resolve()
    dispatcher.validate_mount_folder_path(str(expected))
    if expected.parent != root_resolved or not dispatcher._is_subpath(expected, root_resolved):
        raise ValueError(f"安全红线拦截：槽位目录超出 slots_root 范围 ({expected})")
    if raw_path is not None and str(raw_path).strip():
        candidate = Path(str(raw_path).strip()).expanduser().resolve()
        if candidate != expected:
            raise ValueError(
                f"安全红线拦截：注册表中的槽位路径 ({candidate}) 与受控槽位目录 ({expected}) 不一致，已拒绝操作"
            )
    return expected


def _validate_export_dir(export_dir_raw: str | Path, *, slot_dir: Path, slots_root: Path) -> Path:
    raw = str(export_dir_raw or "").strip()
    if not raw:
        raise ValueError("export_dir 路径不能为空")
    dispatcher._check_windows_forbidden_dir(raw, action="导出")
    if dispatcher._is_sensitive_path(raw) or dispatcher.FORBIDDEN_OUTPUT_PATTERNS.search(raw):
        raise ValueError(f"安全红线拦截：禁止导出到敏感路径或系统启动/配置目录 ({raw})")
    expanded = Path(raw).expanduser()
    if dispatcher._is_link_or_junction(expanded):
        raise ValueError(f"安全红线拦截：export_dir 不能是符号链接 ({raw})")
    validated = dispatcher.validate_mount_folder_path(raw)
    exp_resolved = Path(validated).resolve()
    exp_str = str(exp_resolved)
    if dispatcher._is_sensitive_path(exp_str) or dispatcher.FORBIDDEN_OUTPUT_PATTERNS.search(exp_str):
        raise ValueError(f"安全红线拦截：禁止导出到敏感路径或系统启动/配置目录 ({exp_resolved})")
    if exp_resolved.exists() and not exp_resolved.is_dir():
        raise ValueError(f"export_dir 指向已存在的非目录路径: {exp_resolved}")
    if dispatcher._paths_overlap(exp_str, str(slot_dir)) or dispatcher._paths_overlap(exp_str, str(slots_root)):
        raise ValueError(f"安全红线拦截：export_dir ({exp_resolved}) 不得与槽位目录或槽位根目录重叠")
    return exp_resolved


def _safe_write_export_file(
    export_dir: Path,
    rel_posix: str,
    *,
    src_file: Path | None = None,
    text_content: str | None = None,
) -> Path:
    exp_root = export_dir.resolve()
    rel = str(rel_posix or "").replace("\\", "/").lstrip("/")
    posix = PurePosixPath(rel)
    if not rel or posix.is_absolute() or ".." in posix.parts:
        raise ValueError(f"非法的导出相对路径: {rel_posix!r}")
    exp_root.mkdir(parents=True, exist_ok=True)
    if dispatcher._is_link_or_junction(exp_root):
        raise ValueError(f"安全红线拦截：export_dir 为符号链接 ({exp_root})")

    cur = exp_root
    for part in posix.parts[:-1]:
        cur = cur / part
        if cur.exists() or cur.is_symlink():
            if dispatcher._is_link_or_junction(cur) or not cur.is_dir():
                raise ValueError(f"安全红线拦截：导出路径中存在符号链接或非目录项 ({cur})")
        else:
            cur.mkdir(parents=False, exist_ok=True)

    dest = cur / posix.parts[-1]
    if dest.is_symlink() or dispatcher._is_link_or_junction(dest):
        raise ValueError(f"安全红线拦截：拒绝覆盖导出目录中的符号链接目标 ({dest})")
    if dest.exists() and dest.is_dir():
        raise ValueError(f"导出目标路径是目录而非文件: {dest}")

    dest_resolved = dest.resolve()
    if not dispatcher._is_subpath(dest_resolved, exp_root):
        raise ValueError(f"安全红线拦截：导出目标越界 ({dest_resolved})")
    dispatcher.validate_output_file_path(str(dest_resolved))

    tmp = dest.with_name(f".{dest.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        if text_content is not None:
            tmp.write_text(text_content, encoding="utf-8")
        elif src_file is not None:
            shutil.copy2(src_file, tmp)
        else:
            raise ValueError("必须提供 src_file 或 text_content")
        if dest.is_symlink() or dispatcher._is_link_or_junction(dest):
            raise ValueError(f"安全红线拦截：拒绝覆盖导出目录中的符号链接目标 ({dest})")
        os.replace(tmp, dest)
    finally:
        tmp.unlink(missing_ok=True)
    return dest_resolved


def _empty_slot_record(slot_id: str, slot_path: Path) -> dict[str, Any]:
    inode = slot_path.stat().st_ino if slot_path.exists() else None
    return {
        "slot_id": slot_id,
        "path": str(slot_path),
        "inode": inode,
        "status": "idle",
        "lease_id": None,
        "mode": None,
        "git_strategy": None,
        "owner": None,
        "task_id": None,
        "source_repo": None,
        "base_ref": None,
        "base_commit": None,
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
        "last_harvest": None,
    }


def _backup_corrupt_registry_unlocked(reg_path: Path) -> str | None:
    ts = datetime.now().strftime("%Y%m%d-%H%M%S")
    backup = reg_path.with_name(f"{reg_path.name}.corrupt.{ts}")
    seq = 1
    while backup.exists():
        backup = reg_path.with_name(f"{reg_path.name}.corrupt.{ts}.{seq}")
        seq += 1
    try:
        os.replace(reg_path, backup)
        return str(backup)
    except OSError:
        return None


def _load_registry_unlocked(
    state_root: Path,
    slots_root: Path,
    count: int = DEFAULT_SLOT_COUNT,
    *,
    recover_corrupt: bool = False,
) -> dict[str, Any]:
    reg_path = _registry_path(state_root)
    corrupt_backup: str | None = None
    if reg_path.exists():
        try:
            data = json.loads(reg_path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError) as exc:
            if not recover_corrupt:
                raise RuntimeError(
                    f"槽位注册表文件已损坏或无法读取 ({reg_path}): {exc}；"
                    "请运行 `slot init` 自动备份损坏文件并重建注册表"
                ) from exc
            corrupt_backup = _backup_corrupt_registry_unlocked(reg_path)
            data = None
        else:
            if isinstance(data, dict) and isinstance(data.get("slots"), dict):
                data.setdefault("schema", SLOT_REGISTRY_SCHEMA)
                data.setdefault("version", dispatcher.DISPATCHER_VERSION)
                data.setdefault("slots_root", str(slots_root))
                return data
            if not recover_corrupt:
                raise RuntimeError(
                    f"槽位注册表文件结构无效 ({reg_path})：缺少有效的 slots 字典；"
                    "请运行 `slot init` 自动备份损坏文件并重建注册表"
                )
            corrupt_backup = _backup_corrupt_registry_unlocked(reg_path)
    slots: dict[str, Any] = {}
    for idx in range(1, count + 1):
        sid = f"slot-{idx}"
        slots[sid] = _empty_slot_record(sid, slots_root / sid)
    fresh: dict[str, Any] = {
        "schema": SLOT_REGISTRY_SCHEMA,
        "version": dispatcher.DISPATCHER_VERSION,
        "slots_root": str(slots_root),
        "updated_at": dispatcher.now_iso(),
        "slots": slots,
    }
    if corrupt_backup:
        fresh["_recovered_corrupt_backup"] = corrupt_backup
    return fresh


def _save_registry_unlocked(state_root: Path, registry: dict[str, Any]) -> None:
    registry["schema"] = SLOT_REGISTRY_SCHEMA
    registry["version"] = dispatcher.DISPATCHER_VERSION
    registry["updated_at"] = dispatcher.now_iso()
    dispatcher.atomic_write_json(_registry_path(state_root), registry)


def _find_slot_record(registry: dict[str, Any], slot_or_lease: str) -> dict[str, Any]:
    key = str(slot_or_lease or "").strip()
    if not key:
        raise ValueError(f"必须指定槽位编号（slot-1..slot-{MAX_SLOT_COUNT}）或租约编号（lease_id）")
    low = key.lower()
    if not SLOT_ID_RE.fullmatch(low) and not LEASE_ID_RE.fullmatch(key):
        raise ValueError(f"非法的槽位或租约编号格式: {slot_or_lease!r}")
    slots = registry.get("slots") or {}
    if low in slots:
        return slots[low]
    for rec in slots.values():
        if rec.get("lease_id") and str(rec["lease_id"]) == key:
            return rec
    raise ValueError(f"未找到匹配的槽位或租约记录: {slot_or_lease!r}")


def _is_slot_expired(rec: dict[str, Any], now_epoch: float | None = None) -> bool:
    if rec.get("status") not in ("leased", "harvested", "acquiring"):
        return False
    exp = rec.get("expires_epoch")
    if exp is None:
        return False
    cur = time.time() if now_epoch is None else now_epoch
    return float(exp) <= cur


def _slot_public_view(rec: dict[str, Any], now_epoch: float | None = None) -> dict[str, Any]:
    cur = time.time() if now_epoch is None else now_epoch
    slot_path = Path(str(rec["path"]))
    exists = slot_path.is_dir()
    cur_ino = slot_path.stat().st_ino if exists else None
    acquired_ep = rec.get("acquired_epoch")
    expires_ep = rec.get("expires_epoch")
    view = dict(rec)
    view["exists"] = exists
    view["current_inode"] = cur_ino
    view["inode_preserved"] = bool(exists and (rec.get("inode") is None or cur_ino == rec.get("inode")))
    view["is_expired"] = _is_slot_expired(rec, now_epoch=cur)
    view["elapsed_sec"] = round(max(0.0, cur - float(acquired_ep)), 2) if acquired_ep is not None else None
    view["remaining_ttl_sec"] = (
        round(float(expires_ep) - cur, 2) if expires_ep is not None and rec.get("status") != "idle" else None
    )
    return view


def _teardown_git_workspace(rec: dict[str, Any], slot_dir: Path, *, delete_branch: bool, force: bool) -> list[str]:
    warnings: list[str] = []
    source_repo_raw = rec.get("source_repo")
    branch = rec.get("branch")
    strategy = rec.get("git_strategy") or "worktree"
    workspace = slot_dir / "workspace"

    if source_repo_raw and Path(str(source_repo_raw)).is_dir():
        source_repo = Path(str(source_repo_raw))
        if strategy == "worktree":
            if workspace.exists() or workspace.is_symlink():
                rc, _out, err = _run_slot_git(source_repo, ["worktree", "remove", "--force", str(workspace)])
                if rc != 0:
                    warnings.append(f"git worktree remove 返回非零 ({rc}): {err.strip()}")
                    if workspace.exists() or workspace.is_symlink():
                        _rmtree_readonly_safe(workspace)
            rc_prune, _out_p, err_p = _run_slot_git(source_repo, ["worktree", "prune"])
            if rc_prune != 0:
                warnings.append(f"git worktree prune 返回非零 ({rc_prune}): {err_p.strip()}")
        if delete_branch and branch:
            try:
                safe_branch = _validate_branch_name(str(branch))
            except ValueError as exc:
                warnings.append(f"安全红线拦截：拒绝删除受保护或非法分支 ({exc})")
            else:
                rc_br, _out_b, err_b = _run_slot_git(source_repo, ["branch", "-D", safe_branch])
                if rc_br != 0 and "not found" not in err_b.lower():
                    warnings.append(f"删除分支 {safe_branch} 失败: {err_b.strip()}")
    elif source_repo_raw and not force:
        warnings.append(f"源仓库已不存在: {source_repo_raw}")

    return warnings


def _reset_slot_to_idle_unlocked(
    rec: dict[str, Any],
    *,
    slots_root: Path,
    delete_branch: bool = False,
    force: bool = False,
) -> tuple[dict[str, Any], list[str]]:
    slot_id = _validate_slot_id(str(rec["slot_id"]))
    slot_dir = _safe_slot_dir(slots_root, slot_id, rec.get("path"))
    warnings: list[str] = []
    if rec.get("mode") == "git":
        warnings.extend(_teardown_git_workspace(rec, slot_dir, delete_branch=delete_branch, force=force))
    ino = _clean_slot_children(slot_dir)
    fresh = _empty_slot_record(slot_id, slot_dir)
    fresh["inode"] = ino
    return fresh, warnings


def init_slots(
    count: int = DEFAULT_SLOT_COUNT,
    *,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    if isinstance(count, bool) or not isinstance(count, int) or count < MIN_SLOT_COUNT or count > MAX_SLOT_COUNT:
        raise ValueError(f"槽位数量 count 必须为 {MIN_SLOT_COUNT}..{MAX_SLOT_COUNT} 的整数，实际收到 {count!r}")
    s_root = get_slots_root(slots_root)
    st_root = get_state_root(state_root)
    s_root.mkdir(parents=True, exist_ok=True)

    with _slots_lock(st_root):
        registry = _load_registry_unlocked(st_root, s_root, count=count, recover_corrupt=True)
        recovered_backup = registry.pop("_recovered_corrupt_backup", None)
        registry["slots_root"] = str(s_root)
        slots = registry.setdefault("slots", {})
        created: list[str] = []
        existing: list[str] = []

        for idx in range(1, count + 1):
            sid = f"slot-{idx}"
            slot_dir = (s_root / sid).resolve()
            dispatcher.validate_mount_folder_path(str(slot_dir))
            existed = slot_dir.is_dir()
            slot_dir.mkdir(parents=True, exist_ok=True)
            ino = slot_dir.stat().st_ino
            if existed:
                existing.append(sid)
            else:
                created.append(sid)

            if sid not in slots or not isinstance(slots[sid], dict):
                slots[sid] = _empty_slot_record(sid, slot_dir)
                slots[sid]["inode"] = ino
            else:
                # Preserve any active lease state; only refresh path & record inode
                if slots[sid].get("status") == "idle":
                    slots[sid]["path"] = str(slot_dir)
                slots[sid]["inode"] = ino

        _save_registry_unlocked(st_root, registry)
        views = [_slot_public_view(slots[k]) for k in sorted(slots.keys(), key=_slot_sort_key)]

    out: dict[str, Any] = {
        "ok": True,
        "action": "init",
        "slots_root": str(s_root),
        "state_root": str(st_root),
        "registry_path": str(_registry_path(st_root)),
        "created": created,
        "existing": existing,
        "slot_count": len(views),
        "slots": views,
    }
    if recovered_backup:
        out["recovered_from_corrupt"] = recovered_backup
    return out


def get_slots_status(
    *,
    slot: str | None = None,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    s_root = get_slots_root(slots_root)
    st_root = get_state_root(state_root)
    with _slots_lock(st_root):
        registry = _load_registry_unlocked(st_root, s_root)
        now_ep = time.time()
        if slot:
            rec = _find_slot_record(registry, slot)
            return {
                "ok": True,
                "action": "status",
                "slots_root": registry.get("slots_root", str(s_root)),
                "state_root": str(st_root),
                "slot": _slot_public_view(rec, now_epoch=now_ep),
            }
        views = [
            _slot_public_view(registry["slots"][k], now_epoch=now_ep)
            for k in sorted(registry["slots"].keys(), key=_slot_sort_key)
        ]

    summary = {
        "total": len(views),
        "idle": sum(1 for v in views if v["status"] == "idle"),
        "acquiring": sum(1 for v in views if v["status"] == "acquiring"),
        "leased": sum(1 for v in views if v["status"] == "leased"),
        "harvested": sum(1 for v in views if v["status"] == "harvested"),
        "expired": sum(1 for v in views if v["is_expired"]),
    }
    return {
        "ok": True,
        "action": "status",
        "slots_root": registry.get("slots_root", str(s_root)),
        "state_root": str(st_root),
        "registry_path": str(_registry_path(st_root)),
        "summary": summary,
        "slots": views,
    }


def _classify_workspace_rel_path(workspace_resolved: Path, raw_rel: str) -> tuple[str | None, str]:
    rel = str(raw_rel or "").replace("\\", "/")
    while rel.startswith("./"):
        rel = rel[2:]
    rel = rel.rstrip("/")
    if not rel:
        return None, "unsafe"
    posix = PurePosixPath(rel)
    if posix.is_absolute() or re.match(r"^[A-Za-z]:", rel) or ".." in posix.parts:
        return None, "unsafe"
    if dispatcher._is_sensitive_path(rel):
        return rel, "sensitive"

    candidate = workspace_resolved / posix
    cur = workspace_resolved
    has_link = False
    for part in posix.parts:
        cur = cur / part
        if dispatcher._is_link_or_junction(cur):
            has_link = True
            break

    # Deleted files don't exist on disk anymore; non-sensitive deleted tracked paths are safe to stage
    if not has_link and not candidate.exists():
        return rel, "ok"

    try:
        resolved = candidate.resolve()
    except OSError:
        return None, "unsafe"

    if has_link or not dispatcher._is_subpath(resolved, workspace_resolved):
        if dispatcher._is_sensitive_path(str(resolved)):
            return rel, "sensitive"
        return rel, "unsafe"

    try:
        resolved_rel = resolved.relative_to(workspace_resolved).as_posix()
    except ValueError:
        return None, "unsafe"

    if dispatcher._is_sensitive_path(resolved_rel):
        return rel, "sensitive"
    return rel, "ok"


def _validate_and_stage_pack_inputs(pack_dir: Path, input_files: list[str] | None) -> list[str]:
    inputs_dir = pack_dir / "inputs"
    inputs_dir.mkdir(parents=True, exist_ok=True)
    if not input_files:
        return []
    staged: list[str] = []
    used_names: set[str] = set()

    for raw_item in input_files:
        raw = str(raw_item or "").strip()
        if not raw:
            raise ValueError("input_files 包含空路径")
        if dispatcher._is_windows_unc_or_device_path(raw):
            raise ValueError(f"安全红线拦截：禁止拷贝网络共享（UNC）或设备路径进入槽位包 ({raw})")
        if dispatcher._is_sensitive_path(raw):
            raise ValueError(f"安全红线拦截：禁止将疑似凭据或密钥文件放入槽位包 ({Path(raw).name})")

        expanded = Path(raw).expanduser()
        if dispatcher._is_link_or_junction(expanded):
            raise ValueError(f"安全红线拦截：禁止将符号链接文件放入槽位包 ({expanded.name})")

        resolved = expanded.resolve()
        resolved_str = str(resolved)
        if dispatcher._is_windows_unc_or_device_path(resolved_str):
            raise ValueError(f"安全红线拦截：禁止拷贝网络共享（UNC）或设备路径进入槽位包 ({resolved_str})")
        if dispatcher._is_sensitive_path(resolved_str):
            raise ValueError(f"安全红线拦截：禁止将疑似凭据或密钥文件放入槽位包 ({resolved.name})")
        if not resolved.exists() or not resolved.is_file():
            raise ValueError(f"输入文件不存在或不是普通文件: {resolved_str}")

        base_name = resolved.name
        dest_name = base_name
        seq = 2
        while dest_name.lower() in used_names:
            dest_name = f"{seq}_{base_name}"
            seq += 1
        used_names.add(dest_name.lower())
        shutil.copy2(resolved, inputs_dir / dest_name)
        staged.append(dest_name)

    return staged


def _read_brief_text(brief_md: str | None, brief_file: str | None, *, slot_id: str, lease_id: str, task_id: str | None) -> str:
    if brief_md is not None and str(brief_md).strip():
        return str(brief_md)
    if brief_file is not None and str(brief_file).strip():
        raw = str(brief_file).strip()
        if dispatcher._is_windows_unc_or_device_path(raw) or dispatcher._is_sensitive_path(raw):
            raise ValueError(f"安全红线拦截：禁止读取敏感路径作为 BRIEF.md ({raw})")
        exp = Path(raw).expanduser()
        if dispatcher._is_link_or_junction(exp):
            raise ValueError(f"安全红线拦截：brief_file 不能为符号链接 ({exp.name})")
        res = exp.resolve()
        if dispatcher._is_sensitive_path(str(res)):
            raise ValueError(f"安全红线拦截：禁止读取敏感路径作为 BRIEF.md ({res.name})")
        if not res.is_file():
            raise ValueError(f"brief_file 不存在或不是普通文件: {res}")
        return res.read_text(encoding="utf-8")
    return (
        f"# Slot Pack Brief ({slot_id})\n\n"
        f"- Lease ID: `{lease_id}`\n"
        f"- Task ID: `{task_id or 'unspecified'}`\n"
        "- Place all deliverables inside `outputs/` and update `STATUS.json` upon completion.\n"
    )


def _setup_git_workspace(
    slot_dir: Path,
    *,
    source_repo_raw: str,
    base_ref: str,
    branch: str,
    git_strategy: str,
) -> tuple[str, str, Path]:
    if not source_repo_raw or not str(source_repo_raw).strip():
        raise ValueError("git 模式必须提供源仓库路径 source_repo")
    validated_repo = dispatcher.validate_mount_folder_path(source_repo_raw)
    repo_path = Path(validated_repo).resolve()
    if not repo_path.is_dir():
        raise ValueError(f"源仓库目录不存在: {repo_path}")

    rc_top, out_top, err_top = _run_slot_git(repo_path, ["rev-parse", "--show-toplevel"])
    if rc_top != 0 or not out_top.strip():
        raise ValueError(f"目录 {repo_path} 不是有效的 Git 仓库: {err_top.strip()}")
    repo_root = Path(dispatcher.validate_mount_folder_path(out_top.strip())).resolve()
    if dispatcher._paths_overlap(str(repo_root), str(slot_dir)):
        raise ValueError(f"源仓库路径 ({repo_root}) 不能与槽位目录 ({slot_dir}) 重叠")

    clean_base_ref = _validate_base_ref(base_ref)
    rc_rev, out_rev, err_rev = _run_slot_git(repo_root, ["rev-parse", "--verify", f"{clean_base_ref}^{{commit}}"])
    if rc_rev != 0 or not out_rev.strip():
        raise ValueError(f"无法解析源仓库基准提交 {clean_base_ref!r}（仓库可能尚无提交或引用不存在）: {err_rev.strip()}")
    base_commit = out_rev.strip()

    rc_ex, _o, _e = _run_slot_git(repo_root, ["show-ref", "--verify", "--quiet", f"refs/heads/{branch}"])
    if rc_ex == 0:
        raise ValueError(f"目标分支 {branch!r} 已存在于源仓库，请更换分支名或先清理旧分支")

    workspace = slot_dir / "workspace"
    _clean_slot_children(slot_dir)

    try:
        if git_strategy == "worktree":
            _run_slot_git(repo_root, ["worktree", "prune"])
            rc_wt, _out_wt, err_wt = _run_slot_git(
                repo_root,
                ["worktree", "add", "-b", branch, str(workspace), base_commit],
                timeout_sec=60.0,
            )
            if rc_wt != 0:
                raise RuntimeError(f"创建 git worktree 失败: {err_wt.strip()}")
        elif git_strategy == "clone":
            rc_cl, _out_cl, err_cl = _run_slot_git(
                slot_dir,
                ["clone", "--no-hardlinks", "--no-checkout", str(repo_root), str(workspace)],
                timeout_sec=120.0,
                allow_local_transport=True,
            )
            if rc_cl != 0:
                raise RuntimeError(f"创建沙盒隔离 git clone 失败: {err_cl.strip()}")
            # Ensure base_commit is present in clone (handles non-default refs or detached commits)
            rc_chk, _o2, _e2 = _run_slot_git(workspace, ["cat-file", "-e", f"{base_commit}^{{commit}}"])
            if rc_chk != 0:
                rc_ft, _oft, err_ft = _run_slot_git(
                    workspace,
                    ["fetch", str(repo_root), base_commit],
                    timeout_sec=60.0,
                    allow_local_transport=True,
                )
                if rc_ft != 0:
                    raise RuntimeError(f"拉取沙盒基准提交 {base_commit} 失败: {err_ft.strip()}")
            rc_co, _out_co, err_co = _run_slot_git(workspace, ["checkout", "-b", branch, base_commit], timeout_sec=60.0)
            if rc_co != 0:
                raise RuntimeError(f"检出沙盒分支 {branch!r} 失败: {err_co.strip()}")
        else:
            raise ValueError(f"不支持的 git_strategy={git_strategy!r}，可选：worktree / clone")
    except Exception:
        with contextlib.suppress(Exception):
            if git_strategy == "worktree":
                _teardown_git_workspace(
                    {
                        "source_repo": str(repo_root),
                        "branch": branch,
                        "git_strategy": "worktree",
                    },
                    slot_dir,
                    delete_branch=True,
                    force=True,
                )
        with contextlib.suppress(Exception):
            _clean_slot_children(slot_dir)
        raise

    return str(repo_root), base_commit, workspace


def acquire_slot(
    mode: str,
    *,
    slot_id: str | None = None,
    owner: str = "antigravity",
    task_id: str | None = None,
    ttl_sec: int = DEFAULT_TTL_SEC,
    reclaim_expired: bool = False,
    source_repo: str | None = None,
    base_ref: str = "HEAD",
    branch_name: str | None = None,
    git_strategy: str = "worktree",
    brief_md: str | None = None,
    brief_file: str | None = None,
    input_files: list[str] | None = None,
    expected_outputs: list[str] | None = None,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    clean_mode = str(mode or "").strip().lower()
    if clean_mode not in ("git", "pack"):
        raise ValueError(f"不支持的槽位模式 mode={mode!r}，可选：git / pack")
    clean_strategy = str(git_strategy or "worktree").strip().lower()
    if clean_mode == "git" and clean_strategy not in ("worktree", "clone"):
        raise ValueError(f"不支持的 git_strategy={git_strategy!r}，可选：worktree / clone")
    if isinstance(ttl_sec, bool) or not isinstance(ttl_sec, int) or ttl_sec < 1:
        raise ValueError(f"ttl_sec 必须为正整数（秒），实际收到 {ttl_sec!r}")
    if input_files is not None and not isinstance(input_files, list):
        raise ValueError(f"input_files 必须为路径列表，实际收到 {type(input_files).__name__}")
    if expected_outputs is not None and not isinstance(expected_outputs, list):
        raise ValueError(f"expected_outputs 必须为文件名列表，实际收到 {type(expected_outputs).__name__}")

    clean_owner = str(owner or "antigravity").strip() or "antigravity"
    clean_base_ref: str | None = None
    explicit_branch: str | None = None
    if clean_mode == "git":
        if not source_repo or not str(source_repo).strip():
            raise ValueError("git 模式必须提供源仓库路径 source_repo")
        clean_base_ref = _validate_base_ref(base_ref)
        if branch_name:
            explicit_branch = _validate_branch_name(branch_name)

    s_root = get_slots_root(slots_root)
    st_root = get_state_root(state_root)
    s_root.mkdir(parents=True, exist_ok=True)

    # Phase 1: reserve an idle slot under `_slots_lock` with status="acquiring"
    with _slots_lock(st_root):
        registry = _load_registry_unlocked(st_root, s_root)
        slots = registry["slots"]
        now_ep = time.time()
        reclaimed_slots: list[str] = []

        if reclaim_expired:
            for sid in sorted(slots.keys(), key=_slot_sort_key):
                if _is_slot_expired(slots[sid], now_epoch=now_ep):
                    fresh_rec, _warns = _reset_slot_to_idle_unlocked(
                        slots[sid],
                        slots_root=s_root,
                        delete_branch=False,
                        force=True,
                    )
                    slots[sid] = fresh_rec
                    reclaimed_slots.append(sid)
            if reclaimed_slots:
                _save_registry_unlocked(st_root, registry)

        if slot_id:
            target_sid = _validate_slot_id(slot_id)
            if target_sid not in slots:
                raise ValueError(f"槽位 {target_sid} 未初始化，请先运行 slot init")
            if slots[target_sid].get("status") != "idle":
                raise RuntimeError(
                    f"指定槽位 {target_sid} 当前状态为 {slots[target_sid].get('status')}（租约 {slots[target_sid].get('lease_id')}），不可重复借出"
                )
        else:
            idle_ids = [sid for sid in sorted(slots.keys(), key=_slot_sort_key) if slots[sid].get("status") == "idle"]
            if not idle_ids:
                raise RuntimeError(
                    f"当前 {len(slots)} 个槽位全部已占用；请等待释放、执行 harvest+release，或对过期租约加 --reclaim-expired"
                )
            target_sid = idle_ids[0]

        slot_dir = _safe_slot_dir(s_root, target_sid, slots[target_sid].get("path"))
        slot_dir.mkdir(parents=True, exist_ok=True)
        slot_ino = slot_dir.stat().st_ino

        lease_id = f"lease-{datetime.now().strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:6]}"
        acquired_iso = _epoch_to_iso(now_ep)
        acquiring_expires_ep = now_ep + max(300.0, float(ttl_sec))
        branch: str | None = explicit_branch or (f"gdd/{target_sid}-{lease_id}" if clean_mode == "git" else None)

        acquiring_rec = _empty_slot_record(target_sid, slot_dir)
        acquiring_rec.update(
            {
                "inode": slot_ino,
                "status": "acquiring",
                "lease_id": lease_id,
                "mode": clean_mode,
                "git_strategy": clean_strategy if clean_mode == "git" else None,
                "owner": clean_owner,
                "task_id": task_id,
                "base_ref": clean_base_ref,
                "branch": branch,
                "acquired_at": acquired_iso,
                "acquired_epoch": now_ep,
                "ttl_sec": ttl_sec,
                "expires_at": _epoch_to_iso(acquiring_expires_ep),
                "expires_epoch": acquiring_expires_ep,
            }
        )
        slots[target_sid] = acquiring_rec
        _save_registry_unlocked(st_root, registry)

    # Phase 2: perform heavy git clone / worktree / pack I/O OUTSIDE `_slots_lock`
    resolved_repo: str | None = None
    base_commit: str | None = None
    work_dir: Path
    staged_inputs: list[str] = []

    def _rollback_acquiring_slot() -> None:
        with contextlib.suppress(Exception):
            if clean_mode == "git" and resolved_repo and branch:
                _teardown_git_workspace(
                    {
                        "source_repo": resolved_repo,
                        "branch": branch,
                        "git_strategy": clean_strategy,
                    },
                    slot_dir,
                    delete_branch=True,
                    force=True,
                )
        with contextlib.suppress(Exception):
            _clean_slot_children(slot_dir)
        with contextlib.suppress(Exception):
            with _slots_lock(st_root):
                reg_rb = _load_registry_unlocked(st_root, s_root)
                cur_rec = (reg_rb.get("slots") or {}).get(target_sid)
                if (
                    isinstance(cur_rec, dict)
                    and cur_rec.get("lease_id") == lease_id
                    and cur_rec.get("status") == "acquiring"
                ):
                    fresh = _empty_slot_record(target_sid, slot_dir)
                    fresh["inode"] = slot_dir.stat().st_ino if slot_dir.exists() else slot_ino
                    reg_rb["slots"][target_sid] = fresh
                    _save_registry_unlocked(st_root, reg_rb)

    try:
        if clean_mode == "git":
            assert branch is not None and clean_base_ref is not None
            resolved_repo, base_commit, work_dir = _setup_git_workspace(
                slot_dir,
                source_repo_raw=str(source_repo or ""),
                base_ref=clean_base_ref,
                branch=branch,
                git_strategy=clean_strategy,
            )
        else:
            _clean_slot_children(slot_dir)
            pack_dir = slot_dir / "pack"
            pack_dir.mkdir(parents=True, exist_ok=True)
            (pack_dir / "outputs").mkdir(parents=True, exist_ok=True)
            staged_inputs = _validate_and_stage_pack_inputs(pack_dir, input_files)
            brief_text = _read_brief_text(
                brief_md,
                brief_file,
                slot_id=target_sid,
                lease_id=lease_id,
                task_id=task_id,
            )
            (pack_dir / "BRIEF.md").write_text(brief_text.rstrip() + "\n", encoding="utf-8")
            pack_status = {
                "schema": SLOT_PACK_SCHEMA,
                "lease_id": lease_id,
                "slot_id": target_sid,
                "task_id": task_id,
                "owner": clean_owner,
                "state": "ready",
                "created_at": acquired_iso,
                "updated_at": acquired_iso,
                "inputs": staged_inputs,
                "expected_outputs": [str(x) for x in (expected_outputs or []) if str(x).strip()],
                "artifacts": [],
            }
            dispatcher.atomic_write_json(pack_dir / "STATUS.json", pack_status)
            work_dir = pack_dir

        commit_now = time.time()
        expires_ep = commit_now + float(ttl_sec)
        expires_iso = _epoch_to_iso(expires_ep)

        # Write sibling lease marker inside slot_dir (never inside workspace/)
        dispatcher.atomic_write_json(
            slot_dir / ".slot_lease.json",
            {
                "lease_id": lease_id,
                "slot_id": target_sid,
                "mode": clean_mode,
                "git_strategy": clean_strategy if clean_mode == "git" else None,
                "owner": clean_owner,
                "task_id": task_id,
                "acquired_at": acquired_iso,
                "expires_at": expires_iso,
            },
        )
    except Exception:
        _rollback_acquiring_slot()
        raise

    # Phase 3: re-acquire `_slots_lock` and commit status="leased"
    lease_stolen = False
    try:
        with _slots_lock(st_root):
            registry = _load_registry_unlocked(st_root, s_root)
            slots = registry["slots"]
            cur = slots.get(target_sid)
            if not isinstance(cur, dict) or cur.get("lease_id") != lease_id or cur.get("status") != "acquiring":
                lease_stolen = True
                raise RuntimeError(f"槽位 {target_sid} 的预留租约 ({lease_id}) 在初始化期间被外部变更，已中止借出")
            rec: dict[str, Any] = {
                "slot_id": target_sid,
                "path": str(slot_dir),
                "inode": slot_dir.stat().st_ino if slot_dir.exists() else slot_ino,
                "status": "leased",
                "lease_id": lease_id,
                "mode": clean_mode,
                "git_strategy": clean_strategy if clean_mode == "git" else None,
                "owner": clean_owner,
                "task_id": task_id,
                "source_repo": resolved_repo,
                "base_ref": clean_base_ref if clean_mode == "git" else None,
                "base_commit": base_commit,
                "branch": branch,
                "work_dir": str(work_dir),
                "acquired_at": acquired_iso,
                "acquired_epoch": now_ep,
                "ttl_sec": ttl_sec,
                "expires_at": expires_iso,
                "expires_epoch": expires_ep,
                "job_id": None,
                "conv_id": None,
                "harvested_at": None,
                "last_harvest": None,
            }
            slots[target_sid] = rec
            _save_registry_unlocked(st_root, registry)
            view = _slot_public_view(rec, now_epoch=commit_now)
    except Exception:
        if not lease_stolen:
            _rollback_acquiring_slot()
        raise

    out: dict[str, Any] = {
        "ok": True,
        "action": "acquire",
        "slot_id": target_sid,
        "lease_id": lease_id,
        "slot_path": str(slot_dir),
        "work_dir": str(work_dir),
        "mode": clean_mode,
        "slot": view,
    }
    if clean_mode == "git":
        out["git_strategy"] = clean_strategy
        out["branch"] = branch
        out["base_commit"] = base_commit
        out["source_repo"] = resolved_repo
    else:
        out["pack_dir"] = str(work_dir)
        out["staged_inputs"] = staged_inputs
    if reclaimed_slots:
        out["reclaimed_slots"] = reclaimed_slots
    return out


def bind_slot_job(
    slot_or_lease: str,
    *,
    job_id: str | None = None,
    conv_id: str | None = None,
    task_id: str | None = None,
    extend_ttl_sec: int | None = None,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    s_root = get_slots_root(slots_root)
    st_root = get_state_root(state_root)
    with _slots_lock(st_root):
        registry = _load_registry_unlocked(st_root, s_root)
        rec = _find_slot_record(registry, slot_or_lease)
        if rec.get("status") not in ("leased", "harvested"):
            raise ValueError(f"槽位 {rec['slot_id']} 当前状态为 {rec.get('status')}，无法绑定任务元数据")
        if job_id is not None and str(job_id).strip():
            rec["job_id"] = dispatcher.validate_job_id(str(job_id))
        if conv_id is not None and str(conv_id).strip():
            rec["conv_id"] = str(conv_id).strip()
        if task_id is not None and str(task_id).strip():
            rec["task_id"] = str(task_id).strip()
        if extend_ttl_sec is not None:
            if isinstance(extend_ttl_sec, bool) or not isinstance(extend_ttl_sec, int) or extend_ttl_sec < 1:
                raise ValueError(f"extend_ttl_sec 必须为正整数，实际收到 {extend_ttl_sec!r}")
            now_ep = time.time()
            rec["ttl_sec"] = extend_ttl_sec
            rec["expires_epoch"] = now_ep + float(extend_ttl_sec)
            rec["expires_at"] = _epoch_to_iso(rec["expires_epoch"])
        _save_registry_unlocked(st_root, registry)
        view = _slot_public_view(rec)

    return {
        "ok": True,
        "action": "bind",
        "slot_id": rec["slot_id"],
        "lease_id": rec["lease_id"],
        "slot": view,
    }


def _git_identity_args(workspace: Path) -> list[str]:
    rc_n, out_n, _ = _run_slot_git(workspace, ["config", "--get", "user.name"])
    rc_e, out_e, _ = _run_slot_git(workspace, ["config", "--get", "user.email"])
    extra: list[str] = []
    if rc_n != 0 or not out_n.strip():
        extra.extend(["-c", "user.name=Gemini Slot Manager"])
    if rc_e != 0 or not out_e.strip():
        extra.extend(["-c", "user.email=gdd-slot@local"])
    return extra


def _harvest_git_slot(
    rec: dict[str, Any],
    *,
    slots_root: Path,
    state_root: Path,
    export_dir: Path | None,
    commit_message: str | None,
    auto_commit: bool,
    create_patch: bool,
) -> dict[str, Any]:
    slot_id = _validate_slot_id(str(rec["slot_id"]))
    lease_id = _validate_lease_id(str(rec["lease_id"]))
    slot_dir = _safe_slot_dir(slots_root, slot_id, rec.get("path"))
    expected_workspace = (slot_dir / "workspace").resolve()
    workspace = Path(str(rec["work_dir"])).expanduser().resolve()
    if workspace != expected_workspace or not workspace.is_dir():
        raise RuntimeError(f"槽位工作区目录异常或缺失: {workspace}")
    source_repo = Path(dispatcher.validate_mount_folder_path(str(rec["source_repo"]))).resolve()
    base_commit = _validate_base_ref(str(rec["base_commit"]))
    branch = _validate_branch_name(str(rec["branch"]))
    strategy = str(rec.get("git_strategy") or "worktree")

    rc_st, out_st, err_st = _run_slot_git(workspace, ["status", "--porcelain=v1", "-z", "-uall"])
    if rc_st != 0:
        raise RuntimeError(f"读取槽位 Git 状态失败: {err_st.strip()}")

    safe_stage_paths: list[str] = []
    safe_allowed_paths: set[str] = set()
    skipped_sensitive: set[str] = set()
    skipped_unsafe: set[str] = set()
    staged_sensitive: set[str] = set()

    tokens = out_st.split("\x00")
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if not tok or len(tok) < 4:
            idx += 1
            continue
        xy = tok[:2]
        path1 = tok[3:]
        path2: str | None = None
        if "R" in xy or "C" in xy:
            if idx + 1 < len(tokens):
                path2 = tokens[idx + 1]
            idx += 2
        else:
            idx += 1

        candidates = [p for p in (path1, path2) if p]
        all_ok = True
        any_sensitive = False
        norm_by_raw: dict[str, str] = {}
        for raw_p in candidates:
            norm_p, kind = _classify_workspace_rel_path(workspace, raw_p)
            if kind == "sensitive":
                if norm_p:
                    skipped_sensitive.add(norm_p)
                any_sensitive = True
                all_ok = False
            elif kind != "ok" or not norm_p:
                skipped_unsafe.add(raw_p)
                all_ok = False
            else:
                norm_by_raw[raw_p] = norm_p
        if not all_ok:
            if any_sensitive:
                for raw_p in candidates:
                    cleaned_p = str(raw_p).replace("\\", "/")
                    while cleaned_p.startswith("./"):
                        cleaned_p = cleaned_p[2:]
                    cleaned_p = cleaned_p.rstrip("/")
                    if cleaned_p:
                        skipped_sensitive.add(cleaned_p)
            # CRITICAL: unstage ALL candidates (both old & new paths on rename/copy like `git mv .env .env.example`)
            if xy[0] not in (" ", "?"):
                for raw_p in candidates:
                    staged_sensitive.add(raw_p)
            continue

        for raw_p in candidates:
            norm_p = norm_by_raw.get(raw_p)
            if norm_p:
                safe_allowed_paths.add(norm_p)
        # Only pass path1 to `git add -A` when there is an unstaged worktree/untracked change (xy[1] != " ").
        # Already-staged deletions (`D `) and rename/copy source paths (`path2`) are absent from both index
        # and worktree, so passing them to `git add` would fail with "pathspec did not match any files".
        if xy[1] != " ":
            norm_p1 = norm_by_raw.get(path1)
            if norm_p1 and norm_p1 not in safe_stage_paths:
                safe_stage_paths.append(norm_p1)

    # Ensure ALL sensitive/unsafe files (including rename/copy targets) are unstaged before commit
    if staged_sensitive:
        rc_rst, _orst, err_rst = _run_slot_git(workspace, ["reset", "-q", "HEAD", "--", *sorted(staged_sensitive)])
        if rc_rst != 0:
            raise RuntimeError(f"取消暂存敏感或非法文件失败: {err_rst.strip()}")

    committed_new = False
    if auto_commit and safe_allowed_paths:
        # Stage safe paths with unstaged/untracked worktree changes in batches
        for i in range(0, len(safe_stage_paths), 80):
            batch = safe_stage_paths[i : i + 80]
            rc_add, _oa, err_add = _run_slot_git(workspace, ["add", "-A", "--", *batch])
            if rc_add != 0:
                raise RuntimeError(f"暂存槽位改动失败: {err_add.strip()}")

        rc_cached, _, _ = _run_slot_git(workspace, ["diff", "--cached", "--quiet"])
        if rc_cached == 1:
            # Defense-in-depth: verify EVERY staged path in index is strictly in safe_allowed_paths & classified "ok"
            rc_chk_idx, out_chk_idx, err_chk_idx = _run_slot_git(
                workspace,
                ["diff", "--cached", "--no-color", "--no-ext-diff", "--name-status", "-z"],
            )
            if rc_chk_idx != 0:
                raise RuntimeError(f"提交前校验暂存区失败: {err_chk_idx.strip()}")
            safe_set = safe_allowed_paths
            idx_tokens = out_chk_idx.split("\x00")
            c_i = 0
            while c_i < len(idx_tokens):
                st_tok = idx_tokens[c_i]
                c_i += 1
                if not st_tok:
                    continue
                st_code = st_tok[0].upper()
                check_paths: list[str] = []
                if st_code in ("R", "C"):
                    if c_i + 1 >= len(idx_tokens):
                        break
                    check_paths.extend([idx_tokens[c_i], idx_tokens[c_i + 1]])
                    c_i += 2
                else:
                    if c_i >= len(idx_tokens):
                        break
                    check_paths.append(idx_tokens[c_i])
                    c_i += 1
                for st_p in check_paths:
                    if not st_p:
                        continue
                    norm_st, kind_st = _classify_workspace_rel_path(workspace, st_p)
                    if kind_st != "ok" or not norm_st or norm_st not in safe_set:
                        raise RuntimeError(f"安全红线拦截：暂存区包含未放行或敏感路径 ({st_p})，已中止提交")

            msg = (commit_message or "").strip() or f"gdd({slot_id}): harvest lease {lease_id}"
            id_args = _git_identity_args(workspace)
            rc_cm, _oc, err_cm = _run_slot_git(workspace, [*id_args, "commit", "-m", msg])
            if rc_cm != 0:
                raise RuntimeError(f"提交槽位隔离分支失败: {err_cm.strip()}")
            committed_new = True

    rc_head, out_head, err_head = _run_slot_git(workspace, ["rev-parse", "HEAD"])
    if rc_head != 0 or not out_head.strip():
        raise RuntimeError(f"读取槽位 HEAD 提交失败: {err_head.strip()}")
    head_sha = out_head.strip()

    rc_cnt, out_cnt, _ = _run_slot_git(workspace, ["rev-list", "--count", f"{base_commit}..{head_sha}"])
    ahead_commits = int(out_cnt.strip()) if rc_cnt == 0 and out_cnt.strip().isdigit() else 0

    # Filter committed diff paths for safety before fetching/writing patch
    changed_files: list[str] = []
    diff_pathspecs: list[str] = []
    committed_sensitive: set[str] = set()
    harvest_warnings: list[str] = []
    if ahead_commits > 0:
        rc_ns, out_ns, err_ns = _run_slot_git(
            workspace,
            ["diff", "--no-color", "--no-ext-diff", "--name-status", "-z", f"{base_commit}..{head_sha}"],
        )
        if rc_ns != 0:
            raise RuntimeError(f"读取槽位提交变更清单失败: {err_ns.strip()}")
        if out_ns:
            ns_tokens = out_ns.split("\x00")
            t_i = 0
            while t_i < len(ns_tokens):
                st_tok = ns_tokens[t_i]
                t_i += 1
                if not st_tok:
                    continue
                code = st_tok[0].upper()
                if code in ("R", "C"):
                    if t_i + 1 >= len(ns_tokens):
                        break
                    old_p, new_p = ns_tokens[t_i], ns_tokens[t_i + 1]
                    t_i += 2
                    o_norm, o_kind = _classify_workspace_rel_path(workspace, old_p)
                    n_norm, n_kind = _classify_workspace_rel_path(workspace, new_p)
                    if o_kind == "sensitive" or n_kind == "sensitive":
                        if o_kind == "sensitive":
                            tainted_o = o_norm or old_p
                            skipped_sensitive.add(tainted_o)
                            committed_sensitive.add(tainted_o)
                        if n_kind == "sensitive":
                            tainted_n = n_norm or new_p
                            skipped_sensitive.add(tainted_n)
                            committed_sensitive.add(tainted_n)
                        continue
                    if o_kind == "ok" and n_kind == "ok":
                        if code == "R" and o_norm and o_norm not in diff_pathspecs:
                            diff_pathspecs.append(o_norm)
                        if n_norm:
                            if n_norm not in diff_pathspecs:
                                diff_pathspecs.append(n_norm)
                            if n_norm not in changed_files:
                                changed_files.append(n_norm)
                else:
                    if t_i >= len(ns_tokens):
                        break
                    raw_n = ns_tokens[t_i]
                    t_i += 1
                    if not raw_n:
                        continue
                    norm_n, kind_n = _classify_workspace_rel_path(workspace, raw_n)
                    if kind_n == "sensitive":
                        tainted_p = norm_n or raw_n
                        skipped_sensitive.add(tainted_p)
                        committed_sensitive.add(tainted_p)
                        continue
                    if kind_n == "ok" and norm_n:
                        if norm_n not in diff_pathspecs:
                            diff_pathspecs.append(norm_n)
                        if norm_n not in changed_files:
                            changed_files.append(norm_n)

        # Defense-in-depth: also inspect every commit in base_commit..head_sha so a secret
        # committed in an earlier commit and deleted in a later commit cannot slip into fetch.
        rc_lg, out_lg, _err_lg = _run_slot_git(
            workspace,
            ["log", "--format=tformat:", "--name-only", "-z", f"{base_commit}..{head_sha}"],
        )
        if rc_lg == 0 and out_lg:
            for raw_lg in out_lg.split("\x00"):
                cleaned_lg = raw_lg.lstrip("\r\n")
                if not cleaned_lg:
                    continue
                norm_lg, kind_lg = _classify_workspace_rel_path(workspace, cleaned_lg)
                if kind_lg == "sensitive":
                    tainted_lg = norm_lg or cleaned_lg
                    skipped_sensitive.add(tainted_lg)
                    committed_sensitive.add(tainted_lg)

    if committed_sensitive:
        tainted_list = ", ".join(sorted(committed_sensitive))
        raise RuntimeError(
            f"安全红线拦截：槽位隔离分支 {branch} 已包含提交的敏感文件（{tainted_list}），"
            f"已拒绝拉回源仓库并中止回收；请先从槽位提交历史中移除敏感文件后再重试"
        )

    # Ensure refs/heads/{branch} actually points to HEAD (handles detached HEAD or switched branch)
    safe_branch = _validate_branch_name(branch)
    expected_ref = f"refs/heads/{safe_branch}"
    rc_sym, out_sym, _err_sym = _run_slot_git(workspace, ["symbolic-ref", "-q", "HEAD"])
    current_ref = out_sym.strip() if rc_sym == 0 else ""
    if current_ref != expected_ref:
        rc_upd, _oupd, err_upd = _run_slot_git(workspace, ["update-ref", expected_ref, head_sha])
        if rc_upd != 0:
            raise RuntimeError(f"同步隔离分支引用 {expected_ref} 到 HEAD ({head_sha}) 失败: {err_upd.strip()}")
        if not current_ref:
            harvest_warnings.append(
                f"检测到槽位工作区处于分离头指针状态（detached HEAD），已将 {expected_ref} 更新至当前提交 {head_sha[:12]}"
            )
        else:
            harvest_warnings.append(
                f"检测到槽位工作区已切换至分支 {current_ref}，已将目标隔离分支 {expected_ref} 更新至当前提交 {head_sha[:12]}"
            )

    rc_ref, out_ref, err_ref = _run_slot_git(workspace, ["rev-parse", "--verify", f"{expected_ref}^{{commit}}"])
    if rc_ref != 0 or out_ref.strip() != head_sha:
        raise RuntimeError(
            f"校验隔离分支引用一致性失败：{expected_ref} ({out_ref.strip() or 'missing'}) != HEAD ({head_sha}): {err_ref.strip()}"
        )

    # For clone strategy, fetch harvested branch into source_repo without touching main/HEAD
    fetched_to_source = False
    if strategy == "clone" and source_repo.is_dir():
        refspec = f"{expected_ref}:{expected_ref}"
        rc_ft, _oft, err_ft = _run_slot_git(
            source_repo,
            ["fetch", str(workspace), refspec],
            timeout_sec=60.0,
            allow_local_transport=True,
        )
        if rc_ft != 0:
            raise RuntimeError(f"将沙盒分支 {safe_branch} 拉回源仓库失败: {err_ft.strip()}")
        fetched_to_source = True

    diff_stat = ""
    patch_path: str | None = None
    exported_patch_path: str | None = None
    harvest_dir = _safe_harvest_dir(state_root, lease_id)
    harvest_dir.mkdir(mode=0o700, parents=True, exist_ok=True)

    if ahead_commits > 0 and diff_pathspecs:
        rc_ds, out_ds, _ = _run_slot_git(
            workspace,
            ["diff", "--no-color", "--stat", f"{base_commit}..{head_sha}", "--", *diff_pathspecs],
        )
        if rc_ds == 0:
            diff_stat = out_ds.strip()
        if create_patch:
            patch_chunks: list[str] = []
            for i in range(0, len(diff_pathspecs), 80):
                batch = diff_pathspecs[i : i + 80]
                rc_df, out_df, err_df = _run_slot_git(
                    workspace,
                    [
                        "diff",
                        "--no-color",
                        "--no-ext-diff",
                        "--no-textconv",
                        "--binary",
                        f"{base_commit}..{head_sha}",
                        "--",
                        *batch,
                    ],
                )
                if rc_df != 0:
                    raise RuntimeError(f"生成槽位补丁 changes.patch 失败 (rc={rc_df}): {err_df.strip()}")
                if out_df:
                    patch_chunks.append(out_df)
            patch_text = "".join(c if c.endswith("\n") else c + "\n" for c in patch_chunks)
            p_file = harvest_dir / "changes.patch"
            p_file.write_text(patch_text, encoding="utf-8")
            patch_path = str(p_file)
            if export_dir is not None:
                exp_p = _safe_write_export_file(export_dir, "changes.patch", text_content=patch_text)
                exported_patch_path = str(exp_p)

    manifest = {
        "schema": "gdd-slot-harvest/v1",
        "harvested_at": dispatcher.now_iso(),
        "slot_id": slot_id,
        "lease_id": lease_id,
        "mode": "git",
        "git_strategy": strategy,
        "source_repo": str(source_repo),
        "branch": safe_branch,
        "base_commit": base_commit,
        "head_sha": head_sha,
        "committed_new": committed_new,
        "fetched_to_source": fetched_to_source if strategy == "clone" else True,
        "ahead_commits": ahead_commits,
        "changed_files": changed_files,
        "diff_stat": diff_stat,
        "patch_path": patch_path,
        "exported_patch_path": exported_patch_path,
        "skipped_sensitive": sorted(skipped_sensitive),
        "skipped_unsafe": sorted(skipped_unsafe),
        "warnings": harvest_warnings,
        "harvest_dir": str(harvest_dir),
    }
    dispatcher.atomic_write_json(harvest_dir / "harvest_manifest.json", manifest)
    return manifest


def _harvest_pack_slot(
    rec: dict[str, Any],
    *,
    slots_root: Path,
    state_root: Path,
    export_dir: Path | None,
) -> dict[str, Any]:
    slot_id = _validate_slot_id(str(rec["slot_id"]))
    lease_id = _validate_lease_id(str(rec["lease_id"]))
    slot_dir = _safe_slot_dir(slots_root, slot_id, rec.get("path"))
    expected_pack = (slot_dir / "pack").resolve()
    pack_dir = Path(str(rec["work_dir"])).expanduser().resolve()
    if pack_dir != expected_pack or not pack_dir.is_dir():
        raise RuntimeError(f"槽位工作包目录异常或缺失: {pack_dir}")
    outputs_dir = pack_dir / "outputs"

    harvest_dir = _safe_harvest_dir(state_root, lease_id)
    harvest_outputs = harvest_dir / "outputs"
    harvest_outputs.mkdir(mode=0o700, parents=True, exist_ok=True)

    output_files: list[str] = []
    skipped_sensitive: list[str] = []
    skipped_unsafe: list[str] = []

    if outputs_dir.is_dir():
        outputs_resolved = outputs_dir.resolve()
        for dirpath, dirnames, filenames in os.walk(outputs_resolved, followlinks=False):
            dp = Path(dirpath)
            safe_dirs: list[str] = []
            for dname in sorted(dirnames):
                sub_d = dp / dname
                rel_d = sub_d.relative_to(outputs_resolved).as_posix()
                if dispatcher._is_link_or_junction(sub_d):
                    skipped_unsafe.append(rel_d)
                    continue
                if dispatcher._is_sensitive_path(rel_d):
                    skipped_sensitive.append(rel_d)
                    continue
                safe_dirs.append(dname)
            dirnames[:] = safe_dirs

            for fname in sorted(filenames):
                full = dp / fname
                rel = full.relative_to(outputs_resolved).as_posix()
                if dispatcher._is_link_or_junction(full):
                    try:
                        target = full.resolve()
                        if dispatcher._is_sensitive_path(str(target)):
                            skipped_sensitive.append(rel)
                        else:
                            skipped_unsafe.append(rel)
                    except OSError:
                        skipped_unsafe.append(rel)
                    continue
                if dispatcher._is_sensitive_path(rel):
                    skipped_sensitive.append(rel)
                    continue
                resolved_f = full.resolve()
                if not dispatcher._is_subpath(resolved_f, outputs_resolved):
                    skipped_unsafe.append(rel)
                    continue
                if dispatcher._is_sensitive_path(str(resolved_f)):
                    skipped_sensitive.append(rel)
                    continue
                dest = harvest_outputs / PurePosixPath(rel)
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(resolved_f, dest)
                if export_dir is not None:
                    _safe_write_export_file(export_dir, rel, src_file=resolved_f)
                output_files.append(rel)

    status_json: dict[str, Any] | None = None
    status_file = pack_dir / "STATUS.json"
    if status_file.is_file() and not dispatcher._is_link_or_junction(status_file):
        with contextlib.suppress(Exception):
            parsed = json.loads(status_file.read_text(encoding="utf-8"))
            if isinstance(parsed, dict):
                status_json = parsed
                status_copy = dict(parsed)
                status_copy["artifacts"] = output_files
                status_copy["harvested_at"] = dispatcher.now_iso()
                dispatcher.atomic_write_json(harvest_dir / "STATUS.json", status_copy)

    manifest = {
        "schema": "gdd-slot-harvest/v1",
        "harvested_at": dispatcher.now_iso(),
        "slot_id": slot_id,
        "lease_id": lease_id,
        "mode": "pack",
        "pack_dir": str(pack_dir),
        "harvest_dir": str(harvest_dir),
        "harvest_outputs_dir": str(harvest_outputs),
        "export_dir": str(export_dir) if export_dir is not None else None,
        "output_files": output_files,
        "skipped_sensitive": sorted(set(skipped_sensitive)),
        "skipped_unsafe": sorted(set(skipped_unsafe)),
        "status_json": status_json,
    }
    dispatcher.atomic_write_json(harvest_dir / "harvest_manifest.json", manifest)
    return manifest


def harvest_slot(
    slot_or_lease: str,
    *,
    export_dir: str | Path | None = None,
    commit_message: str | None = None,
    auto_commit: bool = True,
    create_patch: bool = True,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    s_root = get_slots_root(slots_root)
    st_root = get_state_root(state_root)

    with _slots_lock(st_root):
        registry = _load_registry_unlocked(st_root, s_root)
        rec = _find_slot_record(registry, slot_or_lease)
        if rec.get("status") not in ("leased", "harvested"):
            raise ValueError(f"槽位 {rec['slot_id']} 当前状态为 {rec.get('status')}，没有可回收的活动租约")

        slot_dir = _safe_slot_dir(s_root, str(rec["slot_id"]), rec.get("path"))
        exp_path: Path | None = None
        if export_dir is not None and str(export_dir).strip():
            exp_path = _validate_export_dir(export_dir, slot_dir=slot_dir, slots_root=s_root)

        if rec.get("mode") == "git":
            harvest_info = _harvest_git_slot(
                rec,
                slots_root=s_root,
                state_root=st_root,
                export_dir=exp_path,
                commit_message=commit_message,
                auto_commit=auto_commit,
                create_patch=create_patch,
            )
        elif rec.get("mode") == "pack":
            harvest_info = _harvest_pack_slot(
                rec,
                slots_root=s_root,
                state_root=st_root,
                export_dir=exp_path,
            )
        else:
            raise ValueError(f"槽位 {rec['slot_id']} 缺少有效的模式元数据: {rec.get('mode')!r}")

        rec["status"] = "harvested"
        rec["harvested_at"] = harvest_info["harvested_at"]
        rec["last_harvest"] = harvest_info
        _save_registry_unlocked(st_root, registry)
        view = _slot_public_view(rec)

    out: dict[str, Any] = {
        "ok": True,
        "action": "harvest",
        "slot_id": rec["slot_id"],
        "lease_id": rec["lease_id"],
        "mode": rec["mode"],
        "harvest": harvest_info,
        "slot": view,
    }
    if harvest_info.get("warnings"):
        out["warnings"] = list(harvest_info["warnings"])
    return out


def release_slot(
    slot_or_lease: str,
    *,
    force: bool = False,
    delete_branch: bool = False,
    slots_root: str | Path | None = None,
    state_root: str | Path | None = None,
) -> dict[str, Any]:
    s_root = get_slots_root(slots_root)
    st_root = get_state_root(state_root)

    with _slots_lock(st_root):
        registry = _load_registry_unlocked(st_root, s_root)
        rec = _find_slot_record(registry, slot_or_lease)
        sid = _validate_slot_id(str(rec["slot_id"]))
        prev_status = rec.get("status")
        prev_lease = rec.get("lease_id")
        prev_branch = rec.get("branch")

        if prev_status == "idle":
            slot_dir = _safe_slot_dir(s_root, sid, rec.get("path"))
            ino = _clean_slot_children(slot_dir)
            rec["inode"] = ino
            _save_registry_unlocked(st_root, registry)
            return {
                "ok": True,
                "action": "release",
                "slot_id": sid,
                "already_idle": True,
                "slot": _slot_public_view(rec),
            }

        if prev_status in ("leased", "acquiring") and not force:
            raise ValueError(
                f"安全拦截：槽位 {sid}（租约 {prev_lease}，状态 {prev_status}）尚未执行 harvest 回收，拒绝直接释放以防丢失改动；请先执行 harvest 或显式传入 --force"
            )

        fresh_rec, warnings = _reset_slot_to_idle_unlocked(
            rec,
            slots_root=s_root,
            delete_branch=delete_branch,
            force=force,
        )
        registry["slots"][sid] = fresh_rec
        _save_registry_unlocked(st_root, registry)
        view = _slot_public_view(fresh_rec)

    out: dict[str, Any] = {
        "ok": True,
        "action": "release",
        "slot_id": sid,
        "released_lease_id": prev_lease,
        "branch_preserved": bool(prev_branch and not delete_branch),
        "branch": prev_branch,
        "slot": view,
    }
    if warnings:
        out["warnings"] = warnings
    return out


def _execute_rpc_payload(payload: dict[str, Any]) -> dict[str, Any]:
    if not isinstance(payload, dict):
        raise ValueError("JSON 输入必须是对象")
    action = str(payload.get("action") or "").strip().lower()
    slots_root = payload.get("slots_root")

    if action == "init":
        count = payload.get("count", DEFAULT_SLOT_COUNT)
        if isinstance(count, bool) or not isinstance(count, int):
            raise ValueError(f"参数 count 必须为整数，实际收到 {count!r}")
        return init_slots(count=count, slots_root=slots_root)
    if action == "status":
        return get_slots_status(slot=payload.get("slot"), slots_root=slots_root)
    if action == "acquire":
        ttl_raw = payload.get("ttl_sec", DEFAULT_TTL_SEC)
        if ttl_raw is None:
            ttl_raw = DEFAULT_TTL_SEC
        if isinstance(ttl_raw, bool) or not isinstance(ttl_raw, int):
            raise ValueError(f"参数 ttl_sec 必须为整数，实际收到 {ttl_raw!r}")
        return acquire_slot(
            mode=str(payload.get("mode") or ""),
            slot_id=payload.get("slot"),
            owner=str(payload.get("owner") or "antigravity"),
            task_id=payload.get("task_id"),
            ttl_sec=ttl_raw,
            reclaim_expired=bool(payload.get("reclaim_expired", False)),
            source_repo=payload.get("source_repo"),
            base_ref=str(payload.get("base_ref") or "HEAD"),
            branch_name=payload.get("branch"),
            git_strategy=str(payload.get("git_strategy") or "worktree"),
            brief_md=payload.get("brief"),
            brief_file=payload.get("brief_file"),
            input_files=payload.get("input_files"),
            expected_outputs=payload.get("expected_outputs"),
            slots_root=slots_root,
        )
    if action == "bind":
        ext_raw = payload.get("extend_ttl_sec")
        if ext_raw is not None and (isinstance(ext_raw, bool) or not isinstance(ext_raw, int)):
            raise ValueError(f"参数 extend_ttl_sec 必须为整数，实际收到 {ext_raw!r}")
        return bind_slot_job(
            slot_or_lease=str(payload.get("slot") or ""),
            job_id=payload.get("job_id"),
            conv_id=payload.get("conv_id"),
            task_id=payload.get("task_id"),
            extend_ttl_sec=ext_raw,
            slots_root=slots_root,
        )
    if action == "harvest":
        return harvest_slot(
            slot_or_lease=str(payload.get("slot") or ""),
            export_dir=payload.get("export_dir"),
            commit_message=payload.get("commit_message"),
            auto_commit=bool(payload.get("auto_commit", True)),
            create_patch=bool(payload.get("create_patch", True)),
            slots_root=slots_root,
        )
    if action == "release":
        return release_slot(
            slot_or_lease=str(payload.get("slot") or ""),
            force=bool(payload.get("force", False)),
            delete_branch=bool(payload.get("delete_branch", False)),
            slots_root=slots_root,
        )
    raise ValueError(f"不支持的 slot action={action!r}，可选：init / status / acquire / bind / harvest / release")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Persistent 4-slot manager for gemini-desktop-dispatch")
    parser.add_argument(
        "--json-stdin",
        action="store_true",
        help="Read single RPC JSON object {action, ...} from stdin (used by mcp-server.mjs)",
    )
    sub = parser.add_subparsers(dest="action")

    p_init = sub.add_parser("init", help="Create ~/gemini-slots/slot-1..N idempotently without changing inodes")
    p_init.add_argument("--count", type=int, default=DEFAULT_SLOT_COUNT, help="Number of persistent slots (default: 4)")
    p_init.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT directory")

    p_st = sub.add_parser("status", help="Inspect all slots or a specific slot/lease")
    p_st.add_argument("--slot", help="Optional slot_id (slot-1..slot-N) or lease_id")
    p_st.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT directory")

    p_acq = sub.add_parser("acquire", help="Atomically lease an idle slot in git or pack mode")
    p_acq.add_argument("--mode", required=True, choices=["git", "pack"], help="Workspace mode: git or pack")
    p_acq.add_argument("--slot", help="Optional explicit slot_id (e.g. slot-1)")
    p_acq.add_argument("--owner", default="antigravity", help="Lease owner label")
    p_acq.add_argument("--task-id", help="Optional external task identifier")
    p_acq.add_argument("--ttl", type=int, default=DEFAULT_TTL_SEC, help="Lease TTL in seconds (default: 3600)")
    p_acq.add_argument("--reclaim-expired", action="store_true", help="Reclaim expired leases before acquiring")
    p_acq.add_argument("--source-repo", help="[git] Source Git repository path")
    p_acq.add_argument("--base-ref", default="HEAD", help="[git] Base Git ref or commit (default: HEAD)")
    p_acq.add_argument("--branch", help="[git] Optional isolated branch name")
    p_acq.add_argument(
        "--git-strategy",
        default="worktree",
        choices=["worktree", "clone"],
        help="[git] Isolation strategy: worktree (default) or clone (sandbox-isolated .git)",
    )
    p_acq.add_argument("--brief", help="[pack] Inline Markdown text for pack/BRIEF.md")
    p_acq.add_argument("--brief-file", help="[pack] Path to source Markdown file for pack/BRIEF.md")
    p_acq.add_argument("--input-file", action="append", help="[pack] Input file to copy into pack/inputs/ (repeatable)")
    p_acq.add_argument("--expected-output", action="append", help="[pack] Expected output filename (repeatable)")
    p_acq.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT directory")

    p_bind = sub.add_parser("bind", help="Attach dispatcher job_id/conv_id or extend TTL on an active lease")
    p_bind.add_argument("--slot", required=True, help="slot_id or lease_id")
    p_bind.add_argument("--job-id", help="Dispatcher job_id")
    p_bind.add_argument("--conv-id", help="Desktop Gemini conv_id")
    p_bind.add_argument("--task-id", help="External task_id")
    p_bind.add_argument("--extend-ttl", type=int, help="Reset TTL to N seconds from now")
    p_bind.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT directory")

    p_harv = sub.add_parser("harvest", help="Harvest git branch/patch or pack outputs safely from a leased slot")
    p_harv.add_argument("--slot", required=True, help="slot_id or lease_id")
    p_harv.add_argument("--export-dir", help="Optional extra directory to copy changes.patch or pack outputs into")
    p_harv.add_argument("--commit-message", help="[git] Custom commit message for uncommitted changes")
    p_harv.add_argument("--no-auto-commit", action="store_true", help="[git] Skip auto-committing uncommitted changes")
    p_harv.add_argument("--no-patch", action="store_true", help="[git] Skip writing changes.patch")
    p_harv.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT directory")

    p_rel = sub.add_parser("release", help="Clean slot children (preserving inode) and return slot to idle")
    p_rel.add_argument("--slot", required=True, help="slot_id or lease_id")
    p_rel.add_argument("--force", action="store_true", help="Allow releasing an unharvested active lease")
    p_rel.add_argument("--delete-branch", action="store_true", help="[git] Also delete the harvested branch in source_repo")
    p_rel.add_argument("--slots-root", help="Override GEMINI_SLOTS_ROOT directory")
    return parser


def main(argv: list[str] | None = None) -> int:
    if IS_WINDOWS:
        for _stream in (sys.stdin, sys.stdout, sys.stderr):
            with contextlib.suppress(Exception):
                if hasattr(_stream, "reconfigure"):
                    _stream.reconfigure(encoding="utf-8", errors="replace")  # type: ignore[attr-defined]
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.json_stdin:
            raw_stdin = sys.stdin.read().lstrip("\ufeff")
            if not raw_stdin.strip():
                raise ValueError("--json-stdin 未收到任何 JSON 输入")
            res = _execute_rpc_payload(json.loads(raw_stdin))
        elif args.action == "init":
            res = init_slots(count=args.count, slots_root=args.slots_root)
        elif args.action == "status":
            res = get_slots_status(slot=args.slot, slots_root=args.slots_root)
        elif args.action == "acquire":
            res = acquire_slot(
                mode=args.mode,
                slot_id=args.slot,
                owner=args.owner,
                task_id=args.task_id,
                ttl_sec=args.ttl,
                reclaim_expired=bool(args.reclaim_expired),
                source_repo=args.source_repo,
                base_ref=args.base_ref,
                branch_name=args.branch,
                git_strategy=args.git_strategy,
                brief_md=args.brief,
                brief_file=args.brief_file,
                input_files=args.input_file,
                expected_outputs=args.expected_output,
                slots_root=args.slots_root,
            )
        elif args.action == "bind":
            res = bind_slot_job(
                slot_or_lease=args.slot,
                job_id=args.job_id,
                conv_id=args.conv_id,
                task_id=args.task_id,
                extend_ttl_sec=args.extend_ttl,
                slots_root=args.slots_root,
            )
        elif args.action == "harvest":
            res = harvest_slot(
                slot_or_lease=args.slot,
                export_dir=args.export_dir,
                commit_message=args.commit_message,
                auto_commit=not bool(args.no_auto_commit),
                create_patch=not bool(args.no_patch),
                slots_root=args.slots_root,
            )
        elif args.action == "release":
            res = release_slot(
                slot_or_lease=args.slot,
                force=bool(args.force),
                delete_branch=bool(args.delete_branch),
                slots_root=args.slots_root,
            )
        else:
            parser.print_help(sys.stderr)
            return 2

        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False, indent=2))
        return 1


if __name__ == "__main__":
    sys.exit(main())
