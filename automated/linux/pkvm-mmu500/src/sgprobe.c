// SPDX-License-Identifier: GPL-2.0-only
/*
 * sgprobe: TEST ONLY. Host-side probes of the GPU SMMU (adreno_smmu) through
 * /dev/mem, for the pKVM negative tests. Needs a kernel without
 * IO_STRICT_DEVMEM and the GPU held active (power/control = on), or the
 * SMMU is unclocked.
 *
 *   sgprobe r ADDR            read 32 bits; prints "ADDR VALUE" or
 *                             "ADDR FAULT SIGSEGV|SIGBUS"
 *   sgprobe w ADDR VALUE      write 32 bits, then read back
 *
 * Each access runs in a child process, so a fault injected by the
 * hypervisor is reported instead of ending the run.
 */
#include <fcntl.h>
#include <inttypes.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

static int access_once(uint64_t addr, int write, uint32_t val)
{
	long pg = sysconf(_SC_PAGESIZE);
	uint64_t base = addr & ~(uint64_t)(pg - 1);
	volatile uint32_t *p;
	void *m;
	int fd;

	fd = open("/dev/mem", O_RDWR | O_SYNC);
	if (fd < 0) {
		perror("/dev/mem");
		return 2;
	}
	m = mmap(NULL, pg, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
	if (m == MAP_FAILED) {
		printf("%#" PRIx64 " MAPFAIL\n", addr);
		return 3;
	}
	p = (volatile uint32_t *)((char *)m + (addr - base));
	if (write)
		*p = val;
	printf("%#" PRIx64 " 0x%08" PRIx32 "\n", addr, *p);
	fflush(stdout);
	return 0;
}

int main(int argc, char **argv)
{
	int write, status;
	uint64_t addr;
	uint32_t val = 0;
	pid_t pid;

	if (argc < 3 || (argv[1][0] != 'r' && argv[1][0] != 'w') ||
	    (argv[1][0] == 'w' && argc < 4)) {
		fprintf(stderr, "usage: sgprobe r ADDR | w ADDR VALUE\n");
		return 1;
	}
	write = argv[1][0] == 'w';
	addr = strtoull(argv[2], NULL, 0);
	if (write)
		val = strtoul(argv[3], NULL, 0);

	pid = fork();
	if (pid == 0)
		_exit(access_once(addr, write, val));
	if (pid < 0 || waitpid(pid, &status, 0) < 0)
		return 4;
	if (WIFSIGNALED(status)) {
		printf("%#" PRIx64 " FAULT %s\n", addr,
		       WTERMSIG(status) == SIGSEGV ? "SIGSEGV" :
		       WTERMSIG(status) == SIGBUS ? "SIGBUS" : strsignal(WTERMSIG(status)));
		return 0;
	}
	return WIFEXITED(status) ? WEXITSTATUS(status) : 5;
}
