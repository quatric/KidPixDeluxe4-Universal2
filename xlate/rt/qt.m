// QuickTime: the Component Manager calls and the Graphics Importer, on ImageIO.
//
// The game decodes its 16-bit TGA and 8-bit GIF plates through a graphics
// importer into GWorlds of the image's own depth and reads the pixels back, so
// those two cases keep the file's exact values: TGA 16-bit pixels go into a
// 16-bit GWorld as they are, GIF indexes into an 8-bit one.
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#include "ppcrt.h"
#include "qd.h"

enum { TAG_GI = 'grip' };

typedef struct {
	uint32_t tok;
	NSData *data;
	uint32_t gworld;
	CGImageRef img;
	int w, h, depth;
	int tga;              // an uncompressed 16-bit TGA: its pixels are read directly
} GI;

static GI *gi_get(uint32_t t) { return t ? tok_get(t, TAG_GI) : NULL; }

// OpenADefaultComponent(componentType, componentSubType, ComponentInstance *)
static void sh_OpenADefaultComponent(PPC *c)
{
	if (A(0) != 'grip') {
		ppc_log("OpenADefaultComponent '%c%c%c%c' '%c%c%c%c': none", A(0) >> 24, A(0) >> 16, A(0) >> 8, A(0),
			A(1) >> 24, A(1) >> 16, A(1) >> 8, A(1));
		ST32(A(2), 0);
		return RET(-2003);   // badComponentType
	}
	GI *g = calloc(1, sizeof *g);
	g->tok = tok_new(g, 16, TAG_GI);
	ST32(A(2), g->tok);
	RET_OK(c);
}

static void gi_reset(GI *g)
{
	if (g->img)
		CGImageRelease(g->img);
	g->img = NULL;
	[g->data release];
	g->data = nil;
	g->w = g->h = g->depth = g->tga = 0;
}

static void sh_CloseComponent(PPC *c)
{
	GI *g = gi_get(A(0));
	if (g) {
		gi_reset(g);
		tok_free(g->tok);
		free(g);
	}
	RET_OK(c);
}

// the image's size and depth, decoded with ImageIO unless it is a plain 16-bit TGA
static int gi_load(GI *g)
{
	if (g->w)
		return 1;
	const uint8_t *d = g->data.bytes;
	size_t n = g->data.length;
	if (n >= 18 && d[1] == 0 && d[2] == 2 && d[16] == 16) {
		g->tga = 1;
		g->w = d[12] | d[13] << 8;
		g->h = d[14] | d[15] << 8;
		g->depth = 16;
		return 18 + (size_t)d[0] + (size_t)g->w * g->h * 2 <= n;
	}
	CGImageSourceRef src = CGImageSourceCreateWithData((CFDataRef)g->data, NULL);
	if (!src)
		return 0;
	g->img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
	CFRelease(src);
	if (!g->img)
		return 0;
	g->w = (int)CGImageGetWidth(g->img);
	g->h = (int)CGImageGetHeight(g->img);
	CGColorSpaceRef cs = CGImageGetColorSpace(g->img);
	if (cs && CGColorSpaceGetModel(cs) == kCGColorSpaceModelIndexed)
		g->depth = 8;
	else if (CGImageGetAlphaInfo(g->img) != kCGImageAlphaNone && CGImageGetAlphaInfo(g->img) != kCGImageAlphaNoneSkipLast &&
		 CGImageGetAlphaInfo(g->img) != kCGImageAlphaNoneSkipFirst)
		g->depth = 32;
	else
		g->depth = 24;
	return 1;
}

// GraphicsImportSetDataHandle(ci, Handle)
static void sh_GraphicsImportSetDataHandle(PPC *c)
{
	GI *g = gi_get(A(0));
	if (!g)
		return RET(-2002);   // badComponentInstance
	gi_reset(g);
	uint32_t h = A(1);
	g->data = [[NSData alloc] initWithBytes:G(HP(h)) length:HSize(h)];
	RET_OK(c);
}

// GraphicsImportGetImageDescription(ci, ImageDescriptionHandle *)
static void sh_GraphicsImportGetImageDescription(PPC *c)
{
	GI *g = gi_get(A(0));
	if (!g || !g->data)
		return RET(-2002);
	if (!gi_load(g)) {
		ST32(A(1), 0);
		return RET(-8969);   // codecBadDataErr
	}
	uint32_t h = NewHandleClearG(86);
	uint32_t p = HP(h);
	ST32(p, 86);                                   // idSize
	ST32(p + 4, g->tga ? 'tga ' : g->depth == 8 ? 'gif ' : 'raw ');
	ST16(p + 16, 0);                               // version
	ST32(p + 20, 'appl');
	ST16(p + 32, (uint16_t)g->w);
	ST16(p + 34, (uint16_t)g->h);
	ST32(p + 36, 72 << 16);
	ST32(p + 40, 72 << 16);
	ST16(p + 48, 1);                               // frameCount
	ST16(p + 82, (uint16_t)g->depth);
	ST16(p + 84, 0xffff);                          // clutID: none
	ST32(A(1), h);
	RET_OK(c);
}

// GraphicsImportSetGWorld(ci, CGrafPtr, GDHandle)
static void sh_GraphicsImportSetGWorld(PPC *c)
{
	GI *g = gi_get(A(0));
	if (!g)
		return RET(-2002);
	g->gworld = A(1);
	RET_OK(c);
}

