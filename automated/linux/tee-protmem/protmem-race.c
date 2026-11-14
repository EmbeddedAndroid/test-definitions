// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (c) 2026 Qualcomm Technologies, Inc. and/or its subsidiaries.
 *
 * protmem-race <bytes> <frame bytes> <delay us>: one protected buffer of
 * <bytes> from the TEE protected-memory heap, registered with the TEE. A
 * second thread asks the secvid TA for the digest of each <frame bytes>
 * of it (4 KiB frames of 4 MiB make an 18 ms call; the TA fails a 64 MiB
 * buffer early with 0xffff000c) while this thread, <delay us> after the
 * call started, closes the tee_shm fd and the dma-buf fd. With no other
 * protected buffer alive, the pool is then released while OP-TEE still
 * uses it.
 * Prints the call result and whether the closes started inside the call
 * ("overlap 1": a close can block in the reclaim, so its start counts).
 * Exit status 0 when the setup worked.
 */
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <linux/dma-heap.h>
#include <linux/tee.h>

#define PROT_HEAP	"/dev/dma_heap/protected,secure-video"
#define SECVID_CMD_DIGEST	1

/* 1b7d45ae-0f97-4ee8-bdeb-f05a852de180, octets in RFC 4122 order */
static const uint8_t secvid_uuid[16] = {
	0x1b, 0x7d, 0x45, 0xae, 0x0f, 0x97, 0x4e, 0xe8,
	0xbd, 0xeb, 0xf0, 0x5a, 0x85, 0x2d, 0xe1, 0x80,
};

struct call {
	int tee;
	uint32_t session;
	int pid, did;
	size_t len, frame, dlen;
	atomic_int started;
	double t_start, t_end;
	int rc, err;
	uint32_t ret, origin;
};

static double now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static void memref(struct tee_ioctl_param *p, uint64_t attr, int id, size_t len)
{
	p->attr = attr;
	p->a = 0;
	p->b = len;
	p->c = id;
}

static void *digest(void *arg)
{
	struct call *c = arg;
	struct {
		struct tee_ioctl_invoke_arg arg;
		struct tee_ioctl_param params[4];
	} iv = { 0 };
	struct tee_ioctl_buf_data b = {
		.buf_ptr = (uintptr_t)&iv, .buf_len = sizeof(iv),
	};
	uint32_t frames = c->len / c->frame;

	iv.arg.func = SECVID_CMD_DIGEST;
	iv.arg.session = c->session;
	iv.arg.num_params = 4;
	memref(&iv.params[0], TEE_IOCTL_PARAM_ATTR_TYPE_MEMREF_INPUT, c->pid, c->len);
	memref(&iv.params[1], TEE_IOCTL_PARAM_ATTR_TYPE_MEMREF_OUTPUT, c->did, c->dlen);
	iv.params[2].attr = TEE_IOCTL_PARAM_ATTR_TYPE_VALUE_INPUT;
	iv.params[2].a = c->frame;
	iv.params[2].b = frames;
	c->t_start = now_ms();
	atomic_store_explicit(&c->started, 1, memory_order_release);
	c->rc = ioctl(c->tee, TEE_IOC_INVOKE, &b);
	c->err = errno;
	c->t_end = now_ms();
	c->ret = iv.arg.ret;
	c->origin = iv.arg.ret_origin;
	return NULL;
}

int main(int argc, char **argv)
{
	struct dma_heap_allocation_data d = { .fd_flags = O_RDWR | O_CLOEXEC };
	struct tee_ioctl_shm_register_fd_data rf = { 0 };
	struct tee_ioctl_shm_register_data rm = { 0 };
	struct {
		struct tee_ioctl_open_session_arg arg;
		struct tee_ioctl_param params[4];
	} os = { 0 };
	struct tee_ioctl_buf_data ob = { .buf_ptr = (uintptr_t)&os, .buf_len = sizeof(os) };
	struct call c = { 0 };
	pthread_t t;
	double t_close, t_closed;
	long delay = 0;
	char *end = NULL;
	int bad = 1;
	int heap, pshm, dshm;
	void *dg;

	if (argc == 4) {
		c.len = strtoull(argv[1], &end, 0);
		bad = *end || *argv[1] == '-';
		c.frame = strtoull(argv[2], &end, 0);
		bad |= *end || *argv[2] == '-';
		delay = strtol(argv[3], &end, 0);
		bad |= *end || end == argv[3] || delay < 0 || delay > 10000000;
	}
	if (argc != 4 || bad || !c.len || !c.frame || c.len % c.frame ||
	    c.frame > UINT32_MAX || c.len / c.frame > UINT32_MAX / 32) {
		fprintf(stderr, "usage: %s <bytes> <frame bytes> <delay us>\n", argv[0]);
		return 2;
	}
	c.dlen = c.len / c.frame * 32;
	d.len = c.len;
	c.tee = open("/dev/tee0", O_RDWR | O_CLOEXEC);
	if (c.tee < 0) {
		printf("setup: /dev/tee0: %s\n", strerror(errno));
		return 1;
	}
	heap = open(PROT_HEAP, O_RDWR | O_CLOEXEC);
	if (heap < 0 || ioctl(heap, DMA_HEAP_IOCTL_ALLOC, &d)) {
		printf("setup: alloc of %zu bytes: %s\n", c.len, strerror(errno));
		return 1;
	}
	close(heap);
	rf.fd = d.fd;
	pshm = ioctl(c.tee, TEE_IOC_SHM_REGISTER_FD, &rf);
	c.pid = rf.id;
	if (pshm < 0) {
		printf("setup: TEE_IOC_SHM_REGISTER_FD: %s\n", strerror(errno));
		return 1;
	}
	dg = mmap(NULL, c.dlen, PROT_READ | PROT_WRITE,
		  MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	rm.addr = (uintptr_t)dg;
	rm.length = c.dlen;
	dshm = dg == MAP_FAILED ? -1 : ioctl(c.tee, TEE_IOC_SHM_REGISTER, &rm);
	if (dshm < 0) {
		printf("setup: digest buffer: %s\n", strerror(errno));
		return 1;
	}
	c.did = rm.id;
	memcpy(os.arg.uuid, secvid_uuid, sizeof(secvid_uuid));
	os.arg.clnt_login = TEE_IOCTL_LOGIN_PUBLIC;
	os.arg.num_params = 4;
	if (ioctl(c.tee, TEE_IOC_OPEN_SESSION, &ob)) {
		printf("setup: open session: %s\n", strerror(errno));
		return 1;
	}
	if (os.arg.ret) {
		printf("setup: open session: ret 0x%x origin %u\n", os.arg.ret, os.arg.ret_origin);
		return 1;
	}
	c.session = os.arg.session;

	if (pthread_create(&t, NULL, digest, &c)) {
		printf("setup: pthread_create failed\n");
		return 1;
	}
	while (!atomic_load_explicit(&c.started, memory_order_acquire))
		;
	usleep(delay);
	t_close = now_ms();
	close(pshm);
	close(d.fd);
	t_closed = now_ms();
	pthread_join(t, NULL);

	printf("delay %ld us: call %.1f ms, closes %.1f-%.1f ms, "
	       "rc %d (%s) ret 0x%x origin %u, overlap %d\n",
	       delay, c.t_end - c.t_start, t_close - c.t_start, t_closed - c.t_start,
	       c.rc, c.rc ? strerror(c.err) : "ok", c.ret, c.origin, t_close < c.t_end);
	close(dshm);
	close(c.tee);
	return 0;
}
