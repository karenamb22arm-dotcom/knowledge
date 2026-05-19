#!/usr/bin/env bash
# Безопасный перезапуск WireGuard: down → up + проверка handshake.
set -euo pipefail
WG_IF="${1:-wg0}"

if [[ $EUID -ne 0 ]]; then echo "Run as root." >&2; exit 1; fi

echo "[+] Останавливаю ${WG_IF}..."
systemctl stop "wg-quick@${WG_IF}" || true
sleep 1
echo "[+] Запускаю ${WG_IF}..."
systemctl start "wg-quick@${WG_IF}"
sleep 1
echo
wg show
echo
echo "Готово. journalctl -u wg-quick@${WG_IF} -n 20 — для логов."
