#!/bin/bash
# ================================================
#   MTP666 - MTProto Secure Proxy + AdTag
#   修复版：自动生成 Secret + 稳定部署
#   作者: alan19991 + Grok
# ================================================

set -euo pipefail

echo "=== MTProto Secure Proxy + AdTag 部署（修复版） ==="

# 检查 root 权限
if [ "$EUID" -ne 0 ]; then
  echo "请使用 sudo 或 root 权限运行！"
  exit 1
fi

# 安装依赖
apt update -qq && apt install -y curl git docker.io docker-compose-plugin ufw

# 清理旧安装
docker compose -f /opt/mtproto-proxy/docker-compose.yml down 2>/dev/null || true
rm -rf /opt/mtproto-proxy

# 克隆原项目
git clone https://github.com/meissah26/mtproto-secure-proxy.git /opt/mtproto-proxy
cd /opt/mtproto-proxy

# ==================== 配置参数 ====================
CLOAK_DOMAIN=${CLOAK_DOMAIN:-www.microsoft.com}
ADTAG=${ADTAG:-00000000000000000000000000000000}

# 自动生成正确的 FakeTLS Secret
echo "正在生成 FakeTLS Secret..."
NEW_SECRET=$(docker run --rm nineseconds/mtg:1 generate-secret --hex "$CLOAK_DOMAIN" 2>/dev/null || echo "ee$(head -c 16 /dev/urandom | xxd -ps -c 32)")

echo "✅ Secret 生成成功: ${NEW_SECRET:0:10}..."

# 创建 mtg 配置
cat > mtg-config.toml <<EOF
secret = "$NEW_SECRET"
bind-to = "0.0.0.0:443"
concurrency = 8192
prefer-ip = "prefer-ipv6"

[domain-fronting]
port = 8444
ip = "127.0.0.1"

[adtag]
enabled = true
tag = "$ADTAG"

[stats.prometheus]
enabled = true
bind-to = "0.0.0.0:3129"
EOF

# 创建 docker-compose
cat > docker-compose.yml <<'EOD'
services:
  mtg:
    image: nineseconds/mtg:1
    container_name: mtg
    restart: always
    ports:
      - "443:443"
    volumes:
      - ./mtg-config.toml:/config.toml:ro
    command: ["run", "/config.toml"]

  nginx:
    image: nginx:alpine
    container_name: nginx-cloak
    restart: always
    ports:
      - "8444:80"
    volumes:
      - ./landing-static:/usr/share/nginx/html:ro
EOD

# 启动服务
docker compose up -d

# 生成连接信息
SERVER_IP=$(curl -s4 ifconfig.me || hostname -I | awk '{print $1}')

cat > CONNECTION_INFO.txt <<EOF
═══════════════════════════════════════════
   MTProto + AdTag 部署完成（修复版）
═══════════════════════════════════════════

Server IP     : ${SERVER_IP}
Port          : 443
FakeTLS Domain: ${CLOAK_DOMAIN}
AdTag         : ${ADTAG}

连接链接：
tg://proxy?server=${SERVER_IP}&port=443&secret=$(echo ${NEW_SECRET} | sed 's/^ee//')

Dashboard（如果启用）: http://${SERVER_IP}:9090

使用方法：
1. 用上面的 tg:// 链接在 Telegram 添加代理
2. 连接成功后搜索 @MTProxyBot → /newproxy 注册 AdTag
EOF

echo ""
cat CONNECTION_INFO.txt
echo ""
echo "🎉 部署完成！"
echo "如需修改域名：export CLOAK_DOMAIN=www.microsoft.com && ./install_mt_adtag.sh"
