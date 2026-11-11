// QuickTime atom containers and video effects: the slide show's transitions.
//
// A transition is a QuickTime effect: the game reads an effect description
// (an atom container, Data/Quicktimefx/*.qfx), adds the two source images
// and runs it through a decompression sequence, a frame at a time, into a
// GWorld. Here the sequence draws the effect itself: the SMPTE wipes and
// irises, dissolve, push, slide, explode/implode and zoom.
//
// Atom containers keep QuickTime's own format in their handle: a 12-byte
// header, then the root 'sean' atom; an atom is size, type, id, a reserved
// short, its child count and a reserved long (20 bytes), then its children
// or its data. A QTAtom is the atom's offset in the handle.
#import <Foundation/Foundation.h>
#include <math.h>
#include "ppcrt.h"
#include "qd.h"

// ---- atom containers ------------------------------------------------------------------------------------

enum { ATOM_HDR = 20, ROOT = 12 };

static uint32_t at_size(uint32_t h, uint32_t a) { return LD32(HP(h) + a); }
static uint32_t at_type(uint32_t h, uint32_t a) { return LD32(HP(h) + a + 4); }
static uint32_t at_id(uint32_t h, uint32_t a) { return LD32(HP(h) + a + 8); }
static int at_kids(uint32_t h, uint32_t a) { return (int)LD16(HP(h) + a + 14); }
static uint32_t at_parent(uint32_t parent) { return parent ? parent : ROOT; }

static int container_ok(uint32_t h)
{
	return is_handle(h) && HP(h) && HSize(h) >= ROOT + ATOM_HDR && at_type(h, ROOT) == 'sean';
}

// QTNewAtomContainer(QTAtomContainer *)
static void sh_QTNewAtomContainer(PPC *c)
{
	uint32_t h = NewHandleClearG(ROOT + ATOM_HDR);
	uint32_t p = HP(h);
	ST32(p + ROOT, ATOM_HDR);
	ST32(p + ROOT + 4, 'sean');
	ST32(p + ROOT + 8, 1);
	if (A(0))
		ST32(A(0), h);
	RET_OK(c);
}
static void sh_QTDisposeAtomContainer(PPC *c) { if (is_handle(A(0))) DisposeHandleG(A(0)); RET_OK(c); }
static void sh_QTLockContainer(PPC *c) { RET_OK(c); }
static void sh_QTUnlockContainer(PPC *c) { RET_OK(c); }

// the n-th (1-based) child of parent of the type (0 any), or 0
static uint32_t child(uint32_t h, uint32_t parent, uint32_t type, int n, int *count)
{
	parent = at_parent(parent);
	uint32_t end = parent + at_size(h, parent), a = parent + ATOM_HDR;
	int k = 0, kids = at_kids(h, parent);
	uint32_t hit = 0;
	for (int i = 0; i < kids && a + ATOM_HDR <= end; i++) {
		uint32_t sz = at_size(h, a);
		if (sz < ATOM_HDR)
			break;
		if (!type || at_type(h, a) == type) {
			k++;
			if (k == n)
				hit = a;
		}
		a += sz;
	}
	if (count)
		*count = k;
	return hit;
}

