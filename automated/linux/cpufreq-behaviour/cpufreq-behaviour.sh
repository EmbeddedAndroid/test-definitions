#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# Check that cpufreq does its job on every policy with an online CPU.
#
# Governor phase: under the dynamic governor (schedutil by default), watch
# stats/time_in_state while the system idles and then while one CPU of each
# policy runs a light periodic load (busy 10 to 20 ms, then 180 ms asleep). A
# policy that spends HIGH_MAX_PCT percent or more of either window in the
# top band (OPPs at or above HIGH_BAND_PCT percent of its effective
# maximum frequency) fails: a kernel that keeps the CPUs at the top OPP whatever
# the load is caught here.
#
# OPP phase: pin every available frequency with the userspace governor (or
# scaling_min_freq = scaling_max_freq), read the running frequency back
# while a fixed busy loop runs pinned to the policy's first CPU, and time
# that loop. Throughput per MHz must stay within TOLERANCE percent of the
# policy's median: a clock that does not follow the request (or a request
# that never reaches the clock) shows up as an OPP that is too fast or too
# slow for its frequency. A per-OPP table is printed for each policy.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

GOVERNOR="schedutil"
IDLE_SECONDS="120"
LOAD_SECONDS="120"
HIGH_BAND_PCT="90"
HIGH_MAX_PCT="50"
TOLERANCE="15"
# Shortest timed run at the highest frequency, in /proc/uptime ticks
# (centiseconds): 1 tick of jitter is then at most 1%.
MIN_TICKS="100"
SETTLE_SECONDS="1"
NEGATIVE="false"

usage() {
    echo "Usage: $0 [-g <governor>] [-i <idle s>] [-l <load s>] [-b <top band %>] [-m <max top band %>] [-t <tolerance %>] [-w <settle s>] [-n <true|false>]" 1>&2
    exit 1
}

while getopts "g:i:l:b:m:t:w:n:h" o; do
    case "$o" in
        g) GOVERNOR="${OPTARG}" ;;
        i) IDLE_SECONDS="${OPTARG}" ;;
        l) LOAD_SECONDS="${OPTARG}" ;;
        b) HIGH_BAND_PCT="${OPTARG}" ;;
        m) HIGH_MAX_PCT="${OPTARG}" ;;
        t) TOLERANCE="${OPTARG}" ;;
        w) SETTLE_SECONDS="${OPTARG}" ;;
        n) NEGATIVE="${OPTARG}" ;;
        h|*) usage ;;
    esac
done
case "${NEGATIVE}" in
    true|True) NEGATIVE="true" ;;
    *) NEGATIVE="false" ;;
esac

# Overridable for fixture tests.
SYS_CPU="${SYS_CPU:-/sys/devices/system/cpu}"

cur_freq() {
    cat "$1/cpuinfo_cur_freq" 2>/dev/null || cat "$1/scaling_cur_freq"
}

# The loops are pinned with taskset or, where that is missing (as in
# Buildroot's default BusyBox), with a cgroup v2 cpuset per CPU.
PIN=""
CG=""
CG_MOUNTED=""
CG_CPUSET=""
pin_setup() {
    if command -v taskset > /dev/null; then
        PIN="taskset"
        return
    fi
    CG="$(awk '$3 == "cgroup2" { print $2; exit }' /proc/mounts)"
    if [ -z "${CG}" ] && ! grep -q " /sys/fs/cgroup " /proc/mounts &&
       mount -t cgroup2 none /sys/fs/cgroup; then
        CG=/sys/fs/cgroup
        CG_MOUNTED="${CG}"
    fi
    if [ -n "${CG}" ] && grep -qw cpuset "${CG}/cgroup.controllers"; then
        grep -qw cpuset "${CG}/cgroup.subtree_control" || CG_CPUSET="${CG}"
        echo +cpuset > "${CG}/cgroup.subtree_control" && PIN="cpuset"
    fi
}

