"""Source, dependency, size and CI checks with synthetic project files."""

from __future__ import annotations

import io
import json
import subprocess
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import call, patch

from tools.proxycat_build import quality
from tools.proxycat_build.config import BuildError
from tools.tests.support import command_runner


class QualityTests(unittest.TestCase):
    def setUp(self) -> None:
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.output = stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(patch("subprocess.run", side_effect=AssertionError("unexpected command")))
        stack.enter_context(patch.multiple(
            quality, ROOT=self.root, BUILD_DIR=self.root / "build", LIBMEOW_DIR=self.root / "libmeow",
            GEO_DIR=self.root / "geo", UI_DIR=self.root / "ui",
            XCFRAMEWORK_PATH=self.root / "MeowCore.xcframework",
        ))
        stack.enter_context(patch.object(quality.changelog, "ROOT", self.root))
        self.pin = stack.enter_context(patch.object(quality.meow, "verify_pin", return_value="abcdef"))
        self.require = stack.enter_context(patch.object(quality, "require", side_effect=lambda name, **kw: name))
        stack.enter_context(patch.object(quality.shutil, "which", side_effect=lambda name: name))
        self.run = stack.enter_context(patch.object(quality, "run", side_effect=self._tool))
        self.rust = stack.enter_context(patch.object(quality.workflows, "test_rust"))
        self.python = stack.enter_context(patch.object(quality.workflows, "test_python"))
        self.swift = stack.enter_context(patch.object(quality.xcode, "test"))
        self.sources = [
            "Pcat/Swift File.swift", "build.py", "tools/test.py", "libmeow/a.rs",
            "libmeow/vendor/pkg/v.rs", "libmeow/target/debug/out.rs", "meow-rs/core.rs",
            "build/output.swift", "Frameworks/temp.swift", "Tests/Generated/out.swift", "other/test.py",
            "Pcat/File.generated.swift", "Library/Types.pb.swift", "tools/test_pb2.py",
        ]
        for file in self.sources:
            self._write(file)
        self._write("tools/untracked.py")
        self._write("libmeow/Cargo.lock", "fixture")
        self._write("VERSION", "1.2.3")
        self._write("CHANGELOG.md", "# Changes\n\n## [未发布]\n")
        self._invoke = command_runner(quality.register)

    def _write(self, name: str, content: str = "") -> Path:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return path

    def _tool(self, argv, **kwargs):
        stdout = ""
        if argv[:2] == ["git", "ls-files"]:
            stdout = "\0".join(self.sources) + "\0"
        elif argv[:2] == ["cargo", "metadata"]:
            stdout = json.dumps({
                "packages": [
                    {"id": "path", "name": "meow-common", "version": "0.34.1", "source": None},
                    {"id": "direct", "name": "dep", "version": "1.0.0", "source": "registry"},
                    {"id": "other", "name": "transitive", "version": "2.0.0", "source": "registry"},
                ],
                "resolve": {"root": "lib", "nodes": [{"id": "lib", "dependencies": ["direct", "path"]}]},
            })
        elif argv[:3] == ["cargo", "update", "--dry-run"]:
            return subprocess.CompletedProcess(argv, 0, "", "Updating dep v1.0.0 -> v1.2.3\n")
        return subprocess.CompletedProcess(argv, 0, stdout, "")

    def test_format_scopes_all_commands_to_tracked_sources_without_links(self) -> None:
        (self.root / "tools/link.py").symlink_to(self.root / "tools/test.py")
        (self.root / "libmeow/alias").symlink_to(self.root / "meow-rs")
        self.sources.extend(["tools/link.py", "libmeow/alias/core.rs", "tools/missing.py"])
        self.assertEqual(self._invoke("format"), {"swift": 1, "python": 2, "rust": 1})
        self.assertEqual([c.args[0] for c in self.run.call_args_list], [
            ["git", "ls-files", "--cached", "-z"],
            ["swift-format", "format", "--in-place", "Pcat/Swift File.swift"],
            ["ruff", "format", "--no-cache", "build.py", "tools/test.py"],
            ["rustfmt", "--edition", "2021", "--config", "skip_children=true", "libmeow/a.rs"],
        ])
        self.assertTrue(all(c.kwargs["cwd"] == self.root for c in self.run.call_args_list))

    def test_read_only_checks_and_language_filters(self) -> None:
        self._invoke("lint")
        self.assertEqual([c.args[0] for c in self.run.call_args_list[1:]], [
            ["swift-format", "lint", "--strict", "Pcat/Swift File.swift"],
            ["ruff", "check", "--no-cache", "--no-fix", "build.py", "tools/test.py"],
            ["rustfmt", "--edition", "2021", "--config", "skip_children=true", "--check", "libmeow/a.rs"],
        ])
        self.run.reset_mock()
        self._invoke("format", "python", "--check")
        self.assertEqual(len(self.run.call_args_list), 2)
        self.assertIn("--check", self.run.call_args.args[0])

    def test_tool_preflight_prevents_partial_formatting(self) -> None:
        self.require.side_effect = ["swift-format", BuildError("missing tool: ruff", exit_code=127)]
        with self.assertRaisesRegex(BuildError, "ruff"):
            self._invoke("format")
        self.run.assert_called_once()
        self.assertIn("install", self.require.call_args.kwargs["hint"])

    def test_format_check_propagates_rustfmt_errors(self) -> None:
        self.run.side_effect = [
            subprocess.CompletedProcess([], 0, "libmeow/a.rs\0", ""),
            subprocess.CompletedProcess([], 1, "formatting differences", ""),
        ]
        with self.assertRaisesRegex(BuildError, "failed: rust"):
            self._invoke("format", "rust", "--check")

    def test_dependency_check_defaults_to_local_pins_and_isolates_network_checks(self) -> None:
        self.assertEqual(self._invoke("deps", "check"),
                         {"meow-rs": "abcdef", "modules": {"dep": "1.0.0"}, "updates": {}})
        self.assertEqual([c.args[0] for c in self.run.call_args_list], [
            ["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", "aarch64-apple-darwin",
             "--filter-platform", "aarch64-apple-ios", "--offline"],
        ])
        result = self._invoke("deps", "check", "--outdated")
        self.assertEqual(result["updates"], {"dep": "1.2.3"})
        self.assertEqual((self.root / "libmeow/Cargo.lock").read_text(), "fixture")
        self.assertIn("--dry-run", self.run.call_args.args[0])

    def test_dependency_updates_require_a_specific_direct_module_and_version(self) -> None:
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self._invoke("deps", "update")
        for name in ("all", "./...@latest", "dep", "dep@", "meow-common@latest",
                     "transitive@latest", "dep@none", "other@v1.2.3", "dep@--help"):
            with self.subTest(name=name), self.assertRaises(BuildError):
                self._invoke("deps", "update", name)
        self.assertFalse(any("update" in c.args[0] for c in self.run.call_args_list))
        self._invoke("deps", "update", "dep@1.2.3")
        self.run.assert_called_with(["cargo", "update", "-p", "dep@1.0.0", "--precise", "1.2.3"],
                                    cwd=self.root / "libmeow")
        self._invoke("deps", "update", "dep@latest")
        self.run.assert_called_with(["cargo", "update", "-p", "dep@1.0.0"], cwd=self.root / "libmeow")

    def test_missing_submodule_stops_outdated_checks_before_network_access(self) -> None:
        self.pin.side_effect = BuildError("core init")
        with self.assertRaisesRegex(BuildError, "core init"):
            self._invoke("deps", "check", "--outdated")
        self.run.assert_not_called()

    def test_core_update_checks_for_local_changes_before_fetching(self) -> None:
        with (
            patch.object(quality.meow, "initialize", side_effect=BuildError("local changes")),
            patch.object(quality.meow, "run") as run,
            self.assertRaisesRegex(BuildError, "local changes"),
        ):
            self._invoke("deps", "update", "meow-rs")
        run.assert_not_called()

    def test_size_does_not_double_count_framework_links(self) -> None:
        binary = self._write("MeowCore.xcframework/Versions/A/binary", "123456")
        (self.root / "MeowCore.xcframework/binary").symlink_to(binary)
        self._write("MeowCore.xcframework/Info.plist", "123")
        app = self._write("build/run-sim/Build/Products/Debug-iphonesimulator/ProxyCat.app/ProxyCat", "abc")
        exported = self._write("build/exports/one/ProxyCat.ipa", "ab")
        report = self._invoke("size", "--top", "1")
        self.assertEqual([item["bytes"] for item in report], [9, 3, 2])
        self.assertEqual(report[0]["largest"], [{"path": str(binary), "bytes": 6}])
        self.assertEqual(report[1]["path"], str(app.parent))
        self.assertEqual(self._invoke("size", str(exported)), [report[2]])
        with self.assertRaisesRegex(BuildError, "regular file"):
            self._invoke("size", str(self.root / "missing"))

    def test_ci_skip_tests_still_checks_git_version_and_changelog(self) -> None:
        result = self._invoke("ci", "--skip-tests")
        self.assertEqual(result, {"version": "1.2.3", "tests": []})
        self.assertEqual(self.run.call_args_list, [
            call(["git", "diff", "--check"], cwd=self.root),
            call(["git", "diff", "--cached", "--check"], cwd=self.root),
        ])
        self._write("CHANGELOG.md", "invalid")
        with self.assertRaisesRegex(BuildError, "CHANGELOG"):
            self._invoke("ci", "--skip-tests")
        self.rust.assert_not_called()
        self.python.assert_not_called()
        self.swift.assert_not_called()

    def test_ci_runs_all_three_test_suites_and_optional_lint(self) -> None:
        with patch.object(quality, "check_sources", return_value={"rust": 1}) as lint:
            result = self._invoke("ci", "--lint", "--swift", "sim", "--destination", "id=TEST",
                                  "--derived-data", str(self.root))
            lint.assert_called_once_with()
        self.assertEqual(result["tests"], ["rust", "python", "sim"])
        self.rust.assert_called_once_with()
        self.python.assert_called_once_with()
        self.swift.assert_called_once_with(simulator=True, ui=False, destination="id=TEST",
                                           derived_data=self.root)
