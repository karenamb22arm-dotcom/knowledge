#!/usr/bin/env bash
# WireGuard VPS setup — full-tunnel, NAT, IP-forwarding, безопасен с Docker/Caddy/n8n.
# Запускать на сервере под root.
#
# Использование:
#   sudo ./setup-wireguard.sh                   # порт 443 по умолчанию, 1 клиент
#   sudo ./setup-wireguard.sh --port 51820      # другой порт
#   sudo ./setup-wireguard.sh --clients 3       # сразу 3 клиентских конфига
#   sudo ./setup-wireguard.sh --endpoint 1.2.3.4 --port 443 --clients 2
#
# Скрипт идемпотентен: можно перезапускать, он не сломает существующие сервисы.

set -euo pipefail

# ---------------------------- параметры ----------------------------
WG_IF="wg0"
WG_NET="10.8.0.0/24"
WG_SERVER_IP="10.8.0.1"
WG_PORT="443"
WG_DNS="1.1.1.1, 8.8.8.8"
CLIENTS=1
ENDPOINT=""
WG_DIR="/etc/wireguard"
CLIENT_DIR="${WG_DIR}/clients"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port)     WG_PORT="$2"; shift 2 ;;
    --clients)  CLIENTS="$2"; shift 2 ;;
    --endpoint) ENDPOINT="$2"; shift 2 ;;
    --dns)      WG_DNS="$2"; shift 2 ;;
    -h|--help)
      sed -n '1,20p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo)." >&2
  exit 1
fi

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }

# ---------------------------- 1. зависимости ----------------------------
log "Устанавливаю пакеты (wireguard, iptables, qrencode)..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq wireguard wireguard-tools iptables qrencode iproute2 curl >/dev/null

# ---------------------------- 2. WAN интерфейс ----------------------------
WAN_IF="$(ip -4 route show default | awk '/default/ {print $5; exit}')"
if [[ -z "$WAN_IF" ]]; then
  err "Не удалось определить внешний интерфейс (default route не найден)."
  exit 1
fi
log "Внешний интерфейс: ${WAN_IF}"

# ---------------------------- 3. публичный IP ----------------------------
if [[ -z "$ENDPOINT" ]]; then
  ENDPOINT="$(curl -fsS --max-time 5 https://api.ipify.org || curl -fsS --max-time 5 https://ifconfig.me || true)"
  if [[ -z "$ENDPOINT" ]]; then
    err "Не удалось определить публичный IP. Передайте через --endpoint X.X.X.X"
    exit 1
  fi
fi
log "Endpoint: ${ENDPOINT}:${WG_PORT}"

# ---------------------------- 4. проверка конфликтов по порту ----------------------------
if ss -ulnp 2>/dev/null | awk '{print $5}' | grep -qE "(^|:)${WG_PORT}\$"; then
  warn "UDP-порт ${WG_PORT} уже занят:"
  ss -ulnp 2>/dev/null | awk -v p=":${WG_PORT}\$" '$5 ~ p {print "    " $0}'
  warn "Возможно, это Caddy HTTP/3 или другой сервис."
  warn "Рекомендую запустить с другим портом: --port 51820 (или 53/123)."
  warn "Продолжаю — если это другой WireGuard-инстанс, он будет перезапущен."
fi

# ---------------------------- 5. IP forwarding (persistent) ----------------------------
log "Включаю IP forwarding..."
cat >/etc/sysctl.d/99-wireguard.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv4.conf.all.src_valid_mark = 1
EOF
sysctl -p /etc/sysctl.d/99-wireguard.conf >/dev/null

# ---------------------------- 6. ключи сервера ----------------------------
mkdir -p "${WG_DIR}" "${CLIENT_DIR}"
chmod 700 "${WG_DIR}" "${CLIENT_DIR}"
umask 077

if [[ ! -f "${WG_DIR}/server_private.key" ]]; then
  log "Генерирую серверные ключи..."
  wg genkey | tee "${WG_DIR}/server_private.key" | wg pubkey > "${WG_DIR}/server_public.key"
else
  log "Серверные ключи уже существуют — использую их."
fi
SERVER_PRIV="$(cat ${WG_DIR}/server_private.key)"
SERVER_PUB="$(cat ${WG_DIR}/server_public.key)"

# ---------------------------- 7. серверный конфиг ----------------------------
# PostUp/PostDown с iptables -I (insert в начало цепочки) — обходит DROP-политику Docker.
# Правила существуют только пока WG запущен; никакие пермаментные правила не пишутся.
log "Создаю ${WG_DIR}/${WG_IF}.conf..."

CONF="${WG_DIR}/${WG_IF}.conf"
cat > "${CONF}" <<EOF
# WireGuard server config — сгенерировано $(date -Iseconds)
# Endpoint: ${ENDPOINT}:${WG_PORT}
[Interface]
Address = ${WG_SERVER_IP}/24
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV}
SaveConfig = false

