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
DEFAULT_SBC_HOST="${SBC_HOST:-192.168.1.100}"

serve_usage() {
  cat <<'EOF'
Uso: ./scripts/deploy.sh serve [opciones]

Inicia un servidor HTTP local para probar install.sh en la LAN.

Opciones:
  --port <puerto>      Puerto HTTP (por defecto: 8080)
  --bind <ip>          Interfaz/IP de escucha (por defecto: 0.0.0.0)
  --dir <dir>          Directorio con artefactos (por defecto: dist/release)
  -h, --help           Mostrar esta ayuda
EOF
}

run_serve() {
  local serve_port="8080"
  local serve_bind="0.0.0.0"
  local serve_dir="$ROOT_DIR/dist/release"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)
        [[ $# -ge 2 ]] || { echo "Error: --port requiere un valor" >&2; exit 1; }
        serve_port="$2"; shift 2 ;;
      --bind)
        [[ $# -ge 2 ]] || { echo "Error: --bind requiere una IP" >&2; exit 1; }
        serve_bind="$2"; shift 2 ;;
      --dir)
        [[ $# -ge 2 ]] || { echo "Error: --dir requiere un directorio" >&2; exit 1; }
        serve_dir="$2"; shift 2 ;;
      -h|--help)
        serve_usage; exit 0 ;;
      *)
        echo "Opción desconocida para serve: $1" >&2
        serve_usage >&2
        exit 1 ;;
    esac
  done

  if ! [[ "$serve_port" =~ ^[0-9]+$ ]] || (( serve_port < 1 || serve_port > 65535 )); then
    echo "Error: puerto inválido '$serve_port' (usa un número entre 1 y 65535)." >&2
    exit 1
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 es requerido para ejecutar el servidor HTTP local." >&2
    exit 1
  fi

  local missing=0
  local -a tarballs=()
  shopt -s nullglob
  tarballs=("$serve_dir"/toastos-*.tar.gz)
  shopt -u nullglob

  if [[ ! -f "$serve_dir/install.sh" ]]; then
    echo "  FALTA: $serve_dir/install.sh" >&2
    missing=1
  fi
  if [[ ! -f "$serve_dir/version.json" ]]; then
    echo "  FALTA: $serve_dir/version.json" >&2
    missing=1
  fi
  if [[ "${#tarballs[@]}" -eq 0 ]]; then
    echo "  FALTA: $serve_dir/toastos-*.tar.gz" >&2
    missing=1
  fi
  if [[ "$missing" -ne 0 ]]; then
    echo "Error: artefactos de release incompletos en $serve_dir." >&2
    echo "Ejecuta primero: ./scripts/build.sh --arch all --release" >&2
    exit 1
  fi

  local lan_ip=""
  if [[ "$serve_bind" != "0.0.0.0" && "$serve_bind" != "::" ]]; then
    lan_ip="$serve_bind"
  else
    lan_ip="$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)"
    if [[ -z "$lan_ip" ]]; then
      lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    lan_ip="${lan_ip:-<IP_DE_TU_PC>}"
  fi

  local base_url="http://${lan_ip}:${serve_port}"
  echo "------------------------------------------------------------"
  echo "  ToastOS LAN HTTP server (solo pruebas locales)"
  echo "  Directorio : $serve_dir"
  echo "  Escuchando : http://${serve_bind}:${serve_port}"
  echo "  URL LAN    : $base_url"
  echo "  Paquetes   :"
  local tb
  for tb in "${tarballs[@]}"; do
    echo "    - $(basename "$tb")"
  done
  echo ""
  echo "  Instalación limpia en SBC / VM:"
  echo "    curl -fsSL ${base_url}/install.sh | sudo bash -s -- --base-url ${base_url}"
  echo ""
  echo "  Actualización con respaldo en SBC / VM:"
  echo "    curl -fsSL ${base_url}/install.sh | sudo bash -s -- --base-url ${base_url} --update --backup"
  echo ""
  echo "  Presiona Ctrl+C para detener el servidor."
  echo "------------------------------------------------------------"

  exec python3 -m http.server "$serve_port" --bind "$serve_bind" --directory "$serve_dir"
}

if [[ "${1:-}" = "serve" ]]; then
  shift
  run_serve "$@"
fi

DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist/arm64}"
HOST=""
SSH_USER=""
ADMIN_USER=""
SKIP_UI=false
ONLY_UI=false
ONLY_RAW=""
DO_BACKUP=false
IS_PARTIAL=false
DEPLOY_UI=true
SELECTED_BINS=()
SKIP_LOG_LIMITS=false
SKIP_NM=false
WITH_LOG_LIMITS=false
WITH_NM=false
AUTO_YES=false

