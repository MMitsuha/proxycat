"""Exercise release state transitions against in-memory App Store Connect resources."""

from __future__ import annotations

import io
import os
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch

from tools.proxycat_build import asc, distribution, testflight
from tools.proxycat_build.config import BuildError


def resource(kind, key, **attrs):
    return {"type": kind, "id": key, "attributes": attrs}


def related(obj, key, kind, identifier):
    obj.setdefault("relationships", {})[key] = {"data": {"type": kind, "id": identifier}}
    return obj


class StoreFixture(unittest.TestCase):
    def setUp(self):
        self.app = resource("apps", "101", bundleId="io.proxycat.Pcat", name="ProxyCat")
        self.train = resource("preReleaseVersions", "train", version="1.1.0", platform="IOS")
        self.build = related(resource("builds", "b1", version="90", processingState="VALID", expired=False),
                             "preReleaseVersion", "preReleaseVersions", "train")
        self.version = resource("appStoreVersions", "v1", platform="IOS", versionString="1.1.0",
                                appVersionState="PREPARE_FOR_SUBMISSION", releaseType="MANUAL")
        self.records = {
            "apps": [self.app], "apps/101/appStoreVersions": [self.version],
            "apps/101/reviewSubmissions": [], "reviewSubmissions/r1/items": [],
            "apps/101/betaGroups": [resource("betaGroups", "g1", name="QA", isInternalGroup=True)],
            "builds/b1/betaBuildLocalizations": [],
        }
        self.client = Mock()
        self.client.list.side_effect = lambda path, *a, **kw: self.records[path]
        self.client.request.side_effect = self.response
        self.writes = []
        for context in (
            patch.object(asc, "Client", return_value=self.client),
            patch.dict(os.environ, {}, clear=True),
            redirect_stdout(io.StringIO()),
        ):
            context.__enter__()
            self.addCleanup(context.__exit__, None, None, None)

    def response(self, method, path, *, params=None, data=None):
        if method == "GET" and path == "builds":
            self.filters = params
            return {"data": [self.build] if self.build else [], "included": [self.train]}
        self.writes.append((method, path, data))
        if path == "reviewSubmissions":
            return {"data": resource("reviewSubmissions", "r1", state="READY_FOR_REVIEW")}
        if path == "reviewSubmissionItems":
            self.records["reviewSubmissions/r1/items"].append({"id": "item", **data})
        return {"data": data}