# shellcheck disable=SC2317 # called from the EXIT trap
pin_cleanup() {
    local d
    for d in "${CG}"/cpufreq-behaviour-*; do
        [ -d "${d}" ] && rmdir "${d}"
    done
    [ -z "${CG_CPUSET}" ] || echo -cpuset > "${CG_CPUSET}/cgroup.subtree_control"
    [ -z "${CG_MOUNTED}" ] || umount "${CG_MOUNTED}"
}

# pinned <cpu> <script> [args]: exec sh -c <script> on <cpu> only. It
# replaces the calling shell, so call it in a subshell ($(...) or &).
pinned() {
    local cpu="$1"
    local script="$2"
    local d
    shift 2
    if [ "${PIN}" = "taskset" ]; then
        exec taskset -c "${cpu}" sh -c "${script}" pinned "$@"
    fi
    d="${CG}/cpufreq-behaviour-${cpu}"
    mkdir -p "${d}" && echo "${cpu}" > "${d}/cpuset.cpus" || return
    # shellcheck disable=SC2016
    exec sh -c 'echo $$ > "$1/cgroup.procs" || exit 1; shift; eval "$0"' "${script}" "${d}" "$@"
}

# busy <cpu> <iterations>: ticks a fixed loop takes on <cpu>
busy() {
    # shellcheck disable=SC2016
    pinned "$1" '
        read -r u _ < /proc/uptime; s="${u%.*}${u#*.}"
        i=0
        while [ "${i}" -lt "$1" ]; do i=$((i + 1)); done
        read -r u _ < /proc/uptime; e="${u%.*}${u#*.}"
        echo $((e - s))' "$2"
}

