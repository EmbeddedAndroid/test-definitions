#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# gen-secvid-data.py <out dir> <ffmpeg> <secvid_pack.py>: build-time input
# of secvid-gst. A 512x256 H.264 clip (testsrc, baseline, 30 frames,
# access unit delimiters) and 8 raw NV12 frames (testsrc2), packed with the
# optee_examples secvid script (clip.enc/.idx/.x, raw.enc/.idx/.x), the
# SHA-256 of each plaintext access unit (au.sha256, "<n> <hex>", as
# optee_example_secvid prints them) and marker.x: 32 bytes from the middle
# of the largest access unit (entropy-coded slice data), XORed with 0xa5,
# for the kcore scans. The plaintext itself is not kept. 512x256 has no
# NV12 padding in the codec's layout (width multiple of 128, height of 32).
import hashlib
import os
import subprocess
import sys

out, ffmpeg, pack = sys.argv[1], sys.argv[2], sys.argv[3]
w, h, n, nraw = 512, 256, 30, 8
os.makedirs(out, exist_ok=True)


def ff(*args):
    return subprocess.run([ffmpeg, "-loglevel", "error", "-f", "lavfi", *args, "-"],
                          stdout=subprocess.PIPE, check=True).stdout


clip = ff("-i", "testsrc=size=%dx%d:rate=30" % (w, h), "-frames:v", str(n), "-pix_fmt", "yuv420p",
          "-c:v", "libx264", "-profile:v", "baseline", "-bf", "0", "-g", "15",
          "-bsf:v", "h264_metadata=aud=insert", "-f", "h264")
raw = ff("-i", "testsrc2=size=%dx%d:rate=30" % (w, h), "-frames:v", str(nraw), "-pix_fmt", "nv12",
         "-f", "rawvideo")
tmp_clip = os.path.join(out, "clip.h264.tmp")
tmp_raw = os.path.join(out, "raw.nv12.tmp")
open(tmp_clip, "wb").write(clip)
open(tmp_raw, "wb").write(raw)
subprocess.run([sys.executable, "-I", pack, "h264", tmp_clip, os.path.join(out, "clip")], check=True)
subprocess.run([sys.executable, "-I", pack, "raw", tmp_raw, str(w * h * 3 // 2), os.path.join(out, "raw")],
               check=True)
os.unlink(tmp_clip)
os.unlink(tmp_raw)

sizes = [int(x) for x in open(os.path.join(out, "clip.idx"))]
plain = bytes(b ^ 0xa5 for b in open(os.path.join(out, "clip.x"), "rb").read())
aus, o = [], 0
for s in sizes:
    aus.append(plain[o:o + s])
    o += s
open(os.path.join(out, "au.sha256"), "w").write(
    "".join("%d %s\n" % (i, hashlib.sha256(a).hexdigest()) for i, a in enumerate(aus)))
big = max(aus, key=len)
marker = big[len(big) // 2:len(big) // 2 + 32]
assert plain.count(marker) == 1, "marker not unique in the clip"
open(os.path.join(out, "marker.x"), "wb").write(bytes(b ^ 0xa5 for b in marker))
open(os.path.join(out, "raw.info"), "w").write("%d %d %d\n" % (w, h, nraw))
print("clip: %d access units, raw: %d frames" % (len(aus), nraw))
