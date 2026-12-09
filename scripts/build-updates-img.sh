#!/usr/bin/env bash
# ==============================================================================
# build-updates-img.sh
# ==============================================================================
# Genera dos artefactos reproducibles para habilitar /boot cifrado en Anaconda:
#   1. `updates.img` (cpio + gzip)          -> para `inst.updates=...`
#   2. `ventoy-updates.tar.gz` (ustar + gz) -> para el plugin `injection` de Ventoy
#
# Qué resuelven:
#   En instalaciones con Full Disk Encryption (FDE) y /boot cifrado dentro de
#   LUKS2, Anaconda rechaza el esquema si `encryption_support = False` en:
#     /usr/lib64/python3.*/site-packages/pyanaconda/modules/storage/bootloader/base.py
#
#   Ambos artefactos colocan la unidad systemd `anaconda-enable-boot-encryption.service`
#   en el overlay `/updates` del initramfs para que Dracut (`apply-live-updates.sh`)
#   la copie a `$NEWROOT` ANTES de `switch_root`. La unidad corre ANTES de
#   `anaconda-pre.service`, `anaconda.service` y `anaconda-direct.service`,
#   aplicando el parche antes de que Python cargue el módulo de storage.
#   Es independiente de la versión de Fedora/Python (3.13, 3.14, 3.15, etc.).
#
# Uso:
#   ./scripts/build-updates-img.sh [ruta-updates.img] [ruta-ventoy-updates.tar.gz]
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

UPDATES_IMG="${1:-${REPO_ROOT}/updates.img}"
VENTOY_TGZ="${2:-${REPO_ROOT}/ventoy-updates.tar.gz}"
UPDATES_IMG="$(realpath -m "$UPDATES_IMG")"
VENTOY_TGZ="$(realpath -m "$VENTOY_TGZ")"

for cmd in cpio gzip tar find; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Falta el comando requerido '$cmd'." >&2
        exit 1
    fi
done

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Construir árbol bajo ${WORKDIR}/updates/ para compartirlo entre cpio y tar
STAGE_DIR="${WORKDIR}/updates"
UNIT_DIR="${STAGE_DIR}/usr/lib/systemd/system"
WANTS_DIR="${UNIT_DIR}/anaconda.target.wants"
mkdir -p "$WANTS_DIR"

cat > "${UNIT_DIR}/anaconda-enable-boot-encryption.service" <<'EOF'
[Unit]
Description=Enable encrypted /boot support in Anaconda storage bootloader module
DefaultDependencies=no
After=local-fs.target
Before=anaconda-pre.service anaconda.service anaconda-direct.service anaconda-sshd.service anaconda.target

[Service]
Type=oneshot
ExecStart=/usr/bin/bash -c 'for f in /usr/lib64/python3.*/site-packages/pyanaconda/modules/storage/bootloader/base.py; do [ -f "$f" ] && sed -i.bkp "s/encryption_support = False/encryption_support = True/" "$f"; done'
RemainAfterExit=yes

[Install]
WantedBy=anaconda.target
EOF

chmod 0644 "${UNIT_DIR}/anaconda-enable-boot-encryption.service"
ln -s "../anaconda-enable-boot-encryption.service" \
      "${WANTS_DIR}/anaconda-enable-boot-encryption.service"

# 1. Generar updates.img (raíz = contenido de /updates, cpio newc + gzip, owner 0:0)
mkdir -p "$(dirname "$UPDATES_IMG")"
(
    cd "$STAGE_DIR"
    find . -mindepth 1 -print | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet | gzip -9 > "$UPDATES_IMG"
)

# 2. Generar ventoy-updates.tar.gz (raíz = updates/..., ustar compatible con BusyBox, owner 0:0)
mkdir -p "$(dirname "$VENTOY_TGZ")"
(
    cd "$WORKDIR"
    tar --format=ustar --owner=0 --group=0 -czf "$VENTOY_TGZ" updates
)

echo "=== Generado: ${UPDATES_IMG} ==="
gzip -dc "$UPDATES_IMG" | cpio -tv --quiet
echo ""
echo "=== Generado: ${VENTOY_TGZ} ==="
tar -tzvf "$VENTOY_TGZ"
