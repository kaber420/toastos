#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 kaber420
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
  echo "Error: este script debe ejecutarse como root." >&2
  exit 1
fi

if ! command -v nmcli >/dev/null 2>&1; then
  echo "[1/6] Instalando network-manager..."
  DEBIAN_FRONTEND=noninteractive apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y network-manager
else
  echo "[1/6] network-manager ya está instalado."
fi

echo "[2/6] Configurando interfaces no gestionadas (Docker, ZeroTier, WireGuard)..."
mkdir -p /etc/NetworkManager/conf.d
cat <<'EOF' > /etc/NetworkManager/conf.d/99-toast-unmanaged.conf
[keyfile]
unmanaged-devices=interface-name:docker0;interface-name:br-*;interface-name:veth*;interface-name:zt*;interface-name:wg*
EOF
chmod 644 /etc/NetworkManager/conf.d/99-toast-unmanaged.conf

echo "[3/6] Habilitando NetworkManager..."
systemctl enable --now NetworkManager
systemctl reload NetworkManager >/dev/null 2>&1 || true

IFACE=$(ip -4 route show default | awk '{print $5}' | head -n1 || true)
if [ -z "${IFACE}" ]; then
  IFACE=$(ip -o link show up | awk -F': ' '$2 != "lo" && $2 !~ /^(docker|br-|veth|zt|wg)/ {print $2; exit}' || true)
fi

if [ -z "${IFACE}" ]; then
  echo "Error: no se detectó una interfaz de red principal activa." >&2
  exit 1
fi

echo "[4/6] Capturando configuración actual de ${IFACE}..."
NETD_FILE="/etc/systemd/network/05-netbee-${IFACE}.network"
MODE="dhcp"
if [ -f "${NETD_FILE}" ]; then
  MODE="static"
fi

IP_CIDR=$(ip -4 -o addr show dev "${IFACE}" | awk '{print $4}' | head -n1 || true)
GW=$(ip -4 route show default dev "${IFACE}" | awk '{print $3}' | head -n1 || true)
DNS=""
if [ -f "${NETD_FILE}" ]; then
  DNS=$(grep -E '^DNS=' "${NETD_FILE}" | cut -d'=' -f2 | paste -sd ',' - || true)
fi
if [ -z "${DNS}" ] && [ -f /run/systemd/resolve/resolv.conf ]; then
  DNS=$(awk '/^nameserver/ && $2 != "127.0.0.53" {print $2}' /run/systemd/resolve/resolv.conf | paste -sd ',' - || true)
fi

CON_NAME="toast-${IFACE}"
EXISTING_CON=$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v dev="${IFACE}" '$2 == dev {print $1; exit}' || true)
HAS_TOAST_CON=$(nmcli -t -f NAME connection show | grep -Fx "${CON_NAME}" || true)

if [ -z "${HAS_TOAST_CON}" ] && [ -z "${EXISTING_CON}" ]; then
  echo "[5/6] Creando perfil NetworkManager ${CON_NAME} (${MODE})..."
  if [ "${MODE}" = "static" ] && [ -n "${IP_CIDR}" ]; then
    ARGS=(connection add type ethernet ifname "${IFACE}" con-name "${CON_NAME}" autoconnect yes ipv4.method manual ipv4.addresses "${IP_CIDR}")
    if [ -n "${GW}" ]; then
      ARGS+=(ipv4.gateway "${GW}")
    fi
    if [ -n "${DNS}" ]; then
      ARGS+=(ipv4.dns "${DNS}")
    fi
    nmcli "${ARGS[@]}"
  else
    nmcli connection add type ethernet ifname "${IFACE}" con-name "${CON_NAME}" autoconnect yes ipv4.method auto ipv4.dhcp-client-id mac
  fi
else
  echo "[5/6] Perfil de red ya existente (${EXISTING_CON:-${CON_NAME}})."
  if [ -n "${EXISTING_CON}" ]; then
    CON_NAME="${EXISTING_CON}"
  fi
fi

echo "[6/6] Configurando Netplan con renderer NetworkManager y completando traspaso..."
mkdir -p /etc/netplan
cat <<'EOF' > /etc/netplan/99-toast-nm.yaml
network:
  version: 2
  renderer: NetworkManager
EOF
chmod 600 /etc/netplan/99-toast-nm.yaml
netplan generate

rm -f "${NETD_FILE}"
systemctl disable --now systemd-networkd systemd-networkd.socket >/dev/null 2>&1 || true
nmcli device set "${IFACE}" managed yes >/dev/null 2>&1 || true
nmcli connection up "${CON_NAME}"

echo "Migración a NetworkManager completada sobre ${IFACE} (${CON_NAME})."
