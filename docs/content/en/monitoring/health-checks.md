---
title: Health Checks
summary: How Wokku checks that a new version answers before it takes traffic, and how to set a path or turn the check off.
last_updated: 2026-12-17
---

You'll learn how the health check keeps a broken deploy away from your visitors, and how to change it.

## What happens on every deploy

- **New before old.** Wokku starts the new version first. It takes traffic only once it passes the health check; then the old one stops.
- **A failing version rolls back.** If the new version never passes, the deploy fails and the old version keeps serving.
- **Automatic restarts.** If a running container stops answering its check, the platform restarts it. The crash shows up on the app as "stopped answering its health check" and can [notify you](/docs/monitoring/notifications) (`app_crashed`).

Make sure your app listens on `$PORT` and answers HTTP once it boots. It gets up to 5 minutes to start.

## The three settings

| Setting | What passes |
|---|---|
| **Automatic** (default) | Any HTTP answer on `/`, even a 404 or 500. Only "no answer" fails: connection refused, reset or timed out. |
| **Path**, e.g. `/up` | `GET /up` must answer 2xx or 3xx. Use this when your app has a health URL. |
| **Off** | No check. The new version takes traffic as soon as it starts. |

A path starts with `/`, has no spaces, and is at most 200 characters. A query string like `/up?full=1` is fine.

A change takes effect on the next deploy or restart.

:::tabs
::web-ui
Open your app → **Deploy** → **Health check**, pick a setting and save. Restart the app to apply it now.

::cli
```bash
wokku health:set my-app /up    # check a path
wokku health:set my-app auto   # back to automatic
wokku health:set my-app off    # no check
```

::api
```bash
curl -X PATCH https://wokku.cloud/api/v1/apps/my-app \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"health_check_path": "/up"}'
```
Send `{"health_check_mode": "auto"}` or `{"health_check_mode": "off"}` to switch back; both clear the path. A bad path returns 422 with the reason.

::mcp
Ask Claude: *"Set the health check for my-app to /up."*
:::

## Automatic fallback

Some apps never answer HTTP on their port, for example a bot or a worker on the `web` process. If such an app has never passed the automatic check, Wokku turns the check **off** for it once, deploys it as before, and emails the team admins the reason (for example `no answer on port 3000 (connection refused)`).

The **Health check** card then shows "Turned off automatically on *date*: *reason*". If your app does have a health URL, set it as the path to turn the check back on.

This happens only with the automatic setting. A path you set yourself is never turned off for you: a version that fails it rolls back.

## Sleeping apps

When a visitor wakes a [sleeping app](/docs/scaling/resources), Wokku waits for the health check to pass before sending traffic to it, so the first request doesn't hit an app that's still booting.

## Know when your app is down

Health checks keep a deploy safe. To be told when a running app stops answering, use [uptime checks](/docs/monitoring/uptime).
