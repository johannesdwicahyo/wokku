---
title: Metrics
summary: Lihat CPU dan memory app kamu, traffic HTTP, Web Vitals dari pengguna nyata, dan kesehatan database.
last_updated: 2026-12-16
---

Di sini kamu akan mengecek performa app dan database kamu. Semuanya sudah built-in — tidak ada yang perlu di-install, kecuali satu script tag untuk Web Vitals.

## Yang bisa kamu lihat

| Tampilan | Menampilkan | Dashboard | CLI |
|---|---|---|---|
| **Metrics** | CPU % dan memory per app, resolusi 1 menit | App → **Performance** → **Metrics** | `wokku metrics my-app` |
| **Requests** | Request per menit, latency p50 / p95, error rate, URL paling lambat | App → **Performance** → **Requests** | `wokku monitor my-app` |
| **Vitals** | p75 dari LCP, INP, CLS, FCP, dan TTFB dari pengunjung nyata | App → **Performance** → **Vitals** | `wokku vitals my-app` |
| **Database monitor** | Koneksi, ukuran atau memory, cache hit ratio, slow query (Postgres dan Redis) | Database → **Monitor** | `wokku db:monitor my-db` |

Requests hanya menghitung traffic yang sampai ke app kamu lewat domain Wokku-nya (`my-app.wokku.app` atau [custom domain](/docs/domains-ssl/custom-domains)).

## Grafik traffic dan alert

App → **Performance** → **Requests** menampilkan tiga grafik untuk **24h**, **7d**, atau **30d** terakhir (pilih tab-nya): request per kelas status (2xx, 3xx, 4xx, 5xx), persentase error 5xx, dan latency p50 / p95. 24h memakai titik per 5 menit; 7d dan 30d memakai titik per jam. Setiap deploy ditandai `vN` di grafik, periode alert (yang masih terbuka maupun yang sudah lewat) diarsir merah, dan saat app tidur, sedang bangun, atau datanya bolong diarsir abu-abu. Riwayat hanya sejauh yang disimpan Wokku.

**Yang diukur:** setiap request HTTP yang sampai ke app kamu lewat router Wokku (domain Wokku atau custom domain): kelas status dan lamanya. Latency diukur di router, dalam bucket dari 5 ms sampai 10 s; yang lebih lambat tampil sebagai "> 10 s". Worker, cron job, dan scheduled task tidak melayani HTTP lewat router, jadi tidak tercakup.

Wokku mengecek setiap bucket 5 menit yang sudah selesai dengan aturan tetap, lalu memberi tahu admin tim kamu (email plus [channel notifikasi](/docs/monitoring/notifications)) saat ada yang terpicu:

| Alert | Terbuka saat | Tertutup saat |
|---|---|---|
| **Error 5xx tinggi** | 2 bucket berturut-turut masing-masing punya minimal 20 respons 5xx **dan** 5xx minimal 5% dari request | 2 bucket berturut-turut tidak memenuhi itu |
| **Respons lambat** (hanya bucket dengan minimal 50 request) | 2 bucket berturut-turut masing-masing punya p95 minimal 3× p95 normal app kamu **dan** minimal 1000 ms | 2 bucket berturut-turut punya p95 di bawah 2× normal |
| **Respons lambat**, 24 jam pertama riwayat (belum ada angka normal) | 2 bucket berturut-turut masing-masing punya p95 minimal 3000 ms | 2 bucket berturut-turut punya p95 di bawah 2000 ms |

- "p95 normal" adalah p95 app kamu selama 7 hari sebelumnya (atau sepanjang riwayat yang ada), tanpa bucket sepi (di bawah 50 request), saat tidur atau bangun, data bolong, dan periode alert sebelumnya.
- Bucket saat app tidur atau sedang bangun, data bolong, atau di bawah minimum tidak dihitung sama sekali.
- **Respons 4xx tidak pernah memicu alert** — itu kesalahan pengunjung, bukan app kamu.
- Kamu dapat pesan **pulih** saat alert tertutup, dan paling banyak satu alert pembuka per jenis per app setiap 6 jam.

### Mematikan alert

Di halaman **Requests**, di sebelah **Traffic alerts: on**, klik **Turn off** (anggota dan admin tim). Ini hanya menghentikan pesannya; grafik dan riwayat alert tetap jalan. Klik **Turn on** untuk menyalakannya lagi.

**Self-host:** alert selalu dievaluasi, tapi pengirimannya mati per server sampai kamu menyalakannya. Selama itu halaman menampilkan **Traffic alerts: on (sending not enabled on this server yet)**. Untuk menyalakannya di satu server:

```bash
cd /opt/wokku
docker compose run web bin/rails runner \
  'Server.find_by!(name: "my-server").update!(traffic_alerts_enabled: true)'
```

## Mengaktifkan Web Vitals

1. Buka app kamu → **Performance** → **Vitals**.
2. Salin **Install snippet** — satu tag `<script defer …>`.
3. Tempel di `<head>` HTML situs kamu, lalu deploy.

Data muncul beberapa menit setelah kunjungan berikutnya. Kalau snippet-nya bocor atau kamu ingin mencabutnya, rotate token-nya — script tag lama berhenti berfungsi, jadi update situs kamu dengan yang baru:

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
Tanya Claude: *"Rotate token vitals untuk my-app."*
:::

## API dan Claude

:::tabs
::api
```bash
curl https://wokku.cloud/api/v1/apps/my-app/metrics -H "Authorization: Bearer $TOKEN"   # CPU + memory
curl "https://wokku.cloud/api/v1/apps/my-app/monitor?range=7d" -H "Authorization: Bearer $TOKEN"   # requests
curl https://wokku.cloud/api/v1/apps/my-app/vitals  -H "Authorization: Bearer $TOKEN"   # Web Vitals
curl https://wokku.cloud/api/v1/databases/my-db/monitor -H "Authorization: Bearer $TOKEN"
```

::mcp
Tanya Claude: *"Bagaimana kondisi my-app? Cek CPU, memory, dan latency p95."*
:::

Metrics disimpan dalam jangka waktu terbatas.

## Lihat juga

- [Log](/docs/monitoring/logs)
- [Uptime & insiden](/docs/monitoring/uptime) — dapat kabar saat app kamu down
- [Resources](/docs/scaling/resources) — beri app kamu CPU atau memory lebih
