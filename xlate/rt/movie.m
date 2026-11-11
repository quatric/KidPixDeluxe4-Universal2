// QuickTime movies on AVFoundation: opening and playing movies into GWorlds.
//
// The game plays its QuickTime clips (the movie picker's, the help demos) as
// a page object: the movie draws into an offscreen GWorld through MoviesTask
// and the game copies that to the page. Here a movie is an AVPlayer (its
// sound and its clock) with a video output for the frames while it plays,
// and an image generator for the frame at a time the game sets while it is
// stopped. Times are in the movie's own time scale.
//
// The disc's clip-art movies are Sorenson Video, which macOS no longer
// decodes: the build converts those (xlate/build.sh), keeping their names.
//
// Movies the game makes (a sticker: its Flash frames compressed into a video
// track, drawn over the page with a transparent graphics mode) live in memory:
// tracks hold their media's samples and a movie with no asset draws the
// sample of each video track at its time. Writing movie files (the slide
// show's QuickTime export) is not here: those calls report an error.
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#include "ppcrt.h"
#include "qd.h"

const char *fsspec_path(uint32_t spec, char *out, size_t n);
void pict_from_pixels(uint32_t h, QRect f, const uint8_t *pix, int32_t rowBytes);

enum { TAG_MOVIE = 'MooV', TAG_TRACK = 'trak', TAG_MEDIA = 'mdia', TAG_MFILE = 'mfil' };

static int32_t movies_error;
static int dbg = -1;
#define MLOG(...) do { if (dbg < 0) dbg = getenv("PPC_DBG_MOVIE") != NULL; if (dbg) ppc_log(__VA_ARGS__); } while (0)

@interface KPMovie : NSObject {
@public
	uint32_t tok;
	AVURLAsset *asset;
	AVPlayer *player;
	AVPlayerItemVideoOutput *out;
	AVAssetImageGenerator *gen;
	NSMutableArray *tracks;      // KPTrack
	int32_t scale, dur;          // time scale, duration
	int natw, nath;              // natural size
	double fps;
	QRect box;
	uint32_t gworld;
	int active, playing;
	double t;                    // the time (seconds) while stopped
	double drawn;                // the time of the frame in the GWorld (-1 none)
	int need_draw;
	double t0;                   // a movie in memory while playing: the host time it started at m->t
	uint32_t uncover, cover, cover_ref;   // SetMovieCoverProcs
	int in_uncover;
}
@end
@implementation KPMovie
@end

@interface KPSample : NSObject {
@public
	NSData *data, *desc;         // the sample and its SampleDescription
	int32_t t, dur;              // media time
}
@end
@implementation KPSample
@end

@interface KPTrack : NSObject {
@public
	uint32_t tok, media;
	KPMovie *movie;
	AVAssetTrack *at;
	uint32_t type;               // 'vide' 'soun'
	int index;
	int32_t tid;
	// made in memory: the media's samples and the one edit of the track (the media from mstart for tdur, at tstart)
	NSMutableArray<KPSample *> *samples;
	int32_t mscale, mdur, tstart, mstart, tdur;
	int w, h, layer, enabled;
	int mode;                    // graphics mode
	uint32_t op;                 // its color (a pixel value)
	double tx, ty;               // the matrix's translation
}
@end
@implementation KPTrack
@end

static NSMutableDictionary<NSNumber *, id> *objs;    // tokens -> KPMovie, KPTrack, file paths

static void keep(uint32_t t, id o)
{
	if (!objs)
		objs = [NSMutableDictionary dictionary];
	objs[@(t)] = o;
}
static KPMovie *MOV(uint32_t t)
{
	id o = t ? objs[@(t)] : nil;
	return [o isKindOfClass:KPMovie.class] ? o : nil;
}
static KPTrack *TRK(uint32_t t)
{
	id o = t ? objs[@(t)] : nil;
	return [o isKindOfClass:KPTrack.class] ? o : nil;
}
static KPTrack *MEDIA(uint32_t t)
{
	for (KPTrack *k in objs.allValues)
		if ([k isKindOfClass:KPTrack.class] && k->media == t)
			return k;
	return nil;
}

static double mov_now(KPMovie *m)
{
	if (m->playing && m->player) {
		double s = CMTimeGetSeconds(m->player.currentTime);
		return isfinite(s) ? s : m->t;
	}
	if (m->playing && !m->asset) {
		double s = m->t + (CACurrentMediaTime() - m->t0), d = (double)m->dur / m->scale;
		return s < d ? s : d;
	}
	return m->t;
}
static int32_t to_tv(KPMovie *m, double s) { return (int32_t)llround(s * m->scale); }

// ---- files ----------------------------------------------------------------------------------------------

static int16_t next_mfile = 0x7100;

// OpenMovieFile(const FSSpec *, short *resRefNum, SInt8 permission)
static void sh_OpenMovieFile(PPC *c)
{
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p) || access(p, R_OK) != 0) {
		if (A(1))
			ST16(A(1), 0);
		return RET(fnfErr);
	}
	int16_t ref = next_mfile++;
	keep(0x7f000000u | (uint16_t)ref, @(p));
	if (A(1))
		ST16(A(1), (uint16_t)ref);
	RET_OK(c);
}
static void sh_CloseMovieFile(PPC *c)
{
	[objs removeObjectForKey:@(0x7f000000u | (uint16_t)A(0))];
	RET_OK(c);
}
static void sh_DeleteMovieFile(PPC *c)
{
	char p[1024];
	if (fsspec_path(A(0), p, sizeof p))
		unlink(p);
	RET_OK(c);
}

static KPMovie *mov_new(void)
{
	KPMovie *m = [KPMovie new];
	m->tok = tok_new(NULL, 64, TAG_MOVIE);
	m->scale = 600;
	m->drawn = -1;
	m->active = 1;
	m->tracks = [NSMutableArray array];
	keep(m->tok, m);
	return m;
}

static KPMovie *mov_open(NSString *path)
{
	NSDictionary *o = @{AVURLAssetPreferPreciseDurationAndTimingKey: @YES};
	AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:o];
	if (!a.tracks.count)
		return nil;
	KPMovie *m = mov_new();
	m->asset = a;
	CMTime d = a.duration;
	m->scale = d.timescale > 0 ? d.timescale : 600;
	if (m->scale < 30)
		m->scale = 600;
	m->dur = to_tv(m, CMTimeGetSeconds(d));
	m->fps = 15;
	int i = 0;
	for (AVAssetTrack *at in a.tracks) {
		KPTrack *k = [KPTrack new];
		k->tok = tok_new(NULL, 32, TAG_TRACK);
		k->media = tok_new(NULL, 32, TAG_MEDIA);
		k->movie = m;
		k->at = at;
		k->index = ++i;
		k->tid = (int32_t)at.trackID;
		k->enabled = 1;
		k->type = [at.mediaType isEqualToString:AVMediaTypeVideo] ? 'vide' : [at.mediaType isEqualToString:AVMediaTypeAudio] ? 'soun' : 'othr';
		keep(k->tok, k);
		[m->tracks addObject:k];
		if (k->type == 'vide' && !m->natw) {
			CGSize s = CGSizeApplyAffineTransform(at.naturalSize, at.preferredTransform);
			m->natw = (int)fabs(s.width);
			m->nath = (int)fabs(s.height);
			if (at.nominalFrameRate > 0)
				m->fps = at.nominalFrameRate;
			if (!at.playable)
				ppc_log("movie %s: its video (%s) cannot be decoded", path.lastPathComponent.UTF8String, at.mediaType.UTF8String);
		}
	}
	m->box = (QRect){0, 0, (int16_t)m->nath, (int16_t)m->natw};
	AVPlayerItem *it = [AVPlayerItem playerItemWithAsset:a];
	m->out = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{
		(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
	[it addOutput:m->out];
	m->player = [AVPlayer playerWithPlayerItem:it];
	m->player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
	m->gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:a];
	m->gen.appliesPreferredTrackTransform = YES;
	m->gen.requestedTimeToleranceBefore = kCMTimeZero;
	m->gen.requestedTimeToleranceAfter = kCMTimeZero;
	m->need_draw = 1;
	if (ppc_verbose)
		ppc_log("movie %s: %dx%d %.2fs scale %d fps %.1f tracks %d", path.lastPathComponent.UTF8String, m->natw, m->nath,
			CMTimeGetSeconds(d), m->scale, m->fps, i);
	return m;
}

