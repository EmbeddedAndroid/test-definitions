#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# Thermal zones, trip points and cooling devices, after pm-qa thermal_00 to
# _03 and _05.
#
# Discovery: every thermal zone (type, mode, temperature, trip points) and
# cooling device (type, state, the zones and trips bound to it) is printed,
# with the zones the device tree describes. A device tree zone without a
# registered zone fails thermal-present unless its sensor is disabled in
# the device tree; without zones at all, every case is skipped.
#
# Cases: every zone with trip points reads a temperature between MIN_MC and
# MAX_MC millicelsius (others are only listed); trip temperatures are within that range too, a zone's
# critical trip is its highest, and no zone is at or above its critical or
# hot trip; zones with trips are enabled; every cooling device has a state
# within 0..max_state and each binding names an existing trip; with every
# online CPU loaded for LOAD_SECONDS, the hottest CPU zone warms by at least
# RISE_MC (pm-qa thermal_03). Where a zone accepts emul_temp and binds a
# cpufreq cooling device to a passive trip, an emulated temperature above
# that trip (and below any hot or critical one) must raise the cooling state
# (pm-qa thermal_05); the emulation is removed afterwards.
#
# NEGATIVE=true disables the first enabled zone with trips before the cases
# run, as on a kernel that never enables a zone: thermal-zones-enabled must
# fail. The zone is enabled again right after that case.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

LOAD_SECONDS=60
RISE_MC=1000
MIN_MC=-40000
MAX_MC=200000
NEGATIVE="false"

usage() {
    echo "Usage: $0 [-l <load seconds, 0 to skip>] [-r <rise mC>] [-n <true|false>]" 1>&2
    exit 1
}

while getopts "l:r:n:h" o; do
    case "$o" in
        l) LOAD_SECONDS="${OPTARG}" ;;
        r) RISE_MC="${OPTARG}" ;;
        n) NEGATIVE="${OPTARG}" ;;
        h|*) usage ;;
    esac
done

THERMAL="${THERMAL:-/sys/class/thermal}"
DT="${DT:-/proc/device-tree}"
W="${OUTPUT}/work"

create_out_dir "${OUTPUT}"
mkdir -p "${W}"

num() {
    echo "$1" | grep -qE '^-?[0-9]+$'
}

trips() {
    local t
    for t in "$1"/trip_point_*_type; do
        [ -f "${t}" ] || continue
        t="${t##*trip_point_}"
        echo "${t%_type}"
    done | sort -n
}

# Enabled device tree zones: the kernel registers no others.
dt_zones() {
    local z
    local st
    for z in "${DT}"/thermal-zones/*; do
        [ -d "${z}" ] || continue
        st="$(tr -d '\0' 2>/dev/null < "${z}/status")"
        [ -z "${st}" ] || [ "${st}" = okay ] || [ "${st}" = ok ] || continue
        echo "${z##*/}"
    done
}

zones=""
for z in "${THERMAL}"/thermal_zone*; do
    [ -d "${z}" ] && zones="${zones} ${z}"
done
dtz="$(dt_zones)"
info_msg "device tree: $(echo "${dtz}" | grep -c .) thermal zone(s); sysfs: $(echo "${zones}" | wc -w) zone(s), $(ls -d "${THERMAL}"/cooling_device* 2>/dev/null | wc -l) cooling device(s)"

types=""
for z in ${zones}; do
    types="${types} $(cat "${z}/type")"
    line=""
    for t in $(trips "${z}"); do
        line="${line} $(cat "${z}/trip_point_${t}_type")@$(cat "${z}/trip_point_${t}_temp")"
    done
    info_msg "${z##*/} $(cat "${z}/type"): $(cat "${z}/mode" 2>/dev/null || echo "no mode") $(cat "${z}/temp" 2>/dev/null || echo unreadable) mC, policy $(cat "${z}/policy" 2>/dev/null), trips:${line:- none}"
