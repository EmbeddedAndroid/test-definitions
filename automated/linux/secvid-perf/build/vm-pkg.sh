#!/bin/bash
# vm-pkg.sh <fw FP> <kernel FP> <out tar.gz>: runs ON the CIL VM. Builds the
# qcomflash tarball for eliza-evk-emmc from the lab health-check flat set
# (/monza/evk/stock/core-image-base-eliza-evk-emmc, health job 537932, sha256
# 9887117dbbb3) with four members replaced, both A/B slots included (the
# rawprogram writes each file to its _a and _b partition):
#   tz.mbn   <- our signed TF-A BL2 (fw FP),      partitions tz_a/tz_b
#   uefi.elf <- our FIP ELF (BL31+OP-TEE+U-Boot), partitions uefi_a/uefi_b
#   efi.bin  <- our ESP with the UKI (kernel FP), partition efi
#   rootfs.img <- an empty 4 GiB ext4 (label rootfs) for the LAVA overlay
#                 (the Buildroot rootfs is the UKI initramfs)
# Everything else (XBL, AOP, CPUCP, devcfg, hyp, CDT, GPT) is the lab's stock.
# Top directory openbootstack-eliza-evk-emmc. Writes SOURCES.txt into it.
set -euo pipefail
F=${1:?fw FP} K=${2:?kernel FP} T=${3:?out}
S=/monza/evk/stock/core-image-base-eliza-evk-emmc FO=/monza/evk/out/$F KO=/monza/evk/out/$K
P=/monza/evk/pkg/$F-$K D=$P/openbootstack-eliza-evk-emmc
for f in $FO/tz.mbn $FO/fip.elf $KO/efi.bin; do [ -s $f ] || { echo "missing $f" >&2; exit 1; }; done
grep -aq "$F" $FO/tz.mbn || { echo "tz.mbn lacks $F" >&2; exit 1; }
rm -rf "$P"; mkdir -p "$D"
for f in $S/*; do
	case $(basename $f) in tz.mbn|uefi.elf|efi.bin|rootfs.img) ;; *) ln $f $D/ 2>/dev/null || cp $f $D/ ;; esac
done
cp $FO/tz.mbn $D/tz.mbn
cp $FO/fip.elf $D/uefi.elf
cp $KO/efi.bin $D/efi.bin
truncate -s 4G $D/rootfs.img
mkfs.ext4 -q -L rootfs -F $D/rootfs.img
{
	echo "package eliza-evk-emmc open boot stack, fw $F kernel $K"
	echo "base health-check qcomflash sha256 $(sha256sum < /monza/evk/stock/hc.tar.gz | cut -d' ' -f1)"
	sed 's/^/fw: /' $FO/sources.txt
	sed 's/^/kernel: /' $KO/sources.txt
	(cd $D && sha256sum tz.mbn uefi.elf efi.bin)
} > $D/SOURCES.txt
tar -C $P -czf "$T" openbootstack-eliza-evk-emmc
rm -rf "$P"
sha256sum "$T"
echo "PKG-DONE $T"
