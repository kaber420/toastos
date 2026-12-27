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
ARCH="arm64"
VERSION="0.0.1-dev.1"
MIN_VERSION=""
SIGN_KEY=""
PUBKEY_FILE=""
OUT_DIR=""
SKIP_UI=false
MAKE_RELEASE=false
GATEWAY_IMPL="toast"

usage() {
  cat <<'EOF'
Uso: ./scripts/build.sh [opciones]

Compila los binarios Go (CGO_ENABLED=0) y empaqueta los artefactos en dist/<arch>/.

Opciones:
  --arch <arch>         Arquitectura objetivo: arm64, amd64 o all (por defecto: arm64)
  --version <ver>       Versión embebida en core-service/updater (por defecto: 0.0.1-dev.1)
  --min-version <ver>   Versión mínima permitida en version.json (por defecto: igual a --version)
  --sign-key <archivo>  Llave privada Ed25519 para firmar version.json y SHA256SUMS
  --pubkey-file <arch>  Llave pública Ed25519 a embeber en toast-updater
  --release             Generar tar.gz, SHA256SUMS, version.json e install.sh en dist/release/
  --gateway <impl>      Implementación de gateway: legacy o toast (por defecto: legacy)
  --skip-ui             Omitir compilación de src/ui (conserva www/ si ya existe)
  --out <dir>           Directorio de salida (solo válido con una sola arquitectura)
  -h, --help            Mostrar esta ayuda
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      [[ $# -ge 2 ]] || { echo "Error: --arch requiere arm64, amd64 o all" >&2; exit 1; }
      ARCH="$2"
      shift 2
      ;;
    --version)
      [[ $# -ge 2 ]] || { echo "Error: --version requiere un valor" >&2; exit 1; }
      VERSION="$2"
      shift 2
      ;;
    --min-version)
      [[ $# -ge 2 ]] || { echo "Error: --min-version requiere un valor" >&2; exit 1; }
      MIN_VERSION="$2"
      shift 2
      ;;
    --sign-key)
      [[ $# -ge 2 ]] || { echo "Error: --sign-key requiere una ruta" >&2; exit 1; }
      SIGN_KEY="$2"
      shift 2
      ;;
    --pubkey-file)
      [[ $# -ge 2 ]] || { echo "Error: --pubkey-file requiere una ruta" >&2; exit 1; }
      PUBKEY_FILE="$2"
      shift 2
      ;;
    --release)
      MAKE_RELEASE=true
      shift
      ;;
    --gateway)
      [[ $# -ge 2 ]] || { echo "Error: --gateway requiere legacy o toast" >&2; exit 1; }
      GATEWAY_IMPL="$2"
      shift 2
      ;;
    --skip-ui)
      SKIP_UI=true
      shift
      ;;
    --out)
      [[ $# -ge 2 ]] || { echo "Error: --out requiere un directorio" >&2; exit 1; }
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Opción desconocida: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$ARCH" in
  arm64) ARCHS=("arm64") ;;
  amd64) ARCHS=("amd64") ;;
  all)   ARCHS=("arm64" "amd64") ;;
  *)
    echo "Error: arquitectura no soportada '$ARCH'. Usa arm64, amd64 o all." >&2
    exit 1
    ;;
esac

if [[ "$ARCH" = "all" && -n "$OUT_DIR" ]]; then
  echo "Error: no se puede combinar --arch all con --out." >&2
  exit 1
fi

case "$GATEWAY_IMPL" in
  legacy)
    GATEWAY_DIR="upstream/CasaOS-Gateway"
    GATEWAY_PKG="."
    GATEWAY_SERVICE_SRC="$ROOT_DIR/upstream/CasaOS-Gateway/build/sysroot/usr/lib/systemd/system/casaos-gateway.service"
    GATEWAY_CONF_SRC="$ROOT_DIR/upstream/CasaOS-Gateway/build/sysroot/etc/casaos/gateway.ini.sample"
    ;;
  toast)
    GATEWAY_DIR="src/gateway"
    GATEWAY_PKG="./cmd/toast-gateway"
    GATEWAY_SERVICE_SRC="$ROOT_DIR/src/gateway/build/sysroot/usr/lib/systemd/system/casaos-gateway.service"
    GATEWAY_CONF_SRC="$ROOT_DIR/src/gateway/build/sysroot/etc/casaos/gateway.ini.sample"
    ;;
  *)
    echo "Error: gateway desconocido '$GATEWAY_IMPL'. Usa legacy o toast." >&2
    exit 1
    ;;
esac

