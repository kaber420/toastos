#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 kaber420
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
  echo "Error: este script debe ejecutarse como root." >&2
  exit 1
fi

DOCKER_DIR="/etc/docker"
DOCKER_DAEMON_JSON="${DOCKER_DIR}/daemon.json"
JOURNALD_DIR="/etc/systemd/journald.conf.d"
JOURNALD_CONF="${JOURNALD_DIR}/99-toast-log-limits.conf"

TMP_DOCKER=$(mktemp)
TMP_JOURNALD=$(mktemp)
cleanup() {
  rm -f "${TMP_DOCKER}" "${TMP_JOURNALD}"
}
trap cleanup EXIT

DOCKER_CHANGED=false
JOURNALD_CHANGED=false

echo "[1/2] Configurando límites de logs en Docker (${DOCKER_DAEMON_JSON})..."
mkdir -p "${DOCKER_DIR}"

if [ -f "${DOCKER_DAEMON_JSON}" ] && [ ! -f "${DOCKER_DAEMON_JSON}.bak" ]; then
  cp -a "${DOCKER_DAEMON_JSON}" "${DOCKER_DAEMON_JSON}.bak"
fi

if command -v python3 >/dev/null 2>&1; then
  python3 - "${DOCKER_DAEMON_JSON}" "${TMP_DOCKER}" <<'PY'
import json
import os
import sys

src, dst = sys.argv[1], sys.argv[2]
data = {}
if os.path.exists(src) and os.path.getsize(src) > 0:
    with open(src, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise SystemExit(f"Error: {src} debe contener un objeto JSON.")

data["log-driver"] = "json-file"
log_opts = data.get("log-opts")
if not isinstance(log_opts, dict):
    log_opts = {}
log_opts["max-size"] = "10m"
log_opts["max-file"] = "3"
data["log-opts"] = log_opts

with open(dst, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
elif command -v jq >/dev/null 2>&1; then
  if [ -s "${DOCKER_DAEMON_JSON}" ]; then
    jq '. + {"log-driver": "json-file", "log-opts": ((.["log-opts"] // {}) + {"max-size": "10m", "max-file": "3"})}' "${DOCKER_DAEMON_JSON}" > "${TMP_DOCKER}"
  else
    jq -n '{"log-driver": "json-file", "log-opts": {"max-size": "10m", "max-file": "3"}}' > "${TMP_DOCKER}"
  fi
else
  echo "Error: se requiere python3 o jq para fusionar ${DOCKER_DAEMON_JSON} de forma segura." >&2
  exit 1
fi

if [ ! -f "${DOCKER_DAEMON_JSON}" ] || ! cmp -s "${TMP_DOCKER}" "${DOCKER_DAEMON_JSON}"; then
  install -m 644 "${TMP_DOCKER}" "${DOCKER_DAEMON_JSON}"
  DOCKER_CHANGED=true
  if systemctl is-active --quiet docker; then
    systemctl restart docker
  fi
fi

echo "[2/2] Configurando límites de journald (${JOURNALD_CONF})..."
mkdir -p "${JOURNALD_DIR}"

cat <<'EOF' > "${TMP_JOURNALD}"
[Journal]
SystemMaxUse=100M
MaxRetentionSec=7day
EOF

if [ ! -f "${JOURNALD_CONF}" ] || ! cmp -s "${TMP_JOURNALD}" "${JOURNALD_CONF}"; then
  install -m 644 "${TMP_JOURNALD}" "${JOURNALD_CONF}"
  JOURNALD_CHANGED=true
  if systemctl is-active --quiet systemd-journald; then
    systemctl restart systemd-journald
  fi
  if command -v journalctl >/dev/null 2>&1; then
    journalctl --vacuum-size=100M >/dev/null 2>&1 || true
  fi
fi

echo "Resumen:"
echo "  - Docker daemon.json: $([ "${DOCKER_CHANGED}" = true ] && echo "actualizado (json-file, max-size=10m, max-file=3)" || echo "sin cambios")"
echo "  - journald drop-in:   $([ "${JOURNALD_CHANGED}" = true ] && echo "actualizado (SystemMaxUse=100M, MaxRetentionSec=7day)" || echo "sin cambios")"
