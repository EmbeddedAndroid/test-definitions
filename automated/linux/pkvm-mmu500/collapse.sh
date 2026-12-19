#!/bin/sh
# collapse.sh N OUT: on the EVK as root. N rounds of: let the
# GPU runtime-suspend (its SMMU and CX GDSC with it), render (gpd-e2e
# hclear), then with the GPU held active read the GPU SMMU's ID1 and the
# shadow bank's page through /dev/mem: after every power-up the host must
# still see one bank less and lose the shadow bank. Also records GPU_CC_CX_BCR,
# and while suspended whether the CX domain is off (off=released) or held in
# reset (off=held, only with the old GPU_CC trap). OUT/collapse.txt.
set -u
N=$1 OUT=$2; mkdir -p $OUT; R=$OUT/collapse.txt; : > $R
P=${BIN:-/root}/sgprobe; B=0x3da0000
GPU=$(ls -d /sys/bus/platform/devices/*.gpu 2>/dev/null | head -1)
for i in $(seq 1 $N); do
	echo auto > $GPU/power/control
	t=0; while [ "$(cat $GPU/power/runtime_status)" != suspended ] && [ $t -lt 30 ]; do sleep 1; t=$((t + 1)); done
	st=$(cat $GPU/power/runtime_status)
	# Suspended: is the CX domain off, and is BLK_ARES held
	hw=$($P r 0x3d99124 | cut -d' ' -f2); br=$($P r 0x3d9910c | cut -d' ' -f2)
	if [ $((hw >> 31 & 1)) = 1 ]; then off=on; elif [ $((br & 1)) = 1 ]; then off=held; else off=released; fi
	dmesg -c > /dev/null
	FD_MESA_DEBUG=sysmem ${BIN:-/root}/gpd-e2e hclear 3 > $OUT/e2e-$i.txt 2>&1; rc=$?
	grep -q '^E2E RESULT PASS' $OUT/e2e-$i.txt || rc="fail($rc)"
	f=$(dmesg | grep -ciE 'arm-smmu.*(fault|unhandled)|context fault|global fault|Unhandled')
	echo on > $GPU/power/control; sleep 1
	id1=$($P r $((B + 0x24)) | cut -d' ' -f2); ncb=$((id1 & 0xff)); npg=$((1 << (((id1 >> 28) & 7) + 1)))
	sh=$($P r $((B + (npg + ncb) * 0x1000)))
	# GPU_CC_CX_BCR as the host reads it
	bcr=$($P r 0x3d9910c | cut -d' ' -f2-)
	cc="vote7000=$($P r 0x3d97000 | cut -d' ' -f2-) gdscr9110=$($P r 0x3d99110 | cut -d' ' -f2-) hwctrl9124=$($P r 0x3d99124 | cut -d' ' -f2-)"
	echo "ROUND $i before=$st off=$off e2e=$rc smmu-faults=$f host-banks=$ncb shadow-page=$(echo "$sh" | grep -q FAULT && echo fault || echo READABLE) bcr=$bcr gpu=$(cat $GPU/power/runtime_status) $cc" | tee -a $R
done
echo auto > $GPU/power/control
