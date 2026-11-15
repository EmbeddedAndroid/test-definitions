#!/bin/bash
# p33-builds.sh [kernels]: P3.3 Eliza kernels on the lease (PKVM_LEASE), each
# with a fresh QCDFP, from xfer/p33-linux.bundle (next-20261103..):
#   XD  p33/iris-diag  p32/evk3 (kernel 1571 tree) + DIAG iris HFI/vb2 log
#   XF  p33/tee-inval  p32/evk3 + clean+invalidate of the pool before lend
#   X3R p32/evk3       the 1571 tree again (control), fresh FP
# Same config as p32: kvm-arm.mode=protected cma=384M, ARM_FFA_TRANSPORT
# PROC_KCORE NVHE_EL2_DEBUG PTDUMP_DEBUGFS DETECT_HUNG_TASK. FPs to
# logs/p33/kfp-<name>.
set -euo pipefail
E=/home/tyler/monza/eliza-pkvm; cd $E
mkdir -p logs/p33
export KCONFIG_ENABLE="ARM_FFA_TRANSPORT PROC_KCORE NVHE_EL2_DEBUG PTDUMP_DEBUGFS DETECT_HUNG_TASK"
for s in ${*:-XD}; do
	case $s in
	XD) export REF=p33/iris-diag ;;
	XF) export REF=p33/tee-inval ;;
	X3R) export REF=p32/evk3 ;;
	*) echo "unknown $s"; exit 1 ;;
	esac
	K=$(PERSIST=p33 bash tools/kbuild.sh "kvm-arm.mode=protected cma=384M") || { echo "kernel $s failed"; exit 1; }
	echo "$K" > logs/p33/kfp-$s
	echo "$(date -u +%T) kernel $s $REF $K"
done
echo P33-BUILDS-DONE
