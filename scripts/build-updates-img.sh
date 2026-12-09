#!/usr/bin/env bash
# ==============================================================================
# build-updates-img.sh
# ==============================================================================
# Generates two reproducible artifacts to enable encrypted /boot in Anaconda:
#   1. `updates.img` (cpio + gzip)          -> for `inst.updates=...`
#   2. `ventoy-updates.tar.gz` (ustar + gz) -> for Ventoy's `injection` plugin
#
# What they solve:
#   For Full Disk Encryption (FDE) with /boot inside a LUKS2 container,
#   Anaconda rejects the layout while `encryption_support = False` in:
#     /usr/lib64/python3.*/site-packages/pyanaconda/modules/storage/bootloader/base.py
#
#   Both artifacts place `anaconda-enable-boot-encryption.service` inside the
#   initramfs `/updates` overlay so Dracut (`apply-live-updates.sh`) copies it
#   into `$NEWROOT` BEFORE `switch_root`. The unit runs BEFORE
#   `anaconda-pre.service`, `anaconda.service`, and `anaconda-direct.service`,
#   patching `base.py` before Python loads the storage module.
#   Version-independent across Fedora/Python releases (3.13, 3.14, 3.15, etc.).
#
# Usage:
#   ./scripts/build-updates-img.sh [path-to-updates.img] [path-to-ventoy-updates.tar.gz]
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
        echo "ERROR: Missing required command '$cmd'." >&2
        exit 1
    fi
done

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Build tree under ${WORKDIR}/updates/ so both cpio and tar share the exact same payload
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

# 1. Build updates.img (root = contents of /updates, cpio newc + gzip, owner 0:0)
mkdir -p "$(dirname "$UPDATES_IMG")"
(
    cd "$STAGE_DIR"
    find . -mindepth 1 -print | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet | gzip -9 > "$UPDATES_IMG"
)

# 2. Build ventoy-updates.tar.gz (root = updates/..., ustar for BusyBox compatibility, owner 0:0)
mkdir -p "$(dirname "$VENTOY_TGZ")"
(
    cd "$WORKDIR"
    tar --format=ustar --owner=0 --group=0 -czf "$VENTOY_TGZ" updates
)

echo "=== Generated: ${UPDATES_IMG} ==="
gzip -dc "$UPDATES_IMG" | cpio -tv --quiet
echo ""
echo "=== Generated: ${VENTOY_TGZ} ==="
tar -tzvf "$VENTOY_TGZ"
