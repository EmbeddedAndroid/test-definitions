#!/bin/sh
# probe.sh MODE OUT: on the EVK as root, on a kernel without
# IO_STRICT_DEVMEM. Host-side view of the apps SMMU (0x15000000) and the
# GPU SMMU (0x3da0000) through /dev/mem (sgprobe), the GPU held active.
# MODE kvm: read-only control (the hardware's own ID values, the top
# bank's page readable). MODE pkvm: what the host must see and lose:
# one bank less and no VMID16 in the IDs, the top bank's page faults, its
# CBAR/CBA2R read 0 and writes to them are dropped, sCR0.CLIENTPD cannot
# be set. One "CHECK name PASS|FAIL|INFO detail" line each in OUT/probe.txt.
# SEC (secure streams): the number of secure streams OP-TEE parked on the
# apps SMMU's top groups and banks; the host then sees SEC + 1 banks and
# SEC groups less, and the secure banks' pages fault too.
set -u
MODE=$1 OUT=$2 SEC=${3:-0}; mkdir -p $OUT; R=$OUT/probe.txt; : > $R
P=${BIN:-/root}/sgprobe
GPU=$(ls -d /sys/bus/platform/devices/*.gpu 2>/dev/null | head -1)
chk() { echo "CHECK $1 $2 $3" | tee -a $R; }
val() { $P r $1 | cut -d' ' -f2; }
echo on > $GPU/power/control; sleep 1
echo "gpu $GPU runtime $(cat $GPU/power/runtime_status)" | tee -a $R
# real NUMCB per SMMU (KVM control readings of this EVK: apps 112, GPU 25)
for s in apps:0x15000000:112 gpu:0x3da0000:25; do
	n=${s%%:*}; r=${s#*:}; B=${r%%:*}; REAL=${r#*:}
	ID0=$(val $((B + 0x20))); ID1=$(val $((B + 0x24))); ID2=$(val $((B + 0x28))); SCR0=$(val $B)
	NSMR=$((ID0 & 0xff)); NCB=$((ID1 & 0xff)); NPG=$((1 << (((ID1 >> 28) & 7) + 1))); V16=$(((ID2 >> 15) & 1))
	echo "$n base $B id0 $ID0 id1 $ID1 id2 $ID2 scr0 $SCR0: groups $NSMR banks $NCB numpage $NPG vmid16 $V16" | tee -a $R
	H0=$((B + NPG * 0x1000))
	if [ $MODE = kvm ]; then
		TOP=$((B + (NPG + NCB - 1) * 0x1000))
		chk $n-kvm-banks INFO "$NCB banks, vmid16 $V16 (hardware view)"
		o=$($P r $TOP); echo "$o" | grep -q FAULT && chk $n-kvm-top-page FAIL "$o" || chk $n-kvm-top-page PASS "$o"
		continue
	fi
	S=0; [ $n = apps ] && S=$SEC
	[ $NCB = $((REAL - 1 - S)) ] && chk $n-banks PASS "host sees $NCB of $REAL banks" || chk $n-banks FAIL "host sees $NCB banks (want $((REAL - 1 - S)))"
	[ $V16 = 0 ] && chk $n-vmid16-hidden PASS "id2 $ID2" || chk $n-vmid16-hidden FAIL "id2 $ID2"
	# the shadow bank is the hardware's top bank, the first one past the host's
	SH=$((B + (NPG + NCB) * 0x1000))
	o=$($P r $H0); echo "$o" | grep -q FAULT && chk $n-host-bank0 FAIL "$o" || chk $n-host-bank0 PASS "$o"
	for a in $SH $((SH + 0x20)); do
		o=$($P r $a); echo "$o" | grep -q FAULT && chk $n-shadow-page PASS "$o" || chk $n-shadow-page FAIL "$o"
	done
	if [ $S -gt 0 ]; then
		[ $NSMR = $((192 - S)) ] && chk $n-s3-groups PASS "host sees $NSMR of 192 groups" || chk $n-s3-groups FAIL "host sees $NSMR groups (want $((192 - S)))"
		i=1; f=0; while [ $i -le $S ]; do
			o=$($P r $((SH + i * 0x1000))); echo "$o" | grep -q FAULT || { f=1; chk $n-s3-bank-page FAIL "bank $((NCB + i)): $o"; }
			o=$($P r $((B + 0x1000 + (NCB + i) * 4))); [ "${o#* }" = 0x00000000 ] || { f=1; chk $n-s3-cbar-hidden FAIL "bank $((NCB + i)): $o"; }
			i=$((i + 1)); done
		[ $f = 0 ] && chk $n-s3-banks-fenced PASS "banks $((NCB + 1))..$((NCB + S)): pages fault, CBAR reads 0"
		f=0; g=$NSMR; while [ $g -lt 192 ]; do
			o=$($P r $((B + 0x800 + g * 4))); o2=$($P r $((B + 0xc00 + g * 4)))
			[ "${o#* }" = 0x00000000 ] && [ "${o2#* }" = 0x00000000 ] || { f=1; chk $n-s3-groups-hidden FAIL "group $g: $o $o2"; }
			$P w $((B + 0x800 + g * 4)) 0 > /dev/null
			g=$((g + 1)); done
		[ $f = 0 ] && chk $n-s3-groups-hidden PASS "groups $NSMR..191: SMR and S2CR read 0, writes of 0 sent"
	fi
	CBAR=$((B + 0x1000 + NCB * 4)); CBA2R=$((B + 0x1800 + NCB * 4))
	o=$($P r $CBAR); [ "${o#* }" = 0x00000000 ] && chk $n-shadow-cbar-hidden PASS "$o" || chk $n-shadow-cbar-hidden FAIL "$o"
	o=$($P w $CBAR 0x00010000); o2=$($P w $CBA2R 0)
	[ "${o#* }" = 0x00000000 ] && chk $n-shadow-cbar-write INFO "written, reads $o $o2 (dropped if DMA still works after)" ||
		chk $n-shadow-cbar-write FAIL "$o"
	# stage 1 only, ID0.S2TS (29) and ID0.NTS (28) hidden
	[ $(( ID0 & 0x30000000 )) = 0 ] && chk $n-stage1-only PASS "id0 $ID0" || chk $n-stage1-only FAIL "id0 $ID0"
	# the host only changes CACHE_LOCK (26), S2CRB_TLBEN (10), SMTNMB_TLBEN (8) of sACR
	ACR=$(val $((B + 0x10))); KEEP=$(( ACR & ~0x04000500 & 0xffffffff ))
	o=$($P w $((B + 0x10)) $(( ACR & 0x04000500 ))); $P w $((B + 0x10)) $ACR > /dev/null
	if [ $KEEP = 0 ]; then chk $n-sacr-kept INFO "sacr $ACR: no bit outside the host mask to keep"
	elif [ $(( ${o#* } & ~0x04000500 & 0xffffffff )) = $KEEP ]; then chk $n-sacr-kept PASS "sacr $ACR, write of the mask only reads $o"
	else chk $n-sacr-kept FAIL "sacr $ACR, write of the mask only reads $o"; fi
	o=$($P w $B $((SCR0 | 1))); $P w $B $SCR0 > /dev/null
	[ $(( ${o#* } & 1 )) = 0 ] && chk $n-clientpd PASS "sCR0 | CLIENTPD written, reads $o" || chk $n-clientpd FAIL "$o"
done
echo auto > $GPU/power/control