// NewMovieFromFile(Movie *, short resRefNum, short *resId, StringPtr resName, short flags, Boolean *dataRefWasChanged)
static void sh_NewMovieFromFile(PPC *c)
{
	NSString *p = objs[@(0x7f000000u | (uint16_t)A(1))];
	if (A(5))
		ST8(A(5), 0);
	KPMovie *m = [p isKindOfClass:NSString.class] ? mov_open(p) : nil;
	ST32(A(0), m ? m->tok : 0);
	movies_error = m ? 0 : invalidMovie;
	RET(movies_error);
}

// NewMovieFromDataRef(Movie *, flags, short *id, Handle dataRef, OSType dataRefType): a URL
static void sh_NewMovieFromDataRef(PPC *c)
{
	KPMovie *m = nil;
	uint32_t h = A(3);
	if (A(4) == 'url ' && is_handle(h) && HP(h)) {
		NSString *u = [[NSString alloc] initWithBytes:G(HP(h)) length:strnlen((char *)G(HP(h)), HSize(h)) encoding:NSUTF8StringEncoding];
		NSURL *url = u ? [NSURL URLWithString:u] : nil;
		if (url.isFileURL)
			m = mov_open(url.path);
	}
	ST32(A(0), m ? m->tok : 0);
	if (A(2))
		ST16(A(2), 0);
	movies_error = m ? 0 : couldNotResolveDataRef;
	RET(movies_error);
}

// NewMovieFromUserProc(Movie *, flags, Boolean *dataRefWasChanged, GetMovieUPP, refCon, Handle defaultDataRef, OSType):
// movies inside the game's archives; it has none
static void sh_NewMovieFromUserProc(PPC *c)
{
	ST32(A(0), 0);
	movies_error = invalidMovie;
	RET(movies_error);
}

// NewMovie(flags): an empty movie (for making one)
static void sh_NewMovie(PPC *c)
{
	KPMovie *m = mov_new();
	movies_error = 0;
	RET(m->tok);
}