usage() {
  cat <<EOF
Uso: ./scripts/deploy.sh [opciones]
     ./scripts/deploy.sh serve [--port 8080] [--bind 0.0.0.0] [--dir dist/release]

Despliega artefactos ya compilados desde dist/arm64/ hacia una SBC por SSH.
En terminal interactiva pide IP y usuario SSH con opción de editar antes de conectar.
En actualizaciones permite elegir despliegue completo, solo UI o componentes específicos.
NetworkManager y límites de logs se aplican automáticamente si faltan (en despliegue completo).

Opciones:
  --host <ip>          IP o hostname de la SBC (por defecto: ${DEFAULT_SBC_HOST})
  --user <usuario>     Usuario SSH (por defecto: root)
  --dist <dir>         Directorio de artefactos (por defecto: dist/arm64)
  --admin <usuario>    Usuario Linux a agregar a toastadmin,toastssh
  --only-ui            Subir únicamente la UI (www/) sin binarios ni reinicios
  --only <lista>       Desplegar solo componentes separados por comas (ej: core,ui)
  --skip-ui            No subir www/
  --backup             Crear respaldo previo en /var/backups/toastnms/YYYYMMDD-HHMMSS/
  --skip-nm            No configurar NetworkManager aunque falte
  --skip-log-limits    No configurar límites de logs aunque falten
  --with-nm            Forzar setup-networkmanager.sh
  --with-log-limits    Forzar setup-log-limits.sh
  -y, --yes            Modo no interactivo (sin confirmaciones)
  -h, --help           Mostrar esta ayuda

Alias para --only (también se aceptan nombres reales de binario):
  ui                   Frontend (/var/lib/casaos/www)
  core                 casaos
  apps                 casaos-app-management
  storage              casaos-local-storage
  users                casaos-user-service
  auth                 toast-authd
  gateway              casaos-gateway
  bus                  casaos-message-bus
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host)
      [[ $# -ge 2 ]] || { echo "Error: --host requiere un valor" >&2; exit 1; }
      HOST="$2"; shift 2 ;;
    --user)
      [[ $# -ge 2 ]] || { echo "Error: --user requiere un valor" >&2; exit 1; }
      SSH_USER="$2"; shift 2 ;;
    --dist)
      [[ $# -ge 2 ]] || { echo "Error: --dist requiere un directorio" >&2; exit 1; }
      DIST_DIR="$2"; shift 2 ;;
    --admin)
      [[ $# -ge 2 ]] || { echo "Error: --admin requiere un usuario" >&2; exit 1; }
      ADMIN_USER="$2"; shift 2 ;;
    --only-ui)
      ONLY_UI=true; shift ;;
    --only)
      [[ $# -ge 2 ]] || { echo "Error: --only requiere una lista de componentes" >&2; exit 1; }
      ONLY_RAW="$2"; shift 2 ;;
    --backup)
      DO_BACKUP=true; shift ;;
    --skip-ui)
      SKIP_UI=true; shift ;;
    --skip-log-limits)
      SKIP_LOG_LIMITS=true; shift ;;
    --skip-nm)
      SKIP_NM=true; shift ;;
    --with-log-limits)
      WITH_LOG_LIMITS=true; shift ;;
    --with-nm)
      WITH_NM=true; shift ;;
    -y|--yes)
      AUTO_YES=true; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "Opción desconocida: $1" >&2
      usage >&2
      exit 1 ;;
  esac
done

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

if [[ "$ONLY_UI" = true && "$SKIP_UI" = true ]]; then
  echo "Error: no se pueden combinar --only-ui y --skip-ui." >&2
  exit 1
fi
if [[ "$ONLY_UI" = true && -n "$ONLY_RAW" ]]; then
  echo "Error: no se pueden combinar --only-ui y --only." >&2
  exit 1
fi

has_selected_bin() {
  local target="$1"
  local b
  for b in "${SELECTED_BINS[@]}"; do
    [[ "$b" = "$target" ]] && return 0
  done
  return 1
}

bin_to_alias() {
  case "$1" in
    casaos) echo "core" ;;
    casaos-app-management) echo "apps" ;;
    casaos-local-storage) echo "storage" ;;
    casaos-user-service) echo "users" ;;
    toast-authd) echo "auth" ;;
    casaos-gateway) echo "gateway" ;;
    casaos-message-bus) echo "bus" ;;
    *) echo "$1" ;;
  esac
}

