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
	NSString *path;              // CreateMovieFile's file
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

@class KPTrack;

// a stretch of a track: what its source track shows from sstart for sdur (seconds), shown from dstart for ddur
@interface KPEdit : NSObject {
@public
	KPTrack *src;                // a track made in memory (its own samples) or a track of a movie file
	double sstart, sdur, dstart, ddur;
}
@end
@implementation KPEdit
@end

@interface KPTrack : NSObject {
@public
	uint32_t tok, media;
	KPMovie *movie;
	AVAssetTrack *at;
	uint32_t type;               // 'vide' 'soun'
	int index;
	int32_t tid;
	// made in memory: the media's samples, and the edits that place media (its own or other tracks') in the track
	NSMutableArray<KPSample *> *samples;
	NSMutableArray<KPEdit *> *edits;
	NSMutableArray<KPTrack *> *refs;   // an effect's sources (AddTrackReference)
	NSData *inputmap;
	int32_t mscale, mdur;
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
static KPMovie *mov_new(void);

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

static KPMovie *mov_image(NSString *path);
static NSMutableDictionary<NSString *, KPMovie *> *written;
static KPMovie *mov_clone(KPMovie *src);

static KPMovie *mov_open(NSString *path)
{
	NSDictionary *o = @{AVURLAssetPreferPreciseDurationAndTimingKey: @YES};
	AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:o];
	if (!a.tracks.count)
		return mov_image(path);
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
	KPMovie *m = nil;
	if ([p isKindOfClass:NSString.class])
		m = written[p] ? mov_clone(written[p]) : mov_open(p);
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
static double trk_end(KPTrack *k);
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
		return RET((uint32_t)to_tv(k->movie, trk_end(k)));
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

static KPTrack *trk_new(KPMovie *m, uint32_t type, int w, int h)
{
	KPTrack *k = [KPTrack new];
	k->tok = tok_new(NULL, 32, TAG_TRACK);
	k->media = tok_new(NULL, 32, TAG_MEDIA);
	k->movie = m;
	k->index = (int)m->tracks.count + 1;
	k->tid = k->index;
	k->w = w;
	k->h = h;
	k->type = type;
	k->enabled = 1;
	k->samples = [NSMutableArray array];
	k->edits = [NSMutableArray array];
	k->mscale = 600;
	keep(k->tok, k);
	[m->tracks addObject:k];
	if (k->w > m->natw)
		m->natw = k->w;
	if (k->h > m->nath)
		m->nath = k->h;
	if (m->box.right <= m->box.left || (m->box.right - m->box.left < m->natw && !m->asset))
		m->box = (QRect){0, 0, (int16_t)m->nath, (int16_t)m->natw};
	return k;
}

// NewMovieTrack(movie, Fixed width, Fixed height, short volume)
static void sh_NewMovieTrack(PPC *c)
{
	KPMovie *m = MOV(A(0));
	if (!m) {
		movies_error = invalidMovie;
		return RET(0);
	}
	int w = (int)((int32_t)A(1) >> 16), h = (int)((int32_t)A(2) >> 16);
	KPTrack *k = trk_new(m, w > 0 ? 'vide' : 'soun', w, h);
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
	k->type = A(1);
	k->mscale = (int32_t)A(2) > 0 ? (int32_t)A(2) : 600;
	MLOG("NewTrackMedia %08x '%c%c%c%c' scale %d -> %08x", A(0), A(1) >> 24, A(1) >> 16, A(1) >> 8, A(1), k->mscale, k->media);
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

// ---- edits ----------------------------------------------------------------------------------------------

static double trk_end(KPTrack *k)
{
	if (k->at)
		return CMTimeGetSeconds(CMTimeRangeGetEnd(k->at.timeRange));
	double e = 0;
	for (KPEdit *x in k->edits)
		e = MAX(e, x->dstart + x->ddur);
	return e;
}
static void mov_update_dur(KPMovie *m)
{
	if (m->asset)
		return;
	double e = 0;
	for (KPTrack *k in m->tracks)
		e = MAX(e, trk_end(k));
	m->dur = to_tv(m, e);
	m->need_draw = 1;
}
static KPEdit *edit_new(KPTrack *src, double ss, double sd, double ds, double dd)
{
	KPEdit *e = [KPEdit new];
	e->src = src;
	e->sstart = ss;
	e->sdur = sd;
	e->dstart = ds;
	e->ddur = dd;
	return e;
}
// a track's edits (a file's track: all of its media where it is)
static NSArray<KPEdit *> *trk_edits(KPTrack *k)
{
	if (!k->at)
		return k->edits;
	CMTimeRange r = k->at.timeRange;
	double st = CMTimeGetSeconds(r.start), d = CMTimeGetSeconds(r.duration);
	if (!isfinite(st))
		st = 0;
	if (!isfinite(d) || d <= 0)
		d = (double)k->movie->dur / k->movie->scale;
	return @[edit_new(k, st, d, st, d)];
}
// the part of a track from in for dur, its times from 0
static NSArray<KPEdit *> *edits_slice(KPTrack *k, double in, double dur)
{
	NSMutableArray *out = [NSMutableArray array];
	for (KPEdit *e in trk_edits(k)) {
		double a = MAX(in, e->dstart), b = MIN(in + dur, e->dstart + e->ddur);
		if (b <= a + 1e-9)
			continue;
		double r = e->ddur > 0 ? e->sdur / e->ddur : 1;
		[out addObject:edit_new(e->src, e->sstart + (a - e->dstart) * r, (b - a) * r, a - in, b - a)];
	}
	return out;
}
// splits the edit at t so that no edit spans it
static void edits_split(KPTrack *k, double t)
{
	for (NSUInteger i = 0; i < k->edits.count; i++) {
		KPEdit *e = k->edits[i];
		if (t > e->dstart + 1e-9 && t < e->dstart + e->ddur - 1e-9) {
			double r = e->ddur > 0 ? e->sdur / e->ddur : 1, d1 = t - e->dstart;
			KPEdit *e2 = edit_new(e->src, e->sstart + d1 * r, e->sdur - d1 * r, t, e->ddur - d1);
			e->sdur = d1 * r;
			e->ddur = d1;
			[k->edits insertObject:e2 atIndex:i + 1];
			return;
		}
	}
}
// inserts edits (times from 0) at t, moving what is after t later by len
static void edits_insert(KPTrack *k, double t, NSArray<KPEdit *> *add, double len)
{
	edits_split(k, t);
	for (KPEdit *e in k->edits)
		if (e->dstart >= t - 1e-9)
			e->dstart += len;
	for (KPEdit *e in add)
		[k->edits addObject:edit_new(e->src, e->sstart, e->sdur, e->dstart + t, e->ddur)];
	[k->edits sortUsingComparator:^NSComparisonResult(KPEdit *a, KPEdit *b) {
		return a->dstart < b->dstart ? NSOrderedAscending : a->dstart > b->dstart ? NSOrderedDescending : NSOrderedSame;
	}];
}

// InsertMediaIntoTrack(track, TimeValue trackStart, TimeValue mediaTime, TimeValue mediaDuration, Fixed mediaRate)
static void sh_InsertMediaIntoTrack(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (!k || k->at)
		return RET(invalidTrack);
	KPMovie *m = k->movie;
	double ms = k->mscale > 0 ? k->mscale : 600, rate = (int32_t)A(4) > 0 ? (int32_t)A(4) / 65536.0 : 1;
	double sd = (int32_t)A(3) / ms, at = (int32_t)A(1) < 0 ? trk_end(k) : (int32_t)A(1) / (double)m->scale;
	edits_insert(k, at, @[edit_new(k, (int32_t)A(2) / ms, sd, 0, sd / rate)], sd / rate);
	mov_update_dur(m);
	MLOG("InsertMediaIntoTrack %08x at %.3f media %d+%d -> movie dur %d", A(0), at, (int32_t)A(2), (int32_t)A(3), m->dur);
	RET_OK(c);
}

// a copy of a track's kind and settings in another movie
static KPTrack *trk_like(KPMovie *m, KPTrack *src)
{
	int w = src->w, h = src->h;
	if (src->at && src->type == 'vide') {
		w = src->movie->natw;
		h = src->movie->nath;
	}
	KPTrack *k = trk_new(m, src->type, w, h);
	k->mode = src->mode;
	k->op = src->op;
	k->tx = src->tx;
	k->ty = src->ty;
	k->layer = src->layer;
	k->mscale = src->at ? src->movie->scale : src->mscale;
	return k;
}

// InsertMovieSegment(Movie src, Movie dst, TimeValue srcIn, TimeValue srcDuration, TimeValue dstIn): the source's
// tracks from srcIn as new tracks of dst at dstIn
static void sh_InsertMovieSegment(PPC *c)
{
	KPMovie *src = MOV(A(0)), *dst = MOV(A(1));
	if (!src || !dst || dst->asset)
		return RET(invalidMovie);
	double in = (int32_t)A(2) / (double)src->scale, dur = (int32_t)A(3) / (double)src->scale, at = (int32_t)A(4) / (double)dst->scale;
	for (KPTrack *k in src->tracks.copy) {
		if (k->type != 'vide' && k->type != 'soun')
			continue;
		KPTrack *n = trk_like(dst, k);
		edits_insert(n, at, edits_slice(k, in, dur), dur);
	}
	mov_update_dur(dst);
	MLOG("InsertMovieSegment %08x %.3f+%.3f -> %08x at %.3f: %lu tracks, dur %d", A(0), in, dur, A(1), at, (unsigned long)dst->tracks.count, dst->dur);
	RET_OK(c);
}
// InsertTrackSegment(Track src, Track dst, TimeValue srcIn, TimeValue srcDuration, TimeValue dstIn)
static void sh_InsertTrackSegment(PPC *c)
{
	KPTrack *src = TRK(A(0)), *dst = TRK(A(1));
	if (!src || !dst || dst->at)
		return RET(invalidTrack);
	double in = (int32_t)A(2) / (double)src->movie->scale, dur = (int32_t)A(3) / (double)src->movie->scale;
	double at = (int32_t)A(4) / (double)dst->movie->scale;
	edits_insert(dst, at, edits_slice(src, in, dur), dur);
	mov_update_dur(dst->movie);
	MLOG("InsertTrackSegment %08x %.3f+%.3f -> %08x at %.3f", A(0), in, dur, A(1), at);
	RET_OK(c);
}
// DeleteTrackSegment(track, TimeValue startTime, TimeValue duration)
static void sh_DeleteTrackSegment(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (!k || k->at)
		return RET(invalidTrack);
	double t = (int32_t)A(1) / (double)k->movie->scale, d = (int32_t)A(2) / (double)k->movie->scale;
	edits_split(k, t);
	edits_split(k, t + d);
	for (KPEdit *e in k->edits.copy)
		if (e->dstart >= t - 1e-9 && e->dstart + e->ddur <= t + d + 1e-9)
			[k->edits removeObject:e];
		else if (e->dstart >= t + d - 1e-9)
			e->dstart -= d;
	mov_update_dur(k->movie);
	RET_OK(c);
}
// ScaleTrackSegment(track, TimeValue startTime, TimeValue oldDuration, TimeValue newDuration)
static void sh_ScaleTrackSegment(PPC *c)
{
	KPTrack *k = TRK(A(0));
	if (!k || k->at)
		return RET(invalidTrack);
	double sc = k->movie->scale, t = (int32_t)A(1) / sc, od = (int32_t)A(2) / sc, nd = (int32_t)A(3) / sc;
	if (od <= 0)
		return RET(paramErr);
	edits_split(k, t);
	edits_split(k, t + od);
	for (KPEdit *e in k->edits)
		if (e->dstart >= t + od - 1e-9)
			e->dstart += nd - od;
		else if (e->dstart >= t - 1e-9) {
			e->dstart = t + (e->dstart - t) * nd / od;
			e->ddur = e->ddur * nd / od;
		}
	mov_update_dur(k->movie);
	MLOG("ScaleTrackSegment %08x %.3f %.3f -> %.3f", A(0), t, od, nd);
	RET_OK(c);
}
// CopyTrackSettings(Track src, Track dst): matrix, clip, graphics mode, layer
static void sh_CopyTrackSettings(PPC *c)
{
	KPTrack *s = TRK(A(0)), *d = TRK(A(1));
	if (!s || !d)
		return RET(invalidTrack);
	d->mode = s->mode;
	d->op = s->op;
	d->tx = s->tx;
	d->ty = s->ty;
	d->layer = s->layer;
	RET_OK(c);
}

static uint8_t *sample_bgra(KPSample *s, int *w, int *h);
static uint8_t *frame_at(KPMovie *m, double s, int *w, int *h);

void fx_compose(const uint8_t *d, uint32_t n, double t, const uint32_t *a, int aw, int ah, const uint32_t *b, int bw, int bh, uint32_t *out,
	int w, int h);
static uint8_t *trk_frame(KPTrack *k, double s, int hold_last, int *w, int *h);

static inline uint32_t argb_pixv(uint32_t v) { return PIXV((v >> 16) & 255, (v >> 8) & 255, v & 255); }
static inline uint32_t pixv_argb(uint32_t v) { return 0xff000000u | ((v >> 8) & 255) << 16 | ((v >> 16) & 255) << 8 | (v >> 24); }

// an effect sample (its data an effect description) between the track's sources at s, t of the way through
static uint8_t *effect_frame(KPTrack *k, KPSample *smp, double s, double t, int *w, int *h)
{
	int aw = 0, ah = 0, bw = 0, bh = 0;
	uint32_t *a = k->refs.count > 0 ? (uint32_t *)trk_frame(k->refs[0], s, 1, &aw, &ah) : NULL;
	uint32_t *b = k->refs.count > 1 ? (uint32_t *)trk_frame(k->refs[1], s, 1, &bw, &bh) : NULL;
	*w = k->w > 0 ? k->w : (aw ? aw : bw);
	*h = k->h > 0 ? k->h : (ah ? ah : bh);
	if (*w <= 0 || *h <= 0) {
		free(a);
		free(b);
		return NULL;
	}
	for (int i = 0; a && i < aw * ah; i++)
		a[i] = argb_pixv(a[i]);
	for (int i = 0; b && i < bw * bh; i++)
		b[i] = argb_pixv(b[i]);
	static int logged;
	if (logged++ < 4)
		MLOG("effect frame of %08x at %.3f (%.2f): sources %lu, A %dx%d B %dx%d", k->tok, s, t, (unsigned long)k->refs.count, aw, ah, bw, bh);
	uint32_t *out = malloc((size_t)*w * *h * 4);
	fx_compose(smp->data.bytes, (uint32_t)smp->data.length, t < 0 ? 0 : t > 1 ? 1 : t, a, aw, ah, b, bw, bh, out, *w, *h);
	for (int i = 0; i < *w * *h; i++)
		out[i] = pixv_argb(out[i]);
	free(a);
	free(b);
	return (uint8_t *)out;
}

// a video track's picture at s (host words A R G B), NULL where it shows nothing
static uint8_t *trk_frame(KPTrack *k, double s, int hold_last, int *w, int *h)
{
	NSArray<KPEdit *> *ed = trk_edits(k);
	KPEdit *e = nil;
	for (KPEdit *x in ed)
		if (s >= x->dstart - 1e-9 && s < x->dstart + x->ddur - 1e-9) {
			e = x;
			break;
		}
	if (!e && hold_last && ed.count && s >= trk_end(k) - 1e-9) {
		e = ed.lastObject;
		s = e->dstart + e->ddur - 1e-4;
	}
	if (!e)
		return NULL;
	double st = e->sstart + (e->ddur > 0 ? (s - e->dstart) * e->sdur / e->ddur : 0);
	KPTrack *src = e->src;
	if (src->at)
		return frame_at(src->movie, st, w, h);
	if (src != k && !src->samples.count)
		return trk_frame(src, st, 1, w, h);
	if (!src->samples.count)
		return NULL;
	int32_t mt = (int32_t)floor(st * src->mscale + 1e-6);
	KPSample *smp = src->samples.lastObject;
	for (KPSample *x in src->samples)
		if (mt >= x->t && mt < x->t + x->dur) {
			smp = x;
			break;
		}
	if (smp->data.length >= 20 && !memcmp((const uint8_t *)smp->data.bytes + 16, "sean", 4))
		return effect_frame(src, smp, st, (smp->dur > 0 ? (st * src->mscale - smp->t) / smp->dur : 1), w, h);
	return sample_bgra(smp, w, h);
}

// the video tracks at s composited into 32-bit pixels (bytes X R G B) covering bounds, the movie's box in them
static QRect mem_composite(KPMovie *m, double s, uint32_t *base, size_t stride, QRect bounds, QRect box, int hold_last)
{
	NSArray *order = [m->tracks sortedArrayUsingComparator:^NSComparisonResult(KPTrack *a, KPTrack *b) {
		return a->layer > b->layer ? NSOrderedAscending : a->layer < b->layer ? NSOrderedDescending : NSOrderedSame;
	}];
	double sx = m->natw ? (double)(box.right - box.left) / m->natw : 1, sy = m->nath ? (double)(box.bottom - box.top) / m->nath : 1;
	QRect dirty = {0, 0, 0, 0};
	NSMutableSet *sources = [NSMutableSet set];   // an effect's sources show only through the effect
	for (KPTrack *k in m->tracks)
		for (KPTrack *r in k->refs)
			[sources addObject:[NSValue valueWithNonretainedObject:r]];
	for (KPTrack *k in order) {
		if (k->type != 'vide' || !k->enabled || k->w <= 0 || k->h <= 0 || [sources containsObject:[NSValue valueWithNonretainedObject:k]])
			continue;
		int iw, ih;
		uint8_t *px = trk_frame(k, s, hold_last, &iw, &ih);
		if (!px)
			continue;
		QRect r = {(int16_t)lround(box.top + k->ty * sy), (int16_t)lround(box.left + k->tx * sx),
			(int16_t)lround(box.top + (k->ty + k->h) * sy), (int16_t)lround(box.left + (k->tx + k->w) * sx)};
		int rw = r.right - r.left, rh = r.bottom - r.top;
		int x0 = MAX(r.left, bounds.left), x1 = MIN(r.right, bounds.right);
		int y0 = MAX(r.top, bounds.top), y1 = MIN(r.bottom, bounds.bottom);
		int mode = k->mode & 0xffff;
		for (int y = y0; y < y1 && rw > 0 && rh > 0; y++) {
			const uint32_t *row = (const uint32_t *)px + (size_t)((y - r.top) * ih / rh) * iw;
			uint32_t *o = base + (size_t)(y - bounds.top) * stride + (x0 - bounds.left);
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
	return dirty;
}

// the movie at s into its GWorld
static void mem_draw(KPMovie *m, Port *p, double s)
{
	port_shadow_sync(p, 0);
	QRect dirty = mem_composite(m, s, PIXP(p, p->bounds.left, p->bounds.top), (size_t)p->rowBytes / 4, p->bounds, m->box, 1);
	if (p->shadow) {
		p->shadow_state = 0;
		port_shadow_sync(p, 1);
	}
	if (dirty.right > dirty.left)
		qd_dirty(p, dirty);
	MLOG("movie %08x in memory at %.3f drawn to %08x", m->tok, s, p->tok);
}

// ---- making movie files: not available ------------------------------------------------------------------

static KPTrack *trk_new(KPMovie *m, uint32_t type, int w, int h);
static void mov_update_dur(KPMovie *m);
static KPEdit *edit_new(KPTrack *src, double ss, double sd, double ds, double dd);

// a still image opened as a movie (QuickTime's graphics importer): one frame a 30th of a second long (the game
// fills a slide's time with copies of it)
static KPMovie *mov_image(NSString *path)
{
	NSData *d = [NSData dataWithContentsOfFile:path];
	CGImageSourceRef src = d ? CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL) : NULL;
	CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
	if (src)
		CFRelease(src);
	if (!img)
		return nil;
	int w = (int)CGImageGetWidth(img), h = (int)CGImageGetHeight(img);
	CGImageRelease(img);
	KPMovie *m = mov_new();
	KPTrack *k = trk_new(m, 'vide', w, h);
	KPSample *smp = [KPSample new];
	smp->data = d;
	NSMutableData *desc = [NSMutableData dataWithLength:86];
	uint8_t *b = desc.mutableBytes;
	b[3] = 86;
	memcpy(b + 4, "jpeg", 4);   // any type but raw: decoded by ImageIO
	b[32] = (uint8_t)(w >> 8), b[33] = (uint8_t)w, b[34] = (uint8_t)(h >> 8), b[35] = (uint8_t)h;
	smp->desc = desc;
	smp->dur = 20;
	[k->samples addObject:smp];
	[k->edits addObject:edit_new(k, 0, 1.0 / 30, 0, 1.0 / 30)];
	mov_update_dur(m);
	m->fps = 15;
	m->need_draw = 1;
	MLOG("movie from image %s: %dx%d", path.lastPathComponent.UTF8String, w, h);
	return m;
}

// CreateMovieFile(const FSSpec *, OSType creator, ScriptCode, long flags, short *resRefNum, Movie *newmovie): an empty
// file now; the movie is written there when it is put into the file
static void sh_CreateMovieFile(PPC *c)
{
	char p[1024];
	uint32_t flags = A(3);
	if (!fsspec_path(A(0), p, sizeof p))
		return RET(fnfErr);
	if (flags & 0x80000000u)    // createMovieFileDeleteCurFile
		unlink(p);
	FILE *f = fopen(p, "ab");
	if (!f)
		return RET(ioErr);
	fclose(f);
	int16_t ref = 0;
	if (!(flags & 0x20000000u)) {   // createMovieFileDontOpenFile
		ref = next_mfile++;
		keep(0x7f000000u | (uint16_t)ref, @(p));
	}
	if (A(4))
		ST16(A(4), (uint16_t)ref);
	KPMovie *m = nil;
	if (!(flags & 0x40000000u)) {   // createMovieFileDontCreateMovie
		m = mov_new();
		m->path = @(p);
	}
	if (A(5))
		ST32(A(5), m ? m->tok : 0);
	MLOG("CreateMovieFile %s flags %08x -> ref %d movie %08x", p, flags, ref, m ? m->tok : 0);
	movies_error = 0;
	RET_OK(c);
}

// ---- writing movie files -------------------------------------------------------------------------------

const char *fref_path(int16_t ref);
static QRect mem_composite(KPMovie *m, double s, uint32_t *base, size_t stride, QRect bounds, QRect box, int hold_last);

// movies put into files here, by path: opening one gives a copy of the movie (the program's transitions)
static NSMutableDictionary<NSString *, KPMovie *> *written;

static KPMovie *mov_clone(KPMovie *src)
{
	KPMovie *m = mov_new();
	m->scale = src->scale;
	m->dur = src->dur;
	m->natw = src->natw;
	m->nath = src->nath;
	m->box = src->box;
	m->fps = src->fps;
	NSMutableDictionary *map = [NSMutableDictionary dictionary];
	for (KPTrack *k in src->tracks) {
		KPTrack *n = trk_new(m, k->type, k->w, k->h);
		n->mode = k->mode;
		n->op = k->op;
		n->tx = k->tx;
		n->ty = k->ty;
		n->layer = k->layer;
		n->mscale = k->mscale;
		n->mdur = k->mdur;
		n->samples = k->samples.mutableCopy;
		map[[NSValue valueWithNonretainedObject:k]] = n;
	}
	for (KPTrack *k in src->tracks) {
		KPTrack *n = map[[NSValue valueWithNonretainedObject:k]];
		n->inputmap = k->inputmap;
		for (KPTrack *r in k->refs) {
			if (!n->refs)
				n->refs = [NSMutableArray array];
			[n->refs addObject:map[[NSValue valueWithNonretainedObject:r]] ?: r];
		}
		for (KPEdit *e in trk_edits(k)) {
			KPTrack *s2 = map[[NSValue valueWithNonretainedObject:e->src]] ?: e->src;
			[n->edits addObject:edit_new(s2, e->sstart, e->sdur, e->dstart, e->ddur)];
		}
	}
	mov_update_dur(m);
	m->box = src->box;
	return m;
}

// the sound tracks' sources mixed as a composition
static AVMutableComposition *mov_sound(KPMovie *m)
{
	AVMutableComposition *comp = [AVMutableComposition composition];
	int n = 0;
	for (KPTrack *k in m->tracks) {
		if (k->type != 'soun')
			continue;
		AVMutableCompositionTrack *ct = nil;
		for (KPEdit *e in trk_edits(k)) {
			KPTrack *src = e->src;
			while (src && !src->at && src != k) {   // through tracks of movies made in memory to a file's
				NSArray *se = trk_edits(src);
				KPEdit *f = se.count ? se[0] : nil;
				src = f ? f->src : nil;
			}
			if (!src || !src->at || src->type != 'soun')
				continue;
			if (!ct)
				ct = [comp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
			CMTimeRange r = CMTimeRangeMake(CMTimeMakeWithSeconds(e->sstart, 44100), CMTimeMakeWithSeconds(e->sdur, 44100));
			CMTime at = CMTimeMakeWithSeconds(e->dstart, 44100);
			NSError *err = nil;
			if ([ct insertTimeRange:r ofTrack:src->at atTime:at error:&err]) {
				if (fabs(e->ddur - e->sdur) > 1e-3)
					[ct scaleTimeRange:CMTimeRangeMake(at, r.duration) toDuration:CMTimeMakeWithSeconds(e->ddur, 44100)];
				n++;
			} else
				MLOG("movie sound: %s", err.localizedDescription.UTF8String);
		}
	}
	return n ? comp : nil;
}

// the movie as a QuickTime file: H.264 frames of its video tracks, AAC of its sound tracks
static int mov_write(KPMovie *m, NSString *path)
{
	double dur = (double)m->dur / (m->scale > 0 ? m->scale : 600);
	int w = (m->box.right - m->box.left) & ~1, h = (m->box.bottom - m->box.top) & ~1;
	if (w <= 0 || h <= 0) {
		w = m->natw & ~1;
		h = m->nath & ~1;
	}
	if (w <= 0 || h <= 0 || dur <= 0) {
		ppc_log("movie export: nothing to write (%dx%d, %.2fs)", w, h, dur);
		return -1;
	}
	for (KPTrack *k in m->tracks) {
		NSArray *ed = trk_edits(k);
		KPEdit *e0 = ed.firstObject;
		KPSample *sm = e0 && !e0->src->at ? e0->src->samples.firstObject : nil;
		char ct[5] = "-";
		if (sm && sm->desc.length >= 8)
			snprintf(ct, sizeof ct, "%.4s", (const char *)sm->desc.bytes + 4);
		MLOG("export track %08x '%c%c%c%c' %dx%d layer %d mode %x refs %lu edits %lu (%.3f..%.3f) first src %08x '%s'%s", k->tok, k->type >> 24,
			k->type >> 16, k->type >> 8, k->type, k->w, k->h, k->layer, k->mode, (unsigned long)k->refs.count, (unsigned long)ed.count,
			e0 ? e0->dstart : 0, trk_end(k), e0 ? e0->src->tok : 0, ct, e0 && e0->src->at ? " (file)" : "");
	}
	NSString *tmp = [path stringByAppendingString:@".writing.mov"];
	[NSFileManager.defaultManager removeItemAtPath:tmp error:NULL];
	NSError *err = nil;
	AVAssetWriter *wr = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:tmp] fileType:AVFileTypeQuickTimeMovie error:&err];
	if (!wr) {
		ppc_log("movie export: %s", err.localizedDescription.UTF8String);
		return -1;
	}
	AVAssetWriterInput *vin = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
		AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(w), AVVideoHeightKey: @(h)}];
	vin.expectsMediaDataInRealTime = NO;
	AVAssetWriterInputPixelBufferAdaptor *ad = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vin
		sourcePixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(w),
		(id)kCVPixelBufferHeightKey: @(h)}];
	[wr addInput:vin];
	AVMutableComposition *snd = mov_sound(m);
	AVAssetReader *rd = nil;
	AVAssetReaderAudioMixOutput *aout = nil;
	AVAssetWriterInput *ain = nil;
	if (snd) {
		rd = [AVAssetReader assetReaderWithAsset:snd error:&err];
		aout = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:[snd tracksWithMediaType:AVMediaTypeAudio] audioSettings:@{
			AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @44100, AVNumberOfChannelsKey: @2, AVLinearPCMBitDepthKey: @16,
			AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO}];
		if (rd && [rd canAddOutput:aout]) {
			[rd addOutput:aout];
			AudioChannelLayout lay = {.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo};
			ain = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{AVFormatIDKey: @(kAudioFormatMPEG4AAC),
				AVSampleRateKey: @44100, AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @128000,
				AVChannelLayoutKey: [NSData dataWithBytes:&lay length:sizeof lay]}];
			ain.expectsMediaDataInRealTime = NO;
			[wr addInput:ain];
		} else
			rd = nil;
	}
	if (![wr startWriting]) {
		ppc_log("movie export: %s", wr.error.localizedDescription.UTF8String);
		return -1;
	}
	[wr startSessionAtSourceTime:kCMTimeZero];
	if (rd)
		[rd startReading];
	const int fps = 15;
	int frames = (int)ceil(dur * fps), *next = calloc(1, sizeof(int));
	dispatch_group_t g = dispatch_group_create();
	dispatch_queue_t vq = dispatch_queue_create("movie.video", NULL), aq = dispatch_queue_create("movie.audio", NULL);
	QRect bounds = {0, 0, (int16_t)h, (int16_t)w};
	uint32_t *pix = malloc((size_t)w * h * 4);
	dispatch_group_enter(g);
	[vin requestMediaDataWhenReadyOnQueue:vq usingBlock:^{
		while (vin.readyForMoreMediaData && *next >= 0) {
			if (*next >= frames) {
				[vin markAsFinished];
				*next = -1;
				dispatch_group_leave(g);
				return;
			}
			double t = (double)*next / fps;
			for (size_t i = 0; i < (size_t)w * h; i++)
				pix[i] = PIXV(0, 0, 0);
			mem_composite(m, t, pix, (size_t)w, bounds, bounds, 0);
			CVPixelBufferRef pb = NULL;
			CVPixelBufferPoolCreatePixelBuffer(NULL, ad.pixelBufferPool, &pb);
			if (pb) {
				CVPixelBufferLockBaseAddress(pb, 0);
				uint8_t *b = CVPixelBufferGetBaseAddress(pb);
				size_t rb = CVPixelBufferGetBytesPerRow(pb);
				for (int y = 0; y < h; y++) {
					uint32_t *o = (uint32_t *)(b + (size_t)y * rb), *in = pix + (size_t)y * w;
					for (int x = 0; x < w; x++)
						o[x] = __builtin_bswap32(in[x]) | 0xff000000u;   // bytes X R G B -> B G R A
				}
				CVPixelBufferUnlockBaseAddress(pb, 0);
				[ad appendPixelBuffer:pb withPresentationTime:CMTimeMake(*next, fps)];
				CVPixelBufferRelease(pb);
			}
			(*next)++;
		}
	}];
	if (rd) {
		dispatch_group_enter(g);
		__block int done = 0;
		[ain requestMediaDataWhenReadyOnQueue:aq usingBlock:^{
			while (ain.readyForMoreMediaData && !done) {
				CMSampleBufferRef sb = [aout copyNextSampleBuffer];
				if (!sb || CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) >= dur) {
					if (sb)
						CFRelease(sb);
					[ain markAsFinished];
					done = 1;
					dispatch_group_leave(g);
					return;
				}
				[ain appendSampleBuffer:sb];
				CFRelease(sb);
			}
		}];
	}
	dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
	[wr endSessionAtSourceTime:CMTimeMakeWithSeconds(dur, 600)];
	__block int finished = 0;
	[wr finishWritingWithCompletionHandler:^{ finished = 1; }];
	while (!finished)
		usleep(10000);
	free(pix);
	free(next);
	if (wr.status != AVAssetWriterStatusCompleted) {
		ppc_log("movie export: %s", wr.error.localizedDescription.UTF8String);
		return -1;
	}
	[NSFileManager.defaultManager removeItemAtPath:path error:NULL];
	if (![NSFileManager.defaultManager moveItemAtPath:tmp toPath:path error:&err]) {
		ppc_log("movie export: %s", err.localizedDescription.UTF8String);
		return -1;
	}
	ppc_log("movie export: %s, %dx%d, %.2fs, %d frames%s", path.lastPathComponent.UTF8String, w, h, dur, frames, rd ? ", with sound" : "");
	return 0;
}

