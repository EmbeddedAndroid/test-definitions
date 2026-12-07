#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# CPU topology, after pm-qa cputopology_01 and _02.
#
# Discovery: per present CPU its package, cluster and core ids, sibling
# lists, capacity, maximum frequency and CPU part are printed.
#
# Cases: every online CPU has its topology attributes; each CPU is in its
# own core, cluster and package sibling lists and all CPUs of a list share
# the id; the device tree has one enabled CPU node per present CPU;
# /proc/cpuinfo lists every online CPU; capacities are within 1..1024 with
# the largest at 1024, and where the device tree gives CPUs different
# capacity-dmips-mhz the capacities differ too (a kernel that ignores them
# runs a big.LITTLE system as symmetric).

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

SYS_CPU="${SYS_CPU:-/sys/devices/system/cpu}"
DT="${DT:-/proc/device-tree}"
CPUINFO="${CPUINFO:-/proc/cpuinfo}"

create_out_dir "${OUTPUT}"

# expand "0-3,6" to one CPU per line
expand() {
    echo "$1" | tr ',' '\n' | awk -F- 'NF == 2 { for (i = $1; i <= $2; i++) print i; next } $1 != "" { print }'
}

attr() {
    cat "${SYS_CPU}/cpu$1/topology/$2" 2>/dev/null
}

be32() {
    od -An -tu1 -N4 "$1" 2>/dev/null | awk 'NF == 4 { print $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 }'
}

present="$(expand "$(cat "${SYS_CPU}/present")")"
online="$(expand "$(cat "${SYS_CPU}/online")")"
info_msg "possible $(cat "${SYS_CPU}/possible"), present $(cat "${SYS_CPU}/present"), online $(cat "${SYS_CPU}/online")"
for c in ${present}; do
    info_msg "cpu${c}: package $(attr "${c}" physical_package_id) cluster $(attr "${c}" cluster_id) core $(attr "${c}" core_id), core_cpus $(attr "${c}" core_cpus_list) cluster_cpus $(attr "${c}" cluster_cpus_list) package_cpus $(attr "${c}" package_cpus_list), capacity $(cat "${SYS_CPU}/cpu${c}/cpu_capacity" 2>/dev/null || echo -), max $(cat "${SYS_CPU}/cpu${c}/cpufreq/cpuinfo_max_freq" 2>/dev/null || echo -) kHz"
done
awk -F': *' '/^processor/ { c = $2 } /^CPU part/ { p[$2] = p[$2] " " c } END { for (k in p) print "INFO: CPU part " k ":" p[k] }' "${CPUINFO}"

# attributes (the kernel removes topology/ while a CPU is offline)
bad=""
for c in ${online}; do
    for a in physical_package_id core_id core_cpus_list package_cpus_list; do
        [ -n "$(attr "${c}" "${a}")" ] || bad="${bad} cpu${c}/${a}"
    done
done
if [ -z "${bad}" ]; then
    report_pass "topology-attributes"
else
    info_msg "topology-attributes: missing:${bad}"
    report_fail "topology-attributes"
fi

# sibling lists: self included, members agree on the id
bad=""
for lvl in core:core_id cluster:cluster_id package:physical_package_id; do
    l="${lvl%%:*}_cpus_list"
    id="${lvl##*:}"
    for c in ${online}; do
        m="$(attr "${c}" "${l}")"
        [ -n "${m}" ] || continue
        expand "${m}" | grep -qx "${c}" || bad="${bad} cpu${c}(not in its ${l})"
        for s in $(expand "${m}"); do
            [ "$(attr "${s}" "${id}")" = "$(attr "${c}" "${id}")" ] || bad="${bad} cpu${c}/cpu${s}(${id})"
            [ "$(attr "${s}" "${l}")" = "${m}" ] || bad="${bad} cpu${c}/cpu${s}(${l})"
        done
    done
done
if [ -z "${bad}" ]; then
    report_pass "topology-siblings"
else
    info_msg "topology-siblings:${bad}"
    report_fail "topology-siblings"
fi

# device tree CPU nodes
if [ -d "${DT}/cpus" ]; then
    n=0
    dmips=""
    for d in "${DT}"/cpus/cpu@*; do
        [ -d "${d}" ] || continue
        [ "$(tr -d '\0' 2>/dev/null < "${d}/device_type")" = cpu ] || continue
        st="$(tr -d '\0' 2>/dev/null < "${d}/status")"
        [ -z "${st}" ] || [ "${st}" = okay ] || [ "${st}" = ok ] || continue
        n=$((n + 1))
        v="$(be32 "${d}/capacity-dmips-mhz")"
        [ -n "${v}" ] && dmips="${dmips} ${v}"
    done
    info_msg "device tree: ${n} enabled CPU node(s), capacity-dmips-mhz:${dmips:- none}"
    if [ "${n}" = "$(echo "${present}" | wc -l)" ]; then
        report_pass "topology-dt-cpus"
    else
        info_msg "topology-dt-cpus: ${n} device tree CPU nodes, $(echo "${present}" | wc -l) present CPUs"
        report_fail "topology-dt-cpus"
    fi
else
    dmips=""
    report_skip "topology-dt-cpus"
fi

# /proc/cpuinfo
ci="$(awk -F': *' '/^processor/ { print $2 }' "${CPUINFO}" | sort -n | tr '\n' ' ')"
if [ "${ci}" = "$(echo "${online}" | sort -n | tr '\n' ' ')" ]; then
    report_pass "topology-cpuinfo"
else
    info_msg "topology-cpuinfo: /proc/cpuinfo lists ${ci}, online is $(cat "${SYS_CPU}/online")"
    report_fail "topology-cpuinfo"
fi

# capacity
caps=""
for c in ${present}; do
    v="$(cat "${SYS_CPU}/cpu${c}/cpu_capacity" 2>/dev/null)"
    [ -n "${v}" ] && caps="${caps} ${v}"
done
if [ -z "${caps}" ]; then
    info_msg "topology-capacity: no cpu_capacity"
    report_skip "topology-capacity"
else
    max="$(echo "${caps}" | tr ' ' '\n' | grep . | sort -n | tail -n 1)"
    min="$(echo "${caps}" | tr ' ' '\n' | grep . | sort -n | head -n 1)"
    nd="$(echo "${dmips}" | tr ' ' '\n' | grep . | sort -u | wc -l)"
    nc="$(echo "${caps}" | tr ' ' '\n' | grep . | sort -u | wc -l)"
    info_msg "topology-capacity: ${nc} distinct capacities (${min}..${max}), ${nd} distinct capacity-dmips-mhz"
    if [ "${min}" -lt 1 ] || [ "${max}" != 1024 ]; then
        report_fail "topology-capacity"
    elif [ "${nd}" -gt 1 ] && [ "${nc}" = 1 ]; then
        info_msg "topology-capacity: the device tree gives different capacity-dmips-mhz, every CPU has capacity ${max}"
        report_fail "topology-capacity"
    else
        report_pass "topology-capacity"
    fi
fi
