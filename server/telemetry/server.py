#!/usr/bin/env python3
"""Minimal, privacy-first anonymous heartbeat collector for JoyHarness.

Design principles:
- Zero third-party dependencies (Python 3.12 stdlib only).
- Stores NO raw IP addresses, NO usernames, NO hardware serials, NO input content.
- Strictly validates an allow-listed 7-field JSON payload.
- Deduplicates daily active installs via PRIMARY KEY (day_utc, install_id).
- In-memory per-IP-HMAC sliding-window rate limiting + daily write cap.
- Admin stats/dashboard endpoints require a Bearer token (or ?token= for browser).
"""

from __future__ import annotations

import hmac
import hashlib
import html
import json
import os
import re
import signal
import sqlite3
import sys
import threading
import time
from collections import defaultdict, deque
from datetime import datetime, timedelta, timezone
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

MAX_BODY_BYTES = 2048
ALLOWED_KEYS = frozenset(
    {
        "install_id",
        "app_version",
        "os_version",
        "arch",
        "joycon_connected",
        "joycon_count",
        "locale",
    }
)
UUID_RE = re.compile(
    r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"
)
VERSION_RE = re.compile(r"^[0-9A-Za-z][0-9A-Za-z._-]{0,23}$")
LOCALE_RE = re.compile(r"^[A-Za-z]{2,3}(?:[-_][A-Za-z0-9]{2,8}){0,2}$")
ALLOWED_ARCH = frozenset({"arm64", "x86_64", "unknown"})


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def utc_day(dt: datetime | None = None) -> str:
    return (dt or utc_now()).strftime("%Y-%m-%d")


def validate_heartbeat(raw: Any) -> dict[str, Any]:
    if not isinstance(raw, dict):
        raise ValueError("payload must be a JSON object")
    extra = set(raw.keys()) - ALLOWED_KEYS
    if extra:
        raise ValueError(f"unexpected fields: {', '.join(sorted(extra))}")

    install_id = raw.get("install_id")
    if not isinstance(install_id, str) or not UUID_RE.match(install_id.lower()):
        raise ValueError("invalid install_id")
    install_id = install_id.lower()

    app_version = raw.get("app_version")
    if not isinstance(app_version, str) or not VERSION_RE.match(app_version):
        raise ValueError("invalid app_version")

    os_version = raw.get("os_version")
    if not isinstance(os_version, str) or not VERSION_RE.match(os_version):
        raise ValueError("invalid os_version")

    arch = raw.get("arch", "unknown")
    if not isinstance(arch, str) or arch not in ALLOWED_ARCH:
        raise ValueError("invalid arch")

    joycon_connected = raw.get("joycon_connected", False)
    if not isinstance(joycon_connected, bool):
        raise ValueError("invalid joycon_connected")

    joycon_count = raw.get("joycon_count", 1 if joycon_connected else 0)
    if isinstance(joycon_count, bool) or not isinstance(joycon_count, int):
        raise ValueError("invalid joycon_count")
    if not (0 <= joycon_count <= 4):
        raise ValueError("joycon_count out of range")
    if joycon_connected and joycon_count == 0:
        joycon_count = 1
    if not joycon_connected:
        joycon_count = 0

    locale = raw.get("locale", "unknown")
    if locale != "unknown" and (
        not isinstance(locale, str) or not LOCALE_RE.match(locale)
    ):
        raise ValueError("invalid locale")

    return {
        "install_id": install_id,
        "app_version": app_version,
        "os_version": os_version,
        "arch": arch,
        "joycon_connected": 1 if joycon_connected else 0,
        "joycon_count": joycon_count,
        "locale": locale,
    }


class RateLimiter:
    """In-memory sliding window limiter keyed by salted HMAC of client IP."""

    def __init__(
        self,
        salt: bytes,
        per_ip_limit: int = 20,
        window_seconds: int = 60,
        daily_global_limit: int = 100_000,
    ) -> None:
        self._salt = salt
        self._per_ip_limit = per_ip_limit
        self._window = window_seconds
        self._daily_global_limit = daily_global_limit
        self._lock = threading.Lock()
        self._hits: dict[str, deque[float]] = defaultdict(deque)
        self._day = utc_day()
        self._day_count = 0
        self._last_gc = time.monotonic()

    def _key(self, ip: str) -> str:
        return hmac.new(self._salt, ip.encode("utf-8"), hashlib.sha256).hexdigest()[:24]

    def allow(self, ip: str) -> bool:
        now = time.monotonic()
        today = utc_day()
        key = self._key(ip)
        with self._lock:
            if today != self._day:
                self._day = today
                self._day_count = 0
            if self._day_count >= self._daily_global_limit:
                return False

            if now - self._last_gc > 300:
                cutoff_gc = now - self._window
                stale = [k for k, q in self._hits.items() if not q or q[-1] < cutoff_gc]
                for k in stale:
                    del self._hits[k]
                self._last_gc = now

            q = self._hits[key]
            cutoff = now - self._window
            while q and q[0] < cutoff:
                q.popleft()
            if len(q) >= self._per_ip_limit:
                return False
            q.append(now)
            self._day_count += 1
            return True


