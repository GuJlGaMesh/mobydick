# Установка и обновление

## Требования

- OpenWrt 24.10 или новее;
- от 128 МБ оперативной памяти, лучше 256 МБ;
- от 18 до 38 МБ свободной флеш-памяти, в зависимости от [сборки ядра](#сборки-ядра).

## Установка

Подключитесь к роутеру по SSH и выполните:

```sh
wget -O /tmp/mobydick-install.sh https://raw.githubusercontent.com/GuJlGaMesh/mobydick/main/install.sh && sh /tmp/mobydick-install.sh
```

Команда устанавливает пакет из [релиза этого форка](https://github.com/GuJlGaMesh/mobydick/releases/latest) и при необходимости обновляет [sing-box-forkop](https://github.com/ushan0v/sing-box-forkop). При обновлении активным остаётся `/etc/config/forkop`. Установщик проверяет совместимость настроек до остановки службы, сохраняет копию в `/etc/config/forkop.<версия>-<дата>.*` и выводит её путь. Если настройки перенести нельзя, установка останавливается.

GitHub без входа даёт 60 запросов в час на адрес. Если установщик пишет об этом, создайте токен GitHub (classic, без прав доступа) и запустите:

```sh
wget -O /tmp/mobydick-install.sh https://raw.githubusercontent.com/GuJlGaMesh/mobydick/main/install.sh && FORKOP_GITHUB_TOKEN=ваш_токен sh /tmp/mobydick-install.sh
```

Токен отправляется только на `api.github.com` и поднимает лимит до 5000 запросов в час.

Если установка не удалась, полный журнал лежит в `/tmp/forkop-install.log`.

## Сборки ядра

При первой установке установщик спросит, какую сборку ядра [sing-box-forkop](https://github.com/ushan0v/sing-box-forkop) поставить. При обновлении остаётся установленная.

| | tiny | base, рекомендуется | full |
| --- | :---: | :---: | :---: |
| VLESS, Trojan, Shadowsocks, SOCKS, HTTP | ✓ | ✓ | ✓ |
| Hysteria, Hysteria2, TUIC | ✓ | ✓ | ✓ |
| VMess, AnyTLS, TrustTunnel | | ✓ | ✓ |
| WireGuard, AmneziaWG, Cloudflare WARP | | ✓ | ✓ |
| OpenVPN | | ✓ | ✓ |
| Tailscale, OpenConnect | | | ✓ |
| NaiveProxy, mieru, Snell, SSH, ShadowTLS, Tor | | | ✓ |
| Пакет | ~9,5 МБ | ~12 МБ | ~23 МБ |
| Бинарник | ~26 МБ | ~34 МБ | ~61 МБ |
| Нужно свободной флеш-памяти | ~18 МБ | ~22 МБ | ~38 МБ |

Размеры даны для ARM64. Флеш-память роутера сжимает файлы, поэтому ядру вместе с Forkop нужно меньше места, чем весит бинарник. NaiveProxy есть в full не на всех процессорах.

Сменить сборку:

```sh
wget -O /tmp/mobydick-install.sh https://raw.githubusercontent.com/GuJlGaMesh/mobydick/main/install.sh && sh /tmp/mobydick-install.sh --variant
```

Ядро можно собрать и самому, только с нужными протоколами. Forkop подстроится под такую сборку и покажет на странице только то, что в ней есть. Как собрать, описано в разделе [Сборки](https://github.com/ushan0v/sing-box-forkop#сборки) README ядра.

## Удаление

```sh
wget -O /tmp/mobydick-install.sh https://raw.githubusercontent.com/GuJlGaMesh/mobydick/main/install.sh && sh /tmp/mobydick-install.sh --uninstall
```

Команда удаляет `forkop`, `luci-app-forkop`, `luci-i18n-forkop-ru`, ядро `sing-box-forkop` и зависимости, которые больше ничему не нужны, а вместе с ними кеш ядра и скачанный дашборд YACD.
