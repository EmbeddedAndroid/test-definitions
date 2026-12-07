#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# cpufreq governors on every policy, after pm-qa cpufreq_01 to _09.
#
# Discovery: the policies, their CPUs, driver, governors and available
# frequencies are read from sysfs and printed. When the device tree gives
# the CPUs a frequency control (operating-points-v2, qcom,freq-domain,
# performance-domains, clocks or a "perf" power domain) but no policy exists,
# cpufreq-present fails; without either, every case is skipped.
#
# Per policy with an online CPU: the sysfs attributes are present and
# consistent; every available governor can be selected and reads back, and
# ondemand and conservative create their tunables; userspace holds a
# requested frequency while the policy's CPUs are loaded; powersave holds
# the lowest frequency under load; performance holds the highest one while
# idle, and that limit is the policy's highest available frequency unless a
# cooling device bound to it is throttling. The original governor and limits
# are restored.
#
# NEGATIVE=true caps every policy at its lowest frequency first (a pinned
# policy): the userspace and performance cases must then fail.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

LOAD_SECONDS=10
NEGATIVE="false"

usage() {
    echo "Usage: $0 [-l <load seconds>] [-n <true|false>]" 1>&2
    exit 1
}

while getopts "l:n:h" o; do
    case "$o" in
        l) LOAD_SECONDS="${OPTARG}" ;;
        n) NEGATIVE="${OPTARG}" ;;
        h|*) usage ;;
    esac
done

SYS_CPU="${SYS_CPU:-/sys/devices/system/cpu}"
DT="${DT:-/proc/device-tree}"
THERMAL="${THERMAL:-/sys/class/thermal}"

create_out_dir "${OUTPUT}"

# CPU nodes of the device tree that describe a frequency control.
dt_freq_cpus() {
    local n
    for n in "${DT}"/cpus/cpu@*; do
        [ -d "${n}" ] || continue
        if [ -e "${n}/operating-points-v2" ] || [ -e "${n}/qcom,freq-domain" ] \
            || [ -e "${n}/performance-domains" ] || [ -e "${n}/clocks" ] \
            || tr '\0' '\n' 2>/dev/null < "${n}/power-domain-names" | grep -qx perf; then
            echo "${n##*/}"
        fi
    done
}

freqs() {
    tr ' ' '\n' 2>/dev/null < "$1/scaling_available_frequencies" | grep -E '^[0-9]+$' | sort -n
}

# The highest frequency the policy may run without boost.
top_freq() {
    local f
    f="$(freqs "$1" | tail -n 1)"
    [ -n "${f}" ] || f="$(cat "$1/cpuinfo_max_freq")"
    echo "${f}"
}

online_cpu_of() {
    local c
    for c in $(cat "$1/affected_cpus"); do
        if [ ! -f "${SYS_CPU}/cpu${c}/online" ] || [ "$(cat "${SYS_CPU}/cpu${c}/online")" = 1 ]; then
            echo "${c}"
            return
        fi
    done
}

load_pids=""
load_start() {
    local c
    load_pids=""
    for c in $(cat "$1/affected_cpus"); do
        if command -v taskset > /dev/null 2>&1; then
            taskset -c "${c}" sh -c 'while :; do :; done' &
        else
            sh -c 'while :; do :; done' &
        fi
        load_pids="${load_pids} $!"
    done
}

load_stop() {
    local p
    for p in ${load_pids}; do
        kill "${p}" 2>/dev/null
        wait "${p}" 2>/dev/null
    done
    load_pids=""
}

# hold <policy dir> <case> <expected kHz> <seconds>: scaling_cur_freq must read
# <expected> at every sample, twice a second.
hold() {
    local p="$1"
    local name="$2"
    local want="$3"
    local n=$(($4 * 2))
    local bad=0
    local seen=""
    local f
    while [ "${n}" -gt 0 ]; do
        f="$(cat "${p}/scaling_cur_freq")"
        if [ "${f}" != "${want}" ]; then
            bad=$((bad + 1))
            echo " ${seen} " | grep -q " ${f} " || seen="${seen} ${f}"
        fi
        sleep 0.5
        n=$((n - 1))
    done
    if [ "${bad}" = 0 ]; then
        info_msg "${name}: scaling_cur_freq ${want} kHz at every sample"
        report_pass "${name}"
    else
        info_msg "${name}: expected ${want} kHz, ${bad} of $(($4 * 2)) samples differ:${seen}"
        report_fail "${name}"
    fi
}

