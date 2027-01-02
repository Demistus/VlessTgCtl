#!/bin/bash
set -e

echo "=== Установка VlessTgCtl (Telegram Bot + sing-box) ==="

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# REALITY inbound port (keep in sync with sing-box config).
VLESS_LISTEN_PORT=6443

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}❌ Запустите с sudo: sudo bash install.sh${NC}"
    exit 1
fi

echo -e "${YELLOW}[1/12] Установка зависимостей...${NC}"
apt-get update && apt-get install -y jq nftables git curl wget openssl tzdata iproute2

echo -e "${YELLOW}[2/12] Установка часового пояса GMT+4...${NC}"
# Etc/GMT-4 означает UTC+04:00 (знак в Etc/GMT инвертирован по стандарту POSIX).
if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone Etc/GMT-4
else
    ln -snf /usr/share/zoneinfo/Etc/GMT-4 /etc/localtime
    echo 'Etc/GMT-4' > /etc/timezone
fi

# GeoIP-фильтр применяется только к входящему REALITY TCP-порту 6443.
# SSH и остальные порты не затрагиваются. IPv6 на этом порту блокируется,
# поскольку используется только IPv4-список российских сетей.
echo "Ограничить входящие подключения REALITY (TCP/${VLESS_LISTEN_PORT}) российскими IPv4-подсетями? [Y/n]"
read -r ENABLE_RU_ONLY </dev/tty
ENABLE_RU_ONLY=${ENABLE_RU_ONLY:-Y}

