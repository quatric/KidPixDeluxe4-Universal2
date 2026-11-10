// AGL, OpenGL and GLU on the host's OpenGL (a legacy CGL context).
//
// An AGL context the guest points at memory with aglSetOffScreen draws into a
// framebuffer object whose colour texture mirrors that memory: the guest's
// pixels go up when the context is attached or made current, and the
// rendering comes back (rows flipped, ARGB big-endian as QuickDraw has it) on
// glFlush and glFinish. Arguments follow the PowerPC calling convention:
// integers and pointers in r3..r10 by parameter word, floating point in f1..f13.
#define GL_SILENCE_DEPRECATION
#import <AppKit/AppKit.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>
#include <OpenGL/glu.h>
#include "ppcrt.h"

#define F(i) ((float)c->f[1 + (i)].d)
#define D(i) (c->f[1 + (i)].d)

// ---- AGL -------------------------------------------------------------------------------------------

typedef struct {
	CGLPixelFormatObj pf;
	int depth, stencil;
} GPix;

typedef struct {
	CGLContextObj cgl;
	GLuint fbo, color, depth;
	int w, h;
	uint32_t base, rowbytes;
	int attached, depth16, need_upload;
	void *snap;   // the pixels as uploaded, in GL's order and format
} GCtx;

enum { MAXOBJ = 256 };
static GPix *pixes[MAXOBJ];
static GCtx *ctxs[MAXOBJ];
static uint32_t cur_ctx;   // the guest's AGLContext (0: none)

// AGL objects are small tokens: 'AGLp' / 'AGLc' with an index
static uint32_t tok(uint32_t kind, int i)
{
	uint32_t t = gcalloc(8);
	ST32(t, kind);
	ST32(t + 4, (uint32_t)i);
	return t;
}
static GPix *pix_of(uint32_t t) { return t && LD32(t) == 'AGLp' && LD32(t + 4) < MAXOBJ ? pixes[LD32(t + 4)] : NULL; }
static GCtx *ctx_of(uint32_t t) { return t && LD32(t) == 'AGLc' && LD32(t + 4) < MAXOBJ ? ctxs[LD32(t + 4)] : NULL; }

static int agl_error;

static void sh_aglChoosePixelFormat(PPC *c)
{
	// aglChoosePixelFormat(const AGLDevice *gdevs, GLint ndev, const GLint *attribs)
	GPix p = {0};
	p.depth = 0;
	for (uint32_t a = A(2); a; a += 4) {
		int32_t k = (int32_t)LD32(a);
		if (k == 0)   // AGL_NONE
			break;
		switch (k) {
		case 12: p.depth = (int)LD32(a + 4); a += 4; break;     // AGL_DEPTH_SIZE
		case 13: p.stencil = (int)LD32(a + 4); a += 4; break;   // AGL_STENCIL_SIZE
		case 2: case 3: case 7: case 8: case 9: case 10: case 11: case 14: case 15: case 16: case 17:
		case 50: case 55: case 56: case 70: case 82:
			a += 4;   // attributes with a value
			break;
		default: break;
		}
	}
	CGLPixelFormatAttribute at[] = {
		kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_Legacy,
		kCGLPFAColorSize, 24, kCGLPFAAlphaSize, 8,
		kCGLPFADepthSize, (CGLPixelFormatAttribute)(p.depth ? 24 : 0),
		kCGLPFAStencilSize, (CGLPixelFormatAttribute)(p.stencil ? 8 : 0),
		kCGLPFAAllowOfflineRenderers, 0,
	};
	GLint n = 0;
	if (CGLChoosePixelFormat(at, &p.pf, &n) != kCGLNoError || !p.pf) {
		ppc_log("aglChoosePixelFormat: no host pixel format");
		agl_error = 10002;   // AGL_BAD_PIXELFMT
		RET(0);
		return;
	}
	for (int i = 1; i < MAXOBJ; i++)
		if (!pixes[i]) {
			pixes[i] = malloc(sizeof p);
			*pixes[i] = p;
			RET(tok('AGLp', i));
			return;
		}
	CGLReleasePixelFormat(p.pf);
	RET(0);
}

static void sh_aglDestroyPixelFormat(PPC *c)
{
	GPix *p = pix_of(A(0));
	if (p) {
		CGLReleasePixelFormat(p->pf);
		pixes[LD32(A(0) + 4)] = NULL;
		free(p);
		ST32(A(0), 0);
		gfree(A(0));
	}
	RET(0);
}

