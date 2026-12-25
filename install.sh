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

install_application() {
  install -d -m 0755 "$APP_DIR"
  cp -a "${SRC_DIR}/." "$APP_DIR/"

  install -d -m 0750 "/etc/${APP_NAME}"
  cat >"/etc/${APP_NAME}/config.env" <<EOF
DOMAIN=${DOMAIN}
TLS_CERT_FILE=${CERT_FILE}
TLS_KEY_FILE=${KEY_FILE}
CERTBOT_STANDALONE=${CERTBOT_STANDALONE}
EOF
  chmod 0640 "/etc/${APP_NAME}/config.env"

  # Install the interactive 'menu' CLI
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
