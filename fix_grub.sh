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

diagnostics() {
    date; lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MODEL
    echo; efibootmgr -v
    echo; cat /mnt/etc/fstab
    echo; find /mnt/boot -iname '*.efi' -o -name 'vmlinuz*' -o -name '*.img' -o -name grub.cfg | xargs ls -l
    echo; grep -E '(upgraded|installed) (grub|linux|nvidia)' /mnt/var/log/pacman.log | tail -15
}

grub() {
    arch-chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi "$@"
}

printf '\n1) fix (the usual)\n2) fix + fallback copy (if the BIOS forgets the GRUB entry)\n3) diagnostics only\n'
read -rp "Pick [1]: " PICK
LOG=/tmp/grub_$(date +%Y%m%d_%H%M%S).log
{
    echo "### before"; diagnostics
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
