---
title: Health Check
summary: Cara Wokku memastikan versi baru menjawab sebelum menerima traffic, dan cara mengatur path atau mematikan check.
last_updated: 2026-12-17
---

Di sini kamu akan tahu bagaimana health check menjauhkan deploy yang rusak dari pengunjung, dan cara mengubahnya.

## Yang terjadi di setiap deploy

- **Yang baru dulu, baru yang lama.** Wokku menyalakan versi baru lebih dulu. Versi itu baru menerima traffic setelah lolos health check; lalu yang lama berhenti.
- **Versi yang gagal di-rollback.** Kalau versi baru tidak pernah lolos, deploy gagal dan versi lama tetap melayani.
- **Restart otomatis.** Kalau container yang jalan berhenti menjawab check-nya, platform me-restart-nya. Crash tampil di app sebagai "stopped answering its health check" dan bisa [mengirim notifikasi ke kamu](/docs/monitoring/notifications) (`app_crashed`).

Pastikan app kamu listen di `$PORT` dan menjawab HTTP setelah boot. App punya waktu sampai 5 menit untuk menyala.

## Tiga pengaturan

| Pengaturan | Yang lolos |
|---|---|
| **Otomatis** (default) | Jawaban HTTP apa pun di `/`, bahkan 404 atau 500. Hanya "tidak ada jawaban" yang gagal: koneksi ditolak, di-reset, atau timeout. |
| **Path**, mis. `/up` | `GET /up` harus menjawab 2xx atau 3xx. Pakai ini kalau app kamu punya URL health. |
| **Off** | Tanpa check. Versi baru langsung menerima traffic begitu menyala. |

Path diawali `/`, tanpa spasi, dan maksimal 200 karakter. Query string seperti `/up?full=1` boleh.

Perubahan berlaku di deploy atau restart berikutnya.

:::tabs
::web-ui
Buka app kamu → **Deploy** → **Health check**, pilih pengaturan lalu simpan. Restart app untuk langsung menerapkannya.

::cli
```bash
wokku health:set my-app /up    # cek sebuah path
wokku health:set my-app auto   # kembali ke otomatis
wokku health:set my-app off    # tanpa check
```

::api
```bash
curl -X PATCH https://wokku.cloud/api/v1/apps/my-app \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"health_check_path": "/up"}'
```
Kirim `{"health_check_mode": "auto"}` atau `{"health_check_mode": "off"}` untuk kembali; keduanya menghapus path. Path yang salah mengembalikan 422 beserta alasannya.

::mcp
Tanya Claude: *"Atur health check my-app ke /up."*
:::

## Fallback otomatis

Ada app yang tidak pernah menjawab HTTP di port-nya, misalnya bot atau worker di proses `web`. Kalau app seperti itu belum pernah lolos check otomatis, Wokku mematikan check-nya (**off**) satu kali, men-deploy seperti biasa, dan mengirim email alasannya ke admin tim (misalnya `no answer on port 3000 (connection refused)`).

Kartu **Health check** lalu menampilkan "Turned off automatically on *tanggal*: *alasan*". Kalau app kamu punya URL health, isi sebagai path untuk menyalakan check lagi.

Ini hanya terjadi dengan pengaturan otomatis. Path yang kamu atur sendiri tidak pernah dimatikan: versi yang gagal di-rollback.

## App yang tidur

Saat pengunjung membangunkan [app yang tidur](/docs/scaling/resources), Wokku menunggu health check lolos sebelum mengirim traffic, jadi request pertama tidak mengenai app yang masih boot.

## Tahu saat app kamu down

Health check menjaga deploy tetap aman. Supaya kamu diberi tahu saat app yang sedang jalan berhenti merespons, pakai [uptime check](/docs/monitoring/uptime).