static void sh_aglCreateContext(PPC *c)
{
	GPix *p = pix_of(A(0));
	GCtx *share = ctx_of(A(1));
	if (!p) {
		agl_error = 10002;
		RET(0);
		return;
	}
	CGLContextObj cgl = NULL;
	if (CGLCreateContext(p->pf, share ? share->cgl : NULL, &cgl) != kCGLNoError || !cgl) {
		ppc_log("aglCreateContext: CGLCreateContext failed");
		agl_error = 10005;   // AGL_BAD_CONTEXT
		RET(0);
		return;
	}
	for (int i = 1; i < MAXOBJ; i++)
		if (!ctxs[i]) {
			ctxs[i] = calloc(1, sizeof(GCtx));
			ctxs[i]->cgl = cgl;
			RET(tok('AGLc', i));
			return;
		}
	CGLReleaseContext(cgl);
	RET(0);
}

// the pixels of the guest's buffer into the colour texture, and back
// a 32-bit buffer is ARGB, a 16-bit one xRGB 1555, both big-endian, rows from the top. The guest's pixels go
// up before the first drawing after a flush (QuickDraw may have drawn in between); on a flush only the pixels
// the drawing changed come back, so that what QuickDraw drew meanwhile stays.
static void upload(GCtx *g)
{
	if (!g->attached || !g->base)
		return;
	g->need_upload = 0;
	size_t n = (size_t)g->w * g->h;
	glBindTexture(GL_TEXTURE_RECTANGLE_ARB, g->color);
	if (g->depth16) {
		uint16_t *t = g->snap;
		for (int y = 0; y < g->h; y++) {
			uint16_t *d = t + (size_t)(g->h - 1 - y) * g->w;
			uint32_t r = g->base + (uint32_t)y * g->rowbytes;
			for (int x = 0; x < g->w; x++)
				d[x] = (uint16_t)LD16(r + 2 * (uint32_t)x) | 0x8000;
		}
		glTexSubImage2D(GL_TEXTURE_RECTANGLE_ARB, 0, 0, 0, g->w, g->h, GL_BGRA, GL_UNSIGNED_SHORT_1_5_5_5_REV, t);
	} else {
		uint32_t *t = g->snap;
		for (int y = 0; y < g->h; y++)   // GL's rows go up from the bottom
			memcpy(t + (size_t)(g->h - 1 - y) * g->w, G(g->base + (uint32_t)y * g->rowbytes), (size_t)g->w * 4);
		glTexSubImage2D(GL_TEXTURE_RECTANGLE_ARB, 0, 0, 0, g->w, g->h, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8, t);
	}
	(void)n;
	glBindTexture(GL_TEXTURE_RECTANGLE_ARB, 0);
}

static void readback(GCtx *g)
{
	if (!g->attached || !g->base || g->need_upload)
		return;   // nothing drawn since the last flush
	glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, g->fbo);
	glPixelStorei(GL_PACK_ALIGNMENT, 2);
	glPixelStorei(GL_PACK_ROW_LENGTH, 0);
	if (g->depth16) {
		uint16_t *tmp = malloc((size_t)g->w * g->h * 2), *sn = g->snap;
		glReadPixels(0, 0, g->w, g->h, GL_BGRA, GL_UNSIGNED_SHORT_1_5_5_5_REV, tmp);
		for (int y = 0; y < g->h; y++) {
			size_t o = (size_t)(g->h - 1 - y) * g->w;
			uint32_t r = g->base + (uint32_t)y * g->rowbytes;
			for (int x = 0; x < g->w; x++)
				if ((tmp[o + x] ^ sn[o + x]) & 0x7fff)
					ST16(r + 2 * (uint32_t)x, tmp[o + x] & 0x7fff);
		}
		free(tmp);
	} else {
		uint32_t *tmp = malloc((size_t)g->w * g->h * 4), *sn = g->snap;
		glReadPixels(0, 0, g->w, g->h, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8, tmp);
		for (int y = 0; y < g->h; y++) {
			size_t o = (size_t)(g->h - 1 - y) * g->w;
			uint32_t *row = G(g->base + (uint32_t)y * g->rowbytes);
			for (int x = 0; x < g->w; x++)
				if (tmp[o + x] != sn[o + x])
					row[x] = tmp[o + x];
		}
		free(tmp);
	}
	g->need_upload = 1;
}

// before drawing: the guest's pixels, if they may have changed since the last flush
static void before_draw(void);

static void make_current(uint32_t t)
{
	GCtx *g = ctx_of(t);
	cur_ctx = g ? t : 0;
	CGLSetCurrentContext(g ? g->cgl : NULL);
	if (g && g->attached)
		glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, g->fbo);
}

