#!/usr/bin/env bash
# ==============================================================================
# post-install.sh
# ==============================================================================
# Unified first-boot post-installation script (run INSIDE the booted Fedora
# installation with sudo — NOT inside an Anaconda chroot).
#
# Automatically detects whether / resides on a LUKS2 container (FDE) or plain
# Btrfs and completes the SysGuides setup steps:
#   - [FDE only] Verifies/adds PBKDF2 (GRUB) and Argon2id (SysGuides) keyslots
#   - [FDE only] Enrolls TPM2 or a 4 KiB keyfile + dracut --regenerate-all --force
#   - [FDE only] Verifies GRUB cryptomount and installs SysGuides/sysguides-grub-cryptomount-fix
#   - [Both]     Verifies/adds compress=zstd:1 in /etc/fstab (idempotent)
#   - [Both]     Offers optional zstd recompression of / and /home
#   - [Both]     Installs Snapper, grub-btrfs, and Btrfs Assistant (SysGuides/sysguides-snapper-fedora)
# ==============================================================================
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "ERROR: Please run this script with sudo: sudo $0" >&2
    exit 1
fi

if ! command -v git >/dev/null 2>&1; then
    echo "Installing 'git'..."
    dnf install -y git
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Detect whether root resides on a LUKS2 container
ROOT_SRC="$(findmnt -n -o SOURCE / | sed 's/\[.*\]//')"
LUKS_DEV=""
if command -v cryptsetup >/dev/null 2>&1; then
    LUKS_DEV="$(cryptsetup status "$ROOT_SRC" 2>/dev/null | awk '/device:/ {print $2}' || true)"
fi

IS_FDE=0
LUKS_UUID=""
if [ -n "$LUKS_DEV" ]; then
    IS_FDE=1
    LUKS_UUID="$(cryptsetup luksUUID "$LUKS_DEV")"
fi

echo "======================================================================"
if [ "$IS_FDE" -eq 1 ]; then
    echo " Fedora Post-Install — Detected mode: FDE (LUKS2 + Btrfs)"
    echo " LUKS2 device : ${LUKS_DEV}"
    echo " UUID         : ${LUKS_UUID}"
else
    echo " Fedora Post-Install — Detected mode: Unencrypted Btrfs"
    echo " Root device  : ${ROOT_SRC}"
fi
echo "======================================================================"

# ==============================================================================
# FDE SECTION: LUKS2 keyslots, TPM2/Keyfile, GRUB cryptomount + fix
# ==============================================================================
if [ "$IS_FDE" -eq 1 ]; then
    echo ""
    echo "[FDE 1/3] Checking LUKS2 keyslots..."
    DUMP_OUT="$(cryptsetup luksDump "$LUKS_DEV")"
    HAS_PBKDF2=0
    HAS_ARGON2ID=0
    echo "$DUMP_OUT" | grep -qi 'PBKDF:.*pbkdf2' && HAS_PBKDF2=1
    echo "$DUMP_OUT" | grep -qi 'PBKDF:.*argon2id' && HAS_ARGON2ID=1

    if [ "$HAS_PBKDF2" -eq 0 ]; then
        echo "  -> Missing PBKDF2 keyslot for GRUB. Adding it now (500000 iterations)..."
        cryptsetup luksAddKey "$LUKS_DEV" --pbkdf pbkdf2 --pbkdf-force-iterations 500000
    else
        echo "  -> OK: PBKDF2 keyslot present."
    fi

    if [ "$HAS_ARGON2ID" -eq 0 ]; then
        echo "  -> No Argon2id keyslot detected (only PBKDF2 active)."
        read -rp "Add an additional Argon2id keyslot (recommended by SysGuides)? [Y/n]: " ADD_ARGON
        if [[ ! "${ADD_ARGON:-Y}" =~ ^[nN]$ ]]; then
            echo "  -> Enter your current passphrase, then the passphrase for Argon2id (may be the same):"
            cryptsetup luksAddKey "$LUKS_DEV" --pbkdf argon2id
        fi
    else
        echo "  -> OK: Argon2id keyslot present."
    fi

    echo ""
    echo "[FDE 2/3] Automatic initramfs unlock (avoids entering passphrase twice at boot):"
    echo "  1) TPM2 (recommended if your hardware/VM has TPM 2.0)"
    echo "  2) 4 KiB keyfile in /etc/cryptsetup-keys.d (embedded inside encrypted initramfs)"
    echo "  3) Skip for now"
    if command -v systemd-cryptenroll >/dev/null 2>&1; then
        echo ""
        echo "Detected TPM2 devices:"
        systemd-cryptenroll --tpm2-device=list 2>/dev/null || echo "  (none detected)"
    fi
    echo ""
    read -rp "Choose an option [1/2/3]: " UNLOCK_CHOICE
    NEED_DRACUT=0

    case "${UNLOCK_CHOICE:-3}" in
        1)
            echo "  -> Enrolling TPM2 on ${LUKS_DEV}..."
            systemd-cryptenroll --tpm2-device=auto "$LUKS_DEV"
            systemd-cryptenroll "$LUKS_DEV" || true
            NEED_DRACUT=1
            ;;
        2)
            KEYFILE="/etc/cryptsetup-keys.d/luks-${LUKS_UUID}.key"
            echo "  -> Generating 4 KiB keyfile at ${KEYFILE}..."
            mkdir -p /etc/cryptsetup-keys.d
            dd if=/dev/random of="$KEYFILE" bs=512 count=8 status=none
            chmod 0400 "$KEYFILE"
            echo "  -> Adding keyfile to LUKS2 container (PBKDF2 500000 iterations)..."
            cryptsetup luksAddKey --pbkdf pbkdf2 --pbkdf-force-iterations 500000 "$LUKS_DEV" "$KEYFILE"
            printf 'install_items+=" %s "\n' "$KEYFILE" > /etc/dracut.conf.d/cryptodisk.conf
            NEED_DRACUT=1
            ;;
        *)
            echo "  -> Skipped."
            ;;
    esac

    if [ "$NEED_DRACUT" -eq 1 ]; then
        echo "  -> Regenerating all initramfs images with dracut..."
        dracut --regenerate-all --force
    fi

    echo ""
    echo "[FDE 3/3] Checking GRUB cryptomount and installing sysguides-grub-cryptomount-fix..."
    GRUB_CHANGED=0
    if ! grep -q '^GRUB_PRELOAD_MODULES=' /etc/default/grub; then
        echo 'GRUB_PRELOAD_MODULES="cryptodisk luks"' >> /etc/default/grub
        GRUB_CHANGED=1
    fi
    if ! grep -q '^GRUB_ENABLE_CRYPTODISK=' /etc/default/grub; then
        echo 'GRUB_ENABLE_CRYPTODISK=y' >> /etc/default/grub
        GRUB_CHANGED=1
    fi
    if [ "$GRUB_CHANGED" -eq 1 ]; then
        grub2-mkconfig -o /boot/grub2/grub.cfg
    fi

    GRUB_EFI_CFG="/boot/efi/EFI/fedora/grub.cfg"
    if [ -f "$GRUB_EFI_CFG" ] && ! grep -q "cryptomount -u" "$GRUB_EFI_CFG"; then
        sed -i.bkp "1i cryptomount -u ${LUKS_UUID//-/}" "$GRUB_EFI_CFG"
        echo "  -> Added 'cryptomount -u ${LUKS_UUID//-/}' to the top of ${GRUB_EFI_CFG}."
    else
        echo "  -> OK: cryptomount line present in ${GRUB_EFI_CFG}."
    fi

    read -rp "Install SysGuides/sysguides-grub-cryptomount-fix now? [Y/n]: " DO_CRYPTFIX
    if [[ ! "${DO_CRYPTFIX:-Y}" =~ ^[nN]$ ]]; then
        git clone https://github.com/SysGuides/sysguides-grub-cryptomount-fix.git "${WORKDIR}/sysguides-grub-cryptomount-fix"
        chmod +x "${WORKDIR}/sysguides-grub-cryptomount-fix/install.sh" "${WORKDIR}/sysguides-grub-cryptomount-fix/uninstall.sh"
        (cd "${WORKDIR}/sysguides-grub-cryptomount-fix" && ./install.sh)
        systemctl status cryptomount-check.path --no-pager || true
    fi
