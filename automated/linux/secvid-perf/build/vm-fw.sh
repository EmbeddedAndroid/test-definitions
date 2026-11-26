#!/bin/bash
# vm-fw.sh <FP> <tfa ref> <optee ref> <uboot ref> [uboot DEVICE_TREE]: runs ON
# the CIL VM. Builds one Eliza secure firmware set with the steps and flags
# of ~/monza/eliza/build/fw.sh (monza-build:2, Arm GNU 14.3.Rel1): U-Boot
# qcom_defconfig tfa-optee.config (DEVICE_TREE default qcom/eliza-cqs-evk),
# OP-TEE PLATFORM=qcom-eliza with the PAS and trusted-keys early TAs, TF-A
# PLAT=eliza_mtp BL2 + FIP, the FIP wrapped as an ELF at 0xa7000000 and
# qtestsign'd (uefi image). Trees are detached worktrees of the bare repos in
# /monza/evk/git. The FP comes from the laptop (qcd-fp.sh) and is never
# reused. Signing (tz.mbn) happens on the laptop (eliza/build/sign-tz.sh).
# Output /monza/evk/out/<FP>/: bl2.elf bl31.elf fip.elf u-boot.bin
# tee-raw.bin sources.txt SHA256SUMS.
# UBOOT_DISABLE="SYM ..." / UBOOT_ENABLE="SYM ...": U-Boot Kconfig symbols turned
# off/on after the defconfig; UBOOT_ENVFILE=<file> replaces the default env file
# (DIAG builds; recorded in sources.txt).
# eliza-pkvm Phase 2: TFA_SPD (default opteed; spmd for FF-A) and TFA_EXTRA
# (e.g. SPMD_SPM_AT_SEL2=0) go to the TF-A make, OPTEE_EXTRA (e.g.
# CFG_CORE_SEL1_SPMC=y CFG_DT=y) to the OP-TEE make; all in sources.txt.
# OPTEE_PATCH="<off>:<old>:<new> ..." (P2.2e DIAG): replace 32-bit words of
# tee-raw.bin at file offsets (hex, little endian) before the FIP is built,
# each checked against <old>, so a single instruction can change while the
# OP-TEE layout stays byte-identical; recorded in sources.txt.
set -euo pipefail
FP=${1:?FP} TR=${2:?tfa} OR=${3:?optee} UR=${4:?uboot} DT=${5:-qcom/eliza-cqs-evk}
G=/monza/evk/git O=/monza/evk/out/$FP W=/monza/evk/wt/$FP
[ ! -e "$O" ] || { echo "$O exists: fingerprints are never reused" >&2; exit 1; }
mkdir -p "$O/work" "$W"
cleanup() { for t in tfa optee uboot; do git --git-dir $G/$t.git worktree remove --force "$W/$t" 2>/dev/null || true; done; }
trap cleanup EXIT
git --git-dir $G/tfa.git worktree add -q --detach "$W/tfa" "$TR"
git --git-dir $G/optee.git worktree add -q --detach "$W/optee" "$OR"
git --git-dir $G/uboot.git worktree add -q --detach "$W/uboot" "$UR"
# Newer TF-A takes libfdt from the contrib/dtc submodule (SPD=spmd needs it).
if git -C "$W/tfa" ls-tree HEAD contrib/dtc | grep -q '^160000'; then
	git -C "$W/tfa" submodule update -q --init contrib/dtc
