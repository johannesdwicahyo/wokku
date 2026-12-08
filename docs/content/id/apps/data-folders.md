---
title: Data Folder
summary: Simpan file di disk yang tetap ada setelah deploy, restart, dan wake dengan data folder persisten.
last_updated: 2026-12-08
---

Data folder adalah folder di dalam container app Anda (misalnya `/app/uploads`) yang filenya tetap ada setelah redeploy, restart, dan wake. Folder ini adalah persistent volume yang hanya bisa di-mount oleh app Anda.

## Bagaimana folder muncul

**Otomatis.** Jika image Docker app Anda mendeklarasikan `VOLUME`, Wokku mendeteksinya pada deploy atau rollback berikutnya. Jika app sedang berjalan dan berisi data di path itu, Wokku menghentikannya sebentar, menyalin datanya ke folder baru, lalu menyalakannya lagi. Ini terjadi sekali per app.

**Manual.** Tambahkan path sendiri:

:::tabs
::web-ui
Buka app Anda → **Resources** → **Data folders**, isi path lalu tambahkan.

::cli
```bash
wokku storage my-app                    # daftar
wokku storage:add my-app /app/uploads
wokku storage:remove my-app /app/uploads
```
Butuh CLI 0.14.0 atau lebih baru. Setiap perintah mendukung `--json`.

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

Jika Anda menambahkan path yang sudah dipakai image Anda sebagai `VOLUME` dan app sedang berjalan, Wokku menyalin data yang ada terlebih dahulu lalu me-restart app. Jika app tidak berjalan, jalankan atau deploy dulu.

## Aturan path

- Absolut, maksimal 255 karakter, tanpa `..`.
- Bukan `/`, dan bukan di bawah `/proc`, `/sys`, `/dev`, `/etc`, atau `/run`.
- Maksimal 5 folder per app.
- Bukan folder kode app Anda (`/app`, `/usr/src/app`, `/var/www`, `/srv/app`, atau `WORKDIR` image). Volume di sana akan membekukan kode Anda pada deploy tersebut.

## Menghapus folder

Menghapus folder hanya melepasnya. Datanya tetap ada sampai app dihapus. Menambahkan path yang sama lagi akan memasangnya kembali.

## Disk dan harga

Slider **Volume disk** di halaman Resources (0–100 GB) menentukan disk berbayar Anda dengan harga Rp1.500 per GB per bulan. Folder baru mulai dari 0 GB berbayar. Lihat [Resource & Ukuran](/docs/scaling/resources) dan [Harga](/docs/billing/pricing).

## Backup

Di paket berbayar, setiap data folder di-backup setiap malam (terenkripsi) dan Wokku menyimpan backup selama 7 hari. Paket gratis tidak memiliki backup volume.

## Rename, clone, hapus

- **Rename:** app dihentikan sebentar dan folder-nya disalin ke nama baru.
- **Clone:** menyalin daftar folder, bukan datanya. Clone dimulai dengan folder kosong.
- **Hapus:** menghapus folder app, setelah backup terakhir di paket berbayar.

## Data folder atau object storage?

Gunakan [object storage](/docs/databases/object-storage) (S3, gratis 1 GB) untuk file yang disajikan ke pengguna atau dipakai bersama antar app. Gunakan data folder untuk file yang dibaca dan ditulis app di disk, seperti SQLite, upload, atau data Prometheus.
