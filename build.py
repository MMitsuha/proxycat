#!/usr/bin/env python3
"""ProxyCat build entry point.

Run ``./build.py --help`` for the command list. The implementation lives
in ``tools/proxycat_build`` so individual phases (meow-rs, xcodegen,
assets, xcodebuild) can be imported and tested independently.
"""

from __future__ import annotations

import sys

MINIMUM_PYTHON = (3, 10)


def main(argv: list[str] | None = None) -> int:
    # Check before importing modules that use Python 3.10 features.
    if sys.version_info < MINIMUM_PYTHON:
        print(
            "error: build.py requires Python 3.10 or newer "
            f"(running {sys.version.split()[0]} at {sys.executable})",
            file=sys.stderr,
        )
        return 2

    from tools.proxycat_build import cli

    return cli.main(argv)


if __name__ == "__main__":
    raise SystemExit(main())
