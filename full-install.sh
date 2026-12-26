#!/usr/bin/env bash
set -euo pipefail

# -------------------------------------------------------------------
# Mistah Neymar Multi-VPS Independent Installer
# - Zero-fail SSL (Reuse -> Let's Encrypt -> 10-yr Self-Signed)
# - SSH-WS directly on 0.0.0.0:80 (custom CONNECT payloads supported)
# - Nginx on 8080/443 (VLESS 10001, Trojan 10002, VMESS 10004)
# -------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
  echo "Run as root: sudo ./full-install.sh"
  exit 1
fi

read -rp "Domain for this VPS: " DOMAIN
DOMAIN="${DOMAIN// /}"
if [[ -z "$DOMAIN" ]]; then
  echo "Domain cannot be empty."
  exit 1
fi

echo ""
echo "Installing on: $DOMAIN"
apt-get update -y
apt-get install -y curl wget tar openssl iproute2 nginx certbot python3 socat ca-certificates jq

# Free port 80 briefly for standalone cert check
systemctl stop nginx sshws 2>/dev/null || true

# --- Bulletproof SSL Logic (Never Fails on Rate Limits) ---
CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
mkdir -p "$CERT_DIR"

if [[ -s "${CERT_DIR}/fullchain.pem" && -s "${CERT_DIR}/privkey.pem" ]]; then
  echo "[SSL] Existing certificate found for ${DOMAIN} — reusing it."
else
  echo "[SSL] Attempting Let's Encrypt certificate for ${DOMAIN}..."
  if certbot certonly --standalone --non-interactive --agree-tos \
      --register-unsafely-without-email -d "$DOMAIN"; then
    echo "[SSL] Let's Encrypt certificate issued successfully."
  else
    echo "[SSL] Let's Encrypt rate-limited or unreachable."
    echo "[SSL] Generating 10-year self-signed fallback cert so install completes..."
    openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
      -keyout "${CERT_DIR}/privkey.pem" \
      -out "${CERT_DIR}/fullchain.pem" \
      -subj "/CN=${DOMAIN}"
    echo "[SSL] Fallback certificate created at ${CERT_DIR}."
  fi
fi

# --- Pull & run your core installer + menu from GitHub ---
curl -fsSL "https://raw.githubusercontent.com/MRNEYMAR/my-installer/main/install.sh?$(date +%s)" -o /tmp/inner-install.sh
chmod +x /tmp/inner-install.sh
bash /tmp/inner-install.sh --full --domain "$DOMAIN" --cert-file "${CERT_DIR}/fullchain.pem" --key-file "${CERT_DIR}/privkey.pem"

# --- Guarantee SSH-WS on 0.0.0.0:80 & Nginx on 8080/443 ---
if [[ -f /etc/nginx/sites-available/myapp.conf ]]; then
  sed -i 's/listen 80;/listen 8080;/g; s/listen \[::\]:80;/listen [::]:8080;/g' /etc/nginx/sites-available/myapp.conf
  nginx -t && systemctl reload nginx || systemctl restart nginx
fi

if [[ -f /usr/local/bin/sshws-proxy.py ]]; then
  sed -i 's/LISTEN_PORT = .*/LISTEN_PORT = 80/' /usr/local/bin/sshws-proxy.py
  sed -i 's/LISTEN_HOST = .*/LISTEN_HOST = "0.0.0.0"/' /usr/local/bin/sshws-proxy.py
  sed -i 's/TARGET_HOST = .*/TARGET_HOST = "127.0.0.1"/' /usr/local/bin/sshws-proxy.py
  systemctl daemon-reload
  systemctl enable --now sshws
  systemctl restart sshws
fi

# --- Guarantee latest menu (port 80, single uppercase VMESS) ---
curl -fsSL "https://raw.githubusercontent.com/MRNEYMAR/my-installer/main/menu?$(date +%s)" -o /usr/local/bin/menu
chmod +x /usr/local/bin/menu
sed -i 's/10003/80/g' /usr/local/bin/menu

echo ""
echo "=========================================="
echo "  full installation complete ($DOMAIN)"
echo "  Run: menu"
echo "=========================================="