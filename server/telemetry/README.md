# JoyHarness Anonymous Telemetry Server

Minimal, zero-dependency Python 3.12 + SQLite collector deployed on Tencent Lighthouse (`43.142.94.77`, bound to `127.0.0.1:8788`).

## Privacy guarantees

- Only accepts 7 allow-listed fields: `install_id` (random UUID), `app_version`, `os_version`, `arch`, `joycon_connected`, `joycon_count`, `locale`.
- Rejects any unexpected fields (`400`) and payloads over 2 KB (`413`).
- Stores **no** raw IP address, **no** username, **no** hardware serial, and **no** keystroke/voice content.
- Access logs are disabled in both Python and Caddy.
- Per-IP rate limiting runs purely in memory using a salted HMAC hash.

## Current deployment paths

- App: `/home/ubuntu/joyharness-telemetry/server.py`
- DB: `/home/ubuntu/.local/share/joyharness-telemetry/telemetry.db` (`0600`)
- Secrets: `/home/ubuntu/.config/joyharness-telemetry/admin.env` (`0600`)
- Systemd: `joyharness-telemetry.service`
- Caddy snippet: `/home/ubuntu/joyharness-telemetry/Caddyfile.snippet`

## Switching to public HTTPS (when ready to launch)

1. In Tencent Lighthouse console, allow inbound TCP `80` and `443` on instance `lhins-8pmf2xqe`.
2. In DNSPod (`anhelab.top`), add an `A` record: `joyharness-stats` → `43.142.94.77`.
3. Append `Caddyfile.snippet` to `/etc/caddy/Caddyfile` and run `sudo systemctl reload caddy`.
4. Verify: `curl -fsS https://joyharness-stats.anhelab.top/healthz`.

## Viewing stats locally (before public HTTPS)

```bash
ssh -i ~/.ssh/paperbox-relay-lhins-8pmf2xqe -L 18788:127.0.0.1:8788 -N ubuntu@43.142.94.77
# Then open http://127.0.0.1:18788/admin/dashboard?token=<ADMIN_TOKEN>
```

## Rollback / Uninstall

```bash
sudo systemctl disable --now joyharness-telemetry.service
sudo rm -f /etc/systemd/system/joyharness-telemetry.service
sudo systemctl daemon-reload
rm -rf /home/ubuntu/joyharness-telemetry
```
