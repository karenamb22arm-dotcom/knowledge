# WireGuard VPN — установка на VPS (Ubuntu/Debian)

Готовый скрипт, который поднимает WireGuard-сервер на твоём VPS и сразу
выпускает конфиги + QR-коды для телефона и ПК.

## Что делает `install-wireguard.sh`

- Определяет ОС (Ubuntu/Debian), внешний интерфейс и публичный IP.
- Показывает занятые UDP/TCP-порты **до** изменений.
- Ставит `wireguard`, `wireguard-tools`, `qrencode`, `iptables`, `curl`.
- Поднимает интерфейс `wg0`:
  - сеть `10.66.66.0/24`, сервер `10.66.66.1`
  - порт `UDP/443` (если занят → автоматически `UDP/51820`, и скажет об этом)
  - DNS клиентам: `1.1.1.1, 8.8.8.8`
  - full tunnel: `AllowedIPs = 0.0.0.0/0`
- Включает IPv4 forwarding (`/etc/sysctl.d/99-wireguard.conf`).
- Настраивает NAT/MASQUERADE **только в PostUp/PostDown wg0** —
  это не ломает существующие правила Docker, Caddy, n8n, Postgres и др.
- Открывает UDP-порт в `ufw`, **только если ufw уже активен** (чтобы случайно
  не заблокировать SSH).
- Создаёт клиентов: `karen-phone`, `karen-pc`, `reserve`.
- Сохраняет `.conf` и `.png` (QR) в `/root/wireguard-clients/`.
- Включает автозапуск: `systemctl enable wg-quick@wg0`.
- В конце печатает: статус `wg`, внешний IP, список конфигов и команды.

Скрипт **идемпотентен**: можно запускать повторно — серверные ключи и
существующие клиенты не перезаписываются.

## Запуск

На VPS, под root:

```bash
curl -fsSLO https://raw.githubusercontent.com/karenamb22arm-dotcom/knowledge/claude/wireguard-vpn-setup-RcXPO/install-wireguard.sh
sudo bash install-wireguard.sh
```

Или, если уже склонил репо:

```bash
sudo bash install-wireguard.sh
```

## Где лежат файлы

- Серверный конфиг: `/etc/wireguard/wg0.conf`
- Ключи сервера:   `/etc/wireguard/server_private.key`, `server_public.key`
- Клиенты:         `/root/wireguard-clients/*.conf` и `*.png`

## Добавить ещё одного клиента позже

Самый простой путь — добавить имя в массив `CLIENTS=(...)` в начале скрипта
и запустить его повторно. Скрипт пропустит уже существующих и создаст
только новых, выдаст IP из 10.66.66.0/24 по порядку.

## Полезные команды

```bash
systemctl status wg-quick@wg0      # статус
systemctl restart wg-quick@wg0     # перезапуск
wg show                            # пиры и трафик
journalctl -u wg-quick@wg0 -e      # логи
qrencode -t ansiutf8 < /root/wireguard-clients/karen-pc.conf   # QR в терминал
```

## Если порт оказался UDP/51820

Скрипт сообщит об этом в выводе. Не забудь **открыть именно этот порт**
в облачном файрволе провайдера (Hetzner Cloud Firewall, DO Cloud Firewall,
AWS Security Group и т.п.) — это уровень выше ufw, скрипт его не трогает.

## Безопасность

- `/etc/wireguard/` — `chmod 700`, приватные ключи — `chmod 600`.
- `/root/wireguard-clients/` — `chmod 700`, конфиги и PNG — `chmod 600`.
- Никаких глобальных `iptables -F` или `ufw enable` — существующие сервисы
  на сервере не затрагиваются.
