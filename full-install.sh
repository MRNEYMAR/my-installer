#!/usr/bin/env bash
set -euo pipefail

# -------------------------------------------------------------------
# Mistah Neymar Multi-VPS One-Time Installer
# - Zero-fail SSL (Reuse -> Let's Encrypt -> 10-yr Self-Signed)
# - SSH-WS (Python) directly on 0.0.0.0:80 -> 127.0.0.1:22
# - Nginx on 8080/443 (VLESS 10001, Trojan 10002, VMESS 10004)
# - Built-in HTML SSH Server Banner (/etc/issue.net)
# - Works with ANY domain, subdomain, or extension
# -------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
  echo "Run as root: sudo ./full-install.sh"
  exit 1
fi

read -rp "Domain for this VPS (e.g. node1.example.com): " DOMAIN
DOMAIN="${DOMAIN// /}"
if [[ -z "$DOMAIN" || ! "$DOMAIN" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
  echo "Invalid domain name. Please enter a valid domain."
  exit 1
fi

echo ""
echo "=========================================="
echo "  Installing Mistah Neymar Stack"
echo "  Domain: $DOMAIN"
echo "=========================================="

apt-get update -y
apt-get install -y curl wget tar unzip openssl iproute2 nginx certbot python3 socat ca-certificates jq vnstat

# Free port 80 briefly for standalone cert check
systemctl stop nginx sshws 2>/dev/null || true

# --- 1. Zero-Fail SSL ---
CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
mkdir -p "$CERT_DIR"

if [[ -s "${CERT_DIR}/fullchain.pem" && -s "${CERT_DIR}/privkey.pem" ]]; then
  echo "[SSL] Existing certificate found for ${DOMAIN} — reusing it."
else
  echo "[SSL] Requesting Let's Encrypt certificate for ${DOMAIN}..."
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

# --- 2. Run Core Installer with Exact Flags ---
curl -fsSL "https://raw.githubusercontent.com/MRNEYMAR/my-installer/main/install.sh?$(date +%s)" -o /tmp/inner-install.sh
chmod +x /tmp/inner-install.sh
bash /tmp/inner-install.sh --full \
  --domain "$DOMAIN" \
  --cert-file "${CERT_DIR}/fullchain.pem" \
  --key-file "${CERT_DIR}/privkey.pem" || true

# --- 3. Guarantee VMESS-WS Inbound (127.0.0.1:10004) in Xray ---
if [[ -f /usr/local/etc/xray/config.json ]]; then
  python3 - <<'EOF'
import json
path = "/usr/local/etc/xray/config.json"
with open(path, "r") as f:
    cfg = json.load(f)

ib = cfg.setdefault("inbounds", [])
if not any(x.get("tag") == "vmess-ws" for x in ib):
    ib.append({
        "tag": "vmess-ws",
        "listen": "127.0.0.1",
        "port": 10004,
        "protocol": "vmess",
        "settings": {"clients": []},
        "streamSettings": {
            "network": "ws",
            "wsSettings": {"path": "/vmess"}
        }
    })
    with open(path, "w") as f:
        json.dump(cfg, f, indent=2)
    print("[Xray] OK: vmess-ws (10004) added.")
else:
    print("[Xray] OK: vmess-ws (10004) already present.")
EOF
fi

# --- 4. Decouple Nginx (8080/443), Add /vmess Proxy & SSH-WS (0.0.0.0:80) ---
if [[ -f /etc/nginx/sites-available/myapp.conf ]]; then
  sed -i 's/listen 80;/listen 8080;/g; s/listen \[::\]:80;/listen [::]:8080;/g' /etc/nginx/sites-available/myapp.conf

  python3 - <<'EOF'
path = "/etc/nginx/sites-available/myapp.conf"
with open(path, "r") as f:
    conf = f.read()

vmess_block = """
    location /vmess {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10004;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }
"""

if "location /vmess" not in conf:
    conf = conf.replace("location / {", vmess_block + "\n    location / {")
    with open(path, "w") as f:
        f.write(conf)
    print("[Nginx] OK: location /vmess -> 127.0.0.1:10004 added.")
else:
    print("[Nginx] OK: location /vmess already present.")
EOF

  nginx -t && systemctl reload nginx || systemctl restart nginx
fi

if [[ -f /usr/local/bin/sshws-proxy.py ]]; then
  sed -i 's/LISTEN_PORT = .*/LISTEN_PORT = 80/' /usr/local/bin/sshws-proxy.py
  sed -i 's/LISTEN_HOST = .*/LISTEN_HOST = "0.0.0.0"/' /usr/local/bin/sshws-proxy.py
  sed -i 's/TARGET_HOST = .*/TARGET_HOST = "127.0.0.1"/' /usr/local/bin/sshws-proxy.py
fi

# --- 5. Configure Internal SSH Server Banner (/etc/issue.net) ---
cat > /etc/issue.net <<'BANNER_EOF'
<br><h4 style="text-align: centerpiece"><big><big><small><small><font color="Lime"> </h4></small></small></small></small></font><p style="text-align:center"><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>ஜ</font><font color='Lime'>۩</font><font color='Lime'>۞</font><font color='Lime'>۩</font><font color='Lime'>ஜ</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><br><font color='yellow'>👑</font><u><b><font color='#ff00bd'>𝗠𝗶𝘀𝘁𝗮𝗵<b></b></font><font color='yellow'><b>𝗡𝗲𝘆𝗺𝗮𝗿🧑‍💻🐐</b></font><br><font color='#1ffff'>☎️ +𝟮𝟱𝟰𝟳𝟵𝟮𝟳𝟱𝟲𝟰𝟴𝟮</u><font color='yellow'> 🇰🇪👑</font><br><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>ஜ</font><font color='Lime'>۩</font><font color='Lime'>۞</font><font color='Lime'>۩</font><font color='Lime'>ஜ</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font><font color='Lime'>▬</font></b></font></p><h5
BANNER_EOF

sed -i '/^[#[:space:]]*Banner[[:space:]]/d' /etc/ssh/sshd_config
echo "Banner /etc/issue.net" >> /etc/ssh/sshd_config
sshd -t && systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true

# --- 6. Install Latest Menu (Port 80, Single Uppercase VMESS) ---
curl -fsSL "https://raw.githubusercontent.com/MRNEYMAR/my-installer/main/menu?$(date +%s)" -o /usr/local/bin/menu
chmod +x /usr/local/bin/menu
sed -i 's/10003/80/g' /usr/local/bin/menu

# --- 7. Restart & Verify All Services ---
systemctl daemon-reload
systemctl enable xray sshws nginx vnstat 2>/dev/null || true
systemctl restart xray sshws nginx
sleep 1

echo ""
echo "=== LISTENING PORTS ==="
ss -tlnp | grep -E ':80 |:443 |:8080|:10001|:10002|:10004' || true
echo ""
echo "=========================================="
echo "  full installation complete ($DOMAIN)"
echo "  SSH-WS: 0.0.0.0:80 (Banner Enabled)"
echo "  Nginx : 8080 / 443 (/vmess -> 10004)"
echo "  Xray  : VLESS 10001 | Trojan 10002 | VMESS 10004"
echo "  Run   : menu"
echo "=========================================="