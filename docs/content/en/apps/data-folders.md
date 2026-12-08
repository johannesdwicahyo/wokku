---
title: Data Folders
summary: Keep files on disk across deploys, restarts and wakes with persistent data folders.
last_updated: 2026-12-08
---

A data folder is a folder inside your app's container (for example `/app/uploads`) whose files survive redeploys, restarts and wakes. It is a persistent volume that only your app can mount.

## How a folder appears

**Automatically.** If your app's Docker image declares a `VOLUME`, Wokku detects it on the next deploy or rollback. If the app was running with data in that path, Wokku briefly stops it, copies the data into the new folder, then starts it again. This happens once per app.

**By hand.** Add a path yourself:

:::tabs
::web-ui
Open your app → **Resources** → **Data folders**, enter a path and add it.

::cli
```bash
wokku storage my-app                    # list
wokku storage:add my-app /app/uploads
wokku storage:remove my-app /app/uploads
```
Needs CLI 0.14.0 or newer. Each command accepts `--json`.

::api
```bash
curl https://wokku.cloud/api/v1/apps/my-app/storage \
  -H "Authorization: Bearer $TOKEN"

curl -X POST https://wokku.cloud/api/v1/apps/my-app/storage \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"path": "/app/uploads"}'

curl -X DELETE "https://wokku.cloud/api/v1/apps/my-app/storage?path=/app/uploads" \
  -H "Authorization: Bearer $TOKEN"
```
:::

If you add a path your image already uses as a `VOLUME` and the app is running, Wokku copies the existing data first and restarts the app. If the app isn't running, start or deploy it first.

## Path rules

- Absolute, at most 255 characters, no `..`.
- Not `/`, and not under `/proc`, `/sys`, `/dev`, `/etc` or `/run`.
- At most 5 folders per app.
- Not your app's code folder (`/app`, `/usr/src/app`, `/var/www`, `/srv/app`, or the image's `WORKDIR`). A volume there would freeze your code at that deploy.

## Removing a folder

Removing a folder only detaches it. The data stays until the app is deleted. Adding the same path again re-attaches it.

## Disk and price

The **Volume disk** slider on the Resources page (0–100 GB) sets your paid disk at Rp1.500 per GB per month. A new folder starts at 0 GB paid. See [Resources & Sizing](/docs/scaling/resources) and [Pricing](/docs/billing/pricing).

## Backups

On paid plans, each data folder is backed up nightly (encrypted) and Wokku keeps 7 days of backups. Free plans have no volume backups.

## Rename, clone, delete

- **Rename:** the app is briefly stopped and its folders are copied to the new name.
- **Clone:** copies the folder list, not the data. The clone starts with empty folders.
- **Delete:** removes the app's folders, after a final backup on paid plans.

## Data folders or object storage?

Use [object storage](/docs/databases/object-storage) (S3, 1 GB free) for files that are served to users or shared across apps. Use data folders for files your app reads and writes on disk, such as SQLite, uploads or Prometheus data.