static void sh_aglSetOffScreen(PPC *c)
{
	// aglSetOffScreen(ctx, width, height, rowbytes, baseaddr)
	GCtx *g = ctx_of(A(0));
	if (!g) {
		RET(0);
		return;
	}
	int w = (int)A(1), h = (int)A(2);
	uint32_t rb = A(3), base = A(4);
	int d16 = rb < (uint32_t)w * 4;
	if (d16 && rb < (uint32_t)w * 2)
		ppc_log("aglSetOffScreen: %d bytes a row for %d pixels: only 16- and 32-bit buffers are handled", rb, w);
	CGLContextObj prev = CGLGetCurrentContext();
	CGLSetCurrentContext(g->cgl);
	if (!g->fbo || g->w != w || g->h != h) {
		if (!g->fbo) {
			glGenFramebuffersEXT(1, &g->fbo);
			glGenTextures(1, &g->color);
			glGenRenderbuffersEXT(1, &g->depth);
		}
		glBindTexture(GL_TEXTURE_RECTANGLE_ARB, g->color);
		glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
		glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
		glTexImage2D(GL_TEXTURE_RECTANGLE_ARB, 0, GL_RGBA8, w, h, 0, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8, NULL);
		glBindTexture(GL_TEXTURE_RECTANGLE_ARB, 0);
		glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, g->depth);
		glRenderbufferStorageEXT(GL_RENDERBUFFER_EXT, GL_DEPTH24_STENCIL8_EXT, w, h);
		glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, g->fbo);
		glFramebufferTexture2DEXT(GL_FRAMEBUFFER_EXT, GL_COLOR_ATTACHMENT0_EXT, GL_TEXTURE_RECTANGLE_ARB, g->color, 0);
		glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_DEPTH_ATTACHMENT_EXT, GL_RENDERBUFFER_EXT, g->depth);
		glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_STENCIL_ATTACHMENT_EXT, GL_RENDERBUFFER_EXT, g->depth);
		GLenum st = glCheckFramebufferStatusEXT(GL_FRAMEBUFFER_EXT);
		if (st != GL_FRAMEBUFFER_COMPLETE_EXT)
			ppc_log("aglSetOffScreen: framebuffer incomplete (%x)", st);
		if (!g->attached || g->w != w || g->h != h)
			glViewport(0, 0, w, h);   // as AGL does on the first attach
		g->w = w;
		g->h = h;
		free(g->snap);
		g->snap = malloc((size_t)w * h * 4);
	}
	glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, g->fbo);
	g->base = base;
	g->rowbytes = rb;
	g->depth16 = d16;
	g->attached = 1;
	g->need_upload = 1;
	if (ppc_verbose > 1)
		ppc_log("aglSetOffScreen %dx%d rowbytes %u at %08x", w, h, rb, base);
	CGLSetCurrentContext(prev);
	if (cur_ctx == A(0))
		make_current(cur_ctx);
	RET(1);
}

static void sh_aglSetCurrentContext(PPC *c)
{
	GCtx *g = ctx_of(A(0));
	make_current(A(0));
	if (g)
		g->need_upload = 1;
	RET(1);
}

static void sh_aglGetCurrentContext(PPC *c) { RET(cur_ctx); }

static void sh_aglDestroyContext(PPC *c)
{
	GCtx *g = ctx_of(A(0));
	if (!g) {
		RET(0);
		return;
	}
	if (cur_ctx == A(0))
		make_current(0);
	CGLSetCurrentContext(g->cgl);
	if (g->fbo) {
		glDeleteFramebuffersEXT(1, &g->fbo);
		glDeleteTextures(1, &g->color);
		glDeleteRenderbuffersEXT(1, &g->depth);
	}
	CGLSetCurrentContext(NULL);
	CGLReleaseContext(g->cgl);
	ctxs[LD32(A(0) + 4)] = NULL;
	free(g->snap);
	free(g);
	ST32(A(0), 0);
	gfree(A(0));
	RET(1);
}

static void flush_current(void)
{
	GCtx *g = ctx_of(cur_ctx);
	if (g)
		readback(g);
}

static void sh_glFlush(PPC *c) { (void)c; glFlush(); flush_current(); }
static void sh_glFinish(PPC *c) { (void)c; glFinish(); flush_current(); }

// ---- GL ---------------------------------------------------------------------------------------------

static void before_draw(void)
{
	GCtx *g = ctx_of(cur_ctx);
	if (g && g->need_upload)
		upload(g);
}