if [[ "$ENABLE_RU_ONLY" =~ ^[YyДд]$ ]]; then
    echo -e "${YELLOW}Установка RU-only фильтра nftables...${NC}"
    GEO_DIR=/var/lib/vlesstgctl-geoip
    GEO_URL=https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone
    mkdir -p "$GEO_DIR"

    # На первом запуске нужен валидный список до включения правила DROP.
    GEO_TMP=$(mktemp)
    if ! curl --retry 3 --connect-timeout 10 --max-time 90 -fsS "$GEO_URL" -o "$GEO_TMP"; then
        rm -f "$GEO_TMP"
        echo -e "${RED}Не удалось скачать российские подсети. Фильтр не включён.${NC}"
        exit 1
    fi
    GEO_COUNT=$(grep -Ec '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$GEO_TMP" || true)
    if [ "$GEO_COUNT" -lt 100 ]; then
        rm -f "$GEO_TMP"
        echo -e "${RED}Список IPdeny пустой или выглядит неполным (${GEO_COUNT} записей). Фильтр не включён.${NC}"
        exit 1
    fi
    install -m 0644 "$GEO_TMP" "$GEO_DIR/ru.zone"
    rm -f "$GEO_TMP"
    printf 'VLESS_LISTEN_PORT=%s\n' "$VLESS_LISTEN_PORT" > /etc/default/vlesstgctl-geoip

    # Отдельная таблица: не меняем существующие правила nftables и статистику.
    nft list table inet vlesstgctl_geo >/dev/null 2>&1 || nft -f - <<NFT_EOF
 table inet vlesstgctl_geo {
     set ru4 {
         type ipv4_addr
         flags interval
     }
     chain input {
         type filter hook input priority -20; policy accept;
         tcp dport ${VLESS_LISTEN_PORT} ip saddr != @ru4 counter drop
         meta nfproto ipv6 tcp dport ${VLESS_LISTEN_PORT} counter drop
     }
 }
NFT_EOF

    cat > /usr/local/sbin/vlesstgctl-geoip-update <<'GEO_SCRIPT'
#!/bin/bash
set -euo pipefail

GEO_DIR=/var/lib/vlesstgctl-geoip
GEO_FILE="$GEO_DIR/ru.zone"
GEO_URL=https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone
source /etc/default/vlesstgctl-geoip
TMP=$(mktemp)
RULES=$(mktemp)
trap 'rm -f "$TMP" "$RULES"' EXIT

# Не трогаем действующий набор, пока свежий список не скачан и не проверен.
if curl --retry 2 --connect-timeout 10 --max-time 90 -fsS "$GEO_URL" -o "$TMP"; then
    COUNT=$(grep -Ec '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$TMP" || true)
    if [ "$COUNT" -ge 100 ]; then
        install -m 0644 "$TMP" "$GEO_FILE"
    else
        echo "IPdeny вернул неполный список ($COUNT записей); использую сохранённую копию." >&2
    fi
else
    echo "IPdeny недоступен; использую сохранённую копию." >&2
fi

[ -s "$GEO_FILE" ] || { echo "Нет локальной копии RU-сетей." >&2; exit 1; }
COUNT=$(grep -Ec '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$GEO_FILE" || true)
[ "$COUNT" -ge 100 ] || { echo "Локальный список RU-сетей повреждён." >&2; exit 1; }

# Убедиться, что таблица и множество существуют (иначе flush/add дадут ENOENT).
nft list table inet vlesstgctl_geo >/dev/null 2>&1 || nft add table inet vlesstgctl_geo
nft list set inet vlesstgctl_geo ru4 >/dev/null 2>&1 || \
    nft add set inet vlesstgctl_geo ru4 '{ type ipv4_addr; flags interval; }'

# nft -f применяет flush + add одним транзакционным обновлением.
{
    echo 'flush set inet vlesstgctl_geo ru4'
    printf 'add element inet vlesstgctl_geo ru4 { '
    awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/ { if (n++) printf ", "; printf "%s", $0 }' "$GEO_FILE"
    printf ' }\n'
} > "$RULES"
nft -c -f "$RULES"
nft -f "$RULES"
echo "RU IPv4 networks loaded: $COUNT; REALITY TCP port: $VLESS_LISTEN_PORT"
GEO_SCRIPT
    chmod 0755 /usr/local/sbin/vlesstgctl-geoip-update

    cat > /etc/systemd/system/vlesstgctl-geoip.service <<'GEO_UNIT'
[Unit]
Description=Load Russian IPv4 networks for VlessTgCtl REALITY firewall
Wants=network-online.target
After=network-online.target nftables.service
Before=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vlesstgctl-geoip-update
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
GEO_UNIT

    cat > /etc/systemd/system/vlesstgctl-geoip.timer <<'GEO_TIMER'
[Unit]
Description=Refresh Russian IPv4 networks daily

[Timer]
OnCalendar=*-*-* 04:15:00
Persistent=true
RandomizedDelaySec=5m

[Install]
WantedBy=timers.target
GEO_TIMER

    systemctl daemon-reload
    systemctl enable vlesstgctl-geoip.service vlesstgctl-geoip.timer
    systemctl start vlesstgctl-geoip.service
    systemctl start vlesstgctl-geoip.timer
    echo -e "${GREEN}RU-only фильтр включён для TCP/${VLESS_LISTEN_PORT}; SSH не затронут.${NC}"
else
    echo "RU-only фильтр пропущен."
fi

echo -e "${YELLOW}[3/12] Включение BBR и оптимизация сетевых буферов...${NC}"
cat << 'EOF' > /etc/sysctl.d/99-bbr.conf
# Включение BBR и планировщика FQ
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Максимальный размер буферов для всех протоколов (16 МБ)
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216

# Буферы TCP: [минимум, по умолчанию, максимум] (до 16 МБ)
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216

# Буферы для UDP (важно для QUIC / HTTP3 / Hysteria / TUIC)
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192

# Отключение сохранения старых метрик при закрытии соединения (помогает BBR быстрее адаптироваться)
net.ipv4.tcp_no_metrics_save = 1
EOF
sysctl -p /etc/sysctl.d/99-bbr.conf

echo -e "${YELLOW}[4/12] Установка Docker...${NC}"
if ! command -v docker &> /dev/null; then
    curl -fsSL https://get.docker.com | sh
    systemctl enable docker
    systemctl start docker
fi

echo -e "${YELLOW}[5/12] Установка Docker Compose...${NC}"
if ! command -v docker-compose &> /dev/null; then
    curl -L "https://github.com/docker/compose/releases/latest/download/docker-compose-$(uname -s)-$(uname -m)" -o /usr/local/bin/docker-compose
    chmod +x /usr/local/bin/docker-compose
fi

echo -e "${YELLOW}[6/12] Установка wgcf...${NC}"
case "$(uname -m)" in
    x86_64|amd64) WGCF_ARCH="amd64" ;;
    aarch64|arm64) WGCF_ARCH="arm64" ;;
    armv7l) WGCF_ARCH="armv7" ;;
    armv6l) WGCF_ARCH="armv6" ;;
    armv5l) WGCF_ARCH="armv5" ;;
    i386|i686) WGCF_ARCH="386" ;;
    *)
        echo -e "${RED}❌ Неподдерживаемая архитектура для wgcf: $(uname -m)${NC}"
        exit 1
        ;;
