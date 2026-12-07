#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# cpuidle states of every online CPU, after pm-qa cpuidle_01 to _03.
#
# Discovery: the cpuidle driver and governor, and per CPU its states with
# exit latency and target residency, are read from sysfs and printed next to
# the idle states the device tree describes (arm,idle-state nodes and
# domain-idle-states). When the device tree describes CPU idle states but
# no CPU has a state beyond the first, cpuidle-present fails; without
# either, every case is skipped.
#
# Cases: the states of each CPU are ordered by exit latency and target
# residency; while idle (up to three windows of IDLE_SECONDS, each printed
# with its busiest interrupts) every enabled state beyond the first is
# entered in every cluster that has it (one case per state name;
# the CPUs that never entered it are listed: the boot CPU takes most
# interrupts); with every state but the first disabled through sysfs, no
# CPU enters a disabled one; after KILLER_SECONDS of short sleeps on every
# CPU at once (pm-qa's cpuidle killer) and after taking each hotpluggable
# CPU offline and back online, every cluster enters its deepest enabled
# state again. The first state (WFI) is not judged: an idle CPU may always
# pick a deeper one. SKIP_STATES exempts a state name from the entry cases,
# with the reason ("<name>=<reason>;...").
#
# NEGATIVE=true disables every state but the first before the idle window,
# as on a platform where deep idle never happens: the entry cases must fail.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

IDLE_SECONDS=10
KILLER_SECONDS=20
SKIP_STATES=""
NEGATIVE="false"

usage() {
    echo "Usage: $0 [-i <idle seconds>] [-k <killer seconds>] [-x <name=reason;...>] [-n <true|false>]" 1>&2
    exit 1
}

while getopts "i:k:x:n:h" o; do
    case "$o" in
        i) IDLE_SECONDS="${OPTARG}" ;;
        k) KILLER_SECONDS="${OPTARG}" ;;
        x) SKIP_STATES="${OPTARG}" ;;
        n) NEGATIVE="${OPTARG}" ;;
        h|*) usage ;;
    esac
done

SYS_CPU="${SYS_CPU:-/sys/devices/system/cpu}"
DT="${DT:-/proc/device-tree}"
W="${OUTPUT}/work"

create_out_dir "${OUTPUT}"
mkdir -p "${W}"

slug() {
    echo "$1" | tr 'A-Z' 'a-z' | sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-//' -e 's/-$//'
}

skip_reason() {
    echo "${SKIP_STATES}" | tr ';' '\n' | sed -n "s|^ *$1 *= *||p" | head -n 1
}

online_cpus() {
    local d
    for d in "${SYS_CPU}"/cpu[0-9]*; do
        [ -f "${d}/online" ] && [ "$(cat "${d}/online")" != 1 ] && continue
        echo "${d##*cpu}"
    done
}

# Device tree idle states: arm,idle-state nodes and domain idle states.
dt_states() {
    find "${DT}/cpus" "${DT}/psci" "${DT}/firmware/psci" -name compatible 2>/dev/null | while read -r f; do
        tr '\0' '\n' < "${f}" | grep -qx 'arm,idle-state\|domain-idle-state' && basename "$(dirname "${f}")"
    done | sort -u
}

states_of() {
    local s
    for s in "${SYS_CPU}/cpu$1"/cpuidle/state[0-9]*; do
        [ -d "${s}" ] && echo "${s##*state}"
    done | sort -n
}

# snap <file>: "<cpu> <state> <usage>" for every online CPU and state.
snap() {
    local c
    local s
    for c in $(online_cpus); do
        for s in $(states_of "${c}"); do
            echo "${c} ${s} $(cat "${SYS_CPU}/cpu${c}/cpuidle/state${s}/usage")"
        done
    done > "$1"
}

# delta <before> <after>: "<cpu> <state> <entries>"
delta() {
    awk 'NR == FNR { u[$1 " " $2] = $3; next } ($1 " " $2) in u { print $1, $2, $3 - u[$1 " " $2] }' "$1" "$2"
}

disabled() {
    cat "${SYS_CPU}/cpu$1/cpuidle/state$2/disable" 2>/dev/null || echo 0
}