parse_only_list() {
  local raw="$1"
  local -A picked_bins=()
  local parsed_ui=false
  local IFS=','
  local -a tokens=()
  local tok mapped b

  read -r -a tokens <<< "$raw"
  for tok in "${tokens[@]}"; do
    tok="${tok#"${tok%%[![:space:]]*}"}"
    tok="${tok%"${tok##*[![:space:]]}"}"
    tok="${tok,,}"
    [[ -z "$tok" ]] && continue
    case "$tok" in
      ui)
        parsed_ui=true ;;
      core|casaos)
        picked_bins["casaos"]=1 ;;
      apps|casaos-app-management)
        picked_bins["casaos-app-management"]=1 ;;
      storage|casaos-local-storage)
        picked_bins["casaos-local-storage"]=1 ;;
      users|casaos-user-service)
        picked_bins["casaos-user-service"]=1 ;;
      auth|toast-authd)
        picked_bins["toast-authd"]=1 ;;
      gateway|casaos-gateway)
        picked_bins["casaos-gateway"]=1 ;;
      bus|casaos-message-bus)
        picked_bins["casaos-message-bus"]=1 ;;
      *)
        echo "Error: componente desconocido '$tok'. Alias válidos: ui, core, apps, storage, users, auth, gateway, bus." >&2
        return 1 ;;
    esac
  done

  if [[ "$parsed_ui" = true && "$SKIP_UI" = true ]]; then
    echo "Error: --only incluye 'ui' pero también se pasó --skip-ui." >&2
    return 1
  fi

  local -a ordered=()
  for b in "${REQUIRED_BINS[@]}"; do
    if [[ -n "${picked_bins[$b]:-}" ]]; then
      ordered+=("$b")
    fi
  done

  if [[ "$parsed_ui" = false && "${#ordered[@]}" -eq 0 ]]; then
    echo "Error: --only no seleccionó ningún componente válido." >&2
    return 1
  fi

  SELECTED_BINS=("${ordered[@]}")
  DEPLOY_UI="$parsed_ui"
  return 0
}

format_scope() {
  if [[ "$IS_PARTIAL" = false ]]; then
    if [[ "$DEPLOY_UI" = true ]]; then
      echo "completo (7 binarios + UI)"
    else
      echo "completo (7 binarios, sin UI)"
    fi
    return
  fi
  if [[ "${#SELECTED_BINS[@]}" -eq 0 && "$DEPLOY_UI" = true ]]; then
    echo "solo UI"
    return
  fi
  local -a labels=()
  local b
  for b in "${SELECTED_BINS[@]}"; do
    labels+=("$(bin_to_alias "$b")")
  done
  if [[ "$DEPLOY_UI" = true ]]; then
    labels+=("ui")
  fi
  local IFS=", "
  echo "parcial (${labels[*]})"
}

if [[ "$ONLY_UI" = true ]]; then
  SELECTED_BINS=()
  DEPLOY_UI=true
  IS_PARTIAL=true
elif [[ -n "$ONLY_RAW" ]]; then
  parse_only_list "$ONLY_RAW" || exit 1
  IS_PARTIAL=true
else
  SELECTED_BINS=("${REQUIRED_BINS[@]}")
  if [[ "$SKIP_UI" = true ]]; then
    DEPLOY_UI=false
  else
    DEPLOY_UI=true
  fi
  IS_PARTIAL=false
fi

validate_artifacts() {
  local missing=0
  local b u c
  for b in "${SELECTED_BINS[@]}"; do
    if [[ ! -f "$DIST_DIR/bin/$b" ]]; then
      echo "  FALTA binario: $DIST_DIR/bin/$b" >&2
      missing=1
    fi
    if [[ ! -f "$DIST_DIR/systemd/${b}.service" ]]; then
      echo "  FALTA unidad systemd: $DIST_DIR/systemd/${b}.service" >&2
      missing=1
    fi
  done
  if [[ "$IS_PARTIAL" = false ]]; then
    for u in "${REQUIRED_SYSTEMD[@]}"; do
      if [[ ! -f "$DIST_DIR/systemd/$u" ]]; then
        echo "  FALTA unidad systemd: $DIST_DIR/systemd/$u" >&2
        missing=1
      fi
    done
    for c in "${REQUIRED_ETC[@]}"; do
      if [[ ! -f "$DIST_DIR/etc/casaos/$c" ]]; then
        echo "  FALTA config: $DIST_DIR/etc/casaos/$c" >&2
        missing=1
      fi
    done
  fi
  if has_selected_bin "toast-authd" || has_selected_bin "casaos-user-service"; then
    if [[ ! -f "$DIST_DIR/etc/pam.d/pwauth" ]]; then
      echo "  FALTA config PAM: $DIST_DIR/etc/pam.d/pwauth" >&2
      missing=1
    fi
  fi
  if [[ "$DEPLOY_UI" = true ]] && [[ ! -f "$DIST_DIR/www/index.html" ]]; then
    echo "  FALTA UI: $DIST_DIR/www/index.html" >&2
    missing=1
  fi
  if [[ "$missing" -ne 0 ]]; then
    echo "Error: artefactos incompletos. Ejecuta primero: ./scripts/build.sh" >&2
    exit 1
  fi
}

