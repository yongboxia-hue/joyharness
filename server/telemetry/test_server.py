#!/usr/bin/env python3
"""Unit tests for the JoyHarness anonymous telemetry server."""

from __future__ import annotations

import json
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import server  # noqa: E402


class TelemetryServerTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.db_path = Path(self._tmp.name) / "telemetry.db"
        self.store = server.TelemetryStore(self.db_path)
        self.limiter = server.RateLimiter(salt=b"unit-test-salt", per_ip_limit=5, window_seconds=60)
        self.admin_token = "test-admin-secret-token"
        self.httpd = server.TelemetryHTTPServer(
            ("127.0.0.1", 0), self.store, self.limiter, self.admin_token
        )
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.store.close()
        self._tmp.cleanup()

    def _req(
        self,
        method: str,
        path: str,
        body: bytes | dict | None = None,
        headers: dict[str, str] | None = None,
    ) -> tuple[int, bytes]:
        hdrs = dict(headers or {})
        data = None
        if isinstance(body, dict):
            data = json.dumps(body).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
        elif isinstance(body, bytes):
            data = body
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}{path}",
            data=data,
            method=method,
            headers=hdrs,
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()

    def test_healthz(self) -> None:
        code, body = self._req("GET", "/healthz")
        self.assertEqual(code, 200)
        self.assertTrue(json.loads(body)["ok"])

    def test_admin_requires_auth(self) -> None:
        code, _ = self._req("GET", "/admin/stats")
        self.assertEqual(code, 401)
        code, _ = self._req("GET", "/admin/stats", headers={"Authorization": "Bearer wrong"})
        self.assertEqual(code, 401)
        code, _ = self._req("GET", "/admin/dashboard")
        self.assertEqual(code, 401)

    def test_heartbeat_dedup_and_stats(self) -> None:
        payload_a = {
            "install_id": "11111111-1111-4111-8111-111111111111",
            "app_version": "0.3.3",
            "os_version": "15.2.0",
            "arch": "arm64",
            "joycon_connected": False,
            "joycon_count": 0,
            "locale": "zh-Hans",
        }
        payload_a2 = dict(payload_a, joycon_connected=True, joycon_count=2)
        payload_b = {
            "install_id": "22222222-2222-4222-8222-222222222222",
            "app_version": "0.3.2",
            "os_version": "14.6",
            "arch": "x86_64",
            "joycon_connected": False,
            "joycon_count": 0,
            "locale": "en",
        }
        for p in (payload_a, payload_a2, payload_b):
            code, _ = self._req("POST", "/v1/heartbeat", p)
            self.assertEqual(code, 200)

        code, raw = self._req(
            "GET",
            "/admin/stats?days=7",
            headers={"Authorization": f"Bearer {self.admin_token}"},
        )
        self.assertEqual(code, 200)
        stats = json.loads(raw)
        s = stats["summary"]
        self.assertEqual(s["dau_today"], 2)
        self.assertEqual(s["total_installs"], 2)
        self.assertEqual(s["joycon_connected_30d"], 1)
        self.assertEqual(s["joycon_connected_rate_30d"], 0.5)
        self.assertEqual(stats["daily"][0]["pings"], 3)

        # Ensure dashboard renders cleanly
        code, html_bytes = self._req("GET", f"/admin/dashboard?token={self.admin_token}")
        self.assertEqual(code, 200)
        self.assertIn("JoyHarness 匿名心跳统计", html_bytes.decode("utf-8"))

    def test_rejects_extra_or_invalid_fields(self) -> None:
        bad_extra = {
            "install_id": "33333333-3333-4333-8333-333333333333",
            "app_version": "0.3.3",
            "os_version": "15.2",
            "arch": "arm64",
            "joycon_connected": False,
            "joycon_count": 0,
            "locale": "en",
            "username": "alice",
        }
        code, _ = self._req("POST", "/v1/heartbeat", bad_extra)
        self.assertEqual(code, 400)

        bad_uuid = dict(bad_extra)
        bad_uuid.pop("username")
        bad_uuid["install_id"] = "not-a-uuid"
        code, _ = self._req("POST", "/v1/heartbeat", bad_uuid)
        self.assertEqual(code, 400)

        code, _ = self._req("POST", "/v1/heartbeat", b"x" * 3000)
        self.assertEqual(code, 413)

    def test_rate_limit(self) -> None:
        payload = {
            "install_id": "44444444-4444-4444-8444-444444444444",
            "app_version": "0.3.3",
            "os_version": "15.2",
            "arch": "arm64",
            "joycon_connected": True,
            "joycon_count": 1,
            "locale": "zh-Hans",
        }
        codes = [self._req("POST", "/v1/heartbeat", payload)[0] for _ in range(6)]
        self.assertEqual(codes, [200, 200, 200, 200, 200, 429])

    def test_no_ip_column_in_db(self) -> None:
        for table in ("heartbeats_daily", "installs"):
            cols = [
                r["name"].lower()
                for r in self.store._conn.execute(f"PRAGMA table_info({table})").fetchall()
            ]
            self.assertFalse(any("ip" in c for c in cols), f"unexpected IP column in {table}: {cols}")


if __name__ == "__main__":
    unittest.main()