# Cooling devices bound to the policy that are throttling it now.
throttling() {
    local d
    for d in "${THERMAL}"/cooling_device*; do
        [ -d "${d}" ] || continue
        case "$(cat "${d}/type")" in
            cpufreq-cpu"$2"|cpufreq-"$(basename "$1")") ;;
            *) continue ;;
        esac
        [ "$(cat "${d}/cur_state" 2>/dev/null)" -gt 0 ] 2>/dev/null && echo "${d##*/}"
    done
}

dt_cpus="$(dt_freq_cpus | wc -l)"
policies=""
for p in "${SYS_CPU}"/cpufreq/policy*; do
    [ -d "${p}" ] && policies="${policies} ${p}"
done
info_msg "device tree: ${dt_cpus} CPU node(s) with a frequency control; sysfs:$(echo "${policies}" | wc -w) polic(ies)"
if [ -z "${policies}" ]; then
    if [ "${dt_cpus}" -gt 0 ]; then
        info_msg "the device tree describes CPU frequency control but no cpufreq policy exists"
        report_fail "cpufreq-present"
    else
        report_skip "cpufreq-present"
    fi
    exit 0
fi
report_pass "cpufreq-present"

for p in ${policies}; do
    info_msg "$(basename "${p}"): cpus $(cat "${p}/related_cpus") online $(cat "${p}/affected_cpus"), driver $(cat "${p}/scaling_driver" 2>/dev/null), governor $(cat "${p}/scaling_governor") of [$(cat "${p}/scaling_available_governors" 2>/dev/null)]"
    info_msg "$(basename "${p}"): $(freqs "${p}" | wc -l) frequencies: $(freqs "${p}" | tr '\n' ' ')(cpuinfo $(cat "${p}/cpuinfo_min_freq")..$(cat "${p}/cpuinfo_max_freq"), scaling $(cat "${p}/scaling_min_freq")..$(cat "${p}/scaling_max_freq"), boost: $(cat "${SYS_CPU}/cpufreq/boost" 2>/dev/null || echo none))"
done

restore() {
    local p
    local n
    for p in ${policies}; do
        n="${OUTPUT}/$(basename "${p}")"
        [ -f "${n}.gov" ] || continue
        cat "${n}.gov" > "${p}/scaling_governor"
        # max before min, then max again: either order can be refused
        cat "${n}.max" > "${p}/scaling_max_freq"
        cat "${n}.min" > "${p}/scaling_min_freq"
        cat "${n}.max" > "${p}/scaling_max_freq"
    done
}
trap 'load_stop; restore' EXIT

for p in ${policies}; do
    n="${OUTPUT}/$(basename "${p}")"
    cat "${p}/scaling_governor" > "${n}.gov"
    cat "${p}/scaling_min_freq" > "${n}.min"
    cat "${p}/scaling_max_freq" > "${n}.max"
done

if [ "${NEGATIVE}" = "true" ] || [ "${NEGATIVE}" = "True" ]; then
    for p in ${policies}; do
        lo="$(freqs "${p}" | head -n 1)"
        [ -n "${lo}" ] || lo="$(cat "${p}/cpuinfo_min_freq")"
        echo "${lo}" > "${p}/scaling_max_freq"
        info_msg "negative control: $(basename "${p}") capped at ${lo} kHz"
    done
fi

