#!/usr/bin/env bash
# Copyright (c) 2026 MRNEYMAR.
# Final inner application installer invoked by full-install.sh.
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

configure_ssh() {
  echo "${LOG_PREFIX}: Configuring SSH for SSH-WS accounts..."
  grep -qxF '/bin/false' /etc/shells || echo '/bin/false' >> /etc/shells

    if [[ -f "${SRC_DIR}/banner.txt" ]]; then
    cp -f "${SRC_DIR}/banner.txt" /etc/ssh/banner.txt
    chmod 0644 /etc/ssh/banner.txt
  fi

  cat >/etc/ssh/sshd_config.d/99-sshws.conf <<'EOF'
PasswordAuthentication yes
AllowTcpForwarding yes
PermitOpen any
Banner /etc/ssh/banner.txt
EOF

  sshd -t
  systemctl restart ssh 2>/dev/null || systemctl restart sshd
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
  echo "${LOG_PREFIX}: Installing SSH-WS HTTP-101 proxy..."
  cat >/usr/local/bin/sshws-proxy.py <<'EOF'
#!/usr/bin/env python3
import asyncio

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = 10003
TARGET_HOST = "127.0.0.1"
TARGET_PORT = 22

RESPONSE_101 = (
    b"HTTP/1.1 101 Switching Protocols\r\n"
    b"Upgrade: websocket\r\n"
    b"Connection: Upgrade\r\n"
    b"\r\n"
)

async def pipe(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
            await writer.wait_closed()
        except Exception:
            pass

async def handle(client_reader: asyncio.StreamReader, client_writer: asyncio.StreamWriter):
    try:
        await asyncio.wait_for(client_reader.read(8192), timeout=10)
        client_writer.write(RESPONSE_101)
        await client_writer.drain()

        ssh_reader, ssh_writer = await asyncio.open_connection(TARGET_HOST, TARGET_PORT)
        await asyncio.gather(
            pipe(client_reader, ssh_writer),
            pipe(ssh_reader, client_writer),
        )
    except Exception:
        try:
            client_writer.close()
            await client_writer.wait_closed()
        except Exception:
            pass

async def main():
    server = await asyncio.start_server(handle, LISTEN_HOST, LISTEN_PORT)
    async with server:
        await server.serve_forever()

if __name__ == "__main__":
    asyncio.run(main())
EOF
  chmod 0755 /usr/local/bin/sshws-proxy.py

  cat >/etc/systemd/system/sshws.service <<'EOF'
[Unit]
Description=SSH-WS HTTP 101 Proxy (127.0.0.1:10003 -> 127.0.0.1:22)
After=network.target ssh.service sshd.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/sshws-proxy.py
Restart=always
RestartSec=2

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

    location / {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10003;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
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

    location / {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10003;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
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

  configure_ssh
  install_xray
  install_sshws
  install_nginx

  install -d -m 0750 "/etc/${APP_NAME}"
  touch "/etc/${APP_NAME}/ssh-users.db" "/etc/${APP_NAME}/vless-users.db" "/etc/${APP_NAME}/trojan-users.db"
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
    
# --- Auto-configure VMess WS (port 10004, /vmess, Connection "upgrade") ---
python3 - <<'PYEOF'
import json, uuid
cfg = "/usr/local/etc/xray/config.json"
with open(cfg, "r") as f:
    d = json.load(f)
ib = d.setdefault("inbounds", [])
if not any(x.get("tag") == "vmess-ws" for x in ib):
    ib.append({
        "tag": "vmess-ws",
        "listen": "127.0.0.1",
        "port": 10004,
        "protocol": "vmess",
        "settings": {"clients": [{"id": str(uuid.uuid4()), "alterId": 0, "level": 0, "email": "default-vmess"}]},
        "streamSettings": {"network": "ws", "wsSettings": {"path": "/vmess"}}
    })
    with open(cfg, "w") as f:
        json.dump(d, f, indent=2)
PYEOF

python3 - <<'PYEOF'
p = "/etc/nginx/sites-available/myapp.conf"
with open(p, "r") as f:
    t = f.read()
block = """    location ^~ /vmess {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10004;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_buffering off;
    }

"""
if "/vmess" not in t:
    for anchor in ("    location ^~ /vless", "    location /vless"):
        if anchor in t:
            t = t.replace(anchor, block + anchor, 1)
            break
    with open(p, "w") as f:
        f.write(t)
PYEOF
xray run -test -config /usr/local/etc/xray/config.json && systemctl restart xray
nginx -t && systemctl reload nginx
# --- End VMess WS ---

# --- Decouple SSH-WS (port 80) from Nginx (port 8080) for custom CONNECT payloads ---
sed -i 's/listen 80;/listen 8080;/g; s/listen \[::\]:80;/listen [::]:8080;/g' /etc/nginx/sites-available/myapp.conf
nginx -t && systemctl reload nginx

if [ -f /usr/local/bin/sshws-proxy.py ]; then
    sed -i 's/LISTEN_PORT = .*/LISTEN_PORT = 80/' /usr/local/bin/sshws-proxy.py
    sed -i 's/LISTEN_HOST = .*/LISTEN_HOST = "0.0.0.0"/' /usr/local/bin/sshws-proxy.py
    sed -i 's/TARGET_HOST = .*/TARGET_HOST = "127.0.0.1"/' /usr/local/bin/sshws-proxy.py
    systemctl daemon-reload
    systemctl restart sshws
fi

if [ -f /usr/local/bin/menu ]; then
    sed -i 's/10003/80/g' /usr/local/bin/menu
fi
# --- End SSH-WS Port 80 Fix ---
echo "${LOG_PREFIX}: full installation complete for ${DOMAIN}."
    echo "Type 'menu' to open the VPS management menu."
    ;;
esac
