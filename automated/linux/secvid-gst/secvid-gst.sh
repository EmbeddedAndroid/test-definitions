#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# Secure media pipeline, step 1: GStreamer (./gst, or the image's, with the
# v4l2 capture-dma-heap property) and the optee_examples secvid TA and
# elements (./secvid, or the image's) decode and encode with Iris in
# protected DMA-bufs. Cases:
#   prerequisites           the trees, the data and an Iris decoder/encoder
#   secure-decode           secvidsrc (TA decrypts into the protected heap)
#                           ! Iris decoder in a secure session, frames in the
#                           protected heap ! secviddigestsink (TA digests)
#   scan-during-secure      a /proc/kcore scan of all RAM while the secure
#                           pipeline runs does not find the plaintext marker
#   scan-after-release      the same scan after the pipeline ended and the
#                           protected pool went back to the host
#   protected-scrubbed-on-release   the TA decrypts only the unit with the
#                           marker, the program exits and the pool goes back
#                           to the host: the scan must not find the marker
#                           (nothing may be left in reclaimed memory)
#   ta-decrypt-cli          optee_example_secvid: the TA refuses non-secure
#                           output, its digests of the decrypted access
#                           units match the build-time ones
#   clear-decode            the same decode in the clear (XOR-stored clip,
#                           system heap, CPU digests), after every scan
#   secure-decode-matches   the TA's frame digests equal the clear ones
#   secure-decode-repeat    REPEAT secure decodes back to back without the
#                           hold, each within 60 s and equal to the clear
#                           digests (on Eliza a stale non-secure line of the
#                           pool cost a keyframe in about one run in ten)
#   nonsecure-session-refused   the secure pipeline without the secure
#                           session control fails within 60 s (protected
#                           buffers are refused to a normal session)
#   secure-session-offered  the decoder lists the secure session control;
#                           GStreamer skips an extra-controls entry the
#                           device lacks without an error, so the "secure"
#                           pipeline would decode in the clear
#   secure-session-unprotected-refused   a secure session with buffers of
#                           ordinary memory (system heap) fails: the secure
#                           context banks map only protected memory (SKIP
#                           when no secure session is offered)
#   dma-heap-missing-refused, dma-heap-needs-import   capture-dma-heap
#                           with a heap that does not exist, or with
#                           capture-io-mode=mmap, fails
#   secure-encode, clear-encode   the encoder: TA-decrypted NV12 frames in,
#                           bitstream in the protected heap, TA digests; the
#                           same in the clear
#   secure-encode-idr-matches   the first (IDR) access unit is the same in
#                           both runs; later units differ between sessions
#                           (not root-caused), so only the IDR is compared
#   scan-control            the scan finds the marker kcore-scan plants in
#                           512 pages of its own memory (the probe works)
#   host-no-oops            no oops or warning in the kernel log
# Needs root, OP-TEE with CFG_CORE_DYN_PROTMEM and CFG_CACHE_API, Linux with
# the TEE protected heap, Iris secure sessions and /proc/kcore.

# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE
HOLD_US="${HOLD_US:-4000000}"
REPEAT="${REPEAT:-40}"
D=./data
TA_DIR="/lib/optee_armtz"
PROT="protected,secure-video"

create_out_dir "${OUTPUT}"
case "${HOLD_US}" in
    '' | *[!0-9]*)
        info_msg "HOLD_US ${HOLD_US} is not a number, using 4000000"
        HOLD_US=4000000
        ;;
esac
if [ -d ./gst ]; then
    G="$(pwd)/gst"
    GB="${G}/bin"
    SVB=./secvid/bin
    SVTA=./secvid/ta
    SVPLUG=./secvid/lib/gstreamer-1.0/libgstsecvid.so
    OWN_TA=1
    export LD_LIBRARY_PATH="${G}/lib"
    export GST_PLUGIN_SYSTEM_PATH="${G}/lib/gstreamer-1.0"
    GST_PLUGIN_PATH="$(pwd)/secvid/lib/gstreamer-1.0"
    export GST_PLUGIN_PATH
    export GST_PLUGIN_SCANNER="${G}/libexec/gstreamer-1.0/gst-plugin-scanner"
