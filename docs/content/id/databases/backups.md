---
shared_dbs: true
title: Backup & Restore
summary: Backup harian untuk database dedicated, backup on-demand, download, dan restore.
last_updated: 2026-11-07
---

Cek backup database kamu, buat backup sekarang, download, atau restore.

## Apa saja yang di-backup

| Database | Backup otomatis |
|---|---|
| Dedicated Postgres, MySQL, MariaDB, MongoDB, Redis | Setiap malam. Wokku menyimpan minimal 7 backup harian terakhir. |
| Shared Postgres, MariaDB | Tidak ada. Kamu bisa membuat backup sendiri sampai 2 kali sehari, dan Wokku menyimpan 2 yang terbaru. Snapshot terakhir dibuat saat kamu menghapus add-on. |
| Shared Redis, Memcached | Tidak pernah di-backup. |

Backup dienkripsi, dan Wokku yang mengatur lokasi penyimpanannya.

:::callout tip
Butuh backup harian untuk shared database? [Upgrade ke dedicated](/docs/databases/create-link#upgrade-to-dedicated). Data kamu ikut pindah.
:::

## Lihat daftar backup

:::tabs
::web-ui
Klik **Databases** di sidebar → database kamu → **Backups**.

::cli
```bash
wokku databases          # find the database name
wokku backups my-db
```

::api
```bash
curl https://wokku.cloud/api/v1/databases/my-db/backups \
  -H "Authorization: Bearer $TOKEN"
```

::mcp
Minta ke Claude: *"Tampilkan daftar backup untuk my-db"* (tool `wokku_list_backups`).
:::

## Backup sekarang

:::tabs
::web-ui
Di tab **Backups**, klik **Backup now**.

::cli
```bash
wokku backups:capture my-db
```

::api
```bash
curl -X POST https://wokku.cloud/api/v1/databases/my-db/backups \
  -H "Authorization: Bearer $TOKEN"
```

::mcp
Minta ke Claude: *"Backup my-db sekarang"* (tool `wokku_create_backup`).
:::

## Download backup

:::tabs
::web-ui
Di tab **Backups**, klik **Download** di samping backup yang sudah selesai.

::cli
```bash
wokku backups:download my-db BACKUP_ID my-db.dump
```

Kalau nama file tidak diisi, yang ditampilkan adalah URL download berumur pendek.

::api
```bash
curl https://wokku.cloud/api/v1/databases/my-db/backups/BACKUP_ID/download \
  -H "Authorization: Bearer $TOKEN"
```

Mengembalikan URL download yang kedaluwarsa setelah 5 menit.

::mcp
Minta ke Claude: *"Kasih link download untuk backup terbaru my-db"* (tool `wokku_get_backup_download_url`).
:::

:::callout note
Backup yang diunduh terenkripsi (file diawali `WKB1`, AES-256-GCM dengan kunci per-backup yang dipegang Wokku). Backup hanya bisa di-restore lewat Wokku (`wokku backups:restore`), bukan dengan `pg_restore` atau `psql`. Untuk salinan independen di luar platform, jalankan `pg_dump` lewat `wokku dev` (CLI 0.13.2+), yang menerowong `DATABASE_URL` secara read-only secara default:

```bash
wokku dev my-app -- sh -c 'pg_dump -Fc "$DATABASE_URL" > my-app.dump'
```

Gunakan versi `pg_dump` yang sama dengan versi mayor server atau lebih baru.
:::

## Restore backup

:::callout warning
Restore akan **menimpa** database. Semua data yang ditulis setelah backup itu akan hilang.
:::

:::tabs
::web-ui
Di tab **Backups**, klik **Restore** di samping backup, lalu **Yes, restore now**.

::cli
```bash
wokku backups:restore my-db BACKUP_ID
```

::api
```bash
curl -X POST https://wokku.cloud/api/v1/databases/my-db/backups/BACKUP_ID/restore \
  -H "Authorization: Bearer $TOKEN"
```

Restore berjalan di background.

::mcp
Minta ke Claude: *"Restore my-db dari backup BACKUP_ID"* (tool `wokku_restore_backup`).
:::

Backup Redis tidak bisa di-restore dari dashboard. Download backup-nya lalu hubungi support.

## Cek backup tanpa mengubah database kamu

**Pulihkan ke salinan** memuat backup ke database sementara yang terpisah, jadi kamu bisa melihat datanya tanpa menimpa database yang sedang berjalan. Gratis. Salinan dihapus setelah 24 jam.

```bash
wokku backups:restore my-db BACKUP_ID --to-copy
```

Beberapa menit kemudian salinan muncul sebagai `RESTORED_DATABASE_URL` di app tempat database terpasang. Lihat tabelnya (seluruh perintah dalam satu string berkutip, supaya shell lokal kamu tidak mengembangkan variabelnya). Image app kamu perlu punya klien `psql` untuk ini:

```bash
wokku run my-app -- 'psql "$RESTORED_DATABASE_URL" -c "\dt"'
```

Kamu juga bisa klik **Pulihkan ke salinan** di tab **Backups**, atau `POST /api/v1/databases/my-db/backups/BACKUP_ID/restore_copy`.

Batas: satu salinan per database dalam satu waktu, backup di atas 10 GB tidak bisa disalin, dan Redis tidak bisa disalin.

## Self-hosting

Menjalankan Wokku di server sendiri? Kamu yang menentukan tujuan backup (S3, R2, Backblaze B2, dan storage lain yang kompatibel dengan S3). Lihat [Self-hosting](/docs/oss/overview).
