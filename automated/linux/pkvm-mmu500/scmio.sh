#!/bin/sh
# scmio.sh kvm|pkvm OUTDIR: on the board. pKVM does not filter SMCs,
# so firmware must refuse the SMMU itself, in
# both boots alike. Raw SCM calls (psu_scmio.ko, which never stays loaded),
# one CHECK line per call:
# - SCM IO read and write into the apps and GPU MMU-500: EL3 a0 -3
# - GPU CP aperture onto bank 0 and onto the shadow bank: EL3 a0 -1
# - aperture availability query: a0 0, a1 0 (msm then skips the call)
# - TCSR_BOOT_MISC_DETECT read: a0 0 (control: EL3 answers what it allows)
# -2 and -4 would be EL2 refusals; Eliza EL3 never answers -2
# and has no -4 for these calls, so either one is a FAIL.
M=$1 D=$2; mkdir -p $D
dmesg -c > /dev/null
insmod ${BIN:-/root}/psu_scmio.ko 2> $D/insmod.txt
dmesg | grep 'SCMIO ' | sed 's/^\[[ 0-9.]*\] //' > $D/raw.txt
cat $D/insmod.txt $D/raw.txt
# busybox insmod retries with init_module after the -EAGAIN, so every
# line comes twice: the answers must agree
a0() { sed -n "s/^SCMIO $1 .* a0 \(-*[0-9]*\) .*/\1/p" $D/raw.txt | sort -u | awk 'NR == 1 { v = $0 } END { if (NR == 1) print v; else if (NR > 1) print "mixed" }'; }
a1() { sed -n "s/^SCMIO $1 .* a1 \([0-9a-fx]*\)$/\1/p" $D/raw.txt | sort -u | awk 'NR == 1 { v = $0 } END { if (NR == 1) print v; else if (NR > 1) print "mixed" }'; }
chk() { echo "CHECK $1 $2 $3" | tee -a $D/scmio.txt; }
: > $D/scmio.txt
want() { # name expected-a0 what
	v=$(a0 $1)
	[ "$v" = "$2" ] && chk $M-$1 PASS "$3 (a0 $v)" || chk $M-$1 FAIL "a0 '$v', want $2"
}
for n in apps-scr0 apps-shadow gpu-scr0 gpu-shadow apps-straddle apps-hi32 apps-smc32 \
	 w-apps-sgfar w-apps-shadow-far w-gpu-sgfar w-gpu-shadow-far w-apps-smc32; do
	want $n -3 "refused by EL3"
done
want tcsr-allowed 0 "answered by EL3"
for n in aperture-cb0 aperture-cb0-smc32 aperture-shadow; do
	want $n -1 "not supported by EL3"
done
v=$(a0 aperture-avail) w=$(a1 aperture-avail)
# psu_scmio prints a1 in hex (0x0)
[ "$v" = 0 ] && [ "$((w))" = 0 ] 2>/dev/null && chk $M-aperture-avail PASS "EL3 says unavailable (a0 0 a1 0)" || chk $M-aperture-avail FAIL "a0 '$v' a1 '$w'"
v=$(a0 gpu-cx-gdscr); chk $M-gpu-cx-gdscr INFO "EL3 a0 $v (S5 needs it allowed)"
grep -q -E 'a0 -[24] ' $D/raw.txt && chk $M-no-hyp-answer FAIL "a0 -2 or -4 seen" || chk $M-no-hyp-answer PASS "no -2/-4"
exit 0