#define ON (cur_ctx != 0)
static void sh_glBegin(PPC *c) { if (ON) { before_draw(); glBegin(A(0)); } }
static void sh_glEnd(PPC *c) { (void)c; if (ON) glEnd(); }
static void sh_glBindTexture(PPC *c) { if (ON) glBindTexture(A(0), A(1)); }
static void sh_glBlendFunc(PPC *c) { if (ON) glBlendFunc(A(0), A(1)); }
static void sh_glCallList(PPC *c) { if (ON) { before_draw(); glCallList(A(0)); } }
static void sh_glColor3f(PPC *c) { if (ON) glColor3f(F(0), F(1), F(2)); }
static void sh_glColor4f(PPC *c) { if (ON) glColor4f(F(0), F(1), F(2), F(3)); }
static void sh_glColor3ub(PPC *c) { if (ON) glColor3ub((GLubyte)A(0), (GLubyte)A(1), (GLubyte)A(2)); }
static void sh_glColor4ub(PPC *c) { if (ON) glColor4ub((GLubyte)A(0), (GLubyte)A(1), (GLubyte)A(2), (GLubyte)A(3)); }
static void sh_glColor3fv(PPC *c) { if (ON) glColor3f(LDF(A(0)), LDF(A(0) + 4), LDF(A(0) + 8)); }
static void sh_glColor4ubv(PPC *c) { if (ON) glColor4ubv(G(A(0))); }
static void sh_glColor4iv(PPC *c) { if (ON) glColor4i((GLint)LD32(A(0)), (GLint)LD32(A(0) + 4), (GLint)LD32(A(0) + 8), (GLint)LD32(A(0) + 12)); }
static void sh_glDeleteLists(PPC *c) { if (ON) glDeleteLists(A(0), (GLsizei)A(1)); }
static void sh_glDisable(PPC *c) { if (ON) glDisable(A(0)); }
static void sh_glEnable(PPC *c) { if (ON) glEnable(A(0)); }
static void sh_glEndList(PPC *c) { (void)c; if (ON) glEndList(); }
static void sh_glGenLists(PPC *c) { RET(ON ? glGenLists((GLsizei)A(0)) : 0); }
static void sh_glNewList(PPC *c) { if (ON) glNewList(A(0), A(1)); }
static void sh_glGetError(PPC *c) { RET(ON ? glGetError() : 0); }
static void sh_glLoadIdentity(PPC *c) { (void)c; if (ON) glLoadIdentity(); }
static void sh_glLoadName(PPC *c) { if (ON) glLoadName(A(0)); }
static void sh_glPushName(PPC *c) { if (ON) glPushName(A(0)); }
static void sh_glPopName(PPC *c) { (void)c; if (ON) glPopName(); }
static void sh_glMatrixMode(PPC *c) { if (ON) glMatrixMode(A(0)); }
static void sh_glOrtho(PPC *c) { if (ON) glOrtho(D(0), D(1), D(2), D(3), D(4), D(5)); }
static void sh_glPixelStorei(PPC *c) { if (ON) glPixelStorei(A(0), (GLint)A(1)); }
static void sh_glPushAttrib(PPC *c) { if (ON) glPushAttrib(A(0)); }
static void sh_glPopAttrib(PPC *c) { (void)c; if (ON) glPopAttrib(); }
static void sh_glPushMatrix(PPC *c) { (void)c; if (ON) glPushMatrix(); }
static void sh_glPopMatrix(PPC *c) { (void)c; if (ON) glPopMatrix(); }
static void sh_glRecti(PPC *c) { if (ON) { before_draw(); glRecti((GLint)A(0), (GLint)A(1), (GLint)A(2), (GLint)A(3)); } }
static void sh_glRotatef(PPC *c) { if (ON) glRotatef(F(0), F(1), F(2), F(3)); }
static void sh_glScaled(PPC *c) { if (ON) glScaled(D(0), D(1), D(2)); }
static void sh_glScalef(PPC *c) { if (ON) glScalef(F(0), F(1), F(2)); }
static void sh_glShadeModel(PPC *c) { if (ON) glShadeModel(A(0)); }
static void sh_glTexCoord1f(PPC *c) { if (ON) glTexCoord1f(F(0)); }
static void sh_glTexCoord2f(PPC *c) { if (ON) glTexCoord2f(F(0), F(1)); }
static void sh_glTexEnvf(PPC *c) { if (ON) glTexEnvf(A(0), A(1), F(0)); }
static void sh_glTexEnvi(PPC *c) { if (ON) glTexEnvi(A(0), A(1), (GLint)A(2)); }
static void sh_glTexGeni(PPC *c) { if (ON) glTexGeni(A(0), A(1), (GLint)A(2)); }
static void sh_glTexParameteri(PPC *c) { if (ON) glTexParameteri(A(0), A(1), (GLint)A(2)); }
static void sh_glTranslated(PPC *c) { if (ON) glTranslated(D(0), D(1), D(2)); }
static void sh_glTranslatef(PPC *c) { if (ON) glTranslatef(F(0), F(1), F(2)); }
static void sh_glVertex2f(PPC *c) { if (ON) glVertex2f(F(0), F(1)); }
static void sh_glVertex2i(PPC *c) { if (ON) glVertex2i((GLint)A(0), (GLint)A(1)); }
static void sh_glVertex3f(PPC *c) { if (ON) glVertex3f(F(0), F(1), F(2)); }
static void sh_glVertex3fv(PPC *c) { if (ON) glVertex3f(LDF(A(0)), LDF(A(0) + 4), LDF(A(0) + 8)); }
static void sh_glViewport(PPC *c) { if (ON) glViewport((GLint)A(0), (GLint)A(1), (GLsizei)A(2), (GLsizei)A(3)); }

