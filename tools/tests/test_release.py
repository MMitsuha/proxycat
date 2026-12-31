"""Release commands run against private fixtures. Never contact Apple or GitHub."""

from __future__ import annotations

import io
import os
import subprocess
import tempfile
import unittest
from contextlib import ExitStack, redirect_stdout
from datetime import date
from pathlib import Path
from unittest.mock import patch

from tools.proxycat_build import changelog, cli, project, release, versions, workflows, xcode
from tools.proxycat_build.config import BuildError

_HISTORY = "## [1.2.3] - 2026-01-01\n\n### 变更\n\n- old  \n"
_DRAFT = "### 新增\n\n- new\n\n### 修复\n\n- fix"
_LOG = f"# 更新日志\n\n## [未发布]\n\n{_DRAFT}\n\n{_HISTORY}"


class ReleaseFixture(unittest.TestCase):
    def setUp(self) -> None:
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.version = self.root / "VERSION"
        self.version.write_text("1.2.3\n", encoding="utf-8")
        self.log = self.root / "CHANGELOG.md"
        self.log.write_text(_LOG, encoding="utf-8")
        self.stack.enter_context(redirect_stdout(io.StringIO()))
        self.stack.enter_context(patch.dict(os.environ, {
            "PATH": os.environ["PATH"], "HOME": str(self.root), "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
        }, clear=True))
        self.generate = self.stack.enter_context(patch.object(project, "generate"))
        self.stack.enter_context(patch.object(release, "ROOT", self.root))
        self.stack.enter_context(patch.object(changelog, "ROOT", self.root))

    def command(self, *args: str):
        parser = cli._BuildParser(prog="build.py")
        release.register(cli._commands(parser), cli._commands)
        options = vars(parser.parse_args(args))
        self.assertEqual(options.pop("command"), args[0])
        self.assertEqual(options.pop("_route"), " ".join(args[:2]))
        options.pop("_summary")
        return options.pop("handler")(**options)


class VersionTests(ReleaseFixture):
    def test_bare_version_keeps_the_existing_display(self) -> None:
        with patch.object(versions, "capture", return_value="abcd123"), patch.dict(
            os.environ, {"PROXYCAT_MARKETING_VERSION": "2.0.1", "PROXYCAT_BUILD_NUMBER": "78"}
        ), redirect_stdout(io.StringIO()) as out:
            self.command("version")
        for value in ("2.0.1", "78", "abcd123", "DEVELOPMENT_TEAM"):
            self.assertIn(value, out.getvalue())

    def test_set_and_bump_only_change_version_and_reset_lower_components(self) -> None:
        for args, value in (
            (("set", "4.9.9"), "4.9.9"),
            (("bump", "patch"), "4.9.10"),
            (("bump", "minor"), "4.10.0"),
            (("bump", "major"), "5.0.0"),
        ):
            with self.subTest(args=args):
                self.command("version", *args)
                self.assertEqual(self.version.read_bytes(), (value + "\n").encode())
        self.assertEqual(self.log.read_text(encoding="utf-8"), _LOG)
        self.generate.assert_not_called()

    def test_reject_invalid_versions_without_writing(self) -> None:
        for value in ("01.2.3", "1.2", "1.2.3-beta", "1.2.3\n", "1.②.3", "v1.2.3"):
            with self.subTest(value=value), self.assertRaises(BuildError):
                self.command("version", "set", value)
        self.assertEqual(self.version.read_bytes(), b"1.2.3\n")
        self.version.write_bytes(b"")
        with self.assertRaises(BuildError):
            self.command("version", "bump", "patch")

    def test_version_check_forwards_platform_and_propagates_conflicts(self) -> None:
        with patch("tools.proxycat_build.asc.check_version", return_value={"version": "1.2.3"}) as online:
            self.assertEqual(self.command("version", "check"), {"version": "1.2.3"})
            online.assert_called_once_with(platform="ios")
            online.side_effect = BuildError("conflict")
            with self.assertRaisesRegex(BuildError, "conflict"):
                self.command("version", "check", "--platform", "macos")
            online.assert_called_with(platform="macos")

    def test_notes_select_one_section_and_reject_missing_or_ambiguous_versions(self) -> None:
        self.assertEqual(changelog.notes(), _DRAFT)
        self.assertEqual(changelog.notes("1.2.3"), "### 变更\n\n- old")
        with self.assertRaises(BuildError):
            changelog.notes("2.0.0")
        self.log.write_text(_LOG + _HISTORY, encoding="utf-8")
        with self.assertRaises(BuildError):
            changelog.notes("1.2.3")


