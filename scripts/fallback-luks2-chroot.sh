#!/usr/bin/env bash
# ==============================================================================
# fallback-luks2-chroot.sh
# ==============================================================================
# Script de FALLBACK para ejecutar en tty2 (o Live USB) DESPUÉS de finalizar la
# instalación de Anaconda y ANTES de reiniciar, cuando NO se utilizó el flujo
# automatizado de `kickstart-fde.cfg` + `updates.img`.
#
# Qué realiza:
#   1. Desmonta montajes inconsistentes de Anaconda y remonta limpiamente
#      subvol=root en /mnt/sysroot, /boot/efi y bind mounts del sistema.
#   2. Ejecuta dentro del chroot (con stdin conectado a la TTY real):
#      - Verifica/agrega keyslot PBKDF2 (500000 iter.) para compatibilidad GRUB
#      - Opcionalmente enrola TPM2 o Keyfile de 4KiB en initramfs
#      - Configura GRUB_PRELOAD_MODULES, GRUB_ENABLE_CRYPTODISK y cryptomount -u
#      - Garantiza compress=zstd:1 en /etc/fstab (idempotente)
#      - Regenera todos los initramfs con `dracut --regenerate-all --force`
#
# NOTA: Snapper (`sysguides-snapper-fedora`) y `sysguides-grub-cryptomount-fix`
# requieren systemd/D-Bus reales, por lo que deben ejecutarse tras el primer
# reinicio con `sudo ./post-install.sh`.
# ==============================================================================
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "ERROR: Ejecutá este script como root." >&2
    exit 1
fi

echo "======================================================================"
echo " Fallback Pre-Reinicio: Configuración LUKS2 + GRUB cryptomount (chroot)"
echo "======================================================================"

# 1. Detectar contenedor LUKS2 y mapper abierto
LUKS_DEV="$(blkid -t TYPE=crypto_LUKS -o device | head -n1 || true)"
if [ -z "$LUKS_DEV" ]; then
    echo "ERROR: No se detectó ningún dispositivo LUKS2." >&2
    exit 1
fi

LUKS_UUID="$(cryptsetup luksUUID "$LUKS_DEV")"
MAPPER_NAME="luks-${LUKS_UUID}"
MAPPER_DEV="/dev/mapper/${MAPPER_NAME}"

if [ ! -b "$MAPPER_DEV" ]; then
    # Buscar si está abierto con otro nombre de mapper
    ALT_MAPPER="$(lsblk -lnpo NAME,TYPE "$LUKS_DEV" | awk '$2 == "crypt" {print $1; exit}' || true)"
    if [ -n "$ALT_MAPPER" ] && [ -b "$ALT_MAPPER" ]; then
        MAPPER_DEV="$ALT_MAPPER"
    else
        echo "El contenedor ${LUKS_DEV} está cerrado. Abriéndolo como ${MAPPER_NAME}..."
        cryptsetup open "$LUKS_DEV" "$MAPPER_NAME"
    fi
fi

# Detectar partición EFI en el mismo disco que LUKS_DEV
PARENT_DISK="$(lsblk -no PKNAME "$LUKS_DEV" 2>/dev/null | head -n1 || true)"
EFI_DEV=""
if [ -n "$PARENT_DISK" ]; then
    EFI_DEV="$(lsblk -lnpo NAME,FSTYPE "/dev/${PARENT_DISK}" | awk '$2 == "vfat" {print $1; exit}' || true)"
fi
if [ -z "$EFI_DEV" ]; then
    EFI_DEV="$(blkid -t TYPE=vfat -o device | head -n1 || true)"
fi

if [ -z "$EFI_DEV" ]; then
    echo "ERROR: No se detectó la partición EFI (vfat)." >&2
    exit 1
fi

echo "Dispositivo LUKS2 : ${LUKS_DEV}"
echo "UUID              : ${LUKS_UUID}"
echo "Mapper            : ${MAPPER_DEV}"
echo "Partición EFI     : ${EFI_DEV}"
echo ""

# 2. Desmontar de forma limpia y remontar /mnt/sysroot correctamente
if mountpoint -q /mnt/sysroot 2>/dev/null; then
    echo "Desmontando /mnt/sysroot para asegurar montaje limpio..."
    umount -R /mnt/sysroot || umount -Rl /mnt/sysroot
fi

mkdir -p /mnt/sysroot
mount -o subvol=root "$MAPPER_DEV" /mnt/sysroot
mkdir -p /mnt/sysroot/boot/efi
mount "$EFI_DEV" /mnt/sysroot/boot/efi

for fs in dev proc sys run; do
    mount --bind "/$fs" "/mnt/sysroot/$fs"
done
mount --bind /dev/pts /mnt/sysroot/dev/pts
mount --bind /dev/shm /mnt/sysroot/dev/shm