set_deep() {
    local c
    local s
    for c in $(online_cpus); do
        for s in $(states_of "${c}"); do
            [ "${s}" = 0 ] && continue
            echo "$1" > "${SYS_CPU}/cpu${c}/cpuidle/state${s}/disable" 2>/dev/null
        done
    done
}

# The deepest state of each online CPU that is enabled now: "<cpu> <state>".
deepest() {
    local c
    local s
    local d
    for c in $(online_cpus); do
        d=""
        for s in $(states_of "${c}"); do
            [ "$(disabled "${c}" "${s}")" = 0 ] && d="${s}"
        done
        [ -n "${d}" ] && echo "${c} ${d}"
    done
}

# set_online <cpu> <0|1>: fail when the write has not returned in 20 s or
# did not take effect.
set_online() {
    local w
    local t=0
    (echo "$2" > "${SYS_CPU}/cpu$1/online") 2>/dev/null &
    w=$!
    while kill -0 "${w}" 2>/dev/null; do
        sleep 1
        t=$((t + 1))
        [ "${t}" -lt 20 ] && continue
        kill -9 "${w}" 2>/dev/null
        return 1
    done
    wait "${w}" && [ "$(cat "${SYS_CPU}/cpu$1/online")" = "$2" ]
}

# The CPUs sharing a cluster with <cpu>, the unit the entry cases judge.
group() {
    cat "${SYS_CPU}/cpu$1/topology/cluster_cpus_list" 2>/dev/null \
        || cat "${SYS_CPU}/cpu$1/topology/package_cpus_list" 2>/dev/null || echo all
}

# judge <case> <file of "<group> <cpu> <entries>">: pass when every group has
# a CPU that entered; the CPUs that did not are listed either way.
judge() {
    local miss
    local empty
    miss="$(awk '$3 == 0 { printf " cpu%s", $2 }' "$2")"
    empty="$(awk '{ n[$1] += ($3 > 0) } END { for (g in n) if (!n[g]) printf " %s", g }' "$2")"
    [ -z "${miss}" ] || info_msg "$1: not entered on${miss}"
    if [ -n "${empty}" ]; then
        info_msg "$1: no CPU of cluster(s)${empty} entered"
        report_fail "$1"
    else
        report_pass "$1"
    fi
}

# reenter <case>: in every cluster a CPU enters its deepest enabled state
# within 5 s of idle.
reenter() {
    snap "${W}/r0"
    sleep 5
    snap "${W}/r1"
    delta "${W}/r0" "${W}/r1" > "${W}/rd"
    deepest > "${W}/deep"
    while read -r c s; do
        [ "${s}" = 0 ] && continue
        n="$(awk -v c="${c}" -v s="${s}" '$1 == c && $2 == s { print $3 }' "${W}/rd")"
        echo "$(group "${c}") ${c} ${n:-0}"
    done < "${W}/deep" > "${W}/rj"
    if [ -s "${W}/rj" ]; then
        judge "$1" "${W}/rj"
    else
        info_msg "$1: no state beyond the first enabled"
        report_pass "$1"
    fi
}

drv="$(cat "${SYS_CPU}/cpuidle/current_driver" 2>/dev/null || echo none)"
gov="$(cat "${SYS_CPU}/cpuidle/current_governor" 2>/dev/null || cat "${SYS_CPU}/cpuidle/current_governor_ro" 2>/dev/null || echo none)"
dts="$(dt_states | tr '\n' ' ')"
info_msg "cpuidle driver ${drv}, governor ${gov} of [$(cat "${SYS_CPU}/cpuidle/available_governors" 2>/dev/null)]"
info_msg "device tree idle states: ${dts:-none}"
deep_cpus=0
for c in $(online_cpus); do
    line=""
    for s in $(states_of "${c}"); do
        d="${SYS_CPU}/cpu${c}/cpuidle/state${s}"
        line="${line} ${s}:$(cat "${d}/name")(latency $(cat "${d}/latency") us, residency $(cat "${d}/residency") us$([ "$(disabled "${c}" "${s}")" = 0 ] || echo ", disabled"))"
    done
    [ "$(states_of "${c}" | wc -l)" -gt 1 ] && deep_cpus=$((deep_cpus + 1))
    info_msg "cpu${c}:${line:- no states}"
done

if [ "${deep_cpus}" = 0 ]; then
    if [ -n "${dts}" ]; then
        info_msg "the device tree describes idle states but no CPU has a state beyond the first"
        report_fail "cpuidle-present"
    else
        report_skip "cpuidle-present"
    fi
    exit 0
