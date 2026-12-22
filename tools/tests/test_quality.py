"""Source, dependency, size and CI checks with synthetic project files."""

from __future__ import annotations

import argparse
import io
import json
import subprocess
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import call, patch

from tools.proxycat_build import cli, quality
from tools.proxycat_build.config import BuildError


class QualityTests(unittest.TestCase):
    def setUp(self) -> None:
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.output = stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(patch("subprocess.run", side_effect=AssertionError("unexpected command")))
        stack.enter_context(patch.multiple(
            quality, ROOT=self.root, BUILD_DIR=self.root / "build", LIBMIHOMO_DIR=self.root / "libmihomo",
            MIHOMO_DIR=self.root / "mihomo", GEO_DIR=self.root / "geo", UI_DIR=self.root / "ui",
            XCFRAMEWORK_PATH=self.root / "Libmihomo.xcframework",
        ))
        stack.enter_context(patch.object(quality.release, "ROOT", self.root))
        self.initialized = stack.enter_context(patch.object(quality.mihomo, "is_initialized", return_value=True))
        self.require = stack.enter_context(patch.object(quality, "require", side_effect=lambda name, **kw: name))
        stack.enter_context(patch.object(quality.shutil, "which", side_effect=lambda name: name))
        self.run = stack.enter_context(patch.object(quality, "run", side_effect=self._tool))
        self.go = stack.enter_context(patch.object(quality.workflows, "test_go"))
        self.python = stack.enter_context(patch.object(quality.workflows, "test_python"))
        self.swift = stack.enter_context(patch.object(quality.xcode, "test"))
        self.sources = [
            "Pcat/Swift File.swift", "build.py", "tools/test.py", "libmihomo/a.go",
            "libmihomo/vendor/pkg/v.go", "libmihomo/proto/command/x.pb.go", "mihomo/core.go",
            "build/output.swift", "Frameworks/temp.swift", "Tests/Generated/out.swift", "other/test.py",
            "Pcat/File.generated.swift", "Library/Types.pb.swift", "tools/test_pb2.py",
        ]
        for file in self.sources:
            self._write(file)
        self._write("tools/untracked.py")
        self._write("libmihomo/go.mod", "module example.com/local")
        self._write("libmihomo/go.sum", "fixture")
        self._write("VERSION", "1.2.3")
        self._write("CHANGELOG.md", "# Changes\n\n## [未发布]\n")
        self.parser = argparse.ArgumentParser(prog="build.py")
        quality.register(cli._commands(self.parser), cli._commands)

    def _write(self, name: str, content: str = "") -> Path:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return path

    def _invoke(self, *args: str):
        values = vars(self.parser.parse_args(args))
        handler = values.pop("handler")
        return handler(**{k: v for k, v in values.items() if k != "command" and not k.startswith("_")})

    def _tool(self, argv, **kwargs):
        stdout = ""
        if argv[:2] == ["git", "ls-files"]:
            stdout = "\0".join(self.sources) + "\0"
        elif argv == ["go", "mod", "edit", "-json"]:
            stdout = json.dumps({"Require": [
                {"Path": "github.com/metacubex/mihomo", "Version": "v0.0.0"},
                {"Path": "example.com/dep", "Version": "v1.0.0"},
                {"Path": "example.com/transitive", "Version": "v2.0.0", "Indirect": True},
            ]})
        elif argv == ["git", "rev-parse", "HEAD"]:
            stdout = "abcdef\n"
        elif argv[:3] == ["go", "list", "-m"]:
            modfile = Path(next(arg.split("=", 1)[1] for arg in argv if arg.startswith("-modfile=")))
            self.assertEqual(modfile.read_text(), "module example.com/local")
            modfile.with_suffix(".sum").write_text("changed")
            stdout = "example.com/dep v1.2.3\n"
        return subprocess.CompletedProcess(argv, 0, stdout, "")

    def test_format_scopes_all_commands_to_tracked_sources_without_links(self) -> None:
        (self.root / "tools/link.py").symlink_to(self.root / "tools/test.py")
        (self.root / "libmihomo/alias").symlink_to(self.root / "mihomo")
        self.sources.extend(["tools/link.py", "libmihomo/alias/core.go", "tools/missing.py"])
        self.assertEqual(self._invoke("format"), {"swift": 1, "python": 2, "go": 1})
        self.assertEqual([c.args[0] for c in self.run.call_args_list], [
            ["git", "ls-files", "--cached", "-z"],
            ["swift-format", "format", "--in-place", "Pcat/Swift File.swift"],
            ["ruff", "format", "--no-cache", "build.py", "tools/test.py"],
            ["gofmt", "-w", "libmihomo/a.go"],
        ])
        self.assertTrue(all(c.kwargs["cwd"] == self.root for c in self.run.call_args_list))

    def test_read_only_checks_and_language_filters(self) -> None:
        self._invoke("lint")
        self.assertEqual([c.args[0] for c in self.run.call_args_list[1:]], [
            ["swift-format", "lint", "--strict", "Pcat/Swift File.swift"],
            ["ruff", "check", "--no-cache", "--no-fix", "build.py", "tools/test.py"],
            ["gofmt", "-l", "libmihomo/a.go"],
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

    def test_differences_fail_even_when_gofmt_succeeds(self) -> None:
        self.run.side_effect = [
            subprocess.CompletedProcess([], 0, "libmihomo/a.go\0", ""),
            subprocess.CompletedProcess([], 0, "libmihomo/a.go\n", ""),
        ]
        with self.assertRaisesRegex(BuildError, "failed: go"):
            self._invoke("format", "go", "--check")
        self.assertIn("libmihomo/a.go", self.output.getvalue())

    def test_dependency_check_defaults_to_local_pins_and_isolates_network_checks(self) -> None:
        self.assertEqual(self._invoke("deps", "check"),
                         {"mihomo": "abcdef", "modules": {"example.com/dep": "v1.0.0"}, "updates": {}})
        self.assertEqual([c.args[0] for c in self.run.call_args_list], [
            ["go", "mod", "edit", "-json"], ["git", "rev-parse", "HEAD"],
        ])
        result = self._invoke("deps", "check", "--outdated")
        self.assertEqual(result["updates"], {"example.com/dep": "v1.2.3"})
        self.assertEqual((self.root / "libmihomo/go.sum").read_text(), "fixture")
        self.assertIn("-mod=readonly", self.run.call_args.args[0])

    def test_dependency_updates_require_a_specific_direct_module_and_version(self) -> None:
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self._invoke("deps", "update")
        for name in ("all", "./...@latest", "example.com/dep", "example.com/dep@",
                     "example.com/transitive@latest", "example.com/dep@none", "other@v1.2.3"):
            with self.subTest(name=name), self.assertRaises(BuildError):
                self._invoke("deps", "update", name)
        self.assertFalse(any("get" in c.args[0] for c in self.run.call_args_list))
        self._invoke("deps", "update", "example.com/dep@v1.2.3")
        self.run.assert_called_with(["go", "get", "example.com/dep@v1.2.3"], cwd=self.root / "libmihomo")

    def test_missing_submodule_stops_outdated_checks_before_network_access(self) -> None:
        self.initialized.return_value = False
        with self.assertRaisesRegex(BuildError, "core init"):
            self._invoke("deps", "check", "--outdated")
        self.run.assert_not_called()

    def test_mihomo_update_checks_for_local_changes(self) -> None:
        with patch.object(quality.mihomo, "upgrade") as upgrade:
            self._invoke("deps", "update", "mihomo")
            upgrade.assert_called_once_with()
            self.run.side_effect = None
            self.run.return_value.stdout = " M modified.go"
            with self.assertRaisesRegex(BuildError, "local changes"):
                self._invoke("deps", "update", "mihomo")
            upgrade.assert_called_once()

    def test_size_does_not_double_count_framework_links(self) -> None:
        binary = self._write("Libmihomo.xcframework/Versions/A/binary", "123456")
        (self.root / "Libmihomo.xcframework/binary").symlink_to(binary)
        self._write("Libmihomo.xcframework/Info.plist", "123")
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
        self.go.assert_not_called()
        self.python.assert_not_called()
        self.swift.assert_not_called()

    def test_ci_runs_all_three_test_suites_and_optional_lint(self) -> None:
        with patch.object(quality, "check_sources", return_value={"go": 1}) as lint:
            result = self._invoke("ci", "--lint", "--swift", "sim", "--destination", "id=TEST",
                                  "--derived-data", str(self.root))
            lint.assert_called_once_with()
        self.assertEqual(result["tests"], ["go", "python", "sim"])
        self.go.assert_called_once_with()
        self.python.assert_called_once_with()
        self.swift.assert_called_once_with(simulator=True, ui=False, destination="id=TEST",
                                           derived_data=self.root)
