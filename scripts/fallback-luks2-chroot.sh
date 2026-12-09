#!/usr/bin/env bash
# ==============================================================================
# fallback-luks2-chroot.sh
# ==============================================================================
# FALLBACK script to run in Anaconda tty2 (or Live USB) AFTER installation
# completes and BEFORE rebooting, when NOT using the automated `kickstart-fde.cfg`
# + `updates.img` workflow.
#
# What it does:
#   1. Cleanly unmounts any stale Anaconda mounts and remounts subvol=root at
#      /mnt/sysroot, /boot/efi, and system bind mounts.
#   2. Runs inside chroot (with stdin connected to the real interactive TTY):
#      - Verifies/adds PBKDF2 keyslot (500000 iterations) for GRUB compatibility
#      - Optionally enrolls TPM2 or a 4 KiB keyfile in initramfs
#      - Configures GRUB_PRELOAD_MODULES, GRUB_ENABLE_CRYPTODISK, and cryptomount -u
#      - Ensures compress=zstd:1 in /etc/fstab (idempotent)
#      - Regenerates all initramfs images via `dracut --regenerate-all --force`
#
# NOTE: Snapper (`sysguides-snapper-fedora`) and `sysguides-grub-cryptomount-fix`
# require a live systemd/D-Bus session and should be run after first reboot via
# `sudo ./post-install.sh`.
# ==============================================================================
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "ERROR: Please run this script as root." >&2
    exit 1
fi

echo "======================================================================"
echo " Pre-Reboot Fallback: LUKS2 + GRUB cryptomount Setup (chroot)"
echo "======================================================================"

# 1. Detect LUKS2 container and active mapper
LUKS_DEV="$(blkid -t TYPE=crypto_LUKS -o device | head -n1 || true)"
if [ -z "$LUKS_DEV" ]; then
    echo "ERROR: No LUKS2 device detected." >&2
    exit 1
fi

LUKS_UUID="$(cryptsetup luksUUID "$LUKS_DEV")"
MAPPER_NAME="luks-${LUKS_UUID}"
MAPPER_DEV="/dev/mapper/${MAPPER_NAME}"

if [ ! -b "$MAPPER_DEV" ]; then
    ALT_MAPPER="$(lsblk -lnpo NAME,TYPE "$LUKS_DEV" | awk '$2 == "crypt" {print $1; exit}' || true)"
    if [ -n "$ALT_MAPPER" ] && [ -b "$ALT_MAPPER" ]; then
        MAPPER_DEV="$ALT_MAPPER"
    else
        echo "Container ${LUKS_DEV} is closed. Opening it as ${MAPPER_NAME}..."
        cryptsetup open "$LUKS_DEV" "$MAPPER_NAME"
    fi
fi

# Detect EFI partition on the same disk as LUKS_DEV
PARENT_DISK="$(lsblk -no PKNAME "$LUKS_DEV" 2>/dev/null | head -n1 || true)"
EFI_DEV=""
if [ -n "$PARENT_DISK" ]; then
    EFI_DEV="$(lsblk -lnpo NAME,FSTYPE "/dev/${PARENT_DISK}" | awk '$2 == "vfat" {print $1; exit}' || true)"
fi
if [ -z "$EFI_DEV" ]; then
    EFI_DEV="$(blkid -t TYPE=vfat -o device | head -n1 || true)"
fi

if [ -z "$EFI_DEV" ]; then
    echo "ERROR: Could not detect EFI partition (vfat)." >&2
    exit 1
fi

echo "LUKS2 device  : ${LUKS_DEV}"
echo "UUID          : ${LUKS_UUID}"
echo "Mapper        : ${MAPPER_DEV}"
echo "EFI partition : ${EFI_DEV}"
echo ""

# 2. Cleanly unmount and remount /mnt/sysroot
if mountpoint -q /mnt/sysroot 2>/dev/null; then
    echo "Unmounting /mnt/sysroot to ensure a clean mount tree..."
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

# 3. Write inner script so chroot executes with stdin connected to the real TTY
cat > "$INNER_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

LUKS_DEV="${LUKS_DEV}"
LUKS_UUID="${LUKS_UUID}"

echo "[1/5] Checking PBKDF2 keyslot for GRUB..."
if cryptsetup luksDump "\${LUKS_DEV}" | grep -qi 'PBKDF:.*pbkdf2'; then
    echo "  -> OK: PBKDF2 keyslot already present."
else
    echo "  -> Adding PBKDF2 keyslot (500000 iterations)..."
    cryptsetup luksAddKey "\${LUKS_DEV}" --pbkdf pbkdf2 --pbkdf-force-iterations 500000
fi

echo ""
echo "[2/5] Configuring GRUB (/etc/default/grub and /boot/efi/EFI/fedora/grub.cfg)..."
grep -q '^GRUB_PRELOAD_MODULES=' /etc/default/grub \
    || echo 'GRUB_PRELOAD_MODULES="cryptodisk luks"' >> /etc/default/grub
grep -q '^GRUB_ENABLE_CRYPTODISK=' /etc/default/grub \
    || echo 'GRUB_ENABLE_CRYPTODISK=y' >> /etc/default/grub

grub2-mkconfig -o /boot/grub2/grub.cfg

GRUB_EFI_CFG="/boot/efi/EFI/fedora/grub.cfg"
if [ -f "\${GRUB_EFI_CFG}" ] && ! grep -q "cryptomount -u" "\${GRUB_EFI_CFG}"; then
    sed -i.bkp "1i cryptomount -u \${LUKS_UUID//-/}" "\${GRUB_EFI_CFG}"
    echo "  -> Added 'cryptomount -u \${LUKS_UUID//-/}' to \${GRUB_EFI_CFG}."
else
    echo "  -> OK: \${GRUB_EFI_CFG} already contains cryptomount."
fi

echo ""
echo "[3/5] Ensuring compress=zstd:1 in /etc/fstab..."
if grep -q ' btrfs ' /etc/fstab && grep ' btrfs ' /etc/fstab | grep -qv 'compress='; then
    cp -a /etc/fstab /etc/fstab.bkp
    sed -i '/ btrfs / { /compress=/! s/subvol=[^ ,]*/&,compress=zstd:1/; }' /etc/fstab
    echo "  -> Added compress=zstd:1 to /etc/fstab."
else
    echo "  -> OK: /etc/fstab already has compression configured."
fi

echo ""
echo "[4/5] Automatic initramfs unlock (optional now; also available in post-install.sh):"
echo "  1) TPM2"
echo "  2) 4 KiB keyfile in /etc/cryptsetup-keys.d"
echo "  3) Skip for now (configure after first reboot with post-install.sh)"
if command -v systemd-cryptenroll >/dev/null 2>&1; then
    systemd-cryptenroll --tpm2-device=list 2>/dev/null || true
fi
read -rp "Choose an option [1/2/3]: " UNLOCK_CHOICE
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
        echo "  -> Skipped for now."
        ;;
esac

echo ""
echo "[5/5] Regenerating all installed initramfs images (dracut --regenerate-all --force)..."
dracut --regenerate-all --force
EOF

chmod 0700 "$INNER_SCRIPT"
chroot /mnt/sysroot /bin/bash /tmp/luks2-chroot-inner.sh

echo ""
echo "======================================================================"
echo " Chroot setup complete and unmounted cleanly."
echo " You can now run 'reboot'."
echo " After logging into Fedora, run: sudo ./post-install.sh"
echo " (to install sysguides-grub-cryptomount-fix and sysguides-snapper-fedora)"
echo "======================================================================"