echo "==> [1/7] Validando artefactos en $DIST_DIR..."
validate_artifacts

prompt_yn() {
  local question="$1"
  local default="${2:-N}"
  local reply=""
  read -r -p "$question " reply
  reply="${reply:-$default}"
  [[ "$reply" =~ ^[SsYy]$ ]]
}

if [[ "$AUTO_YES" = false ]] && [[ -t 0 ]] && [[ -z "$HOST" || -z "$SSH_USER" ]]; then
  while true; do
    if [[ -z "$HOST" ]]; then
      read -r -p "IP de la SBC (Enter = ${DEFAULT_SBC_HOST}): " HOST
      HOST="${HOST:-${DEFAULT_SBC_HOST}}"
    fi
    while [[ -z "$SSH_USER" ]]; do
      read -r -p "Usuario SSH (Enter = root): " input_user
      input_user="${input_user:-root}"
      if [[ "$input_user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        SSH_USER="$input_user"
      else
        echo "  Usuario inválido (ingresa el nombre de usuario, no la contraseña)."
      fi
    done

    echo "  Conectar a: ${SSH_USER}@${HOST}"
    read -r -p "¿Continuar? [S]í / [e]ditar / [n]o: " confirm_conn
    confirm_conn="${confirm_conn:-S}"
    case "$confirm_conn" in
      [SsYy]) break ;;
      [Ee]) HOST=""; SSH_USER="" ;;
      [Nn]) echo "Despliegue cancelado."; exit 0 ;;
      *) echo "  Opción no válida. Responde S, e o n." ;;
    esac
  done
fi

HOST="${HOST:-${DEFAULT_SBC_HOST}}"
SSH_USER="${SSH_USER:-root}"
SSH_TARGET="${SSH_USER}@${HOST}"

if [[ -f "$HOME/.ssh/id_ed25519" ]] && [[ -f "$HOME/.ssh/id_ed25519.pub" ]]; then
  PRIV_KEY="$HOME/.ssh/id_ed25519"
  PUB_KEY="$HOME/.ssh/id_ed25519.pub"
elif [[ -f "$HOME/.ssh/id_rsa" ]] && [[ -f "$HOME/.ssh/id_rsa.pub" ]]; then
  PRIV_KEY="$HOME/.ssh/id_rsa"
  PUB_KEY="$HOME/.ssh/id_rsa.pub"
else
  echo "==> Generando llave SSH ($HOME/.ssh/id_ed25519)..."
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519"
  PRIV_KEY="$HOME/.ssh/id_ed25519"
  PUB_KEY="$HOME/.ssh/id_ed25519.pub"
fi

CTRL_SOCK="/tmp/toast-deploy-ssh-$$.sock"
cleanup_ssh() {
  ssh -S "$CTRL_SOCK" -O exit "$SSH_TARGET" >/dev/null 2>&1 || true
  rm -f "$CTRL_SOCK"
}
trap cleanup_ssh EXIT

SSH_MASTER_OPTS=(-M -N -f -S "$CTRL_SOCK" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -i "$PRIV_KEY")
if [[ "$AUTO_YES" = true ]] || [[ ! -t 0 ]]; then
  SSH_MASTER_OPTS+=(-o BatchMode=yes)
fi

echo "==> Conectando a $SSH_TARGET (si es primera vez, ingresa la contraseña SSH)..."
if ! ssh "${SSH_MASTER_OPTS[@]}" "$SSH_TARGET"; then
  echo "Error: no se pudo abrir conexión SSH a $SSH_TARGET." >&2
  exit 1
fi

SSH_MUX_OPTS=(-S "$CTRL_SOCK" -o ControlMaster=no -o BatchMode=yes)
rssh() {
  ssh "${SSH_MUX_OPTS[@]}" "$SSH_TARGET" "$@"
}
rrsync() {
  rsync -az -e "ssh ${SSH_MUX_OPTS[*]}" "$@"
}

# Instalar llave pública en la misma sesión si aún no está en authorized_keys
rssh 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
key=$(cat)
grep -qxF "$key" ~/.ssh/authorized_keys || printf "%s\n" "$key" >> ~/.ssh/authorized_keys' < "$PUB_KEY"

