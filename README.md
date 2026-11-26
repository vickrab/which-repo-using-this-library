# GitLab Package Map

Skrip Bash untuk memetakan pemakaian paket NuGet `NISPAWSNETCORE` pada protected branch di GitLab Self-Managed. Hasilnya berupa CSV dengan satu baris per branch yang memiliki `packages.lock.json`.

## Menjalankan

Siapkan Bash, curl, jq, dan token GitLab dengan scope `read_api`. Akun pemilik token perlu memiliki akses baca ke repository yang ingin diperiksa.

```bash
export GITLAB_URL="https://gitlab.example.com"
FAIL_FAST=1 bash gitlab_package_map.sh > protected-lockfiles.csv
```

Masukkan token saat diminta. Untuk CI, simpan token di variabel rahasia `GITLAB_TOKEN`. Progres dan pesan error tampil di stderr. Untuk memantau baris CSV yang sudah selesai, jalankan di terminal kedua:

```bash
tail -f protected-lockfiles.csv
```

## Membaca hasil

Contoh dengan data fiktif:

```csv
repo_link,project_fullpath,branch,NISPAWSNETCORE (true/false),version (NISPAWSNETCORE)
"https://gitlab.example.com/tim/api","tim/api","main",true,"2.1.0|2.2.0"
"https://gitlab.example.com/tim/web","tim/web","release",false,""
```

- `true` berarti setidaknya satu lock file mencatat paket tersebut, baik sebagai dependensi langsung maupun transitif. Nama paket dicocokkan secara utuh tanpa membedakan huruf besar dan kecil. Versi yang dilaporkan berasal dari kolom NuGet `resolved`.
- `false` berarti lock file ditemukan dan berhasil diperiksa, tetapi paket tidak tercatat di dalamnya.
- Branch tanpa lock file, branch yang tidak diproteksi, serta branch yang gagal diperiksa dilewati. Periksa log dan status keluar untuk membedakan hasil lengkap dari hasil parsial.

## Cara kerja

Skrip menggunakan request HTTP GET ke API GitLab v4. Skrip mengambil daftar project yang dapat diakses token, memilih protected branch, lalu menelusuri nama file sampai ke subfolder. Hanya isi file bernama persis `packages.lock.json` yang diambil. Skrip tidak melakukan clone.

Di dalam satu project, branch yang menunjuk ke commit yang sama menggunakan hasil pemindaian yang sama. Lock file dengan isi identik juga cukup dibaca sekali. Data sementara dibersihkan saat proses selesai secara normal atau dihentikan dengan Ctrl+C. Baris CSV yang sudah ditulis tetap tersedia.

## Saat terjadi error

Dengan `FAIL_FAST=1`, proses berhenti ketika pemindaian project atau branch gagal. Nilai default `FAIL_FAST=0` melanjutkan ke item berikutnya dan tetap mengembalikan status keluar nonzero bila ada error. Kegagalan mengambil daftar project menghentikan proses di kedua mode. Menjalankan ulang perintah dengan `>` menimpa CSV tujuan dan memulai scan dari awal.
