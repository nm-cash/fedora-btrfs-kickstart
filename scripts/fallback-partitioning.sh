#!/usr/bin/env bash
# ==============================================================================
# fallback-partitioning.sh
# ==============================================================================
# Interactive manual partitioning script (FALLBACK for Anaconda tty2 or a
# Workstation Live USB when NOT using the automated Kickstart + updates.img flow).
#
# Creates the exact SysGuides disk and Btrfs layout:
#   - GPT partition table
#   - Partition 1: 1 GiB EFI System Partition (FAT32, label ESP)
#   - Partition 2: Remaining space -> LUKS2 (optional) + Btrfs (label FEDORA)
#   - Flat top-level (ID 5) subvolumes:
#       root, home, opt, cache, log, spool, tmp, containers, flatpak, libvirt
#       + Display Manager subvolume(s) based on selected Desktop Environment:
#         * GNOME      -> gdm (/var/lib/gdm)
#         * KDE Plasma -> plasmalogin (/var/lib/plasmalogin)
#         * XFCE       -> lightdm (/var/lib/lightdm) & lightdm-data (/var/lib/lightdm-data)
# ==============================================================================
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "ERROR: Please run this script as root." >&2
    exit 1
fi

udevadm trigger --subsystem-match=block || true
udevadm settle || true

# 1. Detect internal candidate disks (excluding USB and Ventoy devices)
EXCLUDED_DISKS=""
while IFS= read -r line; do
    [ -z "$line" ] && continue
    NAME=""; TYPE=""; TRAN=""; LABEL=""; PKNAME=""
    eval "$line"
    if [ "$TRAN" = "usb" ] || [ "$LABEL" = "Ventoy" ] || [ "$LABEL" = "VTOYEFI" ]; then
        if [ -n "$PKNAME" ]; then
            top_pk="$(lsblk -no PKNAME "$PKNAME" 2>/dev/null | head -n1 || true)"
            if [ -n "$top_pk" ]; then
                EXCLUDED_DISKS="${EXCLUDED_DISKS} /dev/${top_pk#/dev/}"
            else
                EXCLUDED_DISKS="${EXCLUDED_DISKS} /dev/${PKNAME#/dev/}"
            fi
        elif [ "$TYPE" = "disk" ]; then
            EXCLUDED_DISKS="${EXCLUDED_DISKS} ${NAME}"
        fi
    fi
done < <(lsblk -Ppo NAME,TYPE,TRAN,LABEL,PKNAME 2>/dev/null || true)

EXCLUDED_DISKS="$(echo "$EXCLUDED_DISKS" | tr ' ' '\n' | awk 'NF' | sort -u)"

CANDIDATES=()
while read -r devname dtype; do
    [ "$dtype" = "disk" ] || continue
    case "$(basename "$devname")" in
        loop*|sr*|ram*|dm-*|md*|zram*) continue ;;
    esac
    if [ -n "$EXCLUDED_DISKS" ] && echo "$EXCLUDED_DISKS" | grep -qx "$devname"; then
        continue
    fi
    CANDIDATES+=("$devname")
done < <(lsblk -lnpo NAME,TYPE 2>/dev/null || true)

if [ "${#CANDIDATES[@]}" -eq 0 ]; then
    echo "ERROR: No candidate internal disk found. Excluded: ${EXCLUDED_DISKS:-none}" >&2
    lsblk -o NAME,SIZE,TYPE,TRAN,MODEL,LABEL
    exit 1
fi

TARGET_DISK=""
if [ "${#CANDIDATES[@]}" -eq 1 ]; then
    TARGET_DISK="${CANDIDATES[0]}"
    echo "Target disk detected: ${TARGET_DISK} (Excluded: ${EXCLUDED_DISKS:-none})"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL "$TARGET_DISK"
else
    echo "Multiple candidate internal disks found:"
    lsblk -o NAME,SIZE,TYPE,TRAN,MODEL,LABEL "${CANDIDATES[@]}"
    echo ""
    for i in "${!CANDIDATES[@]}"; do
        echo "  $((i + 1))) ${CANDIDATES[$i]}"
    done
    echo ""
    while [ -z "$TARGET_DISK" ]; do
        read -rp "Select the target disk number [1-${#CANDIDATES[@]}]: " CHOICE
        if [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "${#CANDIDATES[@]}" ]; then
            TARGET_DISK="${CANDIDATES[$((CHOICE - 1))]}"
        else
            echo "Invalid selection."
        fi
    done
fi

# 2. Choose storage mode (FDE LUKS2 vs unencrypted)
echo ""
echo "Storage mode:"
echo "  1) Full Disk Encryption (LUKS2 + Btrfs) [default]"
echo "  2) Unencrypted (plain Btrfs)"
read -rp "Choose an option [1/2]: " MODE_CHOICE
USE_FDE=1
if [ "${MODE_CHOICE:-1}" = "2" ]; then
    USE_FDE=0
fi