class AppStoreTests(StoreFixture):
    def test_build_lookup_scopes_platform_version_and_number(self):
        build = asc.Store().select("ios", "1.1.0", "90")
        self.assertEqual(build["id"], "b1")
        self.assertEqual(self.filters["filter[app]"], "101")
        self.assertEqual(self.filters["filter[preReleaseVersion.platform]"], "IOS")
        self.assertEqual(self.filters["filter[preReleaseVersion.version]"], "1.1.0")
        self.assertEqual(self.filters["filter[version]"], "90")

    def test_upload_rejects_wrong_archive_before_contacting_apple(self):
        with patch.object(distribution, "archive_info", return_value={
            "platform": "macos", "bundle_id": "io.proxycat.Pcat.Preview"
        }), self.assertRaises(BuildError):
            asc.upload("ios", archive=Path("Preview.xcarchive"))
        self.client.list.assert_not_called()

    def test_upload_uses_archive_version_and_blocks_duplicate_before_export(self):
        info = {"platform": "ios", "bundle_id": "io.proxycat.Pcat", "version": "1.1.0", "build_number": "90"}
        with (
            patch.object(distribution, "archive_info", return_value=info),
            patch.object(distribution, "export_archive") as export,
        ):
            with self.assertRaisesRegex(BuildError, "90"):
                asc.upload("ios", archive=Path("app.xcarchive"))
            export.assert_not_called()
            self.build = None
            result = asc.upload("ios", archive=Path("app.xcarchive"))
            self.assertEqual(export.call_args.kwargs["destination"], "upload")
            self.assertEqual(export.call_args.kwargs["method"], "app-store-connect")
            self.assertEqual(result["build_number"], "90")
            self.assertEqual(self.writes, [])

    def test_validate_has_no_upload_or_api_writes(self):
        with (
            patch.object(distribution, "archive_info", return_value={
                "platform": "ios", "bundle_id": "io.proxycat.Pcat", "version": "1.1.0", "build_number": "90"
            }),
            patch.object(distribution, "export_archive") as export,
        ):
            asc.validate("ios", archive=Path("app.xcarchive"))
        self.assertEqual(export.call_args.kwargs["destination"], "export")
        self.assertEqual(export.call_args.kwargs["method"], "validation")
        self.client.request.assert_not_called()

    def test_submit_only_attaches_selected_build_and_never_releases(self):
        asc.submit("ios", version="1.1.0", build="90")
        self.assertEqual([path for method, path, obj in self.writes], [
            "appStoreVersions/v1", "reviewSubmissions", "reviewSubmissionItems", "reviewSubmissions/r1"
        ])
        update = self.writes[0][2]
        self.assertEqual(update["relationships"]["build"]["data"]["id"], "b1")
        self.assertEqual(update["attributes"]["releaseType"], "MANUAL")
        self.assertEqual(self.writes[-1][2]["attributes"], {"submitted": True})

    def test_submit_rejects_foreign_review_items_before_mutating(self):
        self.records["apps/101/reviewSubmissions"] = [resource("reviewSubmissions", "r1", state="READY_FOR_REVIEW")]
        self.records["reviewSubmissions/r1/items"] = [resource("reviewSubmissionItems", "foreign")]
        with self.assertRaises(BuildError):
            asc.submit("ios", version="1.1.0", build="90")
        self.assertEqual(self.writes, [])

    def test_submit_cannot_use_processing_expired_or_cross_platform_build(self):
        for change in ({"processingState": "PROCESSING"}, {"expired": True}):
            with patch.dict(self.build["attributes"], change), self.assertRaises(BuildError):
                asc.submit("ios", version="1.1.0", build="90")
        self.train["attributes"]["platform"] = "MAC_OS"
        with self.assertRaises(BuildError):
            asc.submit("ios", version="1.1.0", build="90")
        self.assertEqual(self.writes, [])

    def test_release_requires_pending_developer_release(self):
        with self.assertRaises(BuildError):
            asc.release("ios", version="1.1.0")
        self.assertEqual(self.writes, [])
        self.version["attributes"]["appVersionState"] = "PENDING_DEVELOPER_RELEASE"
        asc.release("ios", version="1.1.0")
        self.assertEqual(self.writes[0][1], "appStoreVersionReleaseRequests")
        self.assertEqual(self.writes[0][2]["relationships"]["appStoreVersion"]["data"]["id"], "v1")

    def test_retry_reuses_matching_review_draft_and_does_not_add_duplicate_items(self):
        self.records["apps/101/reviewSubmissions"] = [
            resource("reviewSubmissions", "r1", state="READY_FOR_REVIEW")
        ]
        self.records["reviewSubmissions/r1/items"] = [
            related(resource("reviewSubmissionItems", "i1"), "appStoreVersion", "appStoreVersions", "v1")
        ]
        related(self.version, "build", "builds", "b1")
        asc.submit("ios", version="1.1.0", build="90")
        self.assertEqual([path for _, path, _ in self.writes], ["reviewSubmissions/r1"])

    def test_status_reports_build_processing_and_review_without_writes(self):
        report = asc.status(platform="ios")
        self.assertEqual(report["builds"][0]["processing"], "VALID")
        self.assertEqual(report["versions"][0]["state"], "PREPARE_FOR_SUBMISSION")
        self.assertEqual(self.writes, [])

    def test_duplicate_macos_build_is_detected_across_versions(self):
        with self.assertRaisesRegex(BuildError, "90"):
            asc.Store().check_unused("macos", "2.0.0", "90")
        self.assertNotIn("filter[preReleaseVersion.version]", self.filters)
        self.assertEqual(self.filters["filter[preReleaseVersion.platform]"], "MAC_OS")