# light <cpu>: on <cpu>, forever: spin until uptime advances two ticks
# (10 to 20 ms), then sleep 180 ms
light() {
    # shellcheck disable=SC2016
    pinned "$1" '
        while :; do
            read -r u _ < /proc/uptime; e=$((${u%.*}${u#*.} + 2))
            while :; do
                read -r u _ < /proc/uptime
                [ "${u%.*}${u#*.}" -lt "${e}" ] || break
            done
            $1
        done' "${NAP}"
}

first_cpu() {
    cut -d ' ' -f 1 "$1/affected_cpus"
}

opps() {
    tr ' ' '\n' < "$1/scaling_available_frequencies" | grep -E '^[0-9]+$' | sort -n
}

# max_now <policy dir> <kHz written>: scaling_max_freq once a write to it
# settles. The write only updates a QoS request and policy->max follows
# from a work item: poll until it reaches the value written, and give a
# QoS cap ten naps before reporting it.
max_now() {
    local i=0
    local m
    while :; do
        m="$(cat "$1/scaling_max_freq")"
        [ "${m}" -ge "$2" ] || [ "${i}" -ge 10 ] && break
        ${NAPS}
        i=$((i + 1))
    done
    echo "${m}"
}

# save_policy <policy dir>: governor, min and max as found, once, before
# anything is changed. scaling_max_freq reads back the lowest of the user
# limit and any frequency QoS (thermal): opening it tells the two apart,
# and a QoS cap is saved as no user limit.
save_policy() {
    local p="$1"
    local n
    local max
    n="$(basename "${p}")"
    [ -r "${OUTPUT}/${n}.saved" ] && return
    max="$(cat "${p}/scaling_max_freq")"
    cat "${p}/cpuinfo_max_freq" > "${p}/scaling_max_freq"
    if [ "$(max_now "${p}" "$(cat "${p}/cpuinfo_max_freq")")" -le "${max}" ]; then
        max="$(cat "${p}/cpuinfo_max_freq")"
    fi
    echo "${max}" > "${p}/scaling_max_freq"
    echo "$(cat "${p}/scaling_governor") $(cat "${p}/scaling_min_freq") ${max}" > "${OUTPUT}/${n}.saved"
}

restore_policies() {
    local p
    local n
    local gov
    local min
    local max
    for p in "${SYS_CPU}"/cpufreq/policy*; do
        n="$(basename "${p}")"
        [ -r "${OUTPUT}/${n}.saved" ] || continue
        read -r gov min max < "${OUTPUT}/${n}.saved"
        echo "${gov}" > "${p}/scaling_governor"
        # min may be above the current max or the other way round
        cat "${p}/cpuinfo_max_freq" > "${p}/scaling_max_freq"
        echo "${min}" > "${p}/scaling_min_freq"
        echo "${max}" > "${p}/scaling_max_freq"
    done
}

LOADERS=""
# shellcheck disable=SC2317 # the EXIT trap
cleanup() {
    local pid
    for pid in ${LOADERS}; do
        kill "${pid}" 2> /dev/null
    done
    restore_policies
    pin_cleanup
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# tis <policy dir> <file>: snapshot time_in_state ("kHz ticks" lines)
tis() {
    cat "$1/stats/time_in_state" > "$2" 2>/dev/null
}

# sample <policy dir> <file> <seconds>: without cpufreq stats, sample the
# frequency once a second into "kHz 100" lines (one second each)
sample() {
    local i=0
    : > "$2"
    while [ "${i}" -lt "$3" ]; do
        echo "$(cur_freq "$1") 100" >> "$2"
        sleep 1
        i=$((i + 1))
    done
}

# residency <policy dir> <name> <before> <after>: judge one window
residency() {
    local p="$1"
    local name="$2"
    local top
    local band
    local total=0
    local high=0
    local visited=0
    local wsum=0
    local f
    local t
    local d
    # a policy held below cpuinfo_max_freq by a frequency QoS and stuck at
    # that cap is stuck all the same: judge against the effective maximum
    top="$(cat "${p}/cpuinfo_max_freq")"
    [ "$(cat "${p}/scaling_max_freq")" -ge "${top}" ] || top="$(cat "${p}/scaling_max_freq")"
    band=$((top * HIGH_BAND_PCT / 100))
    if [ "${band}" -le "$(cat "${p}/cpuinfo_min_freq")" ]; then
        info_msg "${name}: top band (${band} kHz, ${HIGH_BAND_PCT}% of ${top} kHz) starts at or below cpuinfo_min_freq: nothing to judge"
        report_skip "${name}"
        return
    fi
    # per-OPP "kHz ticks" delta of the two snapshots; an empty "before"
    # means "after" holds one-second samples, summed per OPP
    awk -v before="$3" 'FILENAME == before { b[$1] += $2; next } { a[$1] += $2 }
        END { for (f in a) if (a[f] - b[f] > 0) print f, a[f] - b[f] }' "$3" "$4" |
        sort -n > "${OUTPUT}/${name}.delta"
    while read -r f t; do
        total=$((total + t))
        visited=$((visited + 1))
        wsum=$((wsum + f * t / 1000))
        [ "${f}" -lt "${band}" ] || high=$((high + t))
    done < "${OUTPUT}/${name}.delta"
    if [ "${total}" -eq 0 ]; then
        info_msg "${name}: no residency recorded"
        report_fail "${name}"
        return
    fi
    d=$((high * 100 / total))
    info_msg "${name}: ${visited} OPPs visited, mean $((wsum / total)) MHz, ${d}% at or above ${band} kHz (${HIGH_BAND_PCT}% of ${top} kHz, the effective maximum), limit ${HIGH_MAX_PCT}%"
    sed "s/^/INFO: ${name}: residency kHz ticks /" "${OUTPUT}/${name}.delta"
    if [ "${d}" -ge "${HIGH_MAX_PCT}" ]; then
        add_metric "${name}" "fail" "${d}" "%"
    else
        add_metric "${name}" "pass" "${d}" "%"
    fi
}

# window <label> <seconds>: snapshot every policy, wait, snapshot again
window() {
    local p
    local n
    for p in ${POLICIES}; do
        n="$(basename "${p}")"
        if [ -r "${p}/stats/time_in_state" ]; then
            tis "${p}" "${OUTPUT}/${n}-$1.before"
        else
            sample "${p}" "${OUTPUT}/${n}-$1.after" "$2" &
            echo $! > "${OUTPUT}/${n}-$1.pid"
        fi
    done
    sleep "$2"
    for p in ${POLICIES}; do
        n="$(basename "${p}")"
        if [ -r "${OUTPUT}/${n}-$1.pid" ]; then
            wait "$(cat "${OUTPUT}/${n}-$1.pid")"
            rm "${OUTPUT}/${n}-$1.pid"
            : > "${OUTPUT}/${n}-$1.before"
        else
            tis "${p}" "${OUTPUT}/${n}-$1.after"
        fi
        residency "${p}" "${n}-$1" "${OUTPUT}/${n}-$1.before" "${OUTPUT}/${n}-$1.after"
    done
}

governor_phase() {
    local p
    local q
    local n
    local gov="${GOVERNOR}"
    local ok=""
    [ "${NEGATIVE}" = "true" ] && gov="performance"
    for p in ${POLICIES}; do
        n="$(basename "${p}")"
        if grep -qw "${gov}" "${p}/scaling_available_governors"; then
            save_policy "${p}"
            echo "${gov}" > "${p}/scaling_governor"
        fi
        info_msg "${n}: governor $(cat "${p}/scaling_governor") (${gov} requested$([ "${NEGATIVE}" = "true" ] && echo ', negative control'))"
        case "$(cat "${p}/scaling_governor")" in
            performance|powersave|userspace)
                [ "${NEGATIVE}" = "true" ] && ok="${ok} ${p}" ;;
            *) ok="${ok} ${p}" ;;
        esac
    done
    for p in ${POLICIES}; do
        case " ${ok} " in
            *" ${p} "*) ;;
            *)
                info_msg "$(basename "${p}"): static governor $(cat "${p}/scaling_governor"), no dynamic governor to judge"
                report_skip "$(basename "${p}")-idle"
                report_skip "$(basename "${p}")-light-load"
                ;;
        esac
    done
    POLICIES="${ok}"
    [ -n "${POLICIES}" ] || return
    # let the boot settle into the governor before the first window
    sleep 10
    window idle "${IDLE_SECONDS}"
    if [ -z "${PIN}" ] || [ -z "${NAP}" ]; then
        info_msg "no way to pin the light load (taskset, cgroup v2 cpuset) or to sleep under a second"
        for p in ${POLICIES}; do
            report_skip "$(basename "${p}")-light-load"
        done
        return
    fi
    for p in ${POLICIES}; do
        light "$(first_cpu "${p}")" > /dev/null 2>&1 &
        LOADERS="${LOADERS} $!"
        info_msg "$(basename "${p}"): light load on cpu$(first_cpu "${p}") (pid $!)"
    done
    sleep 1
    for p in ${LOADERS}; do
        kill -0 "${p}" 2> /dev/null && continue
        info_msg "light load pid ${p} exited: it could not be pinned"
        for q in ${LOADERS}; do
            kill "${q}" 2> /dev/null
            wait "${q}" 2> /dev/null
        done
        LOADERS=""
        for q in ${POLICIES}; do
            report_fail "$(basename "${q}")-light-load"
        done
        return
    done
    window light-load "${LOAD_SECONDS}"
    for p in ${LOADERS}; do
        kill "${p}" 2> /dev/null
        wait "${p}" 2> /dev/null
    done
    LOADERS=""
}