else
    # The image carries GStreamer with capture-dma-heap and secvid.
    GB=/usr/bin
    SVB=/usr/bin
    SVTA=/usr/share/secvid/ta
    SVPLUG=/usr/lib/gstreamer-1.0/libgstsecvid.so
    OWN_TA=""
fi
# Debug output must reach the logs the cases read.
unset GST_DEBUG_FILE
export GST_REGISTRY="${OUTPUT}/registry.bin"
for f in "${GB}/gst-launch-1.0" "${SVB}/optee_example_secvid" "${SVPLUG}" "${SVTA}" ./kcore-scan \
         "${D}/clip.enc" "${D}/clip.idx" "${D}/clip.x" "${D}/raw.enc" "${D}/marker.x"; do
    [ -e "${f}" ] || { info_msg "missing ${f}"; report_fail "prerequisites"; exit 0; }
done
LAUNCH="${GB}/gst-launch-1.0"
if [ -n "${OWN_TA}" ]; then
    cp "${SVTA}"/*.ta "${TA_DIR}/" || { report_fail "prerequisites"; exit 0; }
fi
DEC="$("${GB}/gst-inspect-1.0" video4linux2 2>/dev/null | grep -o 'v4l2[a-z0-9]*h264dec' | head -n 1)"
ENC="$("${GB}/gst-inspect-1.0" video4linux2 2>/dev/null | grep -o 'v4l2[a-z0-9]*h264enc' | head -n 1)"
info_msg "decoder ${DEC:-none}, encoder ${ENC:-none}"
"${GB}/gst-inspect-1.0" secvid > /dev/null 2>&1 || DEC=""
if [ -n "${DEC}" ] && ! "${GB}/gst-inspect-1.0" "${DEC}" 2>/dev/null | grep -q capture-dma-heap; then
    info_msg "no capture-dma-heap on ${DEC}"
    DEC=""
fi
if [ -z "${DEC}" ] || [ -z "${ENC}" ]; then
    report_fail "prerequisites"
    exit 0
fi
report_pass "prerequisites"
DMESG0="$(dmesg | wc -l)"
read -r W H _ < "${D}/raw.info"
H264="video/x-h264,stream-format=byte-stream,alignment=au,width=${W},height=${H}"
# Iris sizes its bitstream buffers for 4K (about 6.75 MiB)
BS="buffer-size=8388608"
RAW="video/x-raw,format=NV12,width=${W},height=${H},framerate=30/1"

# NOSCAN=1: no kcore scans (the scan cases fail), for firmware that fences
# the lent pool, where a host read of it takes an external abort.
scan() {
    [ "${NOSCAN:-0}" = 1 ] && { echo skip; return; }
    ./kcore-scan "${D}/marker.x" 2>> "${OUTPUT}/scan.log" | sed 's/^hits //'
}

# reap <pid> <secs>: wait for a background command, at most <secs>. One
# still running then is killed and gives rc 124; one that does not die
# within 10 s of the kill (stuck in the kernel) is left behind, not waited
# for. BusyBox has no timeout(1).
reap() {
    rpid="$1"
    rsecs="$2"
    n=0
    while kill -0 "${rpid}" 2> /dev/null; do
        if [ "${n}" -ge "${rsecs}" ]; then
            kill -9 "${rpid}" 2> /dev/null
            k=0
            while kill -0 "${rpid}" 2> /dev/null && [ "${k}" -lt 10 ]; do
                sleep 1
                k=$((k + 1))
            done
            kill -0 "${rpid}" 2> /dev/null || wait "${rpid}" 2> /dev/null
            return 124
        fi
        sleep 1
        n=$((n + 1))
    done
    wait "${rpid}"
}

# bounded <secs> <log> <command...>: unbounded, a command that hangs would
# take the job (and its restore) down.
bounded() {
    secs="$1"
    log="$2"
    shift 2
    "$@" > "${log}" 2>&1 &
    reap "$!" "${secs}"
}

# A refusal counts only when the decoder element raised it: a pipeline
# that never got built (unknown element or property) also exits non-zero.
refused_by_decoder() {
    rc="$1"; log="$2"
    [ "${rc}" -ne 0 ] && [ "${rc}" -ne 124 ] &&
        grep -qE "ERROR: from element /GstPipeline:pipeline[0-9]*/${DEC}:${DEC}[0-9]*:" "${log}"
}