# 3. Choose Desktop Environment (sets Display Manager subvolume(s))
echo ""
echo "Desktop Environment (per SysGuides layout):"
echo "  1) GNOME      (subvol: gdm -> /var/lib/gdm) [default]"
echo "  2) KDE Plasma (subvol: plasmalogin -> /var/lib/plasmalogin)"
echo "  3) XFCE       (subvols: lightdm -> /var/lib/lightdm, lightdm-data -> /var/lib/lightdm-data)"
read -rp "Choose an option [1/2/3]: " DE_CHOICE

SUBVOLS=(root home opt cache log spool tmp containers flatpak libvirt)
DE_LABEL="GNOME"
case "${DE_CHOICE:-1}" in
    2)
        DE_LABEL="KDE Plasma"
        SUBVOLS+=(plasmalogin)
        ;;
    3)
        DE_LABEL="XFCE"
        SUBVOLS+=(lightdm lightdm-data)
        ;;
    *)
        DE_LABEL="GNOME"
        SUBVOLS+=(gdm)
        ;;
esac

echo ""
echo "Summary:"
echo "  Disk       : ${TARGET_DISK}"
echo "  Layout     : GPT + EFI (1 GiB) + $([ "$USE_FDE" -eq 1 ] && echo "LUKS2 + Btrfs (FEDORA)" || echo "Btrfs (FEDORA)")"
echo "  Desktop    : ${DE_LABEL}"
echo "  Subvolumes : ${SUBVOLS[*]}"
echo ""
read -rp "COMPLETELY WIPE ${TARGET_DISK}? [type YES]: " CONFIRM
[ "$CONFIRM" = "YES" ] || { echo "Cancelled."; exit 1; }

# 4. Partition target disk
wipefs -a "$TARGET_DISK"
parted -s "$TARGET_DISK" mklabel gpt
parted -s "$TARGET_DISK" mkpart ESP fat32 1MiB 1025MiB
parted -s "$TARGET_DISK" set 1 esp on
parted -s "$TARGET_DISK" mkpart primary 1025MiB 100%
partprobe "$TARGET_DISK" || true
udevadm settle || true

if [[ "$TARGET_DISK" == *"nvme"* ]] || [[ "$TARGET_DISK" == *"mmcblk"* ]] || [[ "$TARGET_DISK" == *"loop"* ]]; then
    EFI_PART="${TARGET_DISK}p1"
    DATA_PART="${TARGET_DISK}p2"
else
    EFI_PART="${TARGET_DISK}1"
    DATA_PART="${TARGET_DISK}2"
fi

mkfs.vfat -F 32 -n ESP "$EFI_PART"

BTRFS_DEV="$DATA_PART"
if [ "$USE_FDE" -eq 1 ]; then
    echo ""
    echo "Creating LUKS2 container on ${DATA_PART} (PBKDF2 500000 iterations for GRUB compatibility)..."
    cryptsetup luksFormat --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 500000 "$DATA_PART"
    LUKS_UUID="$(cryptsetup luksUUID "$DATA_PART")"
    MAPPER_NAME="luks-${LUKS_UUID}"
    echo ""
    echo "Opening LUKS2 container as /dev/mapper/${MAPPER_NAME}..."
    cryptsetup open "$DATA_PART" "$MAPPER_NAME"
    BTRFS_DEV="/dev/mapper/${MAPPER_NAME}"
fi

# 5. Create Btrfs filesystem (label FEDORA) and flat top-level subvolumes
mkfs.btrfs -f -L FEDORA "$BTRFS_DEV"

MNT_TMP="$(mktemp -d)"
trap 'umount "$MNT_TMP" 2>/dev/null || true; rmdir "$MNT_TMP" 2>/dev/null || true' EXIT

mount "$BTRFS_DEV" "$MNT_TMP"
for subvol in "${SUBVOLS[@]}"; do
    btrfs subvolume create "${MNT_TMP}/${subvol}"
done
umount "$MNT_TMP"

echo ""
echo "======================================================================"
echo " Done: partitioning completed on ${TARGET_DISK}."
echo "======================================================================"
echo "Assign the following mount points in Anaconda (Custom / Blivet-GUI)"
echo "(WITHOUT reformatting Btrfs or the subvolumes):"
echo ""
echo "  ${EFI_PART}     -> /boot/efi"
echo "  subvol root        -> /"
echo "  subvol home        -> /home"
echo "  subvol opt         -> /opt"
echo "  subvol cache       -> /var/cache"
echo "  subvol log         -> /var/log"
echo "  subvol spool       -> /var/spool"
echo "  subvol tmp         -> /var/tmp"
echo "  subvol containers  -> /var/lib/containers"
echo "  subvol flatpak     -> /var/lib/flatpak"
echo "  subvol libvirt     -> /var/lib/libvirt"
case "${DE_CHOICE:-1}" in
    2) echo "  subvol plasmalogin -> /var/lib/plasmalogin" ;;
    3)
        echo "  subvol lightdm      -> /var/lib/lightdm"
        echo "  subvol lightdm-data -> /var/lib/lightdm-data"
        ;;
    *) echo "  subvol gdm         -> /var/lib/gdm" ;;
esac
echo ""
if [ "$USE_FDE" -eq 1 ]; then
    echo "IMPORTANT: If you used this manual workflow without kickstart-fde.cfg,"
    echo "run ./fallback-luks2-chroot.sh AFTER installation and BEFORE rebooting."
fi