echo "==> [2/7] Inspeccionando SBC ($SSH_TARGET)..."
if ! probe_out="$(rssh '
  set -e
  arch=$(uname -m)
  distro=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}" || echo "unknown")
  ram=$(free -h | awk "/^Mem:/ {print \$2}")
  disk=$(df -h / | awk "NR==2 {print \$4 \" libres de \" \$2}")
  if [ -x /usr/bin/casaos-gateway ] && [ -x /usr/bin/casaos ]; then
    mode="actualizacion"
  else
    mode="limpia"
  fi
  has_docker=$(command -v docker >/dev/null 2>&1 && echo "si" || echo "no")
  has_pwauth=$(dpkg -s pwauth >/dev/null 2>&1 && echo "si" || echo "no")
  has_2fa=$(dpkg -s libpam-google-authenticator >/dev/null 2>&1 && echo "si" || echo "no")
  has_samba=$(dpkg -s samba >/dev/null 2>&1 && echo "si" || echo "no")
  has_nft=$(command -v nft >/dev/null 2>&1 && echo "si" || echo "no")
  has_smart=$(command -v smartctl >/dev/null 2>&1 && echo "si" || echo "no")
  has_parted=$(command -v parted >/dev/null 2>&1 && echo "si" || echo "no")
  has_rsync=$(command -v rsync >/dev/null 2>&1 && echo "si" || echo "no")
  has_nm=$(systemctl is-active --quiet NetworkManager && echo "si" || echo "no")
  has_log_limits=$([ -f /etc/systemd/journald.conf.d/99-toast-log-limits.conf ] && echo "si" || echo "no")
  echo "arch=$arch"
  echo "distro=$distro"
  echo "ram=$ram"
  echo "disk=$disk"
  echo "mode=$mode"
  echo "docker=$has_docker"
  echo "pwauth=$has_pwauth"
  echo "2fa=$has_2fa"
  echo "samba=$has_samba"
  echo "nft=$has_nft"
  echo "smartctl=$has_smart"
  echo "parted=$has_parted"
  echo "rsync=$has_rsync"
  echo "nm=$has_nm"
  echo "log_limits=$has_log_limits"
')"; then
  echo "Error: fallo al inspeccionar $SSH_TARGET." >&2
  exit 1
fi

declare -A SBC=()
while IFS='=' read -r k v; do
  [[ -n "$k" ]] && SBC["$k"]="$v"
done <<< "$probe_out"

if [[ "${SBC[arch]:-}" != "aarch64" ]]; then
  echo "Error: arquitectura incompatible en SBC (${SBC[arch]:-unknown}), se requiere aarch64." >&2
  exit 1
fi

if [[ "${SBC[mode]:-}" = "limpia" && "$IS_PARTIAL" = true ]]; then
  echo "Error: la SBC no tiene ToastNMS instalado; ejecuta un despliegue completo sin --only ni --only-ui." >&2
  exit 1
fi

if [[ "$AUTO_YES" = false ]] && [[ -t 0 ]] && [[ "${SBC[mode]:-}" = "actualizacion" ]]; then
  if [[ "$IS_PARTIAL" = false && "$SKIP_UI" = false ]]; then
    echo ""
    echo "Alcance de actualización:"
    echo "  [1] Completo (todos los binarios + UI)"
    echo "  [2] Solo UI"
    echo "  [3] Elegir componentes"
    while true; do
      read -r -p "Selecciona una opción (Enter = 1): " scope_choice
      scope_choice="${scope_choice:-1}"
      case "$scope_choice" in
        1)
          break ;;
        2)
          SELECTED_BINS=()
          DEPLOY_UI=true
          IS_PARTIAL=true
          validate_artifacts
          break ;;
        3)
          echo "  Alias: ui, core, apps, storage, users, auth, gateway, bus"
          while true; do
            read -r -p "  Componentes (separados por comas): " custom_list
            if [[ -n "$custom_list" ]] && parse_only_list "$custom_list"; then
              IS_PARTIAL=true
              validate_artifacts
              break 2
            fi
          done ;;
        *)
          echo "  Opción no válida. Responde 1, 2 o 3." ;;
      esac
    done
  fi

  if [[ "$DO_BACKUP" = false ]]; then
    if prompt_yn "¿Crear respaldo previo en /var/backups/toastnms/? [s/N]" "N"; then
      DO_BACKUP=true
    fi
  fi
fi

RUN_LOG_LIMITS=false
RUN_NM=false
if [[ "$IS_PARTIAL" = true ]]; then
  if [[ "$SKIP_LOG_LIMITS" = false && "$WITH_LOG_LIMITS" = true ]]; then
    RUN_LOG_LIMITS=true
  fi
  if [[ "$SKIP_NM" = false && "$WITH_NM" = true ]]; then
    RUN_NM=true
  fi
else
  if [[ "$SKIP_LOG_LIMITS" = false ]] && [[ "$WITH_LOG_LIMITS" = true || "${SBC[log_limits]:-no}" = "no" ]]; then
    RUN_LOG_LIMITS=true
  fi
  if [[ "$SKIP_NM" = false ]] && [[ "$WITH_NM" = true || "${SBC[nm]:-no}" = "no" ]]; then
    RUN_NM=true
  fi
