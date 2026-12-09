#!/usr/bin/env bash
# ==============================================================================
# post-install.sh
# ==============================================================================
# Script unificado de post-instalación para ejecutar EN EL PRIMER ARRANQUE
# (ya dentro de Fedora instalado, NO en chroot de Anaconda).
#
# Detecta automáticamente si el sistema usa Full Disk Encryption (LUKS2) o
# Btrfs sin cifrado y aplica los pasos correspondientes de las guías SysGuides:
#   - [Solo FDE] Verifica/agrega keyslots PBKDF2 (GRUB) y Argon2id (SysGuides)
#   - [Solo FDE] Enrola TPM2 o Keyfile de 4KiB + dracut --regenerate-all --force
#   - [Solo FDE] Verifica GRUB cryptomount e instala SysGuides/sysguides-grub-cryptomount-fix
#   - [Ambos]    Verifica/agrega compress=zstd:1 en /etc/fstab (idempotente)
#   - [Ambos]    Ofrece recompresión inicial de / y /home con btrfs defragment
#   - [Ambos]    Instala Snapper, grub-btrfs y Btrfs Assistant (SysGuides/sysguides-snapper-fedora)
# ==============================================================================
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "ERROR: Ejecutá este script con sudo: sudo $0" >&2
    exit 1
fi

if ! command -v git >/dev/null 2>&1; then
    echo "Instalando 'git'..."
    dnf install -y git
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Detectar si la raíz está sobre un contenedor LUKS2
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
    echo " Post-instalación Fedora — Modo detectado: FDE (LUKS2 + Btrfs)"
    echo " Dispositivo LUKS2 : ${LUKS_DEV}"
    echo " UUID              : ${LUKS_UUID}"
else
    echo " Post-instalación Fedora — Modo detectado: Btrfs sin cifrado"
    echo " Dispositivo raíz  : ${ROOT_SRC}"
fi
echo "======================================================================"

# ==============================================================================
# SECCIÓN FDE: Keyslots LUKS2, TPM2/Keyfile, GRUB cryptomount + fix
# ==============================================================================
if [ "$IS_FDE" -eq 1 ]; then
    echo ""
    echo "[FDE 1/3] Verificando keyslots de LUKS2..."
    DUMP_OUT="$(cryptsetup luksDump "$LUKS_DEV")"
    HAS_PBKDF2=0
    HAS_ARGON2ID=0
    echo "$DUMP_OUT" | grep -qi 'PBKDF:.*pbkdf2' && HAS_PBKDF2=1
    echo "$DUMP_OUT" | grep -qi 'PBKDF:.*argon2id' && HAS_ARGON2ID=1

    if [ "$HAS_PBKDF2" -eq 0 ]; then
        echo "  -> Falta keyslot PBKDF2 para GRUB. Agregándolo ahora (500000 iter.)..."
        cryptsetup luksAddKey "$LUKS_DEV" --pbkdf pbkdf2 --pbkdf-force-iterations 500000
    else
        echo "  -> OK: Keyslot PBKDF2 presente."
    fi

    if [ "$HAS_ARGON2ID" -eq 0 ]; then
        echo "  -> No se detectó keyslot Argon2id (solo PBKDF2 activo)."
        read -rp "¿Agregar keyslot Argon2id adicional (recomendado por SysGuides)? [S/n]: " ADD_ARGON
        if [[ ! "${ADD_ARGON:-S}" =~ ^[nN]$ ]]; then
            echo "  -> Ingresá tu passphrase actual y luego la passphrase para Argon2id (podés usar la misma):"
            cryptsetup luksAddKey "$LUKS_DEV" --pbkdf argon2id
        fi
    else
        echo "  -> OK: Keyslot Argon2id presente."
    fi

    echo ""
    echo "[FDE 2/3] Desbloqueo automático en initramfs (evita ingresar contraseña dos veces):"
    echo "  1) TPM2 (recomendado si el equipo/VM tiene TPM 2.0)"
    echo "  2) Keyfile de 4KiB en /etc/cryptsetup-keys.d (incluido en el initramfs cifrado)"
    echo "  3) Omitir por ahora"
    if command -v systemd-cryptenroll >/dev/null 2>&1; then
        echo ""
        echo "Dispositivos TPM2 detectados:"
        systemd-cryptenroll --tpm2-device=list 2>/dev/null || echo "  (ninguno detectado)"
    fi
    echo ""
    read -rp "Elegí una opción [1/2/3]: " UNLOCK_CHOICE
    NEED_DRACUT=0

    case "${UNLOCK_CHOICE:-3}" in
        1)
            echo "  -> Enrolando TPM2 en ${LUKS_DEV}..."
            systemd-cryptenroll --tpm2-device=auto "$LUKS_DEV"
            systemd-cryptenroll "$LUKS_DEV" || true
            NEED_DRACUT=1
            ;;
        2)
            KEYFILE="/etc/cryptsetup-keys.d/luks-${LUKS_UUID}.key"
            echo "  -> Generando keyfile de 4KiB en ${KEYFILE}..."
            mkdir -p /etc/cryptsetup-keys.d
            dd if=/dev/random of="$KEYFILE" bs=512 count=8 status=none
            chmod 0400 "$KEYFILE"
            echo "  -> Asociando keyfile a LUKS2 (PBKDF2 500000 iter.)..."
            cryptsetup luksAddKey --pbkdf pbkdf2 --pbkdf-force-iterations 500000 "$LUKS_DEV" "$KEYFILE"
            printf 'install_items+=" %s "\n' "$KEYFILE" > /etc/dracut.conf.d/cryptodisk.conf
            NEED_DRACUT=1
            ;;
        *)
            echo "  -> Paso omitido."
            ;;
    esac

    if [ "$NEED_DRACUT" -eq 1 ]; then
        echo "  -> Regenerando todos los initramfs con dracut..."
        dracut --regenerate-all --force
    fi

    echo ""
    echo "[FDE 3/3] Verificando GRUB cryptomount e instalando sysguides-grub-cryptomount-fix..."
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
        echo "  -> Se agregó 'cryptomount -u ${LUKS_UUID//-/}' al inicio de ${GRUB_EFI_CFG}."
    else
        echo "  -> OK: Línea cryptomount presente en ${GRUB_EFI_CFG}."
    fi

    read -rp "¿Instalar SysGuides/sysguides-grub-cryptomount-fix ahora? [S/n]: " DO_CRYPTFIX
    if [[ ! "${DO_CRYPTFIX:-S}" =~ ^[nN]$ ]]; then
        git clone https://github.com/SysGuides/sysguides-grub-cryptomount-fix.git "${WORKDIR}/sysguides-grub-cryptomount-fix"
        chmod +x "${WORKDIR}/sysguides-grub-cryptomount-fix/install.sh" "${WORKDIR}/sysguides-grub-cryptomount-fix/uninstall.sh"
        (cd "${WORKDIR}/sysguides-grub-cryptomount-fix" && ./install.sh)
        systemctl status cryptomount-check.path --no-pager || true
    fi
