#!/usr/bin/env bash
set -euo pipefail
trap '' HUP

LOCAL_TARBALL=""
BASE_URL="${TOASTOS_BASE_URL:-}"
TARGET_VERSION=""
FORCE_UPDATE=false
DO_BACKUP=false
ADMIN_USER=""
LOG_FILE=""
SKIP_DEPS=false
SKIP_VERIFY=false
WORKDIR=""

usage() {
  cat <<'EOF'
Uso: sudo ./install.sh [opciones]

Instala o actualiza ToastOS directamente en una SBC o VM Debian/Ubuntu (arm64 / amd64).

Opciones:
  --local <tar.gz>     Instalar o actualizar desde un paquete local
  --base-url <url>     URL base con version.json, SHA256SUMS y toastos-<ver>-linux-<arch>.tar.gz
                       (también lee la variable de entorno TOASTOS_BASE_URL)
  --version <ver>      Forzar versión a descargar (por defecto se lee de version.json)
  --update             Forzar modo actualización (también se autodetecta)
  --backup             Respaldar binarios, PAM y UI en /var/backups/toastnms/ antes de actualizar
  --admin <usuario>    Agregar usuario Linux existente a los grupos toastadmin,toastssh
  --log <archivo>      Duplicar salida a <archivo> y escribir estado final para la UI
  --skip-deps          Omitir instalación de paquetes apt-get
  --skip-verify        Omitir verificación SHA256SUMS
  -h, --help           Mostrar esta ayuda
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
    --skip-verify)
      SKIP_VERIFY=true; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "Opción desconocida: $1" >&2
      usage >&2
      exit 1 ;;
  esac
done

if [[ -n "$LOG_FILE" ]]; then
  mkdir -p "$(dirname "$LOG_FILE")"
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

on_exit() {
  local rc=$?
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

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Error: este script debe ejecutarse como root (sudo)." >&2
  exit 1
fi

if [[ ! -d /run/systemd/system ]]; then
  echo "Error: se requiere un sistema con systemd activo." >&2
  exit 1
fi

if [[ -n "$LOCAL_TARBALL" && -n "$BASE_URL" ]]; then
  echo "Error: no se pueden combinar --local y --base-url." >&2
  exit 1
fi

if [[ -z "$LOCAL_TARBALL" && -z "$BASE_URL" ]]; then
  echo "Error: debes indicar --local <tar.gz> o --base-url <url> (o TOASTOS_BASE_URL)." >&2
  usage >&2
  exit 1
fi

case "$(uname -m)" in
  aarch64|arm64) ARCH="arm64" ;;
  x86_64|amd64)  ARCH="amd64" ;;
  *)
    echo "Error: arquitectura no soportada: $(uname -m)" >&2
    exit 1 ;;
esac

if [[ -x /usr/bin/casaos-gateway && -x /usr/bin/casaos ]] || [[ "$FORCE_UPDATE" = true ]]; then
  MODE="update"
else
  MODE="clean"
fi

echo "==> ToastOS installer ($MODE | linux/$ARCH)"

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

if [[ -n "$LOCAL_TARBALL" ]]; then
  if [[ ! -f "$LOCAL_TARBALL" ]]; then
    echo "Error: no existe el archivo $LOCAL_TARBALL" >&2
    exit 1
  fi
  TARBALL_PATH="$LOCAL_TARBALL"
  local_dir="$(cd "$(dirname "$LOCAL_TARBALL")" && pwd)"
  if [[ -f "$local_dir/SHA256SUMS" ]]; then
    SUMS_PATH="$local_dir/SHA256SUMS"
  fi
else
  BASE_URL="${BASE_URL%/}"
  command -v curl >/dev/null 2>&1 || { echo "Error: curl es requerido para descargar artefactos." >&2; exit 1; }

  if [[ -z "$TARGET_VERSION" ]]; then
    echo "==> [1/6] Consultando versión en $BASE_URL/version.json..."
    curl -fsSL "$BASE_URL/version.json" -o "$WORKDIR/version.json"
    TARGET_VERSION="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$WORKDIR/version.json" | head -n 1)"
    if [[ -z "$TARGET_VERSION" ]]; then
      echo "Error: no se pudo obtener la versión desde $BASE_URL/version.json" >&2
      exit 1
    fi
  fi

  TARBALL_NAME="toastos-${TARGET_VERSION}-linux-${ARCH}.tar.gz"
  TARBALL_PATH="$WORKDIR/$TARBALL_NAME"
  echo "==> [1/6] Descargando $TARBALL_NAME..."
  curl -fsSL "$BASE_URL/$TARBALL_NAME" -o "$TARBALL_PATH"

  if [[ "$SKIP_VERIFY" = false ]]; then
    if curl -fsSL "$BASE_URL/SHA256SUMS" -o "$WORKDIR/SHA256SUMS" 2>/dev/null; then
      SUMS_PATH="$WORKDIR/SHA256SUMS"
    else
      echo "  [WARN] SHA256SUMS no disponible en $BASE_URL"
    fi
  fi
