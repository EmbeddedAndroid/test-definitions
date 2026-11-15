#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# Secure video performance (secvid-gst is the functional and security
# test; this one only measures). Uses the secvid-gst trees (../secvid-gst/
# gst, secvid) and the clips of gen-secvid-perf.py (./data): H.264 1080p
# and 4K, 600 frames each, played LOOPS times (default 3: 1800 frames, so
# the steady window at 4K is about 10 s), and 4 raw NV12 frames per size
# that secvidsrc plays 150 times for the encoder. Every pipeline runs without a
# hold into fakesink sync=false, secure (the TA decrypts into the TEE
# protected heap, Iris in a secure session, protected frames) and clear
# (system heap) on the same boot. Per pipeline, from per-buffer GStreamer
# debug lines (this GStreamer is built without the core tracers);
# protmem-cycle (built with the clips) times the lend/reclaim:
#   <name>-fps       frames per second at the sink after the first SKIP
#   <name>-inout-p50, <name>-inout-p99   time from a frame entering the
#                    v4l2 codec element to its output (us); includes the
#                    time queued in the codec, so not the decode time
#   <name>-cpu       CPU busy over the whole run, % of all cores; the
#                    busiest core is <name>-cpu-max (per core logged)
#   <name>-pools     lends of the protected pool seen during the run
#                    (CmaFree dropping by 3/4 of POOL_KIB between two 20 Hz
#                    samples; a lower bound)
# Each pipeline must finish within 300 s and deliver every frame, or it
# fails. The per-buffer debug logging costs time: dec-4k-<mode>-nodebug-fps
# repeats the 4K decode without it (frames / wall time of the run).
# Pipelines: dec-<size>-<mode> (decode), enc-<size>-<mode> (encode),
# src-<size>-<mode> and srcraw-<size>-<mode> (secvidsrc alone on the
# decoder's and the encoder's input: per-unit decrypt or restore and
# buffer allocation). Also lend-reclaim-ms (one lend and reclaim of a pool,
# mean of 10) and, as pass/fail cases: dec-4k-secure-60fps (sustained
# secure 4K decode, all frames, at least 66 fps: 10 % headroom over 60) and
# dec-4k-secure-within-10pct (secure at least 90 % of clear). A pipeline
# that fails (for example a protected allocation the pool cannot hold) is
# reported fail with its log.
# shellcheck disable=SC1091
. ../../lib/sh-test-lib
OUTPUT="$(pwd)/output"
RESULT_FILE="${OUTPUT}/result.txt"
export RESULT_FILE
SKIP="${SKIP:-60}"
LOOPS="${LOOPS:-3}"
D=./data
S=../secvid-gst
PROT="protected,secure-video"
create_out_dir "${OUTPUT}"

for f in "${S}/gst/bin/gst-launch-1.0" "${S}/secvid/lib/gstreamer-1.0/libgstsecvid.so" \
         "${D}/dec-1080p.enc" "${D}/dec-4k.enc" "${D}/enc-1080p.enc" "${D}/enc-4k.enc"; do
    [ -e "${f}" ] || { info_msg "missing ${f}"; report_fail "prerequisites"; exit 0; }
done
[ -x ./protmem-cycle ] || { info_msg "missing ./protmem-cycle"; report_fail "prerequisites"; exit 0; }
G="$(cd "${S}/gst" && pwd)"
export LD_LIBRARY_PATH="${G}/lib"
export GST_PLUGIN_SYSTEM_PATH="${G}/lib/gstreamer-1.0"
GST_PLUGIN_PATH="$(cd "${S}/secvid/lib/gstreamer-1.0" && pwd)"
export GST_PLUGIN_PATH
export GST_REGISTRY="${OUTPUT}/registry.bin"
export GST_PLUGIN_SCANNER="${G}/libexec/gstreamer-1.0/gst-plugin-scanner"
export GST_DEBUG_NO_COLOR=1
LAUNCH="${G}/bin/gst-launch-1.0"
cp "${S}"/secvid/ta/*.ta /lib/optee_armtz/
DEC="$("${G}/bin/gst-inspect-1.0" video4linux2 2>/dev/null | grep -o 'v4l2[a-z0-9]*h264dec' | head -n 1)"
ENC="$("${G}/bin/gst-inspect-1.0" video4linux2 2>/dev/null | grep -o 'v4l2[a-z0-9]*h264enc' | head -n 1)"
H265="$("${G}/bin/gst-inspect-1.0" video4linux2 2>/dev/null | grep -o 'v4l2[a-z0-9]*h265dec' | head -n 1)"
info_msg "decoder ${DEC:-none}, encoder ${ENC:-none}, h265 decoder ${H265:-none} (HEVC is not measured: secvid_pack.py splits H.264 only)"
"${G}/bin/gst-inspect-1.0" fakesink > /dev/null 2>&1 || DEC=""
if [ -z "${DEC}" ] || [ -z "${ENC}" ]; then
    report_fail "prerequisites"
    exit 0
fi
report_pass "prerequisites"
info_msg "cores $(grep -c ^processor /proc/cpuinfo), cmdline $(cat /proc/cmdline)"
for p in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -e "${p}" ] && info_msg "${p##*/} cpus $(cat "${p}/related_cpus") gov $(cat "${p}/scaling_governor") max $(cat "${p}/scaling_max_freq")"
done