static void sh_glMultMatrixd(PPC *c)
{
	GLdouble m[16];
	for (int i = 0; i < 16; i++)
		m[i] = LDD(A(0) + 8 * (uint32_t)i);
	if (ON)
		glMultMatrixd(m);
}

static void sh_glTexGendv(PPC *c)
{
	GLdouble v[4];
	int n = A(1) == GL_TEXTURE_GEN_MODE ? 1 : 4;
	for (int i = 0; i < n; i++)
		v[i] = LDD(A(2) + 8 * (uint32_t)i);
	if (ON)
		glTexGendv(A(0), A(1), v);
}

static void sh_glGenTextures(PPC *c)
{
	GLsizei n = (GLsizei)A(0);
	GLuint *t = calloc((size_t)n + 1, sizeof *t);
	if (ON)
		glGenTextures(n, t);
	for (GLsizei i = 0; i < n; i++)
		ST32(A(1) + 4 * (uint32_t)i, t[i]);
	free(t);
}

static void sh_glDeleteTextures(PPC *c)
{
	GLsizei n = (GLsizei)A(0);
	GLuint *t = calloc((size_t)n + 1, sizeof *t);
	for (GLsizei i = 0; i < n; i++)
		t[i] = LD32(A(1) + 4 * (uint32_t)i);
	if (ON)
		glDeleteTextures(n, t);
	free(t);
}

static int get_count(GLenum p)
{
	switch (p) {
	case GL_MODELVIEW_MATRIX: case GL_PROJECTION_MATRIX: case GL_TEXTURE_MATRIX: return 16;
	case GL_VIEWPORT: case GL_SCISSOR_BOX: case GL_COLOR_CLEAR_VALUE: case GL_CURRENT_COLOR:
	case GL_CURRENT_RASTER_POSITION: case GL_CURRENT_TEXTURE_COORDS: case GL_COLOR_WRITEMASK: return 4;
	case GL_DEPTH_RANGE: case GL_MAX_VIEWPORT_DIMS: case GL_LINE_WIDTH_RANGE: case GL_POINT_SIZE_RANGE: return 2;
	case GL_CURRENT_NORMAL: return 3;
	default: return 1;
	}
}

static void sh_glGetDoublev(PPC *c)
{
	GLdouble v[16] = {0};
	if (ON)
		glGetDoublev(A(0), v);
	for (int i = 0, n = get_count(A(0)); i < n; i++)
		STD(A(1) + 8 * (uint32_t)i, v[i]);
}

static void sh_glGetIntegerv(PPC *c)
{
	GLint v[16] = {0};
	if (ON)
		glGetIntegerv(A(0), v);
	for (int i = 0, n = get_count(A(0)); i < n; i++)
		ST32(A(1) + 4 * (uint32_t)i, (uint32_t)v[i]);
}

static void sh_glGetString(PPC *c)
{
	static uint32_t cache[8];
	static GLenum names[8];
	GLenum nm = A(0);
	for (int i = 0; i < 8; i++)
		if (cache[i] && names[i] == nm) {
			RET(cache[i]);
			return;
		}
	const char *s = ON ? (const char *)glGetString(nm) : NULL;
	if (!s) {
		switch (nm) {
		case GL_VENDOR: s = "Apple"; break;
		case GL_RENDERER: s = "Apple Software Renderer"; break;
		case GL_VERSION: s = "1.2 APPLE"; break;
		default: s = ""; break;
		}
	}
	for (int i = 0; i < 8; i++)
		if (!cache[i]) {
			names[i] = nm;
			cache[i] = gstrdup(s);
			RET(cache[i]);
			return;
		}
	RET(gstrdup(s));
}

