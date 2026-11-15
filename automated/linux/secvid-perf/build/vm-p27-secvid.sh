#!/bin/bash
# vm-p27-secvid.sh <optee tar> <gst prefix dir> <out tar>: runs ON the arm64
# CIL lease. Builds the optee_examples secvid example of /monza/p27/
# optee_examples (current checkout) for the board:
#   - libteec + headers from optee_client 4.4.0 (the board has libteec.so.2),
#     native aarch64 in monza-build:2 (only to link against; the board's
#     own libteec is used at run time);
#   - the OP-TEE TA dev kit from <optee tar> (git archive of the fw OP-TEE
#     commit) with the fw make flags (tools/p25-fw.sh), Arm GNU 14.3;
#   - the TA, optee_example_secvid and libgstsecvid.so (against the
#     GStreamer prefix <gst prefix dir>/opt/gst of tools/vm-p27-gst.sh).
# <out tar> holds opt/secvid/{bin,ta,lib/gstreamer-1.0,scripts}.
set -euo pipefail
OT=${1:?optee tar} GP=${2:?gst prefix} T=${3:?out tar}
W=/monza/p27/secvid-build
TC=/monza/qb-local/toolchains/aarch64/bin/aarch64-none-linux-gnu-
X="CFG_CORE_SEL1_SPMC=y CFG_DT=y CFG_CORE_DYN_SHM=y CFG_SECURE_DATA_PATH=y CFG_CORE_DYN_PROTMEM=y CFG_QCOM_PROTMEM_SIZE=0x8000000 CFG_CACHE_API=y"
mkdir -p $W
[ -d $W/optee_client ] || git clone -q --depth 1 -b 4.4.0 https://github.com/OP-TEE/optee_client.git $W/optee_client
if [ ! -d $W/optee_os ]; then mkdir -p $W/optee_os && tar -C $W/optee_os -xf $OT; fi
rm -rf $W/out && mkdir -p $W/out/opt/secvid/bin $W/out/opt/secvid/ta $W/out/opt/secvid/lib/gstreamer-1.0 $W/out/opt/secvid/scripts
rm -rf $W/src && cp -a /monza/p27/optee_examples/secvid $W/src
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v /monza:/monza monza-build:2 bash -euo pipefail -c "
cd $W/optee_client
[ -f build/libteec/libteec.so ] || { cmake -S . -B build -DCMAKE_INSTALL_PREFIX=$W/teec -DBUILD_SHARED_LIBS=ON -DRPMB_EMU=OFF -DCFG_TEE_SUPP_PLUGINS=OFF > $W/teec.log 2>&1 && cmake --build build -j\$(nproc) >> $W/teec.log 2>&1 && cmake --install build >> $W/teec.log 2>&1; }
[ -d $W/devkit/export-ta_arm64 ] || make -C $W/optee_os -s -j\$(nproc) O=$W/devkit PLATFORM=qcom-eliza \
	CFG_USER_TA_TARGETS=ta_arm64 CFG_ARM64_core=y \
	CROSS_COMPILE=$TC CROSS_COMPILE_core=$TC CROSS_COMPILE_ta_arm64=$TC \
	CFG_TEE_CORE_LOG_LEVEL=2 DEBUG=0 $X > $W/devkit.log 2>&1
cd $W/src
make -C ta -s CROSS_COMPILE=$TC TA_DEV_KIT_DIR=$W/devkit/export-ta_arm64 > $W/ta.log 2>&1 || { cat $W/ta.log; exit 1; }
CFLAGS='-Wextra -Werror -O2' make -C host -s TEEC_EXPORT=$W/teec > $W/host.log 2>&1 || { cat $W/host.log; exit 1; }
CFLAGS='-Wextra -Werror -O2' PKG_CONFIG_PATH=$GP/opt/gst/lib/pkgconfig PKG_CONFIG_SYSROOT_DIR=$GP \
	make -C host/gst -s TEEC_EXPORT=$W/teec > $W/gst.log 2>&1 || { cat $W/gst.log; exit 1; }
"
cp $W/src/ta/1b7d45ae-0f97-4ee8-bdeb-f05a852de180.ta $W/out/opt/secvid/ta/
cp $W/src/host/optee_example_secvid $W/out/opt/secvid/bin/
cp $W/src/host/gst/libgstsecvid.so $W/out/opt/secvid/lib/gstreamer-1.0/
cp $W/src/scripts/secvid_pack.py $W/out/opt/secvid/scripts/
{
	echo "optee_examples $(git -C /monza/p27/optee_examples rev-parse HEAD) $(git -C /monza/p27/optee_examples rev-parse --abbrev-ref HEAD)"
	echo "optee_client $(git -C $W/optee_client rev-parse HEAD) 4.4.0 (link only)"
	echo "ta-dev-kit $(sha256sum < $OT | cut -c1-16) $OT [$X]"
	echo "gst-prefix $GP"
} > $W/out/opt/secvid/SOURCES
(cd $W/out && sha256sum opt/secvid/ta/*.ta opt/secvid/bin/* opt/secvid/lib/gstreamer-1.0/* > opt/secvid/SHA256SUMS)
tar -C $W/out -cf $T opt/secvid
sha256sum $T
echo SECVID-DONE