// QTFindChildByID(container, parent, type, QTAtomID id, short *index): QTAtom
static void sh_QTFindChildByID(PPC *c)
{
	uint32_t h = A(0);
	if (!container_ok(h))
		return RET(0);
	int n;
	child(h, A(1), A(2), 0, &n);
	for (int i = 1; i <= n; i++) {
		uint32_t a = child(h, A(1), A(2), i, NULL);
		if (at_id(h, a) == A(3)) {
			if (A(4))
				ST16(A(4), (uint32_t)i);
			return RET(a);
		}
	}
	RET(0);
}
// QTFindChildByIndex(container, parent, type, short index, QTAtomID *id): QTAtom
static void sh_QTFindChildByIndex(PPC *c)
{
	uint32_t h = A(0);
	uint32_t a = container_ok(h) ? child(h, A(1), A(2), (int16_t)A(3), NULL) : 0;
	if (a && A(4))
		ST32(A(4), at_id(h, a));
	RET(a);
}
// QTCountChildrenOfType(container, parent, type): short
static void sh_QTCountChildrenOfType(PPC *c)
{
	int n = 0;
	if (container_ok(A(0)))
		child(A(0), A(1), A(2), 0, &n);
	RET((uint32_t)n);
}
// QTGetAtomDataPtr(container, atom, long *dataSize, Ptr *atomData)
static void sh_QTGetAtomDataPtr(PPC *c)
{
	uint32_t h = A(0), a = A(1);
	if (!container_ok(h) || !a || a + ATOM_HDR > HSize(h))
		return RET((uint32_t)-2153);   // invalidAtomErr
	if (A(2))
		ST32(A(2), at_size(h, a) - ATOM_HDR);
	if (A(3))
		ST32(A(3), HP(h) + a + ATOM_HDR);
	RET_OK(c);
}
// QTCopyAtomDataToPtr(container, atom, Boolean sizeOrLessOK, long size, void *ptr, long *actualSize)
static void sh_QTCopyAtomDataToPtr(PPC *c)
{
	uint32_t h = A(0), a = A(1);
	if (!container_ok(h) || !a)
		return RET((uint32_t)-2153);
	uint32_t n = at_size(h, a) - ATOM_HDR;
	if (n > A(3) && !(A(2) & 0xff))
		return RET((uint32_t)-2152);
	if (n > A(3))
		n = A(3);
	memmove(G(A(4)), G(HP(h) + a + ATOM_HDR), n);
	if (A(5))
		ST32(A(5), n);
	RET_OK(c);
}

// the atoms from the root down to target (the target last); returns the depth
static int path_to(uint32_t h, uint32_t from, uint32_t target, uint32_t *path, int depth)
{
	path[depth] = from;
	if (from == target)
		return depth + 1;
	if (depth >= 31 || !at_kids(h, from))
		return 0;
	uint32_t end = from + at_size(h, from), a = from + ATOM_HDR;
	for (int i = 0; i < at_kids(h, from) && a + ATOM_HDR <= end; i++) {
		uint32_t sz = at_size(h, a);
		if (sz < ATOM_HDR)
			break;
		if (target >= a && target < a + sz) {
			int d = path_to(h, a, target, path, depth + 1);
			if (d)
				return d;
		}
		a += sz;
	}
	return 0;
}

// QTInsertChild(container, parent, type, QTAtomID id, short index, long dataSize, void *data, QTAtom *newAtom)
static void sh_QTInsertChild(PPC *c)
{
	uint32_t h = A(0), parent = at_parent(A(1)), type = A(2), id = A(3), size = A(5), data = A(6);
	int index = (int16_t)A(4);
	if (!container_ok(h))
		return RET((uint32_t)-2153);
	uint32_t path[32];
	int depth = path_to(h, ROOT, parent, path, 0);
	if (!depth)
		return RET((uint32_t)-2153);
	int n;
	child(h, parent, 0, 0, &n);
	if (!id) {   // a unique id among the children of that type
		int k;
		child(h, parent, type, 0, &k);
		for (int i = 1; i <= k; i++) {
			uint32_t a = child(h, parent, type, i, NULL);
			if (at_id(h, a) >= id)
				id = at_id(h, a) + 1;
		}
		if (!id)
			id = 1;
	}
	uint32_t at = index >= 1 && index <= n ? child(h, parent, 0, index, NULL) : parent + at_size(h, parent);
	uint32_t add = ATOM_HDR + size, old = HSize(h);
	HSetSize(h, old + add);
	uint32_t p = HP(h);
	memmove(G(p + at + add), G(p + at), old - at);
	memset(G(p + at), 0, ATOM_HDR);
	ST32(p + at, add);
	ST32(p + at + 4, type);
	ST32(p + at + 8, id);
	if (size)
		memmove(G(p + at + ATOM_HDR), G(data), size);
	for (int i = 0; i < depth; i++)
		ST32(p + path[i], LD32(p + path[i]) + add);
	ST16(p + parent + 14, LD16(p + parent + 14) + 1);
	if (A(7))
		ST32(A(7), at);
	RET_OK(c);
}

