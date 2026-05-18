#!/usr/bin/env bash
# install-wireguard.sh
# Безопасная установка и настройка WireGuard-сервера на Ubuntu/Debian VPS.
# Запускать от root: sudo bash install-wireguard.sh
#
# Что делает:
#   - определяет ОС (Ubuntu/Debian), внешний интерфейс и внешний IP
#   - показывает занятые UDP-порты
#   - ставит wireguard, qrencode, iptables
#   - поднимает wg0: 10.66.66.0/24, сервер 10.66.66.1, порт UDP 443
#     (если 443/udp занят — автоматически переключается на 51820)
#   - включает IPv4 forwarding (через /etc/sysctl.d/99-wireguard.conf)
#   - настраивает NAT/MASQUERADE только в PostUp/PostDown wg0
#     (не трогает существующие правила Docker/Caddy/etc)
#   - открывает UDP-порт в ufw, если ufw активен
#   - создаёт клиентов: karen-phone, karen-pc, reserve
#   - сохраняет .conf и .png QR-коды в /root/wireguard-clients/
#   - включает автозапуск через systemd: wg-quick@wg0
#
# Идемпотентно: можно запускать повторно. Существующие ключи сервера
# не перезаписываются. Существующие клиенты не пересоздаются.

set -euo pipefail

############################################
# Константы
############################################
WG_IF="wg0"
WG_NET_V4="10.66.66.0/24"
WG_SERVER_V4="10.66.66.1"
WG_CLIENT_DNS="1.1.1.1, 8.8.8.8"
WG_ALLOWED_IPS="0.0.0.0/0"
WG_PORT_PREFERRED="443"
WG_PORT_FALLBACK="51820"
WG_DIR="/etc/wireguard"
CLIENT_DIR="/root/wireguard-clients"
SYSCTL_FILE="/etc/sysctl.d/99-wireguard.conf"
CLIENTS=("karen-phone" "karen-pc" "reserve")

############################################
# Утилиты
############################################
log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }

require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Запусти как root: sudo bash $0"
    exit 1
  fi
}

detect_os() {
  if [[ ! -r /etc/os-release ]]; then
    err "Не нашёл /etc/os-release. ОС не поддерживается."
    exit 1
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    ubuntu|debian) log "ОС: ${PRETTY_NAME:-$ID}";;
    *)
      # ID_LIKE может содержать debian
      if [[ "${ID_LIKE:-}" == *debian* ]]; then
        log "ОС: ${PRETTY_NAME:-$ID} (debian-like)"
      else
        err "Поддерживаются только Ubuntu/Debian. Найдено: ${ID:-unknown}"
        exit 1
      fi
      ;;
  esac
}

detect_iface() {
  # интерфейс с дефолтным маршрутом
  local iface
  iface="$(ip -4 route show default | awk '/default/ {print $5; exit}')"
  if [[ -z "$iface" ]]; then
    err "Не удалось определить внешний интерфейс. Проверь 'ip route'."
    exit 1
  fi
  printf '%s' "$iface"
}

