# Eliza secure video demo: sources, build order, LAVA bar

Everything needed to rebuild the Eliza CQS EVK (eliza-evk-emmc) secure
video stack from public trees: an OP-TEE protected pool lent through the
pKVM FF-A proxy, TA decrypt into protected buffers, Iris secure decode
and encode, OP-TEE clearing the pool before it goes back to Linux.

## What was tested, and what was not

No single LAVA run covers the isolation kernel, the pool clear and the
performance numbers together. Two reference runs exist:

- S (security), LAVA 566976 on hyd-04: firmware QCDFP-261113-1427 (OP-TEE
  with the protmem clear), kernel QCDFP-261113-1469 (pKVM SMMU isolation
  series v9), test overlay QCDFP-261113-1443. tee-protmem 14 pass, 6 skip
  (lend-hook cases, they need a TEST-only kernel); secvid-gst 17/17
  including protected-scrubbed-on-release, nonsecure-session-refused and
  secure-session-unprotected-refused. All five firmware and kernel
  fingerprints read back. No xtest and no secvid-perf in this run.
  xtest on the same firmware: LAVA 565765 (kernel QCDFP-261113-1413,
  pkvm/p25-smmu), 119 test cases, 0 failed.
- P (performance), LAVA 572779 (hyd-02) and 572781 (hyd-03): firmware
  QCDFP-261111-1301 (OP-TEE without the clear), kernel QCDFP-261115-1575,
  overlay QCDFP-261115-1634. 4K H.264 secure decode 159.6 fps, equal to
  clear. Kernel 1575 has neither the SMMU isolation series nor Iris
  secure sessions, and its FF-A proxy handles a lend as a share; 572781
  has the four secvid-gst failures that follow from that.

The demo target D is S plus the performance user space (GStreamer and
optee_examples secvid/perf, test-definitions pkvm/p34-tests). D has
never run. The first LAVA job on D is its proof.

## Repositories (all github.com/EmbeddedAndroid)

| repo | branch | commit | used in |
|---|---|---|---|
| linux | secvid/demo-1126 | cb20c59822647661ba1599fb3f6b92411d452552 | S, D: kernel 1469 |
| linux | pkvm/p34-secvid-perf | 1c862d758c0170416e4e0493886139b27535950c | P: kernel 1575 |
| linux | pkvm/p25-smmu | 0234e1ec1172e775f42ab6f3de33dca74cd0c7ba | uapi headers of overlay 1443 |
| optee_os | secvid/demo-1126 | 108f1887c62d8f1670d38329d47f8a24557640e8 | S, D: firmware 1427 |
| optee_os | pkvm/p25-optee | 794156c78f31a00eba25108cb89b307689566c76 | P: firmware 1301; TA dev kit |
| arm-trusted-firmware | pkvm/p24-eliza-ffa | c76f2441d9baa8bcc7e2b3176d528bda777d2a37 | 1427 and 1301 |
| u-boot | pkvm/p24-uboot | 36f8ec958ff29dbc03fa4ef37c2b7fc0b419a970 | 1427 and 1301 |
| gstreamer | secvid/v1 | da202dab70785f621281c38b0db99a56831806db | S |
| gstreamer | secvid/perf | 67bc516a382f0dee13df1b33395ea51bccee4697 | P, D |
| optee_examples | secvid/v1 | 91e638f1db49a7fb07d08b9d24b62145f8bd2800 | S |
| optee_examples | secvid/perf | 8aba3a35b0d2b39ac93f39267c5a158e72442078 | P, D |
| test-definitions | pkvm/p34-tests (ancestor) | fb2c4c5607c8133ba8ce610a586f84489c17594c | S: overlay 1443 |
| test-definitions | pkvm/p34-tests | b8f8a0ed33433571d20d274bdaf7b00fd9c6abda | P, D |
| test-definitions | secvid/demo-1126 | this commit | this file, vm-fw.sh |

optee_client 4.4.0 (d221676a58b3, upstream OP-TEE) is linked by the
secvid host binary. Fetch by commit, not by branch name: GitHub serves
any commit reachable from a branch.

## Build order

The scripts in this directory assume an arm64 Ubuntu 24.04 VM with
docker and the trees under /monza (README.md has the layout). Container:
Dockerfile, image monza-build:2, Arm GNU Toolchain 14.3.Rel1
(aarch64-none-linux-gnu). Give every build a fresh fingerprint
(QCDFP-YYMMDD-NNNN, never reused); the jobs read it back.