// ---- time bases -----------------------------------------------------------------------------------------

typedef struct { uint32_t tok; int32_t value, scale, rate; } TB;
static TB *TBASE(uint32_t t) { return t ? tok_get(t, 'tbas') : NULL; }

static void sh_NewTimeBase(PPC *c)
{
	TB *t = calloc(1, sizeof *t);
	t->tok = tok_new(t, 16, 'tbas');
	t->scale = 600;
	RET(t->tok);
}
static void sh_DisposeTimeBase(PPC *c)
{
	TB *t = TBASE(A(0));
	if (t) {
		tok_free(t->tok);
		free(t);
	}
}
static void sh_SetTimeBaseRate(PPC *c) { TB *t = TBASE(A(0)); if (t) t->rate = (int32_t)A(1); }
// SetTimeBaseValue(tb, TimeValue, TimeScale)
static void sh_SetTimeBaseValue(PPC *c)
{
	TB *t = TBASE(A(0));
	if (t) {
		t->value = (int32_t)A(1);
		t->scale = (int32_t)A(2) > 0 ? (int32_t)A(2) : 600;
	}
}

// ---- image descriptions ---------------------------------------------------------------------------------

// what the game's image descriptions describe: the PixMap's port
static NSMutableDictionary<NSNumber *, NSNumber *> *desc_port;

static void put_desc(uint32_t h, uint32_t ctype, int w, int ht, int depth)
{
	HSetSize(h, 86);
	uint32_t d = HP(h);
	memset(G(d), 0, 86);
	ST32(d, 86);
	ST32(d + 4, ctype);
	ST16(d + 16, 1);
	ST32(d + 20, 'appl');
	ST32(d + 28, 0x200);
	ST16(d + 32, (uint32_t)w);
	ST16(d + 34, (uint32_t)ht);
	ST32(d + 36, 72 << 16);
	ST32(d + 40, 72 << 16);
	ST16(d + 48, 1);
	ST16(d + 82, (uint32_t)depth);
	ST16(d + 84, 0xffff);
}

// MakeImageDescriptionForPixMap(PixMapHandle, ImageDescriptionHandle *)
static void sh_MakeImageDescriptionForPixMap(PPC *c)
{
	uint32_t pmh = A(0), pm = is_handle(pmh) ? HP(pmh) : 0;
	if (!pm)
		return RET((uint32_t)-50);
	QRect b = RECT(pm + 6);
	int depth = (int)LD16(pm + 32);
	uint32_t h = NewHandleClearG(86);
	put_desc(h, 'raw ', b.right - b.left, b.bottom - b.top, depth);
	ST32(HP(h) + 44, (uint32_t)((LD16(pm + 4) & 0x3fff) * (b.bottom - b.top)));
	Port *p = port_of_bits(pm);
	if (!desc_port)
		desc_port = [NSMutableDictionary new];
	desc_port[@(h)] = @(p ? p->tok : 0);
	ST32(A(1), h);
	RET_OK(c);
}
// MakeImageDescriptionForEffect(OSType effectType, ImageDescriptionHandle *)
static void sh_MakeImageDescriptionForEffect(PPC *c)
{
	uint32_t h = NewHandleClearG(86);
	put_desc(h, A(0), 0, 0, 24);
	ST32(A(1), h);
	RET_OK(c);
}

// ---- effect sequences -----------------------------------------------------------------------------------

typedef struct {
	uint32_t type;     // 'srcA' 'srcB'
	uint32_t port;     // the source's GWorld, when known
	uint32_t data;     // its pixels as the game gave them
	int w, h, depth, rowBytes;
} Src;

typedef struct {
	uint32_t tok;
	uint32_t port;     // the destination
	QRect dst;
	uint32_t timebase;
	Src src[4];
	int nsrc;
} Seq;

static Seq *SEQ(uint32_t t) { return t ? tok_get(t, 'iseq') : NULL; }