static void sh_DisposeMovie(PPC *c)
{
	MLOG("DisposeMovie %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (!m)
		return;
	[m->player pause];
	for (KPTrack *k in m->tracks) {
		[objs removeObjectForKey:@(k->tok)];
		tok_free(k->tok);
		if (k->media)
			tok_free(k->media);
	}
	[objs removeObjectForKey:@(m->tok)];
	tok_free(m->tok);
}

static void sh_GetMoviesError(PPC *c) { RET(movies_error); }

// ---- frames ---------------------------------------------------------------------------------------------

// BGRA pixels (w x h) into the port, scaled to the box (local coordinates of the port)
static void blit(Port *p, QRect box, const uint8_t *src, int w, int h, size_t stride)
{
	int bw = box.right - box.left, bh = box.bottom - box.top;
	if (bw <= 0 || bh <= 0 || w <= 0 || h <= 0)
		return;
	port_shadow_sync(p, 0);
	int x0 = box.left > p->bounds.left ? box.left : p->bounds.left, x1 = box.right < p->bounds.right ? box.right : p->bounds.right;
	int y0 = box.top > p->bounds.top ? box.top : p->bounds.top, y1 = box.bottom < p->bounds.bottom ? box.bottom : p->bounds.bottom;
	for (int y = y0; y < y1; y++) {
		const uint32_t *row = (const uint32_t *)(src + (size_t)((y - box.top) * h / bh) * stride);
		uint32_t *o = PIXP(p, x0, y);
		for (int x = x0; x < x1; x++) {
			uint32_t v = row[(x - box.left) * w / bw];   // B G R A in memory: A R G B as a host word
			o[x - x0] = __builtin_bswap32(v) | 0xff;          // bytes A R G B
		}
	}
	if (p->shadow) {
		p->shadow_state = 0;
		port_shadow_sync(p, 1);
	}
	qd_dirty(p, (QRect){(int16_t)y0, (int16_t)x0, (int16_t)y1, (int16_t)x1});
}

static uint8_t *cg_bgra(CGImageRef img, int *w, int *h)
{
	*w = (int)CGImageGetWidth(img);
	*h = (int)CGImageGetHeight(img);
	uint8_t *buf = calloc((size_t)*w * *h, 4);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef cg = CGBitmapContextCreate(buf, *w, *h, 8, (size_t)*w * 4, cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
	CGColorSpaceRelease(cs);
	CGContextDrawImage(cg, CGRectMake(0, 0, *w, *h), img);
	CGContextRelease(cg);
	return buf;
}

// the frame at s, as BGRA pixels
static uint8_t *frame_at(KPMovie *m, double s, int *w, int *h)
{
	if (!m->gen)
		return NULL;
	NSError *e = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	CGImageRef img = [m->gen copyCGImageAtTime:CMTimeMakeWithSeconds(s, m->scale) actualTime:NULL error:&e];
#pragma clang diagnostic pop
	if (!img) {
		// at or past the end: the last frame
		if (s > 0.05)
			return frame_at(m, s - 1.0 / (m->fps > 0 ? m->fps : 15), w, h);
		return NULL;
	}
	uint8_t *b = cg_bgra(img, w, h);
	CGImageRelease(img);
	return b;
}

static void mem_draw(KPMovie *m, Port *p, double s);
static void mov_uncover(KPMovie *m);

static void mov_draw(KPMovie *m, int force)
{
	Port *p = PORT(m->gworld);
	if (!p || !m->active || !m->natw)
		return;
	if (!m->asset) {
		double s = mov_now(m);
		if (!force && !m->need_draw && m->drawn == s)
			return;
		mov_uncover(m);
		p = PORT(m->gworld);
		if (!p)
			return;
		mem_draw(m, p, s);
		m->drawn = s;
		m->need_draw = 0;
		return;
	}
	if (m->playing && m->out) {
		CMTime it = [m->out itemTimeForHostTime:CACurrentMediaTime()];
		if (force || [m->out hasNewPixelBufferForItemTime:it]) {
			CVPixelBufferRef pb = [m->out copyPixelBufferForItemTime:it itemTimeForDisplay:NULL];
			if (pb) {
				CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
				blit(p, m->box, CVPixelBufferGetBaseAddress(pb), (int)CVPixelBufferGetWidth(pb), (int)CVPixelBufferGetHeight(pb),
					CVPixelBufferGetBytesPerRow(pb));
				CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
				CVPixelBufferRelease(pb);
				m->drawn = CMTimeGetSeconds(it);
				m->need_draw = 0;
				static int nf;
				if (++nf % 50 == 0)
					MLOG("movie: %d frames played, at %.2f", nf, m->drawn);
				return;
			}
		}
		if (m->drawn >= 0 && !m->need_draw)
			return;
	}
	if (!force && !m->need_draw && m->drawn == m->t)
		return;
	int w, h;
	uint8_t *b = frame_at(m, mov_now(m), &w, &h);
	if (b) {
		blit(p, m->box, b, w, h, (size_t)w * 4);
		free(b);
	}
	MLOG("movie frame at %.2f %s -> port %08x box %d,%d,%d,%d", mov_now(m), b ? "drawn" : "none", m->gworld, m->box.top, m->box.left,
		m->box.bottom, m->box.right);
	m->drawn = mov_now(m);
	m->need_draw = 0;
}

// MoviesTask(Movie or nil for all, maxMilliSecToUse)
static void sh_MoviesTask(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (m) {
		static double last;
		if (dbg > 0 && CACurrentMediaTime() - last > 1) {
			last = CACurrentMediaTime();
			MLOG("MoviesTask playing %d rate %.1f status %ld err %s time %.2f", m->playing, m->player.rate, (long)m->player.currentItem.status,
				m->player.currentItem.error.localizedDescription.UTF8String ?: "-", CMTimeGetSeconds(m->player.currentTime));
		}
		mov_draw(m, 0);
		return;
	}
	for (id o in objs.allValues.copy)
		if ([o isKindOfClass:KPMovie.class])
			mov_draw(o, 0);
}

// SetMovieGWorld(movie, CGrafPtr, GDHandle)
static void sh_SetMovieGWorld(PPC *c)
{
	MLOG("SetMovieGWorld %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (!m)
		return;
	m->gworld = A(1) ? A(1) : (qd_port ? qd_port->tok : 0);
	m->need_draw = 1;
}
static void sh_GetMovieGWorld(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (A(1))
		ST32(A(1), m ? m->gworld : 0);
	if (A(2))
		ST32(A(2), 0);
}
static void sh_GetMovieBox(PPC *c)
{
	MLOG("GetMovieBox %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	PUTRECT(A(1), m ? m->box : (QRect){0});
}
static void sh_SetMovieBox(PPC *c)
{
	MLOG("SetMovieBox %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (m) {
		m->box = RECT(A(1));
		m->need_draw = 1;
	}
}
static void sh_GetMovieNaturalBoundsRect(PPC *c)
{
	KPMovie *m = MOV(A(0));
	PUTRECT(A(1), (QRect){0, 0, m ? (int16_t)m->nath : 0, m ? (int16_t)m->natw : 0});
}
static void sh_SetMovieActive(PPC *c)
{
	MLOG("SetMovieActive %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (m) {
		m->active = (A(1) & 0xff) != 0;
		m->need_draw = 1;
	}
}
static void sh_SetMovieClipRgn(PPC *c) { (void)c; }
// SetMovieCoverProcs(movie, MovieRgnCoverUPP uncoverProc, MovieRgnCoverUPP coverProc, long refcon)
static void sh_SetMovieCoverProcs(PPC *c)
{
	MLOG("SetMovieCoverProcs %08x uncover %08x cover %08x ref %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (m) {
		m->uncover = A(1);
		m->cover = A(2);
		m->cover_ref = A(3);
		m->need_draw = 1;
	}
	RET_OK(c);
}

// before the tracks draw: the game's uncover proc puts back what is under the movie's box (a sticker's page)
static void mov_uncover(KPMovie *m)
{
	if (!m->uncover || m->in_uncover)
		return;
	m->in_uncover = 1;
	uint32_t gw = SHIM_CALL("NewPtr", 8), rgn = SHIM_CALL("NewRgn");
	SHIM_CALL("GetGWorld", gw, gw + 4);
	SHIM_CALL("SetGWorld", m->gworld, 0);   // the proc draws into the current port: the movie's GWorld
	SHIM_CALL("SetRectRgn", rgn, (uint32_t)(int32_t)m->box.left, (uint32_t)(int32_t)m->box.top, (uint32_t)(int32_t)m->box.right,
		(uint32_t)(int32_t)m->box.bottom);
	MLOG("uncover %08x box %d,%d,%d,%d", m->tok, m->box.top, m->box.left, m->box.bottom, m->box.right);
	ppc_cb3(m->uncover, m->tok, rgn, m->cover_ref);
	SHIM_CALL("SetGWorld", LD32(gw), LD32(gw + 4));
	SHIM_CALL("DisposeRgn", rgn);
	SHIM_CALL("DisposePtr", gw);
	m->in_uncover = 0;
}

// GetMoviePict(movie, time): the frame at that time as a picture of the movie box
static void sh_GetMoviePict(PPC *c)
{
	MLOG("GetMoviePict %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (!m || !m->natw)
		return RET(0);
	int w, h;
	uint8_t *b = frame_at(m, (double)(int32_t)A(1) / m->scale, &w, &h);
	if (!b)
		return RET(0);
	QRect box = m->box;
	int bw = box.right - box.left, bh = box.bottom - box.top;
	if (bw <= 0 || bh <= 0) {
		free(b);
		return RET(0);
	}
	uint8_t *px = malloc((size_t)bw * bh * 4);
	for (int y = 0; y < bh; y++)
		for (int x = 0; x < bw; x++) {
			uint32_t v = ((uint32_t *)b)[(size_t)(y * h / bh) * w + x * w / bw];
			((uint32_t *)px)[(size_t)y * bw + x] = __builtin_bswap32(v) | 0xff;
		}
	free(b);
	uint32_t pic = NewHandleClearG(16);
	pict_from_pixels(pic, box, px, bw * 4);
	free(px);
	RET(pic);
}

// ---- time -----------------------------------------------------------------------------------------------

static void sh_GetMovieTimeScale(PPC *c) { KPMovie *m = MOV(A(0)); RET(m ? (uint32_t)m->scale : 600); }
static void sh_SetMovieTimeScale(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (m && (int32_t)A(1) > 0) {
		m->dur = (int32_t)((int64_t)m->dur * (int32_t)A(1) / m->scale);
		m->scale = (int32_t)A(1);
	}
}
static void sh_GetMovieDuration(PPC *c) { KPMovie *m = MOV(A(0)); RET(m ? (uint32_t)m->dur : 0); }

// GetMovieTime(movie, TimeRecord *): TimeValue
static void sh_GetMovieTime(PPC *c)
{
	KPMovie *m = MOV(A(0));
	int32_t v = m ? to_tv(m, mov_now(m)) : 0;
	if (m && v > m->dur)
		v = m->dur;
	if (A(1)) {
		ST32(A(1), v < 0 ? 0xffffffff : 0);
		ST32(A(1) + 4, (uint32_t)v);
		ST32(A(1) + 8, m ? (uint32_t)m->scale : 600);
		ST32(A(1) + 12, 0);
	}
	RET((uint32_t)v);
}

static void mov_seek(KPMovie *m, double s)
{
	if (s < 0)
		s = 0;
	m->t = s;
	m->need_draw = 1;
	if (m->player)
		[m->player seekToTime:CMTimeMakeWithSeconds(s, m->scale) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
}

static void sh_SetMovieTimeValue(PPC *c)
{
	MLOG("SetMovieTimeValue %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (m)
		mov_seek(m, (double)(int32_t)A(1) / m->scale);
}
// SetMovieTime(movie, TimeRecord *)
static void sh_SetMovieTime(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (m && A(1)) {
		int32_t sc = (int32_t)LD32(A(1) + 8);
		mov_seek(m, (double)(int32_t)LD32(A(1) + 4) / (sc > 0 ? sc : m->scale));
	}
}
static void sh_GoToBeginningOfMovie(PPC *c) { KPMovie *m = MOV(A(0)); if (m) mov_seek(m, 0); }
static void sh_SetMoviePosterTime(PPC *c) { (void)c; }

static void sh_StartMovie(PPC *c)
{
	MLOG("StartMovie %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (m && !m->asset && !m->playing) {
		m->playing = 1;
		m->t0 = CACurrentMediaTime();
		m->need_draw = 1;
		return;
	}
	if (!m || !m->player)
		return;
	if (!m->playing) {
		m->playing = 1;
		m->need_draw = 1;
		[m->player play];
	}
}
static void sh_StopMovie(PPC *c)
{
	MLOG("StopMovie %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	KPMovie *m = MOV(A(0));
	if (!m || !m->playing)
		return;
	m->t = mov_now(m);
	[m->player pause];
	m->playing = 0;
}
static void sh_IsMovieDone(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (!m)
		return RET(1);
	double s = mov_now(m), d = (double)m->dur / m->scale;
	int done = s >= d - 0.001;
	if (m->playing && m->player.rate == 0 && m->player.currentItem.status == AVPlayerItemStatusReadyToPlay &&
	    CMTimeGetSeconds(m->player.currentTime) >= d - 0.1)
		done = 1;
	RET((uint32_t)done);
}
static void sh_GetMovieRate(PPC *c) { KPMovie *m = MOV(A(0)); RET(m && m->playing ? 0x10000 : 0); }
static void sh_SetMovieRate(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (!m)
		return;
	if ((int32_t)A(1) != 0)
		sh_StartMovie(c);
	else
		sh_StopMovie(c);
}
static void sh_SetMovieVolume(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (m)
		m->player.volume = (float)(int16_t)A(1) / 256.f;
}
static void sh_GetMovieVolume(PPC *c) { KPMovie *m = MOV(A(0)); RET(m ? (uint32_t)(int)(m->player.volume * 256) : 0x100); }

// GetMovieNextInterestingTime(movie, flags, numMediaTypes, const OSType *types, TimeValue time, Fixed rate,
//                             TimeValue *interestingTime, TimeValue *interestingDuration): the next frame
static void sh_GetMovieNextInterestingTime(PPC *c)
{
	KPMovie *m = MOV(A(0));
	int32_t t = (int32_t)A(4), rate = (int32_t)A(5), r = -1;
	if (m && m->fps > 0) {
		double fd = m->scale / m->fps;
		long n = (long)floor(t / fd + 1e-6);
		double nt = rate < 0 ? (n - 1) * fd : (n + 1) * fd;
		if (A(1) & 0x2000)       // nextTimeEdgeOK: this one counts
			nt = n * fd;
		if (nt >= 0 && nt < m->dur)
			r = (int32_t)llround(nt);
		if (A(7))
			ST32(A(7), (uint32_t)(int32_t)llround(fd));
	} else if (A(7))
		ST32(A(7), 0);
	if (A(6))
		ST32(A(6), (uint32_t)r);
}

// ---- tracks and media -----------------------------------------------------------------------------------

static void sh_GetMovieTrackCount(PPC *c) { KPMovie *m = MOV(A(0)); RET(m ? (uint32_t)m->tracks.count : 0); }
static void sh_GetMovieIndTrack(PPC *c)
{
	KPMovie *m = MOV(A(0));
	int i = (int)A(1);
	RET(m && i >= 1 && i <= (int)m->tracks.count ? ((KPTrack *)m->tracks[i - 1])->tok : 0);
}
static void sh_GetMovieTrack(PPC *c)
{
	KPMovie *m = MOV(A(0));
	for (KPTrack *k in m.self ? m->tracks : @[])
		if ((uint32_t)k->tid == A(1))
			return RET(k->tok);
	RET(0);
}
static void sh_GetTrackID(PPC *c) { KPTrack *k = TRK(A(0)); RET(k ? (uint32_t)k->tid : 0); }
static void sh_GetTrackMedia(PPC *c) { KPTrack *k = TRK(A(0)); RET(k ? k->media : 0); }
static void sh_GetTrackDuration(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (k && !k->at)
		return RET((uint32_t)(k->tstart + k->tdur));
	RET(k ? (uint32_t)to_tv(k->movie, CMTimeGetSeconds(CMTimeRangeGetEnd(k->at.timeRange))) : 0);
}
static void sh_GetTrackDimensions(PPC *c)
{
	KPTrack *k = TRK(A(0));
	CGSize s = k && k->type == 'vide' ? (k->at ? k->at.naturalSize : CGSizeMake(k->w, k->h)) : CGSizeZero;
	if (A(1))
		ST32(A(1), (uint32_t)(int32_t)(s.width * 65536));
	if (A(2))
		ST32(A(2), (uint32_t)(int32_t)(s.height * 65536));
}
static void sh_SetTrackDimensions(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (k && !k->at) {
		k->w = (int)((int32_t)A(1) >> 16);
		k->h = (int)((int32_t)A(2) >> 16);
		k->movie->need_draw = 1;
	}
}
// MatrixRecord: 3x3 Fixed, the last column Fract
static void put_identity(uint32_t a)
{
	for (int i = 0; i < 9; i++)
		ST32(a + 4 * i, i == 0 || i == 4 ? 0x10000 : i == 8 ? 0x40000000 : 0);
}
static void sh_GetTrackMatrix(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (!A(1))
		return;
	put_identity(A(1));
	if (k) {
		ST32(A(1) + 24, (uint32_t)(int32_t)llround(k->tx * 65536));
		ST32(A(1) + 28, (uint32_t)(int32_t)llround(k->ty * 65536));
	}
}
static void sh_SetTrackMatrix(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (k) {
		k->tx = A(1) ? (int32_t)LD32(A(1) + 24) / 65536.0 : 0;
		k->ty = A(1) ? (int32_t)LD32(A(1) + 28) / 65536.0 : 0;
		k->movie->need_draw = 1;
	}
}
static void sh_GetTrackLayer(PPC *c) { KPTrack *k = TRK(A(0)); RET(k ? (uint32_t)(int16_t)k->layer : 0); }
static void sh_SetTrackLayer(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (k) {
		k->layer = (int16_t)A(1);
		k->movie->need_draw = 1;
	}
}
static void sh_GetTrackVolume(PPC *c) { KPTrack *k = TRK(A(0)); RET(k && k->type == 'soun' ? 0x100 : 0); }
static void sh_SetTrackUsage(PPC *c) { (void)c; }
static void sh_SetTrackLoadSettings(PPC *c) { (void)c; }

// GetMediaHandlerDescription(media, OSType *mediaType, Str255 creatorName, OSType *creatorManufacturer)
static void sh_GetMediaHandlerDescription(PPC *c)
{
	KPTrack *k = MEDIA(A(0));
	if (A(1))
		ST32(A(1), k ? k->type : 0);
	if (A(2))
		ST8(A(2), 0);
	if (A(3))
		ST32(A(3), 'appl');
}
static void sh_GetMediaTimeScale(PPC *c)
{
	KPTrack *k = MEDIA(A(0));
	if (k && !k->at)
		return RET((uint32_t)k->mscale);
	RET(k ? (uint32_t)(k->at.naturalTimeScale > 0 ? k->at.naturalTimeScale : k->movie->scale) : 600);
}
static void sh_GetMediaDuration(PPC *c)
{
	KPTrack *k = MEDIA(A(0));
	if (!k)
		return RET(0);
	if (!k->at)
		return RET((uint32_t)k->mdur);
	int32_t sc = k->at.naturalTimeScale > 0 ? k->at.naturalTimeScale : k->movie->scale;
	RET((uint32_t)(int32_t)llround(CMTimeGetSeconds(k->at.timeRange.duration) * sc));
}
static void sh_GetMediaHandler(PPC *c) { RET(A(0)); }
// MediaSetGraphicsMode(MediaHandler (the media here), long mode, const RGBColor *opColor)
static void sh_MediaSetGraphicsMode(PPC *c)
{
	MLOG("MediaSetGraphicsMode %08x mode %x", A(0), A(1));
	KPTrack *k = MEDIA(A(0));
	if (k) {
		k->mode = (int)A(1);
		if (A(2))
			k->op = PIXV(LD16(A(2)) >> 8, LD16(A(2) + 2) >> 8, LD16(A(2) + 4) >> 8);
		k->movie->need_draw = 1;
	}
	RET_OK(c);
}
static void sh_GetMovieDataSize(PPC *c)
{
	KPMovie *m = MOV(A(0));
	NSNumber *n = nil;
	if (m && m->asset)
		[m->asset.URL getResourceValue:&n forKey:NSURLFileSizeKey error:NULL];
	RET(n ? n.unsignedIntValue : 0);
}

// ---- movies made in memory ------------------------------------------------------------------------------

// NewMovieTrack(movie, Fixed width, Fixed height, short volume)
static void sh_NewMovieTrack(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (!m) {
		movies_error = invalidMovie;
		return RET(0);
	}
	KPTrack *k = [KPTrack new];
	k->tok = tok_new(NULL, 32, TAG_TRACK);
	k->movie = m;
	k->index = (int)m->tracks.count + 1;
	k->tid = k->index;
	k->w = (int)((int32_t)A(1) >> 16);
	k->h = (int)((int32_t)A(2) >> 16);
	k->type = k->w > 0 ? 'vide' : 'soun';
	k->enabled = 1;
	k->samples = [NSMutableArray array];
	k->mscale = 600;
	keep(k->tok, k);
	[m->tracks addObject:k];
	if (k->w > m->natw)
		m->natw = k->w;
	if (k->h > m->nath)
		m->nath = k->h;
	if (m->box.right <= m->box.left)
		m->box = (QRect){0, 0, (int16_t)m->nath, (int16_t)m->natw};
	MLOG("NewMovieTrack %08x %dx%d -> %08x", A(0), k->w, k->h, k->tok);
	movies_error = 0;
	RET(k->tok);
}
// NewTrackMedia(track, OSType mediaType, TimeScale, Handle dataRef, OSType dataRefType)
static void sh_NewTrackMedia(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (!k || k->at) {
		movies_error = invalidTrack;
		return RET(0);
	}
	if (!k->media)
		k->media = tok_new(NULL, 32, TAG_MEDIA);
	k->type = A(1);
	k->mscale = (int32_t)A(2) > 0 ? (int32_t)A(2) : 600;
	movies_error = 0;
	RET(k->media);
}
static void sh_BeginMediaEdits(PPC *c) { RET(MEDIA(A(0)) ? 0 : (uint32_t)invalidMedia); }
static void sh_EndMediaEdits(PPC *c) { RET(MEDIA(A(0)) ? 0 : (uint32_t)invalidMedia); }
// AddMediaSample(media, Handle dataIn, long inOffset, unsigned long size, TimeValue durationPerSample,
//                SampleDescriptionHandle, long numberOfSamples, short sampleFlags, TimeValue *sampleTime)
static void sh_AddMediaSample(PPC *c)
{
	KPTrack *k = MEDIA(A(0));
	uint32_t h = A(1), desc = A(5);
	if (!k || !k->samples || !is_handle(h) || !HP(h))
		return RET(invalidMedia);
	uint32_t off = A(2), size = A(3);
	if (off + size > HSize(h))
		size = HSize(h) > off ? HSize(h) - off : 0;
	int32_t n = (int32_t)A(6) > 0 ? (int32_t)A(6) : 1, dur = (int32_t)A(4) * n;
	KPSample *s = [KPSample new];
	s->data = [NSData dataWithBytes:G(HP(h) + off) length:size];
	s->desc = is_handle(desc) && HP(desc) ? [NSData dataWithBytes:G(HP(desc)) length:HSize(desc)] : nil;
	s->t = k->mdur;
	s->dur = dur;
	[k->samples addObject:s];
	if (A(8))
		ST32(A(8), (uint32_t)k->mdur);
	k->mdur += dur;
	MLOG("AddMediaSample %08x %u bytes dur %d at %d", A(0), size, dur, s->t);
	RET_OK(c);
}
// InsertMediaIntoTrack(track, TimeValue trackStart, TimeValue mediaTime, TimeValue mediaDuration, Fixed mediaRate)
static void sh_InsertMediaIntoTrack(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (!k || k->at)
		return RET(invalidTrack);
	KPMovie *m = k->movie;
	k->tstart = (int32_t)A(1) < 0 ? k->tstart + k->tdur : (int32_t)A(1);
	k->mstart = (int32_t)A(2);
	k->tdur = (int32_t)((int64_t)(int32_t)A(3) * m->scale / (k->mscale > 0 ? k->mscale : 600));
	if (k->tstart + k->tdur > m->dur)
		m->dur = k->tstart + k->tdur;
	m->need_draw = 1;
	MLOG("InsertMediaIntoTrack %08x at %d media %d+%d -> movie dur %d", A(0), k->tstart, k->mstart, (int32_t)A(3), m->dur);
	RET_OK(c);
}

static uint8_t *sample_bgra(KPSample *s, int *w, int *h);

// the video tracks' samples at s composited into the port (the movie's box, scaled from its natural size)
static void mem_draw(KPMovie *m, Port *p, double s)
{
	int32_t tv = to_tv(m, s);
	NSArray *order = [m->tracks sortedArrayUsingComparator:^NSComparisonResult(KPTrack *a, KPTrack *b) {
		return a->layer > b->layer ? NSOrderedAscending : a->layer < b->layer ? NSOrderedDescending : NSOrderedSame;
	}];
	double sx = m->natw ? (double)(m->box.right - m->box.left) / m->natw : 1, sy = m->nath ? (double)(m->box.bottom - m->box.top) / m->nath : 1;
	port_shadow_sync(p, 0);
	QRect dirty = {0, 0, 0, 0};
	for (KPTrack *k in order) {
		if (k->type != 'vide' || !k->enabled || !k->samples.count || k->w <= 0 || k->h <= 0)
			continue;
		int32_t at = tv;
		if (at >= k->tstart + k->tdur)
			at = k->tstart + k->tdur - 1;   // past the end: the last frame
		if (at < k->tstart)
			continue;
		int32_t mt = k->mstart + (int32_t)((int64_t)(at - k->tstart) * k->mscale / m->scale);
		KPSample *smp = k->samples.lastObject;
		for (KPSample *x in k->samples)
			if (mt >= x->t && mt < x->t + x->dur) {
				smp = x;
				break;
			}
		int iw, ih;
		uint8_t *px = sample_bgra(smp, &iw, &ih);
		if (!px)
			continue;
		QRect r = {(int16_t)lround(m->box.top + k->ty * sy), (int16_t)lround(m->box.left + k->tx * sx),
			(int16_t)lround(m->box.top + (k->ty + k->h) * sy), (int16_t)lround(m->box.left + (k->tx + k->w) * sx)};
		int rw = r.right - r.left, rh = r.bottom - r.top;
		int x0 = r.left > p->bounds.left ? r.left : p->bounds.left, x1 = r.right < p->bounds.right ? r.right : p->bounds.right;
		int y0 = r.top > p->bounds.top ? r.top : p->bounds.top, y1 = r.bottom < p->bounds.bottom ? r.bottom : p->bounds.bottom;
		int mode = k->mode & 0xffff;
		for (int y = y0; y < y1 && rw > 0 && rh > 0; y++) {
			const uint32_t *row = (const uint32_t *)px + (size_t)((y - r.top) * ih / rh) * iw;
			uint32_t *o = PIXP(p, x0, y);
			for (int x = x0; x < x1; x++, o++) {
				uint32_t v = row[(x - r.left) * iw / rw];   // host word A R G B
				uint32_t a = v >> 24, rr = (v >> 16) & 255, gg = (v >> 8) & 255, bb = v & 255;
				uint32_t pv = PIXV(rr, gg, bb);
				if (mode == 36) {                          // transparent: all but the op color
					if (pv != k->op)
						*o = pv;
				} else if (mode >= 0x100 && mode <= 0x103) {   // alpha channels
					if (a == 255)
						*o = pv;
					else if (a) {
						uint32_t d = *o;
						int dr = (d >> 8) & 255, dg = (d >> 16) & 255, db = (d >> 24) & 255;
						if (mode == 0x102)       // premultiplied with black
							*o = PIXV(rr + dr * (255 - a) / 255, gg + dg * (255 - a) / 255, bb + db * (255 - a) / 255);
						else
							*o = PIXV((rr * a + dr * (255 - a)) / 255, (gg * a + dg * (255 - a)) / 255, (bb * a + db * (255 - a)) / 255);
					}
				} else
					*o = pv;
			}
		}
		free(px);
		if (x1 > x0 && y1 > y0) {
			QRect d = {(int16_t)y0, (int16_t)x0, (int16_t)y1, (int16_t)x1};
			dirty = dirty.right > dirty.left ? (QRect){MIN(dirty.top, d.top), MIN(dirty.left, d.left), MAX(dirty.bottom, d.bottom),
				MAX(dirty.right, d.right)} : d;
		}
	}
	if (p->shadow) {
		p->shadow_state = 0;
		port_shadow_sync(p, 1);
	}
	if (dirty.right > dirty.left)
		qd_dirty(p, dirty);
	MLOG("movie %08x in memory at %.3f drawn to %08x", m->tok, s, p->tok);
}

// ---- making movie files: not available ------------------------------------------------------------------

#define NOMAKE(name, ret) static void sh_##name(PPC *c) { movies_error = unimpErr; if (getenv("PPC_DBG_MOVIE")) ppc_log(#name); RET(ret); }
NOMAKE(CreateMovieFile, (uint32_t)cantCreateSingleForkFile)
NOMAKE(InsertTrackSegment, (uint32_t)invalidTrack)
NOMAKE(DeleteTrackSegment, (uint32_t)invalidTrack)
NOMAKE(ScaleTrackSegment, (uint32_t)invalidTrack)
NOMAKE(InsertMovieSegment, (uint32_t)invalidMovie)
NOMAKE(AddMovieResource, (uint32_t)invalidMovie)
NOMAKE(PutMovieIntoDataFork, (uint32_t)invalidMovie)
NOMAKE(FlattenMovie, 0)
NOMAKE(FlattenMovieData, 0)
NOMAKE(CopyTrackSettings, (uint32_t)invalidTrack)
NOMAKE(AddTrackReference, (uint32_t)invalidTrack)
NOMAKE(SetMediaInputMap, (uint32_t)invalidMedia)
NOMAKE(MediaTrackReferencesChanged, (uint32_t)invalidMedia)

// ---- GWorlds QuickTime makes ----------------------------------------------------------------------------

static uint32_t fmt_depth(uint32_t f)
{
	if (f == 1 || f == 2 || f == 4 || f == 8 || f == 16 || f == 32)
		return f;
	if (f == 33 || f == 34 || f == 36 || f == 40)   // gray
		return f - 32;
	return 32;
}
// QTNewGWorld(GWorldPtr *, OSType pixelFormat, const Rect *, CTabHandle, GDHandle, GWorldFlags)
static void sh_QTNewGWorld(PPC *c) { MLOG("QTNewGWorld fmt %08x", A(1)); RET(SHIM_CALL("NewGWorld", A(0), fmt_depth(A(1)), A(2), A(3), A(4), A(5))); }
// QTNewGWorldFromPtr(GWorldPtr *, OSType, const Rect *, CTabHandle, GDHandle, GWorldFlags, void *baseAddr, long rowBytes)
static void sh_QTNewGWorldFromPtr(PPC *c)
{
	RET(SHIM_CALL("NewGWorldFromPtr", A(0), fmt_depth(A(1)), A(2), A(3), A(4), A(5), A(6), A(7)));
}
static void sh_QTGetPixMapHandleRowBytes(PPC *c) { RET(is_handle(A(0)) ? LD16(HP(A(0)) + 4) & 0x3fff : 0); }
static void sh_GetGWorldDevice(PPC *c) { RET(SHIM_CALL("GetMainDevice", 0)); }
// UpdateGWorld(GWorldPtr *, depth, const Rect *, CTabHandle, GDHandle, GWorldFlags): new pixels for a new size
static void sh_UpdateGWorld(PPC *c)
{
	MLOG("UpdateGWorld %08x %08x %08x %08x", A(0), A(1), A(2), A(3));
	Port *p = PORT(LD32(A(0)));
	QRect r = RECT(A(2));
	if (p && r.right - r.left == p->bounds.right - p->bounds.left && r.bottom - r.top == p->bounds.bottom - p->bounds.top)
		return RET(0);
	uint32_t depth = (int16_t)A(1) ? (uint32_t)(int16_t)A(1) : (p && p->shadow ? (uint32_t)p->sdepth : 32);
	uint32_t old = LD32(A(0));
	uint32_t err = SHIM_CALL("NewGWorld", A(0), depth, A(2), A(3), A(4), 0);
	if ((int32_t)err)
		return RET(err);
	for (id o in objs.allValues)
		if ([o isKindOfClass:KPMovie.class] && ((KPMovie *)o)->gworld == old)
			((KPMovie *)o)->gworld = LD32(A(0));
	if (old)
		SHIM_CALL("DisposeGWorld", old);
	RET(1 << 0);   // reallocPix
}
static void sh_GetPixelsState(PPC *c) { RET(0x80); }   // pixelsLocked
static void sh_SetPixelsState(PPC *c) { (void)c; }

// ---- matrices (MatrixRecord: [3][3] Fixed, the third column Fract) ---------------------------------------

static void sh_SetIdentityMatrix(PPC *c) { put_identity(A(0)); }
static void mat_get(uint32_t a, double m[9])
{
	for (int i = 0; i < 9; i++)
		m[i] = (int32_t)LD32(a + 4 * i) / ((i % 3) == 2 ? 1073741824.0 : 65536.0);
}
static void mat_put(uint32_t a, const double m[9])
{
	for (int i = 0; i < 9; i++)
		ST32(a + 4 * i, (uint32_t)(int32_t)llround(m[i] * ((i % 3) == 2 ? 1073741824.0 : 65536.0)));
}
static void mat_mul_by(uint32_t a, const double t[9])
{
	double m[9], r[9];
	mat_get(a, m);
	for (int i = 0; i < 3; i++)
		for (int j = 0; j < 3; j++)
			r[i * 3 + j] = m[i * 3] * t[j] + m[i * 3 + 1] * t[3 + j] + m[i * 3 + 2] * t[6 + j];
	mat_put(a, r);
}
// TranslateMatrix(m, Fixed dx, Fixed dy)
static void sh_TranslateMatrix(PPC *c)
{
	double t[9] = {1, 0, 0, 0, 1, 0, (int32_t)A(1) / 65536.0, (int32_t)A(2) / 65536.0, 1};
	mat_mul_by(A(0), t);
}
// ScaleMatrix(m, Fixed sx, Fixed sy, Fixed aboutX, Fixed aboutY)
static void sh_ScaleMatrix(PPC *c)
{
	double sx = (int32_t)A(1) / 65536.0, sy = (int32_t)A(2) / 65536.0, ax = (int32_t)A(3) / 65536.0, ay = (int32_t)A(4) / 65536.0;
	double t[9] = {sx, 0, 0, 0, sy, 0, ax - sx * ax, ay - sy * ay, 1};
	mat_mul_by(A(0), t);
}
// RectMatrix(m, const Rect *src, const Rect *dst)
static void sh_RectMatrix(PPC *c)
{
	QRect s = RECT(A(1)), d = RECT(A(2));
	double sw = s.right - s.left, sh = s.bottom - s.top;
	double sx = sw ? (d.right - d.left) / sw : 1, sy = sh ? (d.bottom - d.top) / sh : 1;
	double t[9] = {sx, 0, 0, 0, sy, 0, d.left - s.left * sx, d.top - s.top * sy, 1};
	mat_put(A(0), t);
}


// ---- the Image Compression Manager: JPEG on ImageIO -----------------------------------------------------

#import <ImageIO/ImageIO.h>

// ImageDescription: idSize cType resvd1 resvd2 dataRefIndex version revisionLevel vendor temporalQuality
// spatialQuality width(+32) height(+34) hRes vRes dataSize(+44) frameCount name[32] depth(+82) clutID
static void put_desc(uint32_t h, uint32_t ctype, int w, int ht, uint32_t size, uint32_t quality)
{
	if (!is_handle(h))
		return;
	HSetSize(h, 86);
	uint32_t d = HP(h);
	memset(G(d), 0, 86);
	ST32(d, 86);
	ST32(d + 4, ctype);
	ST16(d + 16, 1);
	ST16(d + 18, 1);
	ST32(d + 20, 'appl');
	ST32(d + 28, quality);
	ST16(d + 32, (uint32_t)w);
	ST16(d + 34, (uint32_t)ht);
	ST32(d + 36, 72 << 16);
	ST32(d + 40, 72 << 16);
	ST32(d + 44, size);
	ST16(d + 48, 1);
	const char *nm = ctype == 'jpeg' ? "Photo - JPEG" : "None";
	ST8(d + 50, (uint32_t)strlen(nm));
	memcpy(G(d + 51), nm, strlen(nm));
	ST16(d + 82, 24);
	ST16(d + 84, 0xffff);
}

// the pixels of a PixMap within r (its own coordinates) as BGRA
static uint8_t *pixmap_bgra(uint32_t pmh, QRect r, int *w, int *h)
{
	if (!is_handle(pmh) || !HP(pmh))
		return NULL;
	uint32_t pm = HP(pmh);
	Port *p = port_of_bits(pm);
	QRect b = p ? p->bounds : RECT(pm + 6);
	if (r.right <= r.left || r.bottom <= r.top)
		r = b;
	*w = r.right - r.left;
	*h = r.bottom - r.top;
	if (*w <= 0 || *h <= 0)
		return NULL;
	uint32_t *out = calloc((size_t)*w * *h, 4);
	if (p)
		port_shadow_sync(p, 0);
	uint32_t base = p ? p->pix : LD32(pm);
	int32_t rb = p ? p->rowBytes : (int32_t)(LD16(pm + 4) & 0x3fff);
	int depth = p ? 32 : (int)LD16(pm + 32);
	for (int y = 0; y < *h; y++)
		for (int x = 0; x < *w; x++) {
			int sx = r.left + x - b.left, sy = r.top + y - b.top;
			if (sx < 0 || sy < 0 || sx >= b.right - b.left || sy >= b.bottom - b.top)
				continue;
			uint32_t v;
			if (depth == 16) {
				uint32_t q = LD16(base + (uint32_t)(sy * rb + sx * 2));
				int rr = (q >> 10) & 31, gg = (q >> 5) & 31, bb = q & 31;
				v = 0xffu << 24 | (uint32_t)(rr << 3 | rr >> 2) << 16 | (uint32_t)(gg << 3 | gg >> 2) << 8 | (uint32_t)(bb << 3 | bb >> 2);
			} else
				v = LD32(base + (uint32_t)(sy * rb + sx * 4));   // A R G B as a value (the alpha the pixels have)
			out[(size_t)y * *w + x] = v;   // host word A R G B: bytes B G R A
		}
	return (uint8_t *)out;
}

static NSData *jpeg_encode(const uint8_t *bgra, int w, int h, double q)
{
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef cg = CGBitmapContextCreate((void *)bgra, w, h, 8, (size_t)w * 4, cs, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
	CGImageRef img = CGBitmapContextCreateImage(cg);
	CGContextRelease(cg);
	CGColorSpaceRelease(cs);
	NSMutableData *d = [NSMutableData data];
	CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)d, CFSTR("public.jpeg"), 1, NULL);
	CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @(q)});
	CGImageDestinationFinalize(dst);
	CFRelease(dst);
	CGImageRelease(img);
	return d;
}

static double codec_q(uint32_t q) { return q >= 0x3ff ? 1.0 : q <= 0 ? 0.1 : 0.1 + 0.9 * q / 1023.0; }

// GetMaxCompressionSize(PixMapHandle, const Rect *, short depth, CodecQ, CodecType, CompressorComponent, long *size)
static void sh_GetMaxCompressionSize(PPC *c)
{
	QRect r = A(1) ? RECT(A(1)) : (QRect){0};
	int w = r.right - r.left, h = r.bottom - r.top;
	if (w <= 0 || h <= 0) {
		uint32_t pm = is_handle(A(0)) ? HP(A(0)) : 0;
		QRect b = pm ? RECT(pm + 6) : (QRect){0};
		w = b.right - b.left;
		h = b.bottom - b.top;
	}
	if (A(6))
		ST32(A(6), (uint32_t)(w * h * 4 + 4096));
	RET_OK(c);
}

static uint32_t compress(uint32_t pmh, QRect r, uint32_t q, uint32_t ctype, uint32_t desc, uint32_t data)
{
	int w, h;
	uint8_t *px = pixmap_bgra(pmh, r, &w, &h);
	if (!px)
		return (uint32_t)-50;
	NSData *d;
	if (getenv("PPC_DBG_ICM")) {
		int a0 = 0, a255 = 0;
		for (size_t i = 0; i < (size_t)w * h; i++) {
			uint32_t a = ((uint32_t *)px)[i] >> 24;
			a0 += a == 0;
			a255 += a == 255;
		}
		ppc_log("compress asked for '%c%c%c%c' %dx%d: alpha 0 %d, 255 %d, other %d; corner %08x", ctype >> 24, ctype >> 16, ctype >> 8,
			ctype, w, h, a0, a255, w * h - a0 - a255, ((uint32_t *)px)[0]);
	}
	if (ctype != 'jpeg' && ctype != 'mjpa' && ctype != 'mjpb') {   // the rest: lossless, so keys and alpha survive
		NSMutableData *m = [NSMutableData dataWithLength:(size_t)w * h * 4];
		uint32_t *o = m.mutableBytes;
		for (size_t i = 0; i < (size_t)w * h; i++)
			o[i] = __builtin_bswap32(((uint32_t *)px)[i]);
		d = m;
		ctype = 'raw ';
	} else {
		for (size_t i = 0; i < (size_t)w * h; i++)
			((uint32_t *)px)[i] |= 0xff000000u;
		d = jpeg_encode(px, w, h, codec_q(q)), ctype = 'jpeg';
	}
	free(px);
	memcpy(G(data), d.bytes, d.length);
	put_desc(desc, ctype, w, h, (uint32_t)d.length, q);
	if (getenv("PPC_DBG_ICM"))
		ppc_log("compress %dx%d '%c%c%c%c' -> %lu bytes", w, h, ctype >> 24, ctype >> 16, ctype >> 8, ctype, (unsigned long)d.length);
	return 0;
}

// CompressImage(PixMapHandle, const Rect *, CodecQ, CodecType, ImageDescriptionHandle, Ptr data)
static void sh_CompressImage(PPC *c) { RET(compress(A(0), A(1) ? RECT(A(1)) : (QRect){0}, A(2), A(3), A(4), A(5))); }
// FCompressImage(PixMapHandle, const Rect *, short depth, CodecQ, CodecType, CompressorComponent, CTabHandle, CodecFlags,
//                long bufferSize, ICMFlushProcRecordPtr, ICMDataProcRecordPtr, ImageDescriptionHandle, Ptr data)
static void sh_FCompressImage(PPC *c) { RET(compress(A(0), A(1) ? RECT(A(1)) : (QRect){0}, A(3), A(4), A(11), A(12))); }

// the image of a description and its data, decoded into the PixMap: the source rectangle mapped onto dst
static uint32_t decompress(uint32_t data, uint32_t desc, uint32_t pmh, QRect dst)
{
	if (!is_handle(desc) || !HP(desc) || !is_handle(pmh) || !HP(pmh))
		return (uint32_t)-50;
	uint32_t d = HP(desc), ctype = LD32(d + 4), size = LD32(d + 44);
	int w = (int16_t)LD16(d + 32), h = (int16_t)LD16(d + 34);
	Port *p = port_of_bits(HP(pmh));
	if (!p)
		return (uint32_t)-50;
	if (getenv("PPC_DBG_ICM"))
		ppc_log("decompress '%c%c%c%c' %dx%d %u bytes -> %d,%d,%d,%d", ctype >> 24, ctype >> 16, ctype >> 8, ctype, w, h, size,
			dst.top, dst.left, dst.bottom, dst.right);
	if (ctype == 'raw ') {
		uint8_t *b = malloc((size_t)w * h * 4);
		for (size_t i = 0; i < (size_t)w * h; i++)
			((uint32_t *)b)[i] = LD32(data + 4 * (uint32_t)i);   // big-endian A R G B: the host word blit takes
		blit(p, dst, b, w, h, (size_t)w * 4);
		free(b);
		return 0;
	}
	NSData *nd = [NSData dataWithBytes:G(data) length:size ? size : 1 << 20];
	CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)nd, NULL);
	CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
	if (src)
		CFRelease(src);
	if (!img)
		return (uint32_t)-8961;   // codecBadDataErr
	int iw, ih;
	uint8_t *b = cg_bgra(img, &iw, &ih);
	CGImageRelease(img);
	blit(p, dst, b, iw, ih, (size_t)iw * 4);
	free(b);
	return 0;
}

// a sample of a movie made in memory as host words A R G B
static uint8_t *sample_bgra(KPSample *s, int *w, int *h)
{
	if (s->desc.length < 86)
		return NULL;
	const uint8_t *d = s->desc.bytes;
	uint32_t ctype = (uint32_t)d[4] << 24 | d[5] << 16 | d[6] << 8 | d[7];
	*w = d[32] << 8 | d[33];
	*h = d[34] << 8 | d[35];
	if (ctype == 'raw ') {
		if (s->data.length < (size_t)*w * *h * 4)
			return NULL;
		uint32_t *b = malloc((size_t)*w * *h * 4);
		const uint32_t *src = s->data.bytes;
		for (size_t i = 0; i < (size_t)*w * *h; i++)
			b[i] = __builtin_bswap32(src[i]);
		return (uint8_t *)b;
	}
	CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)s->data, NULL);
	CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
	if (src)
		CFRelease(src);
	if (!img)
		return NULL;
	uint8_t *b = cg_bgra(img, w, h);
	CGImageRelease(img);
	return b;
}

// a MatrixRecord applied to a rectangle (scale and translation)
static QRect mat_rect(uint32_t m, QRect r)
{
	if (!m)
		return r;
	double a = (int32_t)LD32(m) / 65536.0, d = (int32_t)LD32(m + 16) / 65536.0;
	double tx = (int32_t)LD32(m + 24) / 65536.0, ty = (int32_t)LD32(m + 28) / 65536.0;
	return (QRect){(int16_t)lround(r.top * d + ty), (int16_t)lround(r.left * a + tx), (int16_t)lround(r.bottom * d + ty),
		(int16_t)lround(r.right * a + tx)};
}

static QRect desc_rect(uint32_t desc)
{
	uint32_t d = is_handle(desc) ? HP(desc) : 0;
	return d ? (QRect){0, 0, (int16_t)LD16(d + 34), (int16_t)LD16(d + 32)} : (QRect){0};
}

// DecompressImage(Ptr data, ImageDescriptionHandle, PixMapHandle dst, const Rect *srcRect, const Rect *dstRect, short mode, RgnHandle mask)
static void sh_DecompressImage(PPC *c)
{
	QRect dr = A(4) ? RECT(A(4)) : desc_rect(A(1));
	RET(decompress(A(0), A(1), A(2), dr));
}
// FDecompressImage(Ptr data, ImageDescriptionHandle, PixMapHandle dst, const Rect *srcRect, MatrixRecordPtr, short mode,
//                  RgnHandle mask, PixMapHandle matte, const Rect *matteRect, CodecQ, DecompressorComponent, long bufferSize,
//                  ICMDataProcRecordPtr, ICMProgressProcRecordPtr)
static void sh_FDecompressImage(PPC *c)
{
	QRect sr = A(3) ? RECT(A(3)) : desc_rect(A(1));
	RET(decompress(A(0), A(1), A(2), mat_rect(A(4), sr)));
}

static const ShimDef movie_shims[] = {
	S(OpenMovieFile), S(CloseMovieFile), S(DeleteMovieFile), S(NewMovieFromFile), S(NewMovieFromDataRef),
	S(NewMovieFromUserProc), S(NewMovie), S(DisposeMovie), S(GetMoviesError), S(MoviesTask), S(SetMovieGWorld),
	S(GetMovieGWorld), S(GetMovieBox), S(SetMovieBox), S(GetMovieNaturalBoundsRect), S(SetMovieActive), S(SetMovieClipRgn),
	S(SetMovieCoverProcs), S(GetMoviePict), S(GetMovieTimeScale), S(SetMovieTimeScale), S(GetMovieDuration), S(GetMovieTime),
	S(SetMovieTimeValue), S(SetMovieTime), S(GoToBeginningOfMovie), S(SetMoviePosterTime), S(StartMovie), S(StopMovie),
	S(IsMovieDone), S(GetMovieRate), S(SetMovieRate), S(SetMovieVolume), S(GetMovieVolume), S(GetMovieNextInterestingTime),
	S(GetMovieTrackCount), S(GetMovieIndTrack), S(GetMovieTrack), S(GetTrackID), S(GetTrackMedia), S(GetTrackDuration),
	S(GetTrackDimensions), S(SetTrackDimensions), S(GetTrackMatrix), S(SetTrackMatrix), S(GetTrackLayer), S(SetTrackLayer),
	S(GetTrackVolume), S(SetTrackUsage), S(SetTrackLoadSettings), S(GetMediaHandlerDescription), S(GetMediaTimeScale),
	S(GetMediaDuration), S(GetMediaHandler), S(MediaSetGraphicsMode), S(GetMovieDataSize),
	S(CreateMovieFile), S(NewMovieTrack), S(NewTrackMedia), S(BeginMediaEdits), S(EndMediaEdits), S(AddMediaSample),
	S(InsertMediaIntoTrack), S(InsertTrackSegment), S(DeleteTrackSegment), S(ScaleTrackSegment), S(InsertMovieSegment),
	S(AddMovieResource), S(PutMovieIntoDataFork), S(FlattenMovie), S(FlattenMovieData), S(CopyTrackSettings),
	S(AddTrackReference), S(SetMediaInputMap), S(MediaTrackReferencesChanged),
	S(QTNewGWorld), S(QTNewGWorldFromPtr), S(QTGetPixMapHandleRowBytes), S(GetGWorldDevice), S(UpdateGWorld),
	S(GetPixelsState), S(SetPixelsState), S(SetIdentityMatrix), S(TranslateMatrix), S(ScaleMatrix), S(RectMatrix),
	S(GetMaxCompressionSize), S(CompressImage), S(FCompressImage), S(DecompressImage), S(FDecompressImage),
};
REGISTER(movie_shims)