fi

if [[ "$SKIP_VERIFY" = false && -n "$SUMS_PATH" ]]; then
  echo "==> Verificando checksum SHA256..."
  tar_base="$(basename "$TARBALL_PATH")"
  expected_line="$(grep -E "[[:space:]](\./)?${tar_base}$" "$SUMS_PATH" | head -n 1 || true)"
  if [[ -n "$expected_line" ]]; then
    expected_hash="$(printf '%s\n' "$expected_line" | awk '{print $1}')"
    actual_hash="$(sha256sum "$TARBALL_PATH" | awk '{print $1}')"
    if [[ "$expected_hash" != "$actual_hash" ]]; then
      echo "Error: checksum inválido para $tar_base (esperado $expected_hash, obtenido $actual_hash)" >&2
      exit 1
    fi
    echo "  [OK] SHA256 verificado ($tar_base)"
  else
    echo "  [WARN] No se encontró entrada para $tar_base en SHA256SUMS"
  fi
fi

echo "==> [2/6] Extrayendo y validando artefactos..."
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
    echo "  FALTA binario: bin/$b" >&2
    missing=1
  fi
done
for u in "${REQUIRED_SYSTEMD[@]}"; do
  if [[ ! -f "$PKG_ROOT/systemd/$u" ]]; then
    echo "  FALTA unidad systemd: systemd/$u" >&2
    missing=1
  fi
done
for c in "${REQUIRED_ETC[@]}"; do
  if [[ ! -f "$PKG_ROOT/etc/casaos/$c" ]]; then
    echo "  FALTA config: etc/casaos/$c" >&2
    missing=1
  fi
done
if [[ ! -f "$PKG_ROOT/etc/pam.d/pwauth" ]]; then
  echo "  FALTA config PAM: etc/pam.d/pwauth" >&2
  missing=1
fi
if [[ ! -f "$PKG_ROOT/www/index.html" ]]; then
  echo "  FALTA UI: www/index.html" >&2
  missing=1
fi
if [[ "$missing" -ne 0 ]]; then
  echo "Error: el paquete está incompleto." >&2
  exit 1
fi

echo "==> [3/6] Preparando dependencias y directorios..."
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

  if [[ ${#pkgs[@]} -gt 0 ]]; then
    echo "  -> Instalando paquetes: ${pkgs[*]}"
    apt-get update -qq
    apt-get install -y -qq "${pkgs[@]}"
  fi
fi

if [[ "$MODE" = "clean" && ! -f /etc/samba/smb.toast.conf ]]; then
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
  echo "  -> Respaldo creado en $BACKUP_DIR"
fi

echo "==> [4/6] Instalando binarios, unidades, configuraciones y UI..."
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

echo "==> [5/6] Habilitando y reiniciando servicios..."
systemctl daemon-reload
systemctl enable "${REQUIRED_SYSTEMD[@]}" >/dev/null
systemctl restart toast-authd.service
systemctl restart casaos-gateway.service
sleep 1
systemctl restart casaos-message-bus.service casaos-user-service.service casaos.service casaos-app-management.service casaos-local-storage.service
sleep 2

echo "==> [6/6] Verificando instalación..."
failed=0
for b in "${REQUIRED_BINS[@]}"; do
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
  if [[ -S "$sock" ]]; then
    stat -c "  [SOCK] %a %U:%G %n" "$sock"
  else
    echo "  [WARN] Socket no encontrado: $sock"
  fi
done

code_status="$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/users/status || echo 000)"
code_debug="$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/sys/debug || echo 000)"
echo "  GET /v1/users/status -> $code_status (esperado 200)"
echo "  GET /v1/sys/debug    -> $code_debug (esperado 401)"

if [[ "$failed" -ne 0 ]]; then
  echo "Error: uno o más servicios no quedaron activos." >&2
  exit 1
fi

echo ""
echo "ToastOS instalado/actualizado correctamente."