// a QTAtom's data in an effect description (the root's child of that type), or NULL
static const uint8_t *fx_param(const uint8_t *d, uint32_t n, uint32_t type, uint32_t *len)
{
	if (n < ROOT + ATOM_HDR)
		return NULL;
	uint32_t a = ROOT + ATOM_HDR, end = ROOT + OSReadBigInt32(d, ROOT);
	if (end > n)
		end = n;
	while (a + ATOM_HDR <= end) {
		uint32_t sz = OSReadBigInt32(d, a);
		if (sz < ATOM_HDR || a + sz > end)
			break;
		if (OSReadBigInt32(d, a + 4) == type) {
			if (len)
				*len = sz - ATOM_HDR;
			return d + a + ATOM_HDR;
		}
		a += sz;
	}
	return NULL;
}
static int32_t fx_int(const uint8_t *d, uint32_t n, uint32_t type, int32_t def)
{
	uint32_t len = 0;
	const uint8_t *p = fx_param(d, n, type, &len);
	return p && len >= 4 ? (int32_t)OSReadBigInt32(p, 0) : def;
}

static QRect mat_rect(uint32_t m, QRect r)
{
	if (!m)
		return r;
	double a = (int32_t)LD32(m) / 65536.0, dd = (int32_t)LD32(m + 16) / 65536.0;
	double tx = (int32_t)LD32(m + 24) / 65536.0, ty = (int32_t)LD32(m + 28) / 65536.0;
	return (QRect){(int16_t)lround(r.top * dd + ty), (int16_t)lround(r.left * a + tx), (int16_t)lround(r.bottom * dd + ty),
		(int16_t)lround(r.right * a + tx)};
}

// DecompressSequenceBeginS(ImageSequence *, ImageDescriptionHandle, Ptr data, long dataSize, CGrafPtr port, GDHandle,
//                          const Rect *srcRect, MatrixRecordPtr, short mode, RgnHandle mask, CodecFlags, CodecQ, DecompressorComponent)
static void sh_DecompressSequenceBeginS(PPC *c)
{
	Seq *s = calloc(1, sizeof *s);
	s->tok = tok_new(s, 16, 'iseq');
	s->port = A(4) ? A(4) : (qd_port ? qd_port->tok : 0);
	uint32_t desc = is_handle(A(1)) ? HP(A(1)) : 0;
	QRect sr = A(6) ? RECT(A(6)) : (QRect){0, 0, desc ? (int16_t)LD16(desc + 34) : 0, desc ? (int16_t)LD16(desc + 32) : 0};
	Port *p = PORT(s->port);
	if ((sr.right <= sr.left || sr.bottom <= sr.top) && p)
		sr = p->portRect;
	s->dst = mat_rect(A(7), sr);
	if (getenv("PPC_DBG_FX"))
		ppc_log("DecompressSequenceBeginS '%c%c%c%c' -> port %08x %d,%d,%d,%d", desc ? LD8(desc + 4) : '?', desc ? LD8(desc + 5) : '?',
			desc ? LD8(desc + 6) : '?', desc ? LD8(desc + 7) : '?', s->port, s->dst.top, s->dst.left, s->dst.bottom, s->dst.right);
	ST32(A(0), s->tok);
	RET_OK(c);
}
static void sh_CDSequenceEnd(PPC *c)
{
	Seq *s = SEQ(A(0));
	if (s) {
		tok_free(s->tok);
		free(s);
	}
	RET_OK(c);
}
static void sh_CDSequenceSetTimeBase(PPC *c)
{
	Seq *s = SEQ(A(0));
	if (s)
		s->timebase = A(1);
	RET_OK(c);
}
// CDSequenceNewDataSource(ImageSequence, ImageSequenceDataSource *, OSType sourceType, long inputNumber, Handle desc, ...)
static void sh_CDSequenceNewDataSource(PPC *c)
{
	Seq *s = SEQ(A(0));
	if (!s || s->nsrc == 4)
		return RET((uint32_t)-50);
	Src *r = &s->src[s->nsrc];
	r->type = A(2);
	uint32_t d = is_handle(A(4)) ? HP(A(4)) : 0;
	if (d) {
		r->w = (int16_t)LD16(d + 32);
		r->h = (int16_t)LD16(d + 34);
		r->depth = (int16_t)LD16(d + 82);
		r->rowBytes = r->h ? (int)(LD32(d + 44) / (uint32_t)r->h) : 0;
	}
	r->port = desc_port[@(A(4))].unsignedIntValue;
	ST32(A(1), s->tok << 4 | (uint32_t)s->nsrc);   // the sequence and the source's index
	s->nsrc++;
	RET_OK(c);
}
static Src *source(uint32_t id, Seq **sp)
{
	Seq *s = SEQ(id >> 4);
	if (sp)
		*sp = s;
	return s && (int)(id & 15) < s->nsrc ? &s->src[id & 15] : NULL;
}
// CDSequenceSetSourceData(ImageSequenceDataSource, void *data, long dataSize)
static void sh_CDSequenceSetSourceData(PPC *c)
{
	Src *r = source(A(0), NULL);
	if (r)
		r->data = A(1);
	RET_OK(c);
}
static void sh_CDSequenceDisposeDataSource(PPC *c) { RET_OK(c); }

