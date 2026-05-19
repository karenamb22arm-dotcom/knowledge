#!/usr/bin/env bash
# Добавить нового клиента (без полной переустановки).
# Использование:  sudo ./add-client.sh phone
set -euo pipefail

WG_IF="wg0"
WG_DIR="/etc/wireguard"
CLIENT_DIR="${WG_DIR}/clients"
CONF="${WG_DIR}/${WG_IF}.conf"

if [[ $EUID -ne 0 ]]; then echo "Run as root." >&2; exit 1; fi
[[ $# -ge 1 ]] || { echo "Usage: $0 <client-name>"; exit 1; }

NAME="$1"
[[ "$NAME" =~ ^[a-zA-Z0-9_-]+$ ]] || { echo "Имя только из букв/цифр/_-"; exit 1; }

# свободный IP в 10.8.0.0/24
used="$(grep -E '^AllowedIPs = 10\.8\.0\.' "$CONF" | grep -oE '10\.8\.0\.[0-9]+' || true)"
next=2
while echo "$used" | grep -q "^10.8.0.${next}\$"; do next=$((next+1)); done
IP="10.8.0.${next}"

SERVER_PUB="$(cat ${WG_DIR}/server_public.key)"
ENDPOINT="$(grep -oE 'Endpoint: [^[:space:]]+' "$CONF" | head -1 | awk '{print $2}')"
if [[ -z "$ENDPOINT" ]]; then
  # fallback: вытащим из первого клиентского конфига
  ENDPOINT="$(grep -hE '^Endpoint' ${CLIENT_DIR}/*.conf 2>/dev/null | head -1 | awk '{print $3}')"
fi
PORT="$(grep -E '^ListenPort' "$CONF" | awk '{print $3}')"

umask 077
PRIV="$(wg genkey)"; PUB="$(echo "$PRIV" | wg pubkey)"; PSK="$(wg genpsk)"
echo "$PRIV" > "${CLIENT_DIR}/${NAME}_private.key"
echo "$PUB"  > "${CLIENT_DIR}/${NAME}_public.key"
echo "$PSK"  > "${CLIENT_DIR}/${NAME}_psk.key"

cat > "${CLIENT_DIR}/${NAME}.conf" <<EOF
[Interface]
PrivateKey = ${PRIV}
Address = ${IP}/32
DNS = 1.1.1.1, 8.8.8.8
MTU = 1380

[Peer]
PublicKey = ${SERVER_PUB}
PresharedKey = ${PSK}
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = ${ENDPOINT:-CHANGE_ME}:${PORT}
PersistentKeepalive = 25
EOF

cat >> "$CONF" <<EOF
[Peer]
# ${NAME}
PublicKey = ${PUB}
PresharedKey = ${PSK}
AllowedIPs = ${IP}/32

EOF

# применяем без перерыва туннеля
wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF")

command -v qrencode >/dev/null && qrencode -t ansiutf8 < "${CLIENT_DIR}/${NAME}.conf"
echo
echo "[+] Клиент ${NAME} создан: ${CLIENT_DIR}/${NAME}.conf  (IP ${IP})"
echo "    PNG QR:  ${CLIENT_DIR}/${NAME}.qr.png"
qrencode -o "${CLIENT_DIR}/${NAME}.qr.png" < "${CLIENT_DIR}/${NAME}.conf" 2>/dev/null || true