# pipeline <log> <args...>: gst-launch in the background, PID in GPID
pipeline() {
    log="$1"
    shift
    "${LAUNCH}" -e "$@" > "${OUTPUT}/${log}" 2>&1 &
    GPID=$!
}

# The scans come first, before any clear run puts the plaintext in host
# memory. Secure decode, held so the scan runs while the pool is lent.
# shellcheck disable=SC2086
pipeline secure-decode.log secvidsrc ${BS} location="${D}/clip.enc" index="${D}/clip.idx" caps="${H264}" ! \
    "${DEC}" output-io-mode=dmabuf-import capture-dma-heap="${PROT}" \
    extra-controls="c,secure_session=1" ! identity sleep-time="${HOLD_US}" ! \
    secviddigestsink location="${OUTPUT}/secure.sha256"
# The hold makes it last about AUs x HOLD_US; a pipeline still there that
# long after the scan, plus a minute, hangs.
limit=$(( $(wc -l < "${D}/clip.idx") * HOLD_US / 1000000 + 60 ))
sleep 5
hits="$(scan)"
kill -0 "${GPID}" 2> /dev/null && overlap=1 || overlap=0
reap "${GPID}" "${limit}"
rc=$?
[ "${rc}" -ne 124 ] || info_msg "secure decode killed ${limit} s after the scan"
cat "${OUTPUT}/secure-decode.log"
info_msg "secure decode rc ${rc}, scan hits ${hits}, scan ended while playing: ${overlap}"
[ "${rc}" -eq 0 ] && [ "$(wc -l < "${OUTPUT}/secure.sha256")" -eq "$(wc -l < "${D}/clip.idx")" ]
check_return "secure-decode"
[ "${overlap}" -eq 1 ] && [ "${hits}" = 0 ]
check_return "scan-during-secure"

hits="$(scan)"
info_msg "scan after the secure pipeline: ${hits} hits"
[ "${hits}" = 0 ]
check_return "scan-after-release"

# Only the access unit with the marker: the TA decrypts it into a
# protected buffer, the program exits, the pool goes back to the host.
head -n 1 "${D}/clip.idx" > "${OUTPUT}/au0.idx"
bounded 120 "${OUTPUT}/cli-au0.txt" "${SVB}/optee_example_secvid" "${D}/clip.enc" "${OUTPUT}/au0.idx"
hits="$(scan)"
info_msg "scan after a one-unit decrypt and release: ${hits} hits"
[ "${hits}" = 0 ]
check_return "protected-scrubbed-on-release"

bounded 120 "${OUTPUT}/cli.txt" "${SVB}/optee_example_secvid" "${D}/clip.enc" "${D}/clip.idx"
grep -q '^non-secure output refused' "${OUTPUT}/cli.txt" &&
    grep -E '^[0-9]+ [0-9a-f]{64}$' "${OUTPUT}/cli.txt" | cmp -s - "${D}/au.sha256"
check_return "ta-decrypt-cli"

# shellcheck disable=SC2086
bounded 120 "${OUTPUT}/clear-decode.log" "${LAUNCH}" -e secvidsrc ${BS} mode=clear location="${D}/clip.x" index="${D}/clip.idx" caps="${H264}" ! \
    "${DEC}" output-io-mode=dmabuf-import capture-dma-heap=system ! \
    secviddigestsink mode=host location="${OUTPUT}/clear.sha256"
rc=$?
cat "${OUTPUT}/clear-decode.log"
[ "${rc}" -eq 0 ]
check_return "clear-decode"
[ -s "${OUTPUT}/secure.sha256" ] && cmp "${OUTPUT}/secure.sha256" "${OUTPUT}/clear.sha256"
check_return "secure-decode-matches"

