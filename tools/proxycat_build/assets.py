"""Geo database and external-UI asset downloads."""

from __future__ import annotations

import hashlib
import os
import shutil
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

from .config import (
    DEFAULT_GEO_BASE,
    DEFAULT_UI_TARBALL,
    GEO_DIR,
    GEO_FILES,
    UI_DIR,
    BuildError,
)

_USER_AGENT = "proxycat-build/1.0"
_BUNDLE_SHA256_MARKER = ".proxycat-bundle-sha256"
_INSTALLED_SHA256_MARKER = ".proxycat-installed-sha256"
_FINGERPRINT_IGNORED = frozenset({
    _BUNDLE_SHA256_MARKER,
    _INSTALLED_SHA256_MARKER,
    ".gitkeep",
})


def geo_plan(base: str | None = None) -> list[tuple[str, str, str]]:
    """Return ``(remote, local, url)`` tuples for the geo downloads."""
    resolved_base = (base or os.environ.get("GEO_BASE") or DEFAULT_GEO_BASE).rstrip("/")
    return [
        (remote, local, f"{resolved_base}/{remote}") for remote, local in GEO_FILES
    ]


def download(url: str, destination: Path, *, attempts: int = 3) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_name(destination.name + ".tmp")
    request = urllib.request.Request(url, headers={"User-Agent": _USER_AGENT})

    last_error: Exception | None = None
    for attempt in range(1, attempts + 1):
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                expected_header = response.headers.get("Content-Length")
                try:
                    expected = int(expected_header) if expected_header else None
                except ValueError:
                    expected = None
                received = 0
                with temporary.open("wb") as handle:
                    while True:
                        chunk = response.read(1024 * 1024)
                        if not chunk:
                            break
                        handle.write(chunk)
                        received += len(chunk)
                if expected is not None and received != expected:
                    raise BuildError(
                        f"incomplete download for {url}: "
                        f"got {received} of {expected} bytes"
                    )
            os.replace(temporary, destination)
            return
        except (urllib.error.URLError, OSError, BuildError) as error:
            last_error = error
            temporary.unlink(missing_ok=True)
            if attempt < attempts:
                print(
                    f"  ! {destination.name}: {error}; retrying ({attempt}/{attempts})",
                    file=sys.stderr,
                    flush=True,
                )
                time.sleep(1)

    raise BuildError(f"download failed: {url}\n  {last_error}")


def fetch_geo() -> None:
    GEO_DIR.mkdir(parents=True, exist_ok=True)
    for remote, local, url in geo_plan():
        if remote == local:
            print(f"  ↓ {local}", flush=True)
        else:
            print(f"  ↓ {local} (from {remote})", flush=True)
        download(url, GEO_DIR / local)
    print(f"  ✓ geo databases → {GEO_DIR}", flush=True)


def _validate_tar_members(archive: tarfile.TarFile, destination: Path) -> None:
    root = destination.resolve()
    for member in archive.getmembers():
        if not (member.isfile() or member.isdir()):
            raise BuildError(
                f"unsupported archive entry (links/devices are rejected): {member.name}"
            )
        target = (root / member.name).resolve()
        if target != root and root not in target.parents:
            raise BuildError(f"unsafe archive path: {member.name}")


