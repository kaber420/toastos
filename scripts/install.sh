#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 kaber420
set -euo pipefail
trap '' HUP

# Puede ser inyectada por scripts/build.sh --release --pubkey-file <archivo>
EMBEDDED_PUBKEY_HEX=""
DEFAULT_BASE_URL="https://github.com/kaber420/toastos/releases/latest/download"

LOCAL_TARBALL=""
BASE_URL="${TOASTOS_BASE_URL:-}"
TARGET_VERSION=""
FORCE_UPDATE=false
DO_BACKUP=false
ADMIN_USER=""
HTTP_PORT="80"
PORT_EXPLICIT=false
PUBKEY_ARG=""
ALLOW_UNSIGNED=false
LOG_FILE=""
SKIP_DEPS=false
SKIP_NM=false
SKIP_LOG_LIMITS=false
ASSUME_YES=false
WORKDIR=""

MIN_RAM_MB=400
MIN_ROOT_MB=2048
MIN_TMP_MB=512

usage() {
  cat <<'EOF'
Uso: sudo ./install.sh [opciones]

Instala o actualiza ToastOS en una SBC o VM Debian/Ubuntu (arm64 / amd64).

Opciones:
  --local <tar.gz>       Instalar o actualizar desde un paquete local
  --base-url <url>       URL base con version.json, SHA256SUMS y toastos-<ver>-linux-<arch>.tar.gz
                         (también lee la variable de entorno TOASTOS_BASE_URL)
  --version <ver>        Forzar versión a descargar (por defecto se lee de version.json)
  --port <puerto>        Puerto HTTP de ToastOS en instalación limpia (por defecto: 80)
  --pubkey <ruta|hex>    Llave pública Ed25519 para verificar version.json.sig y SHA256SUMS.sig
  --allow-unsigned       Permitir continuar sin firma Ed25519 o sin SHA256SUMS en modo desatendido
  --update               Forzar modo actualización (también se autodetecta)
  --backup               Respaldar binarios, PAM y UI en /var/backups/toastnms/ antes de actualizar
  --admin <usuario>      Agregar usuario Linux existente a los grupos toastadmin,toastssh
  --log <archivo>        Duplicar salida a <archivo> y escribir estado final para la UI
  --skip-deps            Omitir instalación de paquetes apt-get
  --skip-nm              Omitir instalación y migración a NetworkManager
  --skip-log-limits      Omitir configuración de límites de logs (Docker + journald)
  -y, --yes              Modo no interactivo (acepta defaults seguros; falla si falta firma salvo --allow-unsigned)
  -h, --help             Mostrar esta ayuda
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --local)
      [[ $# -ge 2 ]] || { echo "Error: --local requiere una ruta" >&2; exit 1; }
      LOCAL_TARBALL="$2"; shift 2 ;;
    --base-url)
      [[ $# -ge 2 ]] || { echo "Error: --base-url requiere una URL" >&2; exit 1; }
      BASE_URL="$2"; shift 2 ;;
    --version)
      [[ $# -ge 2 ]] || { echo "Error: --version requiere una versión" >&2; exit 1; }
      TARGET_VERSION="$2"; shift 2 ;;
    --port)
      [[ $# -ge 2 ]] || { echo "Error: --port requiere un número de puerto" >&2; exit 1; }
      HTTP_PORT="$2"; PORT_EXPLICIT=true; shift 2 ;;
    --pubkey)
      [[ $# -ge 2 ]] || { echo "Error: --pubkey requiere una ruta o llave hex" >&2; exit 1; }
      PUBKEY_ARG="$2"; shift 2 ;;
    --allow-unsigned|--skip-verify)
      ALLOW_UNSIGNED=true; shift ;;
    --update)
      FORCE_UPDATE=true; shift ;;
    --backup)
      DO_BACKUP=true; shift ;;
    --admin)
      [[ $# -ge 2 ]] || { echo "Error: --admin requiere un usuario" >&2; exit 1; }
      ADMIN_USER="$2"; shift 2 ;;
    --log)
      [[ $# -ge 2 ]] || { echo "Error: --log requiere una ruta" >&2; exit 1; }
      LOG_FILE="$2"; shift 2 ;;
    --skip-deps)
      SKIP_DEPS=true; shift ;;
    --skip-nm)
      SKIP_NM=true; shift ;;
    --skip-log-limits)
      SKIP_LOG_LIMITS=true; shift ;;
    -y|--yes)
      ASSUME_YES=true; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "Opción desconocida: $1" >&2
      usage >&2
      exit 1 ;;
  esac
done

# Colores ANSI solo en terminal interactiva sin --log (evita códigos ANSI en logs de la UI)
if [[ -t 1 && -z "$LOG_FILE" && -z "${NO_COLOR:-}" ]]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_DIM='\033[90m'
  C_GREEN='\033[1;32m'
  C_CYAN='\033[1;36m'
  C_YELLOW='\033[1;33m'
  C_RED='\033[1;31m'
else
  C_RESET=''
  C_BOLD=''
  C_DIM=''
  C_GREEN=''
  C_CYAN=''
  C_YELLOW=''
  C_RED=''
fi

HR_LINE="────────────────────────────────────────────────────────────"

ui_ok()   { printf "%b[%b  OK  %b]%b %s\n" "$C_DIM" "$C_GREEN"  "$C_DIM" "$C_RESET" "$1"; }
ui_info() { printf "%b[%b INFO %b]%b %s\n" "$C_DIM" "$C_CYAN"   "$C_DIM" "$C_RESET" "$1"; }
ui_warn() { printf "%b[%b WARN %b]%b %s\n" "$C_DIM" "$C_YELLOW" "$C_DIM" "$C_RESET" "$1" >&2; }
ui_fail() { printf "%b[%b FAIL %b]%b %s\n" "$C_DIM" "$C_RED"    "$C_DIM" "$C_RESET" "$1" >&2; }
ui_step() {
  printf "\n%b%s%b\n" "$C_DIM" "$HR_LINE" "$C_RESET"
  printf "%b[%s]%b %b%s%b\n" "$C_CYAN" "$1" "$C_RESET" "$C_BOLD" "$2" "$C_RESET"
}
ui_kv() {
  printf "  %b%-16s%b %b:%b %s\n" "$C_DIM" "$1" "$C_RESET" "$C_DIM" "$C_RESET" "$2"
}

print_banner() {
  printf "%b" "$C_YELLOW"
  cat <<'EOF'
  _____               _    ___  ____
 |_   _|__   __ _ ___| |_ / _ \/ ___|
   | |/ _ \ / _` / __| __| | | \___ \
   | | (_) | (_| \__ \ |_| |_| |___) |
   |_|\___/ \__,_|___/\__|\___/|____/
EOF
  printf "%b" "$C_RESET"
  printf "  %bInstalador oficial%b  %b(%s | linux/%s)%b\n" "$C_BOLD" "$C_RESET" "$C_DIM" "$MODE" "$ARCH" "$C_RESET"
}

if [[ -n "$LOG_FILE" ]]; then
  mkdir -p "$(dirname "$LOG_FILE")"
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

on_exit() {
  local rc=$?
  printf "%b" "$C_RESET"
  if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
  if [[ -n "$LOG_FILE" ]]; then
    if [[ $rc -eq 0 ]]; then
      echo "ToastOS upgrade successfully"
    else
      echo "ToastOS upgrade failed"
    fi
  fi
  exit "$rc"
}
trap on_exit EXIT
trap 'printf "%b\n" "$C_RESET"; exit 130' INT

is_interactive() {
  [[ "$ASSUME_YES" = false ]] && [[ -t 1 ]] && [[ -r /dev/tty ]]
}

prompt_yes_no() {
  local question="$1"
  local default="${2:-N}"
  local hint="[y/N]"
  [[ "$default" = "Y" ]] && hint="[S/n]"

  if ! is_interactive; then
    [[ "$default" = "Y" ]]
    return $?
  fi

  local reply=""
  while true; do
    printf "%b?%b %s %b%s%b: " "$C_CYAN" "$C_RESET" "$question" "$C_DIM" "$hint" "$C_RESET" > /dev/tty
    IFS= read -r reply < /dev/tty || reply=""
    case "${reply,,}" in
      "")
        [[ "$default" = "Y" ]] && return 0 || return 1 ;;
      s|si|sí|y|yes)
        return 0 ;;
      n|no)
        return 1 ;;
      *)
        printf "  Responde s o n.\n" > /dev/tty ;;
    esac
  done
}

handle_unverified() {
  local reason="$1"
  if [[ "$ALLOW_UNSIGNED" = true ]]; then
    ui_warn "$reason (--allow-unsigned activo)"
    return 0
  fi
  ui_warn "Seguridad: $reason"
  if is_interactive; then
    if prompt_yes_no "¿Deseas continuar SIN verificación completa?" "N"; then
      ui_warn "Continuando sin verificación por confirmación del usuario."
      return 0
    fi
    ui_fail "Instalación cancelada por seguridad."
    exit 1
  fi
  ui_fail "$reason. Usa --allow-unsigned solo en entornos de prueba."
  exit 1
}

hex_to_bin() {
  local hex="$1"
  local out="$2"
  local i
  : > "$out"
  for ((i = 0; i < ${#hex}; i += 2)); do
    printf "\\x${hex:i:2}" >> "$out"
  done
}

TRUSTED_PUBKEYS=()
load_pubkeys() {
  local raw="" line=""
  if [[ -n "$EMBEDDED_PUBKEY_HEX" ]]; then
    IFS=',' read -r -a parts <<< "$EMBEDDED_PUBKEY_HEX"
    for line in "${parts[@]}"; do
      line="$(printf '%s' "$line" | tr -d '[:space:]')"
      [[ -n "$line" ]] && TRUSTED_PUBKEYS+=("$line")
    done
  fi
  if [[ -n "$PUBKEY_ARG" ]]; then
    if [[ -f "$PUBKEY_ARG" ]]; then
      while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(printf '%s' "$line" | tr -d '[:space:]')"
        [[ -z "$line" || "$line" == \#* ]] && continue
        TRUSTED_PUBKEYS+=("$line")
      done < "$PUBKEY_ARG"
    else
      raw="$(printf '%s' "$PUBKEY_ARG" | tr -d '[:space:]')"
      [[ -n "$raw" ]] && TRUSTED_PUBKEYS+=("$raw")
    fi
  fi
  for line in "${TRUSTED_PUBKEYS[@]}"; do
    if [[ ! "$line" =~ ^[0-9a-fA-F]{64}$ ]]; then
      ui_fail "Llave pública Ed25519 inválida (debe ser hex de 64 caracteres)."
      exit 1
    fi
  done
}

# Retorna: 0=válida, 1=firma inválida (manipulada), 2=sin openssl
verify_ed25519_sig() {
  local file="$1"
  local sig_file="$2"
  if ! command -v openssl >/dev/null 2>&1; then
    return 2
  fi
  local sig_hex
  sig_hex="$(tr -d '[:space:]' < "$sig_file")"
  if [[ ! "$sig_hex" =~ ^[0-9a-fA-F]{128}$ ]]; then
    return 1
  fi
  local sig_bin="$WORKDIR/verify.sig.bin"
  local pub_der="$WORKDIR/verify.pub.der"
  local pub_pem="$WORKDIR/verify.pub.pem"
  hex_to_bin "$sig_hex" "$sig_bin"

  local pk=""
  for pk in "${TRUSTED_PUBKEYS[@]}"; do
    hex_to_bin "302a300506032b6570032100${pk}" "$pub_der"
    {
      echo "-----BEGIN PUBLIC KEY-----"
      base64 "$pub_der"
      echo "-----END PUBLIC KEY-----"
    } > "$pub_pem"
    if openssl pkeyutl -verify -pubin -inkey "$pub_pem" -rawin -in "$file" -sigfile "$sig_bin" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

port_in_use_info() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tlnp "sport = :$port" 2>/dev/null | tail -n +2 | head -n 1 || true
  fi
}

detect_network_stack() {
  if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    echo "NetworkManager"
  elif command -v netplan >/dev/null 2>&1 && ls /etc/netplan/*.yaml /etc/netplan/*.yml >/dev/null 2>&1; then
    echo "Netplan + systemd-networkd"
  elif systemctl is-active --quiet systemd-networkd 2>/dev/null; then
    echo "systemd-networkd"
  elif [[ -f /etc/network/interfaces ]]; then
    echo "ifupdown"
  else
    echo "desconocido"
  fi
}

configure_log_limits() {
  local docker_dir="/etc/docker"
  local docker_json="${docker_dir}/daemon.json"
  local journald_dir="/etc/systemd/journald.conf.d"
  local journald_conf="${journald_dir}/99-toast-log-limits.conf"
  local tmp_docker="$WORKDIR/daemon.json.tmp"
  local tmp_journald="$WORKDIR/journald.conf.tmp"

  mkdir -p "$docker_dir" "$journald_dir"
  if [[ -f "$docker_json" && ! -f "${docker_json}.bak" ]]; then
    cp -a "$docker_json" "${docker_json}.bak"
  fi

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$docker_json" "$tmp_docker" <<'PY'
import json, os, sys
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
    if [[ -s "$docker_json" ]]; then
      jq '. + {"log-driver": "json-file", "log-opts": ((.["log-opts"] // {}) + {"max-size": "10m", "max-file": "3"})}' "$docker_json" > "$tmp_docker"
    else
      jq -n '{"log-driver": "json-file", "log-opts": {"max-size": "10m", "max-file": "3"}}' > "$tmp_docker"
    fi
  else
    cat > "$tmp_docker" <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
  fi

  if [[ ! -f "$docker_json" ]] || ! cmp -s "$tmp_docker" "$docker_json"; then
    install -m 0644 "$tmp_docker" "$docker_json"
    if systemctl is-active --quiet docker; then
      systemctl restart docker
    fi
    ui_ok "Límites de logs Docker aplicados (json-file, 10m x 3)"
  fi

  cat > "$tmp_journald" <<'EOF'
[Journal]
SystemMaxUse=100M
MaxRetentionSec=7day
EOF
  if [[ ! -f "$journald_conf" ]] || ! cmp -s "$tmp_journald" "$journald_conf"; then
    install -m 0644 "$tmp_journald" "$journald_conf"
    if systemctl is-active --quiet systemd-journald; then
      systemctl restart systemd-journald
    fi
    journalctl --vacuum-size=100M >/dev/null 2>&1 || true
    ui_ok "Límites de logs journald aplicados (100M / 7d)"
  fi
}

write_nm_unmanaged_conf() {
  mkdir -p /etc/NetworkManager/conf.d
  cat > /etc/NetworkManager/conf.d/99-toast-unmanaged.conf <<'EOF'
[keyfile]
unmanaged-devices=interface-name:docker0;interface-name:br-*;interface-name:veth*;interface-name:zt*;interface-name:wg*
EOF
  chmod 0644 /etc/NetworkManager/conf.d/99-toast-unmanaged.conf
}

migrate_to_networkmanager() {
  ui_step "7/7" "Activando y migrando red a NetworkManager"
  if ! command -v nmcli >/dev/null 2>&1; then
    ui_warn "nmcli no está disponible (¿usaste --skip-deps?); omitiendo migración."
    return 0
  fi

  write_nm_unmanaged_conf

  # En Debian con ifupdown, permitir que NM gestione interfaces declaradas en /etc/network/interfaces
  if [[ -f /etc/NetworkManager/NetworkManager.conf ]] && grep -q '^\[ifupdown\]' /etc/NetworkManager/NetworkManager.conf; then
    sed -i '/^\[ifupdown\]/,/^\[/ s/^managed=false$/managed=true/' /etc/NetworkManager/NetworkManager.conf
  fi

  systemctl enable --now NetworkManager
  systemctl reload NetworkManager >/dev/null 2>&1 || true

  local iface
  iface="$(ip -4 route show default | awk '{print $5}' | head -n 1 || true)"
  if [[ -z "$iface" ]]; then
    iface="$(ip -o link show up | awk -F': ' '$2 != "lo" && $2 !~ /^(docker|br-|veth|zt|wg)/ {print $2; exit}' || true)"
  fi
  if [[ -z "$iface" ]]; then
    ui_warn "No se detectó una interfaz de red principal activa para migrar."
    return 0
  fi

  local netd_file="/etc/systemd/network/05-netbee-${iface}.network"
  local net_mode="dhcp"
  if [[ -f "$netd_file" ]] || grep -Eq "^[[:space:]]*iface[[:space:]]+${iface}[[:space:]]+inet[[:space:]]+static" /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null; then
    net_mode="static"
  fi

  local ip_cidr gw dns
  ip_cidr="$(ip -4 -o addr show dev "$iface" | awk '{print $4}' | head -n 1 || true)"
  gw="$(ip -4 route show default dev "$iface" | awk '{print $3}' | head -n 1 || true)"
  dns=""
  if [[ -f "$netd_file" ]]; then
    dns="$(grep -E '^DNS=' "$netd_file" | cut -d'=' -f2 | paste -sd ',' - || true)"
  fi
  if [[ -z "$dns" && -f /run/systemd/resolve/resolv.conf ]]; then
    dns="$(awk '/^nameserver/ && $2 != "127.0.0.53" {print $2}' /run/systemd/resolve/resolv.conf | paste -sd ',' - || true)"
  fi
  if [[ -z "$dns" && -f /etc/resolv.conf ]]; then
    dns="$(awk '/^nameserver/ && $2 != "127.0.0.53" && $2 != "127.0.0.1" {print $2}' /etc/resolv.conf | paste -sd ',' - || true)"
  fi

  local con_name="toast-${iface}"
  local existing_con has_toast_con
  existing_con="$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v dev="$iface" '$2 == dev {print $1; exit}' || true)"
  has_toast_con="$(nmcli -t -f NAME connection show | grep -Fx "$con_name" || true)"

  if [[ -z "$has_toast_con" && -z "$existing_con" ]]; then
    ui_info "Creando perfil NetworkManager ${con_name} (${net_mode}) sobre ${iface}..."
    if [[ "$net_mode" = "static" && -n "$ip_cidr" ]]; then
      local args=(connection add type ethernet ifname "$iface" con-name "$con_name" autoconnect yes ipv4.method manual ipv4.addresses "$ip_cidr")
      [[ -n "$gw" ]] && args+=(ipv4.gateway "$gw")
      [[ -n "$dns" ]] && args+=(ipv4.dns "$dns")
      nmcli "${args[@]}" >/dev/null
    else
      nmcli connection add type ethernet ifname "$iface" con-name "$con_name" autoconnect yes ipv4.method auto ipv4.dhcp-client-id mac >/dev/null
    fi
  else
    [[ -n "$existing_con" ]] && con_name="$existing_con"
    ui_info "Usando perfil NetworkManager existente: ${con_name}"
  fi

  if command -v netplan >/dev/null 2>&1; then
    mkdir -p /etc/netplan
    cat > /etc/netplan/99-toast-nm.yaml <<'EOF'
network:
  version: 2
  renderer: NetworkManager
EOF
    chmod 0600 /etc/netplan/99-toast-nm.yaml
    netplan generate >/dev/null 2>&1 || true
  fi

  rm -f "$netd_file"
  systemctl disable --now systemd-networkd systemd-networkd.socket >/dev/null 2>&1 || true
  nmcli device set "$iface" managed yes >/dev/null 2>&1 || true
  nmcli connection up "$con_name" >/dev/null 2>&1 || true
  ui_ok "NetworkManager activo sobre ${iface} (${con_name})"
}

print_access_urls() {
  local port="$1"
  local nic ip found=false
  printf "\n%b%s%b\n" "$C_GREEN" "$HR_LINE" "$C_RESET"
  printf "  %bToastOS instalado y en ejecución%b\n" "$C_BOLD" "$C_RESET"
  printf "%b%s%b\n" "$C_DIM" "$HR_LINE" "$C_RESET"
  printf "  Abre tu navegador en alguna de estas direcciones:\n\n"
  for nic in $(ls /sys/class/net/ 2>/dev/null); do
    [[ "$nic" == "lo" || "$nic" == docker* || "$nic" == br-* || "$nic" == veth* ]] && continue
    ip="$(ip -4 -o addr show dev "$nic" 2>/dev/null | awk '{print $4}' | cut -d'/' -f1 | head -n 1 || true)"
    [[ -z "$ip" ]] && continue
    found=true
    if [[ "$port" = "80" ]]; then
      printf "    %b•%b %bhttp://%s%b  %b(%s)%b\n" "$C_GREEN" "$C_RESET" "$C_BOLD" "$ip" "$C_RESET" "$C_DIM" "$nic" "$C_RESET"
    else
      printf "    %b•%b %bhttp://%s:%s%b  %b(%s)%b\n" "$C_GREEN" "$C_RESET" "$C_BOLD" "$ip" "$port" "$C_RESET" "$C_DIM" "$nic" "$C_RESET"
    fi
  done
  if [[ "$found" = false ]]; then
    if [[ "$port" = "80" ]]; then
      printf "    %b•%b %bhttp://127.0.0.1%b\n" "$C_GREEN" "$C_RESET" "$C_BOLD" "$C_RESET"
    else
      printf "    %b•%b %bhttp://127.0.0.1:%s%b\n" "$C_GREEN" "$C_RESET" "$C_BOLD" "$port" "$C_RESET"
    fi
  fi
  printf "\n%b%s%b\n" "$C_GREEN" "$HR_LINE" "$C_RESET"
}

# =============================================================================
# PREFLIGHT CHECKS (fail-fast antes de tocar el sistema)
# =============================================================================
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  ui_fail "Este script debe ejecutarse como root (sudo)."
  exit 1
fi

if [[ ! -d /run/systemd/system ]]; then
  ui_fail "Se requiere un sistema con systemd activo."
  exit 1
fi

if [[ -n "$LOCAL_TARBALL" && -n "$BASE_URL" ]]; then
  ui_fail "No se pueden combinar --local y --base-url."
  exit 1
fi

if [[ -z "$LOCAL_TARBALL" && -z "$BASE_URL" ]]; then
  BASE_URL="$DEFAULT_BASE_URL"
fi

if [[ ! "$HTTP_PORT" =~ ^[0-9]+$ ]] || (( HTTP_PORT < 1 || HTTP_PORT > 65535 )); then
  ui_fail "Puerto HTTP inválido: $HTTP_PORT"
  exit 1
fi

case "$(uname -m)" in
  aarch64|arm64) ARCH="arm64" ;;
  x86_64|amd64)  ARCH="amd64" ;;
  *)
    ui_fail "Arquitectura no soportada: $(uname -m)"
    exit 1 ;;
esac

if [[ "$SKIP_DEPS" = false ]] && ! command -v apt-get >/dev/null 2>&1; then
  ui_fail "Se requiere un sistema Debian/Ubuntu con apt-get (o usa --skip-deps)."
  exit 1
fi

if [[ -n "$ADMIN_USER" ]] && ! id -u "$ADMIN_USER" >/dev/null 2>&1; then
  ui_fail "El usuario Linux '$ADMIN_USER' (--admin) no existe."
  exit 1
fi

load_pubkeys

if [[ -x /usr/bin/casaos-gateway && -x /usr/bin/casaos ]] || [[ "$FORCE_UPDATE" = true ]]; then
  MODE="update"
  if [[ "$PORT_EXPLICIT" = false && -f /etc/casaos/gateway.ini ]]; then
    existing_port="$(awk -F= '/^[[:space:]]*port[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' /etc/casaos/gateway.ini || true)"
    [[ -n "$existing_port" ]] && HTTP_PORT="$existing_port"
  fi
else
  MODE="clean"
fi

print_banner

# Memoria y disco
ram_mb="$(LC_ALL=C free -m | awk '/Mem:/ {print $2}' || echo 0)"
root_mb="$(LC_ALL=C df -Pm / | awk 'NR==2 {print $4}' || echo 0)"
tmp_mb="$(LC_ALL=C df -Pm /tmp | awk 'NR==2 {print $4}' || echo 0)"

if (( ram_mb > 0 && ram_mb < MIN_RAM_MB )); then
  ui_warn "Memoria RAM baja: ${ram_mb}MB (mínimo recomendado: ${MIN_RAM_MB}MB)."
  if ! prompt_yes_no "¿Continuar con poca RAM?" "N"; then exit 1; fi
fi
if (( root_mb > 0 && root_mb < MIN_ROOT_MB )); then
  ui_warn "Espacio libre bajo en /: ${root_mb}MB (recomendado: ${MIN_ROOT_MB}MB)."
  if ! prompt_yes_no "¿Continuar con poco espacio en /?" "N"; then exit 1; fi
fi
if (( tmp_mb > 0 && tmp_mb < MIN_TMP_MB )); then
  ui_warn "Espacio libre bajo en /tmp: ${tmp_mb}MB (recomendado: ${MIN_TMP_MB}MB)."
  if ! prompt_yes_no "¿Continuar con poco espacio en /tmp?" "N"; then exit 1; fi
fi

# Puerto ocupado en instalación limpia
if [[ "$MODE" = "clean" ]]; then
  port_conflict="$(port_in_use_info "$HTTP_PORT")"
  if [[ -n "$port_conflict" ]]; then
    ui_warn "El puerto ${HTTP_PORT} ya está en uso:"
    printf "         %b%s%b\n" "$C_DIM" "$port_conflict" "$C_RESET" >&2
    if is_interactive; then
      printf "%b?%b Ingresa otro puerto HTTP para ToastOS %b(Enter para cancelar)%b: " "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" > /dev/tty
      IFS= read -r new_port < /dev/tty || new_port=""
      if [[ -z "$new_port" ]]; then
        ui_info "Instalación cancelada."
        exit 1
      fi
      if [[ ! "$new_port" =~ ^[0-9]+$ ]] || (( new_port < 1 || new_port > 65535 )); then
        ui_fail "Puerto inválido: $new_port"
        exit 1
      fi
      if [[ -n "$(port_in_use_info "$new_port")" ]]; then
        ui_fail "El puerto $new_port también está en uso."
        exit 1
      fi
      HTTP_PORT="$new_port"
      PORT_EXPLICIT=true
    else
      ui_fail "Puerto ${HTTP_PORT} ocupado. Libéralo o usa --port <puerto>."
      exit 1
    fi
  fi
fi

# Detección de NetworkManager
NET_STACK="$(detect_network_stack)"
WILL_MIGRATE_NM=false
if [[ "$SKIP_NM" = false && "$NET_STACK" != "NetworkManager" ]]; then
  WILL_MIGRATE_NM=true
fi

# Cuadro de resumen previo
printf "\n%b%s%b\n" "$C_DIM" "$HR_LINE" "$C_RESET"
ui_kv "Fuente" "${LOCAL_TARBALL:-$BASE_URL}"
ui_kv "Puerto HTTP" "${HTTP_PORT}"
ui_kv "Gestor de red" "${NET_STACK}"
if [[ "$SKIP_NM" = true ]]; then
  ui_kv "NetworkManager" "omitido (--skip-nm)"
elif [[ "$WILL_MIGRATE_NM" = true ]]; then
  ui_kv "NetworkManager" "se instalará y migrará al final (microcorte SSH posible)"
else
  ui_kv "NetworkManager" "activo (solo 99-toast-unmanaged.conf)"
fi
ui_kv "Límites de logs" "$([[ "$SKIP_LOG_LIMITS" = false ]] && echo "Docker 10m×3 + journald 100M/7d" || echo "omitido (--skip-log-limits)")"
ui_kv "Verificación" "$([[ "$ALLOW_UNSIGNED" = true ]] && echo "permisiva (--allow-unsigned)" || echo "estricta (SHA256 + Ed25519)")"
[[ -n "$ADMIN_USER" ]] && ui_kv "Usuario admin" "${ADMIN_USER}"
printf "%b%s%b\n" "$C_DIM" "$HR_LINE" "$C_RESET"

if is_interactive; then
  if [[ "$WILL_MIGRATE_NM" = true ]]; then
    if ! prompt_yes_no "ToastOS requiere NetworkManager. ¿Migrar la red al finalizar la instalación?" "Y"; then
      WILL_MIGRATE_NM=false
      SKIP_NM=true
      ui_info "Migración a NetworkManager omitida; la gestión de red en la UI requerirá NM."
    fi
  fi
  if ! prompt_yes_no "¿Continuar con la instalación?" "Y"; then
    ui_info "Instalación cancelada por el usuario."
    exit 0
  fi
fi

REQUIRED_BINS=(
  casaos-gateway
  casaos-message-bus
  toast-authd
  casaos-user-service
  casaos
  casaos-app-management
  casaos-local-storage
)
CLI_BINS=(
  toast-updater
)
REQUIRED_SYSTEMD=(
  casaos-gateway.service
  casaos-message-bus.service
  toast-authd.service
  casaos-user-service.service
  casaos.service
  casaos-app-management.service
  casaos-local-storage.service
)
REQUIRED_ETC=(
  gateway.ini
  message-bus.conf
  user-service.conf
  casaos.conf
  app-management.conf
  local-storage.conf
)

WORKDIR="$(mktemp -d /tmp/toastos-install.XXXXXX)"
TARBALL_PATH=""
SUMS_PATH=""
SUMS_SIG_PATH=""

# =============================================================================
# [1/7] OBTENCIÓN Y VERIFICACIÓN CRIPTOGRÁFICA (fail-closed)
# =============================================================================
ui_step "1/7" "Obteniendo y verificando paquete"

if [[ -n "$LOCAL_TARBALL" ]]; then
  if [[ ! -f "$LOCAL_TARBALL" ]]; then
    ui_fail "No existe el archivo $LOCAL_TARBALL"
    exit 1
  fi
  TARBALL_PATH="$LOCAL_TARBALL"
  ui_info "Paquete local: $(basename "$LOCAL_TARBALL")"
  local_dir="$(cd "$(dirname "$LOCAL_TARBALL")" && pwd)"
  [[ -f "$local_dir/SHA256SUMS" ]] && SUMS_PATH="$local_dir/SHA256SUMS"
  [[ -f "$local_dir/SHA256SUMS.sig" ]] && SUMS_SIG_PATH="$local_dir/SHA256SUMS.sig"
else
  BASE_URL="${BASE_URL%/}"
  command -v curl >/dev/null 2>&1 || { ui_fail "curl es requerido para descargar artefactos."; exit 1; }

  if [[ -z "$TARGET_VERSION" ]]; then
    ui_info "Consultando versión en $BASE_URL/version.json..."
    curl -fsSL "$BASE_URL/version.json" -o "$WORKDIR/version.json"
    if curl -fsSL "$BASE_URL/version.json.sig" -o "$WORKDIR/version.json.sig" 2>/dev/null; then
      if [[ ${#TRUSTED_PUBKEYS[@]} -gt 0 ]]; then
        rc=0
        verify_ed25519_sig "$WORKDIR/version.json" "$WORKDIR/version.json.sig" || rc=$?
        if [[ $rc -eq 0 ]]; then
          ui_ok "Firma Ed25519 verificada (version.json)"
        elif [[ $rc -eq 1 ]]; then
          ui_fail "Firma Ed25519 INVÁLIDA para version.json."
          exit 1
        else
          handle_unverified "openssl no está instalado para verificar version.json.sig"
        fi
      else
        handle_unverified "no hay llave pública Ed25519 configurada para verificar version.json.sig"
      fi
    else
      handle_unverified "version.json.sig no disponible en $BASE_URL"
    fi

    TARGET_VERSION="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$WORKDIR/version.json" | head -n 1)"
    if [[ -z "$TARGET_VERSION" ]]; then
      ui_fail "No se pudo obtener la versión desde $BASE_URL/version.json"
      exit 1
    fi
  fi

  TARBALL_NAME="toastos-${TARGET_VERSION}-linux-${ARCH}.tar.gz"
  TARBALL_PATH="$WORKDIR/$TARBALL_NAME"
  ui_info "Descargando $TARBALL_NAME..."
  curl -fsSL "$BASE_URL/$TARBALL_NAME" -o "$TARBALL_PATH"

  if curl -fsSL "$BASE_URL/SHA256SUMS" -o "$WORKDIR/SHA256SUMS" 2>/dev/null; then
    SUMS_PATH="$WORKDIR/SHA256SUMS"
  fi
  if curl -fsSL "$BASE_URL/SHA256SUMS.sig" -o "$WORKDIR/SHA256SUMS.sig" 2>/dev/null; then
    SUMS_SIG_PATH="$WORKDIR/SHA256SUMS.sig"
  fi
fi

if [[ -n "$SUMS_PATH" ]]; then
  if [[ -n "$SUMS_SIG_PATH" ]]; then
    if [[ ${#TRUSTED_PUBKEYS[@]} -gt 0 ]]; then
      rc=0
      verify_ed25519_sig "$SUMS_PATH" "$SUMS_SIG_PATH" || rc=$?
      if [[ $rc -eq 0 ]]; then
        ui_ok "Firma Ed25519 verificada (SHA256SUMS)"
      elif [[ $rc -eq 1 ]]; then
        ui_fail "Firma Ed25519 INVÁLIDA para SHA256SUMS."
        exit 1
      else
        handle_unverified "openssl no está instalado para verificar SHA256SUMS.sig"
      fi
    else
      handle_unverified "no hay llave pública Ed25519 configurada para verificar SHA256SUMS.sig"
    fi
  else
    handle_unverified "SHA256SUMS.sig no disponible"
  fi

  tar_base="$(basename "$TARBALL_PATH")"
  expected_line="$(awk -v target="$tar_base" '{name=$2; sub(/^\.\//,"",name); sub(/^\*/,"",name); if (name==target) {print $0; exit}}' "$SUMS_PATH")"
  if [[ -n "$expected_line" ]]; then
    expected_hash="$(printf '%s\n' "$expected_line" | awk '{print tolower($1)}')"
    actual_hash="$(sha256sum "$TARBALL_PATH" | awk '{print tolower($1)}')"
    if [[ "$expected_hash" != "$actual_hash" ]]; then
      ui_fail "Checksum SHA256 INVÁLIDO para $tar_base (esperado $expected_hash, obtenido $actual_hash)"
      exit 1
    fi
    ui_ok "SHA256 verificado ($tar_base)"
  else
    handle_unverified "no se encontró entrada para $tar_base en SHA256SUMS"
  fi
else
  handle_unverified "SHA256SUMS no disponible"
fi

# =============================================================================
# [2/7] EXTRACCIÓN Y VALIDACIÓN DE ARTEFACTOS
# =============================================================================
ui_step "2/7" "Extrayendo y validando artefactos"
EXTRACT_DIR="$WORKDIR/extract"
mkdir -p "$EXTRACT_DIR"
tar -xzf "$TARBALL_PATH" -C "$EXTRACT_DIR"

PKG_ROOT="$EXTRACT_DIR"
if [[ ! -d "$PKG_ROOT/bin" ]]; then
  first_dir="$(find "$EXTRACT_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
  if [[ -n "$first_dir" && -d "$first_dir/bin" ]]; then
    PKG_ROOT="$first_dir"
  fi
fi

missing=0
for b in "${REQUIRED_BINS[@]}"; do
  if [[ ! -f "$PKG_ROOT/bin/$b" ]]; then
    ui_fail "Falta binario: bin/$b"
    missing=1
  fi
done
for u in "${REQUIRED_SYSTEMD[@]}"; do
  if [[ ! -f "$PKG_ROOT/systemd/$u" ]]; then
    ui_fail "Falta unidad systemd: systemd/$u"
    missing=1
  fi
done
for c in "${REQUIRED_ETC[@]}"; do
  if [[ ! -f "$PKG_ROOT/etc/casaos/$c" ]]; then
    ui_fail "Falta config: etc/casaos/$c"
    missing=1
  fi
done
if [[ ! -f "$PKG_ROOT/etc/pam.d/pwauth" ]]; then
  ui_fail "Falta config PAM: etc/pam.d/pwauth"
  missing=1
fi
if [[ ! -f "$PKG_ROOT/www/index.html" ]]; then
  ui_fail "Falta UI: www/index.html"
  missing=1
fi
if [[ "$missing" -ne 0 ]]; then
  ui_fail "El paquete está incompleto."
  exit 1
fi
ui_ok "Artefactos del paquete completos"

# =============================================================================
# [3/7] DEPENDENCIAS, LÍMITES DE LOGS Y DIRECTORIOS
# =============================================================================
ui_step "3/7" "Preparando dependencias, límites de logs y directorios"
if [[ "$SKIP_DEPS" = false ]]; then
  export DEBIAN_FRONTEND=noninteractive
  pkgs=()
  command -v docker >/dev/null 2>&1   || pkgs+=(docker.io)
  dpkg -s pwauth >/dev/null 2>&1     || pkgs+=(pwauth)
  dpkg -s libpam-google-authenticator >/dev/null 2>&1 || pkgs+=(libpam-google-authenticator)
  command -v nft >/dev/null 2>&1      || pkgs+=(nftables)
  dpkg -s samba >/dev/null 2>&1      || pkgs+=(samba)
  command -v smartctl >/dev/null 2>&1 || pkgs+=(smartmontools)
  command -v parted >/dev/null 2>&1   || pkgs+=(parted)
  command -v curl >/dev/null 2>&1     || pkgs+=(curl)
  command -v rsync >/dev/null 2>&1    || pkgs+=(rsync)
  command -v openssl >/dev/null 2>&1  || pkgs+=(openssl)
  command -v ss >/dev/null 2>&1       || pkgs+=(iproute2)
  if ! command -v python3 >/dev/null 2>&1 && ! command -v jq >/dev/null 2>&1; then
    pkgs+=(jq)
  fi
  if [[ "$SKIP_NM" = false ]] && ! command -v nmcli >/dev/null 2>&1; then
    pkgs+=(network-manager)
  fi

  if [[ ${#pkgs[@]} -gt 0 ]]; then
    ui_info "Instalando paquetes: ${pkgs[*]}"
    printf "%b" "$C_DIM"
    apt-get update -qq
    apt-get install -y -qq "${pkgs[@]}"
    printf "%b" "$C_RESET"
    ui_ok "Dependencias instaladas"
  else
    ui_ok "Dependencias ya presentes"
  fi
fi

if [[ "$MODE" = "clean" && ! -f /etc/samba/smb.toast.conf ]]; then
  systemctl disable --now smbd nmbd >/dev/null 2>&1 || true
fi
systemctl enable --now docker >/dev/null 2>&1 || true

if [[ "$SKIP_LOG_LIMITS" = false ]]; then
  configure_log_limits
fi

if [[ "$SKIP_NM" = false ]]; then
  write_nm_unmanaged_conf
  if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    systemctl reload NetworkManager >/dev/null 2>&1 || true
  fi
fi

groupadd -f toastadmin
groupadd -f toastssh
groupadd -f toastsmb
id -u toastauth >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -M toastauth

mkdir -p \
  /etc/casaos \
  /var/lib/casaos/www \
  /var/lib/casaos/db \
  /var/lib/casaos/conf \
  /var/lib/casaos/apps \
  /var/lib/casaos/appstore \
  /var/run/casaos \
  /var/log/casaos \
  /usr/share/casaos/shell \
  /var/lib/toastnms/user-service/users \
  /run/toastnms

chown -R toastauth:toastauth /var/lib/toastnms/user-service
chmod 0750 /var/lib/toastnms/user-service /var/lib/toastnms/user-service/users

if [[ "$DO_BACKUP" = true ]]; then
  BACKUP_DIR="/var/backups/toastnms/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR"
  for b in "${REQUIRED_BINS[@]}"; do
    if [[ -f "/usr/bin/$b" ]]; then
      mkdir -p "$BACKUP_DIR/bin"
      cp -a "/usr/bin/$b" "$BACKUP_DIR/bin/$b"
    fi
  done
  if [[ -f /etc/pam.d/pwauth ]]; then
    mkdir -p "$BACKUP_DIR/etc/pam.d"
    cp -a /etc/pam.d/pwauth "$BACKUP_DIR/etc/pam.d/pwauth"
  fi
  if [[ -f /var/lib/casaos/www/index.html ]]; then
    tar -czf "$BACKUP_DIR/www.tar.gz" -C /var/lib/casaos www
  fi
  ui_ok "Respaldo creado en $BACKUP_DIR"
fi

# =============================================================================
# [4/7] INSTALACIÓN DE BINARIOS, UNIDADES, CONFIGS Y UI
# =============================================================================
ui_step "4/7" "Instalando binarios, unidades, configuraciones y UI"
for b in "${REQUIRED_BINS[@]}"; do
  install -m 0755 "$PKG_ROOT/bin/$b" "/usr/bin/$b"
done

for cb in "${CLI_BINS[@]}"; do
  if [[ -f "$PKG_ROOT/bin/$cb" ]]; then
    install -m 0755 "$PKG_ROOT/bin/$cb" "/usr/bin/$cb"
  fi
done

for u in "${REQUIRED_SYSTEMD[@]}"; do
  install -m 0644 "$PKG_ROOT/systemd/$u" "/usr/lib/systemd/system/$u"
done

for cfg in "$PKG_ROOT/etc/casaos/"*; do
  name="$(basename "$cfg")"
  if [[ ! -f "/etc/casaos/$name" ]]; then
    install -m 0644 "$cfg" "/etc/casaos/$name"
  fi
done

# En instalación limpia, aplicar puerto personalizado y UpdateBaseUrl si corresponde
if [[ "$MODE" = "clean" ]]; then
  if [[ "$HTTP_PORT" != "80" ]] && [[ -f /etc/casaos/gateway.ini ]]; then
    sed -i "s/^[[:space:]]*port[[:space:]]*=.*/port=${HTTP_PORT}/" /etc/casaos/gateway.ini
  fi
  if [[ -n "$BASE_URL" ]] && [[ -f /etc/casaos/casaos.conf ]]; then
    sed -i "s|^[[:space:]]*UpdateBaseUrl[[:space:]]*=.*|UpdateBaseUrl = ${BASE_URL}|" /etc/casaos/casaos.conf
  fi
fi

install -m 0644 "$PKG_ROOT/etc/pam.d/pwauth" /etc/pam.d/pwauth

if [[ -d "$PKG_ROOT/shell" ]]; then
  cp -af "$PKG_ROOT/shell/." /usr/share/casaos/shell/
  chmod +x /usr/share/casaos/shell/*.sh 2>/dev/null || true
fi

if command -v rsync >/dev/null 2>&1; then
  rsync -a --delete "$PKG_ROOT/www/" /var/lib/casaos/www/
else
  rm -rf /var/lib/casaos/www/*
  cp -a "$PKG_ROOT/www/." /var/lib/casaos/www/
fi

if [[ -f /etc/systemd/system/casaos-local-storage.service ]] && ! grep -q "RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service; then
  sed -i "/^RuntimeDirectory=casaos$/a RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service
fi

if [[ -n "$ADMIN_USER" ]]; then
  usermod -aG toastadmin,toastssh "$ADMIN_USER"
fi
ui_ok "Binarios, unidades systemd y UI instalados"

# =============================================================================
# [5/7] ARRANQUE DE SERVICIOS
# =============================================================================
ui_step "5/7" "Habilitando y reiniciando servicios"
systemctl daemon-reload
systemctl enable "${REQUIRED_SYSTEMD[@]}" >/dev/null 2>&1
systemctl restart toast-authd.service
systemctl restart casaos-gateway.service
sleep 1
systemctl restart casaos-message-bus.service casaos-user-service.service casaos.service casaos-app-management.service casaos-local-storage.service
sleep 2
ui_ok "Servicios reiniciados"

# =============================================================================
# [6/7] VERIFICACIÓN DE SERVICIOS Y API
# =============================================================================
ui_step "6/7" "Verificando servicios y API"
failed=0
for b in "${REQUIRED_BINS[@]}"; do
  svc="${b}.service"
  if systemctl is-active --quiet "$svc"; then
    ui_ok "$svc"
  else
    ui_fail "$svc"
    journalctl -u "$svc" -n 20 --no-pager || true
    failed=1
  fi
done

for sock in /run/toastnms/auth.sock /run/toastnms/core.sock /run/toastnms/local-storage.sock; do
  if [[ -S "$sock" ]]; then
    ui_ok "Socket $(stat -c "%a %U:%G %n" "$sock")"
  else
    ui_warn "Socket no encontrado: $sock"
  fi
done

code_status="$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${HTTP_PORT}/v1/users/status" || echo 000)"
code_debug="$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${HTTP_PORT}/v1/sys/debug" || echo 000)"
ui_info "GET /v1/users/status -> ${code_status} (esperado 200)"
ui_info "GET /v1/sys/debug    -> ${code_debug} (esperado 401)"

if [[ "$failed" -ne 0 ]]; then
  ui_fail "Uno o más servicios no quedaron activos."
  exit 1
fi

# =============================================================================
# [7/7] TRASPASO DE RED A NETWORKMANAGER (al final para no afectar la instalación)
# =============================================================================
if [[ "$WILL_MIGRATE_NM" = true && "$SKIP_NM" = false ]]; then
  migrate_to_networkmanager
fi

print_access_urls "$HTTP_PORT"
