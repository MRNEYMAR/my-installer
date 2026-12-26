#!/usr/bin/env bash
# Copyright (c) 2026 MRNEYMAR.
# One-command fresh VPS bootstrap installer.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

APP_NAME="MyApp"
LOG_PREFIX="myapp-installer"
REPO_OWNER="MRNEYMAR"
REPO_NAME="my-installer"
REPO_REF="main"
REPO_ARCHIVE="https://codeload.github.com/${REPO_OWNER}/${REPO_NAME}/tar.gz/refs/heads/${REPO_REF}"
REQUIRED_FILES=("install.sh")

DOMAIN="${1:-}"
TMP_DIR=""

fail() { echo "${LOG_PREFIX}: $*" >&2; exit 1; }
cleanup() { [[ -z "$TMP_DIR" ]] || rm -rf -- "$TMP_DIR"; }
trap cleanup EXIT

if [[ ${EUID} -ne 0 ]]; then
  fail "Run as root: sudo ./install.sh"
fi

if [[ -z "$DOMAIN" ]]; then
  [[ -r /dev/tty ]] || fail "Run from an interactive terminal so the domain can be entered."
  read -r -p "Domain for this VPS: " DOMAIN </dev/tty
fi
[[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]] ||
  fail "Enter a valid hostname, for example app.example.com."

[[ -r /etc/os-release ]] || fail "Cannot detect the operating system."
# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
  ubuntu:22.04|ubuntu:24.04|debian:12|debian:13) ;;
  *) fail "Unsupported OS ${PRETTY_NAME:-unknown}; supported: Ubuntu 22.04/24.04 and Debian 12/13." ;;
esac
case "$(uname -m)" in
  x86_64|aarch64|arm64) ;;
  *) fail "Unsupported CPU architecture $(uname -m); use x86_64 or ARM64." ;;
esac
command -v systemctl >/dev/null 2>&1 || fail "A systemd-based VPS is required."
command -v apt-get >/dev/null 2>&1 || fail "This installer requires apt-get."
[[ -r /dev/tty ]] || fail "Run from an interactive terminal."

cat <<EOF

${APP_NAME} full installation
Domain: $DOMAIN

Use only on a fresh VPS. Point the domain to this VPS and allow inbound TCP 80 and 443
in the provider firewall. TCP 80 must be available for initial Let's Encrypt issuance.
The installer does not change provider firewall rules.
EOF
read -r -p "Continue? Type YES: " CONFIRM </dev/tty
[[ "$CONFIRM" == YES ]] || fail "Installation cancelled."

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl tar python3 openssl certbot iproute2

TMP_DIR=$(mktemp -d "/tmp/${LOG_PREFIX}.XXXXXX")
curl -fL --retry 3 --proto '=https' --tlsv1.2 "$REPO_ARCHIVE" -o "$TMP_DIR/source.tar.gz"
python3 - "$TMP_DIR/source.tar.gz" <<'PY'
import sys, tarfile
from pathlib import PurePosixPath
archive = sys.argv[1]
with tarfile.open(archive, "r:gz") as tar:
    members = tar.getmembers()
    if not members or len(members) > 10000:
        raise SystemExit("Source archive has an invalid member count.")
    total = 0
    for member in members:
        path = PurePosixPath(member.name)
        if path.is_absolute() or ".." in path.parts or not path.parts:
            raise SystemExit("Source archive contains an unsafe path.")
        if not (member.isfile() or member.isdir()) or member.issym() or member.islnk():
            raise SystemExit("Source archive contains a link or special file.")
        total += member.size
        if total > 200 * 1024 * 1024:
            raise SystemExit("Source archive exceeds the 200 MiB extraction limit.")
PY
mkdir "$TMP_DIR/source"
tar -xzf "$TMP_DIR/source.tar.gz" --strip-components=1 -C "$TMP_DIR/source"
for req in "${REQUIRED_FILES[@]}"; do
  [[ -f "$TMP_DIR/source/$req" ]] || fail "Downloaded source archive is missing ${req}."
done

bash "$TMP_DIR/source/install.sh" --preflight-only --domain "$DOMAIN"
certbot certonly --standalone --non-interactive --agree-tos \
  --register-unsafely-without-email --preferred-challenges http -d "$DOMAIN"
systemctl enable --now certbot.timer

for attempt in $(seq 1 90); do
  remaining=$(ss -H -tan state time-wait '( sport = :80 )' 2>/dev/null | wc -l)
  [[ "$remaining" == 0 ]] && break
  if (( attempt == 90 )); then
    fail "HTTP validation connections did not release port 80; no system installation was started."
  fi
  sleep 1
done

bash "$TMP_DIR/source/install.sh" --full --domain "$DOMAIN" \
  --cert-file "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" \
  --key-file "/etc/letsencrypt/live/$DOMAIN/privkey.pem" \
  --certbot-standalone