// RGBA (premultiplied, host byte order R G B A) rows of the image
static uint8_t *gi_rgba(GI *g)
{
	uint8_t *buf = calloc((size_t)g->w * g->h, 4);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef cg = CGBitmapContextCreate(buf, g->w, g->h, 8, (size_t)g->w * 4, cs, kCGImageAlphaPremultipliedLast);
	CGColorSpaceRelease(cs);
	CGContextDrawImage(cg, CGRectMake(0, 0, g->w, g->h), g->img);
	CGContextRelease(cg);
	return buf;
}

// GraphicsImportDraw(ci): the image at the port's top left
static void sh_GraphicsImportDraw(PPC *c)
{
	GI *g = gi_get(A(0));
	Port *p = g ? PORT(g->gworld) : NULL;
	if (!g || !g->data || !p)
		return RET(-2002);
	if (!gi_load(g))
		return RET(-8969);
	int pw = p->bounds.right - p->bounds.left, ph = p->bounds.bottom - p->bounds.top;
	if (getenv("PPC_DBG_GI"))
		ppc_log("GraphicsImportDraw %dx%d depth %d tga %d -> port %08x %dx%d depth %d ctab %08x", g->w, g->h, g->depth, g->tga,
			p->tok, pw, ph, p->shadow ? p->sdepth : 32, p->sctab);
	int w = g->w < pw ? g->w : pw, h = g->h < ph ? g->h : ph;
	const uint8_t *d = g->data.bytes;
	if (p->shadow && p->sdepth == 16) {
		port_shadow_sync(p, 1);
		if (g->tga) {
			int top = (d[17] & 0x20) != 0;
			const uint8_t *px = d + 18 + d[0];
			for (int y = 0; y < h; y++) {
				const uint8_t *row = px + (size_t)(top ? y : g->h - 1 - y) * g->w * 2;
				uint32_t o = p->shadow + (uint32_t)(y * p->srow);
				for (int x = 0; x < w; x++)
					ST16(o + 2 * x, (uint16_t)((row[2 * x] | row[2 * x + 1] << 8) & 0x7fff));
			}
		} else {
			uint8_t *buf = gi_rgba(g);
			for (int y = 0; y < h; y++) {
				uint32_t o = p->shadow + (uint32_t)(y * p->srow);
				for (int x = 0; x < w; x++) {
					const uint8_t *s = buf + ((size_t)y * g->w + x) * 4;
					ST16(o + 2 * x, (uint16_t)((s[0] >> 3) << 10 | (s[1] >> 3) << 5 | s[2] >> 3));
				}
			}
			free(buf);
		}
		p->shadow_state = 2;
		return RET_OK(c);
	}
	if (p->shadow && p->sdepth == 8 && g->img && g->depth == 8) {
		// the indexes as they are (the game gives the GWorld the image's own colors)
		port_shadow_sync(p, 1);
		CFDataRef raw = CGDataProviderCopyData(CGImageGetDataProvider(g->img));
		size_t bpr = CGImageGetBytesPerRow(g->img);
		const uint8_t *s = CFDataGetBytePtr(raw);
		for (int y = 0; y < h; y++)
			memcpy(G(p->shadow + (uint32_t)(y * p->srow)), s + (size_t)y * bpr, (size_t)w);
		CFRelease(raw);
		p->shadow_state = 2;
		return RET_OK(c);
	}
	// any other depth: 32-bit pixels (bytes A R G B), which QuickDraw converts for a smaller GWorld
	port_shadow_sync(p, 0);
	if (g->tga) {
		int top = (d[17] & 0x20) != 0;
		const uint8_t *px = d + 18 + d[0];
		for (int y = 0; y < h; y++) {
			const uint8_t *row = px + (size_t)(top ? y : g->h - 1 - y) * g->w * 2;
			uint32_t *o = G(p->pix + (uint32_t)(y * p->rowBytes));
			for (int x = 0; x < w; x++) {
				int v = row[2 * x] | row[2 * x + 1] << 8, r = (v >> 10) & 31, gg = (v >> 5) & 31, b = v & 31;
				o[x] = PIXV(r << 3 | r >> 2, gg << 3 | gg >> 2, b << 3 | b >> 2);
			}
		}
	} else {
		uint8_t *buf = gi_rgba(g);
		for (int y = 0; y < h; y++) {
			uint32_t *o = G(p->pix + (uint32_t)(y * p->rowBytes));
			for (int x = 0; x < w; x++) {
				const uint8_t *s = buf + ((size_t)y * g->w + x) * 4;
				o[x] = (uint32_t)s[3] | (uint32_t)s[0] << 8 | (uint32_t)s[1] << 16 | (uint32_t)s[2] << 24;
			}
		}
		free(buf);
	}
	if (p->shadow) {
		// into the guest's pixels now: the game may hold on to the base address it had before
		p->shadow_state = 0;
		port_shadow_sync(p, 1);
	}
	RET_OK(c);
}

static const ShimDef qt_shims[] = {
	S(OpenADefaultComponent), S(CloseComponent), S(GraphicsImportSetDataHandle),
	S(GraphicsImportGetImageDescription), S(GraphicsImportSetGWorld), S(GraphicsImportDraw),
};
REGISTER(qt_shims)