done
for d in "${THERMAL}"/cooling_device*; do
    [ -d "${d}" ] || continue
    b=""
    for z in ${zones}; do
        for l in "${z}"/cdev[0-9]*; do
            case "${l}" in *_*) continue ;; esac
            [ "$(readlink -f "${l}")" = "$(readlink -f "${d}")" ] || continue
            b="${b} ${z##*/}/trip$(cat "${l}_trip_point" 2>/dev/null)"
        done
    done
    info_msg "${d##*/} $(cat "${d}/type"): state $(cat "${d}/cur_state" 2>/dev/null)/$(cat "${d}/max_state" 2>/dev/null), bound to:${b:- nothing}"
done

# enabled <node dir>: neither the node nor a parent has a status other than okay
enabled() {
    local d="$1"
    local st
    while [ "${d}" != "${DT}" ] && [ "${d}" != / ]; do
        st="$(tr -d '\0' 2>/dev/null < "${d}/status")"
        [ -z "${st}" ] || [ "${st}" = okay ] || [ "${st}" = ok ] || return 1
        d="$(dirname "${d}")"
    done
}

missing=""
off=""
for n in ${dtz}; do
    echo " ${types} " | grep -q " ${n} \| ${n%-thermal} " && continue
    # a zone registers with its sensor, so one whose sensor is disabled never does
    ph="$(od -An -tu1 -N4 "${DT}/thermal-zones/${n}/thermal-sensors" 2>/dev/null | awk 'NF == 4 { print $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 }')"
    if [ -n "${ph}" ]; then
        [ -f "${W}/phandles" ] || find "${DT}/" -name phandle | while read -r f; do
            echo "$(od -An -tu1 -N4 "${f}" | awk '{ print $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 }') ${f%/phandle}"
        done > "${W}/phandles"
        node="$(awk -v p="${ph}" '$1 == p { print $2; exit }' "${W}/phandles")"
        if [ -n "${node}" ] && ! enabled "${node}"; then
            off="${off} ${n}"
            continue
        fi
    fi
    missing="${missing} ${n}"
done
[ -z "${off}" ] || info_msg "device tree zones whose sensor is disabled (not registered, not required):${off}"
if [ -z "${zones}" ] && [ -z "${dtz}" ]; then
    for k in present temps-valid trips-valid zones-enabled cooling-valid load-response emulated-trip; do
        report_skip "thermal-${k}"
    done
    exit 0
fi
if [ -n "${missing}" ]; then
    info_msg "thermal-present: device tree zones without a registered zone:${missing}"
    report_fail "thermal-present"
else
    report_pass "thermal-present"
fi

restore_zone=""
emul_zone=""
load_pids=""
cleanup() {
    for p in ${load_pids}; do
        kill "${p}" 2>/dev/null
    done
    [ -z "${emul_zone}" ] || echo 0 > "${emul_zone}/emul_temp" 2>/dev/null
    [ -z "${restore_zone}" ] || echo enabled > "${restore_zone}/mode"
}
trap cleanup EXIT

if [ "${NEGATIVE}" = "true" ] || [ "${NEGATIVE}" = "True" ]; then
    for z in ${zones}; do
        [ "$(cat "${z}/mode" 2>/dev/null)" = enabled ] && [ -n "$(trips "${z}")" ] || continue
        echo disabled > "${z}/mode" && restore_zone="${z}"
        info_msg "negative control: ${z##*/} $(cat "${z}/type") disabled"
        break
    done
fi

# temperatures; a zone without trips protects nothing, so only report it
bad=""
info=""
for z in ${zones}; do
    t="$(cat "${z}/temp" 2>/dev/null)"
    if ! num "${t}" || [ "${t}" -lt "${MIN_MC}" ] || [ "${t}" -gt "${MAX_MC}" ]; then
        if [ -n "$(trips "${z}")" ]; then
            bad="${bad} ${z##*/}($(cat "${z}/type")=${t:-unreadable})"
        else
            info="${info} ${z##*/}($(cat "${z}/type")=${t:-unreadable})"
        fi
    fi
done
[ -z "${info}" ] || info_msg "thermal-temps-valid: zones without trips outside ${MIN_MC}..${MAX_MC} mC or unreadable (not judged):${info}"
if [ -z "${bad}" ]; then
    report_pass "thermal-temps-valid"
