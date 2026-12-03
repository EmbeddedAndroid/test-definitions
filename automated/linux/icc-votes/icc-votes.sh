#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# Interconnect bandwidth vote diagnostic.
#
# Until every interconnect provider in the devicetree has probed and had
# its sync_state() called, icc_sync_state() leaves each node's boot floor
# (init_avg/init_peak, INT_MAX unless the provider reads it from the
# hardware) in the aggregate: one blocked provider keeps the floors on all
# of them. A maximum vote alone does not prove that: a consumer may request
# it. So this test reports
# - nodes whose aggregate is INT_MAX/UINT_MAX or at least OUTSIZED_KBPS,
#   split into explicit consumer requests and floors (no request that big),
# - devicetree providers that never probed or never synced (state_synced),
# - for each unsynced provider, the consumers it still waits for (device
#   links not active) and why: deferred probe reason, no driver bound,
#   probe failures in the kernel log, and the consumer's own blocked
#   suppliers,
# and judges a blocked sync only on the unsynced provider + pending
# consumer chain. FORCE_SYNC=true then writes state_synced on the unsynced
# providers and repeats the vote dump and an idle power reading, for a
# before/after comparison.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE

OUTSIZED_KBPS="1000000000"
FORCE_SYNC="false"
POWER_SECONDS="60"
# Overridable for fixture tests (and MODULES, the modules directory).
SYSFS="${SYSFS:-/sys}"
DEBUGFS="${DEBUGFS:-/sys/kernel/debug}"
DT="${DT:-/sys/firmware/devicetree/base}"
DMESG="${DMESG:-dmesg}"

usage() {
    echo "Usage: $0 [-o <outsized kBps>] [-f <true|false>] [-p <power seconds>]" 1>&2
    exit 1
}

while getopts "o:f:p:h" o; do
    case "$o" in
        o) OUTSIZED_KBPS="${OPTARG}" ;;
        f) FORCE_SYNC="${OPTARG}" ;;
        p) POWER_SECONDS="${OPTARG}" ;;
        h|*) usage ;;
    esac
done

INT_MAX=2147483647
UINT_MAX=4294967295
SUMMARY="${DEBUGFS}/interconnect/interconnect_summary"
GRAPH="${DEBUGFS}/interconnect/interconnect_graph"

# votes <summary> <out>: one "node avg peak floor" line per node whose
# aggregate is a maximum or outsized; floor is 1 when the requests do not
# explain it (avg above their sum or peak above their largest peak, the
# std/qcom aggregation), i.e. the boot floor is still applied
votes() {
    awk -v big="${OUTSIZED_KBPS}" '
        function flush() {
            if (node != "" && (avg + 0 >= big + 0 || peak + 0 >= big + 0))
                print node, avg, peak, (avg + 0 > sa || peak + 0 > mp) ? 1 : 0
        }
        NR <= 2 { next }
        /^  / { sa += $3; if ($4 + 0 > mp) mp = $4 + 0; next }
        { flush(); node = $1; avg = $2; peak = $3; sa = 0; mp = 0 }
        END { flush() }' "$1" > "$2"
}

# requests <summary> <out>: "node consumer avg peak" for every request at
# a maximum or outsized
requests() {
    awk -v big="${OUTSIZED_KBPS}" '
        NR <= 2 { next }
        /^  / { if ($3 + 0 >= big + 0 || $4 + 0 >= big + 0) print node, $1, $3, $4; next }
        { node = $1 }' "$1" > "$2"
}

