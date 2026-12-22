"""App Store Connect team-key authentication and JSON:API transport."""

from __future__ import annotations

import base64
import json
import os
import time
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

from .config import BuildError
from .process import run

_ORIGIN = "https://api.appstoreconnect.apple.com"
_ROOT = _ORIGIN + "/v1/"


def _encoded(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def team_token(now: int) -> str:
    key, issuer, filename = (
        os.environ.get(name, "").strip() for name in ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_PATH")
    )
    if not (key and issuer and filename):
        raise BuildError("set ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH for a team API key", exit_code=2)
    path = Path(filename).expanduser().absolute()
    if not path.is_file():
        raise BuildError("ASC_KEY_PATH must point to a readable .p8 file", exit_code=2)

    header = {"alg": "ES256", "kid": key, "typ": "JWT"}
    claims = {"iss": issuer, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}
    message = ".".join(_encoded(json.dumps(obj, separators=(",", ":")).encode())
                       for obj in (header, claims))
    signed = run(
        ["xcrun", "swift", Path(__file__).with_name("asc_sign.swift")],
        env={**os.environ, "ASC_KEY_PATH": str(path), "ASC_SIGNING_INPUT": message},
        check=False, capture=True, quiet=True,
    )
    if signed.returncode:
        raise BuildError("could not sign App Store Connect token; check Xcode and the team .p8 key")
    signature = base64.b64decode(signed.stdout.strip(), validate=True)
    if len(signature) != 64:
        raise BuildError("unexpected ES256 signature length")
    return f"{message}.{_encoded(signature)}"


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Client:
    """Sends credentials only to Apple's API. Never automatically retry a mutation."""

    def __init__(self):
        self.opener = build_opener(_NoRedirect)
        self._token = ""
        self._renew_at = 0

    def request(self, method: str, path: str, *, params: dict | None = None, data=None) -> dict:
        url = path if "://" in path else _ROOT + path
        if not url.startswith(_ROOT) or urlsplit(url).netloc != urlsplit(_ORIGIN).netloc:
            raise BuildError("unexpected App Store Connect URL")
        if params:
            url += "?" + urlencode(params)
        now = int(time.time())
        if now >= self._renew_at:
            self._token = team_token(now)
            self._renew_at = now + 540
        body = json.dumps({"data": data}).encode() if data is not None else None
        req = Request(url, data=body, method=method, headers={"Accept": "application/json"})
        req.add_unredirected_header("Authorization", "Bearer " + self._token)
        if body is not None:
            req.add_header("Content-Type", "application/json")
        endpoint = f"{method} {urlsplit(url).path}"
        try:
            with self.opener.open(req, timeout=60) as response:
                raw = response.read()
            result = json.loads(raw) if raw else {}
        except HTTPError as error:
            with error:
                try:
                    payload = json.loads(error.read(65536))
                    details = " / ".join(
                        f"{item.get('code', '')} {item.get('detail') or item.get('title', '')}".strip()
                        for item in payload["errors"]
                    )
                except (ValueError, KeyError, TypeError, AttributeError):
                    details = str(error.reason)
            details = details.replace(self._token, "<redacted>")
            raise BuildError(f"App Store Connect {endpoint} (HTTP {error.code}): {details[:1800]}") from error
        except (OSError, ValueError) as error:
            raise BuildError(f"App Store Connect {endpoint} failed: {error}") from error
        if not isinstance(result, dict):
            raise BuildError(f"invalid App Store Connect response for {endpoint}")
        return result

    def list(self, path: str, params: dict | None = None, *, limit: int | None = None) -> list[dict]:
        results = []
        visited = set()
        while path:
            if path in visited:
                raise BuildError("repeated App Store Connect pagination link")
            visited.add(path)
            page = self.request("GET", path, params=params)
            rows = page.get("data")
            if not isinstance(rows, list):
                raise BuildError("expected an App Store Connect collection")
            results.extend(rows)
            if limit is not None and len(results) >= limit:
                return results[:limit]
            path = (page.get("links") or {}).get("next")
            params = None
        return results