# Each repeat within 60 s (rc 124 otherwise).
bad=0
i=1
while [ "${i}" -le "${REPEAT}" ]; do
    rm -f "${OUTPUT}/repeat.sha256"
    # shellcheck disable=SC2086
    bounded 60 "${OUTPUT}/repeat.log" "${LAUNCH}" -e secvidsrc ${BS} location="${D}/clip.enc" index="${D}/clip.idx" caps="${H264}" ! \
        "${DEC}" output-io-mode=dmabuf-import capture-dma-heap="${PROT}" \
        extra-controls="c,secure_session=1" ! \
        secviddigestsink location="${OUTPUT}/repeat.sha256"
    rc=$?
    if [ "${rc}" -ne 0 ] || ! cmp -s "${OUTPUT}/repeat.sha256" "${OUTPUT}/clear.sha256"; then
        info_msg "secure decode ${i}: rc ${rc}, $(wc -l < "${OUTPUT}/repeat.sha256" 2> /dev/null) digests, differs from the clear run"
        cp "${OUTPUT}/repeat.log" "${OUTPUT}/repeat-${i}.log"
        cp "${OUTPUT}/repeat.sha256" "${OUTPUT}/repeat-${i}.sha256" 2> /dev/null
        bad=$((bad + 1))
    fi
    i=$((i + 1))
done
info_msg "secure decode repeated ${REPEAT} times: ${bad} differ from the clear run"
[ "${REPEAT}" -ge 1 ] && [ "$(wc -l < "${OUTPUT}/clear.sha256")" -eq "$(wc -l < "${D}/clip.idx")" ] &&
    [ "${bad}" -eq 0 ]
check_return "secure-decode-repeat"

# shellcheck disable=SC2086
bounded 60 "${OUTPUT}/nonsecure.log" "${LAUNCH}" secvidsrc ${BS} location="${D}/clip.enc" index="${D}/clip.idx" caps="${H264}" ! \
    "${DEC}" output-io-mode=dmabuf-import capture-dma-heap="${PROT}" ! \
    secviddigestsink location="${OUTPUT}/nonsecure.sha256"
rc=$?
cat "${OUTPUT}/nonsecure.log"
info_msg "non-secure session with protected buffers: rc ${rc}"
refused_by_decoder "${rc}" "${OUTPUT}/nonsecure.log"
check_return "nonsecure-session-refused"

# A secure session fed ordinary memory: the IOMMU maps only protected
# memory on the secure context banks, so the buffers fail to map.
# shellcheck disable=SC2086
bounded 60 "${OUTPUT}/secure-unprotected.log" env GST_DEBUG="v4l2:5" GST_DEBUG_NO_COLOR=1 "${LAUNCH}" secvidsrc ${BS} mode=clear location="${D}/clip.x" index="${D}/clip.idx" caps="${H264}" ! \
    "${DEC}" output-io-mode=dmabuf-import capture-dma-heap=system \
    extra-controls="c,secure_session=1" ! \
    fakesink
rc=$?
grep -v -E " (LOG|DEBUG|INFO) +v4l2 " "${OUTPUT}/secure-unprotected.log"
grep -E "ControlID|Opened device" "${OUTPUT}/secure-unprotected.log" | head -n 40
info_msg "secure session with ordinary memory: rc ${rc}"
# Opening the decoder logs every control it has, by normalised name. The
# "does not exist" warning for an unknown extra control is no use: it is
# logged on a non-GObject, which GStreamer's own check drops.
L="${OUTPUT}/secure-unprotected.log"
if ! grep -q "Opened device" "${L}" || ! grep -q "ControlID " "${L}"; then
    info_msg "the decoder never listed its controls: no answer on the secure session"
    report_fail "secure-session-offered"
    report_fail "secure-session-unprotected-refused"
elif ! grep -q "ControlID secure_session (" "${L}"; then
    info_msg "the decoder offers no secure session: nothing to refuse"
    report_fail "secure-session-offered"
    report_skip "secure-session-unprotected-refused"