detect_public_ip() {
  local ip=""
  for url in "https://api.ipify.org" "https://ifconfig.me" "https://ipv4.icanhazip.com"; do
    ip="$(curl -fsS --max-time 5 "$url" 2>/dev/null || true)"
    ip="${ip//[$'\t\r\n ']/}"
    if [[ -n "$ip" ]] && [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "$ip"
      return 0
    fi
  done
  # Фоллбэк: IP на дефолтном интерфейсе
  ip="$(ip -4 -o addr show "$(detect_iface)" | awk '{print $4}' | cut -d/ -f1 | head -n1)"
  if [[ -n "$ip" ]]; then
    warn "Не удалось определить публичный IP через интернет. Беру IP интерфейса: $ip"
    printf '%s' "$ip"
    return 0
  fi
  err "Не удалось определить публичный IP."
  exit 1
}

port_in_use_udp() {
  # 0 если занят, 1 если свободен
  local port="$1"
  if ss -H -lnu "sport = :$port" 2>/dev/null | grep -q .; then
    return 0
  fi
  return 1
}

pick_port() {
  if port_in_use_udp "$WG_PORT_PREFERRED"; then
    warn "UDP/$WG_PORT_PREFERRED уже занят, переключаюсь на UDP/$WG_PORT_FALLBACK."
    printf '%s' "$WG_PORT_FALLBACK"
  else
    printf '%s' "$WG_PORT_PREFERRED"
  fi
}

show_busy_ports() {
  log "Занятые UDP-порты (на момент установки):"
  ss -lnu | awk 'NR==1 || /:/ {print "    " $0}'
  echo
  log "Занятые TCP-порты (для справки):"
  ss -lnt | awk 'NR==1 || /:/ {print "    " $0}'
  echo
}

install_packages() {
  log "Обновляю apt и ставлю пакеты (wireguard, qrencode, iptables, curl)…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y --no-install-recommends \
    wireguard wireguard-tools qrencode iptables curl ca-certificates
}

enable_forwarding() {
  log "Включаю IPv4 forwarding (persistent через $SYSCTL_FILE)…"
  cat > "$SYSCTL_FILE" <<EOF
net.ipv4.ip_forward = 1
EOF
  sysctl --system >/dev/null
}

write_server_config() {
  local port="$1" iface="$2"
  umask 077
  mkdir -p "$WG_DIR"
  chmod 700 "$WG_DIR"

  if [[ ! -s "$WG_DIR/server_private.key" ]]; then
    log "Генерирую ключевую пару сервера…"
    wg genkey | tee "$WG_DIR/server_private.key" | wg pubkey > "$WG_DIR/server_public.key"
    chmod 600 "$WG_DIR/server_private.key"
    chmod 644 "$WG_DIR/server_public.key"
  else
    log "Ключи сервера уже существуют, пропускаю генерацию."
  fi

  local server_priv
  server_priv="$(cat "$WG_DIR/server_private.key")"

  log "Пишу $WG_DIR/$WG_IF.conf (порт UDP/$port, ext. iface=$iface)…"
  cat > "$WG_DIR/$WG_IF.conf" <<EOF
# Managed by install-wireguard.sh
[Interface]
Address = ${WG_SERVER_V4}/24
ListenPort = ${port}
PrivateKey = ${server_priv}
SaveConfig = false

# NAT/MASQUERADE и forward — только для wg0 и внешнего интерфейса.
# Это НЕ трогает существующие правила Docker/Caddy/прочих сервисов.
PostUp   = iptables -A FORWARD -i %i -j ACCEPT
PostUp   = iptables -A FORWARD -o %i -j ACCEPT
PostUp   = iptables -t nat -A POSTROUTING -s ${WG_NET_V4} -o ${iface} -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT
PostDown = iptables -D FORWARD -o %i -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s ${WG_NET_V4} -o ${iface} -j MASQUERADE

# --- Peers ниже добавляются автоматически скриптом ---
EOF
  chmod 600 "$WG_DIR/$WG_IF.conf"
}

configure_firewall() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1; then
    if ufw status 2>/dev/null | grep -q "Status: active"; then
      log "ufw активен — открываю UDP/$port…"
      ufw allow "${port}/udp" >/dev/null || true
    else
      warn "ufw установлен, но не активен — не включаю его, чтобы не заблокировать SSH."
    fi
  else
    log "ufw не установлен — пропускаю (порт открыт через iptables в PostUp)."
  fi
}

next_client_ip() {
  # Возвращает следующий свободный IP в 10.66.66.X, X >= 2
  local i used
  for i in $(seq 2 254); do
    used=0
    if grep -Eq "^\s*AllowedIPs\s*=\s*10\.66\.66\.${i}/32" "$WG_DIR/$WG_IF.conf" 2>/dev/null; then
      used=1
    fi
    if [[ $used -eq 0 ]]; then
      printf '10.66.66.%s' "$i"
      return 0
    fi
  done
  err "Закончились IP в $WG_NET_V4."
  exit 1
}

