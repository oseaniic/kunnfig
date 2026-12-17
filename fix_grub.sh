#!/usr/bin/env bash
# fix_grub.sh - run from the Arch live ISO: bash fix_grub.sh
# Same commands as always, but it finds the drives by itself.

die() { echo "xx  $*"; exit 1; }
[ -d /sys/firmware/efi ] || die "Booted in BIOS mode, reboot the USB in UEFI mode."
mountpoint -q /mnt && die "/mnt is in use, run: umount -R /mnt"

# Root = the ext4 partition that has Arch on it
ROOTS=()
for p in $(lsblk -rnpo NAME,FSTYPE | awk '$2=="ext4" {print $1}'); do
    mount -o ro "$p" /mnt 2>/dev/null || continue
    [ -f /mnt/etc/arch-release ] && ROOTS+=("$p")
    umount /mnt
done
[ ${#ROOTS[@]} -gt 0 ] || die "No Arch install found, check: lsblk -f"
ROOT=${ROOTS[0]}
if [ ${#ROOTS[@]} -gt 1 ]; then
    echo "Which Arch?"; select ROOT in "${ROOTS[@]}"; do [ -n "$ROOT" ] && break; done
fi

# EFI partition = whatever that install's fstab mounts on /boot/efi
mount "$ROOT" /mnt || die "Could not mount $ROOT"
ESP=$(findfs "$(awk '$1!~/^#/ && $2=="/boot/efi" {print $1}' /mnt/etc/fstab)" 2>/dev/null)
[ -n "$ESP" ] || die "No /boot/efi in $ROOT's fstab, check: lsblk -f"
mount "$ESP" /mnt/boot/efi || die "Could not mount $ESP"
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
