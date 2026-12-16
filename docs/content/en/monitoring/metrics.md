---
title: Metrics
summary: See your app's CPU and memory, HTTP traffic, real-user Web Vitals, and database health.
last_updated: 2026-12-16
---

You'll check how your app and databases are performing. All of it is built in — nothing to install, except one script tag for Web Vitals.

## What you can see

| View | Shows | Dashboard | CLI |
|---|---|---|---|
| **Metrics** | CPU % and memory per app, at 1-minute resolution | App → **Performance** → **Metrics** | `wokku metrics my-app` |
| **Requests** | Requests per minute, p50 / p95 latency, error rate, slowest URLs | App → **Performance** → **Requests** | `wokku monitor my-app` |
| **Vitals** | p75 of LCP, INP, CLS, FCP and TTFB from real visitors | App → **Performance** → **Vitals** | `wokku vitals my-app` |
| **Database monitor** | Connections, size or memory, cache hit ratio, slow queries (Postgres and Redis) | Database → **Monitor** | `wokku db:monitor my-db` |

Requests only count traffic that reaches your app through its Wokku domains (`my-app.wokku.app` or a [custom domain](/docs/domains-ssl/custom-domains)).

## Traffic charts and alerts

App → **Performance** → **Requests** draws three charts for the last **24h**, **7d** or **30d** (pick a tab): requests by status class (2xx, 3xx, 4xx, 5xx), the 5xx error rate, and p50 / p95 latency. 24h shows 5-minute points; 7d and 30d show hourly points. Each deploy is marked `vN` on the charts, open and past alert periods are shaded red, and times when the app was asleep, waking up or had a gap in data are shaded grey. History only goes back as far as Wokku keeps it.

**What is measured:** every HTTP request that reaches your app through the Wokku router (your Wokku domain or a custom domain): its status class and how long it took. Latency is measured at the router, in buckets from 5 ms to 10 s; anything slower shows as "> 10 s". Workers, cron jobs and scheduled tasks don't serve HTTP through the router, so they aren't covered.

Wokku checks every closed 5-minute bucket against fixed rules and tells your team admins (email plus your [notification channels](/docs/monitoring/notifications)) when one trips:

| Alert | Opens when | Closes when |
|---|---|---|
| **High 5xx error rate** | 2 buckets in a row each have at least 20 5xx responses **and** 5xx is at least 5% of requests | 2 buckets in a row don't meet that |
| **Slow responses** (only buckets with at least 50 requests) | 2 buckets in a row each have p95 at least 3× your app's normal p95 **and** at least 1000 ms | 2 buckets in a row have p95 under 2× normal |
| **Slow responses**, first 24 h of history (no normal yet) | 2 buckets in a row each have p95 at least 3000 ms | 2 buckets in a row have p95 under 2000 ms |

- "Normal p95" is your app's p95 over the previous 7 days (or whatever history exists), skipping quiet buckets (under 50 requests), asleep or waking time, gaps, and earlier alert periods.
- Buckets while the app is asleep or waking, with a data gap, or under the minimum don't count either way.
- **4xx responses never alert** — they're your visitors' mistakes, not your app's.
- You get a **recovered** message when an alert closes, and at most one opening alert per kind per app every 6 hours.

### Turn alerts off

On the **Requests** page, next to **Traffic alerts: on**, click **Turn off** (team members and admins). This only stops the messages; the charts and alert history keep working. Click **Turn on** to get them again.

**Self-hosting:** alerts are always evaluated, but sending is off per server until you turn it on. Until then the page shows **Traffic alerts: on (sending not enabled on this server yet)**. To enable it for a server:

```bash
cd /opt/wokku
docker compose run web bin/rails runner \
  'Server.find_by!(name: "my-server").update!(traffic_alerts_enabled: true)'
```

## Turn on Web Vitals

1. Open your app → **Performance** → **Vitals**.
2. Copy the **Install snippet** — one `<script defer …>` tag.
3. Paste it into your site's HTML `<head>` and deploy.

Data appears a few minutes after the next visit. If the snippet leaks or you want to revoke it, rotate the token — the old script tag stops working, so update your site with the new one:

:::tabs
::web-ui
**Performance** → **Vitals** → **Rotate token**.

::cli
```bash
wokku vitals:rotate-token my-app
```

::api
```bash
curl -X POST https://wokku.cloud/api/v1/apps/my-app/vitals/rotate_token \
  -H "Authorization: Bearer $TOKEN"
```

::mcp
Ask Claude: *"Rotate the vitals token for my-app."*
:::

## API and Claude

:::tabs
::api
```bash
curl https://wokku.cloud/api/v1/apps/my-app/metrics -H "Authorization: Bearer $TOKEN"   # CPU + memory
curl "https://wokku.cloud/api/v1/apps/my-app/monitor?range=7d" -H "Authorization: Bearer $TOKEN"   # requests
curl https://wokku.cloud/api/v1/apps/my-app/vitals  -H "Authorization: Bearer $TOKEN"   # Web Vitals
curl https://wokku.cloud/api/v1/databases/my-db/monitor -H "Authorization: Bearer $TOKEN"
```

::mcp
Ask Claude: *"How is my-app doing? Check CPU, memory and p95 latency."*
:::

Metrics are kept for a limited window.

## See also

- [Logs](/docs/monitoring/logs)
- [Uptime & incidents](/docs/monitoring/uptime) — get told when your app goes down
- [Resources](/docs/scaling/resources) — give your app more CPU or memory
