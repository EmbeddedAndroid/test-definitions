// SPDX-License-Identifier: GPL-2.0-only
/*
 * gpd-e2e: the GPU renders a triangle into a protected buffer and the
 * display scans it out on a protected plane. Kernel with
 * DRM_MSM_GPU_PROTECTED (the buffer is granted to the GPU protected stream
 * when the GPU first asks for its address, and submits that use it run in
 * secure mode) or, for older runs, the lab secure-mode diagnostic.
 *
 *   gpd-e2e prot SECS   buffer from the protected,secure-video heap: it
 *                       must import once, at a GPU address inside the
 *                       grant window, GEM mmap must be refused (EPERM),
 *                       GL renders into it, AddFB2 with
 *                       DRM_MODE_FB_PROTECTED, shown SECS s
 *   gpd-e2e clear SECS  control: the same frame into an ordinary GBM
 *                       buffer, read back (glReadPixels), shown SECS s
 *
 *   gpd-e2e hprot|hclear SECS   the same without a display (LAVA EVKs):
 *                       the msm render node, 1920x1080, no AddFB2 or
 *                       scanout; what is left to prove the render is the
 *                       absence of GPU SMMU faults and, for hclear, the
 *                       readback.
 *
 * Kiosk stopped (this takes DRM master). Lines: "E2E <key> <value>", last
 * line "E2E RESULT PASS|FAIL". PASS means every step was accepted; that
 * the GPU wrote the frame shows in the DPU CRC of the protected plane
 * (lab capture option only) against the clear control, in no GPU SMMU
 * fault (the host maps nothing at the buffer's address: a non-secure
 * access faults) and on the panel.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <gbm.h>
#include <linux/dma-heap.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

#ifndef GPD_FP
#define GPD_FP	"unset"
#endif
#ifndef DRM_MODE_FB_PROTECTED
#define DRM_MODE_FB_PROTECTED	(1 << 2)
#endif
#define HEAP	"/dev/dma_heap/protected,secure-video"
/* qcom,iova-window of OP-TEE's GPU secure-stream node, the trusted range */
#define PWIN_BASE	0x180000000ULL
#define PWIN_SIZE	0x10000000ULL

/* msm uapi, as in include/uapi/drm/msm_drm.h */
struct gpd_msm_gem_info {
	uint32_t handle;
	uint32_t info;
	uint64_t value;
	uint32_t len;
	uint32_t pad;
};
#define GPD_MSM_INFO_GET_OFFSET	0x00
#define GPD_MSM_INFO_GET_IOVA	0x01
#define GPD_MSM_INFO_SET_IOVA	0x04
#define GPD_DRM_MSM_GEM_NEW	0x02
#define GPD_DRM_MSM_GEM_INFO	0x03
#define GPD_MSM_BO_WC		0x00020000
struct gpd_msm_gem_new {
	uint64_t size;
	uint32_t flags;
	uint32_t handle;
};

static int fails;

static void say(const char *k, const char *fmt, ...)
	__attribute__((format(printf, 2, 3)));
static void say(const char *k, const char *fmt, ...)
{
	va_list ap;

	printf("E2E %s ", k);
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	putchar('\n');
	fflush(stdout);
}

static void check(int ok, const char *k, const char *what)
{
	say(k, "%s %s", ok ? "ok" : "FAIL", what);
	if (!ok)
		fails++;
}

static uint32_t prop_id(int fd, uint32_t obj, uint32_t type, const char *name)
{
	drmModeObjectProperties *p = drmModeObjectGetProperties(fd, obj, type);
	uint32_t id = 0;

	for (uint32_t i = 0; p && i < p->count_props && !id; i++) {
		drmModePropertyRes *r = drmModeGetProperty(fd, p->props[i]);

		if (r && !strcmp(r->name, name))
			id = r->prop_id;
		drmModeFreeProperty(r);
	}
	drmModeFreeObjectProperties(p);
	return id;
}

struct kms {
	uint32_t conn, crtc, plane;
	int crtc_idx;
	drmModeModeInfo mode;
};

