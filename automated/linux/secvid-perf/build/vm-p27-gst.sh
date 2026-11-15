#!/bin/bash
# vm-p27-gst.sh <src dir> <out tar> [label]: runs ON the arm64 CIL lease.
# Native aarch64 build (docker monza-build:2, Ubuntu 24.04 gcc, glibc 2.39,
# which runs on the board's glibc 2.40) of the GStreamer monorepo checkout
# <src dir>: core (tools, coreelements), base (app, allocators, video),
# good (v4l2), bad (videoparsers); glib, libffi, pcre2, zlib from meson
# wraps. Installs to /opt/gst and packs it into <out tar> (gst-launch-1.0
# needs LD_LIBRARY_PATH=/opt/gst/lib and GST_PLUGIN_PATH=/opt/gst/lib/
# gstreamer-1.0 on the board). The build dir /monza/p27/gst-build/<label>
# is kept, so a rebuild only recompiles what changed.
set -euo pipefail
S=${1:?src} T=${2:?out tar} L=${3:-main}
B=/monza/p27/gst-build/$L P=/monza/p27/gst-prefix/$L
mkdir -p $B $P /monza/p27/venv
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v /monza:/monza monza-build:2 bash -euo pipefail -c "
[ -x /monza/p27/venv/bin/meson ] || { python3 -m venv /monza/p27/venv && /monza/p27/venv/bin/pip -q install 'meson==1.6.1'; }
export PATH=/monza/p27/venv/bin:\$PATH
cd $S
if [ ! -f $B/build.ninja ]; then
meson setup $B --prefix=/opt/gst --libdir=lib --buildtype=release --wrap-mode=default \
	-Dauto_features=disabled -Dbase=enabled -Dgood=enabled -Dbad=enabled \
	-Dugly=disabled -Dlibav=disabled -Ddevtools=disabled -Dges=disabled -Drtsp_server=disabled \
	-Dpython=disabled -Dintrospection=disabled -Dtests=disabled -Dexamples=disabled -Ddoc=disabled \
	-Dtools=enabled -Dorc=disabled -Dtls=disabled -Dqt5=disabled -Dqt6=disabled -Dlibnice=disabled \
	-Dgstreamer:coretracers=disabled -Dgstreamer:check=disabled -Dgstreamer:benchmarks=disabled \
	-Dgstreamer:libunwind=disabled -Dgstreamer:libdw=disabled \
	-Dgst-plugins-base:app=enabled -Dgst-plugins-base:typefind=enabled -Dgst-plugins-base:videoconvertscale=enabled \
	-Dgst-plugins-good:v4l2=enabled -Dgst-plugins-good:v4l2-gudev=disabled -Dgst-plugins-good:v4l2-libv4l2=disabled \
	-Dgst-plugins-good:isomp4=enabled \
	-Dgst-plugins-bad:videoparsers=enabled \
	-Dglib:tests=false -Dglib:introspection=disabled -Dglib:selinux=disabled -Dglib:libmount=disabled \
	> $B.setup.log 2>&1 || { tail -40 $B.setup.log; exit 1; }
fi
ninja -C $B > $B.build.log 2>&1 || { tail -40 $B.build.log; exit 1; }
rm -rf $P && DESTDIR=$P ninja -C $B install > $B.install.log 2>&1
ls $P/opt/gst/bin | head; ls $P/opt/gst/lib/gstreamer-1.0 | tr '\n' ' '
"
tar -C $P -cf $T opt/gst
sha256sum $T
echo GST-DONE