// AddMovieResource(movie, short resRefNum, short *resId, ConstStr255Param name): the movie stays here for its file
static void sh_AddMovieResource(PPC *c)
{
	KPMovie *m = MOV(A(0));
	NSString *p = objs[@(0x7f000000u | (uint16_t)A(1))];
	if (!m || ![p isKindOfClass:NSString.class])
		return RET(invalidMovie);
	if (!written)
		written = [NSMutableDictionary dictionary];
	written[p] = mov_clone(m);
	if (A(2))
		ST16(A(2), 128);
	MLOG("AddMovieResource %08x -> %s", A(0), p.UTF8String);
	RET_OK(c);
}
// PutMovieIntoDataFork(movie, short fRefNum, long offset, long maxSize)
static void sh_PutMovieIntoDataFork(PPC *c)
{
	KPMovie *m = MOV(A(0));
	const char *p = fref_path((int16_t)A(1));
	if (!m || !p)
		return RET(invalidMovie);
	movies_error = mov_write(m, @(p)) ? (int32_t)ioErr : 0;
	RET(movies_error);
}
// FlattenMovie(movie, long flags, const FSSpec *, OSType creator, ScriptCode, long createFlags, short *resId, name)
static void sh_FlattenMovie(PPC *c)
{
	char p[1024];
	KPMovie *m = MOV(A(0));
	if (A(6))
		ST16(A(6), 128);
	movies_error = m && fsspec_path(A(2), p, sizeof p) && !mov_write(m, @(p)) ? 0 : (int32_t)ioErr;
}
// FlattenMovieData(movie, long flags, const FSSpec *, OSType creator, ScriptCode, long createFlags): the new file's movie
static void sh_FlattenMovieData(PPC *c)
{
	char p[1024];
	KPMovie *m = MOV(A(0));
	KPMovie *n = m && fsspec_path(A(2), p, sizeof p) && !mov_write(m, @(p)) ? mov_open(@(p)) : nil;
	movies_error = n ? 0 : (int32_t)ioErr;
	RET(n ? n->tok : 0);
}