fi
report_pass "cpuidle-present"

# Save the disable controls; restore them on exit.
for c in $(online_cpus); do
    for s in $(states_of "${c}"); do
        echo "${c} ${s} $(disabled "${c}" "${s}")"
    done
done > "${W}/disable.orig"
restore() {
    while read -r c s v; do
        echo "${v}" > "${SYS_CPU}/cpu${c}/cpuidle/state${s}/disable" 2>/dev/null
    done < "${W}/disable.orig"
}
killer_pids=""
trap 'for p in ${killer_pids}; do kill "${p}" 2>/dev/null; done; restore' EXIT

# ordering
bad=""
for c in $(online_cpus); do
    pl=-1
    pr=-1
    for s in $(states_of "${c}"); do
        l="$(cat "${SYS_CPU}/cpu${c}/cpuidle/state${s}/latency")"
        r="$(cat "${SYS_CPU}/cpu${c}/cpuidle/state${s}/residency")"
        if [ "${l}" -lt "${pl}" ] || [ "${r}" -lt "${pr}" ]; then
            bad="${bad} cpu${c}/state${s}"
        fi
        pl="${l}"
        pr="${r}"
    done
done
if [ -z "${bad}" ]; then
    report_pass "states-ordered"
else
    info_msg "states-ordered: shallower than the previous state:${bad}"
    report_fail "states-ordered"
fi

if [ "${NEGATIVE}" = "true" ] || [ "${NEGATIVE}" = "True" ]; then
    info_msg "negative control: every state but the first disabled"
    set_deep 1
fi

# entry: one case per state name; up to three windows, summed, so that a
# burst of wakeups in one window does not fail a state the CPUs do reach
irq_snap() {
    awk 'NR > 1 { n = 0; for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) n += $i; print $1, n }' /proc/interrupts
}
while read -r c s v; do
    echo "$(slug "$(cat "${SYS_CPU}/cpu${c}/cpuidle/state${s}/name")") ${c} ${s} ${v} $(group "${c}")"
done < "${W}/disable.orig" > "${W}/names"
snap "${W}/a0"
: > "${W}/ad"
for try in 1 2 3; do
    snap "${W}/w0"
    irq_snap > "${W}/i0"
    sleep "${IDLE_SECONDS}"
    snap "${W}/w1"
    irq_snap > "${W}/i1"
    delta "${W}/w0" "${W}/w1" > "${W}/wd"
    snap "${W}/a1"
    delta "${W}/a0" "${W}/a1" > "${W}/ad"
    # state name and cluster pairs nothing has entered yet
    miss="$(awk 'NR == FNR { e[$1 " " $2] = $3; next }
        $3 != 0 && $4 == 0 { k = $1 " " $5; n[k] += e[$2 " " $3] }
        END { for (k in n) if (!n[k]) m++; print m + 0 }' "${W}/ad" "${W}/names")"
    info_msg "idle window ${try}: $(awk '$2 != 0 { t += $3 } END { print t + 0 }' "${W}/wd") deep entries, $(awk '$2 == 0 { t += $3 } END { print t + 0 }' "${W}/wd") in the first state; cpu_dma_latency $(od -An -td4 -N4 /dev/cpu_dma_latency 2>/dev/null | tr -d ' ') us; busiest interrupts:$(awk 'NR == FNR { b[$1] = $2; next } { print $2 - b[$1], $1 }' "${W}/i0" "${W}/i1" | sort -rn | head -n 4 | awk '{ printf " %s %s", $2, $1 }')"
    [ "${miss}" = 0 ] && break
    [ "${NEGATIVE}" = "true" ] || [ "${NEGATIVE}" = "True" ] && break
done
windows="${try}"
for name in $(awk '$3 != 0 { print $1 }' "${W}/names" | sort -u); do
    case="${name}-entered"
    why="$(skip_reason "${name}")"
    while read -r n c s v g; do
        [ "${n}" = "${name}" ] && [ "${v}" = 0 ] || continue
        e="$(awk -v c="${c}" -v s="${s}" '$1 == c && $2 == s { print $3 }' "${W}/ad")"
        echo "${g} ${c} ${e:-0}"
    done < "${W}/names" > "${W}/j"
    info_msg "${case}: $(awk '{ t += $3 } END { print t + 0 }' "${W}/j") entries on $(grep -c . "${W}/j") CPU(s) in ${windows} window(s) of ${IDLE_SECONDS} s"
    if [ -n "${why}" ]; then
        info_msg "${case}: skipped: ${why}"
        report_skip "${case}"
    elif [ ! -s "${W}/j" ]; then
        report_skip "${case}"
    else
        judge "${case}" "${W}/j"
    fi