static int kms_find(int fd, struct kms *k)
{
	drmModeRes *res = drmModeGetResources(fd);
	drmModePlaneRes *pr;

	if (!res)
		return -1;
	for (int i = 0; i < res->count_connectors && !k->conn; i++) {
		drmModeConnector *c = drmModeGetConnector(fd, res->connectors[i]);

		if (c && c->connection == DRM_MODE_CONNECTED && c->count_modes &&
		    c->connector_type != DRM_MODE_CONNECTOR_WRITEBACK) {
			k->conn = c->connector_id;
			k->mode = c->modes[0];
			for (int m = 0; m < c->count_modes; m++)
				if (c->modes[m].type & DRM_MODE_TYPE_PREFERRED)
					k->mode = c->modes[m];
			for (int e = 0; e < c->count_encoders && !k->crtc; e++) {
				drmModeEncoder *enc = drmModeGetEncoder(fd, c->encoders[e]);

				for (int j = 0; enc && j < res->count_crtcs; j++)
					if (enc->possible_crtcs & (1u << j)) {
						k->crtc = res->crtcs[j];
						k->crtc_idx = j;
						break;
					}
				drmModeFreeEncoder(enc);
			}
		}
		drmModeFreeConnector(c);
	}
	drmModeFreeResources(res);
	if (!k->conn || !k->crtc)
		return -1;
	drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1);
	pr = drmModeGetPlaneResources(fd);
	for (uint32_t i = 0; pr && i < pr->count_planes && !k->plane; i++) {
		drmModePlane *p = drmModeGetPlane(fd, pr->planes[i]);
		drmModeObjectProperties *op;

		if (p && (p->possible_crtcs & (1u << k->crtc_idx))) {
			op = drmModeObjectGetProperties(fd, p->plane_id, DRM_MODE_OBJECT_PLANE);
			for (uint32_t j = 0; op && j < op->count_props; j++) {
				drmModePropertyRes *r = drmModeGetProperty(fd, op->props[j]);

				if (r && !strcmp(r->name, "type") &&
				    op->prop_values[j] == DRM_PLANE_TYPE_PRIMARY)
					k->plane = p->plane_id;
				drmModeFreeProperty(r);
			}
			drmModeFreeObjectProperties(op);
		}
		drmModeFreePlane(p);
	}
	drmModeFreePlaneResources(pr);
	return k->plane ? 0 : -1;
}

static int kms_show(int fd, struct kms *k, uint32_t fb)
{
	drmModeAtomicReq *rq = drmModeAtomicAlloc();
	uint32_t blob = 0, w = k->mode.hdisplay, h = k->mode.vdisplay;
	int rc;

	if (drmModeCreatePropertyBlob(fd, &k->mode, sizeof(k->mode), &blob))
		return -errno;
#define P(o, t, n, v) drmModeAtomicAddProperty(rq, o, prop_id(fd, o, t, n), v)
	P(k->conn, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID", k->crtc);
	P(k->crtc, DRM_MODE_OBJECT_CRTC, "MODE_ID", blob);
	P(k->crtc, DRM_MODE_OBJECT_CRTC, "ACTIVE", 1);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "FB_ID", fb);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "CRTC_ID", k->crtc);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "SRC_X", 0);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "SRC_Y", 0);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "SRC_W", (uint64_t)w << 16);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "SRC_H", (uint64_t)h << 16);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "CRTC_X", 0);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "CRTC_Y", 0);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "CRTC_W", w);
	P(k->plane, DRM_MODE_OBJECT_PLANE, "CRTC_H", h);
#undef P
	rc = drmModeAtomicCommit(fd, rq, DRM_MODE_ATOMIC_ALLOW_MODESET, NULL);
	rc = rc ? -errno : 0;
	drmModeAtomicFree(rq);
	return rc;
}

static GLuint shader(GLenum t, const char *src)
{
	GLuint s = glCreateShader(t);
	GLint ok = 0;

	glShaderSource(s, 1, &src, NULL);
	glCompileShader(s);
	glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
	return ok ? s : 0;
}

