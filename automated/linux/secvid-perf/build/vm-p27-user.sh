#!/bin/bash
# vm-p27-user.sh <td tar> <user FP> <gst tar> <secvid tar>: runs ON the arm64
# CIL lease. Completes the secvid-gst test definition in <td tar>: the
# GStreamer tree (tools/vm-p27-gst.sh) as secvid-gst/gst, the optee_examples
# secvid tree (tools/vm-p27-secvid.sh) as secvid-gst/secvid, kcore-scan
# (static, Arm GNU 14.3) and the data of gen-secvid-data.py (ffmpeg of the
# build container, packed with the example's secvid_pack.py). Inputs to
# /monza/evk/out/<user FP>/sources.txt.
set -euo pipefail
T=${1:?td tar} UFP=${2:?user FP} GT=${3:?gst tar} ST=${4:?secvid tar}
O=/monza/evk/out/$UFP W=/monza/evk/wt/p27user-$UFP
TC=/monza/qb-local/toolchains/aarch64/bin/aarch64-none-linux-gnu-
P=automated/linux/secvid-gst
[ ! -e "$O" ] || { echo "$O exists: fingerprints are never reused" >&2; exit 1; }
mkdir -p "$O" "$W"
tar -C "$W" -xf "$T" $P
mkdir -p "$W/$P/gst" "$W/$P/secvid"
tar -C "$W/$P/gst" --strip-components=2 -xf "$GT" opt/gst
tar -C "$W/$P/secvid" --strip-components=2 -xf "$ST" opt/secvid
{
	echo "td $(sha256sum < "$T" | cut -c1-16) $T"
	echo "gst $(sha256sum < "$GT" | cut -c1-16) $GT"
	echo "secvid $(sha256sum < "$ST" | cut -c1-16) $ST"
	sed 's/^/secvid: /' "$W/$P/secvid/SOURCES"
	echo "toolchain $(${TC}gcc --version | head -1)"
} > "$O/sources.txt"
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v /monza:/monza monza-build:2 bash -euo pipefail -c "
cd $W/$P
${TC}gcc -static -O2 -Wall -Wextra -Werror -o kcore-scan kcore-scan.c
python3 -I gen-secvid-data.py data ffmpeg secvid/scripts/secvid_pack.py
echo ffmpeg \$(ffmpeg -version | head -1) > $O/ffmpeg.version
"
cat "$O/ffmpeg.version" >> "$O/sources.txt"
cd "$W"
tar -rf "$T" $P/gst $P/secvid $P/kcore-scan $P/data
sha256sum $P/kcore-scan $P/data/* $P/secvid/bin/* $P/secvid/ta/* > "$O/SHA256SUMS"
rm -rf "$W"
tar -tf "$T" | grep -c "secvid-gst/"
echo USER-DONE