fi
{
	for t in tfa optee uboot; do echo "$t $(git -C "$W/$t" rev-parse HEAD) $([ $t = tfa ] && echo $TR || ([ $t = optee ] && echo $OR || echo $UR))"; done
	[ ! -e "$W/tfa/contrib/dtc/libfdt" ] || echo "tfa-submodule contrib/dtc $(git -C "$W/tfa/contrib/dtc" rev-parse HEAD)"
	echo "uboot-device-tree $DT"
	echo "tfa-make SPD=${TFA_SPD:-opteed} ${TFA_EXTRA:-}"
	echo "optee-make ${OPTEE_EXTRA:-}"
	[ -z "${OPTEE_PATCH:-}" ] || echo "optee-patch-diag ${OPTEE_PATCH:-}"
	[ -z "${UBOOT_DISABLE:-}${UBOOT_ENABLE:-}" ] || echo "uboot-config-diag disable=[${UBOOT_DISABLE:-}] enable=[${UBOOT_ENABLE:-}]"
	echo "toolchain $(/monza/qb-local/toolchains/aarch64/bin/aarch64-none-linux-gnu-gcc --version | head -1)"
} > "$O/sources.txt"
[ -z "${UBOOT_ENVFILE:-}" ] || echo "uboot-env-diag $UBOOT_ENVFILE" >> "$O/sources.txt"
OW=$O/work TD=$W/tfa OD=$W/optee UD=$W/uboot
TC=/monza/qb-local/toolchains/aarch64/bin/aarch64-none-linux-gnu-
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v /monza:/monza monza-build:2 bash -euo pipefail -c "
make -C $UD -s O=$OW/uboot CROSS_COMPILE=$TC qcom_defconfig tfa-optee.config > $OW/uboot.log 2>&1
for c in ${UBOOT_DISABLE:-}; do $UD/scripts/config --file $OW/uboot/.config --disable \$c; done
for c in ${UBOOT_ENABLE:-}; do $UD/scripts/config --file $OW/uboot/.config --enable \$c; done
[ -z "${UBOOT_ENVFILE:-}" ] || $UD/scripts/config --file $OW/uboot/.config --set-str ENV_DEFAULT_ENV_TEXT_FILE ${UBOOT_ENVFILE:-}
make -C $UD -s O=$OW/uboot CROSS_COMPILE=$TC olddefconfig >> $OW/uboot.log 2>&1
make -C $UD -s -j\$(nproc) O=$OW/uboot CROSS_COMPILE=$TC LOCALVERSION=-$FP DEVICE_TREE=$DT >> $OW/uboot.log 2>&1 || { tail -30 $OW/uboot.log; exit 1; }
make -C $OD -s -j\$(nproc) O=$OW/optee PLATFORM=qcom-eliza \
	CFG_USER_TA_TARGETS=ta_arm64 CFG_ARM64_core=y \
	CROSS_COMPILE=$TC CROSS_COMPILE_core=$TC CROSS_COMPILE_ta_arm64=$TC \
	CFG_TEE_CORE_LOG_LEVEL=2 DEBUG=0 TEE_IMPL_VERSION=$FP ${OPTEE_EXTRA:-} \
	CFG_IN_TREE_EARLY_TAS='trusted_keys/f04a0fe7-1f5d-4b9b-abf7-619b85b4ce8c qcom_pas/cff7d191-7ca0-4784-af13-48223b9a4fbe' \
	> $OW/optee.log 2>&1 || { tail -30 $OW/optee.log; exit 1; }
for p in ${OPTEE_PATCH:-}; do python3 /monza/evk/tools/patch-word.py $OW/optee/core/tee-raw.bin \$p >> $OW/optee.log; done
make -C $TD -s -j\$(nproc) CROSS_COMPILE=$TC BUILD_BASE=$OW/tfa \
	PLAT=eliza_mtp SPD=${TFA_SPD:-opteed} ${TFA_EXTRA:-} DEBUG=0 BUILD_STRING=$FP \
	BL32=$OW/optee/core/tee-raw.bin BL33=$OW/uboot/u-boot.bin fip all > $OW/tfa.log 2>&1 || { tail -30 $OW/tfa.log; exit 1; }
B=$OW/tfa/eliza_mtp/release
cp \$B/bl2/bl2.elf \$B/bl31/bl31.elf \$B/fip.bin $O/
cp $OW/uboot/u-boot.bin $OW/optee/core/tee-raw.bin $OW/uboot/.config $O/
cp $OW/uboot/u-boot $O/u-boot.elf
${TC}objcopy -I binary -B aarch64 -O elf64-littleaarch64 \$B/fip.bin $OW/fip.o
${TC}ld $OW/fip.o -o $OW/fip_unsigned.elf -EL -T $TD/tools/qti/fip-elf.lds \
	--defsym=ELFENTRY=0xa7000000 -Ttext=0xa7000000
python3 /monza/qb-local/qtestsign/qtestsign.py -v7 uefi -o $O/fip.elf $OW/fip_unsigned.elf
"
mv "$O/.config" "$O/u-boot.config"
n=$(grep -ac "$FP" "$O/fip.elf")
grep -aq "$FP" "$O/bl2.elf" && grep -aq "$FP" "$O/bl31.elf" && grep -aq "$FP" "$O/u-boot.bin" &&
	grep -aq "$FP" "$O/tee-raw.bin" && [ "$n" -ge 3 ] || { echo "fingerprint missing (fip.elf: $n)" >&2; exit 1; }
[ "$(stat -c %s "$O/fip.elf")" -le 5242880 ] || { echo "fip.elf exceeds the 5 MiB uefi partition" >&2; exit 1; }
# KEEP_TADK=1 keeps the OP-TEE TA dev kit (TAs built for this OP-TEE).
[ -z "${KEEP_TADK:-}" ] || cp -a "$O/work/optee/export-ta_arm64" "$O/"
rm -rf "$O/work"
(cd "$O" && sha256sum bl2.elf bl31.elf fip.bin fip.elf u-boot.bin tee-raw.bin > SHA256SUMS)
echo "FW-DONE $FP"
