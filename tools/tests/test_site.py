"""Verify the static documentation site builds cleanly with valid local links and assets."""

from __future__ import annotations

import importlib.util
import tempfile
import unittest
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlsplit

from tools.proxycat_build.config import ROOT


def _load_site_builder():
    spec = importlib.util.spec_from_file_location("proxycat_site_build", ROOT / "site" / "build.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class _PageInspector(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.ids: set[str] = set()
        self.refs: list[tuple[str, str]] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attributes = dict(attrs)
        element_id = attributes.get("id")
        if element_id:
            self.ids.add(element_id)
        for attr in ("href", "src"):
            value = attributes.get(attr)
            if value:
                self.refs.append((attr, value))


class SiteBuildTests(unittest.TestCase):
    def test_shots_match_current_gallery_assets(self) -> None:
        site_build = _load_site_builder()
        declared = [slug for group in site_build.SHOTS.values() for slug, _, _ in group]
        self.assertEqual(len(declared), len(set(declared)), "duplicate screenshot slugs in SHOTS")
        actual = sorted(path.stem for path in (ROOT / "assets").glob("*.png"))
        self.assertEqual(sorted(declared), actual)

    def test_meow_version_reads_submodule_manifest_or_lockfile_fallback(self) -> None:
        site_build = _load_site_builder()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "libmeow").mkdir()
            (root / "libmeow" / "Cargo.lock").write_text(
                '[[package]]\nname = "meow-common"\nversion = "0.34.1"\n',
                encoding="utf-8",
            )
            self.assertEqual(site_build.meow_version(root), "0.34.1")
            (root / "meow-rs").mkdir()
            (root / "meow-rs" / "Cargo.toml").write_text(
                '[workspace]\n[workspace.package]\nversion = "0.35.0"\n',
                encoding="utf-8",
            )
            self.assertEqual(site_build.meow_version(root), "0.35.0")

    def test_site_build_resolves_every_local_reference_and_anchor(self) -> None:
        site_build = _load_site_builder()
        expected_commit = site_build.meow_commit()
        expected_version = site_build.meow_version()
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "pages"
            site_build.build(out)

            expected_pages = {"index.html", "guide.html", "gallery.html", "meow.html", "mitm.html"}
            actual_pages = {path.name for path in out.glob("*.html")}
            self.assertEqual(actual_pages, expected_pages)
            self.assertEqual(expected_pages, {f"{slug}.html" for slug in site_build.NAV})

            meow_html = (out / "meow.html").read_text(encoding="utf-8")
            self.assertIn(f"meow-rs/tree/{expected_commit}", meow_html)
            self.assertIn(f"（v{expected_version}）", meow_html)
            self.assertNotIn("$meow_commit", meow_html)
            self.assertNotIn("$meow_version", meow_html)

            parsed: dict[str, _PageInspector] = {}
            for page in sorted(out.glob("*.html")):
                text = page.read_text(encoding="utf-8")
                self.assertIn("meow-rs", text)
                inspector = _PageInspector()
                inspector.feed(text)
                inspector.close()
                parsed[page.name] = inspector

            for name, inspector in parsed.items():
                for attr, raw in inspector.refs:
                    parts = urlsplit(raw)
                    if parts.scheme or parts.netloc:
                        continue
                    target_name = parts.path or name
                    target = (out / target_name).resolve()
                    self.assertTrue(
                        target.is_relative_to(out.resolve()) and target.is_file() and target.stat().st_size > 0,
                        f"{name}: broken local {attr}={raw!r}",
                    )
                    if parts.fragment:
                        self.assertIn(
                            target.name,
                            parsed,
                            f"{name}: fragment reference targets non-HTML file {raw!r}",
                        )
                        self.assertIn(
                            parts.fragment,
                            parsed[target.name].ids,
                            f"{name}: missing anchor #{parts.fragment} in {target.name}",
                        )
