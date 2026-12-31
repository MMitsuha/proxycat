"""Shared fixtures for isolated build-command tests."""

import argparse
import plistlib

from tools.proxycat_build import cli
from tools.proxycat_build.config import BUNDLE_ID


def command_runner(register):
    """Parse a command group and invoke its handler without running the CLI output layer."""
    parser = argparse.ArgumentParser(prog="build.py")
    register(cli._commands(parser), cli._commands)

    def invoke(*args: str):
        values = vars(parser.parse_args(args))
        values.pop("command")
        return values.pop("handler")(**values)

    return invoke


def make_archive(path, platform="ios", *, version="1.2.3", build="42", bundle=BUNDLE_ID):
    app = path / "Products/Applications/ProxyCat.app"
    info = {"CFBundleIdentifier": bundle, "CFBundleShortVersionString": version,
            "CFBundleVersion": build}
    properties = dict(info, ApplicationPath="Applications/ProxyCat.app", Team="TEAM")
    base = app if platform == "ios" else app / "Contents"
    base.mkdir(parents=True)
    info["DTPlatformName"] = "iphoneos" if platform == "ios" else "macosx"
    (base / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    (path / "Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": properties}))
    return path
