#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# What the rest of the system sees when a CPU goes offline and comes back,
# after pm-qa cpuhotplug_02 to _07.
#
# Discovery: possible, present and online CPUs and the ones with an online
# control are printed. Every online CPU with an online control but the first
# online one is taken offline and back online once (the cpu-hotplug test
# covers repetition and races), and each step is checked: the online
# control and the online/offline masks follow; /proc/cpuinfo drops the CPU
# and lists it again; a task pinned to the CPU keeps running elsewhere
# while it is offline and the CPU refuses new affinity (needs taskset); no
# interrupt keeps the offline CPU in its effective affinity (one is moved to
# the CPU first where possible; managed interrupts, which userspace cannot
# move and the kernel shuts down with their CPUs, and ones not in use (no
# handler or never fired), which the kernel does not move, are not judged);
# and a "cpu" uevent reports the change (needs udevadm). Without a
# hotpluggable CPU every case is skipped.
#
# NEGATIVE=true first admits SCHED_DEADLINE tasks (chrt -d) until the
# scheduler's admission control refuses one, so that it refuses to take any
# CPU offline: the offline cases must fail.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

TIMEOUT=20
NEGATIVE="false"

usage() {
    echo "Usage: $0 [-t <timeout>] [-n <true|false>]" 1>&2
    exit 1
}

while getopts "t:n:h" o; do
    case "$o" in
        t) TIMEOUT="${OPTARG}" ;;
        n) NEGATIVE="${OPTARG}" ;;
        h|*) usage ;;
    esac
done

SYS_CPU="${SYS_CPU:-/sys/devices/system/cpu}"
W="${OUTPUT}/work"

create_out_dir "${OUTPUT}"
mkdir -p "${W}"

# in_mask <cpu> <mask>: whether a cpulist ("0-3,6") contains <cpu>
in_mask() {
    echo "$2" | tr ',' '\n' | awk -F- -v c="$1" '
        NF == 2 && c >= $1 && c <= $2 { f = 1 }
        NF == 1 && $1 != "" && c == $1 { f = 1 }
        END { exit !f }'
}

# set_online <cpu> <0|1>: write the online control, fail if it has not
# returned within TIMEOUT seconds or did not take effect.
set_online() {
    (echo "$2" > "${SYS_CPU}/cpu$1/online") 2> "${W}/err" &
    w=$!
    t=0
    while kill -0 "${w}" 2>/dev/null; do
        sleep 1
        t=$((t + 1))
        if [ "${t}" -ge "${TIMEOUT}" ]; then
            kill -9 "${w}" 2>/dev/null
            echo "did not return in ${TIMEOUT} s" > "${W}/err"
            return 1
        fi
    done
    wait "${w}" && [ "$(cat "${SYS_CPU}/cpu$1/online")" = "$2" ]
}

cpuinfo_has() {
    grep -E "^processor[[:space:]]*:" /proc/cpuinfo | awk '{ print $NF }' | grep -qx "$1"
}

# Whether userspace may move an interrupt: managed interrupts (per-queue
# ones of NVMe or UFS) refuse, and are shut down with their CPUs instead.
movable() {
    cat "/proc/irq/$1/smp_affinity_list" > "/proc/irq/$1/smp_affinity_list" 2>/dev/null
}

# Whether <irq> has a handler and has fired. The kernel does not migrate
# an interrupt that is shut down, and its effective affinity keeps naming
# the offline CPU; counts outlive free_irq, the handler directory does not.
in_use() {
    ls -d "/proc/irq/$1"/*/ > /dev/null 2>&1 || return 1
    [ "$(awk -v i="$1:" '$1 == i { s = 0; for (k = 2; k <= NF && $k ~ /^[0-9]+$/; k++) s += $k; print s; exit }' /proc/interrupts)" -gt 0 ] 2>/dev/null
}

# Movable interrupts in use whose effective affinity includes <cpu>, other
# than per-CPU ones (those whose effective affinity covers every online CPU).
irqs_on() {
    local f
    local m
    local i
    local all
    all="$(cat "${SYS_CPU}/online")"
    for f in /proc/irq/[0-9]*/effective_affinity_list; do
        m="$(cat "${f}" 2>/dev/null)"
        [ -n "${m}" ] && [ "${m}" != "${all}" ] || continue
        i="$(basename "$(dirname "${f}")")"
        in_mask "$1" "${m}" && in_use "${i}" && movable "${i}" && echo "${i}"
    done
}

