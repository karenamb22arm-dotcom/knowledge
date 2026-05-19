#!/usr/bin/env bash
# Меняет ListenPort у wg0 + Endpoint во всех клиентских конфигах.
# Использование:
#   sudo ./try-port.sh 51820   # один конкретный порт
#   sudo ./try-port.sh auto    # перебирает 443 → 51820 → 53 → 123 и оставляет первый, который реально принимает UDP

set -euo pipefail

WG_IF="wg0"
WG_DIR="/etc/wireguard"
CLIENT_DIR="${WG_DIR}/clients"
CONF="${WG_DIR}/${WG_IF}.conf"
PORTS_AUTO=(443 51820 53 123)

if [[ $EUID -ne 0 ]]; then echo "Run as root." >&2; exit 1; fi
if [[ ! -f "$CONF" ]]; then echo "Нет ${CONF} — сначала запустите setup-wireguard.sh"; exit 1; fi

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }

apply_port() {
  local port="$1"
  log "Применяю порт UDP ${port}..."

  # сервер
  sed -i -E "s/^ListenPort = .*/ListenPort = ${port}/" "$CONF"

  # клиенты
  if [[ -d "$CLIENT_DIR" ]]; then
    for f in "${CLIENT_DIR}"/*.conf; do
      [[ -e "$f" ]] || continue
      sed -i -E "s/^(Endpoint = [^:]+:)[0-9]+/\1${port}/" "$f"
    done
  fi

  # ufw
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${port}/udp" >/dev/null 2>&1 || true
  fi

  systemctl restart "wg-quick@${WG_IF}"
  sleep 1
}

check_listen() {
  local port="$1"
  ss -ulnp 2>/dev/null | awk '{print $5}' | grep -qE "(^|:)${port}\$"
}

check_conflict() {
  local port="$1"
  # есть ли НЕ-wireguard сервис на этом порту?
  ss -ulnp 2>/dev/null | awk -v p=":${port}\$" '$5 ~ p {print $7}' | grep -qiv wireguard
}

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <port|auto>"; exit 1
fi

if [[ "$1" == "auto" ]]; then
  for p in "${PORTS_AUTO[@]}"; do
    log "Пробую порт ${p}..."
    # сначала проверим, не занят ли порт чужим сервисом
    # (wg ещё не на нём, но Caddy/etc может быть)
    sed -i -E "s/^ListenPort = .*/ListenPort = ${p}/" "$CONF"
    systemctl stop "wg-quick@${WG_IF}" 2>/dev/null || true
    if check_conflict "$p"; then
      warn "Порт ${p} занят другим процессом — пропускаю."
      continue
    fi
    apply_port "$p"
    if check_listen "$p"; then
      log "WireGuard слушает UDP ${p}. Готово."
      log "Теперь проверьте с клиента: подключитесь и зайдите на https://ifconfig.me"
      log "Если handshake не появляется в течение ~30 сек — провайдер режет UDP ${p}, перезапустите $0 auto"
      echo
      wg show
      exit 0
    else
      warn "WG не поднялся на ${p}, пробую следующий..."
    fi
  done
  err "Ни один порт не заработал. Проверьте логи: journalctl -u wg-quick@${WG_IF} -n 50"
  exit 1
else
  port="$1"
  if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
    err "Неверный порт: $port"; exit 1
  fi
  if check_conflict "$port"; then
    warn "На UDP ${port} уже что-то слушает (не WG):"
    ss -ulnp | awk -v p=":${port}\$" 'NR==1 || $5 ~ p'
    warn "Если это Caddy HTTP/3 — он будет конфликтовать. Продолжаю на свой страх и риск."
  fi
  apply_port "$port"
  if check_listen "$port"; then
    log "WireGuard слушает UDP ${port}."
    wg show
  else
    err "WG не поднялся. journalctl -u wg-quick@${WG_IF} -n 50"
    exit 1
  fi
fi