// a source's pixel at (x, y) of its own, as a host word of bytes A R G B (PIXV)
typedef struct { const uint32_t *pix; int w, h, row; } Raster;

static Raster raster(Src *r, uint32_t **own)
{
	Raster ra = {0};
	*own = NULL;
	Port *p = r->port ? PORT(r->port) : NULL;
	if (p) {
		port_shadow_sync(p, 0);
		ra.pix = (const uint32_t *)G(p->pix);
		ra.w = p->bounds.right - p->bounds.left;
		ra.h = p->bounds.bottom - p->bounds.top;
		ra.row = p->rowBytes / 4;
		return ra;
	}
	if (!r->data || r->w <= 0 || r->h <= 0)
		return ra;
	uint32_t *o = malloc((size_t)r->w * r->h * 4);
	for (int y = 0; y < r->h; y++)
		for (int x = 0; x < r->w; x++) {
			uint32_t v;
			if (r->depth == 16) {
				uint32_t q = LD16(r->data + (uint32_t)(y * r->rowBytes + x * 2));
				int rr = (q >> 10) & 31, gg = (q >> 5) & 31, bb = q & 31;
				v = PIXV(rr << 3 | rr >> 2, gg << 3 | gg >> 2, bb << 3 | bb >> 2);
			} else
				v = *(const uint32_t *)G(r->data + (uint32_t)(y * r->rowBytes + x * 4)) | 0xff;
			o[(size_t)y * r->w + x] = v;
		}
	*own = o;
	ra.pix = o;
	ra.w = r->w;
	ra.h = r->h;
	ra.row = r->w;
	return ra;
}
static inline uint32_t rpx(const Raster *r, int x, int y)
{
	if (!r->pix || r->w <= 0 || r->h <= 0)
		return PIXV(0, 0, 0);
	if (x < 0) x = 0;
	if (y < 0) y = 0;
	if (x >= r->w) x = r->w - 1;
	if (y >= r->h) y = r->h - 1;
	return r->pix[(size_t)y * r->row + x];
}
static inline uint32_t mix(uint32_t a, uint32_t b, double t)
{
	if (t <= 0)
		return a;
	if (t >= 1)
		return b;
	int k = (int)(t * 256);
	uint32_t r = 0;
	for (int sh = 8; sh < 32; sh += 8) {
		int ca = (a >> sh) & 255, cb = (b >> sh) & 255;
		r |= (uint32_t)((ca * (256 - k) + cb * k) >> 8) << sh;
	}
	return r | 0xff;
}

