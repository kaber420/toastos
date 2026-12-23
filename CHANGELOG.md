# Changelog

All notable changes to ToastOS / ToastNMS are documented in this file.

## [Unreleased] - 2026-12-21

### Added
- **Samba endurecido (`core-service`, `ui`)**:
  - Gestión de servicio (`smbd`/`nmbd`) con toggle On/Off, selección de interfaces (`bind interfaces only = yes`, `lo` siempre incluido), `server min protocol = SMB3` por defecto (opción `SMB2`) y `smb encrypt = desired` (opciones `required`/`off`).
  - Validación atómica con `testparm -s` antes de escribir `/etc/samba/smb.conf` y `/etc/samba/smb.toast.conf` y recargar `smbd`.
  - Gestión de usuarios SMB del grupo `toastsmb` (`pdbedit -L`, `smbpasswd -s -a/-e/-x`) y ACLs por carpeta (`valid_users`, `read_only_users`, `guest_ok = no` por defecto).
  - Panel `SambaPanel.vue` en `TopBar.vue` y botón `Manage` en `ShareListPage.vue`.
- **Control de SSH (`sshd`) (`core-service`, `ui`)**:
  - Drop-in gestionado en `/etc/ssh/sshd_config.d/99-toastos.conf` y config en `/etc/casaos/sshd.json` con validación `sshd -t` y rollback automático.
  - Toggle On/Off (incluyendo deshabilitar `ssh.socket` al apagar), puerto configurable, `PermitRootLogin`, `AllowGroups toastssh`, guardia anti-bloqueo para `PasswordAuthentication`, y 2FA SSH opcional en `/etc/pam.d/sshd`.
  - Gestor de `authorized_keys` (`0700`/`0600`, `chown` al usuario) y listado/cierre de sesiones `sshd:` activas.
  - Panel `SshPanel.vue` en `TopBar.vue`.
- **Visor de puertos abiertos y exposición (`core-service`, `ui`)**:
  - Endpoint `GET /v1/sys/ports/open` basado en `ss -tulnpH` con clasificación de exposición (`localhost`, `internal`, `all`) y mapeo best-effort a contenedores Docker.
  - Panel `OpenPortsPanel.vue` con búsqueda y filtro por exposición (unificado dentro de `SecurityPanel.vue` junto con SSH, `faillock` y `nftables`).
- **Panel Unificado de Seguridad (`core-service`, `ui`)**:
  - `faillock` y eventos de autenticación: `GET /v1/sys/security/faillock`, `POST /v1/sys/security/faillock/:username/reset` y `GET /v1/sys/security/auth-events` (`journalctl` filtrado para `sshd`, `pwauth`, `toast-authd`).
  - Firewall de gestión `nftables`: `GET/PUT /v1/sys/security/firewall`, `POST /v1/sys/security/firewall/confirm` y `POST /v1/sys/security/firewall/rollback` con tabla dedicada `inet toastos_mgmt` solo en `hook input`, validación `nft -c -f -`, persistencia en `/etc/casaos/firewall.json` y `/etc/nftables.d/99-toastos-mgmt.nft`, y rollback automático (30–60 s, default 45 s).
  - `SecurityPanel.vue` con pestañas **Puertos**, **SSH**, **Bloqueos** y **Firewall** (embebiendo `OpenPortsPanel.vue` y `SshPanel.vue`), unificando los accesos `SSH (sshd)` y `Open Ports` de `TopBar.vue` en una sola entrada **Security**.
- **VLANs 802.1Q sobre NetworkManager (`core-service`, `ui`)** y soporte de gestión ZeroTier.

### Changed
- `scripts/deploy.sh`: en instalaciones limpias (sin `/etc/samba/smb.toast.conf`), deshabilita y detiene `smbd`/`nmbd` al instalar el paquete `samba`.
- Samba: eliminados `os.Chmod(..., 0777)`, `force user = root`, `guest ok = Yes` por defecto y llamadas a `helper.sh RestartSMBD`.
- Eliminadas las llamadas activas restantes a `helper.sh` y `local-storage-helper.sh` en Go (`GetSysInfo`, `SetPort53State`, `SetIpForwardState` en `src/core-service/service/system.go`; `USB_Start_Auto`, `USB_Stop_Auto` en `src/local-storage/service/usb.go`; `UDEVILUmount`, `do_mount` en `src/local-storage/service/disk.go`), migradas a Go nativo y `os/exec` directo.