MIN_VERSION="${MIN_VERSION:-$VERSION}"
EMBED_PUBKEY_HEX=""
if [[ -n "$PUBKEY_FILE" ]]; then
  if [[ ! -f "$PUBKEY_FILE" ]]; then
    echo "Error: no existe --pubkey-file: $PUBKEY_FILE" >&2
    exit 1
  fi
  EMBED_PUBKEY_HEX="$(tr -d '[:space:]' < "$PUBKEY_FILE")"
fi

echo "==> [1/4] Compilando UI (src/ui)..."
UI_SRC="$ROOT_DIR/src/ui/build/sysroot/var/lib/casaos/www"
if [[ "$SKIP_UI" = true ]]; then
  echo "  -> Omitido (--skip-ui)"
else
  (cd "$ROOT_DIR/src/ui" && pnpm build)
  if [[ ! -f "$UI_SRC/index.html" ]]; then
    echo "Error: falta $UI_SRC/index.html tras compilar UI" >&2
    exit 1
  fi
fi

build_go() {
  local goarch="$1"
  local out_dir="$2"
  local dir="$3"
  local pkg="$4"
  local out="$5"
  local ldflags="-s -w"
  if [[ "$out" = "casaos" ]]; then
    ldflags="-s -w -X github.com/IceWhaleTech/CasaOS/common.VERSION=$VERSION"
  elif [[ "$out" = "casaos-gateway" && "$GATEWAY_IMPL" = "toast" ]]; then
    ldflags="-s -w -X main.Version=$VERSION -X main.Commit=$GIT_COMMIT -X main.Date=$BUILT_AT"
  elif [[ "$out" = "toast-updater" ]]; then
    ldflags="-s -w -X github.com/IceWhaleTech/CasaOS/common.VERSION=$VERSION"
    if [[ -n "$EMBED_PUBKEY_HEX" ]]; then
      ldflags="$ldflags -X github.com/IceWhaleTech/CasaOS/internal/updater.EmbeddedPubKeysHex=$EMBED_PUBKEY_HEX"
    fi
  fi
  echo "  -> [$goarch] $out ($dir $pkg)"
  (cd "$ROOT_DIR/$dir" && CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" go build -trimpath -ldflags="$ldflags" -o "$out_dir/bin/$out" "$pkg")
}

GIT_COMMIT="$(git -C "$TOASTOS_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
BUILT_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

for target_arch in "${ARCHS[@]}"; do
  target_out="${OUT_DIR:-$ROOT_DIR/dist/$target_arch}"
  mkdir -p "$target_out/bin" "$target_out/systemd" "$target_out/etc/casaos" "$target_out/etc/pam.d" "$target_out/shell"

  echo "==> [2/4] Compilando binarios Go (linux/$target_arch, CGO_ENABLED=0, version=$VERSION, gateway=$GATEWAY_IMPL)..."
  build_go "$target_arch" "$target_out" "$GATEWAY_DIR"               "$GATEWAY_PKG"             "casaos-gateway"
  build_go "$target_arch" "$target_out" "upstream/CasaOS-MessageBus" "."                        "casaos-message-bus"
  build_go "$target_arch" "$target_out" "src/user-service"           "./cmd/toast-authd"        "toast-authd"
  build_go "$target_arch" "$target_out" "src/user-service"           "./cmd/toast-user-service" "casaos-user-service"
  build_go "$target_arch" "$target_out" "src/core-service"           "."                        "casaos"
  build_go "$target_arch" "$target_out" "src/core-service"           "./cmd/toast-updater"      "toast-updater"
  build_go "$target_arch" "$target_out" "src/app-management"         "."                        "casaos-app-management"
  build_go "$target_arch" "$target_out" "src/local-storage"          "."                        "casaos-local-storage"

  if [[ "$SKIP_UI" = false ]]; then
    mkdir -p "$target_out/www"
    rsync -a --delete "$UI_SRC/" "$target_out/www/"
  fi

  echo "==> [3/4] Empaquetando unidades systemd, configs y scripts ($target_arch)..."
  cp -f \
    "$GATEWAY_SERVICE_SRC" \
    "$ROOT_DIR/upstream/CasaOS-MessageBus/build/sysroot/usr/lib/systemd/system/casaos-message-bus.service" \
    "$ROOT_DIR/src/user-service/build/sysroot/usr/lib/systemd/system/toast-authd.service" \
    "$ROOT_DIR/src/user-service/build/sysroot/usr/lib/systemd/system/casaos-user-service.service" \
    "$ROOT_DIR/src/core-service/build/sysroot/usr/lib/systemd/system/casaos.service" \
    "$ROOT_DIR/src/app-management/build/sysroot/usr/lib/systemd/system/casaos-app-management.service" \
    "$ROOT_DIR/src/local-storage/build/sysroot/usr/lib/systemd/system/casaos-local-storage.service" \
    "$target_out/systemd/"

  cp -f "$GATEWAY_CONF_SRC"                                                                         "$target_out/etc/casaos/gateway.ini"
  cp -f "$ROOT_DIR/upstream/CasaOS-MessageBus/build/sysroot/etc/casaos/message-bus.conf.sample"    "$target_out/etc/casaos/message-bus.conf"
  cp -f "$ROOT_DIR/src/user-service/build/sysroot/etc/casaos/user-service.conf.sample"             "$target_out/etc/casaos/user-service.conf"
  cp -f "$ROOT_DIR/src/core-service/build/sysroot/etc/casaos/casaos.conf.sample"                   "$target_out/etc/casaos/casaos.conf"
  cp -f "$ROOT_DIR/src/app-management/build/sysroot/etc/casaos/app-management.conf.sample"         "$target_out/etc/casaos/app-management.conf"
  cp -f "$ROOT_DIR/src/local-storage/build/sysroot/etc/casaos/local-storage.conf.sample"           "$target_out/etc/casaos/local-storage.conf"

  cp -f "$ROOT_DIR/src/user-service/build/sysroot/etc/pam.d/pwauth" "$target_out/etc/pam.d/pwauth"
  rsync -a --delete "$ROOT_DIR/src/core-service/build/sysroot/usr/share/casaos/shell/" "$target_out/shell/"

  echo "==> [4/4] Generando manifest.txt ($target_arch)..."
  {
    echo "built_at=$BUILT_AT"
    echo "git_commit=$GIT_COMMIT"
    echo "version=$VERSION"
    echo "gateway_impl=$GATEWAY_IMPL"
    echo "arch=linux/$target_arch"
    (cd "$target_out/bin" && sha256sum *)
  } > "$target_out/manifest.txt"

  echo "Build listo en: $target_out"
  ls -lh "$target_out/bin"
done

if [[ "$MAKE_RELEASE" = true ]]; then
  RELEASE_DIR="$ROOT_DIR/dist/release"
  mkdir -p "$RELEASE_DIR"
  echo ""
  echo "==> Empaquetando release en $RELEASE_DIR..."
  for target_arch in "${ARCHS[@]}"; do
    target_out="${OUT_DIR:-$ROOT_DIR/dist/$target_arch}"
    tarball="$RELEASE_DIR/toastos-${VERSION}-linux-${target_arch}.tar.gz"
    tar -czf "$tarball" -C "$target_out" .
    echo "  -> $tarball"
  done

  cat > "$RELEASE_DIR/version.json" <<EOF
{"data":{"version":"${VERSION}","min_version":"${MIN_VERSION}","change_log":"ToastOS ${VERSION} (dev build)"}}
EOF

  if [[ -f "$TOASTOS_DIR/scripts/install.sh" ]]; then
    install -m 0755 "$TOASTOS_DIR/scripts/install.sh" "$RELEASE_DIR/install.sh"
    if [[ -n "$EMBED_PUBKEY_HEX" ]]; then
      sed -i "s|^EMBEDDED_PUBKEY_HEX=\"\"|EMBEDDED_PUBKEY_HEX=\"${EMBED_PUBKEY_HEX}\"|" "$RELEASE_DIR/install.sh"
    fi
  fi
  if [[ -f "$TOASTOS_DIR/news.json" ]]; then
    cp -f "$TOASTOS_DIR/news.json" "$RELEASE_DIR/news.json"
  fi
  if [[ -f "$TOASTOS_DIR/recommended-apps.json" ]]; then
    cp -f "$TOASTOS_DIR/recommended-apps.json" "$RELEASE_DIR/recommended-apps.json"
  fi

  (cd "$RELEASE_DIR" && sha256sum "toastos-${VERSION}-linux-"*.tar.gz > SHA256SUMS)

  if [[ -n "$SIGN_KEY" ]]; then
    if [[ ! -f "$SIGN_KEY" ]]; then
      echo "Error: no existe --sign-key: $SIGN_KEY" >&2
      exit 1
    fi
    echo "  -> Firmando version.json y SHA256SUMS con Ed25519..."
    (cd "$ROOT_DIR/src/core-service" && go run ./cmd/toast-updater sign --key "$SIGN_KEY" --file "$RELEASE_DIR/version.json")
    (cd "$ROOT_DIR/src/core-service" && go run ./cmd/toast-updater sign --key "$SIGN_KEY" --file "$RELEASE_DIR/SHA256SUMS")
  fi

  echo "  -> $RELEASE_DIR/version.json"
  echo "  -> $RELEASE_DIR/SHA256SUMS"
  ls -lh "$RELEASE_DIR"
fi
