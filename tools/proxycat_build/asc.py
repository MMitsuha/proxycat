"""App Store Connect reads, upload preflight, App Review and manual release."""

from __future__ import annotations

import os
import re
from pathlib import Path

from . import distribution, versions
from .config import BUILD_DIR, BuildError
from .connect import Client

PLATFORMS = {"ios": "IOS", "macos": "MAC_OS"}


def link(kind: str, identifier: str) -> dict:
    return {"data": {"type": kind, "id": identifier}}


def _related(obj: dict, name: str) -> str | None:
    return (obj.get("relationships", {}).get(name, {}).get("data") or {}).get("id")


def _one(rows: list, description: str) -> dict:
    if len(rows) != 1:
        raise BuildError(f"expected one {description}, found {len(rows)}")
    return rows[0]


def _number(value: str) -> str:
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value):
        raise BuildError(f"invalid version or build number: {value!r}", exit_code=2)
    return value


def _state(item: dict) -> str:
    attrs = item["attributes"]
    return attrs.get("appVersionState") or attrs.get("appStoreState") or "UNKNOWN"


class Store:
    """All lookups are scoped to the production bundle and the caller's team."""

    def __init__(self):
        self.client = Client()
        bundle = distribution.BUNDLE_ID
        app_id = os.environ.get("ASC_APP_ID", "").strip()
        params = {"filter[bundleId]": bundle}
        if app_id:
            params["filter[id]"] = app_id
        self.app = _one(self.client.list("apps", params, limit=2), f"application for {bundle}")
        self.id = self.app["id"]
        if self.app["attributes"]["bundleId"] != bundle or (app_id and self.id != app_id):
            raise BuildError("App Store Connect returned a different application")

    def builds(self, platform=None, version=None, build=None, limit=20) -> list[dict]:
        if not 1 <= limit <= 200:
            raise BuildError("--limit must be between 1 and 200", exit_code=2)
        filters = {"filter[app]": self.id, "include": "preReleaseVersion,betaAppReviewSubmission",
                   "sort": "-uploadedDate", "limit": limit}
        if platform:
            filters["filter[preReleaseVersion.platform]"] = PLATFORMS[platform]
        if version is not None:
            filters["filter[preReleaseVersion.version]"] = _number(version)
        if build is not None:
            filters["filter[version]"] = _number(build)
        page = self.client.request("GET", "builds", params=filters)
        refs = {(r["type"], r["id"]): r["attributes"] for r in page.get("included", [])}
        result = []
        for row in page["data"]:
            attrs = row["attributes"]
            train = refs.get(("preReleaseVersions", _related(row, "preReleaseVersion")), {})
            review = refs.get(("betaAppReviewSubmissions", _related(row, "betaAppReviewSubmission")), {})
            result.append({
                "id": row["id"], "version": train.get("version"), "platform": train.get("platform"),
                "build_number": attrs["version"], "processing": attrs.get("processingState"),
                "expired": attrs.get("expired"), "uploaded": attrs.get("uploadedDate"),
                "beta_review": review.get("betaReviewState"),
            })
        return result

    def select(self, platform: str, version: str, build: str, *, active=True) -> dict:
        item = _one(self.builds(platform, version, build, limit=2), f"{platform} {version} ({build})")
        if (item["platform"], item["version"], item["build_number"]) != (PLATFORMS[platform], version, build):
            raise BuildError("returned build does not match the requested platform, version and number")
        if active and (item["processing"] != "VALID" or item["expired"] is not False):
            raise BuildError(f"build {build} must be successfully processed and unexpired")
        return item

    def check_unused(self, platform: str, version: str, build: str) -> None:
        # macOS build numbers must not be reused across marketing versions.
        scope = version if platform == "ios" else None
        if self.builds(platform, scope, build, limit=1):
            raise BuildError(f"{platform} build {build} already exists on App Store Connect")

    def store_versions(self, platform=None, version=None, limit=20) -> list[dict]:
        params = {"include": "build"}
        if platform:
            params["filter[platform]"] = PLATFORMS[platform]
        if version is not None:
            params["filter[versionString]"] = _number(version)
        return self.client.list(f"apps/{self.id}/appStoreVersions", params, limit=limit)

    def version(self, platform: str, version: str) -> dict:
        row = _one(self.store_versions(platform, version, limit=2), f"{platform} store version {version}")
        attrs = row["attributes"]
        if attrs["platform"] != PLATFORMS[platform] or attrs["versionString"] != version:
            raise BuildError("App Store version does not match the requested platform or version")
        return row