create_client() {
  local name="$1" server_ip="$2" port="$3"
  mkdir -p "$CLIENT_DIR"
  chmod 700 "$CLIENT_DIR"

  local conf="$CLIENT_DIR/${name}.conf"
  local png="$CLIENT_DIR/${name}.png"

  if [[ -s "$conf" ]]; then
    log "Клиент '$name' уже существует — пропускаю."
    return 0
  fi

  log "Создаю клиента '$name'…"
  local cpriv cpub psk cip server_pub
  cpriv="$(wg genkey)"
  cpub="$(printf '%s' "$cpriv" | wg pubkey)"
  psk="$(wg genpsk)"
  cip="$(next_client_ip)"
  server_pub="$(cat "$WG_DIR/server_public.key")"

  # Конфиг клиента
  umask 077
  cat > "$conf" <<EOF
# WireGuard client: $name
[Interface]
PrivateKey = ${cpriv}
Address    = ${cip}/24
DNS        = ${WG_CLIENT_DNS}

[Peer]
PublicKey           = ${server_pub}
PresharedKey        = ${psk}
Endpoint            = ${server_ip}:${port}
AllowedIPs          = ${WG_ALLOWED_IPS}
PersistentKeepalive = 25
EOF
  chmod 600 "$conf"

  # Добавляем пира в серверный конфиг
  cat >> "$WG_DIR/$WG_IF.conf" <<EOF

[Peer]
# $name
PublicKey    = ${cpub}
PresharedKey = ${psk}
AllowedIPs   = ${cip}/32
EOF

  # QR-код (PNG для просмотра + ASCII в stdout позже)
  qrencode -t png -o "$png" < "$conf"
  chmod 600 "$png"
}

bring_up_wg() {
  log "Включаю и запускаю wg-quick@${WG_IF}…"
  systemctl enable "wg-quick@${WG_IF}" >/dev/null 2>&1 || true
  # Если уже запущен — перечитаем конфиг без обрыва SSH
  if systemctl is-active --quiet "wg-quick@${WG_IF}"; then
    log "Сервис уже активен — применяю изменения через 'wg syncconf'."
    wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF")
  else
    systemctl start "wg-quick@${WG_IF}"
  fi
}

print_summary() {
  local server_ip="$1" port="$2" iface="$3"
  echo
  echo "============================================================"
  echo "  WireGuard готов"
  echo "============================================================"
  echo "  Внешний IP сервера : $server_ip"
  echo "  Внешний интерфейс  : $iface"
  echo "  UDP порт           : $port"
  echo "  VPN сеть           : $WG_NET_V4"
  echo "  IP сервера в VPN   : $WG_SERVER_V4"
  echo "  DNS для клиентов   : $WG_CLIENT_DNS"
  echo "  AllowedIPs (full)  : $WG_ALLOWED_IPS"
  echo "  Папка клиентов     : $CLIENT_DIR"
  echo "============================================================"
  echo
  log "Статус wg:"
  wg show || true
  echo
  log "Клиентские конфиги:"
  ls -1 "$CLIENT_DIR"/*.conf 2>/dev/null || true
  echo
  log "QR-код для телефона (karen-phone) ниже. Сканируй в приложении WireGuard:"
  echo
  qrencode -t ansiutf8 < "$CLIENT_DIR/karen-phone.conf"
  echo
  echo "PNG-версии QR лежат рядом: $CLIENT_DIR/*.png"
  echo
  echo "Полезные команды:"
  echo "  systemctl status wg-quick@${WG_IF}      # статус сервиса"
  echo "  systemctl restart wg-quick@${WG_IF}     # перезапуск"
  echo "  systemctl stop wg-quick@${WG_IF}        # остановка"
  echo "  wg show                                 # текущие пиры/трафик"
  echo "  journalctl -u wg-quick@${WG_IF} -e      # логи"
  echo "  qrencode -t ansiutf8 < $CLIENT_DIR/karen-pc.conf   # QR для другого клиента"
  echo
  if [[ "$port" != "$WG_PORT_PREFERRED" ]]; then
    warn "ВНИМАНИЕ: UDP/$WG_PORT_PREFERRED был занят, используется UDP/$port."
    warn "Открой именно этот порт в облачном файрволе провайдера."
  fi
}

############################################
# main
############################################
main() {
  require_root
  detect_os

  echo
  log "Проверяю занятые порты ДО изменений…"
  show_busy_ports

  local PORT IFACE PUB_IP
  PORT="$(pick_port)"
  IFACE="$(detect_iface)"
  PUB_IP="$(detect_public_ip)"

  log "Внешний интерфейс : $IFACE"
  log "Публичный IP      : $PUB_IP"
  log "Выбранный порт    : UDP/$PORT"
  echo

  install_packages
  enable_forwarding
  write_server_config "$PORT" "$IFACE"

  for name in "${CLIENTS[@]}"; do
    create_client "$name" "$PUB_IP" "$PORT"
  done

  configure_firewall "$PORT"
  bring_up_wg
  print_summary "$PUB_IP" "$PORT" "$IFACE"
}

main "$@"