cma() { sed -n 's/^CmaFree: *\([0-9]*\) kB$/\1/p' /proc/meminfo; }
# Centiseconds since boot.
now_cs() { sed 's/^\([0-9]*\)\.\([0-9][0-9]\).*/\1\2/' /proc/uptime; }
# busy and total jiffies of every cpu line, "cpu busy total" per line
cpustat() {
    while read -r c u n s i w q sq st _; do
        case "${c}" in cpu*) echo "${c} $((u + n + s + q + sq + st)) $((u + n + s + i + w + q + sq + st))" ;; esac
    done < /proc/stat
}
POOL_KIB="${POOL_KIB:-131072}"

# bounded <secs> <log> <cmd...>: run cmd, kill it after secs (rc 124).
# BusyBox has no timeout(1).
bounded() {
    secs="$1"; log="$2"; shift 2
    "$@" > "${log}" 2>&1 &
    bpid=$!
    k=0
    while kill -0 "${bpid}" 2> /dev/null; do
        if [ "${k}" -ge "${secs}" ]; then
            kill -9 "${bpid}"
            wait "${bpid}"
            return 124
        fi
        sleep 1
        k=$((k + 1))
    done
    wait "${bpid}"
}

# fps1 <fps x10>: one decimal
fps1() { echo "$(($1 / 10)).$(($1 % 10))"; }