class GitFixture(ReleaseFixture):
    def git(self, *args: str) -> str:
        result = subprocess.run(
            ["git", *args], cwd=self.root, capture_output=True, text=True, check=True,
        )
        return result.stdout.strip()

    def setUp(self) -> None:
        super().setUp()
        self.git("init", "--quiet", "--template=")
        self.git("add", "CHANGELOG.md", "VERSION")
        self.git("commit", "-qm", "Initial fixture")


class LocalReleaseTests(GitFixture):
    def test_prepare_preserves_history_and_leaves_commit_and_tag_to_user(self) -> None:
        head = self.git("rev-parse", "HEAD")
        self.command("release", "prepare", "1.3.0")
        self.assertEqual(self.version.read_bytes(), b"1.3.0\n")
        self.assertEqual(changelog.notes("1.3.0"), _DRAFT)
        self.assertEqual(changelog.notes(), "")
        self.assertIn(f"## [1.3.0] - {date.today()}", self.log.read_text(encoding="utf-8"))
        self.assertTrue(self.log.read_bytes().endswith(_HISTORY.encode()))
        self.assertEqual(self.git("rev-parse", "HEAD"), head)
        self.assertEqual(self.git("diff", "--cached", "--name-only"), "")
        self.assertEqual(self.git("tag", "--list"), "")
        self.generate.assert_called_once_with(recreate=True)

    def test_prepare_can_follow_matching_version_bump_without_an_intermediate_commit(self):
        self.command("version", "bump", "minor")
        self.command("release", "prepare", "1.3.0")
        self.assertEqual(changelog.notes("1.3.0"), _DRAFT)
        self.assertEqual(self.version.read_text(), "1.3.0\n")

    def test_generate_error_restores_both_files(self) -> None:
        def fail(**kwargs):
            self.assertEqual(self.version.read_bytes(), b"1.2.4\n")
            self.assertEqual(changelog.notes("1.2.4"), _DRAFT)
            raise BuildError("XcodeGen failed")

        self.generate.side_effect = fail
        with self.assertRaisesRegex(BuildError, "XcodeGen failed"):
            self.command("release", "prepare", "1.2.4")
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertEqual(self.version.read_bytes(), b"1.2.3\n")
        self.assertEqual(self.log.read_bytes(), _LOG.encode())

    def test_write_failure_restores_already_replaced_version(self) -> None:
        replace = Path.replace

        def fail_log_write(source, destination):
            if destination == self.log:
                raise OSError("cannot replace changelog")
            return replace(source, destination)

        with patch.object(Path, "replace", fail_log_write), self.assertRaises(BuildError):
            self.command("release", "prepare", "1.2.4")
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.generate.assert_not_called()

    def test_rollback_preserves_edits_made_during_regeneration(self) -> None:
        def fail(**kwargs):
            self.log.write_bytes(b"concurrent edit")
            raise BuildError("XcodeGen failed")

        self.generate.side_effect = fail
        with self.assertRaisesRegex(BuildError, "CHANGELOG.md"):
            self.command("release", "prepare", "1.2.4")
        self.assertEqual(self.version.read_bytes(), b"1.2.3\n")
        self.assertEqual(self.log.read_bytes(), b"concurrent edit")

    def test_prepare_leaves_dirty_release_files_untouched(self) -> None:
        self.log.write_bytes(b"local edit")
        with self.assertRaisesRegex(BuildError, "clean"):
            self.command("release", "prepare", "1.2.4")
        self.assertEqual(self.log.read_bytes(), b"local edit")
        self.assertEqual(self.version.read_bytes(), b"1.2.3\n")
        self.generate.assert_not_called()

    def test_prepare_rejects_old_versions_existing_tags_and_conflicting_overrides(self) -> None:
        self.git("tag", "1.2.4")
        for version in ("1.2.2", "1.2.3", "1.2.4"):
            with self.subTest(version=version), self.assertRaises(BuildError):
                self.command("release", "prepare", version)
        with (
            patch.dict(os.environ, {"PROXYCAT_MARKETING_VERSION": "0.9.0"}),
            self.assertRaises(BuildError),
        ):
            self.command("release", "prepare", "1.2.5")
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.generate.assert_not_called()

    def test_prepare_rejects_empty_or_malformed_drafts_and_accepts_curated_notes(self):
        for draft in ("", "### 新增", "### Bad\n\n- x", "## [未发布]\n" + _DRAFT):
            with self.subTest(draft=draft):
                self.log.write_text(_LOG.replace(_DRAFT, draft), encoding="utf-8")
                self.git("commit", "-qam", "Update fixture")
                with self.assertRaises(BuildError):
                    self.command("release", "prepare", "1.2.4")
        self.log.write_text(_LOG, encoding="utf-8")
        self.git("commit", "-qam", "Restore fixture")
        curated = self.root / ".git" / "notes.md"
        curated.write_text("### 变更\n\n- Summary\n", encoding="utf-8")
        self.command("release", "prepare", "1.2.4", "--notes-file", str(curated))
        self.assertEqual(changelog.notes("1.2.4"), "### 变更\n\n- Summary")
        self.assertTrue(self.log.read_bytes().endswith(_HISTORY.encode()))

    def test_tag_refuses_uncommitted_preparation_and_creates_only_an_annotated_tag(self):
        self.command("release", "prepare", "1.3.0")
        with self.assertRaises(BuildError):
            self.command("release", "tag", "1.3.0")
        self.git("commit", "-qam", "Prepare fixture")
        head = self.git("rev-parse", "HEAD")
        with self.assertRaises(BuildError):
            self.command("release", "tag", "1.2.3")
        self.command("release", "tag", "1.3.0")
        self.assertEqual(self.git("rev-parse", "1.3.0^{}"), head)
        self.assertEqual(self.git("cat-file", "-t", "refs/tags/1.3.0"), "tag")
        self.assertEqual(self.git("tag", "--format=%(contents:subject)"), "ProxyCat 1.3.0")
        with self.assertRaises(BuildError):
            self.command("release", "tag", "1.3.0")

    def test_tag_refuses_wrong_archive_date(self):
        self.command("release", "prepare", "1.3.0")
        self.log.write_bytes(self.log.read_bytes().replace(str(date.today()).encode(), b"2000-01-01"))
        self.git("commit", "-qam", "Backdate fixture")
        with self.assertRaises(BuildError):
            self.command("release", "tag", "1.3.0")
        self.assertEqual(self.git("tag", "--list"), "")

    def test_tag_checks_the_commit_even_if_git_status_hides_local_preparation(self):
        self.git("update-index", "--assume-unchanged", "VERSION", "CHANGELOG.md")
        self.command("release", "prepare", "1.3.0")
        self.assertEqual(self.git("status", "--porcelain"), "")
        with self.assertRaises(BuildError):
            self.command("release", "tag", "1.3.0")
        self.assertEqual(self.git("tag", "--list"), "")

    def test_release_check_requires_clean_tree_and_initialized_submodule(self):
        (self.root / "extra").touch()
        with self.assertRaisesRegex(BuildError, "clean"):
            self.command("release", "check", "--skip-tests")
        (self.root / "extra").unlink()
        with self.assertRaisesRegex(BuildError, "submodule"):
            self.command("release", "check", "--skip-tests")

    def test_check_runs_signing_even_when_test_suites_are_skipped(self):
        self.git("init", "--quiet", "--template=", "meow-rs")
        self.git("-C", "meow-rs", "commit", "--allow-empty", "-qm", "Core fixture")
        (self.root / ".gitmodules").write_text(
            '[submodule "meow-rs"]\n\tpath = meow-rs\n\turl = ../core\n', encoding="utf-8",
        )
        self.git("add", ".gitmodules", "meow-rs")
        self.git("commit", "-qm", "Pin core")
        self.git("submodule", "init")
        with (
            patch("tools.proxycat_build.signing.doctor", return_value={"ok": True}) as signing,
            patch.object(workflows, "test_python") as python,
            patch.object(workflows, "test_rust") as rust,
            patch.object(xcode, "test") as swift,
        ):
            self.command("release", "check", "--skip-tests")
            signing.assert_called_once_with(team=None, strict=True)
            for suite in (rust, python, swift):
                suite.assert_not_called()
            self.command("release", "check")
            python.assert_called_once_with()
            rust.assert_called_once_with()
            swift.assert_called_once_with(simulator=False, ui=False)
            signing.side_effect = BuildError("signing failed")
            with self.assertRaisesRegex(BuildError, "signing failed"):
                self.command("release", "check", "--skip-tests")


