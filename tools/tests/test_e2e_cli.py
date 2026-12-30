"""Real subprocess end-to-end tests invoking build.py as a CLI entrypoint."""

from __future__ import annotations

import json
import os
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from pathlib import Path

from tools.proxycat_build.config import ROOT

BUILD_SCRIPT = ROOT / "build.py"

_INITIAL_CHANGELOG = (
    "# 更新日志\n\n"
    "## [未发布]\n\n"
    "### 新增\n\n"
    "- Add end-to-end CLI verification\n\n"
    "### 修复\n\n"
    "- Fix sample edge case\n\n"
    "## [1.2.0] - 2026-01-15\n\n"
    "### 变更\n\n"
    "- Archived release note entry\n"
)


def _clean_env(**extra: str) -> dict[str, str]:
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": os.environ.get("HOME", ""),
        "LANG": "C.UTF-8",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test User",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test User",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    env.update(extra)
    return env


def _run_cli(
    *args: str,
    script: Path = BUILD_SCRIPT,
    cwd: Path = ROOT,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(script), *args],
        cwd=cwd,
        env=_clean_env() if env is None else env,
        capture_output=True,
        text=True,
        check=False,
    )


def _parse_json(test: unittest.TestCase, proc: subprocess.CompletedProcess[str]) -> dict:
    test.assertEqual(proc.stderr, "", f"unexpected stderr in --json mode: {proc.stderr!r}")
    try:
        payload = json.loads(proc.stdout)
    except ValueError as error:
        test.fail(f"stdout was not valid JSON ({error}): {proc.stdout!r}")
    for key in ("command", "ok", "exit_code", "dry_run"):
        test.assertIn(key, payload)
    test.assertEqual(payload["exit_code"], proc.returncode)
    test.assertEqual(payload["ok"], proc.returncode == 0)
    return payload


