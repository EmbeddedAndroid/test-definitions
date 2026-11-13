// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
 *
 * kcore-scan <marker.x> [plant]: counts a 32-byte marker in every RAM
 * segment of /proc/kcore and prints "hits <n>". With "plant" it first
 * writes the marker at the start of each page of a 2 MiB buffer of its
 * own (the control: at least 512 hits), and clears it afterwards.
 * marker.x holds the marker XORed with 0xa5 and the match runs in the XOR
 * domain, so the plain marker is not stored anywhere else. kcore reads RAM with
 * copy_from_kernel_nofault(), so pages the host stage-2 no longer maps
 * read as zeros instead of faulting the scan.
 */
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define MARKER_LEN	32
#define CHUNK		(1UL << 20)
#define PLANT_LEN	(2UL << 20)
#define PAGE		4096UL

int main(int argc, char **argv)
{
	uint8_t marker_x[MARKER_LEN], *buf = malloc(CHUNK);
	volatile uint8_t *plant = NULL;
	unsigned long scanned = 0;
	Elf64_Ehdr eh;
	Elf64_Phdr *ph;
	long hits = 0;
	int fd, mfd;

	if (argc < 2 || argc > 3 || (argc == 3 && strcmp(argv[2], "plant")) || !buf)
		return 2;
	mfd = open(argv[1], O_RDONLY | O_CLOEXEC);
	if (mfd < 0 || read(mfd, marker_x, MARKER_LEN) != MARKER_LEN) {
		fprintf(stderr, "%s: %s\n", argv[1], strerror(errno));
		return 2;
	}
	close(mfd);
	if (argc == 3) {
		plant = mmap(NULL, PLANT_LEN, PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
		if (plant == MAP_FAILED)
			return 2;
		for (unsigned long p = 0; p < PLANT_LEN; p += PAGE)
			for (int k = 0; k < MARKER_LEN; k++)
				plant[p + k] = marker_x[k] ^ 0xa5;
	}
	fd = open("/proc/kcore", O_RDONLY | O_CLOEXEC);
	if (fd < 0 || pread(fd, &eh, sizeof(eh), 0) != sizeof(eh)) {
		fprintf(stderr, "/proc/kcore: %s\n", strerror(errno));
		return 2;
	}
	ph = calloc(eh.e_phnum, sizeof(*ph));
	if (!ph || pread(fd, ph, eh.e_phnum * sizeof(*ph), eh.e_phoff) !=
	    (ssize_t)(eh.e_phnum * sizeof(*ph)))
		return 2;
	for (int i = 0; i < eh.e_phnum; i++) {
		if (ph[i].p_type != PT_LOAD || ph[i].p_paddr == (Elf64_Addr)-1)
			continue;
		for (uint64_t o = 0; o < ph[i].p_filesz; o += CHUNK) {
			size_t len = ph[i].p_filesz - o < CHUNK ? ph[i].p_filesz - o : CHUNK;
			ssize_t r = pread(fd, buf, len, ph[i].p_offset + o);

			if (r <= 0)
				break;
			scanned += r;
			for (ssize_t k = 0; k + MARKER_LEN <= r; k++) {
				int n = 0;

				while (n < MARKER_LEN && (buf[k + n] ^ 0xa5) == marker_x[n])
					n++;
				if (n < MARKER_LEN)
					continue;
				if (hits < 8)
					fprintf(stderr, "marker at PA 0x%llx\n",
						(unsigned long long)(ph[i].p_paddr + o + k));
				hits++;
				k += MARKER_LEN - 1;
			}
		}
	}
	fprintf(stderr, "kcore: scanned %lu MiB of RAM\n", scanned >> 20);
	printf("hits %ld\n", hits);
	if (plant) {
		for (unsigned long p = 0; p < PLANT_LEN; p++)
			plant[p] = 0;
		munmap((void *)plant, PLANT_LEN);
	}
	return 0;
}