# tables: OUTPUT/of-map ("dt-path device") and OUTPUT/links ("supplier
# consumer status") read once
tables() {
    local d
    local n
    local l
    local base
    base="$(readlink -f "${DT}")"
    : > "${OUTPUT}/of-map"
    for d in "${SYSFS}"/bus/platform/devices/*; do
        n="$(readlink -f "${d}/of_node" 2>/dev/null)" || continue
        echo "${n#"${base}"} $(basename "${d}")" >> "${OUTPUT}/of-map"
    done
    : > "${OUTPUT}/links"
    for l in "${SYSFS}"/class/devlink/*; do
        [ -r "${l}/status" ] || continue
        echo "$(basename "$(readlink -f "${l}/supplier")") $(basename "$(readlink -f "${l}/consumer")") $(tr ' ' '_' < "${l}/status")" >> "${OUTPUT}/links"
    done
}

# dev_of <dt node path>: platform device whose of_node is that node
dev_of() {
    awk -v n="$1" '$1 == n { print $2; exit }' "${OUTPUT}/of-map"
}

# available <dt node path>: the node and all its parents are not disabled
available() {
    local p="$1"
    local s
    while [ -n "${p}" ] && [ "${p}" != "/" ]; do
        s=""
        [ ! -r "${DT}${p}/status" ] || s="$(tr -d '\0' < "${DT}${p}/status")"
        case "${s}" in
            ""|okay|ok) ;;
            *) return 1 ;;
        esac
        p="${p%/*}"
    done
    return 0
}

# dev_dir <device>: its sysfs directory on whichever bus it sits
dev_dir() {
    local d
    for d in "${SYSFS}"/bus/*/devices/"$1"; do
        [ -e "${d}" ] && { echo "${d}"; return; }
    done
}

drv_of() {
    local d
    d="$(dev_dir "$1")"
    [ -n "${d}" ] || return 0
    basename "$(readlink "${d}/driver" 2>/dev/null)" 2>/dev/null
}

# driver_for <device>: whether this kernel has a driver for any of the
# device's compatibles (SoC-specific ones usually precede the generic one
# the driver matches): a module (loaded or not), built in, or no alias
driver_for() {
    local c
    local f
    local m
    local mods="${MODULES:-/lib/modules/$(uname -r)}"
    f="$(dev_dir "$1")/of_node/compatible"
    [ -r "${f}" ] || { echo "no compatible"; return; }
    if [ ! -r "${mods}/modules.alias" ] || [ ! -r "${mods}/modules.builtin.modinfo" ]; then
        echo "$(tr '\0' ' ' < "${f}" | sed 's/ $//'): no modules.alias or modules.builtin.modinfo to look the driver up"
        return
    fi
    for c in $(tr '\0' ' ' < "${f}"); do
        m="$(grep -F "C${c}C" "${mods}/modules.alias" | head -n 1 | awk '{ print $3 }')"
        if [ -n "${m}" ]; then
            if [ -d "${SYSFS}/module/$(echo "${m}" | tr - _)" ]; then
                echo "${c}: module ${m} loaded, probe did not bind"
            else
                echo "${c}: module ${m} not loaded"
            fi
            return
        fi
        # built-in drivers' aliases: modules.builtin.modinfo (NUL separated
        # "module.alias=of:N*T*C<compatible>C*" entries) from the kernel
        m="$(tr '\0' '\n' < "${mods}/modules.builtin.modinfo" 2>/dev/null | grep -F "C${c}C" | head -n 1)"
        if [ -n "${m}" ]; then
            echo "${c}: built-in ${m%%.*}, probe did not bind"
            return
        fi
    done
    # bool drivers built in have no alias entries: absent is not proof
    echo "$(tr '\0' ' ' < "${f}" | sed 's/ $//'): no module or built-in alias (missing driver, or built in without aliases)"
}

# why <device>: one-line state of a device that has not bound
why() {
    local r
    local d
    d="$(drv_of "$1")"
    if [ -n "${d}" ]; then
        echo "bound to ${d}"
        return
    fi
    r="$(grep "^$1[[:space:]]" "${DEBUGFS}/devices_deferred" 2>/dev/null | cut -f 2- | tr -s '\t ' ' ')"
    if [ -n "${r}" ]; then
        echo "deferred: ${r}"
    elif [ -n "$(dev_dir "$1")" ]; then
        echo "no driver bound, $(driver_for "$1")"
    else
        echo "on no bus"
    fi
}

# pending <supplier>: "consumer status" for each device link from
# <supplier> that is not active
pending() {
    awk -v s="$1" '$1 == s && $3 != "active" && $3 != "not_tracked" { print $2, $3 }' "${OUTPUT}/links"
}

# blocked_by <consumer>: its own suppliers whose links are not active
blocked_by() {
    awk -v c="$1" '$2 == c && $3 != "active" && $3 != "not_tracked" { print $1 }' "${OUTPUT}/links"
}

