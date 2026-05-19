#!/usr/bin/env bash
# Полная диагностика WireGuard и сетевого окружения.
# Выводит ровно то, что нужно для разбора "VPN коннектится, но интернет не идёт".
#
# Использование:  sudo ./diagnose.sh                 # порт 443 по умолчанию
#                 sudo ./diagnose.sh --port 51820

set -u
WG_PORT="443"
WG_IF="wg0"
WG_NET="10.8.0.0/24"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) WG_PORT="$2"; shift 2 ;;
    --iface) WG_IF="$2"; shift 2 ;;
    *) shift ;;
  esac
done

hr() { printf '\n\033[1;36m=== %s ===\033[0m\n' "$*"; }
chk() { printf '  %-40s %s\n' "$1" "$2"; }
ok()  { printf '  \033[1;32m✓\033[0m %s\n' "$1"; }
bad() { printf '  \033[1;31m✗\033[0m %s\n' "$1"; }
warn(){ printf '  \033[1;33m!\033[0m %s\n' "$1"; }

if [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo)." >&2
  exit 1
fi

hr "1. wg show"
if command -v wg >/dev/null && wg show "$WG_IF" >/dev/null 2>&1; then
  wg show
else
  bad "Интерфейс ${WG_IF} не существует или wg не установлен"
fi

hr "2. ip a (только релевантное)"
ip -brief a | grep -E "(${WG_IF}|UP|state)" || ip -brief a
echo
ip a show "$WG_IF" 2>/dev/null || warn "${WG_IF} не существует"

hr "3. ip route"
ip route
echo
echo "Маршрут до 1.1.1.1:"
ip route get 1.1.1.1 || true

hr "4. IP forwarding"
v="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo '?')"
if [[ "$v" == "1" ]]; then ok "net.ipv4.ip_forward = 1"
else bad "net.ipv4.ip_forward = ${v}  → нужно sysctl -w net.ipv4.ip_forward=1"
fi

hr "5. iptables NAT (POSTROUTING)"
iptables -t nat -L POSTROUTING -n -v --line-numbers
echo
if iptables -t nat -S POSTROUTING | grep -q "MASQUERADE.*${WG_NET}"; then
  ok "MASQUERADE для ${WG_NET} присутствует"
else
  bad "Нет MASQUERADE для ${WG_NET} — трафик клиента уходит наружу с приватным IP и теряется"
fi

hr "6. iptables FORWARD"
iptables -L FORWARD -n -v --line-numbers
echo
pol="$(iptables -S FORWARD | head -1)"
echo "Policy: ${pol}"
if echo "$pol" | grep -q "DROP"; then
  warn "Policy = DROP (характерно для Docker). Должны быть ACCEPT-правила для ${WG_IF} в начале цепочки."
fi
if iptables -S FORWARD | grep -qE "\\-i ${WG_IF}.*ACCEPT"; then
  ok "FORWARD -i ${WG_IF} ACCEPT присутствует"
else
  bad "Нет правила FORWARD -i ${WG_IF} ACCEPT"
fi
if iptables -S FORWARD | grep -qE "\\-o ${WG_IF}.*ACCEPT"; then
  ok "FORWARD -o ${WG_IF} ACCEPT присутствует"
else
  bad "Нет правила FORWARD -o ${WG_IF} ACCEPT"
fi

hr "7. UFW"
if command -v ufw >/dev/null 2>&1; then
  ufw status verbose || true
else
  warn "ufw не установлен"
fi

hr "8. Что слушает UDP ${WG_PORT}"
ss -ulnp | awk -v p=":${WG_PORT}\$" 'NR==1 || $5 ~ p'
if ss -ulnp | awk '{print $5}' | grep -qE "(^|:)${WG_PORT}\$"; then
  ok "Кто-то слушает UDP ${WG_PORT}"
else
  bad "Никто не слушает UDP ${WG_PORT} — WireGuard не запущен или порт другой"
fi

hr "9. Docker (если есть)"
if command -v docker >/dev/null 2>&1; then
  docker ps --format '  {{.Names}}  ({{.Image}})  {{.Status}}' 2>/dev/null || warn "Docker не отвечает"
  echo
  echo "Docker iptables chains:"
  iptables -L DOCKER-USER -n 2>/dev/null | head -5 || true
else
  warn "Docker не установлен"
fi

hr "10. Конфликты с Caddy / HTTP/3"
if ss -ulnp 2>/dev/null | grep -E ':443 ' | grep -qi caddy; then
  warn "Caddy слушает UDP 443 (HTTP/3). Конфликт с WireGuard на 443!"
  warn "→ Отключите http3 в Caddy или переведите WG на другой порт (./try-port.sh 51820)"
else
  ok "Конфликта Caddy на UDP 443 нет"
fi

hr "11. Внешний IP сервера"
ext="$(curl -fsS --max-time 5 https://api.ipify.org || echo '?')"
echo "  ${ext}"

hr "12. Тест с сервера: интернет работает с самого VPS?"
if curl -fsS --max-time 5 https://1.1.1.1 >/dev/null; then ok "HTTPS до 1.1.1.1 работает"; else bad "Сам VPS не достаёт 1.1.1.1"; fi
if getent hosts google.com >/dev/null;             then ok "DNS на VPS работает";          else bad "DNS на VPS сломан";  fi

hr "13. Последние handshake'и"
if wg show "$WG_IF" 2>/dev/null | grep -q "latest handshake"; then
  wg show "$WG_IF" | grep -E "(peer|endpoint|latest handshake|transfer|persistent)"
else
  warn "Handshake'ов пока не было. Клиент ещё не подключался?"
fi

hr "14. systemctl status wg-quick@${WG_IF}"
systemctl is-active "wg-quick@${WG_IF}" && ok "Сервис активен" || bad "Сервис не активен"
systemctl status "wg-quick@${WG_IF}" --no-pager -n 5 2>/dev/null || true

hr "Готово"
echo "Если что-то с ✗ — запустите: sudo ./setup-wireguard.sh   (он чинит NAT/FORWARD/forwarding)"
echo "Если UDP ${WG_PORT} блокирует провайдер — попробуйте:  sudo ./try-port.sh 51820"