# steer <cpu>: move one movable interrupt that targets a single other CPU to
# <cpu>, so that every CPU has one to migrate; prints "<irq> <old affinity>".
steer() {
    local f
    local i
    local m
    local o
    for f in /proc/irq/[0-9]*/effective_affinity_list; do
        m="$(cat "${f}" 2>/dev/null)"
        echo "${m}" | grep -qE '^[0-9]+$' && [ "${m}" != "$1" ] || continue
        i="$(basename "$(dirname "${f}")")"
        in_use "${i}" || continue
        o="$(cat "/proc/irq/${i}/smp_affinity_list")"
        echo "$1" > "/proc/irq/${i}/smp_affinity_list" 2>/dev/null || continue
        if [ "$(cat "${f}")" = "$1" ]; then
            echo "${i} ${o}"
            return
        fi
        echo "${o}" > "/proc/irq/${i}/smp_affinity_list" 2>/dev/null
    done
}

info_msg "possible $(cat "${SYS_CPU}/possible"), present $(cat "${SYS_CPU}/present"), online $(cat "${SYS_CPU}/online"), offline $(cat "${SYS_CPU}/offline" 2>/dev/null)"
first=""
cpus=""
for d in "${SYS_CPU}"/cpu[0-9]*; do
    c="${d##*cpu}"
    [ -f "${d}/online" ] && [ "$(cat "${d}/online")" != 1 ] && continue
    if [ -z "${first}" ]; then
        first="${c}"
        continue
    fi
    [ -w "${d}/online" ] && cpus="${cpus} ${c}"
done
info_msg "kept online: cpu${first}; hotpluggable:${cpus:- none}"
CASES="offline online cpuinfo task-migrated affinity-refused irqs-migrated uevent"
if [ -z "${cpus}" ]; then
    for k in ${CASES}; do
        report_skip "hotplug-${k}"
    done
    exit 0
fi

dl_pids=""
stuck=""
cleanup() {
    for p in ${dl_pids} ${mon_pid} ${task_pid}; do
        kill "${p}" 2>/dev/null
    done
    # a write that never returned holds the hotplug lock: do not queue more
    [ -n "${stuck}" ] && return
    for c in ${cpus}; do
        [ "$(cat "${SYS_CPU}/cpu${c}/online")" = 1 ] || echo 1 > "${SYS_CPU}/cpu${c}/online" 2>/dev/null
    done
}
trap cleanup EXIT

if [ "${NEGATIVE}" = "true" ] || [ "${NEGATIVE}" = "True" ]; then
    # 1 ms every 10 ms each, until admission control refuses one: what is
    # left is less than any CPU's share, so no CPU may go offline.
    n=0
    while [ "${n}" -lt 1000 ]; do
        chrt -d -T 1000000 -P 10000000 -D 10000000 0 sleep 3600 2> "${W}/dl" &
        p=$!
        sleep 0.1
        kill -0 "${p}" 2>/dev/null || break
        dl_pids="${dl_pids} ${p}"
        n=$((n + 1))
    done
    info_msg "negative control: ${n} SCHED_DEADLINE tasks of 1 ms every 10 ms admitted, then: $(head -n 1 "${W}/dl")"
    if [ "${n}" = 0 ]; then
        info_msg "negative control: no SCHED_DEADLINE task admitted (chrt without -d?), nothing is broken"
        report_fail "hotplug-negative-control"
        exit 0
    fi
fi

mon_pid=""
if command -v udevadm > /dev/null 2>&1; then
    udevadm monitor --kernel --subsystem-match=cpu > "${W}/uevents" 2>&1 &
    mon_pid=$!
    sleep 1
fi

for k in ${CASES}; do
    : > "${W}/${k}.bad"
