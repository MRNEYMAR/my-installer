#!/usr/bin/env bash
# Copyright (c) 2026 MRNEYMAR.
# Inner application installer invoked by full-install.sh.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

APP_NAME="myapp"
APP_DIR="/opt/${APP_NAME}"
LOG_PREFIX="${APP_NAME}-inner-installer"
SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

MODE=""
DOMAIN=""
CERT_FILE=""
KEY_FILE=""
CERTBOT_STANDALONE=0

fail() { echo "${LOG_PREFIX}: $*" >&2; exit 1; }
usage() {
  cat >&2 <<EOF
Usage:
  install.sh --preflight-only --domain <hostname>
  install.sh --full --domain <hostname> --cert-file <path> --key-file <path> [--certbot-standalone]
EOF
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --preflight-only)
      [[ -z "$MODE" ]] || fail "Specify only one mode."
      MODE="preflight"
      shift
      ;;
    --full)
      [[ -z "$MODE" ]] || fail "Specify only one mode."
      MODE="full"
      shift
      ;;
    --domain)
      [[ $# -ge 2 ]] || usage
      DOMAIN="$2"
      shift 2
      ;;
    --cert-file)
      [[ $# -ge 2 ]] || usage
      CERT_FILE="$2"
      shift 2
      ;;
    --key-file)
      [[ $# -ge 2 ]] || usage
      KEY_FILE="$2"
      shift 2
      ;;
    --certbot-standalone)
      CERTBOT_STANDALONE=1
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      fail "Unknown argument: $1"
      ;;
  esac
done

[[ ${EUID} -eq 0 ]] || fail "Run as root."
[[ -n "$MODE" && -n "$DOMAIN" ]] || usage

check_port_free() {
  local port="$1"
  if ss -H -tln "( sport = :${port} )" 2>/dev/null | grep -q .; then
    fail "TCP port ${port} is already in use."
  fi
}

run_preflight() {
  check_port_free 80
  check_port_free 443

  local avail_kb
  avail_kb=$(df -Pk / | awk 'NR==2 {print $4}')
  (( avail_kb >= 1048576 )) || fail "At least 1 GiB of free disk space is required on /."

  echo "${LOG_PREFIX}: preflight checks passed for ${DOMAIN}."
}

install_xray() {
  if ! command -v xray >/dev/null 2>&1; then
    echo "${LOG_PREFIX}: Installing Xray-core..."
    bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
  fi

  local vless_uuid trojan_pass
  if [[ -r "/etc/${APP_NAME}/config.env" ]]; then
    # shellcheck disable=SC1090
    source "/etc/${APP_NAME}/config.env"
  fi
  vless_uuid="${VLESS_UUID:-$(cat /proc/sys/kernel/random/uuid)}"
  trojan_pass="${TROJAN_PASSWORD:-$(openssl rand -hex 12)}"

  install -d -m 0750 /usr/local/etc/xray
  cat >/usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-ws",
      "listen": "127.0.0.1",
      "port": 10001,
      "protocol": "vless",
      "settings": {
        "clients": [
          { "id": "${vless_uuid}", "level": 0 }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "/vless"
        }
      }
    },
    {
      "tag": "trojan-ws",
      "listen": "127.0.0.1",
      "port": 10002,
      "protocol": "trojan",
      "settings": {
        "clients": [
          { "password": "${trojan_pass}" }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "/trojan"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    }
  ]
}
EOF
  chmod 0644 /usr/local/etc/xray/config.json

  VLESS_UUID="$vless_uuid"
  TROJAN_PASSWORD="$trojan_pass"

  systemctl enable --now xray
  systemctl restart xray
}

install_sshws() {
  echo "${LOG_PREFIX}: Installing SSH-WS bridge..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y python3-websockify

  cat >/etc/systemd/system/sshws.service <<'EOF'
[Unit]
Description=SSH WebSocket Bridge (127.0.0.1:10003 -> 127.0.0.1:22)
After=network.target ssh.service sshd.service

[Service]
Type=simple
ExecStart=/usr/bin/websockify 127.0.0.1:10003 127.0.0.1:22
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now sshws.service
  systemctl restart sshws.service
}

install_nginx() {
  echo "${LOG_PREFIX}: Installing and configuring Nginx..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y nginx vnstat

  rm -f /etc/nginx/sites-enabled/default

  cat >/etc/nginx/sites-available/myapp.conf <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location /sshws {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10003;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name ${DOMAIN};

    ssl_certificate ${CERT_FILE};
    ssl_certificate_key ${KEY_FILE};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    location /vless {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10001;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }

    location /trojan {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10002;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }

    location /sshws {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10003;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
    }

    location / {
        default_type text/plain;
        return 200 "VPS Online - ${DOMAIN}\n";
    }
}
EOF

  ln -sf /etc/nginx/sites-available/myapp.conf /etc/nginx/sites-enabled/myapp.conf
  nginx -t
  systemctl enable --now nginx
  systemctl reload nginx || systemctl restart nginx
  systemctl enable --now vnstat || true
}

install_application() {
  install -d -m 0755 "$APP_DIR"
  cp -a "${SRC_DIR}/." "$APP_DIR/"

  install_xray
  install_sshws
  install_nginx

  install -d -m 0750 "/etc/${APP_NAME}"
  cat >"/etc/${APP_NAME}/config.env" <<EOF
DOMAIN=${DOMAIN}
TLS_CERT_FILE=${CERT_FILE}
TLS_KEY_FILE=${KEY_FILE}
CERTBOT_STANDALONE=${CERTBOT_STANDALONE}
VLESS_UUID=${VLESS_UUID}
TROJAN_PASSWORD=${TROJAN_PASSWORD}
EOF
  chmod 0640 "/etc/${APP_NAME}/config.env"

  [[ -f "${SRC_DIR}/menu" ]] || fail "menu script not found in archive."
  install -m 0755 "${SRC_DIR}/menu" /usr/local/bin/menu
}

case "$MODE" in
  preflight)
    run_preflight
    ;;
  full)
    [[ -s "$CERT_FILE" ]] || fail "Certificate file not found or empty: ${CERT_FILE}"
    [[ -s "$KEY_FILE" ]] || fail "Private key file not found or empty: ${KEY_FILE}"
    install_application
    echo "${LOG_PREFIX}: full installation complete for ${DOMAIN}."
    echo "Type 'menu' to open the VPS management menu."
    ;;
esac