fi

# ==============================================================================
# COMMON SECTION: Btrfs transparent compression + Snapper / grub-btrfs
# ==============================================================================
echo ""
echo "[Btrfs 1/2] Checking transparent compression (compress=zstd:1) in /etc/fstab..."
if grep -q ' btrfs ' /etc/fstab && grep ' btrfs ' /etc/fstab | grep -qv 'compress='; then
    cp -a /etc/fstab /etc/fstab.bkp
    sed -i '/ btrfs / { /compress=/! s/subvol=[^ ,]*/&,compress=zstd:1/; }' /etc/fstab
    echo "  -> Added compress=zstd:1 to /etc/fstab (backup at /etc/fstab.bkp)."
else
    echo "  -> OK: All Btrfs entries already have compression enabled."
fi

echo ""
echo "Current Btrfs subvolumes:"
btrfs subvolume list /

echo ""
read -rp "Recompress existing files on / and /home with zstd now? (optional) [y/N]: " DO_DEFRAG
if [[ "${DO_DEFRAG:-N}" =~ ^[yY]$ ]]; then
    btrfs filesystem defragment -r -v -czstd / || true
    btrfs filesystem defragment -r -v -czstd /home || true
fi

echo ""
echo "[Btrfs 2/2] Snapper, grub-btrfs, and Btrfs Assistant (SysGuides/sysguides-snapper-fedora)..."
read -rp "Clone and run SysGuides/sysguides-snapper-fedora now? [Y/n]: " DO_SNAPPER
if [[ ! "${DO_SNAPPER:-Y}" =~ ^[nN]$ ]]; then
    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
        chmod 0755 "${WORKDIR}"
        git clone https://github.com/SysGuides/sysguides-snapper-fedora.git "${WORKDIR}/sysguides-snapper-fedora"
        chmod +x "${WORKDIR}/sysguides-snapper-fedora/install.sh"
        chown -R "${SUDO_USER}:${SUDO_USER}" "${WORKDIR}/sysguides-snapper-fedora"
        (cd "${WORKDIR}/sysguides-snapper-fedora" && sudo -u "${SUDO_USER}" ./install.sh)
        echo ""
        echo "Snapper verification:"
        snapper ls || true
        snapper -c home ls || true
    else
        echo "  -> NOTE: sysguides-snapper-fedora/install.sh must run as a normal user (not root)."
        echo "     Run it manually as your user:"
        echo "       git clone https://github.com/SysGuides/sysguides-snapper-fedora && cd sysguides-snapper-fedora && chmod +x install.sh && ./install.sh"
    fi
fi

echo ""
echo "======================================================================"
echo " Post-installation complete. Reboot to verify all changes."
echo "======================================================================"
