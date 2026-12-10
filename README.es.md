# Fedora Kickstart — Automatización de Btrfs Rollback y Cifrado Completo de Disco (LUKS2)

> 🌐 **Idioma:** [English](README.md) | **Español**

Conversión automatizada con **Fedora Netinstaller + Anaconda Kickstart** de las dos guías de SysGuides para snapshots y rollback con Btrfs:

1. **Sin cifrado (Btrfs + Snapper + `grub-btrfs`):**
   https://sysguides.com/fedora-44-with-btrfs-snapshot-and-rollback-support
2. **Con cifrado completo de disco — FDE (LUKS2 con `/boot` cifrado + Btrfs + Snapper + `grub-btrfs`):**
   https://sysguides.com/fedora-44-full-disk-encryption-with-btrfs-snapshot-and-rollback-support

> **Objetivo actual:** **Fedora 45** (`Minimal GNOME`). Para futuros releases (46, 47, ...), basta actualizar `#version=F45` y `repo=fedora-45` en los archivos `.cfg`.
>
> **Estado:** Flujo FDE + Ventoy verificado de punta a punta en Fedora 45 (`QEMU/KVM`). Todos los Kickstarts y scripts están en **inglés por defecto (`en_US.UTF-8` / `us` / `UTC`)** con prompts interactivos en `%pre` para personalizarlos. Revisá [Personalización](#personalización) para adaptar `%packages` a tu variante.

---

## Estructura del repositorio

```text
.
├── kickstart-btrfs.cfg          # Bare-metal SIN cifrado (Minimal GNOME + @virtualization)
├── kickstart-btrfs-vm.cfg       # VM SIN cifrado (Minimal GNOME + spice-vdagent)
├── kickstart-fde.cfg            # Bare-metal CON cifrado LUKS2 + /boot cifrado
├── kickstart-fde-vm.cfg         # VM CON cifrado LUKS2 + /boot cifrado + spice-vdagent
├── updates.img                  # Parche temprano para Anaconda (para inst.updates=...)
├── ventoy-updates.tar.gz        # Mismo parche empaquetado para el plugin `injection` de Ventoy
├── scripts/
│   ├── build-updates-img.sh     # Regenera updates.img y ventoy-updates.tar.gz de forma reproducible
│   ├── post-install.sh          # Script unificado de primer arranque (detecta FDE vs non-FDE)
│   ├── fallback-partitioning.sh # Particionado manual en tty2 (GNOME / KDE Plasma / XFCE)
│   └── fallback-luks2-chroot.sh # Configuración LUKS2/GRUB en chroot antes de reiniciar (fallback)
├── README.md                    # Documentación en inglés
└── README.es.md                 # Documentación en español
```

---

## Cómo se resolvió el bloqueo de `/boot` cifrado en Anaconda

Por defecto, Anaconda impide ubicar `/boot` dentro de un contenedor LUKS2 cifrado si `encryption_support = False` en:

```text
/usr/lib64/python3.*/site-packages/pyanaconda/modules/storage/bootloader/base.py
```

Parchear ese archivo dentro de `%pre` llega **demasiado tarde** porque el módulo D-Bus de storage ya cargó `base.py` en memoria, y matar el proceso del módulo reinicia y destruye cualquier layout de disco definido en Kickstart.

Este repositorio resuelve el problema limpiamente con **[`updates.img`](updates.img)** (generado con [`scripts/build-updates-img.sh`](scripts/build-updates-img.sh)):

- Dracut descomprime `updates.img` en el root del instalador **antes** de `switch_root`.
- `updates.img` inyecta la unidad systemd oneshot `anaconda-enable-boot-encryption.service` ordenada con `Before=anaconda-pre.service anaconda.service anaconda-direct.service anaconda-sshd.service anaconda.target`.
- El parche sobre `base.py` se aplica **antes** de que Python arranque Anaconda o cargue el módulo de storage.
- Es **independiente de la versión de Fedora/Python** (usa `python3.*`, sin tener que extraer `base.py` de cada nueva ISO).
- **Resultado:** particionado 100% automatizado en Kickstart incluso con Full Disk Encryption, compatible tanto con la GUI como con modo texto puro (`inst.text`).

> **Usuarios de Ventoy:** [`ventoy-updates.tar.gz`](ventoy-updates.tar.gz) empaqueta exactamente la misma unidad systemd bajo `updates/` para el plugin `injection` de Ventoy (que descomprime en la raíz `/` del initramfs), disparando el overlay `/updates` de Dracut automáticamente sin editar GRUB. Ver el [Flujo con Ventoy](#flujo-con-ventoy-sin-editar-grub) más abajo.

---

## Layout de disco y subvolúmenes Btrfs (SysGuides)

- **Tabla:** GPT (UEFI)
- **Partición 1:** `1 GiB` FAT32 (`EFI System`, `/boot/efi`, `umask=0077,shortname=winnt`)
- **Partición 2:** Resto del disco -> `Btrfs` (etiqueta `FEDORA`, `compress=zstd:1`), envuelto en **LUKS2** en los perfiles FDE.
- **Sin `/boot` separado:** el kernel y el initramfs viven en el subvolumen `root` y acompañan atómicamente cada rollback.
- **Sin partición swap:** Fedora utiliza `SwapOnZRAM` por defecto.

| Subvolumen (top-level 5) | Punto de montaje | Propósito |
| --- | --- | --- |
| `root` | `/` | Sistema base (con snapshots y rollback) |
| `home` | `/home` | Datos de usuario aislados del rollback |
| `opt` | `/opt` | Software opcional / de terceros |
| `cache` | `/var/cache` | Excluido de snapshots |
| `log` | `/var/log` | Logs persistentes entre rollbacks |
| `spool` | `/var/spool` | Datos transitorios |
| `tmp` | `/var/tmp` | Archivos temporales |
| `containers` | `/var/lib/containers` | Contenedores (Podman/Docker) |
| `flatpak` | `/var/lib/flatpak` | Aplicaciones Flatpak |
| `gdm` | `/var/lib/gdm` | Estado de GNOME Display Manager |
| `libvirt` | `/var/lib/libvirt` | Imágenes de máquinas virtuales |

---

## Flujo 1: Instalación SIN cifrado (Btrfs + Rollback)

1. Iniciá desde la ISO **Fedora Everything Netinstaller**.
2. En el menú GRUB, presioná `e` y agregá `inst.ks=...` al final de la línea `linux` (agregá `inst.text` para prescindir por completo de la GUI):
   - **Directo desde GitHub:**
     ```text
     inst.ks=https://raw.githubusercontent.com/skyd1v3/fedora-btrfs-kickstart/main/kickstart-btrfs.cfg inst.text
     ```
   - **Desde un servidor HTTP local** (`python3 -m http.server 8000`):
     ```text
     inst.ks=http://<IP>:8000/kickstart-btrfs.cfg inst.text
     ```
   - **Desde un pendrive con etiqueta `KS`:**
     ```text
     inst.ks=hd:LABEL=KS:/kickstart-btrfs.cfg inst.text
     ```
   *(Para VMs, reemplazá `kickstart-btrfs.cfg` por `kickstart-btrfs-vm.cfg`.)*
3. Durante `%pre` en `tty8`, el instalador:
   - Detecta los discos internos candidatos (excluyendo USB y Ventoy automáticamente) y pide confirmación explícita (`YES`).
   - Ofrece cambiar el idioma, teclado y zona horaria por defecto (`en_US.UTF-8` / `us` / `UTC`, `[y/N]`).
   - Pregunta si deseás instalar software opcional de terceros (**Brave Browser** y **OpenSnitch**, `[y/N]`).
4. Reiniciá, completá GNOME Initial Setup, abrí Ptyxis y ejecutá:
   ```bash
   sudo fedora-post-install
   ```
   Verifica `compress=zstd:1`, ofrece recompresión opcional y ejecuta [`SysGuides/sysguides-snapper-fedora`](https://github.com/SysGuides/sysguides-snapper-fedora) (Snapper + `grub-btrfs` + Btrfs Assistant + integración DNF5).

---

## Flujo 2: Instalación CON cifrado completo (FDE LUKS2 + `/boot` cifrado + Btrfs + Rollback)

1. Iniciá desde la ISO **Fedora Everything Netinstaller**.
2. En el menú GRUB, presioná `e` y agregá **ambos** parámetros (`inst.ks=...` e `inst.updates=...`) al final de la línea `linux`:
   - **Directo desde GitHub:**
     ```text
     inst.ks=https://raw.githubusercontent.com/skyd1v3/fedora-btrfs-kickstart/main/kickstart-fde.cfg inst.updates=https://raw.githubusercontent.com/skyd1v3/fedora-btrfs-kickstart/main/updates.img inst.text
     ```
   - **Desde un servidor HTTP local:**
     ```text
     inst.ks=http://<IP>:8000/kickstart-fde.cfg inst.updates=http://<IP>:8000/updates.img inst.text
     ```
   - **Desde un pendrive con etiqueta `KS`:**
     ```text
     inst.ks=hd:LABEL=KS:/kickstart-fde.cfg inst.updates=hd:LABEL=KS:/updates.img inst.text
     ```
   *(Para VMs, reemplazá `kickstart-fde.cfg` por `kickstart-fde-vm.cfg`.)*
3. Durante `%pre` en `tty8`, el instalador:
   - Verifica que `updates.img` / `ventoy-updates.tar.gz` haya activado `encryption_support = True`.
   - Muestra el disco interno detectado y solicita confirmación explícita (`YES`).
   - Ofrece cambiar el idioma, teclado y zona horaria por defecto (`en_US.UTF-8` / `us` / `UTC`, `[y/N]`).
   - Pregunta si deseás instalar software opcional de terceros (**Brave Browser** y **OpenSnitch**, `[y/N]`).
   - Solicita la passphrase de LUKS2 de forma oculta (se guarda únicamente en RAM `/tmp` con permisos `0600` y se destruye con `shred` en `%post --nochroot`, nunca en el `.cfg`).
4. Anaconda crea LUKS2 directamente con **PBKDF2 (`500000` iteraciones)** en slot 0 y los 11 subvolúmenes Btrfs. `%post` configura `/etc/default/grub` (`GRUB_PRELOAD_MODULES="cryptodisk luks"`, `GRUB_ENABLE_CRYPTODISK=y`), ejecuta `grub2-mkconfig`, inyecta `cryptomount -u <UUID_SIN_GUIONES>` en `/boot/efi/EFI/fedora/grub.cfg` y asegura `compress=zstd:1` en `/etc/fstab`.
5. Al reiniciar por primera vez:
   - GRUB te pedirá la passphrase (nota: layout de teclado US en GRUB) y luego el initramfs la pedirá una vez más (solo en este primer arranque).
6. Iniciá sesión en GNOME, abrí Ptyxis y ejecutá:
   ```bash
   sudo fedora-post-install
   ```
   Este asistente completa el resto de la guía SysGuides:
   - Agrega un keyslot **Argon2id** adicional.
   - Enrola **TPM2** o genera un **keyfile de 4 KiB** dentro del initramfs cifrado + `dracut --regenerate-all --force` (eliminando la doble contraseña al arrancar).
   - Verifica `compress=zstd:1` en `/etc/fstab` y ofrece recompresión opcional con `btrfs filesystem defragment -czstd`.
   - Instala [`SysGuides/sysguides-grub-cryptomount-fix`](https://github.com/SysGuides/sysguides-grub-cryptomount-fix) para evitar que futuras actualizaciones de GRUB eliminen la línea `cryptomount`.
   - Instala [`SysGuides/sysguides-snapper-fedora`](https://github.com/SysGuides/sysguides-snapper-fedora) (Snapper + `grub-btrfs` + Btrfs Assistant).

---

## Flujo con Ventoy (sin editar GRUB)

Podés lanzar cualquiera de los 4 perfiles Kickstart directamente desde un pendrive **Ventoy** sin tipear parámetros en GRUB:

1. Copiá los 4 archivos `kickstart-*.cfg` y `ventoy-updates.tar.gz` dentro de `/ks/` en tu partición de Ventoy.
2. Configurá `/ventoy/ventoy.json` combinando `auto_install` e `injection` (ajustando el nombre de tu ISO):

```json
{
    "auto_install": [
        {
            "image": "/Fedora-Everything-netinst-x86_64-45-1.4.iso",
            "template": [
                "/ks/kickstart-btrfs.cfg",
                "/ks/kickstart-btrfs-vm.cfg",
                "/ks/kickstart-fde.cfg",
                "/ks/kickstart-fde-vm.cfg"
            ]
        }
    ],
    "injection": [
        {
            "image": "/Fedora-Everything-netinst-x86_64-45-1.4.iso",
            "archive": "/ks/ventoy-updates.tar.gz"
        }
    ]
}
```

3. Arrancá desde el pendrive Ventoy (en máquina real o por redirección USB en `virt-manager`), elegí la ISO de Fedora Netinstaller y seleccioná el Kickstart deseado desde el menú de Ventoy.
   - `injection` inyecta `/updates/...` en el initramfs automáticamente para FDE (y es completamente inofensivo en instalaciones sin cifrado).
   - Si además querés modo texto puro (`inst.text`), podés presionar `e` en el menú GRUB de la ISO para agregar `inst.text`, o dejar que Anaconda arranque normal.

---

## Flujo Fallback (manual en `tty2` / Live USB sin `updates.img`)

Si necesitás instalar manualmente (por ejemplo, con **KDE Plasma** o **XFCE**, o desde una Live USB sin `inst.updates`):

1. **Antes de particionar en Anaconda** (en `tty2` o terminal del entorno Live):
   ```bash
   sudo sed -i.bkp 's/encryption_support = False/encryption_support = True/' \
       /usr/lib64/python3.*/site-packages/pyanaconda/modules/storage/bootloader/base.py
   sudo ./scripts/fallback-partitioning.sh
   ```
   Permite elegir **GNOME (`gdm`)**, **KDE Plasma (`plasmalogin`)** o **XFCE (`lightdm` + `lightdm-data`)**, con o sin LUKS2, e imprime la tabla exacta de puntos de montaje para asignar en Anaconda sin reformatear.
2. **Al finalizar la instalación y ANTES de reiniciar** (solo FDE manual):
   ```bash
   sudo ./scripts/fallback-luks2-chroot.sh
   ```
3. **Tras reiniciar e iniciar sesión en Fedora:**
   ```bash
   sudo ./scripts/post-install.sh
   ```

---

## Personalización

Antes de usar estos archivos en tu hardware, revisá estos valores en `kickstart-*.cfg`:

- **Versión de Fedora:** `#version=F45` y `url --metalink="...repo=fedora-45..."`
- **Idioma, teclado y zona horaria:** Por defecto `en_US.UTF-8`, `us` y `UTC`, personalizables de forma interactiva durante `%pre` en `tty8` (`[y/N]`).
- **Software opcional de terceros:** **Brave Browser** y **OpenSnitch** se eligen por prompt `[y/N]` durante `%pre` (no se fuerzan para todos los usuarios).
- **Filtro de país para mirrors:** Sin filtro por defecto (`COUNTRIES=""` en todos los perfiles). Si querés restringir los mirrors por país, podés agregar opcionalmente `&country=XX,YY` en `url --metalink=...` y definir `COUNTRIES="XX,YY"` en `%post`.
- **Personalización de `%packages`:** La sección `%packages` está comentada y agrupada por categoría para que puedas agregar, quitar o reemplazar paquetes y obtener variantes customizadas de tu instalación final. Si cambiás GNOME por otro entorno de escritorio, actualizá también el subvolumen Btrfs del Display Manager en `%pre` (`gdm` -> `plasmalogin` para KDE Plasma, o `lightdm` + `lightdm-data` para XFCE).
- **Hardening y defaults en `%post`:** `firewalld` en zona `drop` (sin SSH ni HTTP), repos DNF5 solo HTTPS y preferencias `dconf`.

---

## Mantenimiento y validación

- **Regenerar `updates.img` y `ventoy-updates.tar.gz`** tras modificar la unidad systemd:
  ```bash
  ./scripts/build-updates-img.sh
  ```
- **Validar sintaxis de los Kickstart** (requiere `pykickstart`):
  ```bash
  ksvalidator -v F45 kickstart-*.cfg
  ```

---

## Créditos

- Diseño de subvolúmenes Btrfs, flujo FDE LUKS2/GRUB, `sysguides-grub-cryptomount-fix` y `sysguides-snapper-fedora` por **[SysGuides](https://sysguides.com/)**.