for p in ${policies}; do
    pol="$(basename "${p}")"
    cpu="$(online_cpu_of "${p}")"
    if [ -z "${cpu}" ]; then
        info_msg "${pol}: no online CPU"
        for c in sysfs governors userspace-hold powersave-hold performance-hold performance-top; do
            report_skip "${pol}-${c}"
        done
        continue
    fi

    # sysfs
    missing=""
    for a in cpuinfo_min_freq cpuinfo_max_freq scaling_min_freq scaling_max_freq \
        scaling_cur_freq scaling_governor scaling_available_governors scaling_driver \
        related_cpus affected_cpus; do
        [ -r "${p}/${a}" ] || missing="${missing} ${a}"
    done
    cmin="$(cat "${p}/cpuinfo_min_freq" 2>/dev/null)"
    cmax="$(cat "${p}/cpuinfo_max_freq" 2>/dev/null)"
    smin="$(cat "${p}/scaling_min_freq" 2>/dev/null)"
    smax="$(cat "${p}/scaling_max_freq" 2>/dev/null)"
    if [ -n "${missing}" ]; then
        info_msg "${pol}-sysfs: missing${missing}"
        report_fail "${pol}-sysfs"
    elif [ "${cmin}" -le "${smin}" ] && [ "${smin}" -le "${smax}" ] && [ "${smax}" -le "${cmax}" ]; then
        report_pass "${pol}-sysfs"
    else
        info_msg "${pol}-sysfs: limits out of order: cpuinfo ${cmin}..${cmax}, scaling ${smin}..${smax}"
        report_fail "${pol}-sysfs"
    fi

    # governors
    govs="$(cat "${p}/scaling_available_governors" 2>/dev/null)"
    bad=""
    for g in ${govs}; do
        if ! echo "${g}" > "${p}/scaling_governor" 2>/dev/null \
            || [ "$(cat "${p}/scaling_governor")" != "${g}" ]; then
            bad="${bad} ${g}"
            continue
        fi
        case "${g}" in
            ondemand|conservative)
                [ -d "${p}/${g}" ] || [ -d "${SYS_CPU}/cpufreq/${g}" ] || bad="${bad} ${g}(no tunables)"
                ;;
        esac
    done
    cat "${OUTPUT}/${pol}.gov" > "${p}/scaling_governor"
    if [ -z "${govs}" ]; then
        report_skip "${pol}-governors"
    elif [ -z "${bad}" ]; then
        info_msg "${pol}-governors: selected and read back: ${govs}"
        report_pass "${pol}-governors"
    else
        info_msg "${pol}-governors: failed:${bad}"
        report_fail "${pol}-governors"
    fi

    # userspace: the second lowest frequency (or the lowest), under load
    if echo " ${govs} " | grep -q " userspace " && [ -n "$(freqs "${p}")" ]; then
        want="$(freqs "${p}" | sed -n 2p)"
        [ -n "${want}" ] || want="$(freqs "${p}" | head -n 1)"
        echo userspace > "${p}/scaling_governor"
        echo "${want}" > "${p}/scaling_setspeed" 2>/dev/null
        load_start "${p}"
        sleep 1
        hold "${p}" "${pol}-userspace-hold" "${want}" "${LOAD_SECONDS}"
        load_stop
    else
        report_skip "${pol}-userspace-hold"
    fi

    # powersave: the lowest limit, under load
    if echo " ${govs} " | grep -q " powersave "; then
        echo powersave > "${p}/scaling_governor"
        load_start "${p}"
        sleep 1
        hold "${p}" "${pol}-powersave-hold" "$(cat "${p}/scaling_min_freq")" "${LOAD_SECONDS}"
        load_stop
    else
        report_skip "${pol}-powersave-hold"
    fi

    # performance: the highest limit, idle, and that limit is the top
    if echo " ${govs} " | grep -q " performance "; then
        echo performance > "${p}/scaling_governor"
        sleep 1
        hold "${p}" "${pol}-performance-hold" "$(cat "${p}/scaling_max_freq")" "${LOAD_SECONDS}"
        top="$(top_freq "${p}")"
        lim="$(cat "${p}/scaling_max_freq")"
        thr="$(throttling "${p}" "${cpu}")"
        if [ "${lim}" -ge "${top}" ]; then
            info_msg "${pol}-performance-top: limit ${lim} kHz, highest available ${top} kHz"
            report_pass "${pol}-performance-top"
        elif [ -n "${thr}" ]; then
            info_msg "${pol}-performance-top: limit ${lim} kHz below ${top} kHz, throttled by$(echo "${thr}" | tr '\n' ' ')"
            report_skip "${pol}-performance-top"
        else
            info_msg "${pol}-performance-top: limit ${lim} kHz below the highest available ${top} kHz with no cooling device throttling"
            report_fail "${pol}-performance-top"
        fi
    else
        report_skip "${pol}-performance-hold"
        report_skip "${pol}-performance-top"
    fi
    cat "${OUTPUT}/${pol}.gov" > "${p}/scaling_governor"
done
