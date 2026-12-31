"""TestFlight operations on an exact platform/version/build in App Store Connect."""

from __future__ import annotations

import re
from pathlib import Path

from . import asc, changelog, versions
from .config import BuildError, add_platform


def _groups(store: asc.Store) -> list[dict]:
    return [
        {"id": row["id"], "name": row["attributes"]["name"],
         "internal": row["attributes"].get("isInternalGroup", False)}
        for row in store.client.list(f"apps/{store.id}/betaGroups")
    ]


def groups() -> list[dict]:
    rows = _groups(asc.Store())
    for row in rows:
        kind = "internal" if row["internal"] else "external"
        print(f"{row['id']}  {kind}  {row['name']}")
    if not rows:
        print("No beta groups.")
    return rows


def distribute(platform: str, *, groups: list[str], version=None, build=None) -> dict:
    store = asc.Store()
    item = store.select(platform, version or versions.marketing_version(), build or versions.build_number())
    available = _groups(store)
    selected = {}
    for value in groups:
        matches = [g for g in available if value in (g["name"], g["id"])]
        if len(matches) != 1:
            raise BuildError(f"expected a single beta group for {value!r}, found {len(matches)}")
        group = matches[0]
        selected[group["id"]] = group
    if not selected:
        raise BuildError("specify at least one --group", exit_code=2)
    store.client.request("POST", f"builds/{item['id']}/relationships/betaGroups",
                         data=[{"type": "betaGroups", "id": key} for key in selected])
    print(f"Assigned build {item['build_number']} to {', '.join(g['name'] for g in selected.values())}")
    if any(not group["internal"] for group in selected.values()):
        print("External testing may require Beta App Review before testers can install the build.")
    return {"build_id": item["id"], "groups": list(selected.values())}


_TRAILING_HEADING = re.compile(r"(?:^|\r?\n)[ \t]*#{1,6}(?:[ \t]+[^\r\n]*)?\s*$")


def _strip_trailing_headings(text: str) -> str:
    trimmed = text.rstrip()
    while True:
        updated = _TRAILING_HEADING.sub("", trimmed).rstrip()
        if updated == trimmed:
            return trimmed
        trimmed = updated


def _content(version: str, text: str | None, file: Path | None) -> str:
    if file is not None:
        text = file.expanduser().read_text(encoding="utf-8")
    if text is None:
        draft = changelog.notes() if version == versions.marketing_version() else ""
        text = draft or changelog.notes(version)
        # Avoid cutting a long Markdown item in half when using the draft as a summary.
        if len(text) > 4000:
            end = text.rfind("\n- ", 0, 4000)
            if end > 0:
                trimmed = _strip_trailing_headings(text[:end])
                if trimmed:
                    text = trimmed
                    print("Using the first complete entries that fit the TestFlight text limit.")
    text = text.strip()
    if not text or len(text) > 4000:
        raise BuildError("TestFlight notes must contain 1 to 4000 characters", exit_code=2)
    return text


def notes(platform: str, *, version=None, build=None, locale="zh-Hans", text=None, file=None,
          preview=False) -> dict:
    version = version or versions.marketing_version()
    content = _content(version, text, file)
    if preview:
        print(content)
        return {"locale": locale, "text": content}
    store = asc.Store()
    item = store.select(platform, version, build or versions.build_number())
    path = f"builds/{item['id']}/betaBuildLocalizations"
    rows = [row for row in store.client.list(path) if row["attributes"]["locale"] == locale]
    if len(rows) > 1:
        raise BuildError(f"multiple TestFlight localizations for {locale}")
    payload = {"type": "betaBuildLocalizations", "attributes": {"whatsNew": content}}
    if rows:
        identifier = rows[0]["id"]
        payload["id"] = identifier
        store.client.request("PATCH", f"betaBuildLocalizations/{identifier}", data=payload)
    else:
        payload["attributes"]["locale"] = locale
        payload["relationships"] = {"build": asc.link("builds", item["id"])}
        store.client.request("POST", "betaBuildLocalizations", data=payload)
    print(f"Updated {locale} notes for {platform} {version} ({item['build_number']})")
    return {"build_id": item["id"], "locale": locale, "characters": len(content)}


def expire(platform: str, *, build: str, version=None) -> dict:
    store = asc.Store()
    item = store.select(platform, version or versions.marketing_version(), build, active=False)
    if not item["expired"]:
        store.client.request("PATCH", f"builds/{item['id']}", data={
            "type": "builds", "id": item["id"], "attributes": {"expired": True},
        })
    print(f"Expired {platform} {item['version']} ({build})")
    return {"build_id": item["id"], "expired": True}


def register(add, commands):
    group = commands(add("testflight", "Upload builds and manage beta distribution"), "action")
    asc.upload_options(group("upload", "Archive and upload to TestFlight without assigning testers", asc.upload))
    asc.listing_options(group("builds", "Show TestFlight builds and processing state", asc.builds))
    group("groups", "List beta group names and IDs", groups)
    assign = group("distribute", "Add a processed build to beta groups", distribute)
    assign.add_argument("--group", dest="groups", required=True, action="append",
                        help="exact group name or ID (repeatable)")
    update = group("notes", "Update What to Test from CHANGELOG.md, text or a file", notes)
    update.add_argument("--locale", default="zh-Hans")
    source = update.add_mutually_exclusive_group()
    source.add_argument("--text")
    source.add_argument("--file", type=Path)
    update.add_argument("--preview", action="store_true", help="print notes locally without uploading")
    stop = group("expire", "End beta testing for a specific build", expire)
    add_platform(assign, update, stop, default="ios")
    for action in (assign, update, stop):
        action.add_argument("--version", help="marketing version (default: local version)")
        action.add_argument("--build", required=action is stop, help="build number")
