#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 kaber420
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOASTOS_DIR="$(cd -P "$SCRIPT_DIR/.." && pwd)"
if [[ -d "$TOASTOS_DIR/src/core-service" ]]; then
  ROOT_DIR="$TOASTOS_DIR"
elif [[ -d "$TOASTOS_DIR/../core-service" ]]; then
  ROOT_DIR="$(cd -P "$TOASTOS_DIR/../.." && pwd)"
else
  ROOT_DIR="$TOASTOS_DIR"
fi
if [[ -f "$ROOT_DIR/.deploy.env" ]]; then
  # shellcheck disable=SC1091
  source "$ROOT_DIR/.deploy.env"
fi
BUILD_DIR="${BUILD_DIR:-/tmp/toastnms-build-arm64}"
SBC_HOST="${SBC_HOST:-192.168.1.100}"
SBC_USER="${SBC_USER:-root}"
ADMIN_USER="${ADMIN_USER:-}"
BUILD_ONLY=false

for arg in "$@"; do
  case "$arg" in
    --build-only) BUILD_ONLY=true ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

mkdir -p "$BUILD_DIR"

echo "==> [1/4] Cross-compiling Go binaries (linux/arm64, CGO_ENABLED=0)..."
(cd "$ROOT_DIR/src/user-service" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "$BUILD_DIR/toast-authd" ./cmd/toast-authd)
(cd "$ROOT_DIR/src/user-service" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "$BUILD_DIR/casaos-user-service" ./cmd/toast-user-service)
(cd "$ROOT_DIR/src/core-service" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "$BUILD_DIR/casaos" .)
(cd "$ROOT_DIR/src/app-management" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "$BUILD_DIR/casaos-app-management" .)
(cd "$ROOT_DIR/src/local-storage" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "$BUILD_DIR/casaos-local-storage" .)

file "$BUILD_DIR/toast-authd" "$BUILD_DIR/casaos-user-service" "$BUILD_DIR/casaos" "$BUILD_DIR/casaos-app-management" "$BUILD_DIR/casaos-local-storage"

echo "==> [2/4] Building frontend (src/ui)..."
(cd "$ROOT_DIR/src/ui" && pnpm build)

if [ ! -f "$ROOT_DIR/src/ui/build/sysroot/var/lib/casaos/www/index.html" ]; then
  echo "ERROR: Frontend build missing index.html" >&2
  exit 1
fi

if [ "$BUILD_ONLY" = true ]; then
  echo "==> --build-only complete. Artifacts in $BUILD_DIR"
  exit 0
fi

echo "==> [3/4] Preparing SBC ($SBC_USER@$SBC_HOST)..."
SSH_TARGET="$SBC_USER@$SBC_HOST"
ssh -o BatchMode=yes -o ConnectTimeout=5 "$SSH_TARGET" '
  set -e
  export DEBIAN_FRONTEND=noninteractive
  if ! dpkg -s pwauth libpam-google-authenticator >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq pwauth libpam-google-authenticator
  fi

  groupadd -f toastadmin
  groupadd -f toastssh
  groupadd -f toastsmb
  id -u toastauth >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -M toastauth

  if [ -f /etc/pam.d/pwauth ] && [ ! -f /etc/pam.d/pwauth.bak.orig ]; then
    cp -a /etc/pam.d/pwauth /etc/pam.d/pwauth.bak.orig
  fi

  mkdir -p /var/lib/toastnms/user-service/users /run/toastnms
  chown -R toastauth:toastauth /var/lib/toastnms/user-service
  chmod 0750 /var/lib/toastnms/user-service /var/lib/toastnms/user-service/users

  for bin in /usr/bin/casaos-user-service /usr/bin/casaos /usr/bin/casaos-app-management /usr/bin/casaos-local-storage; do
    if [ -f "$bin" ] && [ ! -f "${bin}.bak" ]; then
      cp -a "$bin" "${bin}.bak"
    fi
  done
'

if [ -n "$ADMIN_USER" ]; then
  ssh -o BatchMode=yes "$SSH_TARGET" "usermod -aG toastadmin,toastssh '$ADMIN_USER'"