// pixel data in guest memory: bytes stay as they are, packed types are swapped to host order
static int comps(GLenum f)
{
	switch (f) {
	case GL_RGBA: case GL_BGRA: return 4;
	case GL_RGB: case GL_BGR: return 3;
	case GL_LUMINANCE_ALPHA: return 2;
	default: return 1;
	}
}

static void *pixels_in(GLenum fmt, GLenum type, int w, int h, uint32_t p, void **tofree)
{
	*tofree = NULL;
	if (!p)
		return NULL;
	size_t n = (size_t)w * h;
	switch (type) {
	case GL_UNSIGNED_BYTE: case GL_BYTE: case GL_BITMAP:
		return G(p);
	case GL_UNSIGNED_INT_8_8_8_8: case GL_UNSIGNED_INT_8_8_8_8_REV: case GL_UNSIGNED_INT: case GL_INT: case GL_FLOAT: {
		size_t k = (type == GL_UNSIGNED_INT_8_8_8_8 || type == GL_UNSIGNED_INT_8_8_8_8_REV) ? n : n * (size_t)comps(fmt);
		uint32_t *b = malloc(k * 4);
		for (size_t i = 0; i < k; i++)
			b[i] = LD32(p + 4 * (uint32_t)i);
		return *tofree = b;
	}
	default: {   // 16-bit types
		size_t k = (type == GL_UNSIGNED_SHORT || type == GL_SHORT) ? n * (size_t)comps(fmt) : n;
		uint16_t *b = malloc(k * 2);
		for (size_t i = 0; i < k; i++)
			b[i] = (uint16_t)LD16(p + 2 * (uint32_t)i);
		return *tofree = b;
	}
	}
}

static void sh_glTexImage2D(PPC *c)
{
	// glTexImage2D(target, level, internalformat, width, height, border, format, type, pixels)
	void *fr;
	void *px = pixels_in(A(6), A(7), (int)A(3), (int)A(4), A(8), &fr);
	if (ON)
		glTexImage2D(A(0), (GLint)A(1), (GLint)A(2), (GLsizei)A(3), (GLsizei)A(4), (GLint)A(5), A(6), A(7), px);
	free(fr);
}

static void sh_glTexImage1D(PPC *c)
{
	// glTexImage1D(target, level, internalformat, width, border, format, type, pixels)
	void *fr;
	void *px = pixels_in(A(5), A(6), (int)A(3), 1, A(7), &fr);
	if (ON)
		glTexImage1D(A(0), (GLint)A(1), (GLint)A(2), (GLsizei)A(3), (GLint)A(4), A(5), A(6), px);
	free(fr);
}

// ---- GLU --------------------------------------------------------------------------------------------

typedef struct { void *q; } Quad;
static void *gl_objs[MAXOBJ];   // quadrics and tessellators by token

static uint32_t obj_tok(void *o, uint32_t kind)
{
	for (int i = 1; i < MAXOBJ; i++)
		if (!gl_objs[i]) {
			gl_objs[i] = o;
			return tok(kind, i);
		}
	return 0;
}
static void *obj_of(uint32_t t, uint32_t kind) { return t && LD32(t) == kind && LD32(t + 4) < MAXOBJ ? gl_objs[LD32(t + 4)] : NULL; }
static void obj_free(uint32_t t)
{
	gl_objs[LD32(t + 4)] = NULL;
	ST32(t, 0);
	gfree(t);
}

static void sh_gluNewQuadric(PPC *c) { RET(obj_tok(gluNewQuadric(), 'GLUq')); }
static void sh_gluDeleteQuadric(PPC *c)
{
	GLUquadric *q = obj_of(A(0), 'GLUq');
	if (q) {
		gluDeleteQuadric(q);
		obj_free(A(0));
	}
}
static void sh_gluDisk(PPC *c)
{
	// gluDisk(quad, double inner, double outer, GLint slices, GLint loops): the doubles fill r4..r7
	GLUquadric *q = obj_of(A(0), 'GLUq');
	if (q && ON)
		before_draw(), gluDisk(q, D(0), D(1), (GLint)A(5), (GLint)A(6));
}

// tessellators: the guest's callbacks are called through host trampolines; the
// vertex data the guest hands over are guest addresses, carried as pointers
typedef struct {
	GLUtesselator *t;
	uint32_t cb[16];   // guest callback by GLU_TESS_* - GLU_TESS_BEGIN
	uint32_t poly;     // the polygon data of gluTessBeginPolygon
	GLdouble *coords;  // host copies of the vertices of this polygon
	size_t ncoords, capcoords;
} Tess;
typedef GLvoid (*_GLUfuncptr)();
static Tess *cur_tess;   // the tessellator inside gluTessBeginPolygon .. EndPolygon

