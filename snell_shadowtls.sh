root@critical-pipe-4:~# cat snell_shadowtls.sh 
#!/usr/bin/env bash
set -Eeuo pipefail

# Hardened Snell + ShadowTLS installer
# Tested target: Debian/Ubuntu with systemd, amd64 or arm64.
# It installs:
#   - Snell v5.0.1 from Surge official download host
#   - shadow-tls v0.2.25 from ihciah/shadow-tls GitHub release
#
# Defaults can be overridden by environment variables, for example:
#   SNELL_PORT=10086 SHADOWTLS_PORT=8443 TLS_DOMAIN=gateway.icloud.com bash install_snell_shadowtls_hardened.sh

SNELL_VERSION="${SNELL_VERSION:-v5.0.1}"
SHADOWTLS_VERSION="${SHADOWTLS_VERSION:-v0.2.25}"
SNELL_PORT="${SNELL_PORT:-10086}"
SHADOWTLS_PORT="${SHADOWTLS_PORT:-8443}"
TLS_DOMAIN="${TLS_DOMAIN:-gateway.icloud.com}"
INSTALL_DIR="/usr/local/bin"
SNELL_CONF="/etc/snell-server.conf"
SHADOWTLS_ENV="/etc/shadow-tls.env"
SNELL_SERVICE="/etc/systemd/system/snell.service"
SHADOWTLS_SERVICE="/etc/systemd/system/shadow-tls.service"

log() { printf '\033[1;32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err() { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; }

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    err "Please run as root. Example: sudo bash $0"
    exit 1
  fi
}

require_systemd() {
  if ! command -v systemctl >/dev/null 2>&1; then
    err "systemctl not found. This script requires systemd."
    exit 1
  fi
}

install_deps() {
  log "Installing required packages: curl unzip ca-certificates openssl"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends curl unzip ca-certificates openssl
}

normalize_arch() {
  local arch
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)
      SNELL_ARCH="amd64"
      SHADOWTLS_ASSET="shadow-tls-x86_64-unknown-linux-musl"
      ;;
    aarch64|arm64)
      SNELL_ARCH="aarch64"
      SHADOWTLS_ASSET="shadow-tls-aarch64-unknown-linux-musl"
      ;;
    *)
      err "Unsupported architecture: $arch. This script currently supports amd64 and arm64/aarch64."
      exit 1
      ;;
  esac
}

backup_if_exists() {
  local path="$1"
  if [[ -e "$path" ]]; then
    cp -a "$path" "${path}.bak.$(date +%Y%m%d%H%M%S)"
    warn "Backed up existing $path"
  fi
}

download_snell() {
  local url tmpdir zipfile
  url="https://dl.nssurge.com/snell/snell-server-${SNELL_VERSION}-linux-${SNELL_ARCH}.zip"
  tmpdir="$(mktemp -d)"
  zipfile="$tmpdir/snell.zip"

  log "Downloading Snell ${SNELL_VERSION} from: $url"
  curl -fL --retry 3 --connect-timeout 15 -o "$zipfile" "$url"
  unzip -o "$zipfile" -d "$tmpdir" >/dev/null

  if [[ ! -f "$tmpdir/snell-server" ]]; then
    err "snell-server binary not found in downloaded zip."
    rm -rf "$tmpdir"
    exit 1
  fi

  install -m 0755 "$tmpdir/snell-server" "$INSTALL_DIR/snell-server"
  rm -rf "$tmpdir"
}

download_shadowtls() {
  local url
  url="https://github.com/ihciah/shadow-tls/releases/download/${SHADOWTLS_VERSION}/${SHADOWTLS_ASSET}"

  log "Downloading shadow-tls ${SHADOWTLS_VERSION} from: $url"
  curl -fL --retry 3 --connect-timeout 15 -o "$INSTALL_DIR/shadow-tls" "$url"
  chmod 0755 "$INSTALL_DIR/shadow-tls"
}

write_configs() {
  local snell_psk tls_password
  snell_psk="$(openssl rand -base64 32 | tr -d '\n')"
  tls_password="$(openssl rand -base64 32 | tr -d '\n')"

  backup_if_exists "$SNELL_CONF"
  cat > "$SNELL_CONF" <<EOF
[snell-server]
listen = 127.0.0.1:${SNELL_PORT}
psk = ${snell_psk}
EOF
  chmod 644 "$SNELL_CONF"

  backup_if_exists "$SHADOWTLS_ENV"
  cat > "$SHADOWTLS_ENV" <<EOF
TLS_PASSWORD=${tls_password}
TLS_DOMAIN=${TLS_DOMAIN}
SNELL_SERVER=127.0.0.1:${SNELL_PORT}
SHADOWTLS_LISTEN=[::]:${SHADOWTLS_PORT}
EOF
  chmod 600 "$SHADOWTLS_ENV"
}

write_services() {
  backup_if_exists "$SNELL_SERVICE"
  cat > "$SNELL_SERVICE" <<'EOF'
[Unit]
Description=Snell Proxy Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nobody
Group=nogroup
LimitNOFILE=32768
ExecStart=/usr/local/bin/snell-server -c /etc/snell-server.conf
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=/run /tmp

[Install]
WantedBy=multi-user.target
EOF

  backup_if_exists "$SHADOWTLS_SERVICE"
  cat > "$SHADOWTLS_SERVICE" <<'EOF'
[Unit]
Description=Shadow-TLS Server Service
After=network-online.target snell.service
Wants=network-online.target
Requires=snell.service

[Service]
Type=simple
User=nobody
Group=nogroup
EnvironmentFile=/etc/shadow-tls.env
ExecStart=/usr/local/bin/shadow-tls --fastopen --v3 server --listen ${SHADOWTLS_LISTEN} --server ${SNELL_SERVER} --tls ${TLS_DOMAIN} --password ${TLS_PASSWORD}
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=/run /tmp

[Install]
WantedBy=multi-user.target
EOF
}

enable_services() {
  systemctl daemon-reload
  systemctl enable --now snell.service
  systemctl enable --now shadow-tls.service
}

print_result() {
  local psk password domain
  psk="$(awk -F'= *' '/^psk/{print $2}' "$SNELL_CONF")"
  password="$(awk -F= '/^TLS_PASSWORD=/{print $2}' "$SHADOWTLS_ENV")"
  domain="$(awk -F= '/^TLS_DOMAIN=/{print $2}' "$SHADOWTLS_ENV")"

  cat <<EOF

================ Installation finished ================
Snell version:      ${SNELL_VERSION}
shadow-tls version: ${SHADOWTLS_VERSION}
Snell local listen: 127.0.0.1:${SNELL_PORT}
ShadowTLS listen:   [::]:${SHADOWTLS_PORT}
TLS domain/SNI:     ${domain}

Snell PSK:
${psk}

ShadowTLS password:
${password}

Service status:
  systemctl status snell --no-pager
  systemctl status shadow-tls --no-pager

Logs:
  journalctl -u snell -f
  journalctl -u shadow-tls -f

Important:
  1. Open only TCP port ${SHADOWTLS_PORT} in your VPS firewall/security group.
  2. Do NOT expose Snell directly; this script binds Snell to 127.0.0.1 only.
  3. Client side must also enable ShadowTLS v3 and use the same password/SNI.
=======================================================
EOF
}

main() {
  require_root
  require_systemd
  normalize_arch
  install_deps
  download_snell
  download_shadowtls
  write_configs
  write_services
  enable_services
  print_result
}

main "$@"
