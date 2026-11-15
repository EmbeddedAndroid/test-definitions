#!/bin/bash
# vm-p34-user.sh <td tar> <user FP> <linux ref>: runs ON the arm64 CIL
# lease (linux ref: the kernel whose uapi linux/dma-heap.h protmem-cycle is
# built against, from /monza/evk/linux.git). Adds the
# secvid-perf clips (gen-secvid-perf.py, ffmpeg of monza-build:2, packed
# with secvid-gst/secvid/scripts/secvid_pack.py from the same tar) to
# <td tar> as automated/linux/secvid-perf/data, and protmem-cycle (static,
# Arm GNU 14.3, from ../tee-protmem/protmem-cycle.c) next to it. Inputs to
# /monza/evk/out/<user FP>/sources.txt.
set -euo pipefail
T=${1:?td tar} UFP=${2:?user FP} REF=${3:?linux ref}
O=/monza/evk/out/$UFP W=/monza/evk/wt/p34user-$UFP
P=automated/linux/secvid-perf
[ ! -e "$O" ] || { echo "$O exists: fingerprints are never reused" >&2; exit 1; }
mkdir -p "$O" "$W"
tar -C "$W" -xf "$T" $P automated/linux/secvid-gst/secvid/scripts/secvid_pack.py automated/linux/tee-protmem/protmem-cycle.c
echo "td $(sha256sum < "$T" | cut -c1-16) $T" > "$O/sources.txt"
mkdir -p "$W/inc/linux"
git -C /monza/evk/linux.git show "$REF:include/uapi/linux/dma-heap.h" > "$W/inc/linux/dma-heap.h"
echo "uapi-linux $(git -C /monza/evk/linux.git rev-parse "$REF") $REF" >> "$O/sources.txt"
INC=$W/inc
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v /monza:/monza monza-build:2 bash -euo pipefail -c "
cd $W/$P
/monza/qb-local/toolchains/aarch64/bin/aarch64-none-linux-gnu-gcc -static -O2 -Wall -Wextra -Werror -I$INC -o protmem-cycle ../tee-protmem/protmem-cycle.c
python3 -I gen-secvid-perf.py data ffmpeg ../secvid-gst/secvid/scripts/secvid_pack.py
echo ffmpeg \$(ffmpeg -version | head -1) > $O/ffmpeg.version
"
cat "$O/ffmpeg.version" >> "$O/sources.txt"
cd "$W"
tar -rf "$T" $P/data $P/protmem-cycle
sha256sum $P/data/* $P/protmem-cycle > "$O/SHA256SUMS"
du -sh $P/data | sed 's/^/data /' >> "$O/sources.txt"
rm -rf "$W"
echo USER-DONE