#define GA_P(p) ((uint32_t)(uintptr_t)(p))
#define CB(which) cur_tess->cb[(which) - GLU_TESS_BEGIN]
static void t_begin(GLenum e) { ppc_cb1(CB(GLU_TESS_BEGIN), e); }
static void t_begin_d(GLenum e, void *d) { ppc_cb2(CB(GLU_TESS_BEGIN_DATA), e, GA_P(d)); }
static void t_vertex(void *v) { ppc_cb1(CB(GLU_TESS_VERTEX), GA_P(v)); }
static void t_vertex_d(void *v, void *d) { ppc_cb2(CB(GLU_TESS_VERTEX_DATA), GA_P(v), GA_P(d)); }
static void t_end(void) { ppc_cb0(CB(GLU_TESS_END)); }
static void t_end_d(void *d) { ppc_cb1(CB(GLU_TESS_END_DATA), GA_P(d)); }
static void t_error(GLenum e) { ppc_cb1(CB(GLU_TESS_ERROR), e); }
static void t_error_d(GLenum e, void *d) { ppc_cb2(CB(GLU_TESS_ERROR_DATA), e, GA_P(d)); }
static void t_edge(GLboolean f) { ppc_cb1(CB(GLU_TESS_EDGE_FLAG), f); }
static void t_edge_d(GLboolean f, void *d) { ppc_cb2(CB(GLU_TESS_EDGE_FLAG_DATA), f, GA_P(d)); }
static void combine(int data, GLdouble co[3], void *vd[4], GLfloat w[4], void **out, void *pd)
{
	// combine(GLdouble coords[3], void *vertex_data[4], GLfloat weight[4], void **outData[, polygon data])
	uint32_t b = gcalloc(24 + 16 + 16 + 4);
	for (int i = 0; i < 3; i++)
		STD(b + 8 * (uint32_t)i, co[i]);
	for (int i = 0; i < 4; i++) {
		ST32(b + 24 + 4 * (uint32_t)i, GA_P(vd[i]));
		STF(b + 40 + 4 * (uint32_t)i, w[i]);
	}
	if (data)
		ppc_cb5(CB(GLU_TESS_COMBINE_DATA), b, b + 24, b + 40, b + 56, GA_P(pd));
	else
		ppc_cb4(CB(GLU_TESS_COMBINE), b, b + 24, b + 40, b + 56);
	*out = (void *)(uintptr_t)LD32(b + 56);
	gfree(b);
}
static void t_combine(GLdouble co[3], void *vd[4], GLfloat w[4], void **out) { combine(0, co, vd, w, out, NULL); }
static void t_combine_d(GLdouble co[3], void *vd[4], GLfloat w[4], void **out, void *pd) { combine(1, co, vd, w, out, pd); }

static void sh_gluNewTess(PPC *c)
{
	Tess *t = calloc(1, sizeof *t);
	t->t = gluNewTess();
	RET(obj_tok(t, 'GLUt'));
}

static void sh_gluDeleteTess(PPC *c)
{
	Tess *t = obj_of(A(0), 'GLUt');
	if (t) {
		gluDeleteTess(t->t);
		free(t->coords);
		free(t);
		obj_free(A(0));
	}
}

static void sh_gluTessCallback(PPC *c)
{
	Tess *t = obj_of(A(0), 'GLUt');
	GLenum w = A(1);
	if (!t || w < GLU_TESS_BEGIN || w > GLU_TESS_COMBINE_DATA)
		return;
	t->cb[w - GLU_TESS_BEGIN] = A(2);
	_GLUfuncptr f = NULL;
	if (A(2)) {
		switch (w) {
		case GLU_TESS_BEGIN: f = (_GLUfuncptr)t_begin; break;
		case GLU_TESS_BEGIN_DATA: f = (_GLUfuncptr)t_begin_d; break;
		case GLU_TESS_VERTEX: f = (_GLUfuncptr)t_vertex; break;
		case GLU_TESS_VERTEX_DATA: f = (_GLUfuncptr)t_vertex_d; break;
		case GLU_TESS_END: f = (_GLUfuncptr)t_end; break;
		case GLU_TESS_END_DATA: f = (_GLUfuncptr)t_end_d; break;
		case GLU_TESS_ERROR: f = (_GLUfuncptr)t_error; break;
		case GLU_TESS_ERROR_DATA: f = (_GLUfuncptr)t_error_d; break;
		case GLU_TESS_EDGE_FLAG: f = (_GLUfuncptr)t_edge; break;
		case GLU_TESS_EDGE_FLAG_DATA: f = (_GLUfuncptr)t_edge_d; break;
		case GLU_TESS_COMBINE: f = (_GLUfuncptr)t_combine; break;
		case GLU_TESS_COMBINE_DATA: f = (_GLUfuncptr)t_combine_d; break;
		}
	}
	gluTessCallback(t->t, w, f);
}

