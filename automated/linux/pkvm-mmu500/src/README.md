# Helpers of pkvm-mmu500

Build them for the board and install them in BIN (default /root):

- sgprobe: 32-bit reads and writes of physical addresses through
  /dev/mem, "FAULT" when the access aborts.
  `aarch64-linux-gnu-gcc -O2 -static -o sgprobe sgprobe.c`
- gpd-e2e: renders a frame with the GPU (EGL/GLES on gbm) and checks it;
  `gpd-e2e hclear SECS` is the headless clear-buffer mode the test uses.
  Against the board's EGL, GLESv2, gbm and libdrm:
  `aarch64-linux-gnu-gcc -O2 -I/usr/include/libdrm -o gpd-e2e gpd-e2e.c -lEGL -lGLESv2 -lgbm -ldrm`
- psu_scmio.ko: issues raw SCM IO and GPU CP aperture SMCs once at load,
  prints each answer and fails to load, so it never stays resident. Build
  it out of tree against the kernel under test:
  `make -C $KBUILD M=$PWD ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- modules`
  with a Kbuild file holding `obj-m := psu_scmio.o`.

The kernel must not have CONFIG_IO_STRICT_DEVMEM, so that root can reach
the SMMU registers through /dev/mem.
