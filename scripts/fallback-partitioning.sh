#!/usr/bin/env bash
# ==============================================================================
# fallback-partitioning.sh
# ==============================================================================
# Script interactivo de particionado manual (FALLBACK para tty2 de Anaconda o
# Live USB cuando NO se utiliza el flujo automatizado con `updates.img`).
#
# Crea el layout exacto de las guías SysGuides:
#   - Tabla GPT
#   - Partición 1: 1 GiB EFI System Partition (FAT32, etiqueta ESP)
#   - Partición 2: Resto del disco -> LUKS2 (opcional) + Btrfs (etiqueta FEDORA)
#   - Subvolúmenes planos (top-level 5):
#       root, home, opt, cache, log, spool, tmp, containers, flatpak, libvirt
#       + subvolumen(es) del Display Manager según entorno elegido:
#         * GNOME      -> gdm (/var/lib/gdm)
#         * KDE Plasma -> plasmalogin (/var/lib/plasmalogin)
#         * XFCE       -> lightdm (/var/lib/lightdm) y lightdm-data (/var/lib/lightdm-data)
# ==============================================================================
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "ERROR: Ejecutá este script como root." >&2
    exit 1
fi

udevadm trigger --subsystem-match=block || true
udevadm settle || true

# 1. Detectar discos internos candidatos (excluyendo USB y Ventoy)
EXCLUDED_DISKS=""
while read -r name type tran label; do
    [ -z "$name" ] && continue
    if [ "$tran" = "usb" ] || [ "$label" = "Ventoy" ] || [ "$label" = "VTOYEFI" ]; then
        parent="$(lsblk -no PKNAME "$name" 2>/dev/null | head -n1 || true)"
        if [ -n "$parent" ]; then
            EXCLUDED_DISKS="${EXCLUDED_DISKS} /dev/${parent}"
        elif [ "$type" = "disk" ]; then
            EXCLUDED_DISKS="${EXCLUDED_DISKS} ${name}"
        fi
    fi
done < <(lsblk -lnpo NAME,TYPE,TRAN,LABEL 2>/dev/null || true)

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
    echo "ERROR: No se encontró ningún disco interno candidato. Excluidos: ${EXCLUDED_DISKS:-ninguno}" >&2
    lsblk -o NAME,SIZE,TYPE,TRAN,MODEL,LABEL
    exit 1
fi

TARGET_DISK=""
if [ "${#CANDIDATES[@]}" -eq 1 ]; then
    TARGET_DISK="${CANDIDATES[0]}"
    echo "Disco objetivo detectado: ${TARGET_DISK} (Excluidos: ${EXCLUDED_DISKS:-ninguno})"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL "$TARGET_DISK"
else
    echo "Se encontraron múltiples discos internos candidatos:"
    lsblk -o NAME,SIZE,TYPE,TRAN,MODEL,LABEL "${CANDIDATES[@]}"
    echo ""
    for i in "${!CANDIDATES[@]}"; do
        echo "  $((i + 1))) ${CANDIDATES[$i]}"
    done
    echo ""
    while [ -z "$TARGET_DISK" ]; do
        read -rp "Elegí el número del disco objetivo [1-${#CANDIDATES[@]}]: " CHOICE
        if [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "${#CANDIDATES[@]}" ]; then
            TARGET_DISK="${CANDIDATES[$((CHOICE - 1))]}"
        else
            echo "Opción inválida."
        fi
    done
fi

# 2. Elegir modo (FDE LUKS2 o sin cifrado)
echo ""
echo "Modo de almacenamiento:"
echo "  1) Full Disk Encryption (LUKS2 + Btrfs) [por defecto]"
echo "  2) Sin cifrado (Btrfs plano)"
read -rp "Elegí una opción [1/2]: " MODE_CHOICE
USE_FDE=1
if [ "${MODE_CHOICE:-1}" = "2" ]; then
    USE_FDE=0
fi

# 3. Elegir entorno de escritorio (define los subvolúmenes del Display Manager)
echo ""
echo "Entorno de escritorio (según guía SysGuides):"
echo "  1) GNOME      (subvol: gdm -> /var/lib/gdm) [por defecto]"
echo "  2) KDE Plasma (subvol: plasmalogin -> /var/lib/plasmalogin)"
echo "  3) XFCE       (subvols: lightdm -> /var/lib/lightdm, lightdm-data -> /var/lib/lightdm-data)"
read -rp "Elegí una opción [1/2/3]: " DE_CHOICE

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
echo "Resumen:"
echo "  Disco      : ${TARGET_DISK}"
echo "  Esquema    : GPT + EFI (1 GiB) + $([ "$USE_FDE" -eq 1 ] && echo "LUKS2 + Btrfs (FEDORA)" || echo "Btrfs (FEDORA)")"
echo "  Escritorio : ${DE_LABEL}"
echo "  Subvols    : ${SUBVOLS[*]}"
echo ""
read -rp "¿Formatear COMPLETAMENTE ${TARGET_DISK}? [escribí SI]: " CONFIRM
[ "$CONFIRM" = "SI" ] || { echo "Cancelado."; exit 1; }

# 4. Particionar disco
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
    echo "Creando contenedor LUKS2 en ${DATA_PART} (PBKDF2 500000 iter. compatible con GRUB)..."
    cryptsetup luksFormat --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 500000 "$DATA_PART"
    LUKS_UUID="$(cryptsetup luksUUID "$DATA_PART")"
    MAPPER_NAME="luks-${LUKS_UUID}"
    echo ""
    echo "Abriendo contenedor LUKS2 como /dev/mapper/${MAPPER_NAME}..."
    cryptsetup open "$DATA_PART" "$MAPPER_NAME"
    BTRFS_DEV="/dev/mapper/${MAPPER_NAME}"
fi

# 5. Crear Btrfs (etiqueta FEDORA) y subvolúmenes planos en top-level 5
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
echo " Listo: particionado completado en ${TARGET_DISK}."
echo "======================================================================"
echo "Asigná en Anaconda (Custom / Blivet-GUI) los siguientes puntos de montaje"
echo "(SIN reformatear Btrfs ni los subvolúmenes):"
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
    echo "IMPORTANTE: Si usaste el flujo manual sin kickstart-fde.cfg, antes de"
    echo "reiniciar tras la instalación ejecutá: ./fallback-luks2-chroot.sh"
fi