def _make_stub_tool(directory: Path, name: str, script: str = "#!/bin/sh\nexit 0\n") -> Path:
    path = directory / name
    path.write_text(script, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return path


def _run_batch(invocations: list[tuple[tuple[str, ...], dict[str, str] | None]]) -> list[subprocess.CompletedProcess[str]]:
    with ThreadPoolExecutor(max_workers=8) as pool:
        return list(pool.map(lambda item: _run_cli(*item[0], env=item[1]), invocations))


class MainRepoDryRunAndErrorE2ETests(unittest.TestCase):
    """Read-only E2E subprocess invocations against the real repository entrypoint."""

    def test_dry_run_json_pipelines_across_command_groups(self) -> None:
        cases = [
            (["version", "--dry-run", "--json"], "version", None),
            (["doctor", "--dry-run", "--json"], "doctor", None),
            (["build", "sim", "--dry-run", "--json"], "build sim", "Compile for sim"),
            (["build", "device", "--team", "ABCDE12345", "--dry-run", "--json"], "build device", "Compile for device"),
            (["build", "macos", "--adhoc", "--run", "--dry-run", "--json"], "build macos", "Launch app"),
            (["sim", "--dry-run", "--json"], "build sim", "Compile for sim"),
            (["test", "python", "--dry-run", "--json"], "test python", None),
            (["test", "rust", "--dry-run", "--json"], "test rust", "Run cargo test --locked in libmeow"),
            (["setup", "--target", "release", "--assets", "--dry-run", "--json"], "setup",
             "MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --locked --release --target x86_64-apple-darwin --lib (libmeow)"),
            (["core", "tools", "--target", "device", "--dry-run", "--json"], "core tools",
             "rustup target add aarch64-apple-ios"),
            (["test", "macos", "--ui", "--only", "MainWindowUITests", "--dry-run", "--json"], "test macos", None),
            (["test", "sim", "--destination", "id=SIM", "--dry-run", "--json"], "test sim", None),
            (["test", "snapshots", "--device", "iPhone 17 Pro", "--dry-run", "--json"], "test snapshots", None),
            (["archive", "ios", "--team", "TEAM", "--dry-run", "--json"], "archive ios", None),
            (["archive", "macos", "--dry-run", "--json"], "archive macos", None),
            (["archive", "all", "--dry-run", "--json"], "archive all", None),
            (["archive", "list", "--dry-run", "--json"], "archive list", None),
            (["archive", "clean", "--keep", "2", "--dry-run", "--json"], "archive clean", None),
            (["export", "ipa", "--method", "ad-hoc", "--dry-run", "--json"], "export ipa", None),
            (["export", "pkg", "--method", "developer-id", "--dry-run", "--json"], "export pkg", None),
            (["export", "dmg", "--dry-run", "--json"], "export dmg", None),
            (["export", "symbols", "--platform", "ios", "--dry-run", "--json"], "export symbols", None),
            (["release", "check", "--dry-run", "--json"], "release check", "Check Git, VERSION and CHANGELOG.md"),
            (["release", "prepare", "9.9.9", "--dry-run", "--json"], "release prepare", "Validate version and release notes"),
            (["release", "tag", "9.9.9", "--dry-run", "--json"], "release tag", None),
            (["release", "verify-tag", "9.9.9", "--dry-run", "--json"], "release verify-tag", None),
            (["release", "package", "--dry-run", "--json"], "release package", "Save both packages locally without publishing"),
            (["release", "github", "--version", "9.9.9", "--draft", "--dry-run", "--json"], "release github", "Create the GitHub release and attach files"),
            (["clean", "--dry-run", "--json"], "clean", "Remove build/"),
            (["clean", "core", "--rust-cache", "--dry-run", "--json"], "clean", "Remove libmeow/target/"),
            (["testflight", "notes", "--preview", "--dry-run", "--json"], "testflight notes", "Render TestFlight notes locally without contacting Apple"),
        ]
        results = _run_batch([(tuple(argv), None) for argv, _, _ in cases])
        for (argv, expected_command, expected_step), proc in zip(cases, results):
            with self.subTest(argv=argv):
                self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
                payload = _parse_json(self, proc)
                self.assertEqual(payload["command"], expected_command)
                self.assertTrue(payload["dry_run"])
                steps = payload["result"]["steps"]
                self.assertIsInstance(steps, list)
                self.assertTrue(steps)
                if expected_step is not None:
                    self.assertIn(expected_step, steps)

    def test_dry_run_text_and_quiet_modes(self) -> None:
        proc = _run_cli("clean", "build", "--dry-run")
        self.assertEqual(proc.returncode, 0)
        self.assertIn("[dry-run] clean", proc.stdout)
        self.assertIn("Remove build/", proc.stdout)
        self.assertEqual(proc.stderr, "")

        quiet = _run_cli("clean", "build", "--dry-run", "--quiet")
        self.assertEqual((quiet.returncode, quiet.stdout, quiet.stderr), (0, "", ""))

    def test_version_and_help_entrypoints(self) -> None:
        for flag in ("--version", "--help"):
            with self.subTest(flag=flag):
                proc = _run_cli(flag)
                self.assertEqual(proc.returncode, 0)
                self.assertTrue(proc.stdout.strip())
                json_proc = _run_cli(flag, "--json")
                self.assertEqual(json_proc.returncode, 0)
                payload = _parse_json(self, json_proc)
                self.assertTrue(payload["result"])

        env = _clean_env(
            PROXYCAT_MARKETING_VERSION="7.8.9",
            PROXYCAT_BUILD_NUMBER="456",
            XCODE_DEVELOPMENT_TEAM="TEAM123456",
        )
        proc = _run_cli("version", "--json", env=env)
        self.assertEqual(proc.returncode, 0)
        result = _parse_json(self, proc)["result"]
        self.assertEqual(result["version"], "7.8.9")
        self.assertEqual(result["build_number"], "456")
        self.assertEqual(result["team"], "TEAM123456")

    def test_testflight_notes_preview_runs_offline(self) -> None:
        proc = _run_cli("testflight", "notes", "--preview", "--text", "Beta release note", "--json")
        self.assertEqual(proc.returncode, 0)
        payload = _parse_json(self, proc)
        self.assertEqual(payload["command"], "testflight notes")
        self.assertFalse(payload["dry_run"])
        self.assertEqual(payload["result"], {"locale": "zh-Hans", "text": "Beta release note"})

        with tempfile.TemporaryDirectory() as tmp:
            notes_file = Path(tmp) / "notes.txt"
            notes_file.write_text("  Notes from file  \n", encoding="utf-8")
            file_proc = _run_cli(
                "testflight", "notes", "--preview", "--locale", "en-US",
                "--file", str(notes_file), "--json",
            )
            self.assertEqual(file_proc.returncode, 0)
            self.assertEqual(
                _parse_json(self, file_proc)["result"],
                {"locale": "en-US", "text": "Notes from file"},
            )

    def test_invalid_subcommands_flags_and_missing_args_return_exit_2(self) -> None:
        invalid_cases = [
            ["nonexistent-command"],
            ["build", "unknown-platform"],
            ["test", "unknown-suite"],
            ["build", "sim", "--team", "TEAM"],
            ["build", "macos", "--unsigned", "--adhoc"],
            ["build", "macos", "--unsigned", "--install"],
            ["build", "macos", "--install", "-c", "Debug"],
            ["version", "--quiet", "--verbose"],
            ["testflight", "expire"],
            ["testflight", "notes", "--preview", "--text", ""],
            ["release", "prepare"],
            ["logs", "macos", "--last", "5m", "--follow"],
            ["logs", "macos", "--last", "not-a-duration"],
            ["ci", "--destination", "id=SIM"],
        ]
        text_results = _run_batch([(tuple(argv), None) for argv in invalid_cases])
        json_results = _run_batch([(tuple([*argv, "--json"]), None) for argv in invalid_cases])
        for argv, proc, json_proc in zip(invalid_cases, text_results, json_results):
            with self.subTest(argv=argv):
                self.assertEqual(proc.returncode, 2, f"expected exit 2 for {argv}, got {proc.returncode}")
                self.assertTrue(proc.stderr.strip())
                self.assertEqual(json_proc.returncode, 2)
                payload = _parse_json(self, json_proc)
                self.assertTrue(payload.get("error"))

    def test_missing_required_env_vars_fail_with_exit_2_without_network(self) -> None:
        env = _clean_env()
        cases = [
            (["build", "device", "--json"], "XCODE_DEVELOPMENT_TEAM"),
            (["test", "sim", "--json"], "--destination"),
            (["sign", "doctor", "--json"], "--team"),
            (["archive", "ios", "--json"], "--team"),
            (["asc", "doctor", "--json"], "ASC_KEY_ID"),
        ]
        results = _run_batch([(tuple(argv), env) for argv, _ in cases])
        for (argv, needle), proc in zip(cases, results):
            with self.subTest(argv=argv):
                self.assertEqual(proc.returncode, 2)
                payload = _parse_json(self, proc)
                self.assertIn(needle, payload["error"])

    def test_archive_list_reads_isolated_synthetic_archives(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            archives_dir = Path(tmp) / "archives"
            archive_path = archives_dir / "ProxyCat-ios-1.2.3-42-20260101T000000000000Z.xcarchive"
            app = archive_path / "Products/Applications/ProxyCat.app"
            app.mkdir(parents=True)
            info = {
                "CFBundleIdentifier": "io.proxycat.Pcat",
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "42",
                "DTPlatformName": "iphoneos",
            }
            (app / "Info.plist").write_bytes(plistlib.dumps(info))
            (archive_path / "Info.plist").write_bytes(plistlib.dumps({
                "ApplicationProperties": {
                    **info,
                    "ApplicationPath": "Applications/ProxyCat.app",
                    "Team": "TEAM123",
                },
            }))

            proc = _run_cli("archive", "list", "--output", str(archives_dir), "--json")
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            payload = _parse_json(self, proc)
            self.assertEqual(len(payload["result"]), 1)
            item = payload["result"][0]
            self.assertEqual(item["platform"], "ios")
            self.assertEqual(item["version"], "1.2.3")
            self.assertEqual(item["build_number"], "42")
            self.assertEqual(item["team"], "TEAM123")


class IsolatedGitRepoE2ETests(unittest.TestCase):
    """End-to-end CLI tests running against a real, isolated temporary Git repository."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="proxycat-e2e-")
        self.addCleanup(self._tmp.cleanup)
        self.repo = Path(self._tmp.name) / "repo"
        self.repo.mkdir()
        shutil.copy2(BUILD_SCRIPT, self.repo / "build.py")
        shutil.copytree(
            ROOT / "tools" / "proxycat_build",
            self.repo / "tools" / "proxycat_build",
            ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
        )
        (self.repo / "tools" / "__init__.py").write_text("", encoding="utf-8")
        (self.repo / "VERSION").write_text("1.2.0\n", encoding="utf-8")
        (self.repo / "CHANGELOG.md").write_text(_INITIAL_CHANGELOG, encoding="utf-8")
        (self.repo / "project.yml").write_text("name: ProxyCat\n", encoding="utf-8")

        self.home = Path(self._tmp.name) / "home"
        self.home.mkdir()
        self.bin_dir = Path(self._tmp.name) / "bin"
        self.bin_dir.mkdir()
        self.env = _clean_env(HOME=str(self.home))

        self.git("init", "--quiet", "--template=")
        self.git("add", "VERSION", "CHANGELOG.md", "project.yml")
        self.git("commit", "-qm", "Initial commit")
        # Ignore copied build scripts inside the synthetic repo so git status stays clean.
        exclude = self.repo / ".git/info/exclude"
        exclude.parent.mkdir(parents=True, exist_ok=True)
        exclude.write_text("build.py\ntools/\n", encoding="utf-8")

    def git(self, *args: str) -> str:
        proc = subprocess.run(
            ["git", *args],
            cwd=self.repo,
            env=self.env,
            capture_output=True,
            text=True,
            check=True,
        )
        return proc.stdout.strip()

    def run_repo_cli(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return _run_cli(*args, script=self.repo / "build.py", cwd=self.repo, env=env or self.env)

    def pin_core(self) -> str:
        (self.repo / "libmeow").mkdir()
        self.git("init", "--quiet", "--template=", "meow-rs")
        (self.repo / "meow-rs/Cargo.toml").write_text('[workspace.package]\nversion = "0.34.1"\n')
        self.git("-C", "meow-rs", "add", "Cargo.toml")
        self.git("-C", "meow-rs", "commit", "-qm", "Core fixture")
        self.git("add", "meow-rs")
        self.git("commit", "-qm", "Pin core")
        return self.git("-C", "meow-rs", "rev-parse", "HEAD")

    def test_gitlink_and_clean_source_required_before_using_locked_cargo(self) -> None:
        commit = self.pin_core()
        version = _parse_json(self, self.run_repo_cli("version", "--json"))["result"]
        self.assertEqual((version["meow_version"], version["meow_commit"]), ("0.34.1", commit))
        _make_stub_tool(self.bin_dir, "cargo", '#!/bin/sh\necho "$@" > args\n')
        env = dict(self.env, PATH=f"{self.bin_dir}{os.pathsep}{self.env['PATH']}")
        run = self.run_repo_cli("test", "rust", "--json", env=env)
        self.assertEqual(run.returncode, 0, run.stdout)
        marker = self.repo / "libmeow/args"
        self.assertEqual(marker.read_text(), "test --locked\n")
        marker.unlink()
        (self.repo / "meow-rs/dirty").touch()
        dirty = self.run_repo_cli("core", "init", "--json", env=env)
        self.assertIn("local changes", _parse_json(self, dirty)["error"])
        (self.repo / "meow-rs/dirty").unlink()
        self.git("-C", "meow-rs", "commit", "--allow-empty", "-qm", "Other revision")
        mismatch = self.run_repo_cli("test", "rust", "--json", env=env)
        self.assertIn("gitlink", _parse_json(self, mismatch)["error"])
        self.assertFalse(marker.exists())

    def test_version_lifecycle_reads_and_updates_isolated_git_repo(self) -> None:
        proc = self.run_repo_cli("version", "--json")
        self.assertEqual(proc.returncode, 0)
        result = _parse_json(self, proc)["result"]
        self.assertEqual(result["version"], "1.2.0")
        self.assertEqual(result["build_number"], "1")

        bump = self.run_repo_cli("version", "bump", "minor", "--json")
        self.assertEqual(bump.returncode, 0)
        self.assertEqual(_parse_json(self, bump)["result"], {"version": "1.3.0"})
        self.assertEqual((self.repo / "VERSION").read_text(encoding="utf-8"), "1.3.0\n")

        bad = self.run_repo_cli("version", "set", "v1.3.1", "--json")
        self.assertEqual(bad.returncode, 2)
        self.assertIn("X.Y.Z", _parse_json(self, bad)["error"])
        self.assertEqual((self.repo / "VERSION").read_text(encoding="utf-8"), "1.3.0\n")

    def test_dirty_repo_blocks_release_prepare_and_release_check(self) -> None:
        (self.repo / "CHANGELOG.md").write_text(_INITIAL_CHANGELOG + "\n- dirty\n", encoding="utf-8")
        prep = self.run_repo_cli("release", "prepare", "1.3.0", "--json")
        self.assertEqual(prep.returncode, 1)
        self.assertIn("clean", _parse_json(self, prep)["error"])
        self.assertEqual((self.repo / "VERSION").read_text(encoding="utf-8"), "1.2.0\n")

        self.git("checkout", "--", "CHANGELOG.md")
        (self.repo / "untracked.txt").write_text("dirty\n", encoding="utf-8")
        check = self.run_repo_cli("release", "check", "--skip-tests", "--json")
        self.assertEqual(check.returncode, 1)
        self.assertIn("clean", _parse_json(self, check)["error"])

    def test_release_prepare_tag_and_verify_tag_full_workflow(self) -> None:
        xcodegen = _make_stub_tool(
            self.bin_dir,
            "xcodegen",
            "#!/bin/sh\nmkdir -p ProxyCat.xcodeproj\ntouch ProxyCat.xcodeproj/project.pbxproj\n",
        )
        env = {**self.env, "XCODEGEN": str(xcodegen)}

        prep = self.run_repo_cli("release", "prepare", "1.3.0", "--json", env=env)
        self.assertEqual(prep.returncode, 0, prep.stderr or prep.stdout)
        prep_payload = _parse_json(self, prep)
        self.assertEqual(prep_payload["result"], {"version": "1.3.0", "date": date.today().isoformat()})
        self.assertTrue((self.repo / "ProxyCat.xcodeproj/project.pbxproj").is_file())

        # Tagging must fail while prepared VERSION/CHANGELOG.md are uncommitted.
        uncommitted = self.run_repo_cli("release", "tag", "1.3.0", "--json", env=env)
        self.assertEqual(uncommitted.returncode, 1)
        self.assertIn("clean", _parse_json(self, uncommitted)["error"])

        # Exclude generated xcodeproj just like the real .gitignore does.
        with (self.repo / ".git/info/exclude").open("a", encoding="utf-8") as handle:
            handle.write("ProxyCat.xcodeproj/\n")
        self.git("commit", "-qam", "Release 1.3.0")
        head = self.git("rev-parse", "HEAD")

        tagged = self.run_repo_cli("release", "tag", "1.3.0", "--json", env=env)
        self.assertEqual(tagged.returncode, 0, tagged.stderr or tagged.stdout)
        tag_payload = _parse_json(self, tagged)
        self.assertEqual(tag_payload["result"], {"tag": "1.3.0", "commit": head})

        verified = self.run_repo_cli("release", "verify-tag", "1.3.0", "--commit", head, "--json", env=env)
        self.assertEqual(verified.returncode, 0, verified.stderr or verified.stdout)
        self.assertEqual(_parse_json(self, verified)["result"]["commit"], head)

        wrong_sha = self.run_repo_cli("release", "verify-tag", "1.3.0", "--commit", "0" * 40, "--json", env=env)
        self.assertEqual(wrong_sha.returncode, 1)
        self.assertFalse(_parse_json(self, wrong_sha)["ok"])

        # Lightweight tags must be rejected by verify-tag.
        self.git("tag", "1.3.1")
        lightweight = self.run_repo_cli("release", "verify-tag", "1.3.1", "--json", env=env)
        self.assertEqual(lightweight.returncode, 1)
        self.assertIn("annotated", _parse_json(self, lightweight)["error"])

    def test_testflight_notes_preview_reads_repo_changelog(self) -> None:
        draft = self.run_repo_cli("testflight", "notes", "--preview", "--json")
        self.assertEqual(draft.returncode, 0, draft.stderr or draft.stdout)
        self.assertIn("Add end-to-end CLI verification", _parse_json(self, draft)["result"]["text"])

        # Matching current VERSION prefers the non-empty unreleased draft; older version reads its archive.
        matching = self.run_repo_cli("testflight", "notes", "--version", "1.2.0", "--preview", "--json")
        self.assertEqual(matching.returncode, 0, matching.stderr or matching.stdout)
        self.assertIn("Add end-to-end CLI verification", _parse_json(self, matching)["result"]["text"])

        (self.repo / "VERSION").write_text("2.0.0\n", encoding="utf-8")
        older = self.run_repo_cli("testflight", "notes", "--version", "1.2.0", "--preview", "--json")
        self.assertEqual(older.returncode, 0, older.stderr or older.stdout)
        self.assertIn("Archived release note entry", _parse_json(self, older)["result"]["text"])

    def test_ci_skip_tests_clean_and_doctor_end_to_end(self) -> None:
        ok = self.run_repo_cli("ci", "--skip-tests", "--json")
        self.assertEqual(ok.returncode, 0, ok.stderr or ok.stdout)
        self.assertEqual(_parse_json(self, ok)["result"], {"version": "1.2.0", "tests": []})

        (self.repo / "CHANGELOG.md").write_text("# Broken\n", encoding="utf-8")
        bad = self.run_repo_cli("ci", "--skip-tests", "--json")
        self.assertEqual(bad.returncode, 1)
        self.assertIn("CHANGELOG", _parse_json(self, bad)["error"])

        # Real clean deletes generated directories only inside the temp repo.
        artifact = self.repo / "build" / "sample.bin"
        artifact.parent.mkdir(parents=True)
        artifact.write_bytes(b"123456")
        measured = self.run_repo_cli("size", str(artifact), "--json")
        self.assertEqual(measured.returncode, 0)
        self.assertEqual(_parse_json(self, measured)["result"][0]["bytes"], 6)

        cleaned = self.run_repo_cli("clean", "build", "--json")
        self.assertEqual(cleaned.returncode, 0)
        self.assertFalse((self.repo / "build").exists())

        # Real doctor against synthetic toolchain directory.
        self.pin_core()
        for tool in ("cargo", "rustc", "xcodegen", "xcodebuild", "xcrun", "cmake"):
            _make_stub_tool(self.bin_dir, tool)
        (self.bin_dir / "git").symlink_to(shutil.which("git"))
        _make_stub_tool(self.bin_dir, "rustup", "#!/bin/sh\necho 'aarch64-apple-ios aarch64-apple-ios-sim "
                        "x86_64-apple-ios aarch64-apple-darwin x86_64-apple-darwin'\n")
        doctor_env = _clean_env(HOME=str(self.home), PATH=str(self.bin_dir))
        doc_ok = self.run_repo_cli("doctor", "--json", env=doctor_env)
        self.assertEqual(doc_ok.returncode, 0, doc_ok.stdout)
        self.assertTrue(_parse_json(self, doc_ok)["ok"])

        (self.bin_dir / "cargo").unlink()
        doc_fail = self.run_repo_cli("doctor", "--json", env=doctor_env)
        self.assertEqual(doc_fail.returncode, 1)
        payload = _parse_json(self, doc_fail)
        self.assertFalse(payload["ok"])
        self.assertTrue(any("cargo" in line for line in payload.get("messages", [])))


if __name__ == "__main__":
    unittest.main()