static void sh_gluTessNormal(PPC *c)
{
	Tess *t = obj_of(A(0), 'GLUt');
	if (t)
		gluTessNormal(t->t, D(0), D(1), D(2));
}

static void sh_gluTessBeginPolygon(PPC *c)
{
	Tess *t = obj_of(A(0), 'GLUt');
	if (!t)
		return;
	t->poly = A(1);
	t->ncoords = 0;
	// the vertices must stay where they are until gluTessEndPolygon: room for many
	if (t->capcoords < 3 * 65536) {
		free(t->coords);
		t->capcoords = 3 * 65536;
		t->coords = malloc(t->capcoords * sizeof *t->coords);
	}
	cur_tess = t;
	before_draw();
	gluTessBeginPolygon(t->t, (void *)(uintptr_t)A(1));
}

static void sh_gluTessBeginContour(PPC *c)
{
	Tess *t = obj_of(A(0), 'GLUt');
	if (t)
		gluTessBeginContour(t->t);
}

static void sh_gluTessVertex(PPC *c)
{
	// gluTessVertex(tess, GLdouble coords[3], void *data)
	Tess *t = obj_of(A(0), 'GLUt');
	if (!t)
		return;
	if (t->ncoords + 3 > t->capcoords) {
		ppc_log("gluTessVertex: more than %zu vertices in a polygon", t->capcoords / 3);
		return;
	}
	GLdouble *v = t->coords + t->ncoords;
	t->ncoords += 3;
	for (int i = 0; i < 3; i++)
		v[i] = LDD(A(1) + 8 * (uint32_t)i);
	gluTessVertex(t->t, v, (void *)(uintptr_t)A(2));
}

static void sh_gluTessEndContour(PPC *c)
{
	Tess *t = obj_of(A(0), 'GLUt');
	if (t)
		gluTessEndContour(t->t);
}

static void sh_gluTessEndPolygon(PPC *c)
{
	Tess *t = obj_of(A(0), 'GLUt');
	if (!t)
		return;
	Tess *prev = cur_tess;
	cur_tess = t;
	gluTessEndPolygon(t->t);
	cur_tess = prev == t ? NULL : prev;
}

static const ShimDef gl_shims[] = {
	S(aglChoosePixelFormat), S(aglDestroyPixelFormat), S(aglCreateContext), S(aglDestroyContext),
	S(aglSetOffScreen), S(aglSetCurrentContext), S(aglGetCurrentContext),
	S(glFlush), S(glFinish), S(glBegin), S(glEnd), S(glBindTexture), S(glBlendFunc), S(glCallList),
	S(glColor3f), S(glColor4f), S(glColor3ub), S(glColor4ub), S(glColor3fv), S(glColor4ubv), S(glColor4iv),
	S(glDeleteLists), S(glDisable), S(glEnable), S(glEndList), S(glGenLists), S(glNewList), S(glGetError),
	S(glLoadIdentity), S(glLoadName), S(glPushName), S(glPopName), S(glMatrixMode), S(glOrtho), S(glPixelStorei),
	S(glPushAttrib), S(glPopAttrib), S(glPushMatrix), S(glPopMatrix), S(glRecti), S(glRotatef), S(glScaled),
	S(glScalef), S(glShadeModel), S(glTexCoord1f), S(glTexCoord2f), S(glTexEnvf), S(glTexEnvi), S(glTexGeni),
	S(glTexParameteri), S(glTranslated), S(glTranslatef), S(glVertex2f), S(glVertex2i), S(glVertex3f),
	S(glVertex3fv), S(glViewport), S(glMultMatrixd), S(glTexGendv), S(glGenTextures), S(glDeleteTextures),
	S(glGetDoublev), S(glGetIntegerv), S(glGetString), S(glTexImage2D), S(glTexImage1D),
	S(gluNewQuadric), S(gluDeleteQuadric), S(gluDisk), S(gluNewTess), S(gluDeleteTess), S(gluTessCallback),
	S(gluTessNormal), S(gluTessBeginPolygon), S(gluTessBeginContour), S(gluTessVertex), S(gluTessEndContour),
	S(gluTessEndPolygon),
};
REGISTER(gl_shims)