/* Dark blue clear, one triangle: red, green and blue corners */
static int draw(void)
{
	static const GLfloat v[] = {
		0.0f, 0.7f, 1, 0, 0,  -0.8f, -0.6f, 0, 1, 0,  0.8f, -0.6f, 0, 0, 1,
	};
	GLuint p = glCreateProgram();
	GLuint vs = shader(GL_VERTEX_SHADER,
		"attribute vec2 pos; attribute vec3 col; varying vec3 c;\n"
		"void main() { c = col; gl_Position = vec4(pos, 0.0, 1.0); }\n");
	GLuint fs = shader(GL_FRAGMENT_SHADER,
		"precision mediump float; varying vec3 c;\n"
		"void main() { gl_FragColor = vec4(c, 1.0); }\n");
	GLint ok = 0;

	if (!vs || !fs)
		return -1;
	glAttachShader(p, vs);
	glAttachShader(p, fs);
	glBindAttribLocation(p, 0, "pos");
	glBindAttribLocation(p, 1, "col");
	glLinkProgram(p);
	glGetProgramiv(p, GL_LINK_STATUS, &ok);
	if (!ok)
		return -1;
	glUseProgram(p);
	glClearColor(0.05f, 0.1f, 0.3f, 1.0f);
	glClear(GL_COLOR_BUFFER_BIT);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 5 * sizeof(GLfloat), v);
	glVertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, 5 * sizeof(GLfloat), v + 2);
	glEnableVertexAttribArray(0);
	glEnableVertexAttribArray(1);
	glDrawArrays(GL_TRIANGLES, 0, 3);
	glFinish();
	return glGetError() == GL_NO_ERROR ? 0 : -1;
}

/*
 * An ordinary GEM buffer: SET_IOVA outside the window works (control),
 * inside it is refused, since the kernel keeps the window for grants.
 */
static int neg_set_iova(int fd)
{
	struct gpd_msm_gem_new n = { .size = 4096, .flags = GPD_MSM_BO_WC };
	struct gpd_msm_gem_info gi = { .info = GPD_MSM_INFO_SET_IOVA };
	int out = 0, in = 0, err = 0;

	if (drmCommandWriteRead(fd, GPD_DRM_MSM_GEM_NEW, &n, sizeof(n))) {
		say("set-iova", "FAIL gem new %d", errno);
		return 1;
	}
	gi.handle = n.handle;
	gi.value = PWIN_BASE + PWIN_SIZE + 0x100000;
	out = drmCommandWriteRead(fd, GPD_DRM_MSM_GEM_INFO, &gi, sizeof(gi));
	gi.value = 0;
	drmCommandWriteRead(fd, GPD_DRM_MSM_GEM_INFO, &gi, sizeof(gi));
	gi.value = PWIN_BASE + PWIN_SIZE - 0x1000;
	in = drmCommandWriteRead(fd, GPD_DRM_MSM_GEM_INFO, &gi, sizeof(gi));
	err = errno;
	say("set-iova", "outside the window rc %d, inside rc %d errno %d", out, in, in ? err : 0);
	{
		struct drm_gem_close c = { .handle = n.handle };

		drmIoctl(fd, DRM_IOCTL_GEM_CLOSE, &c);
	}
	return !(out == 0 && in != 0);
}

static int find_card(void)
{
	char path[32];

	for (int i = 0; i < 4; i++) {
		drmModeRes *r;
		int fd;

		snprintf(path, sizeof(path), "/dev/dri/card%d", i);
		fd = open(path, O_RDWR | O_CLOEXEC);
		if (fd < 0)
			continue;
		r = drmModeGetResources(fd);
		if (r && r->count_connectors) {
			drmModeFreeResources(r);
			return fd;
		}
		drmModeFreeResources(r);
		close(fd);
	}
	return -1;
}

/* the msm render node, for runs without a display */
static int find_render(void)
{
	char path[32];

	for (int i = 128; i < 136; i++) {
		drmVersionPtr v;
		int fd;

		snprintf(path, sizeof(path), "/dev/dri/renderD%d", i);
		fd = open(path, O_RDWR | O_CLOEXEC);
		if (fd < 0)
			continue;
		v = drmGetVersion(fd);
		if (v && !strcmp(v->name, "msm")) {
			drmFreeVersion(v);
			return fd;
		}
		drmFreeVersion(v);
		close(fd);
	}
	return -1;
}

