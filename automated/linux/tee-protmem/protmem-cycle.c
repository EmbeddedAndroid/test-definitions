// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
 *
 * protmem-cycle <bytes>: allocate one buffer from the TEE protected-memory
 * heap and free it again. With no other protected buffer alive, the
 * allocation lends a fresh pool to OP-TEE and the free reclaims it.
 * Exit status 0 when the allocation succeeded.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <linux/dma-heap.h>

#define PROT_HEAP	"/dev/dma_heap/protected,secure-video"

int main(int argc, char **argv)
{
	struct dma_heap_allocation_data d = { .fd_flags = O_RDWR | O_CLOEXEC };
	int heap;

	if (argc != 2 || !(d.len = strtoull(argv[1], NULL, 0))) {
		fprintf(stderr, "usage: %s <bytes>\n", argv[0]);
		return 2;
	}
	heap = open(PROT_HEAP, O_RDWR | O_CLOEXEC);
	if (heap < 0 || ioctl(heap, DMA_HEAP_IOCTL_ALLOC, &d)) {
		printf("alloc of %llu bytes: %s\n", (unsigned long long)d.len, strerror(errno));
		return 1;
	}
	printf("alloc of %llu bytes: ok\n", (unsigned long long)d.len);
	close(d.fd);
	close(heap);
	return 0;
}
