"""Subprocess helpers shared by every build command."""

from __future__ import annotations

import os
import shlex
import shutil
import subprocess
import sys
from collections.abc import Mapping, Sequence
from pathlib import Path

from .config import TOOL_ENV, BuildError
from .output import display

Command = Sequence[str | os.PathLike[str]]


def resolve_tool(value: str, *, hint: str | None = None) -> str:
    """Resolve a command name or explicit path to an executable path."""
    found = shutil.which(value)
    if found:
        return os.path.abspath(found)

    candidate = Path(value).expanduser()
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return os.path.abspath(candidate)

    message = f"missing tool: {value}"
    if hint:
        message += f"\n  {hint}"
    raise BuildError(message, exit_code=127)


def require(tool: str, *, override: str | None = None, hint: str | None = None) -> str:
    """Prefer an explicit command-line path, then the configured tool, then PATH."""
    variable = TOOL_ENV.get(tool)
    configured = os.environ.get(variable, tool) if variable else tool
    return resolve_tool(override or configured, hint=hint)


def run(
    command: Command,
    *,
    cwd: str | os.PathLike[str] | None = None,
    env: Mapping[str, str] | None = None,
    check: bool = True,
    capture: bool = False,
    quiet: bool = False,
) -> subprocess.CompletedProcess[str]:
    argv = [str(part) for part in command]
    mode = display.get()
    if not quiet:
        if mode.verbose:
            print(f"    cwd = {cwd or os.getcwd()}", flush=True)
        print("+ " + shlex.join(argv), flush=True)
    buffered = not capture and (mode.json or mode.quiet)

    try:
        result = subprocess.run(
            argv,
            cwd=str(cwd) if cwd is not None else None,
            env=dict(env) if env is not None else None,
            text=True,
            capture_output=capture or buffered,
            check=False,
        )
    except OSError as error:
        raise BuildError(
            f"failed to execute {argv[0]}: {error}", exit_code=127
        ) from error

    if buffered and (mode.verbose or result.returncode):
        for output in (result.stdout, result.stderr):
            if output:
                print(output[-8000:], file=sys.stderr, end="" if output.endswith("\n") else "\n")
    if check and result.returncode != 0:
        if capture:
            for output in (result.stdout, result.stderr):
                if output:
                    print(output, file=sys.stderr, end="" if output.endswith("\n") else "\n")
        raise BuildError(
            f"command failed with exit code {result.returncode}: {shlex.join(argv)}"
        )

    return result


def capture(
    command: Command,
    *,
    cwd: str | os.PathLike[str] | None = None,
    env: Mapping[str, str] | None = None,
) -> str | None:
    """Run a probe command and return stripped stdout on success."""
    result = run(command, cwd=cwd, env=env, capture=True, check=False, quiet=True)
    if result.returncode != 0:
        return None
    output = result.stdout.strip()
    return output or None


def git_capture(directory: Path, *args: str) -> str | None:
    return capture(["git", "-C", str(directory), *args])


def git_succeeds(directory: Path, *args: str) -> bool:
    result = run(
        ["git", "-C", str(directory), *args],
        capture=True,
        check=False,
        quiet=True,
    )
    return result.returncode == 0
