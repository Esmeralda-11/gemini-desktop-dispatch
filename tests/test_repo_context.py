#!/usr/bin/env python3
"""Regression unit tests for v1.3.0 P0/P1 fixes across dispatcher.py and mcp-server.mjs."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import dispatcher  # noqa: E402


def _tmp_base_dir() -> str | None:
    return "/tmp" if Path("/tmp").is_dir() else None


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
        self._tmp = tempfile.TemporaryDirectory(dir=self._tmp_base)
        self.proj = Path(self._tmp.name)
        self._ceiling = _ceiling_for(self.proj)
        self._env_patch = mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": self._ceiling})
        self._env_patch.start()

    def tearDown(self) -> None:
        self._env_patch.stop()
        self._tmp.cleanup()

    def _init_git_identity(self, repo_path: Path | None = None) -> None:
        target = repo_path or self.proj
        _git(target, "init", ceiling=self._ceiling)
        _git(target, "config", "user.email", "test@example.com", ceiling=self._ceiling)
        _git(target, "config", "user.name", "Test User", ceiling=self._ceiling)

    def _init_sample_git_repo(self) -> None:
        self._init_git_identity(self.proj)
        (self.proj / ".gitignore").write_text("ignored_dir/\n*.log\n", encoding="utf-8")
        (self.proj / "README.md").write_text("# Sample Project\nHello world.\n", encoding="utf-8")
        (self.proj / "src").mkdir()
        (self.proj / "src" / "app.py").write_text("def add(a, b):\n    return a + b\n", encoding="utf-8")
        (self.proj / "src" / "utils.js").write_text("export const x = 1;\n", encoding="utf-8")
        # Sensitive, ignored, and binary files that MUST NEVER be leaked
        (self.proj / ".env").write_text("API_SECRET=super-secret-value\n", encoding="utf-8")
        (self.proj / "credentials.json").write_text('{"token":"leak"}\n', encoding="utf-8")
        (self.proj / "node_modules").mkdir()
        (self.proj / "node_modules" / "pkg.js").write_text("module.exports = 1;\n", encoding="utf-8")
        (self.proj / "ignored_dir").mkdir()
        (self.proj / "ignored_dir" / "temp.py").write_text("print('ignored')\n", encoding="utf-8")
        (self.proj / "src" / "blob.dat").write_bytes(b"\x00\x01\x02binarydata")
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
        cp = subprocess.run(
            ["node", str(REPO_ROOT / "scripts" / "mcp-server.mjs")],
            input=req,
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            timeout=15,
            check=True,
            env=os.environ.copy(),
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
        self.assertIsNotNone(meta)
        assert meta is not None
        self.assertTrue(meta["is_git_repo"])
        self.assertGreaterEqual(meta["skipped_sensitive_count"], 2)
        self.assertIn("README.md", merged)
        self.assertIn("src/app.py", merged)
        self.assertNotIn("super-secret-value", merged)
        self.assertNotIn("credentials.json", merged)
        self.assertNotIn("node_modules", merged)
        self.assertNotIn("ignored_dir/temp.py", merged)
        self.assertNotIn("print('ignored')", merged)
        self.assertNotIn("binarydata", merged)
        self.assertTrue(any(p.endswith("app.py") for p in attached))

    def test_git_diff_filters_sensitive_files_staged_working_and_commit_range(self) -> None:
        self._init_git_identity(self.proj)
        (self.proj / "README.md").write_text("# Clean Repo\nInitial.\n", encoding="utf-8")
        (self.proj / "src").mkdir()
        (self.proj / "src" / "app.py").write_text("def add(a, b):\n    return a + b\n", encoding="utf-8")
        _git(self.proj, "add", "README.md", "src/app.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "initial clean commit", ceiling=self._ceiling)

        env_secret = "ENV_SECRET_TOKEN_987654"
        cred_secret = "CRED_CLIENT_SECRET_123456"
        tf_secret = "TFSTATE_DB_PASSWORD_555666"

        (self.proj / ".env").write_text(f"API_KEY={env_secret}\n", encoding="utf-8")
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
            "credentials.json",
            "terraform.tfstate",
            "src/app.py",
            ceiling=self._ceiling,
        )

        # 1) git_diff="staged" must never leak staged secrets
        merged_staged, _, meta_staged = dispatcher.build_prompt_with_contexts(
            "请审查暂存改动",
            [],
            repo_dir=str(self.proj),
            git_diff="staged",
        )
        assert meta_staged is not None
        self.assertTrue(meta_staged["git_diff_included"])
        self.assertIn("+    return a + b + 10", merged_staged)
        for secret in (env_secret, cred_secret, tf_secret):
            self.assertNotIn(secret, merged_staged)
        self.assertGreaterEqual(meta_staged["skipped_sensitive_count"], 3)

        # 2) git_diff=True (working) must never leak staged or unstaged secrets
        (self.proj / "README.md").write_text("# Clean Repo\nWorking edit.\n", encoding="utf-8")
        merged_work, _, meta_work = dispatcher.build_prompt_with_contexts(
            "请审查工作区改动",
            [],
            repo_dir=str(self.proj),
            git_diff=True,
        )
        assert meta_work is not None
        self.assertTrue(meta_work["git_diff_included"])
        self.assertIn("+    return a + b + 10", merged_work)
        self.assertIn("+Working edit.", merged_work)
        for secret in (env_secret, cred_secret, tf_secret):
            self.assertNotIn(secret, merged_work)
        self.assertGreaterEqual(meta_work["skipped_sensitive_count"], 3)

        # 3) Commit secrets, then delete them in the next commit and inspect HEAD~1..HEAD
        _git(self.proj, "add", "-A", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "accidentally commit secrets", ceiling=self._ceiling)

        _git(self.proj, "rm", ".env", "credentials.json", "terraform.tfstate", ceiling=self._ceiling)
        (self.proj / "src" / "app.py").write_text("def add(a, b):\n    return a + b + 20\n", encoding="utf-8")
        _git(self.proj, "add", "src/app.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "remove committed secrets", ceiling=self._ceiling)

        merged_range, _, meta_range = dispatcher.build_prompt_with_contexts(
            "请审查历史提交范围",
            [],
            repo_dir=str(self.proj),
            git_diff="HEAD~1..HEAD",
        )
        assert meta_range is not None
        self.assertTrue(meta_range["git_diff_included"])
        self.assertIn("+    return a + b + 20", merged_range)
        for secret in (env_secret, cred_secret, tf_secret):
            self.assertNotIn(secret, merged_range)
        self.assertGreaterEqual(meta_range["skipped_sensitive_count"], 3)

    def test_git_diff_ref_injection_and_blob_spec_guards(self) -> None:
        self._init_sample_git_repo()
        for bad_spec in (
            "@:README.md..HEAD:.env",
            ".env",
            "--output=/tmp/pwn",
        ):
            with self.subTest(git_diff=bad_spec):
                with self.assertRaises(ValueError):
                    dispatcher.build_prompt_with_contexts(
                        "bad diff spec",
                        [],
                        repo_dir=str(self.proj),
                        git_diff=bad_spec,
                    )

        # git_diff without repo_dir must fail clearly
        with self.assertRaises(ValueError):
            dispatcher.build_prompt_with_contexts("bad", [], git_diff=True)

    def test_git_subdir_repo_dir_does_not_leak_parent_changes(self) -> None:
        self._init_git_identity(self.proj)
        sub = self.proj / "packages" / "subapp"
        sub.mkdir(parents=True)
        (self.proj / "outside.py").write_text("OUTSIDE_VAL = 1\n", encoding="utf-8")
        (sub / "inside.py").write_text("INSIDE_VAL = 1\n", encoding="utf-8")
        _git(self.proj, "add", "outside.py", "packages/subapp/inside.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "init monorepo", ceiling=self._ceiling)

        # Modify both parent-level file and subdir file, plus add an untracked outside file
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
        self.assertNotIn("outside_new.py", merged)

        sub_resolved = sub.resolve()
        for path_str in attached:
            self.assertTrue(
                dispatcher._is_subpath(Path(path_str).resolve(), sub_resolved),
                f"Attached path escaped subdir repo_dir: {path_str}",
            )

    def test_symlink_intermediate_directory_escape_blocked(self) -> None:
        outside_tmp = tempfile.TemporaryDirectory(dir=self._tmp_base)
        self.addCleanup(outside_tmp.cleanup)
        outside_root = Path(outside_tmp.name)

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

        # Non-Git directory traversal must never follow intermediate dir or file symlinks outside repo_root
        merged_plain, attached_plain, meta_plain = dispatcher.build_prompt_with_contexts(
            "检查非 Git 软链越界",
            [],
            repo_dir=str(self.proj),
        )
        assert meta_plain is not None
        self.assertFalse(meta_plain["is_git_repo"])
        self.assertIn("INSIDE_OK", merged_plain)
        self.assertNotIn("SYMLINK_AWS_LEAK", merged_plain)
        self.assertNotIn("SYMLINK_DIR_LEAK", merged_plain)
        self.assertNotIn("SYMLINK_FILE_LEAK", merged_plain)
        for path_str in attached_plain:
            self.assertTrue(dispatcher._is_subpath(Path(path_str).resolve(), proj_resolved))

        # Git repo mode must also refuse symlink escape
        self._init_git_identity(self.proj)
        _git(self.proj, "add", "safe.py", "link_aws", "link_dir", "link_file.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "add symlinks", ceiling=self._ceiling)

        merged_git, attached_git, meta_git = dispatcher.build_prompt_with_contexts(
            "检查 Git 软链越界",
            [],
            repo_dir=str(self.proj),
        )
        assert meta_git is not None
        self.assertTrue(meta_git["is_git_repo"])
        self.assertIn("INSIDE_OK", merged_git)
        self.assertNotIn("SYMLINK_AWS_LEAK", merged_git)
        self.assertNotIn("SYMLINK_DIR_LEAK", merged_git)
        self.assertNotIn("SYMLINK_FILE_LEAK", merged_git)
        for path_str in attached_git:
            self.assertTrue(dispatcher._is_subpath(Path(path_str).resolve(), proj_resolved))

    def test_windows_guards_and_parallel_repo_dir(self) -> None:
        self._init_sample_git_repo()
        forbidden_win_paths = (
            "C:\\Windows\\System32",
            "C:\\Users\\..\\Windows\\System32",
            "\\\\?\\C:\\Windows\\System32",
            "C:\\ProgramData\\ssh",
            "D:\\",
            "C:\\",
        )
        with mock.patch.object(dispatcher, "IS_MACOS", False), mock.patch.object(dispatcher, "IS_WINDOWS", True):
            # folder on Windows should fail with helpful hint pointing to repo_dir / git_diff
            with self.assertRaises(ValueError) as ctx:
                dispatcher.normalize_tasks_input([{"prompt": "hi", "folder": str(self.proj)}])
            self.assertIn("repo_dir", str(ctx.exception))

            # Windows system root, traversal, extended-length prefix, and ProgramData guards
            for bad_path in forbidden_win_paths:
                with self.subTest(path=bad_path):
                    with self.assertRaises(ValueError):
                        dispatcher.validate_mount_folder_path(bad_path)

            # Parallel tasks with repo_dir MUST work on Windows (1..4 tasks)
            specs = dispatcher.normalize_tasks_input(
                [
                    {"title": "架构审查", "prompt": "分析架构", "repo_dir": str(self.proj)},
                    {"title": "安全审查", "prompt": "检查边界", "repo_dir": str(self.proj), "git_diff": True},
                ]
            )
            self.assertEqual(len(specs), 2)
            self.assertIsNotNone(specs[0]["repo_context"])
            self.assertIsNotNone(specs[1]["repo_context"])

    # ------------------------------------------------------------------
    # 2. Glob matching, ignore rules, encoding & budget truncation (P1)
    # ------------------------------------------------------------------
    def test_match_repo_globs_edge_cases(self) -> None:
        # ** matches zero or more path segments
        self.assertTrue(dispatcher._match_repo_globs("src/app.py", ["src/**/*.py"]))
        self.assertTrue(dispatcher._match_repo_globs("src/a/b/c.py", ["src/**/*.py"]))
        self.assertFalse(dispatcher._match_repo_globs("other/src/app.py", ["src/**/*.py"]))

        # **/*.py matches root-level files as well as nested files
        self.assertTrue(dispatcher._match_repo_globs("setup.py", ["**/*.py"]))
        self.assertTrue(dispatcher._match_repo_globs("src/a/app.py", ["**/*.py"]))

        # Dot-prefixed directories must not have leading dots stripped
        self.assertTrue(dispatcher._match_repo_globs(".github/workflows/ci.yml", [".github/**"]))
        self.assertTrue(dispatcher._match_repo_globs(".github/CODEOWNERS", [".github/**"]))
        self.assertTrue(dispatcher._match_repo_globs(".agents/plugins/demo.json", [".agents/plugins/*.json"]))
        self.assertFalse(dispatcher._match_repo_globs(".agents/plugins/nested/demo.json", [".agents/plugins/*.json"]))

        # Single-segment * must not cross '/' or match deeper/other prefixes
        self.assertTrue(dispatcher._match_repo_globs("src/app.py", ["src/*.py"]))
        self.assertFalse(dispatcher._match_repo_globs("other/src/app.py", ["src/*.py"]))
        self.assertFalse(dispatcher._match_repo_globs("src/a/app.py", ["src/*.py"]))

    def test_repo_globs_filtering_end_to_end(self) -> None:
        self._init_sample_git_repo()
        merged, _, meta = dispatcher.build_prompt_with_contexts(
            "只看 Python 代码",
            [],
            repo_dir=str(self.proj),
            repo_globs=["src/*.py"],
        )
        assert meta is not None
        self.assertEqual(meta["packed_files_count"], 1)
        self.assertIn("src/app.py", merged)
        self.assertNotIn("src/utils.js", merged)

    def test_fully_gitignored_repo_does_not_fallback_to_os_walk(self) -> None:
        self._init_git_identity(self.proj)
        (self.proj / ".gitignore").write_text("*\n", encoding="utf-8")
        (self.proj / "hidden.py").write_text("SECRET_IGNORED = 'MUST_NOT_FALLBACK_WALK'\n", encoding="utf-8")

        merged, attached, meta = dispatcher.build_prompt_with_contexts(
            "检查全忽略 Git 仓库",
            [],
            repo_dir=str(self.proj),
        )
        assert meta is not None
        self.assertTrue(meta["is_git_repo"])
        self.assertEqual(meta["packed_files_count"], 0)
        self.assertEqual(meta["total_matched_files"], 0)
        self.assertEqual(attached, [])
        self.assertNotIn("MUST_NOT_FALLBACK_WALK", merged)
        self.assertNotIn("hidden.py", merged)

    def test_non_git_directory_preserves_dot_github_and_bin(self) -> None:
        (self.proj / "notes.md").write_text("# Notes\nPlain dir works.\n", encoding="utf-8")
        (self.proj / ".env").write_text("SECRET=123\n", encoding="utf-8")
        (self.proj / ".github" / "workflows").mkdir(parents=True)
        (self.proj / ".github" / "workflows" / "ci.yml").write_text("name: CI\non: [push]\n", encoding="utf-8")
        (self.proj / "bin").mkdir()
        (self.proj / "bin" / "cli.mjs").write_text("#!/usr/bin/env node\nconsole.log('bin-ok');\n", encoding="utf-8")

        merged, _, meta = dispatcher.build_prompt_with_contexts(
            "总结非 Git 目录",
            [],
            repo_dir=str(self.proj),
        )
        assert meta is not None
        self.assertFalse(meta["is_git_repo"])
        self.assertIn("Plain dir works.", merged)
        self.assertIn(".github/workflows/ci.yml", merged)
        self.assertIn("name: CI", merged)
        self.assertIn("bin/cli.mjs", merged)
        self.assertIn("bin-ok", merged)
        self.assertNotIn("SECRET=123", merged)

    def test_git_chinese_filename_untracked_subdir_priority_and_unborn_head(self) -> None:
        # Part A: Chinese filename inside a newly created untracked subdir decoded & ranked first
        self._init_git_identity(self.proj)
        (self.proj / "README.md").write_text("# Readme\nBase doc.\n", encoding="utf-8")
        (self.proj / "src").mkdir()
        (self.proj / "src" / "base.py").write_text("BASE = 1\n", encoding="utf-8")
        _git(self.proj, "add", "README.md", "src/base.py", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "init", ceiling=self._ceiling)

        new_sub = self.proj / "新增子目录"
        new_sub.mkdir()
        cn_file = new_sub / "中文模块.py"
        cn_file.write_text("LABEL = '中文未跟踪文件'\n", encoding="utf-8")

        merged, attached, meta = dispatcher.build_prompt_with_contexts(
            "优先查看新增中文模块",
            [],
            repo_dir=str(self.proj),
        )
        assert meta is not None
        self.assertTrue(meta["is_git_repo"])
        self.assertIn("新增子目录/中文模块.py", merged)
        self.assertIn("中文未跟踪文件", merged)
        self.assertTrue(attached, "Expected packed files")
        self.assertEqual(Path(attached[0]).name, "中文模块.py")
        self.assertLess(
            merged.index("### 仓库文件：新增子目录/中文模块.py"),
            merged.index("### 仓库文件：README.md"),
        )

        # Part B: Unborn HEAD (fresh git init with zero commits) must not crash
        unborn_tmp = tempfile.TemporaryDirectory(dir=self._tmp_base)
        self.addCleanup(unborn_tmp.cleanup)
        unborn_dir = Path(unborn_tmp.name)
        unborn_ceiling = _ceiling_for(unborn_dir)
        self._init_git_identity(unborn_dir)
        (unborn_dir / "draft.py").write_text("print('unborn-head-ok')\n", encoding="utf-8")
        _git(unborn_dir, "add", "draft.py", ceiling=unborn_ceiling)
        (unborn_dir / "extra.py").write_text("EXTRA = 2\n", encoding="utf-8")

        with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": unborn_ceiling}):
            merged_u, _, meta_u = dispatcher.build_prompt_with_contexts(
                "检查无提交仓库",
                [],
                repo_dir=str(unborn_dir),
                git_diff=True,
            )
        assert meta_u is not None
        self.assertTrue(meta_u["is_git_repo"])
        self.assertIn("draft.py", merged_u)
        self.assertIn("unborn-head-ok", merged_u)

    def test_tiny_budget_truncation_closes_markdown_fences_and_sets_truncated(self) -> None:
        # Part A: Trigger overview_section truncation with a tiny total budget
        self._init_git_identity(self.proj)
        (self.proj / "src").mkdir()
        for i in range(25):
            (self.proj / "src" / f"long_module_filename_example_{i:02d}.py").write_text(
                f"VALUE_{i} = {i}\n",
                encoding="utf-8",
            )
        _git(self.proj, "add", "src", ceiling=self._ceiling)
        _git(self.proj, "commit", "-m", "add many files", ceiling=self._ceiling)

        with mock.patch.object(dispatcher, "MAX_CONTEXT_CHARS_PER_TASK", 260):
            merged_ov, _, meta_ov = dispatcher.build_prompt_with_contexts(
                "测试 overview 截断",
                [],
                repo_dir=str(self.proj),
            )
        assert meta_ov is not None
        self.assertTrue(meta_ov["truncated"])
        self._assert_markdown_fences_closed(merged_ov)

        # Part B: Trigger diff_section truncation after overview_section fits
        diff_tmp = tempfile.TemporaryDirectory(dir=self._tmp_base)
        self.addCleanup(diff_tmp.cleanup)
        diff_dir = Path(diff_tmp.name)
        diff_ceiling = _ceiling_for(diff_dir)
        self._init_git_identity(diff_dir)
        (diff_dir / "app.py").write_text("x = 1\n", encoding="utf-8")
        _git(diff_dir, "add", "app.py", ceiling=diff_ceiling)
        _git(diff_dir, "commit", "-m", "init", ceiling=diff_ceiling)
        (diff_dir / "app.py").write_text(
            "".join(f"line_{idx:03d} = 'payload-content-for-diff-truncation'\n" for idx in range(80)),
            encoding="utf-8",
        )

        with (
            mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": diff_ceiling}),
            mock.patch.object(dispatcher, "MAX_CONTEXT_CHARS_PER_TASK", 550),
        ):
            merged_diff, _, meta_diff = dispatcher.build_prompt_with_contexts(
                "测试 diff 截断",
                [],
                repo_dir=str(diff_dir),
                git_diff=True,
            )
        assert meta_diff is not None
        self.assertTrue(meta_diff["git_diff_included"])
        self.assertTrue(meta_diff["truncated"])
        self._assert_markdown_fences_closed(merged_diff)

    def test_normalize_tasks_input_repo_globs_override_and_validation(self) -> None:
        self._init_sample_git_repo()

        # Task-level repo_globs: [] must override global_repo_globs instead of falling back
        specs = dispatcher.normalize_tasks_input(
            [
                {"title": "沿用全局", "prompt": "只看 Python"},
                {"title": "清空过滤", "prompt": "查看全部文件", "repo_globs": []},
            ],
            global_repo_dir=str(self.proj),
            global_repo_globs=["src/*.py"],
        )
        self.assertEqual(len(specs), 2)
        self.assertEqual(specs[0]["repo_context"]["packed_files_count"], 1)
        self.assertIn("src/app.py", specs[0]["full_prompt"])
        self.assertNotIn("src/utils.js", specs[0]["full_prompt"])

        self.assertGreaterEqual(specs[1]["repo_context"]["packed_files_count"], 3)
        self.assertIn("src/utils.js", specs[1]["full_prompt"])
        self.assertIn("README.md", specs[1]["full_prompt"])

        # Passing a bare string for repo_globs (task-level or global-level) must raise ValueError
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
    # 3. macOS code-block button extraction & --window-id fallback (P0-6 / P0-8)
    # ------------------------------------------------------------------
    def test_macos_code_block_button_extraction_task_steps_and_fallback(self) -> None:
        long_markdown = (
            "以下是为您整理的跨平台 Python 实现方案，包含完整类型标注与说明：\n\n"
            "```python\n"
            "def compute_checksum(items: list[int]) -> int:\n"
            "    total = 0\n"
            "    for value in items:\n"
            "        total += value * 31\n"
            "    return total\n"
            "```\n\n"
            "上述实现已验证无外部依赖，可直接用于回归测试。"
        )
        code_button_node = {
            "role": "button",
            "ref_id": "b_code_answer",
            "name": long_markdown,
            "native_id": {"value": "copy-button-copy-button-code-widget-download-button"},
            "children": [],
        }
        short_step_button_node = {
            "role": "button",
            "ref_id": "b_step_1",
            "name": "已读取 src/app.py",
            "native_id": {"value": "thinkingBubbleHeader"},
            "children": [],
        }
        action_bar_group = {
            "role": "group",
            "children": [
                {"role": "button", "name": "Good response", "native_id": {"value": "thumb-up-unselected"}},
                {"role": "button", "name": "Copy response", "native_id": {"value": "copy-button"}},
            ],
        }

        def build_msg_scrollarea(assistant_items: list[dict[str, Any]]) -> dict[str, Any]:
            return {
                "role": "scrollarea",
                "ref_id": "sa_messages",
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
                                                    {"role": "heading", "name": "请编写校验和函数"},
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
                                                "children": [*assistant_items, action_bar_group],
                                            }
                                        ],
                                    }
                                ],
                            },
                        ],
                    }
                ],
            }

        def build_window_tree(msg_sa: dict[str, Any]) -> dict[str, Any]:
            return {
                "role": "window",
                "name": "Gemini",
                "children": [
                    {"role": "splitter", "value": "198"},
                    {
                        "role": "group",
                        "children": [
                            {"role": "scrollarea", "ref_id": "sa_input", "children": []},
                            msg_sa,
                        ],
                    },
                ],
            }

        # Case 1: Code-widget button only -> completed=True, full Markdown extracted, task_steps empty
        sa_code_only = build_msg_scrollarea([code_button_node])
        win_skel = build_window_tree({"role": "scrollarea", "ref_id": "sa_messages", "children": []})
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(
                dispatcher,
                "_run_ad_read_retry",
                return_value={"ok": True, "data": {"tree": sa_code_only}},
            ),
        ):
            res_code = dispatcher.inspect_open_conversation("win-1", min_headings=1)

        self.assertTrue(res_code["completed"])
        self.assertIn("def compute_checksum(items: list[int]) -> int:", res_code["markdown"])
        self.assertIn("上述实现已验证无外部依赖，可直接用于回归测试。", res_code["markdown"])
        self.assertEqual(res_code["task_steps"], [])

        # Case 2: Short step button + code-widget button -> short step stays in task_steps
        sa_with_step = build_msg_scrollarea([short_step_button_node, code_button_node])
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(
                dispatcher,
                "_run_ad_read_retry",
                return_value={"ok": True, "data": {"tree": sa_with_step}},
            ),
        ):
            res_step = dispatcher.inspect_open_conversation("win-1", min_headings=1)

        self.assertTrue(res_step["completed"])
        self.assertIn("def compute_checksum(items: list[int]) -> int:", res_step["markdown"])
        self.assertIn("已读取 src/app.py", res_step["task_steps"])

        # Case 3: --root drill-down fails with observation_incomplete -> falls back to --window-id depth 12
        full_win_tree = build_window_tree(sa_code_only)

        def _fallback_side_effect(*ad_args: Any, **kwargs: Any) -> dict[str, Any]:
            if "--root" in ad_args:
                return {"ok": False, "error": {"code": "TIMEOUT", "details": {"kind": "observation_incomplete"}}}
            if "--window-id" in ad_args:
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
        self.assertIn("def compute_checksum(items: list[int]) -> int:", res_fb["markdown"])

        # Case 4: Oversized (>64KB) user prompt causes agent-desktop to elide heading name ("")
        sa_empty_heading = build_msg_scrollarea([code_button_node])
        sa_empty_heading["children"][0]["children"][0]["children"][0]["children"][0]["children"][0]["name"] = ""
        with (
            mock.patch.object(dispatcher, "IS_MACOS", True),
            mock.patch.object(dispatcher, "IS_WINDOWS", False),
            mock.patch.object(dispatcher, "get_window_skeleton", return_value=win_skel),
            mock.patch.object(
                dispatcher,
                "_run_ad_read_retry",
                return_value={"ok": True, "data": {"tree": sa_empty_heading}},
            ),
        ):
            res_empty_h = dispatcher.inspect_open_conversation(
                "win-1",
                expected_prompt_prefix="请编写校验和函数",
                min_headings=1,
            )
        self.assertTrue(res_empty_h["completed"])
        self.assertIn("def compute_checksum(items: list[int]) -> int:", res_empty_h["markdown"])

    def test_macos_large_prompt_delivered_unverified_recovery(self) -> None:
        unverified_err = {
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
        hard_err = {
            "ok": False,
            "error": {
                "code": "NOT_FOUND",
                "disposition": {"delivery": "not_delivered", "retry": "safe"},
            },
        }
        self.assertTrue(dispatcher._ad_action_delivered_unverified(unverified_err))
        self.assertFalse(dispatcher._ad_action_delivered_unverified(hard_err))

        skel_with_send = {
            "role": "window",
            "children": [
                {"role": "textfield", "name": "问问 Gemini", "ref_id": "@s1:e1"},
                {"role": "button", "name": "提交", "native_id": {"value": "send_button"}, "ref_id": "@s1:e2"},
            ],
        }
        skel_with_stop = {
            "role": "window",
            "children": [
                {"role": "button", "name": "停止回答", "native_id": {"value": "stop_button"}, "ref_id": "@s2:e3"},
            ],
        }
        with (
            mock.patch.object(dispatcher, "_find_textfield_ref", return_value="@s0:e1"),
            mock.patch.object(dispatcher, "run_ad", side_effect=[unverified_err, unverified_err]),
            mock.patch.object(dispatcher, "get_window_skeleton", side_effect=[skel_with_send, skel_with_stop]),
            mock.patch.object(dispatcher.time, "sleep"),
        ):
            dispatcher._mac_submit_prompt_text("win-1", skel_with_send, "x" * 70_000)

    # ------------------------------------------------------------------
    # 4. MCP protocol schema & leading-dash argument guard regressions
    # ------------------------------------------------------------------
    def test_mcp_tools_list_schema_and_leading_dash_business_error(self) -> None:
        resp_list = self._run_mcp_request({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        tools = {t["name"]: t for t in resp_list["result"]["tools"]}

        batch_props = tools["gemini_desktop_batch"]["inputSchema"]["properties"]
        task_props = batch_props["tasks"]["items"]["properties"]
        followup_props = tools["gemini_desktop_followup"]["inputSchema"]["properties"]

        for key in ("repo_dir", "repo_globs", "git_diff"):
            self.assertIn(key, batch_props)
            self.assertIn(key, task_props)
            self.assertIn(key, followup_props)

        # git_diff must use anyOf (boolean | string) for strict JSON Schema clients
        for prop in (batch_props["git_diff"], task_props["git_diff"], followup_props["git_diff"]):
            self.assertIn("anyOf", prop)
            schema_types = {item.get("type") for item in prop["anyOf"] if isinstance(item, dict)}
            self.assertIn("boolean", schema_types)
            self.assertIn("string", schema_types)

        # wait_seconds must declare maximum=150 across all tools exposing it
        checked_wait_tools = 0
        for tool in tools.values():
            props = (tool.get("inputSchema") or {}).get("properties") or {}
            if "wait_seconds" in props:
                self.assertEqual(props["wait_seconds"].get("maximum"), 150)
                checked_wait_tools += 1
        self.assertGreaterEqual(checked_wait_tools, 1)

        # tools/call with leading-dash arguments must return business validation error, not argparse crash
        self._init_sample_git_repo()
        leading_dash_cases = [
            {
                "name": "gemini_desktop_batch",
                "arguments": {
                    "tasks": [{"prompt": "测试前导短横线拦截"}],
                    "repo_dir": str(self.proj),
                    "git_diff": "--output=/tmp/pwn",
                },
            },
            {
                "name": "gemini_desktop_batch",
                "arguments": {
                    "tasks": [{"prompt": "测试目录前导短横线拦截"}],
                    "repo_dir": "--output=/tmp/pwn",
                },
            },
        ]

        for idx, params in enumerate(leading_dash_cases, start=2):
            with self.subTest(case=params["arguments"]):
                resp_call = self._run_mcp_request(
                    {
                        "jsonrpc": "2.0",
                        "id": idx,
                        "method": "tools/call",
                        "params": params,
                    }
                )
                if "result" in resp_call:
                    result = resp_call["result"]
                    content_text = "\n".join(
                        str(item.get("text", ""))
                        for item in (result.get("content") or [])
                        if isinstance(item, dict)
                    )
                    is_error = bool(result.get("isError")) or ('"ok": false' in content_text.lower())
                else:
                    content_text = str((resp_call.get("error") or {}).get("message", ""))
                    is_error = True

                self.assertTrue(is_error, f"Expected business error response, got: {resp_call!r}")
                self.assertTrue(content_text.strip(), f"Expected non-empty error message, got: {resp_call!r}")
                lowered = content_text.lower()
                self.assertNotIn("expected one argument", lowered)
                self.assertNotIn("unrecognized arguments", lowered)
                self.assertNotIn("usage:", lowered)


if __name__ == "__main__":
    unittest.main()