# set_opp <policy dir> <kHz>: request one frequency
set_opp() {
    if [ "${MODE}" = "userspace" ]; then
        echo "$2" > "$1/scaling_setspeed"
    elif [ "$2" -ge "$(cat "$1/scaling_max_freq")" ]; then
        echo "$2" > "$1/scaling_max_freq"
        echo "$2" > "$1/scaling_min_freq"
    else
        echo "$2" > "$1/scaling_min_freq"
        echo "$2" > "$1/scaling_max_freq"
    fi
}

# hold_low <policy dir>: every other policy at its lowest OPP, so a
# rail-mate cannot raise this one through a shared rail
hold_low() {
    local q
    for q in ${ALL_POLICIES}; do
        [ "${q}" != "$1" ] || continue
        save_policy "${q}"
        if grep -qw userspace "${q}/scaling_available_governors"; then
            echo userspace > "${q}/scaling_governor"
            opps "${q}" | head -n 1 > "${q}/scaling_setspeed"
        else
            opps "${q}" | head -n 1 > "${q}/scaling_max_freq"
        fi
    done
}

# measure <policy dir> <cpu> <iterations> <kHz>: request the OPP (the top
# one for every OPP in the negative control), time the loop and read the
# frequency back while it runs, as "read_kHz ticks"
measure() {
    local r
    local t
    local req="$4"
    [ "${NEGATIVE}" = "true" ] && req="$(opps "$1" | tail -n 1)"
    set_opp "$1" "${req}"
    sleep "${SETTLE_SECONDS}"
    # some hardware reports the domain state, not the vote, when idle:
    # read back while the loop keeps the domain busy
    busy "$2" "$3" > "${OUTPUT}/measure.t" &
    ${NAP3}
    r="$(cur_freq "$1")"
    # cpuinfo_cur_freq prints "<unknown>" when the driver cannot read it
    case "${r}" in
        ''|*[!0-9]*) r=0 ;;
    esac
    wait $!
    t="$(cat "${OUTPUT}/measure.t")"
    rm -f "${OUTPUT}/measure.t"
    [ -n "${t}" ] && [ "${t}" -gt 0 ] || t=1
    echo "${r} ${t}"
}

