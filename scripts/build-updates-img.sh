#!/usr/bin/env bash
# ==============================================================================
# build-updates-img.sh
# ==============================================================================
# Genera un archivo `updates.img` (cpio comprimido con gzip) para Anaconda.
#
# Qué resuelve:
#   En instalaciones con Full Disk Encryption (FDE) y /boot cifrado dentro de
#   LUKS2, Anaconda rechaza el esquema si `encryption_support = False` en:
#     /usr/lib64/python3.*/site-packages/pyanaconda/modules/storage/bootloader/base.py
#
#   Parchear ese archivo en `%pre` llega demasiado tarde porque el módulo de
#   storage de Anaconda ya arrancó, y matar su proceso reinicia y destruye el
#   particionado definido en Kickstart.
#
#   Este `updates.img` inyecta una unidad systemd oneshot que corre ANTES de
#   `anaconda-pre.service`, `anaconda.service` y `anaconda-direct.service`,
#   aplicando el parche antes de que Python cargue el módulo de storage.
#   Es independiente de la versión de Fedora/Python (3.13, 3.14, 3.15, etc.).
#
# Uso en la línea de comandos del kernel (GRUB del Netinstaller):
#   inst.ks=<url-o-hd>/kickstart-fde.cfg inst.updates=<url-o-hd>/updates.img
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_PATH="${1:-${SCRIPT_DIR}/../updates.img}"
OUT_PATH="$(realpath -m "$OUT_PATH")"

for cmd in cpio gzip find; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Falta el comando requerido '$cmd'." >&2
        exit 1
    fi
done

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

UNIT_DIR="${WORKDIR}/usr/lib/systemd/system"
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

mkdir -p "$(dirname "$OUT_PATH")"
(
    cd "$WORKDIR"
    find . -mindepth 1 -print | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet | gzip -9 > "$OUT_PATH"
)

echo "Generado correctamente: ${OUT_PATH}"
echo "Contenido del archivo:"
gzip -dc "$OUT_PATH" | cpio -tv --quiet