def _extract_tarball(archive: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    try:
        with tarfile.open(archive, "r:gz") as tar:
            _validate_tar_members(tar, destination)
            if sys.version_info >= (3, 12):
                tar.extractall(destination, filter="data")
            else:  # pragma: no cover - macOS ships a modern Python
                tar.extractall(destination)
    except (tarfile.TarError, OSError) as error:
        raise BuildError(f"could not extract {archive.name}: {error}") from error


def _clear_directory(destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    for child in destination.iterdir():
        if child.name == ".gitkeep":
            continue
        if child.is_dir() and not child.is_symlink():
            shutil.rmtree(child)
        else:
            child.unlink()


class _PanelEntry(HTMLParser):
    def __init__(self, root: Path) -> None:
        super().__init__()
        self.root = root.resolve()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attributes = dict(attrs)
        if tag == "script":
            ref = attributes.get("src")
        elif tag == "link" and attributes.get("rel") in ("stylesheet", "modulepreload"):
            ref = attributes.get("href")
        else:
            return
        if not ref:
            return
        parts = urlsplit(ref)
        if parts.scheme or parts.netloc:
            return
        asset = (self.root / unquote(parts.path).lstrip("/")).resolve()
        if self.root not in asset.parents or not asset.is_file() or not asset.stat().st_size:
            raise BuildError(f"external UI is missing a required asset: {ref}")


def _fingerprint_directory(directory: Path) -> bytes:
    """Compute the 32-byte manifest digest matching Swift's BundledAssets.fingerprint."""
    manifest = bytearray()
    for entry in sorted(directory.iterdir(), key=lambda child: child.name):
        name = entry.name
        if name in _FINGERPRINT_IGNORED:
            continue
        if entry.is_symlink():
            raise BuildError(f"unsupported symlink in external UI: {entry}")
        manifest.extend(hashlib.sha256(name.encode("utf-8")).digest())
        if entry.is_dir():
            manifest.append(1)
            manifest.extend(_fingerprint_directory(entry))
        elif entry.is_file():
            manifest.append(0)
            digest = hashlib.sha256()
            with entry.open("rb") as handle:
                while True:
                    chunk = handle.read(1024 * 1024)
                    if not chunk:
                        break
                    digest.update(chunk)
            manifest.extend(digest.digest())
        else:
            raise BuildError(f"unsupported file type in external UI: {entry}")
    return hashlib.sha256(manifest).digest()


def _sync_directory(destination: Path, source: Path) -> None:
    # Stage on the destination volume. Never clean the live UI before copying.
    try:
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".ui-") as tmp:
            staged = Path(tmp) / "staged"
            shutil.copytree(source, staged)
            index = staged / "index.html"
            if not index.is_file() or index.stat().st_size == 0:
                raise BuildError("external UI is missing a non-empty index.html")
            entry = _PanelEntry(staged)
            entry.feed(index.read_text(encoding="utf-8"))
            entry.close()
            if (destination / ".gitkeep").exists():
                (staged / ".gitkeep").touch()
            (staged / _BUNDLE_SHA256_MARKER).write_bytes(_fingerprint_directory(staged))
            previous = Path(tmp) / "previous"
            if destination.exists():
                destination.rename(previous)
            try:
                staged.rename(destination)
            except BaseException:
                if previous.exists():
                    previous.rename(destination)
                raise
    except (OSError, ValueError) as error:
        raise BuildError(f"could not install external UI: {error}") from error


def fetch_ui() -> None:
    UI_DIR.mkdir(parents=True, exist_ok=True)
    url = os.environ.get("UI_TARBALL") or DEFAULT_UI_TARBALL

    print("  ↓ metacubexd", flush=True)
    with tempfile.TemporaryDirectory(prefix="proxycat-ui-") as tmp:
        temp_root = Path(tmp)
        archive = temp_root / "ui.tgz"
        download(url, archive)
        extracted = temp_root / "extracted"
        _extract_tarball(archive, extracted)

        entries = list(extracted.iterdir())
        if len(entries) == 1 and entries[0].is_dir():
            source = entries[0]
        else:
            source = extracted
        _sync_directory(UI_DIR, source)
    print(f"  ✓ external UI → {UI_DIR}", flush=True)


KINDS = ("all", "geo", "ui")


def _selected(kind: str) -> tuple[str, ...]:
    if kind not in KINDS:
        raise BuildError(f"unknown asset kind: {kind!r}", exit_code=2)
    return ("geo", "ui") if kind == "all" else (kind,)


def fetch(kind: str = "all") -> None:
    downloads = {"geo": fetch_geo, "ui": fetch_ui}
    for name in _selected(kind):
        downloads[name]()


def clean(kind: str = "all") -> None:
    directories = {"geo": GEO_DIR, "ui": UI_DIR}
    for name in _selected(kind):
        directory = directories[name]
        _clear_directory(directory)
        print(f"✓ cleared {directory}", flush=True)