1. Firmware (BL2, BL31, OP-TEE, U-Boot): vm-fw.sh <FP> <tfa> <optee>
   <uboot>, with
   - TFA_SPD=spmd TFA_EXTRA=SPMD_SPM_AT_SEL2=0
   - OPTEE_EXTRA="CFG_CORE_SEL1_SPMC=y CFG_DT=y CFG_CORE_DYN_SHM=y
     CFG_SECURE_DATA_PATH=y CFG_CORE_DYN_PROTMEM=y
     CFG_QCOM_PROTMEM_SIZE=0x8000000 CFG_CACHE_API=y"
   - KEEP_TADK=1 (keeps the TA dev kit for step 3)
   - U-Boot device tree qcom/eliza-cqs-evk (the default)
   Firmware 1427 is these flags on the three commits above. vm-fw.sh
   here is the current lab copy; it was edited on 2026-11-14, after 1427
   was built, and the edit is not recorded. With the DIAG knobs unset
   (UBOOT_DISABLE, UBOOT_ENABLE, UBOOT_ENVFILE, OPTEE_PATCH) its
   sources.txt fields match those of 1427. Output fip.elf (qtestsign
   v7 uefi) and bl2.elf. bl2.elf then needs a QTI signature to become
   tz.mbn, which these scripts cannot do (see "Not public").
2. Kernel: kbuild.sh and vm-kernel.sh with REF = the linux commit,
   kernel-292.config plus KCONFIG_ENABLE="ARM_FFA_TRANSPORT PROC_KCORE
   ARM_SMMU_PKVM", DTB eliza-cqs-evk-el2, cmdline "kvm-arm.mode=protected
   kvm-arm.iommu_pgt_mem=40M cma=256M". The 40M pool is required by
   v9 (it needs 35732K on this board; 4M fails closed, LAVA 566978).
3. Test overlay: p34-td.sh on a VM prepared as in README.md (GStreamer
   via vm-p27-gst.sh, the secvid TA and host tool via vm-p27-secvid.sh
   against the TA dev kit of step 1, then vm-p27-user.sh, vm-p26-user.sh
   and vm-p34-user.sh). For S use the v1 forks and test-definitions
   fb2c4c56 (git archive with the mk-td path list hashes to
   ff49635ba8ea80fd, overlay 1442/1443); for D the perf forks and
   b8f8a0ed.
4. Flash package: vm-pkg.sh <fw FP> <kernel FP> <out> puts tz.mbn,
   fip.elf (as uefi.elf), efi.bin and an empty 4 GiB rootfs.img into the
   stock eliza-evk-emmc qcomflash set; top directory
   openbootstack-eliza-evk-emmc.

## Not public (needed, not in any of these repos)

- The QTI signature of bl2.elf (tz.mbn). The signed tz.mbn of 1427 or a
  signing step has to come from us.
- The stock eliza-evk-emmc qcomflash set (XBL, AOP, CPUCP, devcfg, hyp,
  CDT, GPT) that vm-pkg.sh starts from.
- The Buildroot initramfs QCDFP-261105-675 inside the UKI (it carries
  the DSP, video and QUP firmware, and xtest).
- The UKI stub linuxaa64.efi.stub (systemd-boot; the version of the lab
  copy is not recorded).

## LAVA job

Adapt 566976 (tee-protmem + secvid-gst) and add the optee-xtest block of
565765 and the secvid-perf block of 572779 (SKIP 60, LOOPS 3, POOL_KIB
131072). Swap:
- deploy qcomflash url and its Authorization header (a LAVA artifact
  upload of the new package)
- the td overlay url and header (td-<sha>-<user FP>.tar)
- the fingerprint in the firmware-fingerprint-cold monitor pattern and
  fixupdict (BL2, BL31, OP-TEE, U-Boot), and the job name and metadata
  (firmware-fingerprint, linux-fingerprint, kernel-source, stack)
Keep the stock restore at the end and its QLIAuthorization header.

## Pass bar

- Every fingerprint read back: BL2, BL31, OP-TEE, U-Boot banners, and
  "Linux version ...-<kernel FP>".
- secvid-gst all pass, protected-scrubbed-on-release included (0 hits).
- tee-protmem: all pass except the 6 lend-hook skips.
- xtest regression: no new failures against 565765 (119 cases, 0 failed).
- 4K H.264 secure decode within 5% of 159.6 fps.
- Regression: the same image without the secure video pieces (the
  control arm of 565771) passes the standard suite as before.

## Known gaps of D

- Kernel v9 carries the first form of "tee: shm: sync DMA memory for the
  device before it is lent" (clean only). The secure decode loses its
  first frame intermittently on such kernels (18 of 155 runs); the
  clean plus invalidate fix is 1c862d758c01 on pkvm/p34-secvid-perf, not
  in v9.
- v9 has none of the reclaim fixes of kernel 1575 (dma-buf hold, keep
  the pool after a failed reclaim). The pkvm/p34-tests cases
  tee-protmem-race, tee-protmem-reclaim and tee-protmem-unbind expect
  them; leave them out of a v9 job.
- The secvid-perf numbers were measured without Iris secure sessions and
  without the OP-TEE clear (12.7 ms per 128 MiB reclaim, LAVA 565811);
  their cost on D is not measured.