fi

BACKUP_TS=""
if [[ "$DO_BACKUP" = true ]]; then
  BACKUP_TS="$(date +%Y%m%d-%H%M%S)"
fi

echo ""
echo "------------------------------------------------------------"
echo "  Destino      : $SSH_TARGET"
echo "  Sistema      : ${SBC[distro]} (${SBC[arch]})"
echo "  Recursos     : RAM ${SBC[ram]} | Disco / ${SBC[disk]}"
echo "  Modo         : ${SBC[mode]}"
echo "  Alcance      : $(format_scope)"
echo "  Respaldo     : $([[ "$DO_BACKUP" = true ]] && echo "sí (/var/backups/toastnms/$BACKUP_TS)" || echo "no")"
echo "  Paquetes     : docker=${SBC[docker]} pwauth=${SBC[pwauth]} 2fa=${SBC[2fa]} samba=${SBC[samba]} nft=${SBC[nft]} smartctl=${SBC[smartctl]} parted=${SBC[parted]} rsync=${SBC[rsync]}"
echo "  Sistema base : networkmanager=${SBC[nm]} | log-limits=${SBC[log_limits]}"
echo "  UI           : $([[ "$DEPLOY_UI" = true ]] && echo "subir dist/www" || echo "omitir")"
echo "  Auto-aplicar : setup-log-limits=$RUN_LOG_LIMITS | setup-networkmanager=$RUN_NM"
echo "------------------------------------------------------------"

if [[ "$AUTO_YES" = false ]]; then
  if [[ ! -t 0 ]]; then
    echo "Error: stdin no es interactivo; usa -y/--yes para confirmar." >&2
    exit 1
  fi
  if ! prompt_yn "¿Continuar con el despliegue? [S/n]" "S"; then
    echo "Despliegue cancelado."
    exit 0
  fi
fi

