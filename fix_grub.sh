#!/usr/bin/env bash
# fix_grub.sh - run from the Arch live ISO: bash fix_grub.sh
# Same commands as always, but it finds the drives by itself.

die() { echo "xx  $*"; exit 1; }
[ -d /sys/firmware/efi ] || die "Booted in BIOS mode, reboot the USB in UEFI mode."
mountpoint -q /mnt && die "/mnt is in use, run: umount -R /mnt"

# pick the drives; Enter takes the detected one
lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL

# pick VAR "question" default choices...
pick() {
    local var=$1 q=$2 def=$3 i n; shift 3
    echo; echo "$q"
    i=1; for n in "$@"; do
        echo "  $i) $(lsblk -dno NAME,SIZE,FSTYPE,LABEL "$n")$([ "$n" = "$def" ] && echo '   <- detected')"; ((i++))
    done
    while true; do
        read -rp "number${def:+ [Enter = $def]}: " n
        [ -z "$n" ] && [ -n "$def" ] && { printf -v "$var" %s "$def"; return; }
        [[ $n =~ ^[1-9][0-9]*$ ]] && [ "$n" -le $# ] && { printf -v "$var" %s "${!n}"; return; }
    done
}

# root: every ext4 partition; detected = the one with Arch on it
mapfile -t EXT4 < <(lsblk -rnpo NAME,FSTYPE | awk '$2=="ext4" {print $1}')
[ ${#EXT4[@]} -gt 0 ] || die "No ext4 partition found."
DEF=
for p in "${EXT4[@]}"; do
    mount -o ro "$p" /mnt 2>/dev/null || continue
    [ -f /mnt/etc/arch-release ] && DEF=${DEF:-$p}
    umount /mnt
done
pick ROOT "Which partition is Arch (/)?" "$DEF" "${EXT4[@]}"
mount "$ROOT" /mnt || die "Could not mount $ROOT"

# EFI: every FAT partition; detected = what that install's fstab says
mapfile -t FAT < <(lsblk -rnpo NAME,FSTYPE | awk '$2=="vfat" {print $1}')
[ ${#FAT[@]} -gt 0 ] || die "No EFI (FAT32) partition found."
DEF=$(findfs "$(awk '$1!~/^#/ && $2=="/boot/efi" {print $1}' /mnt/etc/fstab)" 2>/dev/null)
pick ESP "Which partition is EFI (/boot/efi)?" "$DEF" "${FAT[@]}"
mount --mkdir "$ESP" /mnt/boot/efi || die "Could not mount $ESP"
echo "==> root $ROOT, EFI $ESP"

# ── diagnostics: why does GRUB keep breaking? (changes nothing) ──
h()    { printf '\n======== %s ========\n' "$*"; }
flag() { echo "  !! $*"; FOUND=1; }

findings() {
    h "FINDINGS (read this first)"
    FOUND=
    local boot first efi=/mnt/boot/efi/EFI/GRUB/grubx64.efi cfg=/mnt/boot/grub/grub.cfg up uuid n
    boot=$(efibootmgr)
    n=$(awk '/^Boot[0-9A-F]{4}\*? GRUB/ {print substr($1,5,4); exit}' <<< "$boot")
    first=$(awk '/^BootOrder/ {split($2,o,","); print o[1]}' <<< "$boot")
    if   [ -z "$n" ];         then flag "BIOS has NO 'GRUB' boot entry: the firmware dropped it (BIOS update/reset, drive moved, Windows)"
    elif [ "$n" != "$first" ]; then flag "GRUB entry exists but is not first in BootOrder: something reordered it"; fi

    if [ ! -f "$efi" ]; then flag "EFI/GRUB/grubx64.efi is missing from the EFI partition"
    else
        up=$(grep -E '\] (upgraded|installed) grub ' /mnt/var/log/pacman.log | tail -1 | cut -d'[' -f2 | cut -d']' -f1)
        [ -n "$up" ] && [ "$(date -d "$up" +%s)" -gt $(( $(stat -c %Y "$efi") + 86400 )) ] &&
            flag "grub package updated ($up) after grub-install last ran: version mismatch (grub rescue / 'symbol not found')"
    fi

    uuid=$(findmnt -no UUID /mnt)
    if   [ ! -s "$cfg" ];             then flag "grub.cfg is missing or empty (drops to a 'grub>' prompt)"
    elif ! grep -q "$uuid" "$cfg";    then flag "grub.cfg never mentions the root UUID $uuid (stale config)"; fi
    ls /mnt/boot/vmlinuz-* /mnt/boot/initramfs-*.img >/dev/null 2>&1 || flag "kernel or initramfs missing from /boot"

    n=$(ls /sys/firmware/efi/efivars | grep -c '^dump-')
    [ "$n" -gt 0 ] && flag "$n crash dumps stored in BIOS memory (efi_pstore): a full NVRAM can lose boot entries"
    grep -q 'efi_pstore.pstore_disable=0' /mnt/etc/default/grub &&
        flag "crash dumping into BIOS memory is ON (efi_pstore.pstore_disable=0), turn it off if not debugging"
    fsck.fat -n "$ESP" 2>&1 | grep -qiE 'dirty|corrupt' && flag "EFI partition is dirty/corrupt (hard power-offs or hung shutdowns)"
    grep -q 'BBS(' <<< "$(efibootmgr -v)" &&
        flag "CSM (legacy boot) looks enabled in the BIOS: try disabling it, it can shuffle boot entries"
    [ -z "$FOUND" ] && echo "  nothing obvious, check the raw dump below"
}

diagnostics() {
    # fsck wants the EFI partition unmounted
    umount /mnt/boot/efi
    findings
    h "EFI partition check";  fsck.fat -n "$ESP"
    mount "$ESP" /mnt/boot/efi

    h "machine";       date; cat /sys/class/dmi/id/{board_name,bios_version,bios_date}
    h "GPUs, which one the BIOS booted on, monitor ports"
    lspci -nn | grep -E 'VGA|Display|3D'
    local c; for c in /sys/bus/pci/devices/*/boot_vga; do echo "$c: $(cat "$c")"; done
    grep -H . /sys/class/drm/card*-*/status
    h "drives";        lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,PARTUUID,MODEL
    h "boot entries";  efibootmgr -v
    h "BIOS memory";   df -h /sys/firmware/efi/efivars; ls /sys/firmware/efi/efivars | grep '^dump-' | head

    h "every EFI file on every drive"
    local p d=/tmp/esp; mkdir -p $d
    for p in $(lsblk -rnpo NAME,FSTYPE | awk '$2=="vfat" {print $1}'); do
        echo "--- $p"
        if [ "$p" = "$ESP" ]; then
            (cd /mnt/boot/efi && find . -iname '*.efi' -exec ls -l --time-style=long-iso {} + -exec sha1sum {} +); df -h /mnt/boot/efi
        elif mount -o ro "$p" $d 2>/dev/null; then
            (cd $d && find . -iname '*.efi' -exec ls -l --time-style=long-iso {} +); umount $d
        fi
    done

    h "installed system";  cat /mnt/etc/fstab; echo; grep -v '^#' /mnt/etc/default/grub | grep .
    ls -l --time-style=long-iso /mnt/boot /mnt/boot/grub/grub.cfg
    h "grub.cfg: entries and UUIDs"
    grep -E '^\s*(menuentry|submenu) ' /mnt/boot/grub/grub.cfg | cut -d"'" -f2
    grep -oE '(root=UUID=|--fs-uuid --set=root )[^ ]+' /mnt/boot/grub/grub.cfg | sort | uniq -c
    h "package history"; grep -E '(upgraded|installed|removed|downgraded) (grub|efibootmgr|linux|mkinitcpio|os-prober) ' /mnt/var/log/pacman.log | tail -20

    h "last boots";  journalctl -D /mnt/var/log/journal --list-boots --no-pager | tail -10
    h "disk / filesystem / firmware errors, last 10 boots"
    for p in 0 1 2 3 4 5 6 7 8 9; do
        echo "--- boot -$p (last line shows if it shut down cleanly)"
        journalctl -D /mnt/var/log/journal -b -$p --no-pager 2>/dev/null |
            grep -iE 'FAT-fs|EXT4-fs (error|warning)|recover|I/O error|nvme.*(timeout|reset|abort)|efivar|pstore:' | head -8
        journalctl -D /mnt/var/log/journal -b -$p -n 1 --no-pager 2>/dev/null
    done
    h "saved crash dumps"; ls -l /mnt/var/lib/systemd/pstore
    h "drive health"
    for p in $(lsblk -dnpo NAME,TYPE | awk '$2=="disk" {print $1}'); do
        echo "--- $p"; smartctl -H -A "$p" | tail -n +4
    done
}

grub() {
    arch-chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi "$@"
}

printf '\n1) fix (the usual)\n2) fix + fallback copy (if the BIOS forgets the GRUB entry)\n3) diagnostics only\n'
read -rp "Pick [1]: " PICK
LOG=/tmp/grub_$(date +%Y%m%d_%H%M%S).log
read -rp "What did you see when it broke? (grub rescue, grub> prompt, straight into BIOS...): " SAW
{
    echo "what happened: ${SAW:-not said}"
    diagnostics
    if [ "$PICK" != 3 ]; then
        echo; echo "### repair"
        { [ "$PICK" != 2 ] || grub --removable; } &&
        grub --bootloader-id=GRUB &&
        arch-chroot /mnt grub-mkconfig -o /boot/grub/grub.cfg &&
        echo "==> FIXED" || echo "xx  FAILED, read above"
        echo; efibootmgr
    fi
} 2>&1 | tee "$LOG"

read -rp "Save the log to the Ventoy drive? [y/N] " a
if [[ $a == [yY]* ]]; then
    V=$(blkid -L Ventoy)
    mkdir -p /tmp/vtoy
    # if you booted the ISO through Ventoy the partition is busy, so map it again
    mount "$V" /tmp/vtoy 2>/dev/null || ntfs-3g "$V" /tmp/vtoy 2>/dev/null || {
        dmsetup create vtoylog --table "0 $(blockdev --getsz "$V") linear $V 0" &&
        ntfs-3g /dev/mapper/vtoylog /tmp/vtoy; }
    if mountpoint -q /tmp/vtoy && cp "$LOG" /tmp/vtoy/; then echo "==> saved ${LOG##*/}"; else echo "xx  could not save, it's in $LOG"; fi
    umount /tmp/vtoy 2>/dev/null; dmsetup remove vtoylog 2>/dev/null
fi

umount -R /mnt
echo "Done, type: reboot"
