#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# gen-secvid-perf.py <out dir> <ffmpeg> <secvid_pack.py>: build-time input
# of secvid-perf. H.264 1080p and 4K, 600 frames each (testsrc2 with
# temporal noise so the bitrate is that of camera content: 12 and 40
# Mbit/s at 60 fps, high profile, GOP 60, no B frames, access unit
# delimiters), and 4 raw NV12 frames per size for the encoder (secvidsrc
# loops them). Packed with the optee_examples secvid script (.enc .idx .x).
import os
import subprocess
import sys

out, ffmpeg, pack = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(out, exist_ok=True)
SIZES = {"1080p": (1920, 1080, "12M"), "4k": (3840, 2160, "40M")}


def ff(*args):
    return subprocess.run([ffmpeg, "-loglevel", "error", "-f", "lavfi", *args, "-"],
                          stdout=subprocess.PIPE, check=True).stdout


def packed(kind, data, prefix, *extra):
    tmp = os.path.join(out, prefix + ".tmp")
    open(tmp, "wb").write(data)
    subprocess.run([sys.executable, "-I", pack, kind, tmp, *extra, os.path.join(out, prefix)], check=True)
    os.unlink(tmp)


for name, (w, h, rate) in SIZES.items():
    src = "testsrc2=size=%dx%d:rate=60,noise=alls=12:allf=t" % (w, h)
    clip = ff("-i", src, "-frames:v", "600", "-pix_fmt", "yuv420p", "-c:v", "libx264",
              "-preset", "veryfast", "-profile:v", "high", "-bf", "0", "-g", "60",
              "-b:v", rate, "-maxrate", rate, "-bufsize", rate,
              "-bsf:v", "h264_metadata=aud=insert", "-f", "h264")
    packed("h264", clip, "dec-" + name)
    raw = ff("-i", "testsrc2=size=%dx%d:rate=60" % (w, h), "-frames:v", "4",
             "-pix_fmt", "nv12", "-f", "rawvideo")
    packed("raw", raw, "enc-" + name, str(w * h * 3 // 2))
    print("%s: %d bytes of H.264, %d raw" % (name, len(clip), len(raw)))