# sweep <policy dir>: time the loop at every OPP and print the table
sweep() {
    local p="$1"
    local n
    local cpu
    local freqs
    local top
    local cap
    local iters=20000
    local t
    local t2
    local f
    local r
    local rate
    local eff
    local med
    local dev
    local fmin
    local res
    local bad=0
    local rbad=""
    n="$(basename "${p}")"
    cpu="$(first_cpu "${p}")"
    top="$(opps "${p}" | tail -n 1)"
    fmin="$(cat "${p}/cpuinfo_min_freq")"
    save_policy "${p}"
    hold_low "${p}"
    # open the policy to its full range; a frequency QoS (thermal cooling,
    # a userspace thermal daemon) may keep scaling_max_freq lower
    echo "${top}" > "${p}/scaling_max_freq"
    opps "${p}" | head -n 1 > "${p}/scaling_min_freq"
    cap="$(max_now "${p}" "${top}")"
    if [ "${cap}" -lt "${top}" ]; then
        info_msg "${n}: scaling_max_freq stays at ${cap} kHz after writing ${top}: capped by a frequency QoS, OPPs above it are not measured"
        add_metric "${n}-max-limit" "fail" "${cap}" "kHz"
    else
        add_metric "${n}-max-limit" "pass" "${cap}" "kHz"
    fi
    freqs="$(opps "${p}" | awk -v c="${cap}" '$1 <= c')"
    MODE="minmax"
    if grep -qw userspace "${p}/scaling_available_governors"; then
        MODE="userspace"
        echo userspace > "${p}/scaling_governor"
    fi
    info_msg "${n}: cpu${cpu}, $(echo "${freqs}" | wc -l) OPPs, ${MODE} requests$([ "${NEGATIVE}" = "true" ] && echo ", negative control: every request is ${top} kHz")"
    if [ "$(echo "${freqs}" | wc -l)" -lt 2 ]; then
        report_skip "${n}-opp-scaling"
        restore_policies
        return
    fi
    # calibrate the loop length at the highest OPP measured
    set_opp "${p}" "$(echo "${freqs}" | tail -n 1)"
    sleep "${SETTLE_SECONDS}"
    t="$(busy "${cpu}" "${iters}")"
    while [ -n "${t}" ] && [ "${t}" -lt "${MIN_TICKS}" ]; do
        if [ "${t}" -lt 10 ]; then
            iters=$((iters * 10))
        else
            iters=$((iters * MIN_TICKS * 12 / (t * 10)))
        fi
        t="$(busy "${cpu}" "${iters}")"
    done
    if [ -z "${t}" ]; then
        info_msg "${n}: the loop did not run on cpu${cpu}"
        report_fail "${n}-opp-scaling"
        restore_policies
        return
    fi
    : > "${OUTPUT}/${n}.opp"
    for f in ${freqs}; do
        echo "${f} $(measure "${p}" "${cpu}" "${iters}" "${f}")" >> "${OUTPUT}/${n}.opp"
    done
    # Another task can only slow a run down: time an OPP that came out
    # too slow once more and keep the faster run.
    med="$(while read -r f r t; do
        rate=$((iters * 100 / t))
        echo $((rate * 1000 / (f / 1000)))
    done < "${OUTPUT}/${n}.opp" | sort -n | sed -n "$((($(wc -l < "${OUTPUT}/${n}.opp") + 1) / 2))p")"
    : > "${OUTPUT}/${n}.opp2"
    while read -r f r t; do
        rate=$((iters * 100 / t))
        eff=$((rate * 1000 / (f / 1000)))
        if [ "$((eff * 100 / med))" -lt $((100 - TOLERANCE)) ]; then
            t2="$(measure "${p}" "${cpu}" "${iters}" "${f}" | cut -d ' ' -f 2)"
            info_msg "${n}: ${f} kHz too slow (${t} ticks), timed again: ${t2} ticks"
            [ "${t2}" -ge "${t}" ] || t="${t2}"
        fi
        echo "${f} ${r} ${t}" >> "${OUTPUT}/${n}.opp2"
    done < "${OUTPUT}/${n}.opp"
    : > "${OUTPUT}/${n}.opp"
    while read -r f r t; do
        rate=$((iters * 100 / t))
        # iterations per second per MHz, x1000
        eff=$((rate * 1000 / (f / 1000)))
        echo "${f} ${r} ${t} ${rate} ${eff}" >> "${OUTPUT}/${n}.opp"
        # a reading outside cpuinfo_min_freq..cpuinfo_max_freq is a limit
        # (qcom-cpufreq-hw reports the LMh throttle vote), not the clock;
        # 0 is a read that failed
        if [ "${r}" = 0 ] ||
           { [ "${r}" != "${f}" ] && [ "${r}" -ge "${fmin}" ] && [ "${r}" -le "${top}" ]; }; then
            rbad="${rbad} ${f}:${r}"
        fi
    done < "${OUTPUT}/${n}.opp2"
    rm -f "${OUTPUT}/${n}.opp2"
    restore_policies
    med="$(cut -d ' ' -f 5 "${OUTPUT}/${n}.opp" | sort -n | sed -n "$((($(wc -l < "${OUTPUT}/${n}.opp") + 1) / 2))p")"
    info_msg "${n}: ${iters} iterations per run, judged on throughput per MHz within ${TOLERANCE}% of the median"
    printf 'INFO: %s: %10s %10s %7s %12s %8s %s\n' "${n}" "opp_kHz" "read_kHz" "ticks" "iter/s" "rel_%" "result"
    while read -r f r t rate eff; do
        dev=$((eff * 100 / med))
        if [ "${dev}" -ge $((100 - TOLERANCE)) ] && [ "${dev}" -le $((100 + TOLERANCE)) ]; then
            res=pass
        else
            res=fail
            bad=$((bad + 1))
        fi
        printf 'INFO: %s: %10s %10s %7s %12s %8s %s\n' "${n}" "${f}" "${r}" "${t}" "${rate}" "${dev}" "${res}"
        add_metric "${n}-opp-${f}" "${res}" "${rate}" "iter/s"
    done < "${OUTPUT}/${n}.opp"
    if [ "${bad}" -eq 0 ]; then
        report_pass "${n}-opp-scaling"
    else
        info_msg "${n}: ${bad} OPPs off by more than ${TOLERANCE}%"
        report_fail "${n}-opp-scaling"
    fi
    if [ -z "${rbad}" ]; then
        report_pass "${n}-readback"
    else
        info_msg "${n}: requested:read back${rbad}"
        report_fail "${n}-readback"
    fi
}