class TelemetryStore:
    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        db_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(db_path.parent, 0o700)
        except OSError:
            pass
        self._lock = threading.Lock()
        self._conn = sqlite3.connect(str(db_path), check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._init_schema()
        try:
            os.chmod(db_path, 0o600)
        except OSError:
            pass

    def _init_schema(self) -> None:
        with self._lock, self._conn:
            self._conn.execute("PRAGMA journal_mode=WAL;")
            self._conn.execute("PRAGMA synchronous=NORMAL;")
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS heartbeats_daily (
                    day_utc TEXT NOT NULL,
                    install_id TEXT NOT NULL,
                    first_seen_utc TEXT NOT NULL,
                    last_seen_utc TEXT NOT NULL,
                    app_version TEXT NOT NULL,
                    os_version TEXT NOT NULL,
                    arch TEXT NOT NULL,
                    joycon_connected INTEGER NOT NULL,
                    joycon_count INTEGER NOT NULL,
                    locale TEXT NOT NULL,
                    ping_count INTEGER NOT NULL DEFAULT 1,
                    PRIMARY KEY (day_utc, install_id)
                )
                """
            )
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS installs (
                    install_id TEXT PRIMARY KEY,
                    first_day_utc TEXT NOT NULL,
                    last_day_utc TEXT NOT NULL,
                    last_seen_utc TEXT NOT NULL,
                    app_version TEXT NOT NULL,
                    os_version TEXT NOT NULL,
                    arch TEXT NOT NULL,
                    joycon_connected INTEGER NOT NULL,
                    joycon_count INTEGER NOT NULL,
                    locale TEXT NOT NULL,
                    total_days INTEGER NOT NULL DEFAULT 1
                )
                """
            )
            self._conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_hb_day ON heartbeats_daily(day_utc);"
            )
            self._conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_installs_last_day ON installs(last_day_utc);"
            )

    def record(self, item: dict[str, Any], now: datetime | None = None) -> None:
        ts_dt = now or utc_now()
        day = utc_day(ts_dt)
        ts = ts_dt.strftime("%Y-%m-%dT%H:%M:%SZ")
        with self._lock, self._conn:
            self._conn.execute(
                """
                INSERT INTO heartbeats_daily (
                    day_utc, install_id, first_seen_utc, last_seen_utc,
                    app_version, os_version, arch, joycon_connected, joycon_count,
                    locale, ping_count
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
                ON CONFLICT(day_utc, install_id) DO UPDATE SET
                    last_seen_utc = excluded.last_seen_utc,
                    app_version = excluded.app_version,
                    os_version = excluded.os_version,
                    arch = excluded.arch,
                    joycon_connected = MAX(heartbeats_daily.joycon_connected, excluded.joycon_connected),
                    joycon_count = MAX(heartbeats_daily.joycon_count, excluded.joycon_count),
                    locale = excluded.locale,
                    ping_count = heartbeats_daily.ping_count + 1
                """,
                (
                    day,
                    item["install_id"],
                    ts,
                    ts,
                    item["app_version"],
                    item["os_version"],
                    item["arch"],
                    item["joycon_connected"],
                    item["joycon_count"],
                    item["locale"],
                ),
            )
            cur = self._conn.execute(
                "SELECT last_day_utc, total_days FROM installs WHERE install_id = ?",
                (item["install_id"],),
            ).fetchone()
            if cur is None:
                self._conn.execute(
                    """
                    INSERT INTO installs (
                        install_id, first_day_utc, last_day_utc, last_seen_utc,
                        app_version, os_version, arch, joycon_connected, joycon_count,
                        locale, total_days
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
                    """,
                    (
                        item["install_id"],
                        day,
                        day,
                        ts,
                        item["app_version"],
                        item["os_version"],
                        item["arch"],
                        item["joycon_connected"],
                        item["joycon_count"],
                        item["locale"],
                    ),
                )
            else:
                total_days = cur["total_days"] + (1 if day != cur["last_day_utc"] else 0)
                last_day = max(day, cur["last_day_utc"])
                self._conn.execute(
                    """
                    UPDATE installs SET
                        last_day_utc = ?,
                        last_seen_utc = ?,
                        app_version = ?,
                        os_version = ?,
                        arch = ?,
                        joycon_connected = ?,
                        joycon_count = ?,
                        locale = ?,
                        total_days = ?
                    WHERE install_id = ?
                    """,
                    (
                        last_day,
                        ts,
                        item["app_version"],
                        item["os_version"],
                        item["arch"],
                        item["joycon_connected"],
                        item["joycon_count"],
                        item["locale"],
                        total_days,
                        item["install_id"],
                    ),
                )

    def stats(self, days: int = 30) -> dict[str, Any]:
        days = max(1, min(365, days))
        today = utc_now().date()
        since = (today - timedelta(days=days - 1)).isoformat()
        since_7 = (today - timedelta(days=6)).isoformat()
        since_30 = (today - timedelta(days=29)).isoformat()
        today_s = today.isoformat()

        with self._lock:
            total_installs = self._conn.execute(
                "SELECT COUNT(*) FROM installs"
            ).fetchone()[0]
            dau_today = self._conn.execute(
                "SELECT COUNT(*) FROM heartbeats_daily WHERE day_utc = ?",
                (today_s,),
            ).fetchone()[0]
            wau = self._conn.execute(
                "SELECT COUNT(DISTINCT install_id) FROM heartbeats_daily WHERE day_utc >= ?",
                (since_7,),
            ).fetchone()[0]
            mau = self._conn.execute(
                "SELECT COUNT(DISTINCT install_id) FROM heartbeats_daily WHERE day_utc >= ?",
                (since_30,),
            ).fetchone()[0]
            connected_30 = self._conn.execute(
                """
                SELECT COUNT(DISTINCT install_id) FROM heartbeats_daily
                WHERE day_utc >= ? AND joycon_connected = 1
                """,
                (since_30,),
            ).fetchone()[0]
            new_today = self._conn.execute(
                "SELECT COUNT(*) FROM installs WHERE first_day_utc = ?",
                (today_s,),
            ).fetchone()[0]

            daily_rows = self._conn.execute(
                """
                SELECT day_utc,
                       COUNT(*) AS dau,
                       SUM(joycon_connected) AS connected_devices,
                       SUM(ping_count) AS pings
                FROM heartbeats_daily
                WHERE day_utc >= ?
                GROUP BY day_utc
                ORDER BY day_utc DESC
                """,
                (since,),
            ).fetchall()

            versions = self._conn.execute(
                """
                SELECT app_version AS key, COUNT(*) AS count
                FROM installs
                WHERE last_day_utc >= ?
                GROUP BY app_version
                ORDER BY count DESC, key DESC
                """,
                (since_30,),
            ).fetchall()

            arches = self._conn.execute(
                """
                SELECT arch AS key, COUNT(*) AS count
                FROM installs
                WHERE last_day_utc >= ?
                GROUP BY arch
                ORDER BY count DESC
                """,
                (since_30,),
            ).fetchall()

            os_majors = self._conn.execute(
                """
                SELECT CASE
                    WHEN INSTR(os_version, '.') > 0 THEN SUBSTR(os_version, 1, INSTR(os_version, '.') - 1)
                    ELSE os_version
                END AS key, COUNT(*) AS count
                FROM installs
                WHERE last_day_utc >= ?
                GROUP BY key
                ORDER BY count DESC, key DESC
                """,
                (since_30,),
            ).fetchall()

            locales = self._conn.execute(
                """
                SELECT locale AS key, COUNT(*) AS count
                FROM installs
                WHERE last_day_utc >= ?
                GROUP BY locale
                ORDER BY count DESC
                LIMIT 15
                """,
                (since_30,),
            ).fetchall()

            returning_installs = self._conn.execute(
                "SELECT COUNT(*) FROM installs WHERE total_days >= 2"
            ).fetchone()[0]

        return {
            "generated_at_utc": utc_now().strftime("%Y-%m-%dT%H:%M:%SZ"),
            "window_days": days,
            "summary": {
                "total_installs": total_installs,
                "dau_today": dau_today,
                "new_today": new_today,
                "wau_7d": wau,
                "mau_30d": mau,
                "joycon_connected_30d": connected_30,
                "joycon_connected_rate_30d": round(connected_30 / mau, 4) if mau else 0.0,
                "returning_installs_ge_2d": returning_installs,
            },
            "daily": [dict(r) for r in daily_rows],
            "breakdowns_30d": {
                "app_version": [dict(r) for r in versions],
                "arch": [dict(r) for r in arches],
                "macos_major": [dict(r) for r in os_majors],
                "locale": [dict(r) for r in locales],
            },
        }

    def close(self) -> None:
        with self._lock:
            self._conn.close()