done
for c in ${cpus}; do
    task_pid=""
    if command -v taskset > /dev/null 2>&1; then
        taskset -c "${c}" sh -c 'while :; do sleep 0.1; done' &
        task_pid=$!
        sleep 0.5
    fi
    steered="$(steer "${c}")"
    irqs="$(irqs_on "${c}" | tr '\n' ' ')"

    if ! set_online "${c}" 0; then
        echo "cpu${c}: offline: $(cat "${W}/err")" >> "${W}/offline.bad"
        if grep -q "did not return" "${W}/err"; then
            stuck="${c}"
            break
        fi
        set_online "${c}" 1
        [ -z "${steered}" ] || echo "${steered#* }" > "/proc/irq/${steered%% *}/smp_affinity_list" 2>/dev/null
        [ -z "${task_pid}" ] || kill "${task_pid}" 2>/dev/null
        continue
    fi
    in_mask "${c}" "$(cat "${SYS_CPU}/online")" && echo "cpu${c}: still in online mask" >> "${W}/offline.bad"
    in_mask "${c}" "$(cat "${SYS_CPU}/offline")" || echo "cpu${c}: not in offline mask" >> "${W}/offline.bad"
    cpuinfo_has "${c}" && echo "cpu${c}: in /proc/cpuinfo while offline" >> "${W}/cpuinfo.bad"
    if [ -n "${task_pid}" ]; then
        if ! kill -0 "${task_pid}" 2>/dev/null; then
            echo "cpu${c}: pinned task gone" >> "${W}/task-migrated.bad"
        else
            on="$(awk '{ print $39 }' "/proc/${task_pid}/stat")"
            [ "${on}" != "${c}" ] || echo "cpu${c}: pinned task still reported on cpu${c}" >> "${W}/task-migrated.bad"
            sleep 30 &
            s=$!
            taskset -p -c "${c}" "${s}" > /dev/null 2>&1 && echo "cpu${c}: affinity to the offline CPU accepted" >> "${W}/affinity-refused.bad"
            kill "${s}" 2>/dev/null
        fi
    fi
    still=""
    for i in ${irqs}; do
        in_mask "${c}" "$(cat "/proc/irq/${i}/effective_affinity_list" 2>/dev/null)" && still="${still} ${i}"
    done
    [ -z "${still}" ] || echo "cpu${c}: irqs${still} still target it" >> "${W}/irqs-migrated.bad"
    info_msg "cpu${c} offline: online $(cat "${SYS_CPU}/online"), irqs moved: ${irqs:-none}${steered:+ (irq ${steered%% *} steered there first)}"

    if ! set_online "${c}" 1; then
        echo "cpu${c}: online: $(cat "${W}/err")" >> "${W}/online.bad"
        if grep -q "did not return" "${W}/err"; then
            stuck="${c}"
            break
        fi
    else
        in_mask "${c}" "$(cat "${SYS_CPU}/online")" || echo "cpu${c}: not in online mask" >> "${W}/online.bad"
        cpuinfo_has "${c}" || echo "cpu${c}: missing from /proc/cpuinfo after online" >> "${W}/cpuinfo.bad"
    fi
    [ -z "${steered}" ] || echo "${steered#* }" > "/proc/irq/${steered%% *}/smp_affinity_list" 2>/dev/null
    [ -z "${task_pid}" ] || kill "${task_pid}" 2>/dev/null
    wait "${task_pid}" 2>/dev/null
    task_pid=""
done

if [ -n "${mon_pid}" ]; then
    sleep 1
    kill "${mon_pid}" 2>/dev/null
    mon_pid=""
    for c in ${cpus}; do
        grep -q "offline.*/cpu${c} (cpu)" "${W}/uevents" || echo "cpu${c}: no offline uevent" >> "${W}/uevent.bad"
        grep -q "online.*/cpu${c} (cpu)" "${W}/uevents" || echo "cpu${c}: no online uevent" >> "${W}/uevent.bad"
    done
fi

[ -z "${stuck}" ] || info_msg "cpu${stuck}: a hotplug write did not return in ${TIMEOUT} s, later CPUs not tried"
for k in ${CASES}; do
    if [ "${k}" = uevent ] && ! command -v udevadm > /dev/null 2>&1; then
        info_msg "hotplug-uevent: no udevadm"
        report_skip "hotplug-${k}"
    elif { [ "${k}" = task-migrated ] || [ "${k}" = affinity-refused ]; } && ! command -v taskset > /dev/null 2>&1; then
        info_msg "hotplug-${k}: no taskset"
        report_skip "hotplug-${k}"
    elif [ -s "${W}/offline.bad" ] && [ "${k}" != offline ] && [ "$(wc -l < "${W}/offline.bad")" -ge "$(echo "${cpus}" | wc -w)" ]; then
        info_msg "hotplug-${k}: no CPU went offline"
        report_fail "hotplug-${k}"
    elif [ -s "${W}/${k}.bad" ]; then
        while read -r l; do info_msg "hotplug-${k}: ${l}"; done < "${W}/${k}.bad"
        report_fail "hotplug-${k}"
    else
        report_pass "hotplug-${k}"
    fi
done
info_msg "online after: $(cat "${SYS_CPU}/online")"