done
info_msg "first state: $(awk '$2 == 0 { t += $3 } END { print t + 0 }' "${W}/ad") entries (not judged: an idle CPU may always pick a deeper state)"
restore

# disable: no entries into a disabled state. usage counts on exit, and a
# CPU already in a state stays there after the write, so wake each one.
set_deep 1
for c in $(online_cpus); do
    command -v taskset > /dev/null 2>&1 && taskset -c "${c}" true
done
sleep 1
snap "${W}/b0"
sleep "${IDLE_SECONDS}"
snap "${W}/b1"
leak="$(delta "${W}/b0" "${W}/b1" | awk '$2 != 0 && $3 != 0 { printf " cpu%s/state%s:%s", $1, $2, $3 }')"
restore
if [ -z "${leak}" ]; then
    report_pass "disable-honoured"
else
    info_msg "disable-honoured: entries into disabled states:${leak}"
    report_fail "disable-honoured"
fi
[ "${NEGATIVE}" = "true" ] || [ "${NEGATIVE}" = "True" ] && set_deep 1

# killer: short sleeps on every CPU at once
for c in $(online_cpus); do
    if command -v taskset > /dev/null 2>&1; then
        taskset -c "${c}" sh -c 'n=0; while :; do sleep 0.01; n=$((n + 1)); echo "${n}" > "$1"; done' k "${W}/k${c}" &
    else
        sh -c 'n=0; while :; do sleep 0.01; n=$((n + 1)); echo "${n}" > "$1"; done' k "${W}/k${c}" &
    fi
    killer_pids="${killer_pids} $!"
done
before="$(cat "${SYS_CPU}/online")"
sleep "${KILLER_SECONDS}"
for p in ${killer_pids}; do
    kill "${p}" 2>/dev/null
    wait "${p}" 2>/dev/null
done
killer_pids=""
loops=0
for c in $(online_cpus); do
    # a loop killed while rewriting its count leaves the file empty
    n="$(cat "${W}/k${c}" 2>/dev/null)"
    case "${n}" in
        ''|*[!0-9]*) n=0 ;;
    esac
    loops=$((loops + n))
done
info_msg "wakeup-storm: ${loops} sleeps of 10 ms in ${KILLER_SECONDS} s on CPUs ${before}, online after: $(cat "${SYS_CPU}/online")"
if [ "${loops}" -gt 0 ] && [ "$(cat "${SYS_CPU}/online")" = "${before}" ]; then
    reenter "wakeup-storm"
else
    report_fail "wakeup-storm"
fi

# hotplug: offline and online each hotpluggable CPU but the first online one
first="$(online_cpus | head -n 1)"
hp=""
for c in $(online_cpus); do
    [ "${c}" = "${first}" ] && continue
    [ -w "${SYS_CPU}/cpu${c}/online" ] && hp="${hp} ${c}"
done
if [ -z "${hp}" ]; then
    info_msg "hotplug-reenter: no hotpluggable CPU"
    report_skip "hotplug-reenter"
else
    bad=""
    for c in ${hp}; do
        n0="$(states_of "${c}" | wc -l)"
        if ! set_online "${c}" 0; then
            bad="${bad} cpu${c}(offline)"
            set_online "${c}" 1 || break
        elif ! set_online "${c}" 1; then
            bad="${bad} cpu${c}(online)"
            break
        fi
        [ "$(states_of "${c}" | wc -l)" = "${n0}" ] || bad="${bad} cpu${c}(states ${n0} -> $(states_of "${c}" | wc -l))"
    done
    if [ -n "${bad}" ]; then
        info_msg "hotplug-reenter:${bad}"
        report_fail "hotplug-reenter"
    else
        info_msg "hotplug-reenter: CPUs${hp} offline and online"
        reenter "hotplug-reenter"
    fi
fi