def check_version(platform="ios") -> dict:
    version, build = _number(versions.marketing_version()), _number(versions.build_number())
    store = Store()
    store.check_unused(platform, version, build)
    latest = store.builds(platform, limit=1)
    print(f"{platform} {version} ({build}) is unused on App Store Connect")
    if latest:
        print(f"Last upload: {latest[0]['version']} ({latest[0]['build_number']})")
    return {"platform": platform, "version": version, "build_number": build,
            "latest": latest[0] if latest else None}


def doctor() -> dict:
    store = Store()
    store.builds(limit=1)
    store.store_versions(limit=1)
    store.client.list(f"apps/{store.id}/betaGroups", limit=1)
    name = store.app["attributes"]["name"]
    print(f"Authenticated for {name} ({store.id}). Builds, versions and beta groups are readable.")
    return {"name": name, "app_id": store.id, "bundle_id": distribution.BUNDLE_ID,
            "readable": ["builds", "appStoreVersions", "betaGroups"]}


def _print_builds(rows: list[dict]) -> None:
    if not rows:
        print("No matching builds.")
    for row in rows:
        state = "EXPIRED" if row["expired"] else row["processing"]
        print(f"{row['platform']} {row['version']} ({row['build_number']})  {state}  "
              f"{row['beta_review'] or '-'}  {row['uploaded'] or '-'}  {row['id']}")


def builds(*, platform=None, version=None, limit=20) -> list[dict]:
    rows = Store().builds(platform, version, limit=limit)
    _print_builds(rows)
    return rows


def status(*, platform=None, version=None, limit=20) -> dict:
    store = Store()
    rows = store.builds(platform, version, limit=limit)
    _print_builds(rows)
    states = []
    for item in store.store_versions(platform, version, limit):
        attrs = item["attributes"]
        state = {"id": item["id"], "platform": attrs["platform"], "version": attrs["versionString"],
                 "state": _state(item), "build_id": _related(item, "build")}
        print(f"{state['platform']} {state['version']}  {state['state']}")
        states.append(state)
    return {"builds": rows, "versions": states}


def _deliver(platform, *, send, archive=None, output=None, team=None, configuration="Release") -> dict:
    if archive is None:
        # Resolve the production app before spending time compiling an upload.
        store = Store() if send else None
        archive = distribution.archive(platform, team=team, configuration=configuration)
    else:
        store = None
    info = distribution.archive_info(archive)
    if info["platform"] != platform or info["bundle_id"] != distribution.BUNDLE_ID:
        raise BuildError(f"expected a production {platform} archive for {distribution.BUNDLE_ID}")
    version = _number(info["version"])
    build = _number(info["build_number"])
    if send:
        (store or Store()).check_unused(platform, version, build)
    directory = distribution.export_archive(
        archive, method="app-store-connect" if send else "validation",
        destination="upload" if send else "export", output=output or BUILD_DIR / "exports", team=team,
    )
    action = "Uploaded" if send else "Validated"
    print(f"{action} {platform} {version} ({build})")
    return {**info, "output": directory, "uploaded": send}


def validate(platform: str, **options) -> dict:
    return _deliver(platform, send=False, **options)


def upload(platform: str, **options) -> dict:
    return _deliver(platform, send=True, **options)


def _review_items(store, submission_id, version_id) -> bool:
    items = store.client.list(f"reviewSubmissions/{submission_id}/items", {"include": "appStoreVersion"})
    if not items:
        return False
    if len(items) != 1 or _related(items[0], "appStoreVersion") != version_id:
        raise BuildError("the review draft contains other items; review it in App Store Connect")
    return True


