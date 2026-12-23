# ToastOS

Sistema operativo y plataforma de gestión de red modular basada en la arquitectura de microservicios de CasaOS, orientada a SBCs (ARM64) y servidores x86_64.

## Contenido del Repositorio

- `appstore/`: Definiciones de aplicaciones y plantillas Docker Compose del catálogo oficial.
- `scripts/`: Instalador (`install.sh`), compilación cruzada (`build.sh`) y herramientas de despliegue (`deploy.sh`).
- `news.json`: Feed de noticias servido al dashboard (`/v1/sys/news`).
- `recommended-apps.json`: Lista curada de apps recomendadas para el carrusel (`/v1/sys/recommended-apps`).
- `CHANGELOG.md`: Registro de cambios y versiones.

## Uso Básico

### Compilación y empaquetado
```bash
./scripts/build.sh --arch arm64
./scripts/build.sh --arch all --release
```

### Despliegue en SBC
```bash
./scripts/deploy.sh --host <IP_SBC> --user root
```

### Feeds JSON (raw)
- Noticias: `https://raw.githubusercontent.com/kaber420/toastos/main/news.json`
- Apps recomendadas: `https://raw.githubusercontent.com/kaber420/toastos/main/recommended-apps.json`