# Поднятие: NAT + FORWARD-правила (insert в начало, чтобы Docker DROP не мешал)
PostUp = sysctl -w net.ipv4.ip_forward=1
PostUp = iptables -I FORWARD 1 -i %i -j ACCEPT
PostUp = iptables -I FORWARD 1 -o %i -j ACCEPT
PostUp = iptables -t nat -I POSTROUTING 1 -s ${WG_NET} -o ${WAN_IF} -j MASQUERADE

# Снятие: удаляем ровно те же правила
PostDown = iptables -D FORWARD -i %i -j ACCEPT
PostDown = iptables -D FORWARD -o %i -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s ${WG_NET} -o ${WAN_IF} -j MASQUERADE

EOF
chmod 600 "${CONF}"

# ---------------------------- 8. клиенты ----------------------------
mkdir -p "${CLIENT_DIR}"
chmod 700 "${CLIENT_DIR}"

generate_client() {
  local n="$1"
  local ip="10.8.0.$((n+1))"
  local name="client${n}"
  local priv pub psk

  if [[ -f "${CLIENT_DIR}/${name}_private.key" ]]; then
    priv="$(cat ${CLIENT_DIR}/${name}_private.key)"
    pub="$(cat ${CLIENT_DIR}/${name}_public.key)"
    psk="$(cat ${CLIENT_DIR}/${name}_psk.key)"
    log "Клиент ${name} уже существует — переиспользую ключи (${ip})."
  else
    priv="$(wg genkey)"
    pub="$(echo "$priv" | wg pubkey)"
    psk="$(wg genpsk)"
    echo "$priv" > "${CLIENT_DIR}/${name}_private.key"
    echo "$pub"  > "${CLIENT_DIR}/${name}_public.key"
    echo "$psk"  > "${CLIENT_DIR}/${name}_psk.key"
    chmod 600 "${CLIENT_DIR}/${name}"_*.key
    log "Создан клиент ${name} (${ip})."
  fi

  # клиентский .conf
  cat > "${CLIENT_DIR}/${name}.conf" <<EOF
# WireGuard client: ${name}
# Импортируйте в WireGuard для Windows / Android (или отсканируйте QR).
[Interface]
PrivateKey = ${priv}
Address = ${ip}/32
DNS = ${WG_DNS}
MTU = 1380

[Peer]
PublicKey = ${SERVER_PUB}
PresharedKey = ${psk}
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = ${ENDPOINT}:${WG_PORT}
PersistentKeepalive = 25
EOF
  chmod 600 "${CLIENT_DIR}/${name}.conf"

  # добавляем peer в серверный конфиг (если ещё нет)
  if ! grep -q "${pub}" "${CONF}"; then
    cat >> "${CONF}" <<EOF
[Peer]
# ${name}
PublicKey = ${pub}
PresharedKey = ${psk}
AllowedIPs = ${ip}/32

EOF
  fi

  # QR (для Android)
  qrencode -t ansiutf8 < "${CLIENT_DIR}/${name}.conf" > "${CLIENT_DIR}/${name}.qr.txt" || true
  qrencode -o "${CLIENT_DIR}/${name}.qr.png" < "${CLIENT_DIR}/${name}.conf" || true
}

for i in $(seq 1 "$CLIENTS"); do
  generate_client "$i"
done

# ---------------------------- 9. запуск ----------------------------
log "Перезапускаю WireGuard..."
systemctl enable "wg-quick@${WG_IF}" >/dev/null 2>&1 || true
# down может ругаться, если интерфейс не поднят — это ок
wg-quick down "${WG_IF}" >/dev/null 2>&1 || true
systemctl restart "wg-quick@${WG_IF}"
sleep 1

# ---------------------------- 10. UFW (если активен) ----------------------------
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  log "UFW активен — добавляю правила..."
  ufw allow "${WG_PORT}/udp" >/dev/null 2>&1 || true
  # forwarding policy для ufw
  if [[ -f /etc/default/ufw ]] && ! grep -q '^DEFAULT_FORWARD_POLICY="ACCEPT"' /etc/default/ufw; then
    sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
    ufw reload >/dev/null 2>&1 || true
  fi
fi

# ---------------------------- 11. отчёт ----------------------------
echo
log "Готово."
echo
echo "================== Endpoint =================="
echo "  ${ENDPOINT}:${WG_PORT}  (UDP)"
echo "================== wg show ==================="
wg show
echo "============= серверный конфиг ==============="
echo "  ${CONF}"
echo "============= клиентские конфиги ============="
for i in $(seq 1 "$CLIENTS"); do
  echo "  ${CLIENT_DIR}/client${i}.conf"
  echo "  ${CLIENT_DIR}/client${i}.qr.png  (QR для Android)"
done
echo
echo "Чтобы посмотреть QR в терминале:   cat ${CLIENT_DIR}/client1.qr.txt"
echo "Чтобы скачать на ПК (Windows):     scp root@${ENDPOINT}:${CLIENT_DIR}/client1.conf ."
echo
echo "Перезапуск VPN:                    systemctl restart wg-quick@${WG_IF}"
echo "Диагностика:                       ./diagnose.sh"
echo "Сменить порт (fallback):           ./try-port.sh 53   # или 123 / 51820"