def submit(platform: str, *, version=None, build=None) -> dict:
    version, build = version or versions.marketing_version(), build or versions.build_number()
    store = Store()
    item = store.select(platform, version, build)
    release_version = store.version(platform, version)
    version_id = release_version["id"]
    state = _state(release_version)
    if state not in ("PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "DEVELOPER_REJECTED",
                     "METADATA_REJECTED", "REJECTED", "INVALID_BINARY"):
        raise BuildError(f"{version} is not editable for review ({state})")

    client = store.client
    drafts = client.list(f"apps/{store.id}/reviewSubmissions", {
        "filter[platform]": PLATFORMS[platform], "filter[state]": "READY_FOR_REVIEW"
    })
    if len(drafts) > 1:
        raise BuildError("multiple review drafts exist; select the intended draft in App Store Connect")
    draft = drafts[0]["id"] if drafts else None
    attached = draft and _review_items(store, draft, version_id)
    if _related(release_version, "build") != item["id"] or release_version["attributes"].get("releaseType") != "MANUAL":
        client.request("PATCH", f"appStoreVersions/{version_id}", data={
            "type": "appStoreVersions", "id": version_id,
            "attributes": {"releaseType": "MANUAL"},
            "relationships": {"build": link("builds", item["id"])},
        })
    if not draft:
        draft = client.request("POST", "reviewSubmissions", data={
            "type": "reviewSubmissions", "attributes": {"platform": PLATFORMS[platform]},
            "relationships": {"app": link("apps", store.id)},
        })["data"]["id"]
    if not attached:
        client.request("POST", "reviewSubmissionItems", data={
            "type": "reviewSubmissionItems", "relationships": {
                "reviewSubmission": link("reviewSubmissions", draft),
                "appStoreVersion": link("appStoreVersions", version_id),
            },
        })
    # Recheck immediately before submission so a retry cannot submit unrelated content.
    if not _review_items(store, draft, version_id):
        raise BuildError("review item has not appeared yet; retry after Apple finishes processing it")
    client.request("PATCH", f"reviewSubmissions/{draft}", data={
        "type": "reviewSubmissions", "id": draft, "attributes": {"submitted": True},
    })
    print(f"Submitted {platform} {version} ({build}) for review with manual release")
    return {"submission_id": draft, "version": version, "build_number": build, "platform": platform}


def release(platform: str, *, version=None) -> dict:
    version = version or versions.marketing_version()
    store = Store()
    row = store.version(platform, version)
    if _state(row) != "PENDING_DEVELOPER_RELEASE":
        raise BuildError(f"{version} is {_state(row)}, expected PENDING_DEVELOPER_RELEASE")
    store.client.request("POST", "appStoreVersionReleaseRequests", data={
        "type": "appStoreVersionReleaseRequests",
        "relationships": {"appStoreVersion": link("appStoreVersions", row["id"])},
    })
    print(f"Requested public release of {platform} {version}")
    return {"version_id": row["id"], "version": version, "platform": platform}


def listing_options(parser):
    parser.add_argument("--platform", choices=tuple(PLATFORMS))
    parser.add_argument("--version", help="marketing version filter")
    parser.add_argument("--limit", type=int, default=20, help="1 to 200 (default: 20)")


def upload_options(parser):
    parser.add_argument("platform", choices=tuple(PLATFORMS))
    parser.add_argument("--archive", type=Path, help="use this archive instead of building one")
    parser.add_argument("--output", type=Path, help="export or upload logs directory")
    parser.add_argument("--team", help="Apple team ID")
    parser.add_argument("-c", "--configuration", default="Release")


def register(add, commands):
    group = commands(add("asc", "Manage App Store Connect builds, review and releases"), "action")
    group("doctor", "Check authentication and read permissions for ProxyCat", doctor)
    listing_options(group("builds", "List App Store Connect builds", builds))
    listing_options(group("status", "Show build processing and review status", status))
    upload_options(group("validate", "Validate an archive with Xcode", validate))
    upload_options(group("upload", "Upload a build without submitting it for review", upload))
    review = group("submit", "Submit an existing store version for review with manual release", submit)
    review.add_argument("--build", help="build number (default: local build number)")
    publish = group("release", "Request publication of an approved version", release)
    for parser in (review, publish):
        parser.add_argument("platform", choices=tuple(PLATFORMS))
        parser.add_argument("--version", help="marketing version (default: local version)")
