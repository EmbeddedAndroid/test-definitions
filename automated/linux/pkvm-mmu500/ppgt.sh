#!/bin/sh
# ppgt.sh kvm|pkvm OUT: on the EVK as root. With
# the CP aperture call refused, two GPU clients at once must each get their
# own page table (msm private VM; the CP switches TTBR0 through the aperture
# firmware set at boot) and render without SMMU faults. Private VMs are
# counted from msm's gem debugfs (a VM with a task is a private one). Then,
# with the GPU held on, the aperture GC slot and control are read
# (firmware: 0xc0000 = context bank 0, control 2), and msm's aperture
# messages are listed. With a third argument wprobe, the host then writes
# the GC slot to context bank 1 (0xc1000) with no GPU client running, reads
# it back, restores 0xc0000 and reads again: whether the host can move the
# aperture itself. OUT/ppgt.txt.
set -u
M=$1 OUT=$2 W=${3:-}; mkdir -p $OUT; R=$OUT/ppgt.txt; : > $R
P=${BIN:-/root}/sgprobe
GPU=$(ls -d /sys/bus/platform/devices/*.gpu 2>/dev/null | head -1)
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
GEM=$(ls /sys/kernel/debug/dri/*/gem 2>/dev/null | head -1)
dmesg -c > /dev/null
FD_MESA_DEBUG=sysmem ${BIN:-/root}/gpd-e2e hclear 8 > $OUT/e2e-1.txt 2>&1 &
p1=$!
FD_MESA_DEBUG=sysmem ${BIN:-/root}/gpd-e2e hclear 8 > $OUT/e2e-2.txt 2>&1 &
p2=$!
: > $OUT/vms.txt
for t in 1 2 3 4 5 6; do
	sleep 1
	[ -n "$GEM" ] && cat $GEM > $OUT/gem-$t.txt 2>&1
	grep -o ':gpd-e2e: vm=[0-9a-fx]*' $OUT/gem-$t.txt 2>/dev/null >> $OUT/vms.txt
done
wait $p1; r1=$?; wait $p2; r2=$?
grep -q '^E2E RESULT PASS' $OUT/e2e-1.txt && r1=pass || r1="fail($r1)"
grep -q '^E2E RESULT PASS' $OUT/e2e-2.txt && r2=pass || r2="fail($r2)"
vms=$(sort -u $OUT/vms.txt | wc -l)
dmesg > $OUT/dmesg.txt
f=$(grep -ciE 'arm-smmu.*(fault|unhandled)|context fault|global fault|Unhandled' $OUT/dmesg.txt)
echo on > $GPU/power/control; sleep 1
gc=$($P r 0x3d60000 | cut -d' ' -f2-); ctl=$($P r 0x3d60008 | cut -d' ' -f2-)
wp=skipped
if [ "$W" = wprobe ]; then
	$P w 0x3d60000 0xc1000 > $OUT/wprobe.txt 2>&1
	w1=$($P r 0x3d60000 | cut -d' ' -f2-)
	$P w 0x3d60000 0xc0000 >> $OUT/wprobe.txt 2>&1
	w2=$($P r 0x3d60000 | cut -d' ' -f2-)
	wp="wrote-cb1-read:$w1,restored-read:$w2"
fi
echo auto > $GPU/power/control
am=$({ cat /run/hw-boot-dmesg.txt; cat $OUT/dmesg.txt; } | grep -c -i 'smmu aperture')
echo "PPGT mode=$M e2e1=$r1 e2e2=$r2 private-vms=$vms smmu-faults=$f aperture-gc=$gc aperture-ctrl=$ctl msm-aperture-msgs=$am host-write=$wp" | tee -a $R
{ cat /run/hw-boot-dmesg.txt; cat $OUT/dmesg.txt; } | grep -i 'aperture' | head -5
