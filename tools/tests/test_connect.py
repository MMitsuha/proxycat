"""The ASC transport is tested without a network connection or account."""

from __future__ import annotations

import base64
import http.client
import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.error import HTTPError

from tools.proxycat_build.config import BuildError


class ConnectTests(unittest.TestCase):
    def test_team_jwt_uses_short_lifetime_and_does_not_log_key(self):
        from tools.proxycat_build import connect
        with tempfile.TemporaryDirectory() as tmp:
            key = Path(tmp) / "key.p8"
            key.touch()
            env = {"ASC_KEY_ID": "EXAMPLE", "ASC_ISSUER_ID": "team", "ASC_KEY_PATH": str(key)}
            signature = base64.b64encode(bytes(range(64))).decode()
            signed = subprocess.CompletedProcess([], 0, signature, "")
            with patch.dict(os.environ, env), patch.object(connect, "run", return_value=signed) as signer:
                jwt = connect.team_token(123456)
        header, claims, raw = jwt.split(".")
        self.assertEqual(json.loads(base64.urlsafe_b64decode(header + "=="))["alg"], "ES256")
        self.assertEqual(json.loads(base64.urlsafe_b64decode(claims + "==")),
                         {"iss": "team", "iat": 123456, "exp": 124056, "aud": "appstoreconnect-v1"})
        self.assertNotIn(str(key), str(signer.call_args.args))
        self.assertTrue(signer.call_args.kwargs["quiet"])
        self.assertEqual(len(base64.urlsafe_b64decode(raw + "==")), 64)

    def test_missing_credentials_fail_locally(self):
        from tools.proxycat_build import connect
        with patch.dict(os.environ, {}, clear=True), patch.object(connect, "run") as signer:
            with self.assertRaisesRegex(BuildError, "ASC_KEY_ID"):
                connect.team_token(100)
            signer.assert_not_called()

    def test_next_links_must_stay_on_apple_and_requests_are_authenticated(self):
        from tools.proxycat_build import connect
        client = connect.Client()
        opener = Mock()
        opener.open.return_value = io.BytesIO(json.dumps({
            "data": [{"id": "a"}], "links": {"next": "https://example.org/v1/apps"}
        }).encode())
        with (
            patch.object(client, "opener", opener),
            patch.object(connect, "team_token", return_value="example"),
            self.assertRaises(BuildError),
        ):
            client.list("apps")
        self.assertEqual(opener.open.call_count, 1)
        request = opener.open.call_args.args[0]
        self.assertEqual(request.get_header("Authorization"), "Bearer example")
        self.assertTrue(request.full_url.startswith("https://api.appstoreconnect.apple.com/v1/apps"))

    def test_api_error_is_actionable_without_leaking_the_token(self):
        from tools.proxycat_build import connect
        client = connect.Client()
        error = HTTPError("https://api.appstoreconnect.apple.com/v1/apps", 403, "Forbidden", {},
                          io.BytesIO(b'{"errors":[{"code":"FORBIDDEN","detail":"no access"}]}'))
        with patch.object(client.opener, "open", side_effect=error), patch.object(
            connect, "team_token", return_value="private-token"
        ), self.assertRaises(BuildError) as raised:
            client.request("GET", "apps")
        self.assertIn("403", str(raised.exception))
        self.assertIn("FORBIDDEN", str(raised.exception))
        self.assertNotIn("private-token", str(raised.exception))

    def test_collection_uses_pagination_and_honors_limit(self):
        from tools.proxycat_build import connect
        client = connect.Client()
        pages = [{"data": [{"id": "1"}], "links": {"next": "https://api.appstoreconnect.apple.com/v1/apps?cursor=a"}},
                 {"data": [{"id": "2"}, {"id": "3"}]}]
        with patch.object(client, "request", side_effect=pages):
            self.assertEqual(client.list("apps", limit=2), [{"id": "1"}, {"id": "2"}])

    def test_http_exception_and_incomplete_read_raise_build_error(self):
        from tools.proxycat_build import connect
        client = connect.Client()

        class _TruncatedResponse:
            closed = False

            def __enter__(self):
                return self

            def __exit__(self, *args):
                self.close()
                return False

            def close(self) -> None:
                self.closed = True

            def read(self, _size: int = -1) -> bytes:
                raise http.client.IncompleteRead(b'{"data":', 42)

        with patch.object(connect, "team_token", return_value="private-token"):
            with (
                patch.object(client.opener, "open", return_value=_TruncatedResponse()),
                self.assertRaisesRegex(BuildError, "GET /v1/apps failed: IncompleteRead"),
            ):
                client.request("GET", "apps")

            with (
                patch.object(client.opener, "open", side_effect=http.client.BadStatusLine("bad")),
                self.assertRaisesRegex(BuildError, "GET /v1/apps failed"),
            ):
                client.request("GET", "apps")

            broken_body = _TruncatedResponse()
            error = HTTPError(
                "https://api.appstoreconnect.apple.com/v1/apps", 502, "Bad Gateway", {}, broken_body
            )
            with (
                patch.object(client.opener, "open", side_effect=error),
                self.assertRaises(BuildError) as raised,
            ):
                client.request("GET", "apps")
            self.assertIn("HTTP 502", str(raised.exception))
            self.assertIn("Bad Gateway", str(raised.exception))
            self.assertNotIn("private-token", str(raised.exception))