// SMPTE wipes: the order in which a point (u, v in 0..1) is uncovered, 0..1
static double smpte(int id, double u, double v, int reps_h, int reps_v)
{
	if (reps_h > 1)
		u = fmod(u * reps_h, 1.0);
	if (reps_v > 1)
		v = fmod(v * reps_v, 1.0);
	double dx = u - 0.5, dy = v - 0.5, r = sqrt(dx * dx + dy * dy) / 0.7072;
	double ang = atan2(dx, -dy) / (2 * M_PI);   // 0 at 12 o'clock, clockwise
	if (ang < 0)
		ang += 1;
	switch (id) {
	case 1: return u;                                       // left to right
	case 2: return v;                                       // top to bottom
	case 3: return 1 - u;
	case 4: return 1 - v;
	case 21: return fabs(dx) * 2;                           // barn door, from the middle
	case 22: return fabs(dy) * 2;
	case 41: return (u + v) / 2;                            // diagonal
	case 42: return (1 - u + v) / 2;
	case 45: case 46: case 47: return fabs(dx) + fabs(dy);  // diamond barn doors
	case 74: {                                              // jaws: a zigzag closing from top and bottom
		double z = fabs(fmod(u * 8, 2.0) - 1) * 0.12;
		return 1 - fabs(dy) * 2 + z;
	}
	case 101: return fmax(fabs(dx), fabs(dy)) * 2;          // box iris
	case 102: return fabs(dx) + fabs(dy);                   // diamond iris
	case 119: return r;                                     // circle iris
	case 128: {                                             // five-point star
		double a = atan2(dy, dx), k = 0.62 + 0.38 * fabs(cos(2.5 * a));
		return r / k * 0.85;
	}
	case 130: {                                             // heart
		double x = dx * 2.2, y = -dy * 2.2 + 0.25;
		double q = x * x + y * y - 1;
		double f = q * q * q - x * x * y * y * y;
		return f <= 0 ? sqrt(x * x + y * y) * 0.5 : 0.5 + sqrt(x * x + y * y) * 0.5;
	}
	case 201: return ang;                                   // clock
	case 207: return fmod(ang * 4, 1.0);                    // windmill, four blades
	case 223: {                                             // wiper: from the left around the bottom middle
		double a = atan2(1 - v, u - 0.5) / M_PI;            // 1 at the left, 0 at the right
		return 1 - a;
	}
	case 231: {                                             // spotlight: a fan from the top middle
		double a = fabs(atan2(u - 0.5, v + 0.001)) / (M_PI / 2);
		return a;
	}
	case 301: {                                             // lawnmower: rows back and forth
		int rows = 8;
		int row = (int)(v * rows);
		if (row >= rows) row = rows - 1;
		double along = row & 1 ? 1 - u : u;
		return (row + along) / rows;
	}
	case 310: {                                             // spiral: rings from the outside in
		double ring = fmax(fabs(dx), fabs(dy)) * 2;
		return (1 - ring) * 0.85 + ang * 0.15;
	}
	case 350:                                               // waterfall: top down, staggered
		return v * 0.75 + fmod(u * 6, 1.0) * 0.25;
	}
	return u;
}

// an effect description's parameters
typedef struct {
	uint32_t what;
	int wp, soft, hr, vr, from, angl;
} FxP;
static FxP fx_params(const uint8_t *d, uint32_t n)
{
	return (FxP){(uint32_t)fx_int(d, n, 'what', 'dslv'), fx_int(d, n, 'wpID', 1), fx_int(d, n, 'soft', 0), fx_int(d, n, 'hori', 1),
		fx_int(d, n, 'vert', 1), fx_int(d, n, 'from', 1), fx_int(d, n, 'angl', 0)};
}