echo "==> [3/7] Preparando SBC..."
if [[ "$IS_PARTIAL" = false ]]; then
  rssh '
    set -e
    export DEBIAN_FRONTEND=noninteractive
    pkgs=()
    command -v docker >/dev/null 2>&1   || pkgs+=(docker.io)
    dpkg -s pwauth >/dev/null 2>&1     || pkgs+=(pwauth)
    dpkg -s libpam-google-authenticator >/dev/null 2>&1 || pkgs+=(libpam-google-authenticator)
    command -v curl >/dev/null 2>&1     || pkgs+=(curl)
    command -v rsync >/dev/null 2>&1    || pkgs+=(rsync)
    command -v smartctl >/dev/null 2>&1 || pkgs+=(smartmontools)
    command -v parted >/dev/null 2>&1   || pkgs+=(parted)
    command -v nft >/dev/null 2>&1      || pkgs+=(nftables)
    dpkg -s samba >/dev/null 2>&1      || pkgs+=(samba)

    if [ ${#pkgs[@]} -gt 0 ]; then
      echo "  -> Instalando paquetes faltantes: ${pkgs[*]}"
      apt-get update -qq
      apt-get install -y -qq "${pkgs[@]}"
    fi
    if [ ! -f /etc/samba/smb.toast.conf ]; then
      systemctl disable --now smbd nmbd >/dev/null 2>&1 || true
    fi
    systemctl enable --now docker >/dev/null 2>&1 || true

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
  '
else
  if [[ "$DEPLOY_UI" = true ]]; then
    rssh 'mkdir -p /var/lib/casaos/www'
  fi
fi

if [[ "$DO_BACKUP" = true ]]; then
  BACKUP_PWAUTH=false
  if has_selected_bin "toast-authd" || has_selected_bin "casaos-user-service"; then
    BACKUP_PWAUTH=true
  fi
  rssh "BACKUP_TS='$BACKUP_TS' BACKUP_UI='$DEPLOY_UI' BACKUP_PWAUTH='$BACKUP_PWAUTH' BACKUP_BINS='${SELECTED_BINS[*]}'"' bash -s' <<'REMOTE_BACKUP'
    set -e
    bdir="/var/backups/toastnms/$BACKUP_TS"
    mkdir -p "$bdir"
    if [ -n "${BACKUP_BINS:-}" ]; then
      for b in $BACKUP_BINS; do
        if [ -f "/usr/bin/$b" ]; then
          mkdir -p "$bdir/bin"
          cp -a "/usr/bin/$b" "$bdir/bin/$b"
        fi
      done
    fi
    if [ "$BACKUP_PWAUTH" = "true" ] && [ -f /etc/pam.d/pwauth ]; then
      mkdir -p "$bdir/etc/pam.d"
      cp -a /etc/pam.d/pwauth "$bdir/etc/pam.d/pwauth"
    fi
    if [ "$BACKUP_UI" = "true" ] && [ -f /var/lib/casaos/www/index.html ]; then
      tar -czf "$bdir/www.tar.gz" -C /var/lib/casaos www
    fi
    echo "  -> Respaldo creado en: $bdir"
REMOTE_BACKUP
fi

echo "==> [4/7] Subiendo artefactos..."
if [[ "$IS_PARTIAL" = false ]]; then
  rssh 'mkdir -p /tmp/toast-deploy/bin /tmp/toast-deploy/etc'
  rrsync "$DIST_DIR/bin/" "$SSH_TARGET:/tmp/toast-deploy/bin/"
  rrsync "$DIST_DIR/systemd/" "$SSH_TARGET:/usr/lib/systemd/system/"
  rrsync "$DIST_DIR/etc/casaos/" "$SSH_TARGET:/tmp/toast-deploy/etc/"
  rrsync "$DIST_DIR/etc/pam.d/pwauth" "$SSH_TARGET:/etc/pam.d/pwauth"
  rrsync "$DIST_DIR/shell/" "$SSH_TARGET:/usr/share/casaos/shell/"

  if [[ "$DEPLOY_UI" = true ]]; then
    rrsync --delete "$DIST_DIR/www/" "$SSH_TARGET:/var/lib/casaos/www/"
  fi

  rssh "ADMIN_USER='$ADMIN_USER'"' bash -s' <<'REMOTE_INSTALL'
    set -e
    for b in casaos-gateway casaos-message-bus toast-authd casaos-user-service casaos casaos-app-management casaos-local-storage; do
      install -m 0755 "/tmp/toast-deploy/bin/$b" "/usr/bin/$b"
    done
    if [ -f "/tmp/toast-deploy/bin/toast-updater" ]; then
      install -m 0755 "/tmp/toast-deploy/bin/toast-updater" "/usr/bin/toast-updater"
    fi

    for cfg in /tmp/toast-deploy/etc/*; do
      name=$(basename "$cfg")
      if [ ! -f "/etc/casaos/$name" ]; then
        install -m 0644 "$cfg" "/etc/casaos/$name"
      fi
    done

    chmod 0644 /etc/pam.d/pwauth
    chmod +x /usr/share/casaos/shell/*.sh 2>/dev/null || true
    rm -rf /tmp/toast-deploy

    if [ -f /etc/systemd/system/casaos-local-storage.service ] && ! grep -q "RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service; then
      sed -i "/^RuntimeDirectory=casaos$/a RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service
    fi

    if [ -n "${ADMIN_USER:-}" ]; then
      usermod -aG toastadmin,toastssh "$ADMIN_USER"
    fi
REMOTE_INSTALL
else
  if [[ "${#SELECTED_BINS[@]}" -gt 0 ]]; then
    rssh 'mkdir -p /tmp/toast-deploy/bin'
    for b in "${SELECTED_BINS[@]}"; do
      rrsync "$DIST_DIR/bin/$b" "$SSH_TARGET:/tmp/toast-deploy/bin/$b"
      rrsync "$DIST_DIR/systemd/${b}.service" "$SSH_TARGET:/usr/lib/systemd/system/${b}.service"
    done
    if has_selected_bin "toast-authd" || has_selected_bin "casaos-user-service"; then
      rrsync "$DIST_DIR/etc/pam.d/pwauth" "$SSH_TARGET:/etc/pam.d/pwauth"
    fi
    if has_selected_bin "casaos"; then
      rrsync "$DIST_DIR/shell/" "$SSH_TARGET:/usr/share/casaos/shell/"
    fi

    UPLOAD_PWAUTH=false
    if has_selected_bin "toast-authd" || has_selected_bin "casaos-user-service"; then
      UPLOAD_PWAUTH=true
    fi
    UPLOAD_SHELL=false
    if has_selected_bin "casaos"; then
      UPLOAD_SHELL=true
    fi
    rssh "ADMIN_USER='$ADMIN_USER' INSTALL_BINS='${SELECTED_BINS[*]}' UPLOAD_PWAUTH='$UPLOAD_PWAUTH' UPLOAD_SHELL='$UPLOAD_SHELL'"' bash -s' <<'REMOTE_INSTALL_PARTIAL'
      set -e
      for b in $INSTALL_BINS; do
        install -m 0755 "/tmp/toast-deploy/bin/$b" "/usr/bin/$b"
      done
      if [ "$UPLOAD_PWAUTH" = "true" ]; then
        chmod 0644 /etc/pam.d/pwauth
      fi
      if [ "$UPLOAD_SHELL" = "true" ]; then
        chmod +x /usr/share/casaos/shell/*.sh 2>/dev/null || true
      fi
      rm -rf /tmp/toast-deploy

      if [ -f /etc/systemd/system/casaos-local-storage.service ] && ! grep -q "RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service; then
        sed -i "/^RuntimeDirectory=casaos$/a RuntimeDirectoryPreserve=yes" /etc/systemd/system/casaos-local-storage.service
      fi

      if [ -n "${ADMIN_USER:-}" ]; then
        usermod -aG toastadmin,toastssh "$ADMIN_USER"
      fi
REMOTE_INSTALL_PARTIAL
  fi

  if [[ "$DEPLOY_UI" = true ]]; then
    rrsync --delete "$DIST_DIR/www/" "$SSH_TARGET:/var/lib/casaos/www/"
  fi
fi

echo "==> [5/7] Iniciando y reiniciando servicios..."
if [[ "${#SELECTED_BINS[@]}" -eq 0 ]]; then
  echo "  -> Solo UI: sin cambios de binarios, no se reinician servicios."
elif [[ "$IS_PARTIAL" = false ]]; then
  rssh '
    set -e
    systemctl daemon-reload
    systemctl enable toast-authd.service casaos-gateway.service casaos-message-bus.service casaos-user-service.service casaos.service casaos-app-management.service casaos-local-storage.service >/dev/null
    systemctl restart toast-authd.service
    systemctl restart casaos-gateway.service
    sleep 1
    systemctl restart casaos-message-bus.service casaos-user-service.service casaos.service casaos-app-management.service casaos-local-storage.service
    sleep 2
  '
else
  rssh "RESTART_BINS='${SELECTED_BINS[*]}'"' bash -s' <<'REMOTE_RESTART_PARTIAL'
    set -e
    systemctl daemon-reload
    has_bin() {
      case " $RESTART_BINS " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
      esac
    }
    if has_bin "toast-authd"; then
      systemctl restart toast-authd.service
    fi
    if has_bin "casaos-gateway"; then
      systemctl restart casaos-gateway.service
      sleep 1
    fi
    others=()
    for b in $RESTART_BINS; do
      if [ "$b" != "toast-authd" ] && [ "$b" != "casaos-gateway" ]; then
        others+=("${b}.service")
      fi
    done
    if [ ${#others[@]} -gt 0 ]; then
      systemctl restart "${others[@]}"
      sleep 2
    fi
REMOTE_RESTART_PARTIAL
fi

echo "==> [6/7] Configuración de sistema (logs / NetworkManager)..."
if [[ "$RUN_LOG_LIMITS" = true ]]; then
  rssh 'bash -s' < "$SCRIPT_DIR/setup-log-limits.sh"
else
  echo "  -> setup-log-limits: omitido (ya configurado o --skip-log-limits)"
fi
if [[ "$RUN_NM" = true ]]; then
  rssh 'bash -s' < "$SCRIPT_DIR/setup-networkmanager.sh"
else
  echo "  -> setup-networkmanager: omitido (ya activo o --skip-nm)"
fi

echo "==> [7/7] Verificación post-despliegue..."
if [[ "${#SELECTED_BINS[@]}" -eq 0 ]]; then
  rssh '
    set -e
    test -f /var/lib/casaos/www/index.html
    code_ui=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/ || echo 000)
    echo "  [OK] /var/lib/casaos/www/index.html"
    echo "  GET / -> $code_ui (esperado 200)"
  '
else
  rssh "CHECK_BINS='${SELECTED_BINS[*]}'"' bash -s' <<'REMOTE_VERIFY'
    set -e
    failed=0
    for b in $CHECK_BINS; do
      svc="${b}.service"
      if systemctl is-active --quiet "$svc"; then
        echo "  [OK] $svc"
      else
        echo "  [FAIL] $svc"
        journalctl -u "$svc" -n 20 --no-pager || true
        failed=1
      fi
    done

    for sock in /run/toastnms/auth.sock /run/toastnms/core.sock /run/toastnms/local-storage.sock; do
      if [ -S "$sock" ]; then
        stat -c "  [SOCK] %a %U:%G %n" "$sock"
      else
        echo "  [WARN] Socket no encontrado: $sock"
      fi
    done

    code_status=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/users/status || echo 000)
    code_debug=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/sys/debug || echo 000)
    code_spoof=$(curl -s -o /dev/null -w "%{http_code}" -H "X-Real-IP: 127.0.0.1" http://127.0.0.1/v1/sys/utilization || echo 000)
    echo "  GET /v1/users/status                         -> $code_status (esperado 200)"
    echo "  GET /v1/sys/debug                            -> $code_debug (esperado 401)"
    echo "  GET /v1/sys/utilization (X-Real-IP: 127.0.0.1) -> $code_spoof (esperado 401)"

    [ "$failed" -eq 0 ]
REMOTE_VERIFY
fi

echo "Despliegue completado en $SSH_TARGET."