INNER_SCRIPT="/mnt/sysroot/tmp/luks2-chroot-inner.sh"
cleanup() {
    rm -f "$INNER_SCRIPT" 2>/dev/null || true
    umount -R /mnt/sysroot 2>/dev/null || true
}
trap cleanup EXIT

# 3. Escribir script interno para ejecutar con stdin interactivo conectado a la TTY
cat > "$INNER_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

LUKS_DEV="${LUKS_DEV}"
LUKS_UUID="${LUKS_UUID}"

echo "[1/5] Verificando keyslot PBKDF2 para GRUB..."
if cryptsetup luksDump "\${LUKS_DEV}" | grep -qi 'PBKDF:.*pbkdf2'; then
    echo "  -> OK: Ya existe un keyslot PBKDF2."
else
    echo "  -> Agregando keyslot PBKDF2 (500000 iteraciones)..."
    cryptsetup luksAddKey "\${LUKS_DEV}" --pbkdf pbkdf2 --pbkdf-force-iterations 500000
fi

echo ""
echo "[2/5] Configurando GRUB (/etc/default/grub y /boot/efi/EFI/fedora/grub.cfg)..."
grep -q '^GRUB_PRELOAD_MODULES=' /etc/default/grub \
    || echo 'GRUB_PRELOAD_MODULES="cryptodisk luks"' >> /etc/default/grub
grep -q '^GRUB_ENABLE_CRYPTODISK=' /etc/default/grub \
    || echo 'GRUB_ENABLE_CRYPTODISK=y' >> /etc/default/grub

grub2-mkconfig -o /boot/grub2/grub.cfg

GRUB_EFI_CFG="/boot/efi/EFI/fedora/grub.cfg"
if [ -f "\${GRUB_EFI_CFG}" ] && ! grep -q "cryptomount -u" "\${GRUB_EFI_CFG}"; then
    sed -i.bkp "1i cryptomount -u \${LUKS_UUID//-/}" "\${GRUB_EFI_CFG}"
    echo "  -> Se agregó 'cryptomount -u \${LUKS_UUID//-/}' a \${GRUB_EFI_CFG}."
else
    echo "  -> OK: \${GRUB_EFI_CFG} ya contiene cryptomount."
fi

echo ""
echo "[3/5] Garantizando compress=zstd:1 en /etc/fstab..."
if grep -q ' btrfs ' /etc/fstab && grep ' btrfs ' /etc/fstab | grep -qv 'compress='; then
    cp -a /etc/fstab /etc/fstab.bkp
    sed -i '/ btrfs / { /compress=/! s/subvol=[^ ,]*/&,compress=zstd:1/; }' /etc/fstab
    echo "  -> Se agregó compress=zstd:1 en /etc/fstab."
else
    echo "  -> OK: /etc/fstab ya tiene compresión configurada."
fi

echo ""
echo "[4/5] Desbloqueo automático de initramfs (opcional ahora, también disponible en post-install.sh):"
echo "  1) TPM2"
echo "  2) Keyfile de 4KiB en /etc/cryptsetup-keys.d"
echo "  3) Omitir ahora (lo configurás tras el primer boot con post-install.sh)"
if command -v systemd-cryptenroll >/dev/null 2>&1; then
    systemd-cryptenroll --tpm2-device=list 2>/dev/null || true
fi
read -rp "Elegí una opción [1/2/3]: " UNLOCK_CHOICE
case "\${UNLOCK_CHOICE:-3}" in
    1)
        systemd-cryptenroll --tpm2-device=auto "\${LUKS_DEV}"
        systemd-cryptenroll "\${LUKS_DEV}" || true
        ;;
    2)
        KEYFILE="/etc/cryptsetup-keys.d/luks-\${LUKS_UUID}.key"
        mkdir -p /etc/cryptsetup-keys.d
        dd if=/dev/random of="\${KEYFILE}" bs=512 count=8 status=none
        chmod 0400 "\${KEYFILE}"
        cryptsetup luksAddKey --pbkdf pbkdf2 --pbkdf-force-iterations 500000 "\${LUKS_DEV}" "\${KEYFILE}"
        printf 'install_items+=" %s "\n' "\${KEYFILE}" > /etc/dracut.conf.d/cryptodisk.conf
        ;;
    *)
        echo "  -> Paso omitido por ahora."
        ;;
esac

echo ""
echo "[5/5] Regenerando todos los initramfs instalados (dracut --regenerate-all --force)..."
dracut --regenerate-all --force
EOF

chmod 0700 "$INNER_SCRIPT"
chroot /mnt/sysroot /bin/bash /tmp/luks2-chroot-inner.sh

echo ""
echo "======================================================================"
echo " Chroot finalizado y desmontado limpiamente."
echo " Ahora podés reiniciar ('reboot')."
echo " Tras iniciar sesión en Fedora, ejecutá: sudo ./post-install.sh"
echo " (para instalar sysguides-grub-cryptomount-fix y sysguides-snapper-fedora)"
echo "======================================================================"