// a pixel of an effect between A and B at t (0 to 1), at (lx, ly) of a w x h frame
static uint32_t fx_px(const FxP *P, const Raster *pA, const Raster *pB, int lx, int ly, int w, int h, double t)
{
	Raster A = *pA, B = *pB;
	uint32_t what = P->what;
	int wp = P->wp, hr = P->hr, vr = P->vr;
	double edge = P->soft ? 0.04 : 0;
	double u = (lx + 0.5) / w, v = (ly + 0.5) / h;
	int ax = lx * A.w / w, ay = ly * A.h / h, bx = lx * B.w / w, by = ly * B.h / h;
	uint32_t px;
	switch (what) {
	case 'smpt': case 'smp2': case 'smp3': case 'smp4': {
		double o = smpte(wp, u, v, hr, vr);
		double k = edge ? (t * (1 + edge) - o) / edge : (o < t ? 1 : 0);
		px = mix(rpx(&A, ax, ay), rpx(&B, bx, by), k);
		break;
	}
	case 'push': {   // B pushes A out to the right ('from' 1: the left)
		int from = P->from;
		int off = (int)lround(t * w), offy = (int)lround(t * h);
		if (from == 1 || from == 0)
			px = lx < off ? rpx(&B, (lx - off + w) * B.w / w, by) : rpx(&A, (lx - off) * A.w / w, ay);
		else if (from == 2)
			px = lx >= w - off ? rpx(&B, (lx - (w - off)) * B.w / w, by) : rpx(&A, (lx + off) * A.w / w, ay);
		else if (from == 3)
			px = ly < offy ? rpx(&B, bx, (ly - offy + h) * B.h / h) : rpx(&A, ax, (ly - offy) * A.h / h);
		else
			px = ly >= h - offy ? rpx(&B, bx, (ly - (h - offy)) * B.h / h) : rpx(&A, ax, (ly + offy) * A.h / h);
		break;
	}
	case 'slid': {   // B slides in over A; the angle is the direction it moves (0 down, 90 left, 180 up, 270 right)
		int a = (int)(P->angl >> 16) % 360;
		int off = (int)lround((1 - t) * (a == 90 || a == 270 ? w : h));
		int sx = lx, sy = ly;
		if (a == 0) sy = ly + off;
		else if (a == 90) sx = lx - off;
		else if (a == 180) sy = ly - off;
		else sx = lx + off;
		px = sx >= 0 && sx < w && sy >= 0 && sy < h ? rpx(&B, sx * B.w / w, sy * B.h / h) : rpx(&A, ax, ay);
		break;
	}
	case 'xplo': case 'zoom': {   // B grows out of the middle
		double sc = t < 0.001 ? 0.001 : t;
		double fx = (u - 0.5) / sc + 0.5, fy = (v - 0.5) / sc + 0.5;
		px = fx >= 0 && fx < 1 && fy >= 0 && fy < 1 ? rpx(&B, (int)(fx * B.w), (int)(fy * B.h)) : rpx(&A, ax, ay);
		break;
	}
	case 'mplo': {   // A shrinks into the middle
		double sc = 1 - t;
		double fx = sc > 0.001 ? (u - 0.5) / sc + 0.5 : -1, fy = sc > 0.001 ? (v - 0.5) / sc + 0.5 : -1;
		px = fx >= 0 && fx < 1 && fy >= 0 && fy < 1 ? rpx(&A, (int)(fx * A.w), (int)(fy * A.h)) : rpx(&B, bx, by);
		break;
	}
	case 'matt':     // a matte wipe: upwards
		px = mix(rpx(&A, ax, ay), rpx(&B, bx, by), (1 - v) < t ? 1 : 0);
		break;
	default:         // 'dslv' and the rest: a cross-dissolve
		px = mix(rpx(&A, ax, ay), rpx(&B, bx, by), t);
		break;
	}
	return px;
}

// an effect between two frames (PIXV pixels) at t, into out (w x h): the movies made in memory use it
void fx_compose(const uint8_t *d, uint32_t n, double t, const uint32_t *a, int aw, int ah, const uint32_t *b, int bw, int bh, uint32_t *out,
	int w, int h)
{
	Raster A = {a, aw, ah, aw}, B = {b, bw, bh, bw};
	FxP P = fx_params(d, n);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++)
			out[(size_t)y * w + x] = fx_px(&P, &A, &B, x, y, w, h, t);
}

