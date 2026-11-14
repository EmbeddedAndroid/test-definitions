#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# Closing a protected buffer's tee_shm and dma-buf fds around a TA call
# that uses it releases the pool, and OP-TEE may refuse the reclaim (the
# SPMC answers FFA_DENIED for an active memory object). No DIAG knob.
# A 4 MiB buffer: first one call that succeeds with the fds closed after
# it returns (its reclaim must succeed), then by mode, until the first
# refused reclaim (a kept pool costs <pool KiB> of CMA):
#   mid  4 KiB frames (an 18 ms call), the fds closed during it at a sweep
#        of delays
#   err  a 64 MiB buffer (the TA fails the call early, 0xffff000c), the
#        fds closed 100 ms after the call started (it has returned)
# A refused reclaim is the precondition, not the property: without one
# the pool cases skip. Cases:
#   race-after-call-ok     the call succeeded, the closes came after it
#   race-after-reclaim-ok  and that reclaim was not refused
#   race-overlap           mid: the closes started inside a call that
#                          succeeded, at least once
#   race-err-early         err: the call failed early, before the closes
#   race-reclaim-refused   a reclaim was refused (dmesg "mem_reclaim: ",
#                          any FF-A reclaim failure)
#   race-no-refcount-warn  no "Unexpected refcount" WARN
#   race-pool-kept         after a refused reclaim the pool stays allocated
#                          ("reclaim failed ... leaking", CmaFree 2 s later
#                          still at least <pool KiB> - 4096 lower)
#   race-next-alloc        a protected buffer can still be allocated
#   race-no-oops

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
POOL_KIB="131072"
SIZE="4194304"
MODE="mid"
DELAYS="0 200 500 1000 2000 5000 10000 20000 50000 100000"
ROUNDS="5"
TA_DIR="/lib/optee_armtz"
TA="1b7d45ae-0f97-4ee8-bdeb-f05a852de180.ta"

while getopts "m:p:r:h" o; do
    case "$o" in
        m) MODE="${OPTARG}" ;;
        p) POOL_KIB="${OPTARG}" ;;
        r) ROUNDS="${OPTARG}" ;;
        h|*) echo "Usage: $0 [-m mid|err] [-p <pool KiB>] [-r <rounds>]" 1>&2; exit 1 ;;
    esac
done
case "${POOL_KIB}${ROUNDS}" in
    ""|*[!0-9]*) echo "Usage: $0 [-m mid|err] [-p <pool KiB>] [-r <rounds>]" 1>&2; exit 1 ;;
esac
case "${MODE}" in
    mid) FRAME=4096; RSIZE="${SIZE}"; MCASE=race-overlap ;;
    err) FRAME=1048576; RSIZE=67108864; DELAYS="100000"; MCASE=race-err-early ;;
    *) echo "Usage: $0 [-m mid|err] [-p <pool KiB>] [-r <rounds>]" 1>&2; exit 1 ;;
esac
export RESULT_FILE
create_out_dir "${OUTPUT}"

cma_free() {
    sed -n 's/^CmaFree: *\([0-9]*\) kB$/\1/p' /proc/meminfo
}

check() {
    if [ "$2" -eq 0 ]; then report_pass "$1"; else report_fail "$1"; fi
}

# dmesg since the marker line <tag> of this run (a line count misses
# lines once the ring buffer has wrapped); fails when the marker is gone
RUN="$$"
mark() {
    echo "tee-protmem-race: mark ${RUN} $1" > /dev/kmsg
}
since() {
    dmesg | grep -q "tee-protmem-race: mark ${RUN} $1\$" || return 1
    dmesg | sed -n "/tee-protmem-race: mark ${RUN} $1\$/,\$p"
}
# <case> passes when the dmesg since <tag> exists and has no line
# matching <ERE>
absent() {
    if ! log="$(since "$2")"; then
        info_msg "dmesg marker $2 gone"
        report_fail "$1"
    elif echo "${log}" | grep -E -q "$3"; then
        report_fail "$1"
    else
        report_pass "$1"
    fi
}

CASES="race-after-call-ok race-after-reclaim-ok ${MCASE} race-reclaim-refused race-no-refcount-warn race-pool-kept race-next-alloc race-no-oops"
fail_all() {
    info_msg "$1"
    for c in ${CASES}; do report_fail "${c}"; done
    exit 0
}
[ -x ./protmem-race ] && [ -x ./protmem-cycle ] && [ -f "./ta/${TA}" ] ||
    fail_all "missing ./protmem-race, ./protmem-cycle or the TA"
cp "./ta/${TA}" "${TA_DIR}/" || fail_all "cannot install the TA in ${TA_DIR}"
trap 'rm -f "${TA_DIR:?}/${TA}"' EXIT
trap 'exit 1' INT TERM

mark start
out="$(./protmem-race "${SIZE}" 4096 3000000)"
echo "after: ${out}"
mark after
if echo "${out}" | grep -q "rc 0 (ok) ret 0x0 .*overlap 0"; then
    report_pass race-after-call-ok
    absent race-after-reclaim-ok start "mem_reclaim: "
else
    report_fail race-after-call-ok
    report_skip race-after-reclaim-ok
fi

hit=1
refused=1
F0=""
for r in $(seq "${ROUNDS}"); do
    for d in ${DELAYS}; do
        F0="$(cma_free)"
        if ! out="$(./protmem-race "${RSIZE}" "${FRAME}" "${d}")"; then
            info_msg "${MODE} round ${r}: ${out}"
            hit=1
            break 2
        fi
        echo "${MODE} round ${r}: ${out}"
        echo "tee-protmem-race: ${MODE} round ${r} delay ${d} done" > /dev/kmsg
        if [ "${MODE}" = err ]; then
            echo "${out}" | grep -q "rc 0 (ok) ret 0xffff000c origin 4, overlap 0" && hit=0
        else
            echo "${out}" | grep -q "rc 0 (ok) ret 0x0 .*overlap 1" && hit=0
        fi
        if since after | grep -q "mem_reclaim: "; then
            refused=0
            break 2
        fi
    done
done
F1="$(cma_free)"
sleep 2
F2="$(cma_free)"
info_msg "CmaFree before the last round ${F0} kB, right after ${F1} kB, 2 s later ${F2} kB"
check "${MCASE}" "${hit}"
if [ "${refused}" -eq 0 ]; then
    report_pass race-reclaim-refused
else
    info_msg "no reclaim was refused"
    report_skip race-reclaim-refused
fi
absent race-no-refcount-warn start "Unexpected refcount"
if [ "${refused}" -eq 0 ]; then
    since after | grep -q "reclaim failed ([^)]*), leaking [0-9]* bytes at" &&
        [ "$((F0 - F2))" -ge "$((POOL_KIB - 4096))" ]
    check race-pool-kept $?
else
    report_skip race-pool-kept
fi
./protmem-cycle 1048576
check race-next-alloc $?
info_msg "CmaFree at the end $(cma_free) kB"
since start || true
absent race-no-oops start "Unable to handle kernel|Internal error:|BUG: |Kernel panic"
