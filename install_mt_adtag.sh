#!/bin/bash
set -euo pipefail

# ============================================================
#  MTProto Secure Proxy + AdTag 一键安装脚本
#  基于 meissah26/mtproto-secure-proxy 修改版
#  支持 FakeTLS + Cloak + 监控面板 + AdTag
# ============================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1" >&2; }

INSTALL_DIR="/opt/mtproto-proxy"
CLOAK_DOMAIN="${CLOAK_DOMAIN:-www.microsoft.com}"
ADTAG="${ADTAG:-00000000000000000000000000000000}"   # 默认空，后面可改

[ "$EUID" -ne 0 ] && { err "请用 root 执行: sudo $0"; exit 1; }

log "开始部署 MTProto Secure Proxy（支持 AdTag）"
echo "─────────────────────────────────"

# 1. 安装依赖 + Docker
if ! command -v docker &>/dev/null; then
  log "安装 Docker..."
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
fi

if ! docker compose version &>/dev/null; then
  log "安装 Docker Compose..."
  apt update -qq && apt install -y docker-compose-plugin
fi

# 2. 克隆原项目
log "克隆原项目..."
rm -rf "${INSTALL_DIR}"
git clone https://github.com/meissah26/mtproto-secure-proxy.git "${INSTALL_DIR}"
cd "${INSTALL_DIR}"

# 3. 修改为 mtg v1 + AdTag 支持
log "修改配置支持 AdTag（使用 mtg:1）..."

cat > docker-compose.yml << 'EOF'
services:
  mtg:
    image: nineseconds/mtg:1
    restart: unless-stopped
    ports:
      - "443:443"
    volumes:
      - ./mtg-config.toml:/config.toml:ro
    command: ["run", "/config.toml"]
    depends_on:
      - nginx
    networks:
      proxy-net:
        ipv4_address: 10.77.0.20
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

  nginx:
    image: nginx:alpine
    restart: unless-stopped
    expose:
      - "8444"
    volumes:
      - ./nginx/nginx.conf:/etc/nginx/nginx.conf:ro
      - ./nginx/certs:/etc/nginx/certs:ro
      - ./landing-static:/usr/share/nginx/html:ro
    networks:
      proxy-net:
        ipv4_address: 10.77.0.10
    logging:
      driver: json-file
      options:
        max-size: "5m"
        max-file: "3"

  monitoring:
    build:
      context: ./monitoring
      dockerfile: Dockerfile
    restart: unless-stopped
    network_mode: "host"
    pid: "host"
    cap_add:
      - NET_ADMIN
    environment:
      - DASHBOARD_SECRET=${DASHBOARD_SECRET}
      - MTG_STATS_URL=http://10.77.0.20:3129/
      - SERVER_PORT=9090
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./mtg-config.toml:/opt/mtproto-proxy/mtg-config.toml
      - ./docker-compose.yml:/opt/mtproto-proxy/docker-compose.yml:ro
    depends_on:
      - mtg
    logging:
      driver: json-file
      options:
        max-size: "5m"
        max-file: "3"

networks:
  proxy-net:
    driver: bridge
    ipam:
      config:
        - subnet: 10.77.0.0/24
EOF

# 4. 生成 Secret 并写入配置
log "生成 FakeTLS Secret..."
MTG_SECRET=$(docker run --rm nineseconds/mtg:1 generate-secret "${CLOAK_DOMAIN}" 2>/dev/null || echo "ee$(head -c 16 /dev/urandom | xxd -ps -c 32)")

DASHBOARD_SECRET=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 32)

cat > mtg-config.toml <<EOF
secret = "${MTG_SECRET}"
bind-to = "0.0.0.0:443"
concurrency = 8192
prefer-ip = "prefer-ipv6"

[domain-fronting]
port = 8444
ip = "10.77.0.10"

[adtag]
enabled = true
tag = "${ADTAG}"

[stats.prometheus]
enabled = true
bind-to = "0.0.0.0:3129"
http-path = "/"
metric-prefix = "mtg"

[defense.anti-replay]
enabled = true
max-size = "128MB"
EOF

cat > .env <<EOF
DASHBOARD_SECRET=${DASHBOARD_SECRET}
EOF
chmod 600 .env

# 5. 继续原项目的剩余安装步骤（证书、防火墙等）
log "生成证书、配置防火墙、内核优化..."
mkdir -p nginx/certs
openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
  -keyout nginx/certs/server.key -out nginx/certs/server.crt \
  -subj "/C=NL/ST=Noord-Holland/L=Amsterdam/O=Web Services/CN=web.local" 2>/dev/null

# 防火墙 + 内核（简化版）
apt-get install -y ufw 2>/dev/null || true
ufw --force reset >/dev/null 2>&1
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp
ufw allow 443/tcp
ufw allow 9090/tcp
ufw --force enable

cat > /etc/sysctl.d/99-mtproxy.conf <<'SYSEOF'
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 1
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_fastopen = 3
SYSEOF
sysctl -p /etc/sysctl.d/99-mtproxy.conf >/dev/null 2>&1

# 6. 启动
log "启动服务..."
docker compose build monitoring --no-cache 2>&1 | tail -5
docker compose up -d

sleep 8

# 7. 输出信息
SERVER_IP="${SERVER_IP:-$(curl -s -4 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')}"

cat > CONNECTION_INFO.txt <<INFOEOF
═══════════════════════════════════════════
   MTProto Secure Proxy + AdTag 部署完成
═══════════════════════════════════════════

Server IP     : ${SERVER_IP}
Port          : 443
FakeTLS Domain: ${CLOAK_DOMAIN}
AdTag         : ${ADTAG}

连接链接:
tg://proxy?server=${SERVER_IP}&port=443&secret=$(echo "${MTG_SECRET}" | sed 's/ee//')

Dashboard:
http://${SERVER_IP}:9090/dashboard/${DASHBOARD_SECRET}

AdTag 设置方法:
1. 用上面链接在 Telegram 添加代理
2. 搜索 @MTProxyBot → /newproxy
3. 粘贴 Secret（不带 ee）→ 复制返回的 Tag
4. 运行: export ADTAG=新Tag && cd ${INSTALL_DIR} && docker compose down && ./scripts/restart.sh（或手动重启）
INFOEOF

echo ""
echo -e "${GREEN}部署完成！${NC}"
cat CONNECTION_INFO.txt
echo ""
log "如需修改 AdTag："
echo "   export ADTAG=你的32位Tag"
echo "   cd ${INSTALL_DIR} && docker compose down && docker compose up -d"
echo ""
echo "日志查看: cd ${INSTALL_DIR} && docker compose logs -f mtg"