# power_mw <seconds>: mean power of the first source found, "mW source"
power_mw() {
    local z
    local e0
    local e1
    local t0
    local t1
    local zones=""
    local ps=""
    local i=0
    local sum=0
    local r
    for z in "${SYSFS}"/class/powercap/*; do
        case "$(basename "${z}")" in
            *:*:*) continue ;;
        esac
        [ -r "${z}/energy_uj" ] && zones="${zones} ${z}"
    done
    if [ -n "${zones}" ]; then
        for z in ${zones}; do echo "${z} $(cat "${z}/energy_uj")"; done > "${OUTPUT}/energy0"
        read -r t0 _ < /proc/uptime
        sleep "$1"
        read -r t1 _ < /proc/uptime
        sum=0
        while read -r z e0; do
            e1="$(cat "${z}/energy_uj")"
            if [ -z "${e0}" ] || [ -z "${e1}" ]; then
                echo "none none"
                return
            fi
            # the counter wraps at max_energy_range_uj
            if [ "${e1}" -lt "${e0}" ]; then
                r="$(cat "${z}/max_energy_range_uj" 2> /dev/null)"
                [ -n "${r}" ] || { echo "none none"; return; }
                e1=$((e1 + r + 1))
            fi
            sum=$((sum + e1 - e0))
        done < "${OUTPUT}/energy0"
        t0="${t0%.*}${t0#*.}"
        t1="${t1%.*}${t1#*.}"
        echo "$((sum / ((t1 - t0) * 10))) powercap:$(for z in ${zones}; do basename "${z}"; done | tr '\n' '+' | sed 's/+$//')"
        return
    fi
    for z in "${SYSFS}"/class/power_supply/*; do
        if [ ! -r "${z}/voltage_now" ] || [ ! -r "${z}/current_now" ]; then
            continue
        fi
        [ "$(cat "${z}/online" 2>/dev/null)" = 1 ] || continue
        case "$(cat "${z}/type" 2>/dev/null)" in
            USB|Mains) ps="${z}"; break ;;
        esac
    done
    [ -n "${ps}" ] || { echo "none none"; return; }
    while [ "${i}" -lt "$1" ]; do
        # uV * uA / 1e9 = mW; current is negative on some battery managers
        e0="$(cat "${ps}/current_now")"
        sum=$((sum + $(cat "${ps}/voltage_now") * ${e0#-} / 1000000000))
        sleep 1
        i=$((i + 1))
    done
    echo "$((sum / $1)) power_supply:$(basename "${ps}")"
}

# dump <tag>: summary, flagged nodes and requests into OUTPUT/<tag>.*
dump() {
    cp "${SUMMARY}" "${OUTPUT}/$1.summary"
    votes "${OUTPUT}/$1.summary" "${OUTPUT}/$1.nodes"
    requests "${OUTPUT}/$1.summary" "${OUTPUT}/$1.requests"
    FLOORS="$(awk '$4 == 1' "${OUTPUT}/$1.nodes" | wc -l)"
    MAXN="$(awk -v a="${INT_MAX}" -v b="${UINT_MAX}" '$2 == a || $2 == b || $3 == a || $3 == b' "${OUTPUT}/$1.nodes" | wc -l)"
    REQS="$(wc -l < "${OUTPUT}/$1.requests")"
    info_msg "$1: $(($(wc -l < "${OUTPUT}/$1.summary") - 2)) summary lines, ${MAXN} nodes at INT_MAX/UINT_MAX, $(wc -l < "${OUTPUT}/$1.nodes") at or above ${OUTSIZED_KBPS} kBps, ${FLOORS} of them above what their requests add up to (boot floor), ${REQS} requests that big"
    while read -r n a p m; do
        info_msg "$1: node ${n} avg ${a} peak ${p}$([ "${m}" = 1 ] && echo ', boot floor')"
    done < "${OUTPUT}/$1.nodes"
    while read -r n c a p; do
        info_msg "$1: request ${c} on ${n} avg ${a} peak ${p}"
    done < "${OUTPUT}/$1.requests"
}

case "${POWER_SECONDS}" in
    ''|*[!0-9]*|0) usage ;;
esac

! check_root && error_msg "Please run this script as root."
create_out_dir "${OUTPUT}"
if [ ! -d "${DEBUGFS}/interconnect" ] && [ "${DEBUGFS}" = /sys/kernel/debug ]; then
    grep -q " /sys/kernel/debug debugfs " /proc/mounts || mount -t debugfs none /sys/kernel/debug
fi
if [ ! -r "${SUMMARY}" ]; then
    info_msg "no ${SUMMARY} (CONFIG_INTERCONNECT or debugfs missing)"
    report_skip "icc-summary"
    exit 0
fi
report_pass "icc-summary"
dump before
tables

# Providers: the devicetree count icc_sync_state() waits for, against the
# registered providers (interconnect_graph cluster labels) and state_synced.
find "${DT}/" -name '#interconnect-cells' 2>/dev/null | sed "s|^${DT}/*|/|; s|/#interconnect-cells$||" | sort > "${OUTPUT}/dt-providers"
registered="$(sed -n 's/^[[:space:]]*label = "\(.*\)"$/\1/p' "${GRAPH}" 2>/dev/null | sort -u)"
: > "${OUTPUT}/unsynced"
dtcount=0
blocked=0
while read -r node; do
    available "${node}" || continue
    # of_count_icc_providers() skips the IPA virtual providers
    case "$(tr '\0' ' ' < "${DT}${node}/compatible" 2>/dev/null)" in
        *-ipa-virt*) continue ;;
    esac
    dtcount=$((dtcount + 1))
    dev="$(dev_of "${node}")"
    if [ -z "${dev}" ]; then
        info_msg "provider ${node}: no device created"
        blocked=$((blocked + 1))
        continue
    fi
    reg=no
    echo "${registered}" | grep -qx "${dev}" && reg=yes
    synced="$(cat "${SYSFS}/bus/platform/devices/${dev}/state_synced" 2>/dev/null || echo none)"
    info_msg "provider ${dev} (${node}): driver $(drv_of "${dev}" || true), registered ${reg}, state_synced ${synced}"
    case "${synced}" in
        1) ;;
        0) echo "${dev}" >> "${OUTPUT}/unsynced"; blocked=$((blocked + 1)) ;;
        *)
            if [ -z "$(drv_of "${dev}")" ]; then
                info_msg "provider ${dev}: $(why "${dev}")"
            else
                info_msg "provider ${dev}: driver has no sync_state(), icc_sync_state() never counts it"
            fi
            blocked=$((blocked + 1))
            ;;
    esac
done < "${OUTPUT}/dt-providers"
info_msg "${dtcount} devicetree providers, $(echo "${registered}" | grep -c .) registered, ${blocked} not synced"

# Chains: every unsynced provider and the consumers it waits for.
chains=0
unexplained=0
logged=""
while read -r dev; do
    pending "${dev}" > "${OUTPUT}/pending-${dev}"
    if [ ! -s "${OUTPUT}/pending-${dev}" ]; then
        info_msg "chain ${dev}: unsynced with no pending consumer link"
        unexplained=$((unexplained + 1))
        continue
    fi
    while read -r c st; do
        chains=$((chains + 1))
        info_msg "chain ${dev} <- ${c} (link ${st}): $(why "${c}")"
        # a bound supplier's link is only inactive because ${c} is not
        # bound: name the suppliers that are themselves missing
        for s in $(blocked_by "${c}"); do
            [ -z "$(drv_of "${s}")" ] || continue
            info_msg "chain ${dev} <- ${c} <- ${s}: $(why "${s}")"
        done
        # each consumer's log lines once, however many providers wait on it
        case " ${logged} " in
            *" ${c} "*) continue ;;
        esac
        logged="${logged} ${c}"
        ${DMESG} 2>/dev/null | grep -F "${c}" | grep -i -E "fail|error|defer|timeout|not found" | tail -n 5 | sed "s|^|INFO: chain ${c} log: |"
        # a bound supplier can still fail the consumer's probe (a PHY whose
        # power on fails): its errors too
        awk -v c="${c}" '$2 == c { print $1 }' "${OUTPUT}/links" | while read -r s; do
            ${DMESG} 2>/dev/null | grep -F "${s}" | grep -i -E "fail|error|not available" | tail -n 3 | sed "s|^|INFO: chain ${c} supplier ${s} log: |"
        done
    done < "${OUTPUT}/pending-${dev}"
done < "${OUTPUT}/unsynced"

# Every other device still waiting for sync_state, for context.
for f in "${SYSFS}"/bus/*/devices/*/state_synced; do
    [ "$(cat "${f}" 2>/dev/null)" = 0 ] || continue
    d="$(basename "$(dirname "${f}")")"
    grep -qx "${d}" "${OUTPUT}/unsynced" || info_msg "also unsynced: ${d} ($(drv_of "${d}"))"
done
${DMESG} 2>/dev/null | grep -E "sync_state\(\) pending due to|probe with driver .* failed|probe of .* failed with error" | sed 's/^/INFO: log: /'
ndef="$(grep -c . "${DEBUGFS}/devices_deferred" 2>/dev/null)"
[ -n "${ndef}" ] || ndef=0
sed 's/^/INFO: deferred: /' "${DEBUGFS}/devices_deferred" 2>/dev/null

if [ "${blocked}" -eq 0 ]; then
    report_pass "icc-providers-synced"
else
    add_metric "icc-providers-synced" "fail" "${blocked}" "providers"
fi
if [ "${chains}" -eq 0 ] && [ "${unexplained}" -eq 0 ]; then
    report_pass "icc-sync-chain"
else
    # an unsynced provider without a device link to follow counts too
    add_metric "icc-sync-chain" "fail" "$((chains + unexplained))" "pending-consumers"
fi
if [ "${FLOORS}" -eq 0 ]; then
    report_pass "icc-boot-floor"
else
    add_metric "icc-boot-floor" "fail" "${FLOORS}" "nodes"
fi
if [ "${REQS}" -eq 0 ]; then
    report_pass "icc-max-requests"
else
    add_metric "icc-max-requests" "fail" "${REQS}" "requests"
fi
# informative: deferred devices are often unrelated to interconnect; the
# ones that block a provider are named in the chains
add_metric "devices-deferred" "pass" "${ndef}" "devices"

if [ "${blocked}" -eq 0 ] && [ "${FLOORS}" -eq 0 ] && [ "${REQS}" -eq 0 ]; then
    verdict=clean
elif [ "${chains}" -gt 0 ] && [ "${FLOORS}" -gt 0 ]; then
    verdict=sync-blocked
elif [ "${blocked}" -gt 0 ]; then
    verdict=unsynced
elif [ "${REQS}" -gt 0 ]; then
    verdict=max-request
else
    verdict=unexplained
fi
info_msg "verdict ${verdict}: ${blocked} providers not synced, ${chains} pending consumers, ${FLOORS} floor nodes, ${REQS} outsized requests"

case "${FORCE_SYNC}" in
    true|True) ;;
    *) exit 0 ;;
esac
if [ ! -s "${OUTPUT}/unsynced" ]; then
    info_msg "force-sync: nothing to force"
    report_skip "icc-force-sync"
    exit 0
fi
pw="$(power_mw "${POWER_SECONDS}")"
info_msg "force-sync: idle power before ${pw% *} mW (${pw#* }, ${POWER_SECONDS} s)"
[ "${pw% *}" = none ] || add_metric "idle-power-before" "pass" "${pw% *}" "mW"
while read -r dev; do
    # the store compares against "1" exactly: echo's newline is EINVAL
    if printf 1 > "${SYSFS}/bus/platform/devices/${dev}/state_synced"; then
        info_msg "force-sync: ${dev} state_synced $(cat "${SYSFS}/bus/platform/devices/${dev}/state_synced")"
    else
        info_msg "force-sync: ${dev} refused"
    fi
done < "${OUTPUT}/unsynced"
sleep 2
before="${FLOORS}"
dump after
pw2="$(power_mw "${POWER_SECONDS}")"
info_msg "force-sync: idle power after ${pw2% *} mW (${pw2#* }, ${POWER_SECONDS} s)"
[ "${pw2% *}" = none ] || add_metric "idle-power-after" "pass" "${pw2% *}" "mW"
info_msg "force-sync: floor nodes ${before} -> ${FLOORS}"
add_metric "icc-force-sync" "$([ "${FLOORS}" -eq 0 ] && echo pass || echo fail)" "${FLOORS}" "nodes"
exit 0
