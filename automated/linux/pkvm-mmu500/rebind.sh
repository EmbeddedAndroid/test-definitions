#!/bin/sh
# rebind.sh MODE N OUT: on the EVK as root. N rounds of
# unbinding the GPU's driver and binding it again (the GPU detaches from
# and re-attaches to its SMMU, which powers down and up with it), then a
# render (gpd-e2e hclear). MODE pkvm also reads the GPU SMMU through
# /dev/mem with the GPU held active: the host must still see one bank less
# and lose the shadow bank. One "REBIND i ..." line per round in OUT/rebind.txt.
set -u
MODE=$1 N=$2 OUT=$3; mkdir -p $OUT; R=$OUT/rebind.txt; : > $R
P=${BIN:-/root}/sgprobe; B=0x3da0000
GPU=$(ls -d /sys/bus/platform/devices/*.gpu 2>/dev/null | head -1)
DEV=${GPU##*/}
DRV=$(readlink -f $GPU/driver)
echo "gpu $DEV driver ${DRV##*/}" | tee -a $R
[ -d "$DRV" ] || { echo "REBIND 0 no-driver" | tee -a $R; exit 0; }
for i in $(seq 1 $N); do
	dmesg -c > /dev/null
	echo $DEV > $DRV/unbind; ub=$?
	[ -e $GPU/driver ] && un=bound || un=unbound
	sleep 1
	echo $DEV > $DRV/bind; bd=$?
	t=0; while [ ! -e $GPU/driver ] && [ $t -lt 10 ]; do sleep 1; t=$((t + 1)); done
	[ -e $GPU/driver ] && rb=bound || rb=unbound
	FD_MESA_DEBUG=sysmem ${BIN:-/root}/gpd-e2e hclear 3 > $OUT/e2e-$i.txt 2>&1; rc=$?
	grep -q '^E2E RESULT PASS' $OUT/e2e-$i.txt || rc="fail($rc)"
	f=$(dmesg | grep -ciE 'arm-smmu.*(fault|unhandled)|context fault|global fault|Unhandled')
	o=$(dmesg | grep -cE 'Oops|Unable to handle|SError|WARNING:')
	x=""
	if [ $MODE = pkvm ]; then
		echo on > $GPU/power/control; sleep 1
		id1=$($P r $((B + 0x24)) | cut -d' ' -f2); ncb=$((id1 & 0xff)); npg=$((1 << (((id1 >> 28) & 7) + 1)))
		sh=$($P r $((B + (npg + ncb) * 0x1000)))
		x=" host-banks=$ncb shadow-page=$(echo "$sh" | grep -q FAULT && echo fault || echo READABLE)"
		echo auto > $GPU/power/control
	fi
	echo "REBIND $i unbind=$ub/$un bind=$bd/$rb e2e=$rc smmu-faults=$f oops-warn=$o$x" | tee -a $R
	dmesg | grep -iE 'adreno|msm|gpu|arm-smmu 3da0000|Oops|WARNING' | head -20 > $OUT/dmesg-$i.txt
done