else
    info_msg "thermal-temps-valid: outside ${MIN_MC}..${MAX_MC} mC or unreadable:${bad}"
    report_fail "thermal-temps-valid"
fi

# trips
bad=""
for z in ${zones}; do
    crit=""
    hi=""
    now="$(cat "${z}/temp" 2>/dev/null)"
    for t in $(trips "${z}"); do
        ty="$(cat "${z}/trip_point_${t}_type")"
        v="$(cat "${z}/trip_point_${t}_temp" 2>/dev/null)"
        if ! num "${v}" || [ "${v}" -lt "${MIN_MC}" ] || [ "${v}" -gt "${MAX_MC}" ]; then
            bad="${bad} ${z##*/}/trip${t}(${ty}=${v})"
            continue
        fi
        [ -z "${hi}" ] || [ "${v}" -gt "${hi}" ] && hi="${v}"
        [ "${ty}" = critical ] && crit="${v}"
        if [ "${ty}" = critical ] || [ "${ty}" = hot ]; then
            num "${now}" && [ "${now}" -ge "${v}" ] && bad="${bad} ${z##*/}(${now} mC at its ${ty} trip ${v})"
        fi
    done
    [ -n "${crit}" ] && [ "${crit}" -lt "${hi}" ] && bad="${bad} ${z##*/}(critical ${crit} below another trip at ${hi})"
done
if [ -z "${bad}" ]; then
    report_pass "thermal-trips-valid"
else
    info_msg "thermal-trips-valid:${bad}"
    report_fail "thermal-trips-valid"
fi

# modes
bad=""
for z in ${zones}; do
    [ -n "$(trips "${z}")" ] || continue
    m="$(cat "${z}/mode" 2>/dev/null)"
    [ -z "${m}" ] || [ "${m}" = enabled ] || bad="${bad} ${z##*/}($(cat "${z}/type")=${m})"
done
if [ -z "${bad}" ]; then
    report_pass "thermal-zones-enabled"
else
    info_msg "thermal-zones-enabled: zones with trips not enabled:${bad}"
    report_fail "thermal-zones-enabled"
fi
if [ -n "${restore_zone}" ]; then
    echo enabled > "${restore_zone}/mode"
    restore_zone=""
fi

# cooling devices and bindings
bad=""
for d in "${THERMAL}"/cooling_device*; do
    [ -d "${d}" ] || continue
    c="$(cat "${d}/cur_state" 2>/dev/null)"
    m="$(cat "${d}/max_state" 2>/dev/null)"
    if ! num "${c}" || ! num "${m}" || [ "${c}" -lt 0 ] || [ "${c}" -gt "${m}" ]; then
        bad="${bad} ${d##*/}($(cat "${d}/type") ${c}/${m})"
    fi
done
for z in ${zones}; do
    for l in "${z}"/cdev[0-9]*_trip_point; do
        [ -f "${l}" ] || continue
        t="$(cat "${l}")"
        [ -f "${z}/trip_point_${t}_type" ] || bad="${bad} ${z##*/}/${l##*/}(trip ${t})"
        [ -e "${l%_trip_point}" ] || bad="${bad} ${z##*/}/${l##*/}(no device)"
    done
done
if [ -z "${bad}" ]; then
    report_pass "thermal-cooling-valid"
else
    info_msg "thermal-cooling-valid:${bad}"
    report_fail "thermal-cooling-valid"
fi

# load response: CPU zones are those whose type names a CPU
cpuz=""
for z in ${zones}; do
    case "$(cat "${z}/type")" in
        *cpu*|*CPU*) num "$(cat "${z}/temp" 2>/dev/null)" && cpuz="${cpuz} ${z}" ;;
    esac
done
hottest() {
    local z
    local m=""
    local t
    for z in ${cpuz}; do
        t="$(cat "${z}/temp" 2>/dev/null)"
        num "${t}" || continue
        [ -z "${m}" ] || [ "${t}" -gt "${m}" ] && m="${t}"
    done
    echo "${m}"
}
if [ "${LOAD_SECONDS}" -le 0 ] || [ -z "${cpuz}" ]; then
    info_msg "thermal-load-response: ${cpuz:+load disabled}${cpuz:-no CPU zone}"
    report_skip "thermal-load-response"
