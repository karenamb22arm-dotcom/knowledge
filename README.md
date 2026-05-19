# WireGuard на VPS — full-tunnel, без поломки Docker/Caddy/n8n

Готовый набор скриптов для VPS-сервера. Решает классическую проблему
«VPN подключается, handshake есть — но интернет через VPN не работает».

## Что чинит

| Проблема | Что делает скрипт |
|---|---|
| `net.ipv4.ip_forward = 0` | пишет в `/etc/sysctl.d/99-wireguard.conf` и применяет |
| Нет MASQUERADE | добавляет в `PostUp`: `iptables -t nat -I POSTROUTING 1 -s 10.8.0.0/24 -o <wan> -j MASQUERADE` |
| Docker ставит `FORWARD → DROP` | вставляет `-I FORWARD 1` (в начало цепочки), до правил Docker |
| UFW режет forwarding | `DEFAULT_FORWARD_POLICY="ACCEPT"` + `ufw allow <port>/udp` |
| UDP 443 занят Caddy HTTP/3 | детектирует и предлагает fallback на 51820/53/123 |
| Провайдер режет UDP 443 | `try-port.sh auto` перебирает порты |
| MTU чёрные дыры | в клиенте `MTU = 1380` |
| Клиент не реконнектится за NAT | `PersistentKeepalive = 25` |

## Файлы

```
server/
  setup-wireguard.sh   — главный установщик (идемпотентен)
  diagnose.sh          — полный отчёт (wg show, ip a/route, iptables, ufw, конфликты)
  try-port.sh          — сменить порт; режим `auto` перебирает 443→51820→53→123
  restart-vpn.sh       — безопасный рестарт
  add-client.sh        — добавить нового клиента без перезапуска туннеля
  wg0.conf.example     — пример итогового /etc/wireguard/wg0.conf
clients/
  client.conf.example  — пример клиентского .conf
```

## Установка на VPS

```bash
# 1. Скопировать репозиторий на VPS
git clone <this-repo> /opt/wg && cd /opt/wg/server
chmod +x *.sh

# 2. Запустить установку (порт 443 по умолчанию, 1 клиент)
sudo ./setup-wireguard.sh

# или сразу с параметрами:
sudo ./setup-wireguard.sh --port 51820 --clients 3
```

В конце скрипт распечатает `wg show` и пути к клиентским конфигам.

## Получить клиентский конфиг

**Windows:**
```bash
scp root@<SERVER_IP>:/etc/wireguard/clients/client1.conf .
```
Открыть в WireGuard.app → Add Tunnel → Import from file → Activate.

**Android / iOS:**
В терминале на VPS:
```bash
cat /etc/wireguard/clients/client1.qr.txt
```
Открыть WireGuard на телефоне → `+` → Scan from QR code → навести камеру.

## Проверка

```bash
sudo ./diagnose.sh
```

Должно быть:
- `net.ipv4.ip_forward = 1` ✓
- `MASQUERADE` в `iptables -t nat -L POSTROUTING` ✓
- `FORWARD -i wg0 ACCEPT` и `-o wg0 ACCEPT` ✓
- что-то слушает UDP 443 ✓
- после подключения клиента: `latest handshake: X seconds ago`, ненулевые `transfer:`

С клиента:
```
curl ifconfig.me      → должен показать IP VPS, не ваш домашний
ping 1.1.1.1          → отвечает
nslookup google.com   → резолвит
```

## Если UDP 443 не работает (провайдер/Caddy HTTP/3)

```bash
sudo ./try-port.sh auto       # перебирает 443 → 51820 → 53 → 123
# или сразу конкретный:
sudo ./try-port.sh 51820
```

Скрипт автоматически:
- меняет `ListenPort` в `/etc/wireguard/wg0.conf`
- меняет `Endpoint` во всех клиентских `.conf`
- перезапускает `wg-quick@wg0`
- открывает порт в UFW

После этого **скиньте клиенту обновлённый `.conf` или QR заново**.

## Безопасность для других сервисов

Скрипт **не трогает**:
- Docker — правила вставляются `-I FORWARD 1` (выше Docker), но не модифицируют цепочки `DOCKER`/`DOCKER-USER`. Контейнеры продолжают работать.
- Caddy — на TCP 443 не претендуем. Но если у Caddy включён HTTP/3 (UDP 443), `diagnose.sh` это покажет, а `setup-wireguard.sh` предупредит. Решение — либо `try-port.sh 51820`, либо отключить HTTP/3 в Caddyfile.
- n8n / Postgres / прочие контейнеры — никакие порты/маршруты не меняются.

Все iptables-правила живут только пока `wg-quick@wg0` запущен (`PostUp`/`PostDown`).
`wg-quick down wg0` всё откатит.

## Управление

```bash
systemctl status  wg-quick@wg0
systemctl restart wg-quick@wg0    # или sudo ./restart-vpn.sh
systemctl stop    wg-quick@wg0
journalctl -u wg-quick@wg0 -n 50  # логи

sudo ./add-client.sh phone        # +1 клиент без рестарта
```

## Что точно НЕ нужно делать

- Не используйте `ufw allow in on wg0` без `MASQUERADE` — handshake будет, интернета не будет.
- Не ставьте `AllowedIPs = 10.8.0.0/24` на клиенте — это **split-tunnel**, только до пиров. Для full-tunnel: `0.0.0.0/0, ::/0`.
- Не оставляйте `MTU` дефолтным (1420) на мобильных за CGNAT — могут не открываться большие страницы. `1380` безопаснее.
- Не блокируйте UDP 443 в облачном firewall провайдера (DigitalOcean/Hetzner/AWS Security Groups).