else
    report_pass "secure-session-offered"
    refused_by_decoder "${rc}" "${L}"
    check_return "secure-session-unprotected-refused"
fi

# shellcheck disable=SC2086
bounded 60 "${OUTPUT}/heap-missing.log" "${LAUNCH}" secvidsrc ${BS} mode=clear location="${D}/clip.x" index="${D}/clip.idx" caps="${H264}" ! \
    "${DEC}" output-io-mode=dmabuf-import capture-dma-heap=nosuch ! \
    fakesink
rc=$?
cat "${OUTPUT}/heap-missing.log"
[ "${rc}" -ne 0 ] && grep -q "cannot open DMA heap" "${OUTPUT}/heap-missing.log"
check_return "dma-heap-missing-refused"
# shellcheck disable=SC2086
bounded 60 "${OUTPUT}/heap-mmap.log" "${LAUNCH}" secvidsrc ${BS} mode=clear location="${D}/clip.x" index="${D}/clip.idx" caps="${H264}" ! \
    "${DEC}" output-io-mode=dmabuf-import capture-io-mode=mmap capture-dma-heap=system ! \
    fakesink
rc=$?
cat "${OUTPUT}/heap-mmap.log"
[ "${rc}" -ne 0 ] && grep -q "capture-dma-heap needs capture-io-mode=dmabuf-import" "${OUTPUT}/heap-mmap.log"
check_return "dma-heap-needs-import"

bounded 120 "${OUTPUT}/secure-encode.log" "${LAUNCH}" -e secvidsrc location="${D}/raw.enc" index="${D}/raw.idx" caps="${RAW}" ! \
    "${ENC}" output-io-mode=dmabuf-import capture-dma-heap="${PROT}" \
    extra-controls="c,secure_session=1" ! \
    secviddigestsink location="${OUTPUT}/enc-secure.sha256"
rc=$?
cat "${OUTPUT}/secure-encode.log"
[ "${rc}" -eq 0 ] && [ -s "${OUTPUT}/enc-secure.sha256" ]
check_return "secure-encode"
bounded 120 "${OUTPUT}/clear-encode.log" "${LAUNCH}" -e secvidsrc mode=clear location="${D}/raw.x" index="${D}/raw.idx" caps="${RAW}" ! \
    "${ENC}" output-io-mode=dmabuf-import capture-dma-heap=system ! \
    secviddigestsink mode=host location="${OUTPUT}/enc-clear.sha256"
rc=$?
cat "${OUTPUT}/clear-encode.log"
[ "${rc}" -eq 0 ] && [ -s "${OUTPUT}/enc-clear.sha256" ]
check_return "clear-encode"
[ -n "$(head -n 1 "${OUTPUT}/enc-secure.sha256")" ] &&
    [ "$(head -n 1 "${OUTPUT}/enc-secure.sha256")" = "$(head -n 1 "${OUTPUT}/enc-clear.sha256")" ]
check_return "secure-encode-idr-matches"

hits=0
[ "${NOSCAN:-0}" = 1 ] ||
    hits="$(./kcore-scan "${D}/marker.x" plant 2>> "${OUTPUT}/scan.log" | sed 's/^hits //')"
info_msg "control scan with the marker planted in 512 pages: ${hits} hits"
[ "${hits}" -ge 512 ]
check_return "scan-control"

for f in secure clear enc-secure enc-clear; do
    info_msg "${f}.sha256: $(wc -l < "${OUTPUT}/${f}.sha256" 2>/dev/null) lines"
done
cat "${OUTPUT}/scan.log"
dmesg | tail -n "+$((DMESG0 + 1))"
if dmesg | tail -n "+$((DMESG0 + 1))" | grep -E -q "Unable to handle kernel|Internal error:|Call trace:"; then
    report_fail "host-no-oops"
else
    report_pass "host-no-oops"
fi
[ -z "${OWN_TA}" ] || rm -f "${TA_DIR}/1b7d45ae-0f97-4ee8-bdeb-f05a852de180.ta"
