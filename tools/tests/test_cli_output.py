"""Global options must compose across command groups without running a dry plan."""

import io
import json
import subprocess
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from tools.proxycat_build import assets, clean, project
from tools.proxycat_build.cli import main


class CommandOutputTests(unittest.TestCase):
    def invoke(self, *args):
        with redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as err:
            code = main(list(args))
        return code, out.getvalue(), err.getvalue()

    def test_global_options_work_at_any_level_and_skip_all_side_effects(self):
        with (
            patch.object(assets, "fetch") as fetch,
            patch.object(project, "generate") as generate,
            patch.object(clean, "clean") as delete,
            patch("subprocess.run") as run,
        ):
            for args, action in (
                (["--json", "setup", "--assets", "--dry-run"], "setup"),
                (["assets", "--dry-run", "fetch", "geo", "--json"], "assets fetch"),
                (["--dry-run", "clean", "--rust-cache", "--json"], "clean"),
                (["--json", "build", "sim", "--dry-run"], "build sim"),
                (["build", "--dry-run", "sim", "--json"], "build sim"),
                (["assets", "--json", "fetch", "geo", "--dry-run"], "assets fetch"),
            ):
                with self.subTest(args=args):
                    code, output, errors = self.invoke(*args)
                    self.assertEqual((code, errors), (0, ""))
                    payload = json.loads(output)
                    self.assertEqual(payload["command"], action)
                    self.assertTrue(payload["dry_run"])
                    self.assertTrue(payload["result"]["steps"])
            for operation in (fetch, generate, delete, run):
                operation.assert_not_called()

    def test_json_errors_and_quiet_mode(self):
        with patch.dict("os.environ", {}, clear=True):
            code, output, errors = self.invoke("build", "device", "--json")
            self.assertEqual((code, errors), (2, ""))
            self.assertIn("TEAM", json.loads(output)["error"])
        code, output, errors = self.invoke("test", "unknown", "--json")
        self.assertEqual((code, errors), (2, ""))
        self.assertFalse(json.loads(output)["ok"])
        self.assertEqual(self.invoke("--quiet", "version"), (0, "", ""))

    def test_json_captures_child_output_and_reports_failures(self):
        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 1, "", "failed")) as run:
            code, output, errors = self.invoke("test", "python", "--json")
        self.assertEqual((code, errors), (1, ""))
        self.assertTrue(run.call_args.kwargs["capture_output"])
        payload = json.loads(output)
        self.assertFalse(payload["ok"])
        self.assertIn("failed", payload["messages"])

    def test_quiet_mode_prints_failure_diagnostics_to_stderr_and_stays_silent_on_success(self):
        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, "ok out\n", "ok err\n")):
            self.assertEqual(self.invoke("test", "python", "--quiet"), (0, "", ""))

        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 1, "failing out\n", "failing err\n")):
            code, output, errors = self.invoke("test", "python", "--quiet")
        self.assertEqual((code, output), (1, ""))
        self.assertIn("failing out", errors)
        self.assertIn("failing err", errors)
        self.assertIn("error: command failed with exit code 1", errors)

        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 1, "failing out\n", "failing err\n")):
            code, output, errors = self.invoke("test", "python", "--quiet", "--json")
        self.assertEqual((code, errors), (1, ""))
        payload = json.loads(output)
        self.assertFalse(payload["ok"])
        self.assertIn("failing err", payload["messages"])

        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 1, "", "simctl boom\n")):
            code, output, errors = self.invoke("devices", "sim", "--quiet")
        self.assertEqual((code, output), (1, ""))
        self.assertIn("simctl boom", errors)
        self.assertIn("error: command failed with exit code 1", errors)

    def test_verbose_shows_command_context_without_dumping_environment(self):
        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0)):
            code, output, errors = self.invoke("test", "python", "--verbose")
        self.assertEqual(code, 0)
        self.assertIn(sys.executable, output + errors)
        self.assertIn("cwd", output + errors)

    def test_project_passthrough_owns_arguments_after_double_dash(self):
        with patch.object(project, "generate") as generate:
            code, _, _ = self.invoke("project", "--", "--json", "--dry-run")
        self.assertEqual(code, 0)
        generate.assert_called_once_with("--json", "--dry-run", team=None)

    def test_preview_of_publishing_never_reads_keys_or_contacts_services(self):
        with (
            patch("tools.proxycat_build.asc.Client", side_effect=AssertionError("contacted Apple")),
            patch("subprocess.run", side_effect=AssertionError("ran external command")),
            patch("pathlib.Path.write_text", side_effect=AssertionError("wrote files")),
        ):
            for args in (
                "archive all", "export ipa", "sign notarize ProxyCat.pkg",
                "release prepare 1.2.3", "release tag 1.2.3", "release github",
                "asc upload macos", "asc submit ios", "asc release ios",
                "testflight distribute --group QA", "testflight expire --build 12",
                "testflight upload ios", "version set 1.2.3", "deps update meow-rs",
            ):
                with self.subTest(command=args):
                    code, output, _ = self.invoke(*args.split(), "--dry-run", "--json")
                    self.assertEqual(code, 0)
                    self.assertTrue(json.loads(output)["dry_run"])

    def test_version_json_contains_structured_fields(self):
        code, output, _ = self.invoke("version", "--json")
        self.assertEqual(code, 0)
        result = json.loads(output)["result"]
        self.assertTrue(result["version"])
        self.assertTrue(result["build_number"])
