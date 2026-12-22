<p align="center">
  <img src="https://i.pinimg.com/736x/c2/fc/d4/c2fcd440588c5963039bd2bcb1615dde.jpg" alt="quota-router" width="400">
</p>

# quota-router

Mencari koneksi Cloudflare WARP yang masih punya kuota gratis OpenCode, lalu menyimpan model yang berhasil.

Saat kuota habis (`FreeUsageLimitError`) atau region ditolak (`RegionError`), registrasi WARP dirotasi lalu model gratis dicek ulang. Model terakhir yang berhasil disimpan di `quota-router.json` dan dicoba lebih dulu pada run berikutnya.

## Pemakaian

Linux / Termux:

```bash
./quota-router.sh
./quota-router-termux.sh
```

Windows:

```powershell
.\quota-router.ps1
```

Tanpa argumen di terminal interaktif, TUI terbuka. Mode langsung:

```bash
./quota-router.sh --status-only          # status WARP & egress
./quota-router.sh --access-check-only    # verifikasi akses live
./quota-router.sh --no-tui --attempts 3  # rotasi maksimal 3 kali
```

```powershell
.\quota-router.ps1 -StatusOnly
.\quota-router.ps1 -AccessCheckOnly
.\quota-router.ps1 -NoTui -Attempts 3
```

## Opsi

| Bash | PowerShell | Fungsi |
| --- | --- | --- |
| `--attempts N` | `-Attempts N` | Batas rotasi (`0` = tanpa batas) |
| `--no-warp` | `-NoWarp` | Pakai koneksi saat ini tanpa connect/rotate |
| `--no-tui` | `-NoTui` | Tanpa TUI, langsung jalankan router |
| `--access-check-only` | `-AccessCheckOnly` | Cek akses saja |
| `--status-only` | `-StatusOnly` | Status WARP saja |
| `--proxy URL` | `-Proxy URL` | Proxy WARP (default `http://127.0.0.1:40000`) |
| `--probe-timeout SEC` | `-ProbeTimeoutSec SEC` | Timeout probe model (default `20`) |
| `--transient-retries N` | `-TransientRetries N` | Retry error non-kuota (default `2`) |
| `--state-dir DIR` | `-StateDir DIR` | Lokasi direktori state |

Opsi lengkap: `./quota-router.sh --help` atau `Get-Help .\quota-router.ps1`.

Termux memakai aplikasi 1.1.1.1 lewat VPN Android secara default. Paksa mode lain dengan `--warp-app` atau `--warp-cli`; atur batas tunggu dengan `--app-wait SEC` (default `60`).

## Hasil probe

- `ok` — kuota tersedia; router selesai.
- `exhausted` / `region` — registrasi WARP dirotasi.
- `unreachable` — koneksi gagal; retry tanpa menghapus registrasi.
- `offline` / `auth` / `other` — berhenti, rotasi tidak membantu.

## State

- Linux / Termux: `~/.local/state/opencode/quota-router/quota-router.json`
- Windows: `%LOCALAPPDATA%\OpenCode\quota-router\quota-router.json`

Exit code: `0` sukses/akses tersedia, `1` gagal, `2` argumen salah (Bash), `3` `warp-cli` tidak ditemukan.
