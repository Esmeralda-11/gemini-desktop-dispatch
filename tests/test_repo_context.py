#!/usr/bin/env python3
"""Regression unit tests for v1.4.0 Windows 11, security, glob, macOS recovery, and MCP protocol hardening."""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import dispatcher  # noqa: E402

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


def _ceiling_for(path: Path) -> str:
    parents = [str(path.parent), str(path.parent.resolve())]
    return os.pathsep.join(dict.fromkeys(parents))


def _git(cwd: Path, *args: str, ceiling: str | None = None) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    if ceiling is not None:
        env["GIT_CEILING_DIRECTORIES"] = ceiling
    elif "GIT_CEILING_DIRECTORIES" not in env:
        env["GIT_CEILING_DIRECTORIES"] = _ceiling_for(cwd)
    return subprocess.run(
        ["git", "-C", str(cwd), *args],
        check=True,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        env=env,
    )


class TestRepoContextPackaging(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp_base = _tmp_base_dir()
        self._temp_dirs: list[Path] = []
        self.proj = self._make_temp_dir()
        self._ceiling = _ceiling_for(self.proj)
        self._env_patch = mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": self._ceiling})
        self._env_patch.start()

    def tearDown(self) -> None:
        self._env_patch.stop()
        for td in reversed(self._temp_dirs):
            _rmtree_readonly_safe(td)

    def _make_temp_dir(self, prefix: str = "gdd_test_") -> Path:
        p = Path(tempfile.mkdtemp(prefix=prefix, dir=self._tmp_base))
        self._temp_dirs.append(p)
        return p

    def _require_git(self) -> None:
        if not HAS_GIT:
            self.skipTest("git binary not installed in PATH")

    def _init_git_identity(self, repo_path: Path | None = None) -> None:
        self._require_git()
        target = repo_path or self.proj
        ceiling = _ceiling_for(target)
        _git(target, "init", ceiling=ceiling)
        _git(target, "config", "user.email", "test@example.com", ceiling=ceiling)
        _git(target, "config", "user.name", "Test User", ceiling=ceiling)

    def _init_sample_plain_repo(self) -> None:
        (self.proj / ".gitignore").write_text("ignored_dir/\n*.log\n", encoding="utf-8")
        (self.proj / "README.md").write_text("# Sample Project\nHello world.\n", encoding="utf-8")
        (self.proj / "src").mkdir(exist_ok=True)
        (self.proj / "src" / "app.py").write_text("def add(a, b):\n    return a + b\n", encoding="utf-8")
        (self.proj / "src" / "utils.js").write_text("export const x = 1;\n", encoding="utf-8")
        # Sensitive, ignored, and binary files that MUST NEVER be leaked
        (self.proj / ".env").write_text("API_SECRET=super-secret-value\n", encoding="utf-8")
        (self.proj / "credentials.json").write_text('{"token":"leak"}\n', encoding="utf-8")
        (self.proj / "node_modules").mkdir(exist_ok=True)
        (self.proj / "node_modules" / "pkg.js").write_text("module.exports = 1;\n", encoding="utf-8")
        (self.proj / "ignored_dir").mkdir(exist_ok=True)
        (self.proj / "ignored_dir" / "temp.py").write_text("print('ignored')\n", encoding="utf-8")
        (self.proj / "src" / "blob.dat").write_bytes(b"\x00\x01\x02binarydata")

    def _init_sample_git_repo(self) -> None:
        self._init_git_identity(self.proj)
        self._init_sample_plain_repo()
        _git(self.proj, "add", ".gitignore", "README.md", "src/app.py", "src/utils.js", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "init", ceiling=self._ceiling)

    def _assert_markdown_fences_closed(self, text: str) -> None:
        open_len: int | None = None
        for line in text.splitlines():
            stripped = line.strip()
            if open_len is None:
                match = re.match(r"^(`{3,})(.*)$", stripped)
                if match and "`" not in match.group(2):
                    open_len = len(match.group(1))
            else:
                match = re.match(r"^(`{3,})\s*$", stripped)
                if match and len(match.group(1)) >= open_len:
                    open_len = None
        self.assertIsNone(
            open_len,
            f"Found unclosed Markdown code fence (length={open_len}) in output:\n{text}",
        )

    def _run_mcp_request(self, payload: dict[str, Any]) -> dict[str, Any]:
        req = json.dumps(payload, ensure_ascii=False) + "\n"
        env = os.environ.copy()
        py_dir = str(Path(sys.executable).resolve().parent)
        env["PATH"] = py_dir + os.pathsep + env.get("PATH", "")
        env["PYTHON_BIN"] = sys.executable
        cp = subprocess.run(
            ["node", str(REPO_ROOT / "scripts" / "mcp-server.mjs")],
            input=req,
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            timeout=20,
            check=True,
            env=env,
        )
        lines = [ln for ln in cp.stdout.splitlines() if ln.strip()]
        self.assertTrue(lines, f"Empty stdout from mcp-server.mjs; stderr={cp.stderr!r}")
        return json.loads(lines[0])

    # ------------------------------------------------------------------
    # 1. Core packaging & security red-line regressions (P0)
    # ------------------------------------------------------------------
    def test_git_repo_pack_and_security_filters(self) -> None:
        self._init_sample_git_repo()
        merged, attached, meta = dispatcher.build_prompt_with_contexts(
            "请审查架构",
            [],
            repo_dir=str(self.proj),
        )
        assert meta is not None
        self.assertTrue(meta["is_git_repo"])
        self.assertEqual(meta["skipped_sensitive_count"], 2)
        self.assertIn("README.md", merged)
        self.assertIn("src/app.py", merged)
        self.assertNotIn("super-secret-value", merged)
        self.assertNotIn("credentials.json", merged)
        self.assertNotIn("node_modules", merged)
        self.assertNotIn("ignored_dir/temp.py", merged)
        self.assertNotIn("print('ignored')", merged)
        self.assertNotIn("binarydata", merged)
        self.assertTrue(any(p.endswith("app.py") for p in attached))

    def test_git_diff_filters_sensitive_files_staged_working_commit_range_and_rename(self) -> None:
        self._init_git_identity(self.proj)
        (self.proj / "README.md").write_text("# Clean Repo\nInitial.\n", encoding="utf-8")
        (self.proj / "src").mkdir()
        (self.proj / "src" / "app.py").write_text("def add(a, b):\n    return a + b\n", encoding="utf-8")
        _git(self.proj, "add", "README.md", "src/app.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "initial clean commit", ceiling=self._ceiling)

        env_secret = "ENV_SECRET_TOKEN_987654"
        cred_secret = "CRED_CLIENT_SECRET_123456"
        tf_secret = "TFSTATE_DB_PASSWORD_555666"
        envrc_secret = "ENVRC_EXPORT_SECRET_777888"

        (self.proj / ".env").write_text(f"API_KEY={env_secret}\n", encoding="utf-8")
        (self.proj / ".envrc").write_text(f"export TOKEN={envrc_secret}\n", encoding="utf-8")
        (self.proj / "prod.env").write_text("PROD_PASS=prod_secret_999\n", encoding="utf-8")
        (self.proj / "credentials.json").write_text(f'{{"client_secret": "{cred_secret}"}}\n', encoding="utf-8")
        (self.proj / "terraform.tfstate").write_text(
            f'{{"version": 4, "outputs": {{"db_pass": "{tf_secret}"}}}}\n',
            encoding="utf-8",
        )
        (self.proj / "src" / "app.py").write_text("def add(a, b):\n    return a + b + 10\n", encoding="utf-8")
        _git(
            self.proj,
            "add",
            "-f",
            ".env",
            ".envrc",
            "prod.env",
            "credentials.json",
            "terraform.tfstate",
            "src/app.py",
            ceiling=self._ceiling,
        )

        # 1) git_diff="staged" must never leak secrets AND must deduplicate sensitive count (5 unique, NOT 10)
        merged_staged, _, meta_staged = dispatcher.build_prompt_with_contexts(
            "请审查暂存改动",
            [],
            repo_dir=str(self.proj),
            git_diff="staged",
        )
        assert meta_staged is not None
        self.assertTrue(meta_staged["git_diff_included"])
        self.assertIn("+    return a + b + 10", merged_staged)
        for secret in (env_secret, cred_secret, tf_secret, envrc_secret, "prod_secret_999"):
            self.assertNotIn(secret, merged_staged)
        self.assertEqual(meta_staged["skipped_sensitive_count"], 5)

        # 2) git_diff=True (working)
        (self.proj / "README.md").write_text("# Clean Repo\nWorking edit.\n", encoding="utf-8")
        merged_work, _, meta_work = dispatcher.build_prompt_with_contexts(
            "请审查工作区改动",
            [],
            repo_dir=str(self.proj),
            git_diff=True,
        )
        assert meta_work is not None
        self.assertTrue(meta_work["git_diff_included"])
        self.assertIn("+Working edit.", merged_work)
        for secret in (env_secret, cred_secret, tf_secret, envrc_secret, "prod_secret_999"):
            self.assertNotIn(secret, merged_work)
        self.assertEqual(meta_work["skipped_sensitive_count"], 5)

        # 3) Commit secrets, then rename .env -> backup.txt (rename old-path secret filter!) & delete rest
        _git(self.proj, "add", "-A", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "accidentally commit secrets", ceiling=self._ceiling)

        _git(self.proj, "mv", ".env", "backup_note.txt", ceiling=self._ceiling)
        # Overwrite backup_note.txt with benign text after mv so only the rename diff could leak old .env
        (self.proj / "backup_note.txt").write_text("benign note\n", encoding="utf-8")
        _git(self.proj, "add", "backup_note.txt", ceiling=self._ceiling)
        _git(self.proj, "rm", ".envrc", "prod.env", "credentials.json", "terraform.tfstate", ceiling=self._ceiling)
        (self.proj / "src" / "app.py").write_text("def add(a, b):\n    return a + b + 20\n", encoding="utf-8")
        _git(self.proj, "add", "src/app.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "remove/rename committed secrets", ceiling=self._ceiling)

        merged_range, _, meta_range = dispatcher.build_prompt_with_contexts(
            "请审查历史提交范围",
            [],
            repo_dir=str(self.proj),
            git_diff="HEAD~1..HEAD",
        )
        assert meta_range is not None
        self.assertTrue(meta_range["git_diff_included"])
        self.assertIn("+    return a + b + 20", merged_range)
        for secret in (env_secret, cred_secret, tf_secret, envrc_secret, "prod_secret_999"):
            self.assertNotIn(secret, merged_range)
        self.assertGreaterEqual(meta_range["skipped_sensitive_count"], 4)

    def test_git_literal_pathspecs_prevents_wildcard_filename_expansion(self) -> None:
        if sys.platform == "win32":
            self.skipTest("Wildcard '*' in filename is invalid on Windows NTFS")
        self._init_git_identity(self.proj)
        (self.proj / "a*b.txt").write_text("old\n", encoding="utf-8")
        (self.proj / ".env").write_text("SECRET=LITERAL_PATHSPEC_GUARD\n", encoding="utf-8")
        _git(self.proj, "add", "-f", "a*b.txt", ".env", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "init wildcard file", ceiling=self._ceiling)

        (self.proj / "a*b.txt").write_text("updated_literal\n", encoding="utf-8")
        (self.proj / ".env").write_text("SECRET=LITERAL_PATHSPEC_LEAK_NEW\n", encoding="utf-8")
        merged, _, meta = dispatcher.build_prompt_with_contexts(
            "检查字面路径规格",
            [],
            repo_dir=str(self.proj),
            git_diff=True,
        )
        assert meta is not None
        self.assertTrue(meta["git_diff_included"])
        self.assertIn("+updated_literal", merged)
        self.assertNotIn("LITERAL_PATHSPEC_LEAK_NEW", merged)
        self.assertNotIn("LITERAL_PATHSPEC_GUARD", merged)

    def test_git_diff_ref_injection_and_blob_spec_guards(self) -> None:
        self._init_sample_git_repo()
        for bad_spec in ("@:README.md..HEAD:.env", ".env", "--output=/tmp/pwn"):
            with self.subTest(git_diff=bad_spec):
                with self.assertRaises(ValueError):
                    dispatcher.build_prompt_with_contexts(
                        "bad diff spec",
                        [],
                        repo_dir=str(self.proj),
                        git_diff=bad_spec,
                    )
        with self.assertRaises(ValueError):
            dispatcher.build_prompt_with_contexts("bad", [], git_diff=True)

    def test_parent_dir_named_credential_service_not_false_positived(self) -> None:
        parent = self._make_temp_dir(prefix="credential.service_")
        repo = parent / "myrepo"
        repo.mkdir()
        (repo / "main.py").write_text("OK = 'NOT_FALSE_POSITIVE'\n", encoding="utf-8")
        (repo / ".git").mkdir()
        (repo / ".git" / "config").write_text("[remote]\nurl=https://ghp_secret@example.com\n", encoding="utf-8")
        with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": _ceiling_for(repo)}):
            merged, _, meta = dispatcher.build_prompt_with_contexts("检查父目录误报", [], repo_dir=str(repo))
        assert meta is not None
        self.assertIn("NOT_FALSE_POSITIVE", merged)
        self.assertNotIn("ghp_secret", merged)
        # Direct context_files access to .git/config or .gitconfig must be blocked
        with self.assertRaises(ValueError):
            dispatcher.build_prompt_with_context_files("read git config", [str(repo / ".git" / "config")])

    def test_git_subdir_repo_dir_does_not_leak_parent_changes(self) -> None:
        self._init_git_identity(self.proj)
        sub = self.proj / "packages" / "subapp"
        sub.mkdir(parents=True)
        (self.proj / "outside.py").write_text("OUTSIDE_VAL = 1\n", encoding="utf-8")
        (sub / "inside.py").write_text("INSIDE_VAL = 1\n", encoding="utf-8")
        _git(self.proj, "add", "outside.py", "packages/subapp/inside.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "init monorepo", ceiling=self._ceiling)

        (self.proj / "outside.py").write_text("OUTSIDE_VAL = 'PARENT_CHANGE_LEAK'\n", encoding="utf-8")
        (self.proj / "outside_new.py").write_text("OUTSIDE_UNTRACKED_LEAK = True\n", encoding="utf-8")
        (sub / "inside.py").write_text("INSIDE_VAL = 'SUBDIR_CHANGE_OK'\n", encoding="utf-8")

        merged, attached, meta = dispatcher.build_prompt_with_contexts(
            "仅审查子目录改动",
            [],
            repo_dir=str(sub),
            git_diff=True,
        )
        assert meta is not None
        self.assertTrue(meta["is_git_repo"])
        self.assertTrue(meta["git_diff_included"])
        self.assertIn("SUBDIR_CHANGE_OK", merged)
        self.assertIn("inside.py", merged)
        self.assertNotIn("PARENT_CHANGE_LEAK", merged)
        self.assertNotIn("OUTSIDE_UNTRACKED_LEAK", merged)
        self.assertNotIn("outside.py", merged)

        sub_resolved = sub.resolve()
        for path_str in attached:
            self.assertTrue(dispatcher._is_subpath(Path(path_str).resolve(), sub_resolved))

    def test_symlink_intermediate_directory_escape_blocked(self) -> None:
        outside_root = self._make_temp_dir(prefix="gdd_outside_")
        outside_sensitive_dir = outside_root / ".aws"
        outside_sensitive_dir.mkdir()
        (outside_sensitive_dir / "config").write_text("AWS_SECRET=SYMLINK_AWS_LEAK\n", encoding="utf-8")

        outside_plain_dir = outside_root / "external_pkg"
        outside_plain_dir.mkdir()
        (outside_plain_dir / "escape.py").write_text("ESCAPED = 'SYMLINK_DIR_LEAK'\n", encoding="utf-8")

        outside_file = outside_root / "external_file.py"
        outside_file.write_text("ESCAPED_FILE = 'SYMLINK_FILE_LEAK'\n", encoding="utf-8")

        (self.proj / "safe.py").write_text("SAFE_LOCAL = 'INSIDE_OK'\n", encoding="utf-8")
        try:
            os.symlink(outside_sensitive_dir, self.proj / "link_aws", target_is_directory=True)
            os.symlink(outside_plain_dir, self.proj / "link_dir", target_is_directory=True)
            os.symlink(outside_file, self.proj / "link_file.py")
        except (OSError, NotImplementedError) as exc:
            self.skipTest(f"Symlink creation unsupported in current environment: {exc}")

        proj_resolved = self.proj.resolve()
        merged_plain, attached_plain, meta_plain = dispatcher.build_prompt_with_contexts(
            "检查非 Git 软链越界", [], repo_dir=str(self.proj)
        )
        assert meta_plain is not None
        self.assertFalse(meta_plain["is_git_repo"])
        self.assertIn("INSIDE_OK", merged_plain)
        for leak in ("SYMLINK_AWS_LEAK", "SYMLINK_DIR_LEAK", "SYMLINK_FILE_LEAK"):
            self.assertNotIn(leak, merged_plain)
        for path_str in attached_plain:
            self.assertTrue(dispatcher._is_subpath(Path(path_str).resolve(), proj_resolved))

        if HAS_GIT:
            self._init_git_identity(self.proj)
            _git(self.proj, "add", "safe.py", "link_aws", "link_dir", "link_file.py", ceiling=self._ceiling)
            _git(self.proj, "commit", "-m", "add symlinks", ceiling=self._ceiling)
            merged_git, attached_git, meta_git = dispatcher.build_prompt_with_contexts(
                "检查 Git 软链越界", [], repo_dir=str(self.proj)
            )
            assert meta_git is not None
            self.assertTrue(meta_git["is_git_repo"])
            self.assertIn("INSIDE_OK", merged_git)
            for leak in ("SYMLINK_AWS_LEAK", "SYMLINK_DIR_LEAK", "SYMLINK_FILE_LEAK"):
                self.assertNotIn(leak, merged_git)
            for path_str in attached_git:
                self.assertTrue(dispatcher._is_subpath(Path(path_str).resolve(), proj_resolved))

    def test_windows_guards_unc_appdata_and_no_resolve_before_validation(self) -> None:
        if HAS_GIT:
            self._init_sample_git_repo()
        else:
            self._init_sample_plain_repo()
        forbidden_win_paths = (
            "C:\\Windows\\System32",
            "C:\\Users\\..\\Windows\\System32",
            "\\\\?\\C:\\Windows\\System32",
            "C:\\ProgramData\\ssh",
            "C:\\Users\\Alice\\AppData\\Roaming\\GitHub CLI",
            "C:\\Users\\Alice\\AppData\\Local",
            "D:\\",
            "C:\\",
            "\\\\127.0.0.1\\c$\\Windows\\System32",
            "\\\\?\\UNC\\127.0.0.1\\c$\\ProgramData",
            "\\\\198.51.100.99\\share\\repo",
            "//198.51.100.99/share/repo",
            "\\\\.\\PhysicalDrive0",
        )
        with mock.patch.object(dispatcher, "IS_MACOS", False), mock.patch.object(dispatcher, "IS_WINDOWS", True):
            with self.assertRaises(ValueError) as ctx:
                dispatcher.normalize_tasks_input([{"prompt": "hi", "folder": str(self.proj)}])
            self.assertIn("repo_dir", str(ctx.exception))

            for bad_path in forbidden_win_paths:
                with self.subTest(path=bad_path):
                    with self.assertRaises(ValueError):
                        dispatcher.validate_mount_folder_path(bad_path)

            # normalize_tasks_input MUST reject UNC path BEFORE calling Path.resolve() (no SMB handshake!)
            with mock.patch.object(Path, "resolve", side_effect=AssertionError("Path.resolve called before UNC guard!")):
                with self.assertRaises(ValueError):
                    dispatcher.normalize_tasks_input(
                        [{"prompt": "unc test", "repo_dir": "\\\\198.51.100.99\\share\\repo"}]
                    )

            # Parallel tasks with repo_dir MUST work on Windows (1..4 tasks)
            second_task: dict[str, Any] = {"title": "安全审查", "prompt": "检查边界", "repo_dir": str(self.proj)}
            if HAS_GIT:
                second_task["git_diff"] = True
            specs = dispatcher.normalize_tasks_input(
                [
                    {"title": "架构审查", "prompt": "分析架构", "repo_dir": str(self.proj)},
                    second_task,
                ]
            )
            self.assertEqual(len(specs), 2)
            self.assertIsNotNone(specs[0]["repo_context"])
            self.assertIsNotNone(specs[1]["repo_context"])

    # ------------------------------------------------------------------
    # 2. Glob matching (ReDoS, char classes, anchoring, Windows slashes) & truncation
    # ------------------------------------------------------------------
    def test_match_repo_globs_edge_cases_and_redos_guard(self) -> None:
        # ** matches zero or more path segments when segment-bounded
        self.assertTrue(dispatcher._match_repo_globs("src/app.py", ["src/**/*.py"]))
        self.assertTrue(dispatcher._match_repo_globs("src/a/b/c.py", ["src/**/*.py"]))
        self.assertFalse(dispatcher._match_repo_globs("other/src/app.py", ["src/**/*.py"]))

        # Windows backslash style globs
        self.assertTrue(dispatcher._match_repo_globs("src/a/app.py", [r"src\**\*.py"]))
        self.assertTrue(dispatcher._match_repo_globs("src/app.py", [r".\src\*.py"]))

        # **/*.py matches root-level files as well as nested files
        self.assertTrue(dispatcher._match_repo_globs("setup.py", ["**/*.py"]))
        self.assertTrue(dispatcher._match_repo_globs("src/a/app.py", ["**/*.py"]))

        # Dot-prefixed directories must not have leading dots stripped
        self.assertTrue(dispatcher._match_repo_globs(".github/workflows/ci.yml", [".github/**"]))
        self.assertTrue(dispatcher._match_repo_globs(".github/CODEOWNERS", [".github/**"]))
        self.assertTrue(dispatcher._match_repo_globs(".agents/plugins/demo.json", [".agents/plugins/*.json"]))
        self.assertFalse(dispatcher._match_repo_globs(".agents/plugins/nested/demo.json", [".agents/plugins/*.json"]))

        # Trailing /** must not match a plain file of the same name
        self.assertFalse(dispatcher._match_repo_globs("bin/dispatch", ["bin/dispatch/**"]))
        self.assertTrue(dispatcher._match_repo_globs("bin/dispatch/run.py", ["bin/dispatch/**"]))

        # Non-slash-bounded foo**/bar.py must require '/' before bar.py
        self.assertTrue(dispatcher._match_repo_globs("foo/bar.py", ["foo**/bar.py"]))
        self.assertFalse(dispatcher._match_repo_globs("foobar.py", ["foo**/bar.py"]))

        # Root-anchored single-segment patterns (/package.json, ./*.py) must NOT match nested subdirs
        self.assertTrue(dispatcher._match_repo_globs("package.json", ["/package.json"]))
        self.assertFalse(dispatcher._match_repo_globs("packages/sub/package.json", ["/package.json"]))
        self.assertTrue(dispatcher._match_repo_globs("setup.py", ["./*.py"]))
        self.assertFalse(dispatcher._match_repo_globs("src/app.py", ["./*.py"]))

        # Root wildcard patterns "/" / "./" and repeated slashes "docs//"
        self.assertTrue(dispatcher._match_repo_globs("src/app.py", ["./"]))
        self.assertTrue(dispatcher._match_repo_globs("src/app.py", ["/"]))
        self.assertTrue(dispatcher._match_repo_globs("docs/guide.md", ["docs//"]))

        # Single-segment * must not cross '/'
        self.assertTrue(dispatcher._match_repo_globs("src/app.py", ["src/*.py"]))
        self.assertFalse(dispatcher._match_repo_globs("other/src/app.py", ["src/*.py"]))
        self.assertFalse(dispatcher._match_repo_globs("src/a/app.py", ["src/*.py"]))

        # Character class edge cases: trailing '-' in negated class & positive range [.-9] not crossing '/'
        self.assertTrue(dispatcher._match_repo_globs("main.py", ["*[!_-].py"]))
        self.assertFalse(dispatcher._match_repo_globs("foo-bar", ["foo[!.-]bar"]))
        self.assertTrue(dispatcher._match_repo_globs("foo.bar", ["foo[!+-]bar"]))
        self.assertFalse(dispatcher._match_repo_globs("foo/bar", ["foo[.-9]bar"]))
        self.assertTrue(dispatcher._match_repo_globs("foo5bar", ["foo[.-9]bar"]))

        # ReDoS guard: pathological repeated stars/globs must evaluate in milliseconds
        long_path = "src/components/dashboard/widgets/charts/timeseries/line_chart_renderer_v2.tsx"
        t0 = time.monotonic()
        self.assertFalse(dispatcher._match_repo_globs(long_path, ["************b"]))
        self.assertFalse(dispatcher._match_repo_globs(long_path, ["**/**/**/**/**/**/b"]))
        self.assertLess(time.monotonic() - t0, 0.25)

    def test_fully_gitignored_repo_does_not_fallback_to_os_walk(self) -> None:
        self._init_git_identity(self.proj)
        (self.proj / ".gitignore").write_text("*\n", encoding="utf-8")
        (self.proj / "hidden.py").write_text("SECRET_IGNORED = 'MUST_NOT_FALLBACK_WALK'\n", encoding="utf-8")

        merged, attached, meta = dispatcher.build_prompt_with_contexts("检查全忽略 Git 仓库", [], repo_dir=str(self.proj))
        assert meta is not None
        self.assertTrue(meta["is_git_repo"])
        self.assertEqual(meta["packed_files_count"], 0)
        self.assertEqual(attached, [])
        self.assertNotIn("MUST_NOT_FALLBACK_WALK", merged)

    def test_non_git_directory_preserves_dot_github_and_bin_and_case_insensitive_ignores(self) -> None:
        (self.proj / "notes.md").write_text("# Notes\nPlain dir works.\n", encoding="utf-8")
        (self.proj / ".env").write_text("SECRET=123\n", encoding="utf-8")
        (self.proj / "thumbs.db").write_text("junk\n", encoding="utf-8")
        (self.proj / "Dist").mkdir()
        (self.proj / "Dist" / "bundle.js").write_text("console.log('dist-ignored');\n", encoding="utf-8")
        (self.proj / ".github" / "workflows").mkdir(parents=True)
        (self.proj / ".github" / "workflows" / "ci.yml").write_text("name: CI\non: [push]\n", encoding="utf-8")
        (self.proj / "bin").mkdir()
        (self.proj / "bin" / "cli.mjs").write_text("#!/usr/bin/env node\nconsole.log('bin-ok');\n", encoding="utf-8")

        merged, _, meta = dispatcher.build_prompt_with_contexts("总结非 Git 目录", [], repo_dir=str(self.proj))
        assert meta is not None
        self.assertFalse(meta["is_git_repo"])
        self.assertIn("Plain dir works.", merged)
        self.assertIn(".github/workflows/ci.yml", merged)
        self.assertIn("bin/cli.mjs", merged)
        self.assertNotIn("SECRET=123", merged)
        self.assertNotIn("thumbs.db", merged)
        self.assertNotIn("dist-ignored", merged)

    def test_git_chinese_filename_untracked_subdir_priority_and_unborn_head(self) -> None:
        self._init_git_identity(self.proj)
        (self.proj / "README.md").write_text("# Readme\nBase doc.\n", encoding="utf-8")
        (self.proj / "src").mkdir()
        (self.proj / "src" / "base.py").write_text("BASE = 1\n", encoding="utf-8")
        _git(self.proj, "add", "README.md", "src/base.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "init", ceiling=self._ceiling)

        new_sub = self.proj / "新增子目录"
        new_sub.mkdir()
        (new_sub / "中文模块.py").write_text("LABEL = '中文未跟踪文件'\n", encoding="utf-8")

        merged, attached, meta = dispatcher.build_prompt_with_contexts("优先查看新增中文模块", [], repo_dir=str(self.proj))
        assert meta is not None
        self.assertTrue(meta["is_git_repo"])
        self.assertIn("新增子目录/中文模块.py", merged)
        self.assertEqual(Path(attached[0]).name, "中文模块.py")
        self.assertLess(
            merged.index("### 仓库文件：新增子目录/中文模块.py"),
            merged.index("### 仓库文件：README.md"),
        )

        # Unborn HEAD with staged file MUST genuinely include git diff!
        unborn_dir = self._make_temp_dir(prefix="gdd_unborn_")
        unborn_ceiling = _ceiling_for(unborn_dir)
        self._init_git_identity(unborn_dir)
        (unborn_dir / "draft.py").write_text("print('unborn-head-ok')\n", encoding="utf-8")
        _git(unborn_dir, "add", "draft.py", ceiling=unborn_ceiling)

        with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": unborn_ceiling}):
            merged_u, _, meta_u = dispatcher.build_prompt_with_contexts(
                "检查无提交仓库", [], repo_dir=str(unborn_dir), git_diff=True
            )
        assert meta_u is not None
        self.assertTrue(meta_u["is_git_repo"])
        self.assertTrue(meta_u["git_diff_included"])
        self.assertIn("+print('unborn-head-ok')", merged_u)

    def test_truncation_fences_backticks_and_git_diff_truncated_accuracy(self) -> None:
        # Part A: File containing ```python (4-backtick outer fence) truncated mid-file stays closed!
        self._init_git_identity(self.proj)
        md_body = "# Doc\n```python\n" + "".join(f"x_{i} = {i}\n" for i in range(60)) + "```\n"
        (self.proj / "README.md").write_text(md_body, encoding="utf-8")
        _git(self.proj, "add", "README.md", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "add fenced doc", ceiling=self._ceiling)

        with mock.patch.object(dispatcher, "MAX_CONTEXT_CHARS_PER_TASK", 650):
            merged_4bt, _, meta_4bt = dispatcher.build_prompt_with_contexts("测试4反引号截断", [], repo_dir=str(self.proj))
        assert meta_4bt is not None
        self.assertTrue(meta_4bt["truncated"])
        self.assertIn("````text", merged_4bt)
        self._assert_markdown_fences_closed(merged_4bt)

        # Part B: Diff budget truncation MUST set git_diff_truncated=True AND close fences!
        (self.proj / "README.md").write_text(
            "".join(f"line_{i:03d} = 'payload-content-for-diff-truncation'\n" for i in range(80)),
            encoding="utf-8",
        )
        with mock.patch.object(dispatcher, "MAX_CONTEXT_CHARS_PER_TASK", 600):
            merged_diff, _, meta_diff = dispatcher.build_prompt_with_contexts(
                "测试 diff 预算截断", [], repo_dir=str(self.proj), git_diff=True
            )
        assert meta_diff is not None
        self.assertTrue(meta_diff["git_diff_included"])
        self.assertTrue(meta_diff["git_diff_truncated"])
        self.assertTrue(meta_diff["truncated"])
        self._assert_markdown_fences_closed(merged_diff)

        # Part C: Clean repo exceeding MAX_REPO_FILES MUST report git_diff_truncated=False!
        clean_dir = self._make_temp_dir(prefix="gdd_clean61_")
        clean_ceiling = _ceiling_for(clean_dir)
        self._init_git_identity(clean_dir)
        for i in range(61):
            (clean_dir / f"f_{i:02d}.py").write_text(f"V = {i}\n", encoding="utf-8")
        _git(clean_dir, "add", ".", ceiling=clean_ceiling)
        _git(clean_dir, "commit", "-m", "61 files", ceiling=clean_ceiling)
        with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": clean_ceiling}):
            _, _, meta_clean = dispatcher.build_prompt_with_contexts(
                "干净仓库不误报diff截断", [], repo_dir=str(clean_dir), git_diff=True
            )
        assert meta_clean is not None
        self.assertFalse(meta_clean["git_diff_included"])
        self.assertFalse(meta_clean["git_diff_truncated"])
        self.assertTrue(meta_clean["truncated"])

    def test_normalize_tasks_input_overrides_mixed_batch_and_validation(self) -> None:
        if HAS_GIT:
            self._init_sample_git_repo()
        else:
            self._init_sample_plain_repo()

        specs = dispatcher.normalize_tasks_input(
            [
                {"title": "沿用全局", "prompt": "只看 Python"},
                {"title": "清空过滤", "prompt": "查看全部文件", "repo_globs": []},
            ],
            global_repo_dir=str(self.proj),
            global_repo_globs=["src/*.py"],
        )
        self.assertEqual(specs[0]["repo_context"]["packed_files_count"], 1)
        self.assertGreaterEqual(specs[1]["repo_context"]["packed_files_count"], 3)

        if HAS_GIT:
            # Mixed batch with global_git_diff="working" + sibling plain-QA task (no repo_dir) MUST NOT crash
            mixed = dispatcher.normalize_tasks_input(
                [
                    {"title": "审仓", "prompt": "分析变更", "repo_dir": str(self.proj)},
                    {"title": "普通问答", "prompt": "总结结论"},
                ],
                global_git_diff="working",
            )
            self.assertIsNotNone(mixed[0]["repo_context"])
            self.assertIsNone(mixed[1]["repo_context"])
        else:
            with self.assertRaises(ValueError) as ctx_git:
                dispatcher.normalize_tasks_input(
                    [{"title": "审仓", "prompt": "分析变更", "repo_dir": str(self.proj)}],
                    global_git_diff="working",
                )
            self.assertIn("git", str(ctx_git.exception).lower())

        # Bare string repo_globs must raise ValueError
        with self.assertRaises(ValueError):
            dispatcher.normalize_tasks_input(
                [{"prompt": "非法字符串", "repo_dir": str(self.proj), "repo_globs": "src/*.py"}]
            )
        with self.assertRaises(ValueError):
            dispatcher.normalize_tasks_input(
                [{"prompt": "非法全局字符串"}],
                global_repo_dir=str(self.proj),
                global_repo_globs="src/*.py",
            )

    # ------------------------------------------------------------------
    # 3. macOS extraction, Copy-table, failed turn, empty-heading anchor & submit recovery
    # ------------------------------------------------------------------
    def test_macos_extraction_code_widget_copy_table_failed_turn_and_crosstalk_guard(self) -> None:
        long_markdown = (
            "以下是为您整理的跨平台 Python 实现方案：\n\n"
            "```python\n"
            "def compute_checksum(items: list[int]) -> int:\n"
            "    return sum(v * 31 for v in items)\n"
            "```\n\n"
            "上述实现已验证无外部依赖。"
        )
        # Code-widget button with SHORT AXDescription ("Copy code") + LONG AXTitle Markdown (F-03!)
        code_button_node = {
            "role": "button",
            "ref_id": "b_code_answer",
            "name": long_markdown,
            "description": "Copy code",
            "native_id": {"value": "copy-button-copy-button-code-widget-download-button"},
            "children": [],
        }
        # Standalone 4-char "复制代码" button that must NEVER pollute markdown
        stray_copy_code_btn = {
            "role": "button",
            "name": "复制代码",
            "native_id": {"value": "copy-button-0"},
            "children": [],
        }
        short_step_button_node = {
            "role": "button",
            "ref_id": "b_step_1",
            "name": "已读取 src/app.py",
            "native_id": {"value": "thinkingBubbleHeader"},
            "children": [],
        }
        # Markdown table content group containing embedded "复制表格" button with nid="copy-button"!
        table_content_group = {
            "role": "group",
            "name": "### 审查表格\n| 项目 | 状态 |\n|---|---|\n| 安全 | 通过 |\n完整分析报告正文内容超过四十个字符用于核验。",
            "children": [
                {"role": "button", "name": "复制表格", "native_id": {"value": "copy-button"}, "children": []},
            ],
        }
        action_bar_group = {
            "role": "group",
            "children": [
                {"role": "button", "name": "Good response", "native_id": {"value": "thumb-up-unselected"}},
                {"role": "button", "name": "Copy response", "native_id": {"value": "copy-button"}},
            ],
        }

        def build_msg_scrollarea(
            assistant_items: list[dict[str, Any]],
            *,
            user_heading: str = "请编写校验和函数",
            include_action_bar: bool = True,
            extra_user_turns: int = 0,
            cell_name: str = "",
        ) -> dict[str, Any]:
            rows: list[dict[str, Any]] = []
            for idx in range(extra_user_turns):
                rows.append(
                    {
                        "role": "row",
                        "children": [
                            {
                                "role": "cell",
                                "children": [
                                    {"role": "group", "children": [{"role": "heading", "name": f"第一轮问题 {idx}"}]}
                                ],
                            }
                        ],
                    }
                )
                rows.append(
                    {
                        "role": "row",
                        "children": [
                            {
                                "role": "cell",
                                "children": [
                                    {"role": "group", "children": [{"role": "statictext", "name": "第一轮旧回答"}, action_bar_group]}
                                ],
                            }
                        ],
                    }
                )
            rows.append(
                {
                    "role": "row",
                    "children": [
                        {
                            "role": "cell",
                            "children": [
                                {"role": "group", "children": [{"role": "heading", "name": user_heading}]}
                            ],
                        }
                    ],
                }
            )
            asst_children = list(assistant_items)
            if include_action_bar:
                asst_children.append(action_bar_group)
            rows.append(
                {
                    "role": "row",
                    "children": [
                        {
                            "role": "cell",
                            "name": cell_name,
                            "children": [{"role": "group", "children": asst_children}],
                        }
                    ],
                }
            )
            return {"role": "scrollarea", "ref_id": "sa_messages", "children": [{"role": "group", "children": rows}]}

        def build_window_tree(msg_sa: dict[str, Any]) -> dict[str, Any]:
            return {
                "role": "window",
                "name": "Gemini",
                "children": [
                    {"role": "splitter", "value": "198"},
                    {
                        "role": "group",
                        "children": [
                            {
                                "role": "scrollarea",
                                "ref_id": "sa_input",
                                "children": [{"role": "textfield", "name": "问问 Gemini", "ref_id": "tf_1"}],
                            },
                            msg_sa,
                        ],
                    },
                ],
            }

        win_skel = build_window_tree({"role": "scrollarea", "ref_id": "sa_messages", "children": []})

        # Case 1: code-widget button with short AXDescription ("Copy code") + step + stray copy-code btn
        sa_case1 = build_msg_scrollarea([short_step_button_node, stray_copy_code_btn, code_button_node])
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": sa_case1}}),
        ):
            res1 = dispatcher.inspect_open_conversation("win-1", min_headings=1)
        self.assertTrue(res1["completed"])
        self.assertIn("def compute_checksum", res1["markdown"])
        self.assertNotEqual(res1["markdown"].strip(), "Copy code")
        self.assertNotIn("已读取 src/app.py", res1["markdown"])
        self.assertNotIn("复制代码", res1["markdown"])
        self.assertIn("已读取 src/app.py", res1["task_steps"])
        self.assertFalse(any("compute_checksum" in s for s in res1["task_steps"]))

        # Case 2: Embedded table "复制表格" button (nid="copy-button") must NOT drop body or false-complete!
        sa_table_streaming = build_msg_scrollarea([table_content_group], include_action_bar=False)
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(
                dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": sa_table_streaming}}
            ),
        ):
            self.assertFalse(dispatcher.inspect_open_conversation("win-1", min_headings=1)["completed"])

        sa_table_done = build_msg_scrollarea([table_content_group], include_action_bar=True)
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(
                dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": sa_table_done}}
            ),
        ):
            res_tbl = dispatcher.inspect_open_conversation("win-1", min_headings=1)
        self.assertTrue(res_tbl["completed"])
        self.assertIn("完整分析报告正文内容", res_tbl["markdown"])

        # Case 3: Empty/interrupted response with cell["name"] holding UI labels MUST NOT false-complete (F-04)
        sa_empty_ui = build_msg_scrollarea(
            [stray_copy_code_btn],
            include_action_bar=True,
            cell_name="显示思考过程 复制回答 好 不好",
        )
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": sa_empty_ui}}),
        ):
            res_empty = dispatcher.inspect_open_conversation("win-1", min_headings=1)
        self.assertFalse(res_empty["completed"])

        # Case 4: --root fails -> falls back to --window-id depth 16 (verify call sequence!)
        full_win_tree = build_window_tree(sa_case1)
        call_seq: list[tuple[Any, ...]] = []

        def _fallback_side_effect(*ad_args: Any, **kwargs: Any) -> dict[str, Any]:
            call_seq.append(ad_args)
            if "--root" in ad_args:
                return {"ok": False, "error": {"code": "TIMEOUT", "details": {"kind": "observation_incomplete"}}}
            if "--window-id" in ad_args:
                self.assertIn("16", ad_args)
                return {"ok": True, "data": {"tree": full_win_tree}}
            return {"ok": False}

        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(dispatcher, "_run_ad_read_retry", side_effect=_fallback_side_effect),
        ):
            res_fb = dispatcher.inspect_open_conversation("win-1", min_headings=1)
        self.assertTrue(res_fb["completed"])
        self.assertEqual(len(call_seq), 2)
        self.assertIn("--root", call_seq[0])
        self.assertIn("--window-id", call_seq[1])

        # Case 5: Oversized empty heading ("") in multi-task mode MUST reject mismatch if sidebar unselected (F-01)
        sa_empty_h = build_msg_scrollarea([code_button_node], user_heading="", extra_user_turns=1)
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": sa_empty_h}}),
            mock.patch.object(
                dispatcher,
                "list_top_sidebar_convs",
                return_value=[{"conv_id": "sidebar.conversation.c_target", "selected": False}],
            ),
        ):
            res_mismatch = dispatcher.inspect_open_conversation(
                "win-1",
                expected_prompt_prefix="任务B专属前缀",
                min_headings=2,
                expected_conv_id="sidebar.conversation.c_target",
            )
        self.assertFalse(res_mismatch["completed"])
        self.assertTrue(res_mismatch.get("mismatch"))

        # Case 6: Failed turn (chat.failedTurnErrorView) must immediately report failed=True with partial text
        sa_failed = build_msg_scrollarea(
            [
                {"role": "statictext", "name": "已完成的部分安全摘要", "children": []},
                {"role": "statictext", "name": "warning、出了点问题、请求已取消", "native_id": {"value": "chat.failedTurnErrorView"}, "children": []},
            ],
            include_action_bar=False,
        )
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": sa_failed}}),
        ):
            res_fail = dispatcher.inspect_open_conversation("win-1", min_headings=1)
        self.assertFalse(res_fail["completed"])
        self.assertTrue(res_fail["failed"])
        self.assertIn("请求已取消", res_fail["error"])
        self.assertIn("已完成的部分安全摘要", res_fail["partial_markdown"])

    def test_macos_large_prompt_delivered_unverified_recovery_and_failure_guards(self) -> None:
        unverified_ok = {
            "ok": False,
            "error": {
                "code": "APP_UNRESPONSIVE",
                "details": {
                    "kind": "post_action_verification",
                    "after_action": {
                        "action": "set-value",
                        "disposition": {"delivery": "delivered_unverified", "retry": "unsafe"},
                        "steps": [{"label": "AXValue", "outcome": "succeeded", "verified": False}],
                    },
                },
                "disposition": {"delivery": "delivered_unverified", "retry": "unsafe"},
            },
        }
        # Only earlier focus succeeded, last step failed -> MUST return False!
        unverified_partial_fail = {
            "ok": False,
            "error": {
                "code": "APP_UNRESPONSIVE",
                "details": {
                    "after_action": {
                        "steps": [
                            {"label": "focus", "outcome": "succeeded"},
                            {"label": "AXValue", "outcome": "failed"},
                        ],
                    },
                },
                "disposition": {"delivery": "delivered_unverified", "retry": "unsafe"},
            },
        }
        self.assertTrue(dispatcher._ad_action_delivered_unverified(unverified_ok))
        self.assertFalse(dispatcher._ad_action_delivered_unverified(unverified_partial_fail))

        skel_with_send = {
            "role": "window",
            "children": [
                {"role": "splitter"},
                {
                    "role": "group",
                    "children": [
                        {"role": "textfield", "name": "问问 Gemini", "ref_id": "@s1:e1"},
                        {"role": "button", "name": "提交", "native_id": {"value": "send_button"}, "ref_id": "@s1:e2"},
                    ],
                },
            ],
        }
        skel_with_stop = {
            "role": "window",
            "children": [
                {"role": "splitter"},
                {
                    "role": "group",
                    "children": [
                        {"role": "button", "name": "停止回答", "native_id": {"value": "stop_button"}, "ref_id": "@s2:e3"},
                    ],
                },
            ],
        }

        # Success path: assert exact 2 run_ad calls (1 set-value, 1 click — NEVER double set-value!)
        with (
            mock.patch.object(dispatcher, "_find_textfield_ref", return_value="@s0:e1"),
            mock.patch.object(dispatcher, "run_ad", side_effect=[unverified_ok, unverified_ok]) as m_ad,
            mock.patch.object(dispatcher, "get_window_skeleton", side_effect=[skel_with_send, skel_with_stop]),
            mock.patch.object(dispatcher.time, "sleep"),
        ):
            dispatcher._mac_submit_prompt_text("win-1", skel_with_send, "x" * 70_000)
        self.assertEqual(m_ad.call_count, 2)
        self.assertEqual(m_ad.call_args_list[0].args[0], "set-value")
        self.assertEqual(m_ad.call_args_list[1].args[0], "click")

        # Empty/broken skeleton after click MUST NOT false-positive as submitted!
        with (
            mock.patch.object(dispatcher, "_find_textfield_ref", return_value="@s0:e1"),
            mock.patch.object(dispatcher, "run_ad", side_effect=[unverified_ok, unverified_ok]),
            mock.patch.object(dispatcher, "get_window_skeleton", side_effect=[skel_with_send, {}, {}, {}, {}, {}]),
            mock.patch.object(dispatcher.time, "sleep"),
        ):
            with self.assertRaises(RuntimeError):
                dispatcher._mac_submit_prompt_text("win-1", skel_with_send, "x" * 70_000)

    # ------------------------------------------------------------------
    # 4. MCP protocol schema, non-array repo_globs guard & leading-dash guard
    # ------------------------------------------------------------------
    def test_mcp_schema_strict_validation_and_leading_dash_errors(self) -> None:
        resp_list = self._run_mcp_request({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        tools = {t["name"]: t for t in resp_list["result"]["tools"]}

        batch_props = tools["gemini_desktop_batch"]["inputSchema"]["properties"]
        task_props = batch_props["tasks"]["items"]["properties"]
        followup_props = tools["gemini_desktop_followup"]["inputSchema"]["properties"]

        for key in ("repo_dir", "repo_globs", "git_diff"):
            self.assertIn(key, batch_props)
            self.assertIn(key, task_props)
            self.assertIn(key, followup_props)

        for prop in (batch_props["git_diff"], task_props["git_diff"], followup_props["git_diff"]):
            self.assertIn("anyOf", prop)
            str_branch = [item for item in prop["anyOf"] if isinstance(item, dict) and item.get("type") == "string"]
            bool_branch = [item for item in prop["anyOf"] if isinstance(item, dict) and item.get("type") == "boolean"]
            self.assertEqual(len(bool_branch), 1)
            self.assertEqual(len(str_branch), 1)
            self.assertEqual(str_branch[0].get("minLength"), 1)

        checked_wait_tools = 0
        for tool in tools.values():
            props = (tool.get("inputSchema") or {}).get("properties") or {}
            if "wait_seconds" in props:
                self.assertEqual(props["wait_seconds"].get("maximum"), 120)
                checked_wait_tools += 1
        self.assertEqual(checked_wait_tools, 3)

        self._init_sample_plain_repo()
        error_cases = [
            (
                {
                    "name": "gemini_desktop_batch",
                    "arguments": {
                        "tasks": [{"prompt": "测试前导短横线拦截"}],
                        "repo_dir": str(self.proj),
                        "git_diff": "--output=/tmp/pwn",
                    },
                },
                "git_diff",
            ),
            (
                {
                    "name": "gemini_desktop_batch",
                    "arguments": {
                        "tasks": [{"prompt": "测试目录前导短横线拦截"}],
                        "repo_dir": "--output=/tmp/pwn",
                    },
                },
                "不存在",
            ),
            # P0-2: Non-array repo_globs MUST be rejected at MCP gateway, NEVER silently dropped!
            (
                {
                    "name": "gemini_desktop_batch",
                    "arguments": {
                        "tasks": [{"prompt": "只审公开接口"}],
                        "repo_dir": str(self.proj),
                        "repo_globs": "src/*.py",
                    },
                },
                "repo_globs",
            ),
            # P1-1: Whitespace git_diff MUST be rejected at MCP gateway!
            (
                {
                    "name": "gemini_desktop_followup",
                    "arguments": {
                        "conv_id": "sidebar.conversation.c_demo",
                        "prompt": "追问",
                        "repo_dir": str(self.proj),
                        "git_diff": "   ",
                    },
                },
                "git_diff",
            ),
        ]

        for idx, (params, expected_substr) in enumerate(error_cases, start=2):
            with self.subTest(case=params["arguments"]):
                resp_call = self._run_mcp_request(
                    {"jsonrpc": "2.0", "id": idx, "method": "tools/call", "params": params}
                )
                result = resp_call["result"]
                self.assertTrue(result.get("isError"), f"Expected isError=True, got: {resp_call!r}")
                content_text = "\n".join(str(item.get("text", "")) for item in (result.get("content") or []))
                self.assertIn(expected_substr, content_text)
                lowered = content_text.lower()
                self.assertNotIn("expected one argument", lowered)
                self.assertNotIn("unrecognized arguments", lowered)
                self.assertNotIn("usage:", lowered)
                self.assertNotIn("traceback", lowered)

    def test_windows_py39_junction_fallback_sidebar_uncertain_click_and_conv_id_guard(self) -> None:
        # 1) Windows Python 3.9-3.11 fallback via lstat().st_reparse_tag when os.path.isjunction is absent
        fake_junction = self.proj / "win_junction_dir"
        fake_regular = self.proj / "win_regular_file"
        fake_deleted = self.proj / "win_deleted_file"
        fake_denied = self.proj / "win_denied_file"

        class _StatObj:
            def __init__(self, tag: int) -> None:
                self.st_reparse_tag = tag

        def fake_lstat(p: str) -> Any:
            if p == str(fake_junction):
                return _StatObj(0xA0000003)  # IO_REPARSE_TAG_MOUNT_POINT
            if p == str(fake_regular):
                return _StatObj(0)
            if p == str(fake_deleted):
                raise FileNotFoundError(p)
            raise PermissionError(p)

        orig_isjunction = getattr(os.path, "isjunction", None)
        try:
            if hasattr(os.path, "isjunction"):
                delattr(os.path, "isjunction")
            with mock.patch.object(dispatcher, "IS_WINDOWS", True), \
                 mock.patch.object(Path, "is_symlink", return_value=False), \
                 mock.patch.object(os, "lstat", side_effect=fake_lstat):
                self.assertTrue(dispatcher._is_link_or_junction(fake_junction))
                self.assertFalse(dispatcher._is_link_or_junction(fake_regular))
                self.assertFalse(dispatcher._is_link_or_junction(fake_deleted))
                self.assertTrue(dispatcher._is_link_or_junction(fake_denied))
        finally:
            if orig_isjunction is not None:
                setattr(os.path, "isjunction", orig_isjunction)

        # 2) macOS agent-desktop 2.6 sidebar click delivery_uncertain (-25205) verification recovery
        uncertain_err = {
            "ok": False,
            "error": {
                "code": "ACTION_FAILED",
                "details": {"ax_error": -25205, "operation": "AXPress"},
                "disposition": {"delivery": "delivery_uncertain", "retry": "unsafe"},
            },
        }
        cached_before = [
            {"conv_id": "sidebar.conversation.c_target", "title": "T", "ref_id": "@ref:1", "selected": False}
        ]
        verified_selected = [
            {"conv_id": "sidebar.conversation.c_target", "title": "T", "ref_id": "@ref:2", "selected": True}
        ]
        verified_unselected = [
            {"conv_id": "sidebar.conversation.c_target", "title": "T", "ref_id": "@ref:2", "selected": False}
        ]
        with mock.patch.object(dispatcher, "IS_WINDOWS", False), \
             mock.patch.object(dispatcher, "run_ad", return_value=uncertain_err), \
             mock.patch.object(dispatcher, "list_top_sidebar_convs", return_value=verified_selected), \
             mock.patch.object(dispatcher.time, "sleep"):
            self.assertTrue(
                dispatcher.select_sidebar_conversation(
                    "w-1", "sidebar.conversation.c_target", cached_list=cached_before
                )
            )
        with mock.patch.object(dispatcher, "IS_WINDOWS", False), \
             mock.patch.object(dispatcher, "run_ad", return_value=uncertain_err), \
             mock.patch.object(dispatcher, "list_top_sidebar_convs", return_value=verified_unselected), \
             mock.patch.object(dispatcher.time, "sleep"):
            self.assertFalse(
                dispatcher.select_sidebar_conversation(
                    "w-1", "sidebar.conversation.c_target", cached_list=cached_before
                )
            )

        # 3) inspect_open_conversation must check expected_conv_id even when expected_prompt_prefix is empty
        fake_skel = {
            "role": "window",
            "name": "Gemini",
            "children": [
                {"role": "splitter", "value": "198"},
                {
                    "role": "group",
                    "children": [
                        {
                            "role": "scrollarea",
                            "ref_id": "sa_input",
                            "children": [{"role": "textfield", "name": "问问 Gemini", "ref_id": "@s:tf"}],
                        },
                        {"role": "scrollarea", "ref_id": "@s:msg_sa", "children": []},
                    ],
                },
            ],
        }
        fake_msg_tree = {
            "role": "scrollarea",
            "ref_id": "@s:msg_sa",
            "children": [
                {
                    "role": "group",
                    "children": [
                        {
                            "role": "row",
                            "children": [
                                {
                                    "role": "cell",
                                    "children": [
                                        {"role": "group", "children": [{"role": "heading", "name": "Other prompt"}]}
                                    ],
                                }
                            ],
                        },
                        {
                            "role": "row",
                            "children": [
                                {
                                    "role": "cell",
                                    "children": [
                                        {
                                            "role": "group",
                                            "children": [
                                                {"role": "statictext", "name": "Wrong sibling answer"},
                                                {
                                                    "role": "group",
                                                    "children": [
                                                        {
                                                            "role": "button",
                                                            "native_id": {"value": "copy-button"},
                                                            "name": "Copy response",
                                                        }
                                                    ],
                                                },
                                            ],
                                        }
                                    ],
                                }
                            ],
                        },
                    ],
                }
            ],
        }
        with mock.patch.object(dispatcher, "IS_MACOS", True), \
             mock.patch.object(dispatcher, "IS_WINDOWS", False), \
             mock.patch.object(dispatcher, "get_window_skeleton", return_value=fake_skel), \
             mock.patch.object(dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": fake_msg_tree}}), \
             mock.patch.object(
                 dispatcher,
                 "list_top_sidebar_convs",
                 return_value=[{"conv_id": "sidebar.conversation.c_other", "selected": True}],
             ):
            mismatch = dispatcher.inspect_open_conversation(
                "w-1", expected_conv_id="sidebar.conversation.c_target"
            )
            self.assertFalse(mismatch.get("completed"))
            self.assertTrue(mismatch.get("mismatch"))

        # 4) User prompt row whose elided heading carries nid="copy-button-copy-button" (real >64KB repo_dir prompt)
        elided_user_tree = {
            "role": "scrollarea",
            "ref_id": "@s:msg_sa",
            "children": [
                {
                    "role": "group",
                    "children": [
                        {
                            "role": "row",
                            "children": [
                                {
                                    "role": "cell",
                                    "children": [
                                        {
                                            "role": "group",
                                            "children": [
                                                {
                                                    "role": "heading",
                                                    "native_id": {"value": "copy-button-copy-button"},
                                                }
                                            ],
                                        }
                                    ],
                                }
                            ],
                        },
                        {
                            "role": "row",
                            "children": [
                                {
                                    "role": "cell",
                                    "children": [
                                        {
                                            "role": "group",
                                            "children": [
                                                {
                                                    "role": "button",
                                                    "native_id": {"value": "copy-button-code-widget-copy-button"},
                                                    "name": "**PASS**\n| 项 | 结论 |\n|---|---|\n| 1 | OK |",
                                                },
                                                {
                                                    "role": "group",
                                                    "children": [
                                                        {
                                                            "role": "button",
                                                            "native_id": {"value": "copy-button"},
                                                            "name": "Copy response",
                                                        }
                                                    ],
                                                },
                                            ],
                                        }
                                    ],
                                }
                            ],
                        },
                    ],
                }
            ],
        }
        with mock.patch.object(dispatcher, "IS_MACOS", True), \
             mock.patch.object(dispatcher, "IS_WINDOWS", False), \
             mock.patch.object(dispatcher, "get_window_skeleton", return_value=fake_skel), \
             mock.patch.object(dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": elided_user_tree}}), \
             mock.patch.object(
                 dispatcher,
                 "list_top_sidebar_convs",
                 return_value=[{"conv_id": "sidebar.conversation.c_target", "selected": True}],
             ):
            ok_elided = dispatcher.inspect_open_conversation(
                "w-1",
                expected_prompt_prefix="超长代码库提示词",
                expected_conv_id="sidebar.conversation.c_target",
            )
            self.assertTrue(ok_elided.get("completed"))
            self.assertIn("**PASS**", ok_elided.get("markdown", ""))

        # 5) 24-char prefix disambiguation for parallel tasks with shared opening boilerplate
        self.assertFalse(
            dispatcher._prompt_prefix_matches(
                "请作为严苛的独立代码复审专家，审计任务A的差异",
                "请作为严苛的独立代码复审专家，审计任务B的差异",
            )
        )
        self.assertTrue(
            dispatcher._prompt_prefix_matches(
                "请作为严苛的独立代码复审专家，审计任务A的差异",
                "请作为严苛的独立代码复审专家，审计…",
            )
        )

    # ------------------------------------------------------------------
    # 5. Windows 11 ARM64 live-verified regressions (PS 5.1, BOM, output/context UNC, ARM64 Python)
    # ------------------------------------------------------------------
    def test_windows_ps51_array_unwrapping_and_textfield_whitelist(self) -> None:
        captured: list[tuple[str, dict[str, str] | None]] = []

        def fake_uia_ps(win_id: str, ps_body: str, timeout_sec: float = 12.0, env_vars: dict[str, str] | None = None) -> str:
            captured.append((ps_body, env_vars))
            return "OK"

        with mock.patch.object(dispatcher, "_win_uia_ps", side_effect=fake_uia_ps):
            self.assertTrue(dispatcher._win_invoke_button("w-1", ("发送", "Send")))
            self.assertTrue(dispatcher._win_set_textfield_via_uia("w-1", "hello windows"))

        self.assertEqual(len(captured), 2)
        btn_ps, btn_env = captured[0]
        tf_ps, tf_env = captured[1]
        self.assertNotIn("@($env:GDD_BUTTON_NAMES_JSON | ConvertFrom-Json)", btn_ps)
        self.assertIn("foreach ($item in ($env:GDD_BUTTON_NAMES_JSON | ConvertFrom-Json))", btn_ps)
        self.assertNotIn("@($env:GDD_TF_NAMES_JSON | ConvertFrom-Json)", tf_ps)
        self.assertIn("foreach ($item in ($env:GDD_TF_NAMES_JSON | ConvertFrom-Json))", tf_ps)
        assert btn_env is not None and tf_env is not None
        self.assertIn("为 Gemini 输入提示", json.loads(tf_env["GDD_TF_NAMES_JSON"]))

        # Preferred textfield picker & probe allowlist must include Chinese Win11 Gemini.exe Edit name
        picked = dispatcher._pick_preferred_textfield(
            [
                {"name": "搜索对话内容", "ref_id": "@s:search"},
                {"name": "为 Gemini 输入提示", "ref_id": "@s:prompt"},
            ]
        )
        self.assertEqual(picked, "@s:prompt")
        self.assertIn("为 Gemini 输入提示", dispatcher.SAFE_UI_LABELS)

        # Windows background auto-launch must include official %LOCALAPPDATA%\Google\Gemini\Gemini.exe
        fake_local = self.proj / "LocalAppData"
        official_exe = fake_local / "Google" / "Gemini" / "Gemini.exe"
        official_exe.parent.mkdir(parents=True)
        official_exe.write_text("stub", encoding="utf-8")
        with (
            mock.patch.object(dispatcher, "IS_MACOS", False),
            mock.patch.object(dispatcher, "IS_WINDOWS", True),
            mock.patch.dict(os.environ, {"LOCALAPPDATA": str(fake_local)}),
            mock.patch.object(dispatcher.subprocess, "Popen") as m_popen,
        ):
            dispatcher._launch_gemini_background()
        self.assertEqual(m_popen.call_count, 1)
        self.assertEqual(m_popen.call_args.args[0], [str(official_exe)])

    def test_cmd_run_strips_utf8_bom_from_stdin_and_tasks_file(self) -> None:
        import io

        class _StopAfterParse(Exception):
            pass

        bom_payload = '\ufeff[{"title":"BOM测试","prompt":"hello"}]'
        tasks_file = self.proj / "tasks_bom.json"
        tasks_file.write_bytes(bom_payload.encode("utf-8"))

        for mode_label, ns in (
            (
                "stdin",
                dispatcher.argparse.Namespace(
                    tasks_stdin=True,
                    tasks_file=None,
                    tasks_json=None,
                    prompt=None,
                    keep_history=False,
                    mode=None,
                    model=None,
                    folder=None,
                    repo_dir=None,
                    repo_glob=None,
                    git_diff=None,
                    no_wait=True,
                    timeout=30,
                ),
            ),
            (
                "file",
                dispatcher.argparse.Namespace(
                    tasks_stdin=False,
                    tasks_file=str(tasks_file),
                    tasks_json=None,
                    prompt=None,
                    keep_history=False,
                    mode=None,
                    model=None,
                    folder=None,
                    repo_dir=None,
                    repo_glob=None,
                    git_diff=None,
                    no_wait=True,
                    timeout=30,
                ),
            ),
            (
                "json_arg",
                dispatcher.argparse.Namespace(
                    tasks_stdin=False,
                    tasks_file=None,
                    tasks_json=bom_payload,
                    prompt=None,
                    keep_history=False,
                    mode=None,
                    model=None,
                    folder=None,
                    repo_dir=None,
                    repo_glob=None,
                    git_diff=None,
                    no_wait=True,
                    timeout=30,
                ),
            ),
        ):
            with self.subTest(source=mode_label):
                with (
                    mock.patch.object(sys, "stdin", io.StringIO(bom_payload)),
                    mock.patch.object(
                        dispatcher, "normalize_tasks_input", side_effect=_StopAfterParse("parsed")
                    ) as m_norm,
                ):
                    with self.assertRaises(_StopAfterParse):
                        dispatcher.cmd_run(ns)
                self.assertEqual(m_norm.call_args.args[0], [{"title": "BOM测试", "prompt": "hello"}])

    def test_output_file_and_context_files_windows_guards_and_no_unc_resolve(self) -> None:
        forbidden_outputs = (
            "C:\\Windows\\System32\\evil.md",
            "C:\\ProgramData\\evil.md",
            "C:\\Users\\Alice\\AppData\\Roaming\\evil.md",
            "C:\\Users\\Alice\\AppData\\Local\\evil.md",
            "C:\\Users\\Alice\\Documents\\WindowsPowerShell\\Microsoft.PowerShell_profile.ps1",
            "C:\\Users\\Alice\\Documents\\PowerShell\\profile.ps1",
            "\\\\198.51.100.99\\share\\out.md",
            "//198.51.100.99/share/out.md",
            "\\\\.\\PhysicalDrive0",
        )
        with mock.patch.object(dispatcher, "IS_MACOS", False), mock.patch.object(dispatcher, "IS_WINDOWS", True):
            for bad_out in forbidden_outputs:
                with self.subTest(output_file=bad_out):
                    with self.assertRaises(ValueError):
                        dispatcher.validate_output_file_path(bad_out)

            # Both validate_output_file_path and build_prompt_with_context_files MUST block UNC BEFORE Path.resolve()
            with mock.patch.object(Path, "resolve", side_effect=AssertionError("Path.resolve called before UNC guard!")):
                with self.assertRaises(ValueError):
                    dispatcher.validate_output_file_path("\\\\198.51.100.99\\share\\out.md")
                with self.assertRaises(ValueError):
                    dispatcher.build_prompt_with_context_files("read unc", ["\\\\198.51.100.99\\share\\notes.txt"])
                with self.assertRaises(ValueError):
                    dispatcher.build_prompt_with_context_files("read device", ["\\\\.\\PhysicalDrive0"])

    def test_mcp_windows_arm64_python_dir_resolution(self) -> None:
        # 1) Verify version/arch directory regex & ranking logic via Node directly
        js_check = r"""
const fs = require('node:fs');
const src = fs.readFileSync(process.argv[1], 'utf8');
const fnMatch = src.match(/function parsePythonVersionDir[\s\S]*?\n\}/);
const dirFilterMatch = src.match(/const dirs = fs\.readdirSync\(root\)\.filter\(([^;]+)\);/);
if (!fnMatch || !dirFilterMatch) process.exit(2);
const parsePythonVersionDir = eval(`(${fnMatch[0]})`);
const filterFn = eval(dirFilterMatch[1]);
const names = ['Python312-arm64', 'Python312-32', 'Python311', 'Python313-64', 'NotPython'];
const matched = names.filter(filterFn);
if (!matched.includes('Python312-arm64') || !matched.includes('Python313-64') || matched.includes('NotPython')) {
  console.error('BAD_MATCH', matched);
  process.exit(3);
}
if (!(parsePythonVersionDir('Python313-64') > parsePythonVersionDir('Python312-arm64'))) {
  console.error('BAD_VERSION_ORDER');
  process.exit(4);
}
if (!(parsePythonVersionDir('Python312-arm64') > 0)) {
  console.error('BAD_ARM64_SCORE');
  process.exit(5);
}
console.log('OK');
"""
        cp = subprocess.run(
            ["node", "-e", js_check, str(REPO_ROOT / "scripts" / "mcp-server.mjs")],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=True,
            timeout=15,
        )
        self.assertEqual(cp.stdout.strip(), "OK")

        # 2) On live Windows, prove minimal PATH (with WindowsApps stub only) still finds real Python via Phase 1
        if sys.platform == "win32":
            local_app = os.environ.get("LOCALAPPDATA", "")
            node_dir = str(Path(shutil.which("node") or "node").resolve().parent)
            win_apps = os.path.join(local_app, "Microsoft", "WindowsApps")
            sys32 = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32")
            min_env = os.environ.copy()
            min_env.pop("PYTHON_BIN", None)
            min_env["PATH"] = os.pathsep.join([win_apps, sys32, node_dir])
            req = json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": 99,
                    "method": "tools/call",
                    "params": {"name": "gemini_desktop_wait", "arguments": {"job_id": "../../bad"}},
                },
                ensure_ascii=False,
            ) + "\n"
            cp_win = subprocess.run(
                ["node", str(REPO_ROOT / "scripts" / "mcp-server.mjs")],
                input=req,
                text=True,
                encoding="utf-8",
                errors="replace",
                capture_output=True,
                timeout=20,
                check=True,
                env=min_env,
            )
            lines = [ln for ln in cp_win.stdout.splitlines() if ln.strip()]
            self.assertTrue(lines, f"Empty stdout in minimal PATH test; stderr={cp_win.stderr!r}")
            resp = json.loads(lines[0])
            text = "\n".join(str(x.get("text", "")) for x in (resp.get("result", {}).get("content") or []))
            self.assertIn("无效的任务批次编号", text)
            self.assertNotIn("Microsoft Store", text)

    # ------------------------------------------------------------------
    # 6. Disjoint-folder Task-mode concurrency, shortcut approval cards & slow chip polling
    # ------------------------------------------------------------------
    def test_macos_multi_folder_disjoint_allowed_and_overlapping_blocked(self) -> None:
        dir_a = self._make_temp_dir(prefix="gdd_fold_a_")
        dir_b = self._make_temp_dir(prefix="gdd_fold_b_")
        dir_a_sub = dir_a / "nested_sub"
        dir_a_sub.mkdir()

        with mock.patch.object(dispatcher, "IS_MACOS", True), mock.patch.object(dispatcher, "IS_WINDOWS", False):
            # 1) Two strictly disjoint folders with mixed Neon + Carbon -> ALLOWED
            specs = dispatcher.normalize_tasks_input(
                [
                    {"title": "目录A", "prompt": "分析A", "mode": "task", "model": "neon", "folder": str(dir_a)},
                    {"title": "目录B", "prompt": "分析B", "mode": "task", "model": "carbon", "folder": str(dir_b)},
                ]
            )
            self.assertEqual(len(specs), 2)
            self.assertEqual(specs[0]["mode"], "task")
            self.assertEqual(specs[1]["mode"], "task")
            self.assertEqual(specs[0]["folder"], str(dir_a))
            self.assertEqual(specs[1]["folder"], str(dir_b))

            # 2) Identical folder paths -> BLOCKED
            with self.assertRaises(ValueError):
                dispatcher.normalize_tasks_input(
                    [
                        {"prompt": "任务1", "folder": str(dir_a)},
                        {"prompt": "任务2", "folder": str(dir_a)},
                    ]
                )

            # 3) Parent-child overlapping folders (both parent->child and child->parent) -> BLOCKED
            with self.assertRaises(ValueError):
                dispatcher.normalize_tasks_input(
                    [
                        {"prompt": "父目录", "folder": str(dir_a)},
                        {"prompt": "子目录", "folder": str(dir_a_sub)},
                    ]
                )
            with self.assertRaises(ValueError):
                dispatcher.normalize_tasks_input(
                    [
                        {"prompt": "子目录", "folder": str(dir_a_sub)},
                        {"prompt": "父目录", "folder": str(dir_a)},
                    ]
                )

            # 4) Identical short folder names (case-insensitive) & broadcast global_folder -> BLOCKED
            with self.assertRaises(ValueError):
                dispatcher.normalize_tasks_input(
                    [
                        {"prompt": "任务1", "folder": "Desktop"},
                        {"prompt": "任务2", "folder": "desktop"},
                    ]
                )
            with self.assertRaises(ValueError):
                dispatcher.normalize_tasks_input(
                    [{"prompt": "任务1"}, {"prompt": "任务2"}],
                    global_folder=str(dir_a),
                )

            # 5) Runtime defense-in-depth: short-name alias resolving inside disallowed_folders -> BLOCKED BEFORE CLICK
            fake_proc = mock.MagicMock()
            fake_proc.poll.return_value = 0
            menu_entries = [
                {"name": "NestedAlias", "value": str(dir_a_sub), "resolved": str(dir_a_sub.resolve()), "ref_id": "@m:1"}
            ]
            with (
                mock.patch.object(dispatcher, "detect_attached_folder", return_value=None),
                mock.patch.object(dispatcher, "_open_folder_menu_macos", return_value=(fake_proc, menu_entries)),
                mock.patch.object(dispatcher, "_dismiss_folder_menu_macos") as m_dismiss,
                mock.patch.object(dispatcher, "run_ad") as m_click,
            ):
                with self.assertRaises(ValueError) as ctx_overlap:
                    dispatcher.attach_folder_macos(
                        "w-1",
                        "NestedAlias",
                        skel={"role": "window", "children": []},
                        disallowed_folders=[str(dir_a.resolve())],
                    )
                self.assertIn("父子包含", str(ctx_overlap.exception))
                m_dismiss.assert_called_once()
                m_click.assert_not_called()

    def test_macos_approval_detection_shortcut_buttons_and_prompt_extraction(self) -> None:
        # Exact AX tree shape captured live from macOS Gemini.app Task mode on external drive backup alert
        win_skel = {
            "role": "window",
            "name": "Gemini",
            "children": [
                {"role": "splitter", "value": "198"},
                {
                    "role": "group",
                    "children": [
                        {"role": "scrollarea", "ref_id": "sa_in", "children": [{"role": "textfield", "name": "接下来做什么？"}]},
                        {"role": "scrollarea", "ref_id": "sa_msg", "children": []},
                    ],
                },
            ],
        }
        approval_msg_tree = {
            "role": "scrollarea",
            "ref_id": "sa_msg",
            "children": [
                {
                    "role": "group",
                    "children": [
                        {
                            "role": "row",
                            "children": [
                                {
                                    "role": "cell",
                                    "children": [
                                        {"role": "group", "children": [{"role": "heading", "name": "只读查看当前挂载目录"}]}
                                    ],
                                }
                            ],
                        },
                        {
                            "role": "row",
                            "children": [
                                {
                                    "role": "cell",
                                    "name": "正在等待输入",
                                    "children": [
                                        {
                                            "role": "group",
                                            "children": [
                                                {
                                                    "role": "group",
                                                    "name": "Backup can’t be completed",
                                                    "children": [
                                                        {"role": "heading", "name": "Backup can’t be completed"},
                                                        {
                                                            "role": "statictext",
                                                            "name": "“Gemini” is on a drive that doesn’t support backups",
                                                        },
                                                        {
                                                            "role": "button",
                                                            "name": "停止，键盘快捷键为 Escape",
                                                            "native_id": {"value": "tab_stop_停止"},
                                                            "states": [],
                                                        },
                                                        {
                                                            "role": "button",
                                                            "name": "继续，键盘快捷键为 Command Return",
                                                            "native_id": {"value": "tab_stop_继续"},
                                                            "states": [],
                                                        },
                                                    ],
                                                },
                                                {"role": "statictext", "name": "正在等待输入"},
                                            ],
                                        }
                                    ],
                                }
                            ],
                        },
                    ],
                }
            ],
        }
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(dispatcher, "_run_ad_read_retry", return_value={"ok": True, "data": {"tree": approval_msg_tree}}),
        ):
            snap = dispatcher.inspect_open_conversation("w-1", min_headings=1)

        self.assertFalse(snap["completed"])
        self.assertTrue(snap["needs_approval"])
        self.assertIn("继续，键盘快捷键为 Command Return", snap["approval_buttons"])
        self.assertIn("Backup can’t be completed", snap["approval_prompt"])

        # public_job_view must surface structured approval_required & next_action for Swarm bridge workers
        view = dispatcher.public_job_view(
            {
                "job_id": "20261202-224000-abc123",
                "status": "needs_approval",
                "mode": "task",
                "model": "mixed",
                "folder": None,
                "focus_preserved": True,
                "tasks": [
                    {
                        "index": 1,
                        "title": "目录A",
                        "conv_id": "sidebar.conversation.c_111",
                        "mode": "task",
                        "model": "Neon",
                        "folder": "/tmp/a",
                        "status": "completed",
                        "markdown": "done",
                        "duration_sec": 12.0,
                    },
                    {
                        "index": 2,
                        "title": "目录B",
                        "conv_id": "sidebar.conversation.c_222",
                        "mode": "task",
                        "model": "Carbon",
                        "folder": "/tmp/b",
                        "status": "needs_approval",
                        "approval_buttons": snap["approval_buttons"],
                        "approval_prompt": snap["approval_prompt"],
                        "duration_sec": None,
                    },
                ],
            }
        )
        self.assertEqual(view["folders"], ["/tmp/a", "/tmp/b"])
        self.assertEqual(len(view["approval_required"]), 1)
        self.assertEqual(view["approval_required"][0]["index"], 2)
        self.assertIn("Backup can’t be completed", view["approval_required"][0]["approval_prompt"])
        self.assertIn("20261202-224000-abc123", view["next_action"])

    def test_macos_attach_folder_polls_slow_chip_render(self) -> None:
        dir_a = self._make_temp_dir(prefix="gdd_chip_")
        fake_proc = mock.MagicMock()
        fake_proc.poll.return_value = 0
        menu_entries = [{"name": dir_a.name, "value": str(dir_a), "resolved": str(dir_a.resolve()), "ref_id": "@m:chip"}]
        # Initial check (detach? None), then 2 slow polls returning None, then 3rd poll detects mounted chip!
        detect_seq = [None, None, None, dir_a.name]
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "detect_attached_folder", side_effect=detect_seq),
            mock.patch.object(dispatcher, "_open_folder_menu_macos", return_value=(fake_proc, menu_entries)),
            mock.patch.object(dispatcher, "run_ad", return_value={"ok": True}),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value={"role": "window", "children": []}),
            mock.patch.object(dispatcher.time, "sleep"),
        ):
            attached_path, _ = dispatcher.attach_folder_macos("w-1", str(dir_a), skel={"role": "window", "children": []})
        self.assertEqual(attached_path, str(dir_a.resolve()))

    # ------------------------------------------------------------------
    # 7. M1: .env template exemptions & Seatbelt 7 toolchain dir guards
    # ------------------------------------------------------------------
    def test_env_template_exemptions_and_strict_secret_blocks(self) -> None:
        self._init_git_identity(self.proj)
        (self.proj / "README.md").write_text("# Env Template Test\n", encoding="utf-8")
        (self.proj / ".env.example").write_text("PUBLIC_HOST=localhost\n", encoding="utf-8")
        (self.proj / ".env.sample").write_text("SAMPLE_MODE=dev\n", encoding="utf-8")
        (self.proj / ".env.template").write_text("TEMPLATE_PORT=8080\n", encoding="utf-8")
        (self.proj / "config").mkdir()
        (self.proj / "config" / ".ENV.EXAMPLE").write_text("UPPER_TEMPLATE=1\n", encoding="utf-8")

        # True secret files that MUST stay strictly blocked
        (self.proj / ".env").write_text("REAL_SECRET=do-not-leak-1\n", encoding="utf-8")
        (self.proj / ".env.local").write_text("LOCAL_SECRET=do-not-leak-2\n", encoding="utf-8")
        (self.proj / ".env.production").write_text("PROD_SECRET=do-not-leak-3\n", encoding="utf-8")
        (self.proj / ".env.example.local").write_text("EX_LOCAL=do-not-leak-4\n", encoding="utf-8")
        (self.proj / ".env.example.bak").write_text("EX_BAK=do-not-leak-5\n", encoding="utf-8")
        (self.proj / ".ssh").mkdir()
        (self.proj / ".ssh" / ".env.example").write_text("SSH_DIR_LEAK=do-not-leak-6\n", encoding="utf-8")
        (self.proj / "secrets").mkdir()
        (self.proj / "secrets" / ".env.template").write_text("SECRETS_DIR_LEAK=do-not-leak-7\n", encoding="utf-8")

        # Direct _is_sensitive_path assertions
        for allowed in (
            ".env.example",
            ".env.sample",
            ".env.template",
            "config/.ENV.EXAMPLE",
            "/tmp/proj/.Env.Sample",
            r"C:\proj\.env.TEMPLATE",
            ".venv/bin/python",
        ):
            self.assertFalse(dispatcher._is_sensitive_path(allowed), f"Should allow template {allowed}")

        for blocked in (
            ".env",
            ".env/foo.txt",
            ".env/.env.example",
            "sub/.env/bar.txt",
            r"sub\.env\bar.txt",
            ".env.local",
            ".env.production",
            ".env.example.local",
            ".env.example.bak",
            ".envrc",
            "prod.env",
            ".ssh/.env.example",
            "secrets/.env.template",
            "api_key/.env.sample",
            ".env.example/nested.txt",
        ):
            self.assertTrue(dispatcher._is_sensitive_path(blocked), f"Should block sensitive path {blocked}")

        # context_files allows .env.example/.env.sample/.env.template and blocks .env / .env.example.local / .ssh/.env.example
        merged_ctx, attached_ctx = dispatcher.build_prompt_with_context_files(
            "检查模板",
            [
                str(self.proj / ".env.example"),
                str(self.proj / ".env.sample"),
                str(self.proj / ".env.template"),
            ],
        )
        self.assertEqual(len(attached_ctx), 3)
        self.assertIn("PUBLIC_HOST=localhost", merged_ctx)
        self.assertIn("SAMPLE_MODE=dev", merged_ctx)
        self.assertIn("TEMPLATE_PORT=8080", merged_ctx)

        for bad_ctx in (
            self.proj / ".env",
            self.proj / ".env.local",
            self.proj / ".env.example.local",
            self.proj / ".ssh" / ".env.example",
            self.proj / "secrets" / ".env.template",
        ):
            with self.assertRaises(ValueError):
                dispatcher.build_prompt_with_context_files("坏文件", [str(bad_ctx)])

        # Symlink .env.example -> .env MUST be blocked in both context_files and repo_dir
        if sys.platform != "win32":
            sym_dir = self.proj / "symcheck"
            sym_dir.mkdir()
            sym_link = sym_dir / ".env.example"
            sym_link.symlink_to(self.proj / ".env")
            with self.assertRaises(ValueError):
                dispatcher.build_prompt_with_context_files("符号链接逃逸", [str(sym_link)])

        # Git repo_dir + git_diff: allows .env.{example,sample,template} & blocks all 7+ sensitive variants
        _git(
            self.proj,
            "add",
            "README.md",
            ".env.example",
            ".env.sample",
            ".env.template",
            "config/.ENV.EXAMPLE",
            ceiling=self._ceiling,
        )
        _git(self.proj, "commit", "-m", "init templates", ceiling=self._ceiling)
        (self.proj / ".env.example").write_text("PUBLIC_HOST=0.0.0.0\n", encoding="utf-8")
        _git(
            self.proj,
            "add",
            "-f",
            ".env",
            ".env.local",
            ".env.production",
            ".env.example.local",
            ".env.example.bak",
            ".ssh/.env.example",
            "secrets/.env.template",
            ".env.example",
            ceiling=self._ceiling,
        )
        merged_repo, _, meta = dispatcher.build_prompt_with_contexts(
            "审查环境模板变更",
            [],
            repo_dir=str(self.proj),
            git_diff="staged",
        )
        assert meta is not None
        self.assertTrue(meta["git_diff_included"])
        self.assertIn("+PUBLIC_HOST=0.0.0.0", merged_repo)
        self.assertIn("SAMPLE_MODE=dev", merged_repo)
        self.assertIn("TEMPLATE_PORT=8080", merged_repo)
        self.assertIn("UPPER_TEMPLATE=1", merged_repo)
        for leak in (
            "do-not-leak-1",
            "do-not-leak-2",
            "do-not-leak-3",
            "do-not-leak-4",
            "do-not-leak-5",
            "do-not-leak-6",
            "do-not-leak-7",
        ):
            self.assertNotIn(leak, merged_repo)
        self.assertGreaterEqual(meta["skipped_sensitive_count"], 7)

        # Renaming a committed .env -> .env.example MUST still be blocked in git_diff (old path is sensitive)
        _git(self.proj, "commit", "-m", "commit secrets for rename test", ceiling=self._ceiling)
        (self.proj / "renamed_dir").mkdir(exist_ok=True)
        _git(self.proj, "mv", "-f", ".env", "renamed_dir/.env.example", ceiling=self._ceiling)
        (self.proj / "renamed_dir" / ".env.example").write_text("SAFE_NOW=1\n", encoding="utf-8")
        _git(self.proj, "add", "renamed_dir/.env.example", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "rename env to env.example", ceiling=self._ceiling)
        merged_ren, _, meta_ren = dispatcher.build_prompt_with_contexts(
            "检查重命名",
            [],
            repo_dir=str(self.proj),
            git_diff="HEAD~1..HEAD",
        )
        assert meta_ren is not None
        self.assertNotIn("do-not-leak-1", merged_ren)
        self.assertGreaterEqual(meta_ren["skipped_sensitive_diff_count"], 1)

    def test_validate_mount_folder_blocks_seven_seatbelt_toolchain_dirs(self) -> None:
        fake_home = self._make_temp_dir(prefix="gdd_home_")
        with mock.patch.object(dispatcher.Path, "home", return_value=fake_home):
            for blocked_name in (".local", ".npm", ".nvm", ".cache", ".cargo", ".bun", ".deno"):
                top_dir = fake_home / blocked_name
                sub_dir = top_dir / "bin" / "nested"
                sub_dir.mkdir(parents=True, exist_ok=True)
                with self.assertRaises(ValueError, msg=f"Must block ~/{blocked_name}"):
                    dispatcher.validate_mount_folder_path(str(top_dir))
                with self.assertRaises(ValueError, msg=f"Must block ~/{blocked_name}/bin/nested"):
                    dispatcher.validate_mount_folder_path(str(sub_dir))

            if sys.platform == "darwin":
                with self.assertRaises(ValueError):
                    dispatcher.validate_mount_folder_path(str(fake_home / ".Local" / "share"))

            # Normal slot dir under $HOME MUST remain allowed
            slot_dir = fake_home / "gemini-slots" / "slot-1"
            slot_dir.mkdir(parents=True, exist_ok=True)
            self.assertEqual(dispatcher.validate_mount_folder_path(str(slot_dir)), str(slot_dir.resolve()))

    def test_paths_overlap_case_insensitive_on_macos_and_windows(self) -> None:
        # [M-8] macOS APFS & Windows are case-insensitive; os.path.normcase is a no-op on macOS
        with mock.patch.object(dispatcher, "IS_MACOS", True), mock.patch.object(dispatcher, "IS_WINDOWS", False):
            self.assertTrue(dispatcher._paths_overlap("/Users/Alice/Project", "/Users/Alice/project/sub"))
            self.assertTrue(dispatcher._paths_overlap("/Users/Alice/Project", "/users/alice/PROJECT"))
            self.assertTrue(dispatcher._paths_overlap("/Users/Alice/Project/sub", "/Users/Alice/project"))
            self.assertFalse(dispatcher._paths_overlap("/Users/Alice/Project", "/Users/Alice/project2"))
            self.assertFalse(dispatcher._paths_overlap("/Users/Alice/Project", "/Users/Bob/Project"))

        # Linux remains case-sensitive
        with mock.patch.object(dispatcher, "IS_MACOS", False), mock.patch.object(dispatcher, "IS_WINDOWS", False):
            self.assertFalse(dispatcher._paths_overlap("/home/alice/Project", "/home/alice/project/sub"))
            self.assertTrue(dispatcher._paths_overlap("/home/alice/Project", "/home/alice/Project/sub"))

    def test_atomic_write_json_rejects_nan_and_inf(self) -> None:
        # [M-7] Non-finite floats must never be serialized into JSON state files
        target = self.proj / "state_guard.json"
        initial = {"ok": True, "value": 42}
        dispatcher.atomic_write_json(target, initial)
        self.assertEqual(json.loads(target.read_text(encoding="utf-8")), initial)

        for bad_val in (float("nan"), float("inf"), float("-inf")):
            with self.assertRaises(ValueError, msg=f"atomic_write_json must reject {bad_val!r}"):
                dispatcher.atomic_write_json(target, {"bad": bad_val})

        # Existing file must stay intact and zero leftover .tmp files
        self.assertEqual(json.loads(target.read_text(encoding="utf-8")), initial)
        leftover_tmps = [p for p in self.proj.iterdir() if p.name.endswith(".tmp")]
        self.assertEqual(leftover_tmps, [])


if __name__ == "__main__":
    unittest.main()