! check_root && error_msg "Please run this script as root."
create_out_dir "${OUTPUT}"

ALL_POLICIES=""
for p in "${SYS_CPU}"/cpufreq/policy*; do
    [ -d "${p}" ] || continue
    if [ -z "$(cat "${p}/affected_cpus")" ]; then
        info_msg "$(basename "${p}"): no online CPU, skipped"
        continue
    fi
    ALL_POLICIES="${ALL_POLICIES} ${p}"
done
if [ -z "${ALL_POLICIES}" ]; then
    # A missing cpufreq driver must not pass as "no cpufreq": fail when a
    # devicetree CPU node declares DVFS.
    dvfs=""
    for c in /sys/firmware/devicetree/base/cpus/cpu@*; do
        [ -d "${c}" ] || continue
        if [ -e "${c}/operating-points-v2" ] || [ -e "${c}/qcom,freq-domain" ] ||
           [ -e "${c}/performance-domains" ] ||
           { [ -r "${c}/power-domain-names" ] &&
             tr '\0' '\n' < "${c}/power-domain-names" | grep -qx perf; }; then
            dvfs="${c##*/}"
            break
        fi
    done
    if [ -n "${dvfs}" ]; then
        info_msg "no cpufreq policy with an online CPU, but ${dvfs} declares DVFS in the devicetree"
        report_fail "cpufreq-policies"
    else
        info_msg "no cpufreq policy with an online CPU and no DVFS in the devicetree"
        report_skip "cpufreq-policies"
    fi
    exit 0