esac

WGCF_VERSION=$(curl -fsSL https://api.github.com/repos/ViRb3/wgcf/releases/latest | jq -r '.tag_name | ltrimstr("v")')
if [ -z "$WGCF_VERSION" ] || [ "$WGCF_VERSION" = "null" ]; then
    echo -e "${RED}❌ Не удалось определить последнюю версию wgcf${NC}"
    exit 1
fi

WGCF_URL="https://github.com/ViRb3/wgcf/releases/download/v${WGCF_VERSION}/wgcf_${WGCF_VERSION}_linux_${WGCF_ARCH}"
curl -fL "$WGCF_URL" -o /usr/local/bin/wgcf
chmod +x /usr/local/bin/wgcf

echo -e "${YELLOW}[7/12] Клонирование репозитория...${NC}"
cd /opt
rm -rf vlesstgctl
git clone https://github.com/Demistus/VlessTgCtl.git vlesstgctl
cd vlesstgctl

# Копируем requirements.txt в tgctl/ если его там нет
if [ -f requirements.txt ] && [ ! -f tgctl/requirements.txt ]; then
    cp requirements.txt tgctl/
fi

echo -e "${YELLOW}[8/12] Настройка бота...${NC}"
echo "Введите BOT_TOKEN:"
read -r BOT_TOKEN </dev/tty
echo "Введите ADMIN_IDS (Telegram ID, можно через запятую):"
read -r ADMIN_IDS </dev/tty
echo "Введите домен сервера (например vpn.example.com):"
read -r SERVER_DOMAIN </dev/tty
if [ -z "$SERVER_DOMAIN" ]; then
    echo -e "${RED}❌ SERVER_DOMAIN не может быть пустым${NC}"
    exit 1
fi

echo "Использовать собственный Self-SNI с сертификатом Let's Encrypt? [Y/n]"
read -r ENABLE_SELF_SNI </dev/tty
ENABLE_SELF_SNI=${ENABLE_SELF_SNI:-Y}
SELF_SNI_ENABLED=0
SELF_SNI_DOMAIN=""

if [[ "$ENABLE_SELF_SNI" =~ ^[YyДд]$ ]]; then
    SELF_SNI_ENABLED=1
    echo "Домен Self-SNI [jacket.casacam.net]:"
    read -r SELF_SNI_DOMAIN </dev/tty
    SELF_SNI_DOMAIN=${SELF_SNI_DOMAIN:-jacket.casacam.net}
    if [[ ! "$SELF_SNI_DOMAIN" =~ ^[A-Za-z0-9.-]+$ || "$SELF_SNI_DOMAIN" != *.* ]]; then
        echo -e "${RED}❌ Некорректное доменное имя Self-SNI${NC}"
        exit 1
    fi
    VLESS_SNI=$SELF_SNI_DOMAIN

    echo "Email для уведомлений Let's Encrypt:"
    read -r CERTBOT_EMAIL </dev/tty
    if [[ ! "$CERTBOT_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
        echo -e "${RED}❌ Укажите корректный email для Let's Encrypt${NC}"
        exit 1
    fi

    if ! getent ahostsv4 "$SELF_SNI_DOMAIN" >/dev/null; then
        echo -e "${RED}❌ Домен $SELF_SNI_DOMAIN не разрешается в IPv4. Проверьте DNS A-запись.${NC}"
        exit 1
    fi
    if ss -H -ltn '( sport = :80 or sport = :443 )' | grep -q .; then
        echo -e "${RED}❌ TCP/80 или TCP/443 уже занят. Освободите порты перед установкой Self-SNI.${NC}"
        ss -ltnp '( sport = :80 or sport = :443 )' || true
        exit 1
    fi

    echo -e "${YELLOW}Настройка Nginx и получение сертификата Let's Encrypt...${NC}"
    apt-get install -y nginx certbot
    mkdir -p /var/www/letsencrypt/.well-known/acme-challenge
    cat > /etc/nginx/sites-available/vlesstgctl-self-sni <<NGINX_HTTP
server {
    listen 80;
    server_name $SELF_SNI_DOMAIN;
    location ^~ /.well-known/acme-challenge/ {
        alias /var/www/letsencrypt/.well-known/acme-challenge/;
        default_type text/plain;
    }
    location / { return 404; }
}
NGINX_HTTP
    ln -sfn /etc/nginx/sites-available/vlesstgctl-self-sni /etc/nginx/sites-enabled/vlesstgctl-self-sni
    nginx -t
    systemctl enable nginx
    systemctl restart nginx

    # Do not start Certbot until the newly loaded vhost serves a real webroot file.
    PROBE_NAME="installer-probe-$$.txt"
    PROBE_FILE="/var/www/letsencrypt/.well-known/acme-challenge/$PROBE_NAME"
    PROBE_URL="http://$SELF_SNI_DOMAIN/.well-known/acme-challenge/$PROBE_NAME"
    PROBE_CONTENT="vlesstgctl-acme-webroot-ok"
    printf '%s\n' "$PROBE_CONTENT" > "$PROBE_FILE"
    PROBE_OK=0
    for attempt in {1..15}; do
        if PROBE_RESPONSE=$(curl --noproxy '*' --silent --show-error --fail --max-time 3 \
            --resolve "$SELF_SNI_DOMAIN:80:127.0.0.1" "$PROBE_URL" 2>/dev/null) \
            && [[ "$PROBE_RESPONSE" == "$PROBE_CONTENT" ]]; then
            PROBE_OK=1
            break
        fi
        sleep 1
    done
    rm -f "$PROBE_FILE"
    if [[ "$PROBE_OK" -ne 1 ]]; then
        echo -e "${RED}❌ Nginx не отдаёт ACME challenge из /var/www/letsencrypt. Certbot не запущен.${NC}"
        echo "Проверьте: nginx -T; journalctl -u nginx -n 50 --no-pager"
        exit 1
    fi
    echo -e "${GREEN}✓ Nginx ACME webroot проверен локально.${NC}"

    certbot certonly --webroot -w /var/www/letsencrypt \
        -d "$SELF_SNI_DOMAIN" --email "$CERTBOT_EMAIL" \
        --agree-tos --non-interactive --keep-until-expiring

    cat > /etc/nginx/sites-available/vlesstgctl-self-sni <<NGINX_TLS
server {
    listen 80;
    server_name $SELF_SNI_DOMAIN;
    location ^~ /.well-known/acme-challenge/ {
        alias /var/www/letsencrypt/.well-known/acme-challenge/;
        default_type text/plain;
    }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl;
    server_name $SELF_SNI_DOMAIN;
    ssl_certificate /etc/letsencrypt/live/$SELF_SNI_DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$SELF_SNI_DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    root /var/www/html;
    index index.html;
}
NGINX_TLS
    nginx -t
    systemctl reload nginx
    systemctl enable --now certbot.timer 2>/dev/null || true
    printf 'SELF_SNI_DOMAIN=%q\n' "$SELF_SNI_DOMAIN" > /etc/default/vlesstgctl-self-sni
    install -d /etc/letsencrypt/renewal-hooks/deploy
    cat > /etc/letsencrypt/renewal-hooks/deploy/vlesstgctl-nginx-reload <<'HOOK'
#!/bin/sh
systemctl reload nginx
HOOK
    chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/vlesstgctl-nginx-reload
else
    echo "Введите внешний SNI для REALITY [www.microsoft.com]:"
    read -r VLESS_SNI </dev/tty
    VLESS_SNI=${VLESS_SNI:-www.microsoft.com}
fi

cat > .env << ENV_EOF
BOT_TOKEN=$BOT_TOKEN
ADMIN_IDS=$ADMIN_IDS
SERVER_DOMAIN=$SERVER_DOMAIN
VLESS_LISTEN_PORT=$VLESS_LISTEN_PORT
VLESS_SNI=$VLESS_SNI
SELF_SNI_ENABLED=$SELF_SNI_ENABLED
SELF_SNI_DOMAIN=$SELF_SNI_DOMAIN
ENV_EOF

echo -e "${YELLOW}[9/12] Создание директорий...${NC}"
mkdir -p /opt/vlesstgctl/data
mkdir -p /opt/vlesstgctl/stats
mkdir -p /etc/sing-box

echo -e "${YELLOW}[10/12] Установка конфига sing-box...${NC}"
if [ -f vless/config.json ]; then
    echo "Генерируем ключи REALITY..."
    docker build -t vlesstgctl-sing-box:latest -f vless/Dockerfile.vless vless
    KEYPAIR=$(docker run --rm --entrypoint sing-box vlesstgctl-sing-box:latest generate reality-keypair)
    REALITY_PRIVATE_KEY=$(printf "%s\n" "$KEYPAIR" | awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}')
    REALITY_PUBLIC_KEY=$(printf "%s\n" "$KEYPAIR" | awk -F': *' 'tolower($1) ~ /public/ {print $2; exit}')
    REALITY_SHORT_ID=$(openssl rand -hex 8)

    if [ -z "$REALITY_PRIVATE_KEY" ] || [ -z "$REALITY_PUBLIC_KEY" ]; then
        echo -e "${RED}❌ Не удалось сгенерировать REALITY keypair${NC}"
        echo "$KEYPAIR"
        exit 1
    fi

    echo "Регистрируем Cloudflare WARP и генерируем WireGuard профиль..."
    WARP_WORKDIR=$(mktemp -d)
    trap 'rm -rf "$WARP_WORKDIR"' EXIT
    (
        cd "$WARP_WORKDIR"
        wgcf register --accept-tos
        wgcf generate
    )

    WARP_PROFILE="$WARP_WORKDIR/wgcf-profile.conf"
    if [ ! -f "$WARP_PROFILE" ]; then
        echo -e "${RED}❌ wgcf не создал wgcf-profile.conf${NC}"
        exit 1
    fi

    get_wg_value() {
    local section="$1"
    local key="$2"

    awk -v section_name="$section" -v key_name="$key" '
        /^\[/ {
            current_section = $0
            gsub(/^\[/, "", current_section)
            gsub(/\]$/, "", current_section)
            next
        }

        current_section == section_name &&
        $0 ~ "^[[:space:]]*" key_name "[[:space:]]*=" {

            line = $0
            sub(/^[^=]*=[[:space:]]*/, "", line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)

            print line
            exit
        }
    ' "$WARP_PROFILE"
    }

    WARP_PRIVATE_KEY=$(get_wg_value "Interface" "PrivateKey")
    WARP_ADDRESSES=$(get_wg_value "Interface" "Address")
    WARP_PEER_PUBLIC_KEY=$(get_wg_value "Peer" "PublicKey")
    WARP_ENDPOINT=$(get_wg_value "Peer" "Endpoint")
	
	echo "WARP_PRIVATE_KEY=<$WARP_PRIVATE_KEY>"
    echo "WARP_PEER_PUBLIC_KEY=<$WARP_PEER_PUBLIC_KEY>"
	
    WARP_ENDPOINT_HOST="${WARP_ENDPOINT%:*}"
    WARP_ENDPOINT_PORT="${WARP_ENDPOINT##*:}"
    
    # Преобразуем адреса в JSON массив
    WARP_ADDRESSES_JSON=$(printf "%s" "$WARP_ADDRESSES" | jq -R 'split(",") | map(gsub("^[[:space:]]+|[[:space:]]+$"; ""))')

    jq \
        --argjson vless_listen_port "$VLESS_LISTEN_PORT" \
        --arg sni "$VLESS_SNI" \
        --arg private_key "$REALITY_PRIVATE_KEY" \
        --arg short_id "$REALITY_SHORT_ID" \
        --arg warp_private_key "$WARP_PRIVATE_KEY" \
        --argjson warp_addresses "$WARP_ADDRESSES_JSON" \
        --arg warp_peer_public_key "$WARP_PEER_PUBLIC_KEY" \
        --arg warp_endpoint_host "$WARP_ENDPOINT_HOST" \
        --argjson warp_endpoint_port "$WARP_ENDPOINT_PORT" \
        '(.inbounds[] | select(.type == "vless").listen_port) = $vless_listen_port |
         (.inbounds[] | select(.type == "vless").tls.server_name) = $sni |
         (.inbounds[] | select(.type == "vless").tls.reality.handshake.server) = $sni |
         (.inbounds[] | select(.type == "vless").tls.reality.handshake.server_port) = 443 |
         (.inbounds[] | select(.type == "vless").tls.reality.private_key) = $private_key |
         (.inbounds[] | select(.type == "vless").tls.reality.short_id) = $short_id |
         (.endpoints[] | select(.type == "wireguard" and .tag == "warp-out").private_key) = $warp_private_key |
         (.endpoints[] | select(.type == "wireguard" and .tag == "warp-out").address) = $warp_addresses |
         (.endpoints[] | select(.type == "wireguard" and .tag == "warp-out").peers[0].public_key) = $warp_peer_public_key |
         (.endpoints[] | select(.type == "wireguard" and .tag == "warp-out").peers[0].address) = $warp_endpoint_host |
         (.endpoints[] | select(.type == "wireguard" and .tag == "warp-out").peers[0].port) = $warp_endpoint_port' \
        vless/config.json > /etc/sing-box/config.json
    rm -rf "$WARP_WORKDIR"
    trap - EXIT
    

    cat >> .env << ENV_EOF
REALITY_PUBLIC_KEY=$REALITY_PUBLIC_KEY
REALITY_SHORT_ID=$REALITY_SHORT_ID
ENV_EOF
else
    echo -e "${RED}❌ vless/config.json не найден${NC}"
    exit 1
fi

echo -e "${YELLOW}[11/12] Настройка статистики...${NC}"
# Ищем скрипт трафика
if [ -f tgctl/services/traffic_nft.sh ]; then
    cp tgctl/services/traffic_nft.sh /opt/vlesstgctl/stats/traffic_nft.sh
elif [ -f services/traffic_nft.sh ]; then
    cp services/traffic_nft.sh /opt/vlesstgctl/stats/traffic_nft.sh
else
    echo -e "${RED}❌ traffic_nft.sh не найден${NC}"
    exit 1
fi
chmod +x /opt/vlesstgctl/stats/traffic_nft.sh

cat > /etc/systemd/system/traffic-stats.service << 'EOF'
[Unit]
Description=VlessTgCtl Traffic Stats
After=docker.service

[Service]
Type=oneshot
ExecStart=/opt/vlesstgctl/stats/traffic_nft.sh
StandardOutput=journal
StandardError=journal
User=root
EOF

cat > /etc/systemd/system/traffic-stats.timer << 'EOF'
[Unit]
Description=Run traffic-stats every 5 minutes

[Timer]
OnCalendar=*:0/5
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable traffic-stats.timer
systemctl start traffic-stats.timer

echo -e "${YELLOW}[12/12] Подготовка деинсталлятора, сборка и запуск контейнеров...${NC}"
cat > /opt/vlesstgctl/uninstall.sh << 'UNINSTALL'
#!/bin/bash
cd /opt/vlesstgctl && docker-compose down
docker rmi vlesstgctl-sing-box:latest vlesstgctl-telegram-bot:latest
docker builder prune -a -f
rm -rf /opt/vlesstgctl /etc/sing-box
systemctl disable --now traffic-stats.timer
systemctl disable --now vlesstgctl-geoip.timer vlesstgctl-geoip.service 2>/dev/null || true
if [ -f /etc/default/vlesstgctl-self-sni ]; then
    . /etc/default/vlesstgctl-self-sni
    rm -f /etc/nginx/sites-enabled/vlesstgctl-self-sni /etc/nginx/sites-available/vlesstgctl-self-sni
    systemctl reload nginx 2>/dev/null || true
fi
rm -f /etc/default/vlesstgctl-self-sni
rm -f /etc/letsencrypt/renewal-hooks/deploy/vlesstgctl-nginx-reload
rm -f /usr/local/sbin/vlesstgctl-geoip-update /etc/default/vlesstgctl-geoip
rm -rf /var/lib/vlesstgctl-geoip
nft delete table inet vlesstgctl_geo 2>/dev/null || true
rm -f /etc/systemd/system/traffic-stats.{service,timer}
systemctl daemon-reload
echo "✅ Удалено"
UNINSTALL
chmod +x /opt/vlesstgctl/uninstall.sh

cat > docker-compose.yml << 'DOCKER_EOF'

services:
  sing-box:
    build:
      context: ./vless
      dockerfile: Dockerfile.vless
    container_name: sing-box
    restart: unless-stopped
    network_mode: host
    cap_add:
      - NET_ADMIN
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "1"
    volumes:
      - /etc/sing-box:/etc/sing-box
      - /var/lib/sing-box:/var/lib/sing-box
      - /var/log/sing-box:/var/log/sing-box
      - /dev/net/tun:/dev/net/tun

  telegram-bot:
    build:
      context: ./tgctl
      dockerfile: Dockerfile.tgctl
    container_name: telegram-bot
    restart: unless-stopped
    network_mode: host
    env_file:
      - .env
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "1"
    volumes:
      - ./data:/opt/vlesstgctl/data
      - /opt/vlesstgctl/stats:/opt/vlesstgctl/stats
      - /etc/sing-box:/etc/sing-box:rw
      - /usr/bin/docker:/usr/bin/docker
      - /var/run/docker.sock:/var/run/docker.sock
    depends_on:
      - sing-box
DOCKER_EOF

docker-compose down 2>/dev/null || true
docker-compose build --no-cache
docker-compose up -d

sleep 5
echo -e "${GREEN}✅ Статус контейнеров:${NC}"
docker ps --format "table {{.Names}}\t{{.Status}}" | grep -E "sing-box|telegram-bot"

if [ "$SELF_SNI_ENABLED" -eq 1 ]; then
    SELF_SNI_STATUS="$VLESS_SNI (Let's Encrypt)"
else
    SELF_SNI_STATUS="внешний: $VLESS_SNI"
fi

echo ""
echo "╔════════════════════════════════════════════════════════════════╗"
echo "║              ✅ УСТАНОВКА VlessTgCtl ЗАВЕРШЕНА                 ║"
echo "╠════════════════════════════════════════════════════════════════╣"
echo "║  📁 Проект:       /opt/vlesstgctl                              ║"
echo "║  🤖 Логи бота:    docker logs telegram-bot                     ║"
echo "║  🌐 Логи sing-box: docker logs sing-box                        ║"
echo "║  🕓 Часовой пояс: GMT+4 (Etc/GMT-4)                          ║"
echo "║  🛡️ GeoIP:        nftables, только TCP/6443 (если включён)    ║"
echo "║  🔐 SNI:          $SELF_SNI_STATUS"
echo "║  🧹 Удаление:     /opt/vlesstgctl/uninstall.sh                 ║"
echo "╚════════════════════════════════════════════════════════════════╝"