# ns <file>: the GStreamer debug timestamps (h:mm:ss.nnnnnnnnn, first
# field) of the lines on stdin, in ns
ns() {
    sed -n 's/^\([0-9]*\):\([0-9][0-9]\):\([0-9][0-9]\)\.\([0-9]\{9\}\) .*/\1 \2 \3 \4/p' |
        while read -r h m sec f; do
            echo $(( ((h * 60 + ${m#0}) * 60 + ${sec#0}) * 1000000000 + $(echo "${f}" | sed 's/^0*//;s/^$/0/') ))
        done
}

# measure <name> <frames> <pipeline...>: run the pipeline with per-buffer debug
# lines (basesink "rendering object" for the arrival at the sink, the v4l2
# codec's "Handling frame N" / "Got buffer for frame number N" for its
# latency) and report the metrics above.
measure() {
    name="$1"; want="$2"; shift 2
    t="${OUTPUT}/${name}"
    cpustat > "${t}.cpu0"
    : > "${t}.cma"
    ( while :; do cma >> "${t}.cma"; sleep 0.05; done ) &
    sp=$!
    # shellcheck disable=SC2086
    bounded 300 "${t}.log" env GST_DEBUG_FILE="${t}.dbg" \
        GST_DEBUG="basesink:5,v4l2videodec:6,v4l2videoenc:6,v4l2dmaheappool:6,v4l2bufferpool:2,v4l2allocator:2" \
        "${LAUNCH}" -e "$@"
    rc=$?
    kill "${sp}" 2> /dev/null
    wait "${sp}" 2> /dev/null
    cpustat > "${t}.cpu1"
    grep 'rendering object' "${t}.dbg" | ns > "${t}.sink"
    n=$(wc -l < "${t}.sink")
    if [ "${rc}" -ne 0 ] || [ "${n}" -ne "${want}" ]; then
        info_msg "${name}: rc ${rc}, ${n} of ${want} buffers at the sink"
        tail -n 20 "${t}.log"
        grep -E ' (WARN|ERROR) ' "${t}.dbg" | tail -n 30 | cut -c1-240
        report_fail "${name}"
        eval "FPS_$(echo "${name}" | tr '-' '_')=0"
        return
    fi
    ts0=$(sed -n "$((SKIP + 1))p" "${t}.sink")
    ts1=$(tail -n 1 "${t}.sink")
    fps10=$(( (n - SKIP - 1) * 10000000000 / (ts1 - ts0) ))
    # codec latency per frame number: out time - in time
    grep -o '^[0-9:.]* .*Handling frame [0-9]*' "${t}.dbg" | sed 's/^\([^ ]*\) .*Handling frame \([0-9]*\)/\2 \1/' > "${t}.in"
    grep -o '^[0-9:.]* .*Got buffer for frame number [0-9]*' "${t}.dbg" | sed 's/^\([^ ]*\) .*frame number \([0-9]*\)/\2 \1/' > "${t}.out"
    : > "${t}.lat"
    while read -r f tin; do
        tout=$(grep -m 1 "^${f} " "${t}.out" | cut -d' ' -f2)
        [ -n "${tout}" ] || continue
        a=$(echo "${tin}" | ns_one); b=$(echo "${tout}" | ns_one)
        echo $((b - a)) >> "${t}.lat"
    done < "${t}.in"
    nl=$(wc -l < "${t}.lat")
    if [ "${nl}" -gt 0 ]; then
        p50=$(sort -n "${t}.lat" | sed -n "$(( (nl + 1) / 2 ))p")
        p99=$(sort -n "${t}.lat" | sed -n "$(( (nl * 99 + 99) / 100 ))p")
    else
        p50=0 p99=0
    fi
    cmax=0
    pools=0 prev=
    while read -r c; do
        [ -n "${prev}" ] && [ $((prev - c)) -ge $((POOL_KIB * 3 / 4)) ] && pools=$((pools + 1))
        prev="${c}"
    done < "${t}.cma"
    busy=0 tot=0 per=""
    while read -r c b0 t0; do
        l=$(grep "^${c} " "${t}.cpu1")
        b1=$(echo "${l}" | cut -d' ' -f2); t1=$(echo "${l}" | cut -d' ' -f3)
        if [ "${c}" = cpu ]; then busy=$((b1 - b0)); tot=$((t1 - t0))
        else
            u=$(( (b1 - b0) * 100 / (t1 - t0 + 1) ))
            per="${per} ${c}:${u}"
            [ "${u}" -gt "${cmax}" ] && cmax="${u}"
        fi
    done < "${t}.cpu0"
    info_msg "${name}: ${n} buffers, $(fps1 "${fps10}") fps after ${SKIP}, in-out (${nl} frames) p50 $((p50 / 1000)) us p99 $((p99 / 1000)) us, cpu $((busy * 100 / (tot + 1)))% max core ${cmax}% (${per# }), pools ${pools}"
    add_metric "${name}-fps" pass "$(fps1 "${fps10}")" "fps"
    [ "${nl}" -gt 0 ] && add_metric "${name}-inout-p50" pass "$((p50 / 1000))" "us"
    [ "${nl}" -gt 0 ] && add_metric "${name}-inout-p99" pass "$((p99 / 1000))" "us"
    add_metric "${name}-cpu" pass "$((busy * 100 / (tot + 1)))" "%"
    add_metric "${name}-cpu-max" pass "${cmax}" "%"
    add_metric "${name}-pools" pass "${pools}" "lends"
    eval "FPS_$(echo "${name}" | tr '-' '_')=${fps10}"
}
# ns_one: one h:mm:ss.nnnnnnnnn on stdin, in ns
ns_one() { sed 's/$/ x/' | ns; }

# One lend and reclaim of a whole pool (nothing else protected alive).
PC=./protmem-cycle
c0=$(cma); t0=$(now_cs)
i=0
bad=0
while [ "${i}" -lt 10 ]; do "${PC}" 1048576 > /dev/null 2>&1 || bad=$((bad + 1)); i=$((i + 1)); done
t1=$(now_cs)
info_msg "10 lend/reclaim cycles of a ${POOL_KIB} KiB pool: $(( (t1 - t0) * 10 )) ms, ${bad} failed, CmaFree ${c0} kB"
if [ "${bad}" -eq 0 ]; then add_metric "lend-reclaim-ms" pass "$(( t1 - t0 ))" "ms"; else report_fail "lend-reclaim-ms"; fi

for sz in 1080p 4k; do
    # Heights are not 32-aligned, so the encoder's planes do not line up with
    # the frames: the pictures are wrong but the throughput is the same.
    case "${sz}" in 1080p) W=1920 H=1080 RB=4194304 ;; 4k) W=3840 H=2160 RB=16777216 ;; esac
    H264="video/x-h264,stream-format=byte-stream,alignment=au,width=${W},height=${H}"
    RAW="video/x-raw,format=NV12,width=${W},height=${H},framerate=60/1"
    BS="buffer-size=8388608"
    # shellcheck disable=SC2086
    measure "src-${sz}-secure" "$((600 * LOOPS))" secvidsrc ${BS} loops="${LOOPS}" location="${D}/dec-${sz}.enc" index="${D}/dec-${sz}.idx" caps="${H264}" ! fakesink sync=false
    # shellcheck disable=SC2086
    measure "src-${sz}-clear" "$((600 * LOOPS))" secvidsrc ${BS} loops="${LOOPS}" mode=clear location="${D}/dec-${sz}.x" index="${D}/dec-${sz}.idx" caps="${H264}" ! fakesink sync=false
    # shellcheck disable=SC2086
    measure "dec-${sz}-secure" "$((600 * LOOPS))" secvidsrc ${BS} loops="${LOOPS}" location="${D}/dec-${sz}.enc" index="${D}/dec-${sz}.idx" caps="${H264}" ! \
        "${DEC}" output-io-mode=dmabuf-import capture-dma-heap="${PROT}" extra-controls="c,secure_session=1" ! fakesink sync=false
    # shellcheck disable=SC2086
    measure "dec-${sz}-clear" "$((600 * LOOPS))" secvidsrc ${BS} loops="${LOOPS}" mode=clear location="${D}/dec-${sz}.x" index="${D}/dec-${sz}.idx" caps="${H264}" ! \
        "${DEC}" output-io-mode=dmabuf-import capture-dma-heap=system ! fakesink sync=false
    measure "enc-${sz}-secure" 600 secvidsrc loops=150 buffer-size="${RB}" location="${D}/enc-${sz}.enc" index="${D}/enc-${sz}.idx" caps="${RAW}" ! \
        "${ENC}" output-io-mode=dmabuf-import capture-dma-heap="${PROT}" extra-controls="c,secure_session=1" ! fakesink sync=false
    measure "enc-${sz}-clear" 600 secvidsrc loops=150 buffer-size="${RB}" mode=clear location="${D}/enc-${sz}.x" index="${D}/enc-${sz}.idx" caps="${RAW}" ! \
        "${ENC}" output-io-mode=dmabuf-import capture-dma-heap=system ! fakesink sync=false
    measure "srcraw-${sz}-secure" 600 secvidsrc loops=150 buffer-size="${RB}" location="${D}/enc-${sz}.enc" index="${D}/enc-${sz}.idx" caps="${RAW}" ! fakesink sync=false
    measure "srcraw-${sz}-clear" 600 secvidsrc loops=150 buffer-size="${RB}" mode=clear location="${D}/enc-${sz}.x" index="${D}/enc-${sz}.idx" caps="${RAW}" ! fakesink sync=false
done

# The 4K decode again without the debug lines: frames / wall time of the
# run, startup included (a lower bound of the steady rate).
H264="video/x-h264,stream-format=byte-stream,alignment=au,width=3840,height=2160"
for mode in secure clear; do
    if [ "${mode}" = secure ]; then
        set -- secvidsrc buffer-size=8388608 loops="${LOOPS}" location="${D}/dec-4k.enc" index="${D}/dec-4k.idx" caps="${H264}" ! \
            "${DEC}" output-io-mode=dmabuf-import capture-dma-heap="${PROT}" extra-controls="c,secure_session=1" ! fakesink sync=false
    else
        set -- secvidsrc buffer-size=8388608 loops="${LOOPS}" mode=clear location="${D}/dec-4k.x" index="${D}/dec-4k.idx" caps="${H264}" ! \
            "${DEC}" output-io-mode=dmabuf-import capture-dma-heap=system ! fakesink sync=false
    fi
    bounded 300 "${OUTPUT}/dec-4k-${mode}-nodebug.log" "${LAUNCH}" -e "$@"
    rc=$?
    e=$(sed -n 's/^Execution ended after \([0-9]*\):\([0-9][0-9]\):\([0-9][0-9]\)\.\([0-9][0-9][0-9]\).*/\1 \2 \3 \4/p' "${OUTPUT}/dec-4k-${mode}-nodebug.log")
    set -- ${e}
    if [ "${rc}" -eq 0 ] && [ $# -eq 4 ]; then
        ms=$(( (($1 * 60 + ${2#0}) * 60 + ${3#0}) * 1000 + $(echo "$4" | sed 's/^0*//;s/^$/0/') ))
        f10=$(( 600 * LOOPS * 10000 / ms ))
        info_msg "dec-4k-${mode}-nodebug: $((600 * LOOPS)) frames in ${ms} ms, $(fps1 "${f10}") fps"
        add_metric "dec-4k-${mode}-nodebug-fps" pass "$(fps1 "${f10}")" "fps"
    else
        info_msg "dec-4k-${mode}-nodebug: rc ${rc}"
        report_fail "dec-4k-${mode}-nodebug-fps"
    fi
done

info_msg "4K decode: secure $(fps1 "${FPS_dec_4k_secure}") fps, clear $(fps1 "${FPS_dec_4k_clear}") fps"
[ "${FPS_dec_4k_secure}" -ge 660 ]
check_return "dec-4k-secure-60fps"
[ "${FPS_dec_4k_clear}" -gt 0 ] && [ $((FPS_dec_4k_secure * 10)) -ge $((FPS_dec_4k_clear * 9)) ]
check_return "dec-4k-secure-within-10pct"
rm -f /lib/optee_armtz/1b7d45ae-0f97-4ee8-bdeb-f05a852de180.ta