def render_dashboard(data: dict[str, Any]) -> bytes:
    s = data["summary"]
    rate_pct = f"{s['joycon_connected_rate_30d'] * 100:.1f}%"

    def breakdown_rows(items: list[dict[str, Any]]) -> str:
        if not items:
            return "<tr><td colspan='2' class='muted'>暂无数据</td></tr>"
        return "".join(
            f"<tr><td>{html.escape(str(it['key']))}</td><td class='num'>{int(it['count'])}</td></tr>"
            for it in items
        )

    daily_rows = "".join(
        f"<tr><td>{html.escape(r['day_utc'])}</td>"
        f"<td class='num'>{int(r['dau'])}</td>"
        f"<td class='num'>{int(r['connected_devices'])}</td>"
        f"<td class='num'>{int(r['pings'])}</td></tr>"
        for r in data["daily"]
    ) or "<tr><td colspan='4' class='muted'>暂无数据</td></tr>"

    b = data["breakdowns_30d"]
    doc = f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>JoyHarness 匿名心跳统计</title>
<style>
  body {{ font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; margin: 0; background: #f6f7f9; color: #1d1d1f; }}
  main {{ max-width: 960px; margin: 0 auto; padding: 28px 20px 48px; }}
  h1 {{ font-size: 22px; margin: 0 0 6px; }}
  .sub {{ color: #6e6e73; font-size: 13px; margin-bottom: 22px; }}
  .cards {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(140px, 1fr)); gap: 12px; margin-bottom: 24px; }}
  .card {{ background: #fff; border-radius: 12px; padding: 14px 16px; box-shadow: 0 1px 3px rgba(0,0,0,0.06); }}
  .label {{ font-size: 12px; color: #6e6e73; margin-bottom: 6px; }}
  .val {{ font-size: 26px; font-weight: 700; font-variant-numeric: tabular-nums; }}
  .grid {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 14px; margin-bottom: 20px; }}
  section {{ background: #fff; border-radius: 12px; padding: 16px; box-shadow: 0 1px 3px rgba(0,0,0,0.06); }}
  h2 {{ font-size: 14px; margin: 0 0 10px; }}
  table {{ width: 100%; border-collapse: collapse; font-size: 13px; }}
  th, td {{ padding: 6px 4px; border-bottom: 1px solid #ececef; text-align: left; }}
  th.num, td.num {{ text-align: right; font-variant-numeric: tabular-nums; }}
  .muted {{ color: #8e8e93; }}
</style>
</head>
<body>
<main>
  <h1>JoyHarness 匿名心跳统计</h1>
  <div class="sub">更新时间（UTC）：{html.escape(data['generated_at_utc'])} · 无 IP / 无个人信息 / 按自然日设备去重</div>
  <div class="cards">
    <div class="card"><div class="label">今日日活 (DAU)</div><div class="val">{s['dau_today']}</div></div>
    <div class="card"><div class="label">今日新增</div><div class="val">{s['new_today']}</div></div>
    <div class="card"><div class="label">近 7 天活跃 (WAU)</div><div class="val">{s['wau_7d']}</div></div>
    <div class="card"><div class="label">近 30 天活跃 (MAU)</div><div class="val">{s['mau_30d']}</div></div>
    <div class="card"><div class="label">累计独立设备</div><div class="val">{s['total_installs']}</div></div>
    <div class="card"><div class="label">30 天手柄连接率</div><div class="val">{rate_pct}</div></div>
    <div class="card"><div class="label">跨天留存 (≥2天)</div><div class="val">{s['returning_installs_ge_2d']}</div></div>
  </div>
  <div class="grid">
    <section><h2>版本分布（近 30 天）</h2><table><tbody>{breakdown_rows(b['app_version'])}</tbody></table></section>
    <section><h2>芯片架构（近 30 天）</h2><table><tbody>{breakdown_rows(b['arch'])}</tbody></table></section>
    <section><h2>macOS 主版本（近 30 天）</h2><table><tbody>{breakdown_rows(b['macos_major'])}</tbody></table></section>
    <section><h2>语言（近 30 天）</h2><table><tbody>{breakdown_rows(b['locale'])}</tbody></table></section>
  </div>
  <section>
    <h2>每日趋势（最近 {data['window_days']} 天）</h2>
    <table>
      <thead><tr><th>日期（UTC）</th><th class="num">活跃设备</th><th class="num">连接手柄设备</th><th class="num">总心跳次数</th></tr></thead>
      <tbody>{daily_rows}</tbody>
    </table>
  </section>
</main>
</body>
</html>"""
    return doc.encode("utf-8")


class TelemetryHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(
        self,
        server_address: tuple[str, int],
        store: TelemetryStore,
        limiter: RateLimiter,
        admin_token: str,
    ) -> None:
        self.store = store
        self.limiter = limiter
        self.admin_token = admin_token
        super().__init__(server_address, TelemetryHandler)


class TelemetryHandler(BaseHTTPRequestHandler):
    server: TelemetryHTTPServer  # type: ignore[assignment]

    def log_message(self, format: str, *args: Any) -> None:
        # Suppress access logs so client IP addresses never reach disk/journald.
        return

    def _send_json(self, status: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_html(self, status: int, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _client_ip(self) -> str:
        # Only used in memory for HMAC-based rate limiting; never stored.
        forwarded = self.headers.get("X-Forwarded-For", "")
        if forwarded:
            return forwarded.split(",")[0].strip()
        return self.client_address[0]

    def _is_authorized(self, query: dict[str, list[str]]) -> bool:
        expected = self.server.admin_token
        if not expected:
            return False
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            candidate = auth[7:].strip()
            if hmac.compare_digest(candidate, expected):
                return True
        tokens = query.get("token") or []
        if tokens and hmac.compare_digest(tokens[0], expected):
            return True
        return False

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)

        if parsed.path == "/healthz":
            self._send_json(HTTPStatus.OK, {"ok": True, "service": "joyharness-telemetry"})
            return

        if parsed.path in ("/admin/stats", "/admin/dashboard"):
            if not self._is_authorized(query):
                self._send_json(HTTPStatus.UNAUTHORIZED, {"ok": False, "error": "unauthorized"})
                return
            try:
                days = int((query.get("days") or ["30"])[0])
            except ValueError:
                days = 30
            data = self.server.store.stats(days=days)
            if parsed.path == "/admin/stats":
                self._send_json(HTTPStatus.OK, data)
            else:
                self._send_html(HTTPStatus.OK, render_dashboard(data))
            return

        self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "not_found"})

    def do_POST(self) -> None:
        parsed = urlparse(self.path)
        if parsed.path != "/v1/heartbeat":
            self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "not_found"})
            return

        if not self.server.limiter.allow(self._client_ip()):
            self._send_json(
                HTTPStatus.TOO_MANY_REQUESTS,
                {"ok": False, "error": "rate_limited"},
            )
            return

        try:
            content_length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send_json(
                HTTPStatus.BAD_REQUEST, {"ok": False, "error": "invalid_content_length"}
            )
            return

        if content_length <= 0:
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "empty_body"})
            return
        if content_length > MAX_BODY_BYTES:
            self._send_json(
                HTTPStatus.REQUEST_ENTITY_TOO_LARGE,
                {"ok": False, "error": "body_too_large"},
            )
            return

        raw_bytes = self.rfile.read(content_length)
        try:
            raw_json = json.loads(raw_bytes.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "invalid_json"})
            return

        try:
            record = validate_heartbeat(raw_json)
        except ValueError as exc:
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": str(exc)})
            return

        self.server.store.record(record)
        self._send_json(HTTPStatus.OK, {"ok": True, "recorded": True})


def main() -> int:
    host = os.environ.get("TELEMETRY_HOST", "127.0.0.1")
    port = int(os.environ.get("TELEMETRY_PORT", "8788"))
    db_path = Path(
        os.environ.get(
            "TELEMETRY_DB_PATH",
            "/home/ubuntu/.local/share/joyharness-telemetry/telemetry.db",
        )
    )
    admin_token = os.environ.get("TELEMETRY_ADMIN_TOKEN", "")
    salt_raw = os.environ.get("TELEMETRY_IP_SALT", "")
    salt = salt_raw.encode("utf-8") if salt_raw else os.urandom(32)
    per_ip_limit = int(os.environ.get("TELEMETRY_RATE_LIMIT_PER_MIN", "20"))

    if not admin_token:
        print(
            "WARNING: TELEMETRY_ADMIN_TOKEN is empty; /admin/* endpoints will reject all requests.",
            file=sys.stderr,
        )

    store = TelemetryStore(db_path)
    limiter = RateLimiter(salt=salt, per_ip_limit=per_ip_limit)
    httpd = TelemetryHTTPServer((host, port), store, limiter, admin_token)

    def _shutdown(signum: int, frame: Any) -> None:
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    print(f"joyharness-telemetry listening on http://{host}:{port}", flush=True)
    try:
        httpd.serve_forever()
    finally:
        store.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