static void render(Seq *s, const uint8_t *d, uint32_t n, double t)
{
	Port *p = PORT(s->port);
	if (!p)
		return;
	Src *sa = NULL, *sb = NULL;
	for (int i = 0; i < s->nsrc; i++) {
		if (s->src[i].type == 'srcA')
			sa = &s->src[i];
		else if (s->src[i].type == 'srcB')
			sb = &s->src[i];
	}
	if (!sa && s->nsrc)
		sa = &s->src[0];
	if (!sb && s->nsrc > 1)
		sb = &s->src[1];
	uint32_t *oa, *ob;
	Raster A = sa ? raster(sa, &oa) : (Raster){0}, B = sb ? raster(sb, &ob) : (Raster){0};
	if (!sa)
		oa = NULL;
	if (!sb)
		ob = NULL;
	FxP P = fx_params(d, n);
	uint32_t what = P.what;
	int wp = P.wp;
	QRect r = s->dst;
	int w = r.right - r.left, h = r.bottom - r.top;
	if (w <= 0 || h <= 0)
		return;
	if (getenv("PPC_DBG_FX"))
		ppc_log("effect '%c%c%c%c' %d at %.2f: A %dx%d B %dx%d -> %dx%d", what >> 24, what >> 16, what >> 8, what, wp, t, A.w, A.h, B.w, B.h, w, h);
	port_shadow_sync(p, 0);
	for (int y = r.top; y < r.bottom; y++) {
		if (y < p->bounds.top || y >= p->bounds.bottom)
			continue;
		uint32_t *row = PIXP(p, p->bounds.left, y) - p->bounds.left;
		for (int x = r.left; x < r.right; x++) {
			if (x < p->bounds.left || x >= p->bounds.right)
				continue;
			int lx = x - r.left, ly = y - r.top;
			uint32_t px = fx_px(&P, &A, &B, lx, ly, w, h, t);
			row[x] = px;
		}
	}
	free(oa);
	free(ob);
	if (p->shadow) {
		p->shadow_state = 0;
		port_shadow_sync(p, 1);
	}
	qd_dirty(p, r);
}

// DecompressSequenceFrameWhen(ImageSequence, Ptr data, long dataSize, CodecFlags inFlags, CodecFlags *outFlags,
//                             ICMCompletionProcRecordPtr, const ICMFrameTimeRecord *frameTime)
static void sh_DecompressSequenceFrameWhen(PPC *c)
{
	Seq *s = SEQ(A(0));
	if (!s)
		return RET((uint32_t)-50);
	double t = 1;
	uint32_t ft = A(6);
	if (ft) {
		// value (wide), scale, base, duration, rate, recordSize, frameNumber, flags, virtualStartTime (wide), virtualDuration
		int32_t value = (int32_t)LD32(ft + 4), dur = (int32_t)LD32(ft + 16);
		if (LD32(ft + 32) & 1) {
			value -= (int32_t)LD32(ft + 40);
			dur = (int32_t)LD32(ft + 44);
		}
		t = dur > 0 ? (double)value / dur : 1;
	} else {
		TB *tb = TBASE(s->timebase);
		if (tb)
			t = (double)tb->value / tb->scale;
	}
	if (t < 0) t = 0;
	if (t > 1) t = 1;
	uint32_t n = A(2);
	render(s, (const uint8_t *)G(A(1)), n, t);
	if (A(4))
		ST32(A(4), 0);
	RET_OK(c);
}
// DecompressSequenceFrameS(ImageSequence, Ptr data, long dataSize, CodecFlags, CodecFlags *, ICMCompletionProcRecordPtr)
static void sh_DecompressSequenceFrameS(PPC *c)
{
	Seq *s = SEQ(A(0));
	if (!s)
		return RET((uint32_t)-50);
	TB *tb = TBASE(s->timebase);
	double t = tb ? (double)tb->value / tb->scale : 1;
	render(s, (const uint8_t *)G(A(1)), A(2), t < 0 ? 0 : t > 1 ? 1 : t);
	if (A(4))
		ST32(A(4), 0);
	RET_OK(c);
}

static const ShimDef fx_shims[] = {
	S(QTNewAtomContainer), S(QTDisposeAtomContainer), S(QTLockContainer), S(QTUnlockContainer), S(QTFindChildByID),
	S(QTFindChildByIndex), S(QTCountChildrenOfType), S(QTGetAtomDataPtr), S(QTCopyAtomDataToPtr), S(QTInsertChild),
	S(NewTimeBase), S(DisposeTimeBase), S(SetTimeBaseRate), S(SetTimeBaseValue),
	S(MakeImageDescriptionForPixMap), S(MakeImageDescriptionForEffect),
	S(DecompressSequenceBeginS), S(CDSequenceEnd), S(CDSequenceSetTimeBase), S(CDSequenceNewDataSource),
	S(CDSequenceSetSourceData), S(CDSequenceDisposeDataSource), S(DecompressSequenceFrameWhen), S(DecompressSequenceFrameS),
};
REGISTER(fx_shims)