#define NOMAKE(name, ret) static void sh_##name(PPC *c) { movies_error = unimpErr; if (getenv("PPC_DBG_MOVIE")) ppc_log(#name); RET(ret); }
// AddTrackReference(track, Track refTrack, OSType refType, long *addedIndex): an effect's source
static void sh_AddTrackReference(PPC *c)
{
	KPTrack *k = TRK(A(0)), *r = TRK(A(1));
	if (!k || !r)
		return RET(invalidTrack);
	if (!k->refs)
		k->refs = [NSMutableArray array];
	[k->refs addObject:r];
	if (A(3))
		ST32(A(3), (uint32_t)k->refs.count);
	MLOG("AddTrackReference %08x -> %08x '%c%c%c%c' #%lu", A(0), A(1), A(2) >> 24, A(2) >> 16, A(2) >> 8, A(2), (unsigned long)k->refs.count);
	RET_OK(c);
}
// SetMediaInputMap(media, QTAtomContainer): which reference is which source; the references are in order here
static void sh_SetMediaInputMap(PPC *c)
{
	KPTrack *k = MEDIA(A(0));
	if (k && is_handle(A(1)) && HP(A(1)))
		k->inputmap = [NSData dataWithBytes:G(HP(A(1))) length:HSize(A(1))];
	RET(k ? 0 : (uint32_t)invalidMedia);
}
static void sh_MediaTrackReferencesChanged(PPC *c) { RET_OK(c); }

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