else
    t0="$(hottest)"
    n="$(grep -c '^processor' /proc/cpuinfo)"
    i=0
    while [ "${i}" -lt "${n}" ]; do
        sh -c 'while :; do :; done' &
        load_pids="${load_pids} $!"
        i=$((i + 1))
    done
    peak="${t0}"
    s=0
    while [ "${s}" -lt "${LOAD_SECONDS}" ]; do
        sleep 1
        t="$(hottest)"
        [ "${t}" -gt "${peak}" ] && peak="${t}"
        s=$((s + 1))
    done
    for p in ${load_pids}; do
        kill "${p}" 2>/dev/null
        wait "${p}" 2>/dev/null
    done
    load_pids=""
    sleep 5
    info_msg "thermal-load-response: hottest of $(echo "${cpuz}" | wc -w) CPU zones: ${t0} mC idle, ${peak} mC peak over ${LOAD_SECONDS} s on ${n} CPUs, $(hottest) mC 5 s after"
    if [ $((peak - t0)) -ge "${RISE_MC}" ]; then
        add_metric "thermal-load-response" pass $((peak - t0)) mC
    else
        add_metric "thermal-load-response" fail $((peak - t0)) mC
    fi
fi

# emulated passive trip on a zone bound to a cpufreq cooling device
cand=""
for z in ${zones}; do
    [ -w "${z}/emul_temp" ] || continue
    [ "$(cat "${z}/mode" 2>/dev/null)" = enabled ] || continue
    for l in "${z}"/cdev[0-9]*_trip_point; do
        [ -f "${l}" ] || continue
        t="$(cat "${l}")"
        [ "$(cat "${z}/trip_point_${t}_type")" = passive ] || continue
        case "$(cat "${l%_trip_point}/type")" in cpufreq-*) ;; *) continue ;; esac
        cand="${z} ${t} ${l%_trip_point}"
        break 2
    done
done
if [ -z "${cand}" ]; then
    info_msg "thermal-emulated-trip: no enabled zone with a writable emul_temp and a cpufreq cooling device on a passive trip"
    report_skip "thermal-emulated-trip"
else
    set -- ${cand}
    z="$1"
    trip="$(cat "${z}/trip_point_$2_temp")"
    cap=""
    for t in $(trips "${z}"); do
        case "$(cat "${z}/trip_point_${t}_type")" in
            hot|critical)
                v="$(cat "${z}/trip_point_${t}_temp")"
                [ -z "${cap}" ] || [ "${v}" -lt "${cap}" ] && cap="${v}"
                ;;
        esac
    done
    emu=$((trip + 5000))
    [ -z "${cap}" ] || [ "${emu}" -lt $((cap - 1000)) ] || emu=$(((trip + cap) / 2))
fi
if [ -n "${cand}" ] && [ -n "${cap}" ] && [ $((trip + 1000)) -ge "${cap}" ]; then
    info_msg "thermal-emulated-trip: ${z##*/} passive trip ${trip} mC is not below its hot or critical trip ${cap} mC"
    report_skip "thermal-emulated-trip"
elif [ -n "${cand}" ]; then
    s0="$(cat "$3/cur_state")"
    emul_zone="${z}"
    echo "${emu}" > "${z}/emul_temp"
    s1="${s0}"
    i=0
    while [ "${i}" -lt 10 ]; do
        sleep 1
        s1="$(cat "$3/cur_state")"
        [ "${s1}" -gt "${s0}" ] && break
        i=$((i + 1))
    done
    echo 0 > "${z}/emul_temp"
    emul_zone=""
    info_msg "thermal-emulated-trip: ${z##*/} $(cat "${z}/type") at ${emu} mC (passive trip ${trip}): ${3##*/} $(cat "$3/type") state ${s0} -> ${s1}"
    if [ "${s1}" -gt "${s0}" ]; then
        report_pass "thermal-emulated-trip"
    else
        report_fail "thermal-emulated-trip"
    fi
fi
