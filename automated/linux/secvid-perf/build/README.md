# secvid-perf build scripts (Eliza CQS EVK)

The scripts that built the artifacts behind LAVA jobs 572779 and 572781.
They assume our build host layout (an arm64 Ubuntu 24.04 VM with docker
and the trees under /monza; the laptop drives it over ssh) and are here
for review, not as a turnkey flow. Each file is a byte copy of the lab
copy; files the flow needs but that are not here are listed at the end.

Order:

1. Container: Dockerfile builds the image monza-build:2. The image is
   shared with another project, which is why its header describes the
   VENTUNO Q stack. The cross toolchain is Arm GNU Toolchain 14.3.Rel1
   (aarch64-none-linux-gnu, developer.arm.com) under
   /monza/qb-local/toolchains/aarch64.
2. Kernel QCDFP-261115-1575: p33-builds.sh (kernel XF) calls kbuild.sh,
   which calls vm-kernel.sh. The tree is EmbeddedAndroid/linux
   pkvm/p34-secvid-perf 1c862d758c01, fetched into the VM by hand as
   p33/tee-inval. The config is kernel-292.config plus ARM_FFA_TRANSPORT
   PROC_KCORE NVHE_EL2_DEBUG PTDUMP_DEBUGFS DETECT_HUNG_TASK; the cmdline
   adds "kvm-arm.mode=protected cma=384M"; the DTB is
   qcom/eliza-cqs-evk-el2.dtb. p33-builds.sh was edited after the 1575
   build to add the X3R kernel; the XF entry is unchanged.
3. Firmware QCDFP-261111-1301 (reused, built 2026-11-11), with these
   make flags:
   - TF-A c76f2441d9ba (EmbeddedAndroid/arm-trusted-firmware
     pkvm/p24-eliza-ffa): SPD=spmd SPMD_SPM_AT_SEL2=0
   - OP-TEE 794156c78f31 (EmbeddedAndroid/optee_os pkvm/p25-optee):
     CFG_CORE_SEL1_SPMC=y CFG_DT=y
     CFG_CORE_DYN_SHM=y CFG_SECURE_DATA_PATH=y CFG_CORE_DYN_PROTMEM=y
     CFG_QCOM_PROTMEM_SIZE=0x8000000 CFG_CACHE_API=y
   - U-Boot 36f8ec958ff2 (EmbeddedAndroid/u-boot pkvm/p24-uboot): device
     tree qcom/eliza-cqs-evk
   The firmware build script is not included: it changed after 1301.
4. Flash package: vm-pkg.sh swaps tz, uefi, efi and rootfs into the
   lab's stock Eliza EVK qcomflash set.
5. Test overlay QCDFP-261115-1634: p34-td.sh, on a VM where
   p33-secvid-td.sh had already checked out and built the two forks.
   p32-secvid-td.sh, p28-setup.sh and p30-builds.sh are the scripts that
   one derives from. The steps:
   - GStreamer secvid/perf 67bc516a382f, built by vm-p27-gst.sh
   - optee_examples secvid/perf 8aba3a35b0d2, built by vm-p27-secvid.sh
     (TA dev kit from the firmware OP-TEE with the flags above)
   - test-definitions b8f8a0ed3343, in three stages:
     - vm-p27-user.sh adds the secvid-gst trees
     - vm-p26-user.sh adds tee-protmem and the TA
     - vm-p34-user.sh adds the secvid-perf clips (gen-secvid-perf.py
       with the container's ffmpeg) and protmem-cycle
   Stages 2 and 3 take the uapi headers from a local kernel branch
   (7a2d725fd2e6). Its include/uapi/linux/tee.h and dma-heap.h are
   identical to the ones in the tree above.

Not included:
- Lab plumbing:
  - the VM setup, which copies the initramfs and the stock flash set
    from internal hosts
  - the ssh wrapper
  - the fingerprint allocator, which hands out the next QCDFP number
  - the LAVA artifact upload
- The td path list. p34-td.sh reads it from an older lab td tar. It
  comes to automated/lib, automated/utils and these automated/linux
  directories:
  - alsa-dsp-restart, boot-fingerprint, boot-handoff, cpu-features,
    cpufreq-policy, cpu-hotplug
  - fastrpc, gpu-render, inference, kernel-health, kvm-guest,
    kvm-unit-tests, maxcpus, memtest, optee
  - remoteproc-restart, remoteproc-smoke, video-codec
  - plus the six that p34-td.sh adds by name
- The UKI stub (linuxaa64.efi.stub).
- Inputs that are not public: the Buildroot initramfs (QCDFP-261105-675)
  and the stock flash set.

Every build carries a fresh fingerprint (QCDFP-...), and the jobs read it
back:
- firmware: the BL2, BL31, OP-TEE and U-Boot banners
- kernel: "Linux version"
- test overlay: its file name
