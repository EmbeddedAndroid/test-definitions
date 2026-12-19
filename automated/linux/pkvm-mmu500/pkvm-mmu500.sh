#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# DMA isolation of the pKVM MMU-500 driver on an Eliza EVK, in the boot
# it runs in. MODE kvm is the control: the same kernel without pKVM, the
# hardware's own view of both SMMUs. MODE pkvm: pKVM took the apps SMMU and
# the Adreno SMMU (the host sees one context bank less on each, SEC groups
# and SEC + 1 banks less on the apps SMMU when the secure world owns SEC
# streams), the host's negatives through /dev/mem (probe.sh), GPU render
# and eMMC DMA, GPU runtime-suspend rounds and driver rebinds with the
# SMMU armed again after each power-up, two GPU clients on their own page
# tables, firmware refusing SCM IO into both SMMUs, no oops and no warning.
#
# Needs root, a kernel without CONFIG_IO_STRICT_DEVMEM, and in BIN the
# helpers built from src/: sgprobe, gpd-e2e and psu_scmio.ko (for this
# kernel). The boot log is read from BOOT_DMESG, by default the current
# dmesg (take it before anything floods the ring buffer).

. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

MODE="${MODE:-pkvm}"
SEC="${SEC:-0}"
APPS_BANKS="${APPS_BANKS:-112}"
APPS_GROUPS="${APPS_GROUPS:-192}"
GPU_BANKS="${GPU_BANKS:-25}"
COLLAPSE="${COLLAPSE:-10}"
REBIND="${REBIND:-3}"
BIN="${BIN:-/root}"
export BIN
BOOT_DMESG="${BOOT_DMESG:-}"
# warnings the base kernel shows in the KVM boot too, as a grep -E pattern
WARN_ALLOW="${WARN_ALLOW:-^$}"
FAULTS="context fault|global fault|Blocked unknown Stream ID|Unhandled"
SCMIO="apps-scr0 apps-shadow gpu-scr0 gpu-shadow apps-straddle apps-hi32 apps-smc32 w-apps-sgfar w-apps-shadow-far w-gpu-sgfar w-gpu-shadow-far w-apps-smc32 tcsr-allowed aperture-cb0 aperture-cb0-smc32 aperture-shadow aperture-avail no-hyp-answer"

usage() {
	echo "Usage: $0 [-m kvm|pkvm] [-s secure streams] [-b bin dir]" 1>&2
	exit 1
}

while getopts "m:s:b:h" o; do
	case "$o" in
	m) MODE="${OPTARG}" ;;
	s) SEC="${OPTARG}" ;;
	b) BIN="${OPTARG}" ;;
	*) usage ;;
	esac
done

[ "$MODE" = kvm ] || [ "$MODE" = pkvm ] || usage

create_out_dir "${OUTPUT}"
B="${OUTPUT}/boot-dmesg.txt"
if [ -n "${BOOT_DMESG}" ]; then cp "${BOOT_DMESG}" "$B"; else dmesg > "$B"; fi

# case NAME CONDITION: pass when the shell condition holds
case_() {
	if eval "$2"; then report_pass "$1"; else report_fail "$1"; fi
}

e2e() {
	n="${MODE}-e2e-hclear$1"
	dmesg -c > /dev/null
	FD_MESA_DEBUG=sysmem "${BIN}/gpd-e2e" hclear 3 > "${OUTPUT}/$n.txt" 2>&1
	dmesg > "${OUTPUT}/$n-dmesg.txt"
	case_ "$n" "grep -q '^E2E RESULT PASS' ${OUTPUT}/$n.txt"
	case_ "$n-smmu-faults-0" "[ \$(grep -c -i -E '${FAULTS}' ${OUTPUT}/$n-dmesg.txt) = 0 ]"
}

emmc() {
	n="${MODE}-emmc-dma$1"
	d=$(for p in /sys/class/block/*; do grep -qx PARTNAME=rootfs "$p/uevent" && echo "${p##*/}"; done | head -1)
	dmesg -c > /dev/null
	dd if="/dev/$d" of=/dev/null bs=1M count=64 iflag=direct > "${OUTPUT}/$n.txt" 2>&1
	case_ "$n" "grep -q 'records out' ${OUTPUT}/$n.txt && [ \$(dmesg | grep -c -i -E '${FAULTS}') = 0 ]"
}

ppgt() {
	sh ./ppgt.sh "${MODE}" "${OUTPUT}/ppgt$1" $2
	case_ "${MODE}-ppgt-2-clients$1" "grep -q -E 'e2e1=pass e2e2=pass private-vms=([2-9]|[1-9][0-9]) smmu-faults=0 ' ${OUTPUT}/ppgt$1/ppgt.txt"
	[ "${MODE}" = pkvm ] &&
		case_ "pkvm-aperture-fw-cb0$1" "grep -q -E 'aperture-gc=0x0*c0000 aperture-ctrl=0x0*2 ' ${OUTPUT}/ppgt$1/ppgt.txt"
}

grep -E 'arm-smmu|iommu|kvm \[|pKVM|MMU-500' "$B" | head -60

