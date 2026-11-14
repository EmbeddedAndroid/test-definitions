#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# A protected-memory pool whose FFA_MEM_RECLAIM fails must not go back to
# the DMA allocator. Needs a DIAG kernel with the optee parameter
# diag_bad_protmem_reclaim (the next reclaim names a handle nobody owns, so
# it fails and the pool stays lent to OP-TEE) and no other protected buffer
# alive. CmaFree moves by a few MiB on its own, hence the 4096 kB margins.
# Cases:
#   reclaim-baseline       a lend and reclaim give CmaFree back (within 4096 kB)
#   reclaim-fail-forced    the forced reclaim failed (dmesg)
#   reclaim-fail-pages-kept  CmaFree stays at least <pool KiB> - 4096 lower
#   reclaim-fail-warned    the kernel says it leaks the pool
#   reclaim-fail-next-alloc  a protected buffer can still be allocated
#   reclaim-no-oops

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
POOL_KIB="131072"
SIZE="1048576"
P="/sys/module/optee/parameters/diag_bad_protmem_reclaim"

while getopts "p:h" o; do
    case "$o" in
        p) POOL_KIB="${OPTARG}" ;;
        h|*) echo "Usage: $0 [-p <pool KiB>]" 1>&2; exit 1 ;;
    esac
done
export RESULT_FILE
create_out_dir "${OUTPUT}"

cma_free() {
    sed -n 's/^CmaFree: *\([0-9]*\) kB$/\1/p' /proc/meminfo
}

check() {
    if [ "$2" -eq 0 ]; then report_pass "$1"; else report_fail "$1"; fi
}

if [ ! -w "${P}" ] || [ ! -x ./protmem-cycle ]; then
    info_msg "missing ${P} or ./protmem-cycle"
    for c in reclaim-baseline reclaim-fail-forced reclaim-fail-pages-kept \
             reclaim-fail-warned reclaim-fail-next-alloc; do
        report_fail "${c}"
    done
    exit 0
fi
DMESG0="$(dmesg | wc -l)"
F0="$(cma_free)"
./protmem-cycle "${SIZE}"
rc=$?
F1="$(cma_free)"
info_msg "CmaFree before ${F0} kB, after a lend and reclaim ${F1} kB"
[ "${rc}" -eq 0 ] && [ "${F1}" -ge "$((F0 - 4096))" ]
check reclaim-baseline $?

echo 1 > "${P}"
./protmem-cycle "${SIZE}"
# ends a pending pr_cont() line ("mem_reclaim: ..." has no newline)
echo "tee-protmem-reclaim: after the forced reclaim" > /dev/kmsg
F2="$(cma_free)"
info_msg "CmaFree after the failed reclaim ${F2} kB ($((F1 - F2)) kB kept)"
NEW="$(dmesg | tail -n "+$((DMESG0 + 1))")"
echo "${NEW}" | grep -q "DIAG: reclaiming protmem" && echo "${NEW}" | grep -q "mem_reclaim: "
check reclaim-fail-forced $?
[ "$((F1 - F2))" -ge "$((POOL_KIB - 4096))" ]
check reclaim-fail-pages-kept $?
echo "${NEW}" | grep -q "reclaim failed ([^)]*), leaking [0-9]* bytes at"
check reclaim-fail-warned $?

./protmem-cycle "${SIZE}"
check reclaim-fail-next-alloc $?
info_msg "CmaFree at the end $(cma_free) kB"
echo 0 > "${P}"
dmesg | tail -n "+$((DMESG0 + 1))"
if dmesg | tail -n "+$((DMESG0 + 1))" | grep -E -q "Unable to handle kernel|Internal error:|Call trace:"; then
    report_fail reclaim-no-oops
else
    report_pass reclaim-no-oops
fi
