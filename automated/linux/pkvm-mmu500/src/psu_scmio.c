// SPDX-License-Identifier: GPL-2.0
/*
 * TEST ONLY (pkvm-smmu-upstream): raw Qualcomm SCM calls from the host,
 * printing x0 and x1 as firmware or the hypervisor left them. qcom_scm is
 * not used because it remaps every error.
 *
 * v1.5 (Sumit 12-19 10:1xZ, "no SMC filter in pKVM"): the hypervisor
 * passes every call, so firmware has to refuse the SMMU itself. SCM IO
 * read (SiP 0x0501, x1 = 1) and write (0x0502, x1 = 2, x3 = value) into
 * the apps and GPU MMU-500, and the GPU CP aperture call (0x0c1b) as
 * qcom_scm_set_gpu_smmu_aperture builds it, onto bank 0 and onto the
 * shadow bank (24). Eliza TF-A cfce861 (QCDFP-261107-1100): SCM IO only
 * for TCSR_BOOT_MISC_DETECT, everything else -3; no 0x0c1b case, -1.
 * EL3 never answers -2 or -4 (the codes v1.3 and v1.4 EL2 used).
 * Writes go to fault-syndrome registers (sGFAR, CB_FAR), harmless if a
 * firmware ever accepted one. "avail" is QCOM_SCM_INFO_IS_CALL_AVAIL
 * (0x0601) for 0x0c1b; a1 is the answer msm reads.
 */
#include <linux/arm-smccc.h>
#include <linux/module.h>

#define IO_READ		0x0501
#define IO_WRITE	0x0502
#define CP_APERTURE	0x0c1b
#define IS_CALL_AVAIL	0x0601
#define UNUSED_ARG	0xffffffffULL

struct probe {
	const char *name;
	bool smc64;
	bool fast;
	u16 fn;
	u64 x[5];
};

static const struct probe probes[] = {
	{ "tcsr-allowed",  true,  true, IO_READ, { 1, 0x01fd9000 } },
	{ "gpu-cx-gdscr",  true,  true, IO_READ, { 1, 0x03d99110 } },
	{ "apps-scr0",     true,  true, IO_READ, { 1, 0x15000000 } },
	{ "apps-shadow",   true,  true, IO_READ, { 1, 0x150ef000 } },
	{ "gpu-scr0",      true,  true, IO_READ, { 1, 0x03da0000 } },
	{ "gpu-shadow",    true,  true, IO_READ, { 1, 0x03dd8000 } },
	{ "apps-straddle", true,  true, IO_READ, { 1, 0x14fffffe } },
	{ "apps-hi32",     true,  true, IO_READ, { 1, BIT_ULL(32) | 0x15000000 } },
	{ "apps-smc32",    false, true, IO_READ, { 1, 0x15000000 } },
	{ "w-apps-sgfar",  true,  true, IO_WRITE, { 2, 0x15000040, 0 } },
	{ "w-apps-shadow-far", true, true, IO_WRITE, { 2, 0x150ef060, 0 } },
	{ "w-gpu-sgfar",   true,  true, IO_WRITE, { 2, 0x03da0040, 0 } },
	{ "w-gpu-shadow-far", true, true, IO_WRITE, { 2, 0x03dd8060, 0 } },
	{ "w-apps-smc32",  false, true, IO_WRITE, { 2, 0x15000040, 0 } },
	{ "aperture-avail", true, false, IS_CALL_AVAIL,
	  { 1, ((u64)ARM_SMCCC_OWNER_SIP << ARM_SMCCC_OWNER_SHIFT) | CP_APERTURE } },
	{ "aperture-cb0",  true,  false, CP_APERTURE, { 4, 0xffff0000, UNUSED_ARG, UNUSED_ARG, UNUSED_ARG } },
	{ "aperture-cb0-smc32", false, false, CP_APERTURE, { 4, 0xffff0000, UNUSED_ARG, UNUSED_ARG, UNUSED_ARG } },
	{ "aperture-shadow", true, false, CP_APERTURE, { 4, 0xffff0018, UNUSED_ARG, UNUSED_ARG, UNUSED_ARG } },
};

static int __init psu_scmio_init(void)
{
	struct arm_smccc_res res;
	unsigned int i;
	u32 fid;

	for (i = 0; i < ARRAY_SIZE(probes); i++) {
		const struct probe *p = &probes[i];

		fid = ARM_SMCCC_CALL_VAL(p->fast ? ARM_SMCCC_FAST_CALL : ARM_SMCCC_STD_CALL,
					 p->smc64 ? ARM_SMCCC_SMC_64 : ARM_SMCCC_SMC_32,
					 ARM_SMCCC_OWNER_SIP, p->fn);
		arm_smccc_smc(fid, p->x[0], p->x[1], p->x[2], p->x[3], p->x[4], 0, 0, &res);
		pr_info("SCMIO %s addr %#llx fid %#x a0 %ld a1 %#lx\n", p->name,
			p->x[1], fid, (long)res.a0, res.a1);
	}
	return -EAGAIN;
}
module_init(psu_scmio_init);

MODULE_DESCRIPTION("TEST ONLY: raw Qualcomm SCM calls from the host");
MODULE_LICENSE("GPL");
