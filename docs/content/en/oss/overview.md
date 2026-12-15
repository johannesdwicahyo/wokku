---
title: Self-Hosting
summary: Run the open-source Wokku engine on your own server with one install script.
last_updated: 2026-11-07
---

Install Wokku on your own Ubuntu or Debian server and get the same dashboard you use on Wokku Cloud.

:::callout note
The Wokku source repository isn't public yet. These steps work once you have a copy of it; this page will link the repository when it's published.
:::

## What you get

Self-hosted Wokku is the same engine that runs Wokku Cloud:

| Included | |
|---|---|
| Dashboard and REST API | ✓ |
| `git push` deploys (your Dockerfile, or Nixpacks auto-detect) | ✓ |
| Automatic HTTPS and custom domains (Caddy) | ✓ |
| One-click apps | ✓ |
| Databases — shared and dedicated | ✓ |
| Scheduled tasks, logs, metrics, rollbacks | ✓ |
| GitHub auto-deploy | ✓ |
| Workspaces, members and roles | ✓ |
| More servers in one dashboard | ✓ |

What's different from Wokku Cloud:

- **No billing.** There are no prices, plans or limits.
- **No automatic DNS.** You point your own domains.
- **The `wokku` CLI, the Claude Code plugin and the iOS & Mac apps only talk to wokku.cloud.** Use the dashboard or the REST API on your install.
- **Sign-up is closed by default.** You create the admin account on first visit; others can't register unless you allow it.

## Requirements

- A fresh **Ubuntu 22.04/24.04** or **Debian 11+** server, x86_64
- Ports **80** and **443** open
- `sudo` access

## Install

1. Put a copy of the Wokku repository at `/opt/wokku` on the server.
2. Run the installer:
   ```bash
   sudo bash /opt/wokku/install.sh
   ```
3. Open the URL it prints (`https://<your-ip>.sslip.io`) and create your admin account.

The installer sets up Docker, starts the control plane, and installs the app runtime (Docker Swarm, a local registry, Caddy, Nixpacks and the `wokkud` agent) on the same box. The server registers itself as your first server. `<ip>.sslip.io` gives you a working HTTPS address without any DNS setup.

The script is safe to re-run.

## Settings

Set these in `/opt/wokku/.env`, then run `docker compose up -d` in `/opt/wokku`:

| Variable | What it does |
|---|---|
| `WOKKU_CANONICAL_DOMAIN` | The domain apps live under (`<app>.<domain>`). Defaults to `<ip>.sslip.io`. Point a wildcard DNS record at the server before changing it. |
| `WOKKU_OPEN_REGISTRATION=1` | Let anyone sign up. Off by default. |
| `WOKKU_REQUIRE_ADMIN_2FA=1` | Force admins to set up 2FA. Off by default. |

## Update

Re-run the installer. It pulls the latest code and rebuilds:

```bash
sudo bash /opt/wokku/install.sh
```

## Upgrading to the storage volume

The `web` service now mounts a `storage` volume at `/rails/storage`, where the control plane keeps uploaded log blocks. After pulling a release that includes it, run `docker compose up -d` in `/opt/wokku` to recreate the container with the volume. Without it, logs stored there are lost whenever the container is recreated.

## Logs

- **On each host:** `wokkud` keeps app logs in `/var/lib/wokku/logs`. `WOKKUD_LOGS_CAP_BYTES` caps that folder (default 5 GiB, about 5368709120 bytes); the oldest data goes first. Set it in `/etc/wokkud/env` on each server, then run `systemctl restart wokkud-logs`. Re-running the server installer keeps it.
- **On the control plane:** uploaded log blocks live in `storage/logs` (`/rails/storage/logs` in the container, on the `storage` volume). `WOKKU_LOG_RETENTION_DAYS` sets how long they're kept (default 7). Set it in `/opt/wokku/.env`, then run `docker compose up -d`.
- **Drains:** send an app's logs to an external service over HTTPS or syslog+TLS. Drains are free for every app. Each app can have up to 3, and internal or private addresses are refused. Put a credential in the drain's token field, not in the URL.

## Error tracking

Error tracking is built in and needs no extra setup beyond DNS. The installer adds the `wokkud-errors` unit on each server.

- **DNS:** point the errors host at the server. The first server uses `errors.<WOKKU_CANONICAL_DOMAIN>`; for any other server, set its errors host by hand in the dashboard.
- **Caps:** `WOKKU_ERRORS_MONTHLY_EVENTS` (default 50000), `WOKKU_ERRORS_PER_SECOND` (10), `WOKKU_ERRORS_BURST` (50), `WOKKU_ERRORS_RETENTION_DAYS` (30) and `WOKKU_ERRORS_EMAILS_PER_DAY` (10). Set them in `/opt/wokku/.env`, then run `docker compose up -d`.

See [Error Tracking](/docs/errors).

## Per-team networks

**Per-team networks.** New installs isolate each team on its own network. To switch an upgraded install: run `docker compose exec web bin/rails wokku:networks:reconverge`, set `WOKKU_NETWORK_LEGACY_ATTACH=0` in `.env`, `docker compose up -d`, then run the reconverge again.

## Add more servers

See [Connect a Server](/docs/oss/connect-server).

## Reset the admin password

```bash
cd /opt/wokku
docker compose run web bin/rails runner \
  'User.find_by(role: :admin).update!(password: "new-strong-password")'
```

## License

AGPL-3.0-or-later. You can run it for yourself, your team or your company. If you offer a modified version as a hosted service, you must publish your changes. For other licensing, email [hello@wokku.cloud](mailto:hello@wokku.cloud).

Don't want to run servers? [Wokku Cloud](https://wokku.cloud) runs this engine for you.
