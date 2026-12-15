---
title: Error Tracking
summary: See your app's crashes and exceptions grouped into issues, with stack traces, the release that introduced them and an email when something new breaks.
last_updated: 2026-12-15
---

You'll see every exception your app raises, grouped into **issues** so one bug that fires a thousand times is one row. Each issue shows the stack trace, how often it happens, and the release it first appeared in.

## Set it up

There is nothing to configure. When error tracking is on for your app's server, Wokku sets `SENTRY_DSN` for your app automatically on its **next deploy**. Add a Sentry SDK to your code and it starts reporting:

- **Ruby:** add the `sentry-ruby` gem (and `sentry-rails` for Rails).
- **Node:** add `@sentry/node`.

Any Sentry-compatible SDK works. The app's **Errors** page shows your DSN until the first issue arrives.

## Read and manage issues

:::tabs
::web-ui
Open your app → **Errors**. Open an issue to see the stack trace, the breadcrumbs, the request and the release. Mark it **Resolved** or **Ignored**, or reopen it. A resolved issue that happens again reopens by itself and you're emailed.

::cli
```bash
wokku errors my-app               # open issues
wokku errors:show ISSUE_ID        # one issue with its latest event
wokku errors:resolve ISSUE_ID
wokku errors:ignore ISSUE_ID
```

The CLI commands ship in a separate CLI release. Update the CLI if they're missing.

::api
```bash
curl -G https://wokku.cloud/api/v1/apps/my-app/issues \
  -H "Authorization: Bearer $TOKEN" \
  --data-urlencode "status=open"

curl https://wokku.cloud/api/v1/issues/ISSUE_ID \
  -H "Authorization: Bearer $TOKEN"

curl -X PATCH https://wokku.cloud/api/v1/issues/ISSUE_ID \
  -H "Authorization: Bearer $TOKEN" \
  -d status=resolved
```

| Param | Meaning |
|---|---|
| `status` | `open`, `resolved` or `ignored` (list only) |
| `since_release` | A release version number: only issues first seen then or later |

`GET /api/v1/issues/:id` adds `latest_event`, the decoded payload of the newest stored event.
:::

Team members and admins can resolve and ignore issues. Viewers can read them.

## Limits

These are Wokku Cloud's limits, per app:

| Limit | Value |
|---|---|
| Events per month | 50,000 |
| Rate | 10 per second, bursts up to 50 |
| Retention | 30 days |
| Emails | 10 per day |

Events over the cap are dropped and the Errors page says so. Issues with no new events for 30 days are deleted.

## Privacy

- **Local variables are dropped.** Wokku removes local variable values from stack frames before storing an event.
- **Only your team sees reports.** Error payloads are visible to your team in the dashboard, CLI and API. Wokku staff tools don't show them.
- Deleting an app deletes its issues.

## Self-hosting

Self-hosted installs get the whole feature.

- The installer adds the `wokkud-errors` unit on each server.
- Point DNS for the errors host at the server. The first server uses `errors.<your canonical domain>`; for any other server, set its errors host by hand.
- The caps default to the numbers above. Override them in `/opt/wokku/.env`: `WOKKU_ERRORS_MONTHLY_EVENTS`, `WOKKU_ERRORS_PER_SECOND`, `WOKKU_ERRORS_BURST`, `WOKKU_ERRORS_RETENTION_DAYS` and `WOKKU_ERRORS_EMAILS_PER_DAY`. Then run `docker compose up -d`.

## See also

- [Logs](/docs/monitoring/logs) — everything your app prints
- [Notifications](/docs/monitoring/notifications) — where Wokku sends alerts