int main(int argc, char **argv)
{
	int headless = argc > 1 && argv[1][0] == 'h';
	int prot = argc > 1 && !strcmp(argv[1] + headless, "prot");
	int secs = argc > 2 ? atoi(argv[2]) : 10;
	PFNEGLCREATEIMAGEKHRPROC create_image;
	PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC rb_storage;
	struct gbm_bo *gbo = NULL;
	struct kms k = { };
	uint32_t w, h, pitch, handle = 0, fb = 0;
	uint64_t size;
	int fd, bfd = -1;
	EGLDisplay dpy;
	EGLContext ctx;
	EGLImageKHR img;
	struct gbm_device *gbm;
	GLuint rb, fbo;

	if (argc < 2 || (!prot && strcmp(argv[1] + headless, "clear"))) {
		fprintf(stderr, "usage: gpd-e2e [h]prot|[h]clear [SECS]\n");
		return 2;
	}
	say("fp", "%s", GPD_FP);
	if (headless) {
		fd = find_render();
		if (fd < 0) {
			say("render", "FAIL no msm render node (%d)", errno);
			return 1;
		}
		w = 1920;
		h = 1080;
	} else {
		fd = find_card();
		if (fd < 0 || drmSetMaster(fd) || kms_find(fd, &k)) {
			say("kms", "FAIL no card, master or connected display (%d)", errno);
			return 1;
		}
		if (drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1)) {
			say("kms", "FAIL no atomic");
			return 1;
		}
		w = k.mode.hdisplay;
		h = k.mode.vdisplay;
	}
	pitch = (w * 4 + 255) & ~255u;
	size = (uint64_t)pitch * h;
	say("mode", "%ux%u pitch %u conn %u crtc %u plane %u", w, h, pitch,
	    k.conn, k.crtc, k.plane);

	gbm = gbm_create_device(fd);
	if (prot) {
		struct dma_heap_allocation_data a = {
			.len = size, .fd_flags = O_RDWR | O_CLOEXEC,
		};
		int hfd = open(HEAP, O_RDWR | O_CLOEXEC);
		void *m;

		if (hfd < 0 || ioctl(hfd, DMA_HEAP_IOCTL_ALLOC, &a)) {
			say("alloc", "FAIL %s %d", HEAP, errno);
			return 1;
		}
		close(hfd);
		bfd = a.fd;
		say("alloc", "ok %llu bytes from %s", (unsigned long long)size, HEAP);
		m = mmap(NULL, size, PROT_READ, MAP_SHARED, bfd, 0);
		/* weak: the tee heap exports no CPU mapping for any buffer */
		check(m == MAP_FAILED, "neg-dmabuf-mmap", "the heap gives no CPU mapping");
		if (m != MAP_FAILED)
			munmap(m, size);
	} else {
		gbo = gbm_bo_create(gbm, w, h, GBM_FORMAT_XRGB8888,
				    (headless ? 0 : GBM_BO_USE_SCANOUT) |
				    GBM_BO_USE_RENDERING | GBM_BO_USE_LINEAR);
		if (!gbo) {
			say("alloc", "FAIL gbm_bo_create %d", errno);
			return 1;
		}
		bfd = gbm_bo_get_fd(gbo);
		pitch = gbm_bo_get_stride(gbo);
		say("alloc", "ok gbm buffer pitch %u", pitch);
	}

	if (drmPrimeFDToHandle(fd, bfd, &handle)) {
		say("import", "FAIL prime import %d", errno);
		return 1;
	}
	{
		uint32_t h2 = 0;

		/* one object for GL and KMS: the prime cache of this drm_file */
		check(!drmPrimeFDToHandle(fd, bfd, &h2) && h2 == handle,
		      "import-once", "a second import returns the same handle");
	}
	{
		struct gpd_msm_gem_info gi = { .handle = handle, .info = GPD_MSM_INFO_GET_IOVA };
		int rc = drmCommandWriteRead(fd, GPD_DRM_MSM_GEM_INFO, &gi, sizeof(gi));

		say("gpu-iova", "rc %d iova 0x%llx", rc, (unsigned long long)gi.value);
		if (prot) {
			void *m = MAP_FAILED;
			int err = 0;

			check(!rc && gi.value >= PWIN_BASE &&
			      gi.value + size <= PWIN_BASE + PWIN_SIZE, "gpu-iova",
			      "the GPU address is the secure world's grant, in the window");
			gi.info = GPD_MSM_INFO_GET_OFFSET;
			gi.value = 0;
			rc = drmCommandWriteRead(fd, GPD_DRM_MSM_GEM_INFO, &gi, sizeof(gi));
			if (!rc) {
				m = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, gi.value);
				err = errno;
			}
			check(!rc && m == MAP_FAILED && err == EPERM, "neg-gem-mmap",
			      "the GEM object of the protected buffer cannot be mapped (EPERM)");
			if (m != MAP_FAILED)
				munmap(m, size);
			check(!neg_set_iova(fd), "neg-set-iova",
			      "an ordinary buffer cannot be placed in the window");
		}
	}

	dpy = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, gbm, NULL);
	if (!dpy || !eglInitialize(dpy, NULL, NULL) || !eglBindAPI(EGL_OPENGL_ES_API)) {
		say("egl", "FAIL init 0x%x", eglGetError());
		return 1;
	}
	{
		static const EGLint ca[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };

		ctx = eglCreateContext(dpy, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, ca);
		if (ctx == EGL_NO_CONTEXT ||
		    !eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) {
			say("egl", "FAIL context 0x%x", eglGetError());
			return 1;
		}
	}
	say("gl", "%s / %s", glGetString(GL_RENDERER), glGetString(GL_VERSION));
	create_image = (void *)eglGetProcAddress("eglCreateImageKHR");
	rb_storage = (void *)eglGetProcAddress("glEGLImageTargetRenderbufferStorageOES");
	{
		EGLint ia[] = {
			EGL_WIDTH, (EGLint)w, EGL_HEIGHT, (EGLint)h,
			EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_XRGB8888,
			EGL_DMA_BUF_PLANE0_FD_EXT, bfd,
			EGL_DMA_BUF_PLANE0_OFFSET_EXT, 0,
			EGL_DMA_BUF_PLANE0_PITCH_EXT, (EGLint)pitch,
			EGL_NONE,
		};

		img = create_image(dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, ia);
	}
	if (img == EGL_NO_IMAGE_KHR) {
		say("egl", "FAIL dma-buf image 0x%x", eglGetError());
		return 1;
	}
	glGenRenderbuffers(1, &rb);
	glBindRenderbuffer(GL_RENDERBUFFER, rb);
	rb_storage(GL_RENDERBUFFER, img);
	glGenFramebuffers(1, &fbo);
	glBindFramebuffer(GL_FRAMEBUFFER, fbo);
	glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb);
	if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
		say("gl", "FAIL framebuffer incomplete");
		return 1;
	}
	glViewport(0, 0, w, h);
	check(!draw(), "render", "triangle submitted, glFinish returned, no GL error");
	if (!prot) {
		/* the frame as drawn: centre (triangle), corner (clear colour) */
		GLubyte c[4] = { }, b[4] = { };

		glReadPixels(w / 2, h / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, c);
		glReadPixels(2, 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, b);
		say("readback", "centre %u,%u,%u corner %u,%u,%u", c[0], c[1], c[2],
		    b[0], b[1], b[2]);
	}

	if (headless) {
		say("shown", "not shown: no display (render only), %d s", secs);
		sleep(secs);
		say("RESULT", "%s", fails ? "FAIL" : "PASS");
		return fails ? 1 : 0;
	}
	{
		uint32_t hs[4] = { handle }, ps[4] = { pitch }, os[4] = { 0 };
		int rc = drmModeAddFB2(fd, w, h, DRM_FORMAT_XRGB8888, hs, ps, os, &fb,
				       prot ? DRM_MODE_FB_PROTECTED : 0);

		if (rc) {
			say("addfb", "FAIL %d", errno);
			return 1;
		}
		say("addfb", "ok fb %u%s", fb, prot ? " protected" : "");
	}
	{
		int rc = kms_show(fd, &k, fb);

		check(!rc, "scanout", "atomic commit of the frame on the primary plane");
		if (!rc) {
			say("shown", "for %d s", secs);
			sleep(secs);
		}
	}
	drmModeRmFB(fd, fb);
	say("RESULT", "%s", fails ? "FAIL" : "PASS");
	return fails ? 1 : 0;
}