class GithubReleaseTests(GitFixture):
    def setUp(self) -> None:
        super().setUp()
        self.command("release", "prepare", "1.3.0")
        self.git("commit", "-qam", "Prepared fixture")
        self.git("tag", "-a", "1.3.0", "-m", "ProxyCat 1.3.0")
        self.git("remote", "add", "origin", "git@github.com:example/proxycat.git")
        self.remote_tag = self.git("rev-parse", "refs/tags/1.3.0")
        self.existing = "1.2.3"
        self.requests = []
        self.stack.enter_context(patch.object(release, "require", return_value="fixture-gh"))
        self.stack.enter_context(patch.object(release, "run", side_effect=self.run_local))

    def run_local(self, command, **kwargs):
        args = list(map(str, command))
        if args[0] == "git":
            self.assertIn(args[1], ("rev-parse", "show", "remote", "cat-file", "for-each-ref"))
            return subprocess.run(args, cwd=self.root, check=True, capture_output=True, text=True)
        self.assertEqual(args[0], "fixture-gh")
        if args[1] == "api":
            self.assertEqual(args[args.index("--hostname") + 1], "github.com")
            if "repos/example/proxycat/git/ref/tags/1.3.0" in args:
                self.assertEqual(args[args.index("--jq") + 1], ".object.sha")
                output = self.remote_tag
            else:
                self.assertIn("repos/example/proxycat/releases", args)
                self.assertIn("--paginate", args)
                output = self.existing
        else:
            self.assertEqual(args[1:4], ["release", "create", "1.3.0"])
            source = Path(args[args.index("--notes-file") + 1])
            self.requests.append((args, source.read_text(encoding="utf-8")))
            output = "https://github.com/example/proxycat/releases/tag/1.3.0"
        return subprocess.CompletedProcess(args, 0, stdout=output + "\n")

    def test_publish_only_selected_packages_and_notes_from_the_tag(self):
        self.log.write_text("unrelated local edits", encoding="utf-8")
        ipa = self.root / "ProxyCat.ipa"
        pkg = self.root / "ProxyCat.pkg"
        for path in (ipa, pkg, self.root / "ProxyCat.dmg", self.root / "symbols.zip"):
            path.write_bytes(b"package")
        self.command("release", "github", "--asset", str(ipa), "--asset", str(pkg), "--draft")
        (args, body), = self.requests
        self.assertEqual(body.strip(), _DRAFT)
        self.assertIn("--draft", args)
        self.assertIn("--verify-tag", args)
        self.assertEqual(args[args.index("--repo") + 1], "github.com/example/proxycat")
        self.assertEqual([a for a in args if a.endswith((".ipa", ".pkg", ".dmg", ".zip"))],
                         [str(ipa), str(pkg)])

    def test_verify_tag_requires_the_tagged_revision_and_triggering_sha(self):
        head = self.git("rev-parse", "HEAD")
        for sha in (head, self.remote_tag):
            result = self.command("release", "verify-tag", "1.3.0", "--commit", sha)
            self.assertEqual(result["commit"], head)
        with self.assertRaises(BuildError):
            self.command("release", "verify-tag", "1.3.0", "--commit", "0" * 40)
        with self.assertRaises(BuildError):
            self.command("release", "verify-tag", "v1.3.0")
        self.git("commit", "-q", "--allow-empty", "-m", "Later commit")
        with self.assertRaises(BuildError):
            self.command("release", "verify-tag", "1.3.0")
        self.assertFalse(self.requests)

    def test_verify_tag_rejects_a_lightweight_tag_or_wrong_version(self):
        self.git("tag", "1.3.1")
        self.git("tag", "-a", "1.3.2", "-m", "Wrong version")
        for version in ("1.3.1", "1.3.2"):
            with self.subTest(version=version), self.assertRaises(BuildError):
                self.command("release", "verify-tag", version)

    def test_ci_publish_requires_both_matching_files_and_includes_limitations(self):
        directory = self.root / "packages"
        directory.mkdir()
        ipa = directory / "ProxyCat-1.3.0-iOS-Unsigned.ipa"
        dmg = directory / "ProxyCat-1.3.0-macOS-Preview-NoVPN.dmg"
        ipa.write_bytes(b"ipa")
        with self.assertRaises(BuildError):
            self.command("release", "github", "--packages", str(directory))
        self.assertEqual(self.requests, [])
        dmg.write_bytes(b"dmg")
        (directory / "extra.ipa").touch()
        self.command("release", "github", "--packages", str(directory))
        (command, body), = self.requests
        self.assertEqual(command[-2:], [str(ipa), str(dmg)])
        self.assertIn(_DRAFT, body)
        self.assertIn("自行签名", body)
        self.assertIn("VPN", body)
        self.assertIn("SHA-256", body)
        self.assertIn(ipa.name, body)
        self.assertIn(dmg.name, body)

    def test_publish_explicit_notes_without_implicit_attachments(self):
        (self.root / "ProxyCat.ipa").write_bytes(b"not requested")
        custom = self.root / "notes.txt"
        custom.write_text("Custom summary", encoding="utf-8")
        self.command("release", "github", "--version", "1.3.0", "--notes-file", str(custom))
        (args, body), = self.requests
        self.assertEqual(body.strip(), "Custom summary")
        self.assertNotIn("--draft", args)
        self.assertNotIn(".ipa", " ".join(args))

    def test_missing_or_different_remote_tag_and_duplicate_release_abort_before_creation(self):
        for tag in ("", "0" * 40, self.git("rev-parse", "HEAD")):
            self.remote_tag = tag
            with self.subTest(tag=tag), self.assertRaises(BuildError):
                self.command("release", "github")
        self.remote_tag = self.git("rev-parse", "refs/tags/1.3.0")
        self.existing = "1.3.0\n1.2.3"
        with self.assertRaises(BuildError):
            self.command("release", "github")
        self.assertEqual(self.requests, [])

    def test_reject_unrelated_files_globs_symlinks_and_duplicate_names(self):
        valid = self.root / "ProxyCat.ipa"
        valid.write_bytes(b"package")
        link = self.root / "ProxyCat.dmg"
        link.symlink_to(valid)
        for name in ("key.p8", "ProxyCat.ipa#secret.ipa", "ProxyCat*.ipa", "Other.pkg"):
            path = self.root / name
            path.write_bytes(b"unrelated")
            with self.subTest(name=name), self.assertRaises(BuildError):
                self.command("release", "github", "--asset", str(path))
        with self.assertRaises(BuildError):
            self.command("release", "github", "--asset", str(link))
        with self.assertRaises(BuildError):
            self.command("release", "github", "--asset", str(valid), "--asset", str(valid))
        self.assertEqual(self.requests, [])
