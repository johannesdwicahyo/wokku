---
title: Pelacakan Error
summary: Lihat crash dan exception app kamu yang dikelompokkan jadi issue, lengkap dengan stack trace, rilis yang memunculkannya, dan email saat ada yang baru rusak.
last_updated: 2026-12-15
---

Di sini kamu akan melihat setiap exception yang dilempar app kamu, dikelompokkan jadi **issue** sehingga satu bug yang muncul seribu kali tetap satu baris. Setiap issue menampilkan stack trace, seberapa sering terjadi, dan rilis pertama kali issue itu muncul.

## Pengaturan

Tidak ada yang perlu diatur. Saat pelacakan error aktif di server app kamu, Wokku mengisi `SENTRY_DSN` untuk app kamu secara otomatis pada **deploy berikutnya**. Tambahkan SDK Sentry ke kode kamu dan laporan mulai masuk:

- **Ruby:** tambahkan gem `sentry-ruby` (dan `sentry-rails` untuk Rails).
- **Node:** tambahkan `@sentry/node`.

SDK apa pun yang kompatibel dengan Sentry bisa dipakai. Halaman **Errors** app menampilkan DSN kamu sampai issue pertama masuk.

## Membaca dan mengelola issue

:::tabs
::web-ui
Buka app kamu → **Errors**. Buka sebuah issue untuk melihat stack trace, breadcrumb, request, dan rilisnya. Tandai **Resolved** atau **Ignored**, atau buka kembali. Issue yang sudah resolved lalu terjadi lagi akan terbuka sendiri dan kamu dikirimi email.

::cli
```bash
wokku errors my-app               # open issues
wokku errors:show ISSUE_ID        # one issue with its latest event
wokku errors:resolve ISSUE_ID
wokku errors:ignore ISSUE_ID
```

Perintah CLI ini dirilis terpisah di versi CLI berikutnya. Perbarui CLI kalau perintahnya belum ada.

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

| Param | Arti |
|---|---|
| `status` | `open`, `resolved`, atau `ignored` (hanya untuk daftar) |
| `since_release` | Nomor versi rilis: hanya issue yang pertama muncul pada rilis itu atau sesudahnya |

`GET /api/v1/issues/:id` menambahkan `latest_event`, payload hasil decode dari event tersimpan yang terbaru.
:::

Anggota tim dan admin bisa me-resolve dan mengabaikan issue. Viewer hanya bisa membaca.

## Batas

Ini batas Wokku Cloud, per app:

| Batas | Nilai |
|---|---|
| Event per bulan | 50.000 |
| Laju | 10 per detik, lonjakan hingga 50 |
| Retensi | 30 hari |
| Email | 10 per hari |

Event di atas batas dibuang dan halaman Errors memberi tahu. Issue yang tidak punya event baru selama 30 hari dihapus.

## Privasi

- **Variabel lokal dibuang.** Wokku menghapus nilai variabel lokal dari stack frame sebelum menyimpan event.
- **Hanya tim kamu yang melihat laporan.** Payload error terlihat oleh tim kamu di dashboard, CLI, dan API. Tool staf Wokku tidak menampilkannya.
- Menghapus app juga menghapus issue-nya.

## Self-host

Install self-host mendapat fitur lengkap.

- Installer menambahkan unit `wokkud-errors` di setiap server.
- Arahkan DNS host errors ke server. Server pertama memakai `errors.<domain kanonik kamu>`; untuk server lain, isi host errors-nya secara manual.
- Batas bawaan sama dengan angka di atas. Ubah di `/opt/wokku/.env`: `WOKKU_ERRORS_MONTHLY_EVENTS`, `WOKKU_ERRORS_PER_SECOND`, `WOKKU_ERRORS_BURST`, `WOKKU_ERRORS_RETENTION_DAYS`, dan `WOKKU_ERRORS_EMAILS_PER_DAY`. Lalu jalankan `docker compose up -d`.

## Lihat juga

- [Log](/docs/monitoring/logs) — semua yang dicetak app kamu
- [Notifikasi](/docs/monitoring/notifications) — ke mana Wokku mengirim peringatan