class TestFlightTests(StoreFixture):
    def test_preview_of_older_version_uses_its_archived_notes_without_signing(self):
        with (
            patch.object(testflight.versions, "marketing_version", return_value="2.0.0"),
            patch.object(testflight.changelog, "notes", side_effect=lambda v=None: v or "unreleased"),
        ):
            preview = testflight.notes("ios", version="1.1.0", preview=True)
        self.assertEqual(preview["text"], "1.1.0")
        self.client.list.assert_not_called()
    def test_distribute_checks_all_groups_before_adding_any(self):
        with self.assertRaises(BuildError):
            testflight.distribute("ios", version="1.1.0", build="90", groups=["QA", "Missing"])
        self.assertFalse(self.writes)
        testflight.distribute("ios", version="1.1.0", build="90", groups=["g1", "QA"])
        self.assertEqual(self.writes, [
            ("POST", "builds/b1/relationships/betaGroups", [{"type": "betaGroups", "id": "g1"}])
        ])

    def test_notes_create_and_update_the_selected_locale(self):
        testflight.notes("ios", version="1.1.0", build="90", locale="zh-Hans", text="修复")
        self.assertEqual(self.writes[-1][1], "betaBuildLocalizations")
        self.assertEqual(self.writes[-1][2]["attributes"], {"whatsNew": "修复", "locale": "zh-Hans"})
        self.records["builds/b1/betaBuildLocalizations"] = [
            resource("betaBuildLocalizations", "fr", locale="fr-FR"),
            resource("betaBuildLocalizations", "cn", locale="zh-Hans"),
        ]
        testflight.notes("ios", version="1.1.0", build="90", locale="zh-Hans", text="更新")
        self.assertEqual(self.writes[-1][:2], ("PATCH", "betaBuildLocalizations/cn"))
        self.assertEqual(self.writes[-1][2]["attributes"], {"whatsNew": "更新"})

    def test_expire_is_scoped_and_idempotent(self):
        testflight.expire("ios", version="1.1.0", build="90")
        self.build["attributes"]["expired"] = True
        testflight.expire("ios", version="1.1.0", build="90")
        self.assertEqual(self.writes, [
            ("PATCH", "builds/b1", {"type": "builds", "id": "b1", "attributes": {"expired": True}})
        ])

    def test_long_changelog_truncation_strips_dangling_headings(self):
        entry = "- " + ("说明" * 500)
        long_notes = f"### 新增\n\n{entry}\n\n### 变更\n\n- " + ("细节" * 1800)
        self.assertGreater(len(long_notes), 4000)
        with (
            patch.object(testflight.versions, "marketing_version", return_value="1.1.0"),
            patch.object(testflight.changelog, "notes", return_value=long_notes),
        ):
            preview = testflight.notes("ios", version="1.1.0", preview=True)
        self.assertEqual(preview["text"], f"### 新增\n\n{entry}")
        self.assertNotIn("### 变更", preview["text"])

        multi_heading = f"### 新增\r\n\r\n{entry}\r\n\r\n### 变更\r\n\r\n### 修复\r\n\r\n- " + ("细节" * 1800)
        with (
            patch.object(testflight.versions, "marketing_version", return_value="1.1.0"),
            patch.object(testflight.changelog, "notes", return_value=multi_heading),
        ):
            preview = testflight.notes("ios", version="1.1.0", preview=True)
        self.assertEqual(preview["text"], f"### 新增\r\n\r\n{entry}")

        heading_only_prefix = "### 新增\n\n- " + ("长" * 4050)
        with (
            patch.object(testflight.versions, "marketing_version", return_value="1.1.0"),
            patch.object(testflight.changelog, "notes", return_value=heading_only_prefix),
            self.assertRaises(BuildError) as raised,
        ):
            testflight.notes("ios", version="1.1.0", preview=True)
        self.assertEqual(raised.exception.exit_code, 2)
