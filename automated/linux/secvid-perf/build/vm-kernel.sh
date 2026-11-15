#!/bin/bash
# vm-kernel.sh <FP> [linux ref]: runs ON the CIL VM. Builds the Eliza kernel
# from /monza/evk/linux.git <ref> (default eliza-evk-el2 = linux-int
# qcom/integration fa07fc8bdb4b + the eliza-cqs-evk-el2 composite DTB) with
# the config of the port's demo kernel QCDFP-261030-292 (olddefconfig,
# everything built in, no modules) and LOCALVERSION=-<FP>, then the UKI
# (qcom-buildroot eliza.mk recipe: initramfs = the Buildroot rootfs of
# QCDFP-261029-186, cmdline root=/dev/ram0 + fp=<FP>, DTB
# qcom/$DTBN.dtb) and a 512 MiB FAT32 ESP with 512-byte sectors
# (eMMC). Output /monza/evk/out/<FP>/: vmlinuz.efi, eliza-cqs-evk-el2.dtb,
# uki.efi, efi.bin, kernel.config, sources.txt.
# INITRAMFS=<cpio.gz> replaces the 186 rootfs (e.g. a qb-evk.sh build);
# EXTRA_INITRD=<cpio> is appended as a second initramfs (DIAG only).
# EXTRA_CMDLINE="<args>" is appended to the UKI cmdline and recorded in
# sources.txt (eliza-pkvm: kvm-arm.mode=protected).
# KCONFIG_ENABLE="SYM ..." turns Kconfig symbols on after the base config
# (Phase 2: ARM_FFA_TRANSPORT), recorded in sources.txt.
set -euo pipefail
FP=${1:?FP} REF=${2:-eliza-evk-el2}
# DTB=<name> (default eliza-cqs-evk-el2; eliza-cqs-evk = the board DT without
# the EL2 overlay) is the DTB built and put in the UKI.
DTBN=${DTB:-eliza-cqs-evk-el2}
IRD=${INITRAMFS:-/monza/evk/xfer/rootfs-186.cpio.gz}
O=/monza/evk/out/$FP W=/monza/evk/wt/linux-$FP X=/monza/evk/xfer
# PERSIST=<name> keeps the worktree and the build directory under
# /monza/evk/persist/<name> between builds, so a later build (new FP,
# other ref) only recompiles what changed.
B=$O/b
[ ! -e "$O" ] || { echo "$O exists: fingerprints are never reused" >&2; exit 1; }
mkdir -p "$O"
if [ -n "${PERSIST:-}" ]; then
	W=/monza/evk/persist/$PERSIST/src B=/monza/evk/persist/$PERSIST/b
	mkdir -p "$B"
	[ -d "$W" ] || git --git-dir /monza/evk/linux.git worktree add -q --detach "$W" "$REF"
	git -C "$W" checkout -q --detach -f "$REF"
else
	git --git-dir /monza/evk/linux.git worktree add -q --detach "$W" "$REF"
	trap 'git --git-dir /monza/evk/linux.git worktree remove --force "$W"' EXIT
fi
echo "linux $(git -C "$W" rev-parse HEAD) $REF" > "$O/sources.txt"
echo "config $(sha256sum < $X/kernel-292.config | cut -c1-16) (QCDFP-261030-292 kernel.config)" >> "$O/sources.txt"
echo "initramfs $(sha256sum < $IRD | cut -c1-16) $IRD" >> "$O/sources.txt"
[ -z "${EXTRA_INITRD:-}" ] || echo "extra-initrd-diag $(sha256sum < $EXTRA_INITRD | cut -c1-16) $EXTRA_INITRD" >> "$O/sources.txt"
TC=/monza/qb-local/toolchains/aarch64/bin/aarch64-none-linux-gnu-
CMD="root=/dev/ram0 rw console=ttyMSM0,115200 earlycon fp=$FP${EXTRA_CMDLINE:+ $EXTRA_CMDLINE}"
echo "cmdline $CMD" >> "$O/sources.txt"
echo "dtb $DTBN" >> "$O/sources.txt"
[ -z "${KCONFIG_ENABLE:-}" ] || echo "kconfig-enable ${KCONFIG_ENABLE}" >> "$O/sources.txt"
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v /monza:/monza monza-build:2 bash -euo pipefail -c "
cd $W
mkdir -p $B && cp $X/kernel-292.config $B/.config
make -s O=$B ARCH=arm64 CROSS_COMPILE=$TC olddefconfig
scripts/config --file $B/.config --set-str LOCALVERSION -$FP --disable LOCALVERSION_AUTO
for c in ${KCONFIG_ENABLE:-}; do scripts/config --file $B/.config --enable \$c; done
make -s O=$B ARCH=arm64 CROSS_COMPILE=$TC olddefconfig
make -s -j\$(nproc) O=$B ARCH=arm64 CROSS_COMPILE=$TC vmlinuz.efi qcom/$DTBN.dtb > $O/kbuild.log 2>&1 || { tail -40 $O/kbuild.log; exit 1; }
cp $B/arch/arm64/boot/vmlinuz.efi $O/
cp $B/arch/arm64/boot/dts/qcom/$DTBN.dtb $O/
cp $B/.config $O/kernel.config
cp $B/System.map $O/
ukify build --linux=$O/vmlinuz.efi --initrd=$IRD ${EXTRA_INITRD:+--initrd=$EXTRA_INITRD} --cmdline='$CMD' \
	--efi-arch=aa64 --stub=/monza/evk/linuxaa64.efi.stub --os-release='NAME=Buildroot
ID=buildroot
VERSION_ID=$FP' \
	--devicetree=$O/$DTBN.dtb --output=$O/uki.efi
truncate -s 512M $O/efi.bin
mkfs.fat -F 32 -S 512 -n EFI $O/efi.bin > /dev/null
mmd -i $O/efi.bin ::/EFI ::/EFI/BOOT ::/EFI/Linux
mcopy -i $O/efi.bin $O/uki.efi ::/EFI/Linux/uki.efi
mcopy -i $O/efi.bin $O/uki.efi ::/EFI/BOOT/bootaa64.efi
"
[ -n "${PERSIST:-}" ] || rm -rf "$O/b"
grep -aq "$FP" "$O/vmlinuz.efi" || zcat -f "$O/vmlinuz.efi" 2>/dev/null | grep -aq "$FP" || true
grep -aq "fp=$FP${EXTRA_CMDLINE:+ $EXTRA_CMDLINE}" "$O/uki.efi" || { echo "UKI cmdline lacks $FP" >&2; exit 1; }
(cd "$O" && sha256sum vmlinuz.efi $DTBN.dtb uki.efi efi.bin > SHA256SUMS)
echo "KERNEL-DONE $FP"
