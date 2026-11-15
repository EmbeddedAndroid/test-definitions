#!/bin/bash
# kbuild.sh [extra cmdline]: one Eliza EVK kernel on the lease with a fresh
# QCDFP: tools/vm-kernel.sh on linux eliza-evk-el2 (3def28b426c7c, the tree
# of the baseline kernel QCDFP-261105-682), config kernel-292 + olddefconfig,
# initramfs = rootfs QCDFP-261105-675, EXTRA_CMDLINE appended to the UKI
# cmdline (default kvm-arm.mode=protected). Prints the kernel FP.
set -euo pipefail
E=/home/tyler/monza/eliza-pkvm; cd $E
X=${1-kvm-arm.mode=protected}
# REF (default eliza-evk-el2) and KCONFIG_ENABLE pass through to vm-kernel.sh.
R=${REF:-eliza-evk-el2}
K=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out)
echo "$K kernel $R extra-cmdline [$X] kconfig-enable [${KCONFIG_ENABLE:-}] dtb [${DTB:-eliza-cqs-evk-el2}]" >> out/$K/meta.txt
tools/vm.sh "cd /monza/evk && INITRAMFS=/monza/evk/xfer/rootfs-675.cpio.gz EXTRA_CMDLINE='$X' KCONFIG_ENABLE='${KCONFIG_ENABLE:-}' DTB='${DTB:-}' PERSIST='${PERSIST:-}' bash tools/vm-kernel.sh $K $R > out-$K.log 2>&1; tail -1 out-$K.log" | grep -q KERNEL-DONE || { echo "$K kernel build failed" >&2; exit 1; }
tools/vm.sh "cat /monza/evk/out/$K/sources.txt /monza/evk/out/$K/SHA256SUMS" > out/$K/sources.txt
echo "$K"
