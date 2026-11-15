#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# Unbinding the optee driver while a protected-memory pool is kept after a
# failed reclaim must not block: the pool is reclaimed then, or its pages
# stay leaked without holding the TEE device. Needs a DIAG kernel with the
# optee parameter diag_bad_protmem_reclaim (see tee-protmem-reclaim.sh) and
# its "DIAG: teardown reclaim" log line. Stops tee-supplicant, which holds
# the supplicant device, and restarts it after the rebind.
#   -m retry  the reclaim at unbind succeeds: CmaFree comes back
#   -m leak   the knob stays armed, so it fails too: CmaFree stays low; the
#             pool is lost for the rest of the boot, so run this mode last
# If the unbind does not return (kernel without the fix) the remaining
# cases fail and the driver stays unbound: a bind would block on the
# device lock the stuck unbind holds.
# Cases (unbind-<mode>-...):
#   kept      the forced reclaim kept the pool (CmaFree >= pool - 4096 kB lower)
#   returns   the unbind returns within 60 s and /dev/tee0 is gone
#   teardown  the teardown retry ran: rc 0 (retry), rc < 0 and "reclaim
#             retry failed" (leak); skipped when the pool was not kept
#   cma       retry: CmaFree back within 4096 kB; leak: still >= pool - 4096
#             lower; skipped when the pool was not kept
#   rebind    bind brings /dev/tee0 back
#   alloc     a protected buffer can be allocated after the rebind
#   no-oops

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
POOL_KIB="131072"
SIZE="1048576"
MODE="retry"
P="/sys/module/optee/parameters/diag_bad_protmem_reclaim"
DRV="/sys/bus/arm_ffa/drivers/optee"
HT="/proc/sys/kernel/hung_task_timeout_secs"

while getopts "p:m:h" o; do
    case "$o" in
        p) POOL_KIB="${OPTARG}" ;;
        m) MODE="${OPTARG}" ;;
        h|*) echo "Usage: $0 [-p <pool KiB>] [-m retry|leak]" 1>&2; exit 1 ;;
    esac
done
case "${MODE}" in
    retry|leak) ;;
    *) echo "unknown mode ${MODE}" 1>&2; exit 1 ;;
esac
case "${POOL_KIB}" in
    ''|*[!0-9]*) echo "bad pool size ${POOL_KIB}" 1>&2; exit 1 ;;
esac
export RESULT_FILE
create_out_dir "${OUTPUT}"
C="unbind-${MODE}"

cma_free() {
    sed -n 's/^CmaFree: *\([0-9]*\) kB$/\1/p' /proc/meminfo
}

check() {
    if [ "$2" -eq 0 ]; then report_pass "${C}-$1"; else report_fail "${C}-$1"; fi
}

fail_rest() {
    for c in "$@"; do
        report_fail "${C}-${c}"
    done
}

# dmesg since this run's marker (a line count misses lines once the ring
# buffer has wrapped)
MARK="tee-protmem-unbind: start $$ ${MODE}"
since() {
    dmesg | sed -n "/${MARK}\$/,\$p"
}

DEV=
for d in "${DRV}"/arm-ffa-*; do
    [ -e "${d}" ] && DEV="${d##*/}" && break
done
if [ ! -w "${P}" ] || [ ! -x ./protmem-cycle ] || [ -z "${DEV}" ]; then
    info_msg "missing ${P}, ./protmem-cycle or a device bound to ${DRV}"
    fail_rest kept returns teardown cma rebind alloc
    exit 0
fi
# a stuck unbind prints its stack
HT0="$(cat "${HT}" 2>/dev/null)"
[ -w "${HT}" ] && echo 10 > "${HT}"
SUPP=
for c in /proc/[0-9]*/comm; do
    [ "$(cat "${c}" 2>/dev/null)" = tee-supplicant ] || continue
    d="${c%/comm}"
    SUPP="$(tr '\0' ' ' < "${d}/cmdline")"
    kill "${d#/proc/}"
done
i=0
while grep -qsx tee-supplicant /proc/[0-9]*/comm && [ "${i}" -lt 10 ]; do
    sleep 1; i=$((i + 1))
done
echo "${MARK}" > /dev/kmsg
F0="$(cma_free)"
echo 1 > "${P}"
[ "${MODE}" = "leak" ] && echo 1000 > "${P}"
./protmem-cycle "${SIZE}"
echo "tee-protmem-unbind: after the forced reclaim" > /dev/kmsg
F1="$(cma_free)"
info_msg "CmaFree before ${F0} kB, after the failed reclaim ${F1} kB"
[ "$((F0 - F1))" -ge "$((POOL_KIB - 4096))" ]
kept=$?
check kept "${kept}"

rm -f /tmp/unbind.rc
# the echo into unbind is the unbind, its status is the result
# shellcheck disable=SC2320
( echo "${DEV}" > "${DRV}/unbind"; echo "$?" > /tmp/unbind.rc ) &
i=0
while [ ! -s /tmp/unbind.rc ] && [ "${i}" -lt 60 ]; do sleep 1; i=$((i + 1)); done
info_msg "unbind of ${DEV}: rc $(cat /tmp/unbind.rc 2>/dev/null || echo none) after ${i} s"
echo 0 > "${P}"
if [ ! -s /tmp/unbind.rc ]; then
    report_fail "${C}-returns"
    fail_rest teardown cma rebind alloc
    since
    report_fail "${C}-no-oops"
    exit 0
fi
[ "$(cat /tmp/unbind.rc)" -eq 0 ] && [ ! -e /dev/tee0 ] && [ ! -e "${DRV}/${DEV}" ]
check returns $?
F2="$(cma_free)"
info_msg "CmaFree after the unbind ${F2} kB"
NEW="$(since)"
if [ "${kept}" -ne 0 ]; then
    report_skip "${C}-teardown"
    report_skip "${C}-cma"
elif [ "${MODE}" = "leak" ]; then
    echo "${NEW}" | grep -q "DIAG: teardown reclaim of [0-9]* bytes at .*: rc -[0-9]" &&
        echo "${NEW}" | grep -q "reclaim retry failed ([^)]*), leaking [0-9]* bytes at"
    check teardown $?
    [ "$((F0 - F2))" -ge "$((POOL_KIB - 4096))" ]
    check cma $?
else
    echo "${NEW}" | grep -q "DIAG: teardown reclaim of [0-9]* bytes at .*: rc 0$" &&
        ! echo "${NEW}" | grep -q "reclaim retry failed"
    check teardown $?
    [ "${F2}" -ge "$((F0 - 4096))" ]
    check cma $?
fi

echo "${DEV}" > "${DRV}/bind"
i=0
while [ ! -e /dev/tee0 ] && [ "${i}" -lt 10 ]; do sleep 1; i=$((i + 1)); done
[ -e /dev/tee0 ]
check rebind $?
# shellcheck disable=SC2086
[ -z "${SUPP}" ] || ${SUPP} > /dev/null 2>&1 &
./protmem-cycle "${SIZE}"
check alloc $?
info_msg "CmaFree at the end $(cma_free) kB"
[ -n "${HT0}" ] && [ -w "${HT}" ] && echo "${HT0}" > "${HT}"
since
if since | grep -E -q "Unable to handle kernel|Internal error:|Call trace:|blocked for more than"; then
    report_fail "${C}-no-oops"
else
    report_pass "${C}-no-oops"
fi