else
  ssh -o BatchMode=yes "$SSH_TARGET" '
    if [ -z "$(getent group toastadmin | cut -d: -f4)" ]; then
      human=$(awk -F: "\$3==1000 {print \$1}" /etc/passwd)
      if [ -n "$human" ]; then
        echo "INFO: UID 1000 user detected ($human). Use /welcome or re-run with ADMIN_USER=$human."
      fi
    fi
  '
fi

echo "==> [4/4] Uploading binaries, units, PAM config, and UI..."
scp -q "$ROOT_DIR/src/user-service/build/sysroot/etc/pam.d/pwauth" "$SSH_TARGET:/etc/pam.d/pwauth"
scp -q "$ROOT_DIR/src/user-service/build/sysroot/etc/casaos/user-service.conf.sample" "$SSH_TARGET:/etc/casaos/user-service.conf"
scp -q "$ROOT_DIR/src/user-service/build/sysroot/usr/lib/systemd/system/toast-authd.service" "$SSH_TARGET:/usr/lib/systemd/system/toast-authd.service"
scp -q "$ROOT_DIR/src/user-service/build/sysroot/usr/lib/systemd/system/casaos-user-service.service" "$SSH_TARGET:/usr/lib/systemd/system/casaos-user-service.service"

scp -q \
  "$BUILD_DIR/toast-authd" \
  "$BUILD_DIR/casaos-user-service" \
  "$BUILD_DIR/casaos" \
  "$BUILD_DIR/casaos-app-management" \
  "$BUILD_DIR/casaos-local-storage" \
  "$SSH_TARGET:/tmp/"

rsync -az --delete "$ROOT_DIR/src/ui/build/sysroot/var/lib/casaos/www/" "$SSH_TARGET:/var/lib/casaos/www/"

ssh -o BatchMode=yes "$SSH_TARGET" '
  set -e
  chmod 0644 /etc/pam.d/pwauth /etc/casaos/user-service.conf
  install -m 0755 /tmp/toast-authd /usr/bin/toast-authd
  install -m 0755 /tmp/casaos-user-service /usr/bin/casaos-user-service
  install -m 0755 /tmp/casaos /usr/bin/casaos
  install -m 0755 /tmp/casaos-app-management /usr/bin/casaos-app-management
  install -m 0755 /tmp/casaos-local-storage /usr/bin/casaos-local-storage
  rm -f /tmp/toast-authd /tmp/casaos-user-service /tmp/casaos /tmp/casaos-app-management /tmp/casaos-local-storage

  if [ -f /etc/systemd/system/casaos-local-storage.service ] && ! grep -q "RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service; then
    sed -i "/^RuntimeDirectory=casaos$/a RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service
  fi

  systemctl daemon-reload
  systemctl enable --now toast-authd.service
  systemctl restart casaos-gateway.service
  sleep 1
  systemctl restart casaos-message-bus.service casaos-user-service.service casaos.service casaos-app-management.service casaos-local-storage.service
  sleep 2

  echo "=== Post-deploy checks ==="
  stat -c "%a %U:%G %n" /run/toastnms/auth.sock /run/toastnms/core.sock /run/toastnms/local-storage.sock
  code_status=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/users/status)
  code_debug=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/sys/debug)
  code_spoof=$(curl -s -o /dev/null -w "%{http_code}" -H "X-Real-IP: 127.0.0.1" http://127.0.0.1/v1/sys/utilization)
  core_url=$(cat /var/run/casaos/casaos.url)
  code_direct_ipc=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" -d "{}" "${core_url}/v1/notify/system_status")
  echo "GET /v1/users/status -> $code_status (expected 200)"
  echo "GET /v1/sys/debug    -> $code_debug (expected 401)"
  echo "GET /v1/sys/utilization (X-Real-IP: 127.0.0.1) -> $code_spoof (expected 401)"
  echo "POST ${core_url}/v1/notify/system_status (direct TCP) -> $code_direct_ipc (expected 401)"
'