fi
report_pass "cpufreq-policies"
for p in ${ALL_POLICIES}; do
    info_msg "$(basename "${p}"): cpus $(cat "${p}/affected_cpus"), driver $(cat "${p}/scaling_driver"), governor $(cat "${p}/scaling_governor"), range $(cat "${p}/cpuinfo_min_freq")..$(cat "${p}/cpuinfo_max_freq") kHz, stats $([ -r "${p}/stats/time_in_state" ] && echo time_in_state || echo none)"
done

# BusyBox sleep may lack fractions
if sleep 0.01 2> /dev/null; then
    NAP="sleep 0.18"
    NAP3="sleep 0.3"
    NAPS="sleep 0.1"
elif command -v usleep > /dev/null; then
    NAP="usleep 180000"
    NAP3="usleep 300000"
    NAPS="usleep 100000"
else
    NAP=""
    NAP3="sleep 1"
    NAPS="sleep 1"
fi
pin_setup
for p in ${ALL_POLICIES}; do
    save_policy "${p}"
done
POLICIES="${ALL_POLICIES}"
governor_phase
restore_policies

for p in ${ALL_POLICIES}; do
    n="$(basename "${p}")"
    if [ ! -r "${p}/scaling_available_frequencies" ] || [ "$(opps "${p}" | wc -l)" -lt 2 ]; then
        info_msg "${n}: fewer than two available frequencies"
        report_skip "${n}-opp-scaling"
        continue
    fi
    if [ -z "${PIN}" ]; then
        info_msg "${n}: neither taskset nor a cgroup v2 cpuset to pin the loop"
        report_skip "${n}-opp-scaling"
        continue
    fi
    sweep "${p}"
done
exit 0
