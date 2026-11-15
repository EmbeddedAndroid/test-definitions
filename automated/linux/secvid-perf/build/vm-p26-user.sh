#!/bin/bash
# vm-p26-user.sh <td tar> <user FP> <linux ref> <optee tar>: runs ON the CIL
# VM. The p26 target programs for the tee-protmem definition only (no pKVM
# guest): the OP-TEE TA dev kit is rebuilt from <optee tar> (git archive of
# the fw OP-TEE commit, same make flags as tools/p25-fw.sh: TAs signed with
# the default dev key, which that fw accepts), the uapi headers come from
# <linux ref>, then tee-protmem (static), the secvid TA and the stream are
# appended to <td tar>. Inputs to /monza/evk/out/<user FP>/sources.txt.
set -euo pipefail
T=${1:?td tar} UFP=${2:?user FP} REF=${3:?linux ref} OT=${4:?optee tar}
O=/monza/evk/out/$UFP W=/monza/evk/wt/p26user-$UFP
TC=/monza/qb-local/toolchains/aarch64/bin/aarch64-none-linux-gnu-
X="CFG_CORE_SEL1_SPMC=y CFG_DT=y CFG_CORE_DYN_SHM=y CFG_SECURE_DATA_PATH=y CFG_CORE_DYN_PROTMEM=y CFG_QCOM_PROTMEM_SIZE=0x8000000 CFG_CACHE_API=y"
[ ! -e "$O" ] || { echo "$O exists: fingerprints are never reused" >&2; exit 1; }
mkdir -p "$O" "$W/optee"
P=automated/linux/tee-protmem
tar -C "$W" -xf "$T" $P
tar -C "$W/optee" -xf "$OT"
git --git-dir /monza/evk/linux.git worktree add -q --detach "$W/linux" "$REF"
trap 'git --git-dir /monza/evk/linux.git worktree remove --force "$W/linux"' EXIT
{
	echo "uapi-linux $(git -C "$W/linux" rev-parse HEAD) $REF"
	echo "td $(sha256sum < "$T" | cut -c1-16) $T"
	echo "optee-ta-dev-kit $(sha256sum < "$OT" | cut -c1-16) $OT [$X]"
	echo "toolchain $(${TC}gcc --version | head -1)"
} > "$O/sources.txt"
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v /monza:/monza monza-build:2 bash -euo pipefail -c "
make -C $W/optee -s -j\$(nproc) O=$O/optee PLATFORM=qcom-eliza \
	CFG_USER_TA_TARGETS=ta_arm64 CFG_ARM64_core=y \
	CROSS_COMPILE=$TC CROSS_COMPILE_core=$TC CROSS_COMPILE_ta_arm64=$TC \
	CFG_TEE_CORE_LOG_LEVEL=2 DEBUG=0 TEE_IMPL_VERSION=$UFP $X > $O/optee.log 2>&1 || { tail -30 $O/optee.log; exit 1; }
make -C $W/linux -s O=$O/hdr ARCH=arm64 headers_install INSTALL_HDR_PATH=$O/hdr/usr > $O/hdr.log 2>&1
cd $W/$P
${TC}gcc -static -O2 -Wall -Wextra -Werror -I$O/hdr/usr/include -o tee-protmem tee-protmem.c
make -s -C ta CROSS_COMPILE=$TC TA_DEV_KIT_DIR=$O/optee/export-ta_arm64 > $O/ta.log 2>&1 || { cat $O/ta.log; exit 1; }
python3 -I $W/$P/gen-stream.py $W/$P/data
"
cd "$W"
tar -rf "$T" $P/tee-protmem $P/ta/1b7d45ae-0f97-4ee8-bdeb-f05a852de180.ta $P/data
sha256sum $P/tee-protmem $P/ta/*.ta $P/data/* > "$O/SHA256SUMS"
rm -rf "$O/optee" "$O/hdr" "$W/optee" "$W/$P"
tar -tvf "$T" | grep -E "tee-protmem/(tee-protmem|ta/.*\.ta|data)"
echo USER-DONE