fi

# ==============================================================================
# SECCIÓN COMÚN: Compresión transparente Btrfs + Snapper / grub-btrfs
# ==============================================================================
echo ""
echo "[Btrfs 1/2] Verificando compresión transparente (compress=zstd:1) en /etc/fstab..."
if grep -q ' btrfs ' /etc/fstab && grep ' btrfs ' /etc/fstab | grep -qv 'compress='; then
    cp -a /etc/fstab /etc/fstab.bkp
    sed -i '/ btrfs / { /compress=/! s/subvol=[^ ,]*/&,compress=zstd:1/; }' /etc/fstab
    echo "  -> Se agregó compress=zstd:1 en /etc/fstab (backup en /etc/fstab.bkp)."
else
    echo "  -> OK: Todas las entradas Btrfs ya tienen compresión configurada."
fi

echo ""
echo "Subvolúmenes Btrfs actuales:"
btrfs subvolume list /

echo ""
read -rp "¿Recomprimir archivos existentes en / y /home con zstd ahora? (opcional) [s/N]: " DO_DEFRAG
if [[ "${DO_DEFRAG:-N}" =~ ^[sS]$ ]]; then
    btrfs filesystem defragment -r -v -czstd / || true
    btrfs filesystem defragment -r -v -czstd /home || true
fi

echo ""
echo "[Btrfs 2/2] Snapper, grub-btrfs y Btrfs Assistant (SysGuides/sysguides-snapper-fedora)..."
read -rp "¿Clonar y ejecutar SysGuides/sysguides-snapper-fedora ahora? [S/n]: " DO_SNAPPER
if [[ ! "${DO_SNAPPER:-S}" =~ ^[nN]$ ]]; then
    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
        chmod 0755 "${WORKDIR}"
        git clone https://github.com/SysGuides/sysguides-snapper-fedora.git "${WORKDIR}/sysguides-snapper-fedora"
        chmod +x "${WORKDIR}/sysguides-snapper-fedora/install.sh"
        chown -R "${SUDO_USER}:${SUDO_USER}" "${WORKDIR}/sysguides-snapper-fedora"
        (cd "${WORKDIR}/sysguides-snapper-fedora" && sudo -u "${SUDO_USER}" ./install.sh)
        echo ""
        echo "Verificación de Snapper:"
        snapper ls || true
        snapper -c home ls || true
    else
        echo "  -> NOTA: sysguides-snapper-fedora/install.sh requiere ejecutarse como usuario normal (no root)."
        echo "     Ejecutalo manualmente con tu usuario:"
        echo "       git clone https://github.com/SysGuides/sysguides-snapper-fedora && cd sysguides-snapper-fedora && chmod +x install.sh && ./install.sh"
    fi
fi

echo ""
echo "======================================================================"
echo " Post-instalación completa. Reiniciá para validar todos los cambios."
echo "======================================================================"