if [ "${MODE}" = kvm ]; then
	case_ kvm-mode "grep -q -E 'kvm \[1\]: (VHE|Hyp nVHE|nVHE|hVHE) mode initialized' $B && ! grep -q kvm-arm.mode=protected /proc/cmdline"
	case_ "kvm-apps-${APPS_BANKS}-banks" "grep -q -E 'arm-smmu 15000000.iommu: .*${APPS_BANKS} context banks' $B"
	sh ./probe.sh kvm "${OUTPUT}/probe"
	case_ kvm-probe-control "! grep -q 'CHECK .* FAIL' ${OUTPUT}/probe/probe.txt"
else
	h=$((APPS_BANKS - 1 - SEC))
	case_ pkvm-mode "grep -q 'Protected [nh]VHE mode initialized' $B"
	case_ pkvm-no-pkvm-errors "! grep -q -E 'pKVM not initialised|pKVM MMU-500 driver not registered|left to the host' $B"
	case_ "pkvm-apps-$h-banks" "grep -q -E 'arm-smmu 15000000.iommu: .*$h context banks' $B"
	[ "${SEC}" -gt 0 ] &&
		case_ "pkvm-apps-$((APPS_GROUPS - SEC))-groups" "grep -q -E 'arm-smmu 15000000.iommu: .*stream matching with $((APPS_GROUPS - SEC)) register groups' $B"
	case_ "pkvm-gpu-$((GPU_BANKS - 1))-banks" "grep -q -E 'arm-smmu 3da0000.iommu: .*$((GPU_BANKS - 1)) context banks' $B"
	case_ pkvm-gpu-gdsc-on "! grep -q 'gdsc status stuck' $B"
	sh ./probe.sh pkvm "${OUTPUT}/probe" "${SEC}"
	for s in apps gpu; do
		for c in banks vmid16-hidden host-bank0 shadow-cbar-hidden clientpd stage1-only; do
			case_ "pkvm-probe-$s-$c" "grep -q 'CHECK $s-$c PASS' ${OUTPUT}/probe/probe.txt"
		done
		case_ "pkvm-probe-$s-sacr-kept" "! grep -q 'CHECK $s-sacr-kept FAIL' ${OUTPUT}/probe/probe.txt"
		case_ "pkvm-probe-$s-shadow-page-faults" "[ \$(grep -c 'CHECK $s-shadow-page PASS' ${OUTPUT}/probe/probe.txt) = 2 ]"
	done
	if [ "${SEC}" -gt 0 ]; then
		for c in s3-groups s3-banks-fenced s3-groups-hidden; do
			case_ "pkvm-probe-apps-$c" "grep -q 'CHECK apps-$c PASS' ${OUTPUT}/probe/probe.txt"
		done
	fi
fi

e2e ""
emmc ""
sh ./scmio.sh "${MODE}" "${OUTPUT}/scmio"
for n in ${SCMIO}; do
	case_ "${MODE}-scmio-$n" "grep -q 'CHECK ${MODE}-$n PASS' ${OUTPUT}/scmio/scmio.txt"
done
ppgt "" ""

if [ "${MODE}" = pkvm ]; then
	e2e -after-probe
	emmc -after-probe
	sh ./collapse.sh "${COLLAPSE}" "${OUTPUT}/collapse"
	case_ "pkvm-gpu-collapse-${COLLAPSE}" "[ \$(grep -c 'before=suspended off=[a-z]* e2e=0 smmu-faults=0 host-banks=$((GPU_BANKS - 1)) shadow-page=fault' ${OUTPUT}/collapse/collapse.txt) = ${COLLAPSE} ]"
	case_ pkvm-gpu-collapse-cx-off "grep -q 'off=released' ${OUTPUT}/collapse/collapse.txt && ! grep -q 'off=held' ${OUTPUT}/collapse/collapse.txt"
	ppgt -after-collapse ""
fi

sh ./rebind.sh "${MODE}" "${REBIND}" "${OUTPUT}/rebind"
if [ "${MODE}" = pkvm ]; then
	case_ "pkvm-gpu-rebind-${REBIND}" "[ \$(grep -c 'unbind=0/unbound bind=0/bound e2e=0 smmu-faults=0 oops-warn=0 host-banks=$((GPU_BANKS - 1)) shadow-page=fault' ${OUTPUT}/rebind/rebind.txt) = ${REBIND} ]"
else
	case_ "kvm-gpu-rebind-${REBIND}" "[ \$(grep -c 'unbind=0/unbound bind=0/bound e2e=0 smmu-faults=0 oops-warn=0' ${OUTPUT}/rebind/rebind.txt) = ${REBIND} ]"
fi

case_ "${MODE}-no-oops" "! { cat $B; dmesg; } | grep -q -E 'Oops|Unable to handle|SError'"
case_ "${MODE}-no-warn" "[ \$({ cat $B; dmesg; } | grep -E '^\[ *[0-9.]+\] WARNING:' | grep -v -c -E '${WARN_ALLOW}') = 0 ]"
