#!/usr/bin/env bash
# Wrapper Termux: semua logika ada di quota-router.sh (auto-deteksi Termux).
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
exec bash "$DIR/quota-router.sh" "$@"
