# skvoz

Policy-based routing for **OpenWrt**. LAN traffic is classified onto **direct**, **filtered**, and **tunneled** paths (nftables, TPROXY, packaging for OpenWrt 24+/25.x).

Public framing: a router policy engine. Lab notes below are the original implementation notes.

Repository: https://github.com/spamulodd/skvoz

---

# Skvoz (lab notes)

Гибридный обход блокировок для OpenWrt: **zapret** (DPI / nfqws) + узкий **VPN** (sing-box, FakeIP + CIDR). Рунет, игры и остальной трафик идут напрямую.

## Как это работает

```mermaid
flowchart TB
  subgraph LAN["Домашняя сеть"]
    C[Клиент: браузер / Telegram / игры]
  end

  subgraph R["Роутер OpenWrt · Skvoz"]
    DNS["dnsmasq<br/>filter_aaaa + DoH/DoT block"]
    FIP["FakeIP 198.18.0.0/15<br/>vpn-domains + vpn-user"]
    NFT{"nft prerouting"}
    Q["rvpn_quic<br/>UDP/443 reject"]
    TP["TPROXY → sing-box<br/>FakeIP + vpn-cidr"]
    Z["nfqws / zapret<br/>dpi.txt · TCP 80/443"]
    SB["sing-box urltest<br/>Hysteria2 / VLESS…"]
  end

  subgraph OUT["Выход"]
    WAN["Прямой WAN"]
    VPS["VPS за границей"]
    NET["Интернет"]
  end

  C --> DNS
  DNS -->|домен из vpn-списков| FIP
  DNS -->|остальное| NFT
  FIP --> NFT
  C --> NFT

  NFT -->|FakeIP или vpn-cidr| TP
  NFT -->|прочий UDP/443| Q
  Q -->|reject| C
  NFT -->|остальной TCP/UDP| WAN

  TP --> SB --> VPS --> NET
  WAN -->|hostlist dpi.txt| Z --> NET
  WAN -->|игры / рунет / default| NET
```

| Слой | Когда | Примеры |
|------|--------|---------|
| **DIRECT** | private / игры / всё остальное | Steam, банки РФ, обычные сайты |
| **zapret** | DPI на реальных IP | YouTube, hdrezka, rutracker |
| **VPN** | FakeIP по домену или TPROXY по IP | Telegram, Meta, Discord, TikTok, LIB/atsu, Cursor/AI, AO3, новости |

Подробная матрица: [`openwrt/usr/share/rvpn/rules/ROUTING.md`](openwrt/usr/share/rvpn/rules/ROUTING.md).

## Требования

- OpenWrt 24+/25.x (apk или opkg)
- `sing-box` (VPN-слой)
- `nfqws` под вашу CPU → `/opt/rvpn/nfqws` (в пакет не входит)
- `libnetfilter-queue`, `kmod-nft-queue`, `kmod-nft-tproxy`

## Установка (одна команда на роутере)

Нужен root и доступ в интернет (если GitHub режет — `SKVOZ_URL` / зеркало).

```sh
# обычный роутер (edition=standard)
curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh

# мало flash
SKVOZ_EDITION=tiny curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh
SKVOZ_EDITION=slim curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh

# полный пакет + docs
SKVOZ_EDITION=full curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh
```

| Edition | Flash | Состав |
|---------|-------|--------|
| **tiny** | 8–16 MB впритык | 1 стратегия ALT9, минимум списков |
| **slim** | 16–32 MB | 4 стратегии + list-general |
| **standard** | обычно | все стратегии Flowseal |
| **full** | запас / USB | standard + markdown docs |

Подробно: [`tools/release-editions.md`](tools/release-editions.md).

Скрипт скачает `skvoz-VERSION-<edition>.tar.gz`, поставит deps, `nfqws` по arch, напечатает UI URL + Password → мастер в браузере.

```sh
git clone https://github.com/spamulodd/skvoz.git && cd skvoz && sh tools/install.sh
SKVOZ_URL='https://…/skvoz-0.2.0-slim.tar.gz' sh install.sh
```

### Обновления («апстор») через VPN

GitHub часто режется DPI. Когда VPN включён, `rvpnctl update`, `zapret-sync`, `nfqws-fetch`, `cidr-sync` ходят в GitHub через **sing-box mixed** `127.0.0.1:10808` (домены `github.com` / `githubusercontent.com` в VPN-списке).

```sh
rvpnctl update-check
rvpnctl update          # тот же edition из /usr/share/rvpn/EDITION
```

Если VPN ещё нет — update может упасть и поставить `update.pending`; после `enable-vpn` повтор подтянется сам.

Сборка всех edition + текст для GitHub Release:

```sh
sh tools/build-release.sh 0.2.0
# dist/skvoz-0.2.0-{tiny,slim,standard,full}.tar.gz
# dist/RELEASE-NOTES-0.2.0.md
gh release create v0.2.0 dist/skvoz-0.2.0-*.tar.gz --notes-file dist/RELEASE-NOTES-0.2.0.md
```

## Настройка VPN

Нужен VPS за границей с **Hysteria2** или **VLESS+Reality**. Слои по умолчанию выключены — сначала нода, потом `enable-vpn`.

### 1. Нода Hysteria2 (типичный вариант)

SSH на роутер:

```sh
uci set rvpn.vps_hy2.server='IP_ВАШЕГО_VPS'
uci set rvpn.vps_hy2.port='433'
uci set rvpn.vps_hy2.password='ПАРОЛЬ_HY2'
uci set rvpn.vps_hy2.sni='bing.com'
uci set rvpn.vps_hy2.insecure='0'    # 1 только если самоподписанный TLS
uci set rvpn.vps_hy2.enabled='1'
uci commit rvpn
```

Или правьте `/etc/config/rvpn` вручную — секция `config node 'vps_hy2'`.

### 2. Нода VLESS + Reality (добавить секцию)

```sh
uci set rvpn.vps_vless=node
uci set rvpn.vps_vless.enabled='1'
uci set rvpn.vps_vless.tag='vps-vless'
uci set rvpn.vps_vless.type='vless'
uci set rvpn.vps_vless.server='IP_VPS'
uci set rvpn.vps_vless.port='443'
uci set rvpn.vps_vless.uuid='UUID'
uci set rvpn.vps_vless.sni='www.cloudflare.com'
uci set rvpn.vps_vless.reality_public_key='PUBLIC_KEY'
uci set rvpn.vps_vless.reality_short_id='SHORT_ID'
uci commit rvpn
```

Несколько включённых нод → sing-box **urltest** выбирает быстрейшую.

### 3. Проверка конфига и включение

```sh
rvpnctl gen-config          # должен сказать OK
rvpnctl enable-vpn          # поднимет sing-box + FakeIP + nft
rvpnctl status              # vpn_running=1, wan_ok=1
```

Проверка с роутера:

```sh
nslookup www.youtube.com 127.0.0.1          # → 198.18.x.x
curl -x socks5h://127.0.0.1:10808 -I https://www.youtube.com/
```

### 4. UI

```text
http://192.168.1.1:81/
```

Токен (скопировать целиком):

```sh
rvpnctl ui-secret
# или: uci get rvpn.main.ui_secret
```

В UI: тумблеры слоёв, health, пресеты, подписки, pool probe/optimize, lookup «куда идёт домен», add/del по слоям, adblock update/allow, CIDR sync, live counts, sparkline нагрузки.

### 5. Свои домены в VPN

```sh
rvpnctl add-domain example.com
rvpnctl del-domain example.com
rvpnctl list-domains
```

Список пользователя: `/usr/share/rvpn/rules/vpn-user.txt` (не затирается обновлением shipped-списков).

### 6. Zapret (опционально, параллельно с VPN)

```sh
# бинарник под CPU роутера:
cp nfqws /opt/rvpn/nfqws && chmod +x /opt/rvpn/nfqws
rvpnctl enable-zapret
```

## Списки маршрутизации

| Файл | Назначение |
|------|------------|
| `vpn-domains.txt` | FakeIP → VPN (базовый набор) |
| `vpn-user.txt` | FakeIP → VPN (ваши домены) |
| `vpn-cidr.txt` | IP → VPN (Telegram DC/media, Meta) |
| `dpi.txt` | zapret hostlist |
| `games-domains.txt` | DIRECT |
| `doh-cidr.txt` | блок публичных DoH |

```sh
sh tools/sync-vpn-cidr.sh        # обновить VPN CIDR (Telegram + Meta/X/Discord ASN)
# на роутере: rvpnctl sync-cidr  (еженедельный cron skvoz-cidr)
```

## `rvpnctl`

| Команда | Действие |
|---------|----------|
| `status` | Слои, процессы, nft |
| `start` / `stop` / `restart` | Сервис |
| `enable-vpn` / `disable-vpn` | VPN |
| `enable-zapret` / `disable-zapret` | zapret |
| `gen-config` | Пересобрать sing-box.json |
| `add-domain` / `del-domain` / `list-domains` | Быстрый VPN-домен |
| `ui-secret` | Показать токен UI |
| `log [N]` | Лог |

## Защиты DNS и fail-open

При включённом zapret или VPN: `filter_aaaa`, блок DoH/DoT, redirect DNS LAN→роутер, QUIC reject (кроме FakeIP/`vpn_cidr`).

Если sing-box падает — watchdog убирает FakeIP, интернет остаётся. Stop: nft flush **до** kill процессов.

## Лицензия

MIT — см. [LICENSE](LICENSE).
