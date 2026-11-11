// Sound Manager channels: SndNewChannel, SndDoCommand, SndDoImmediate.
//
// A channel's command queue is the one in its SndChannel record (qLength 30,
// qHead 32, qTail 34, queue 36): the game puts commands at its head itself from
// its callbacks, as games did at interrupt time. The guest's thread works
// through the queues (snd_service, at every toolbox call a game loop polls
// with): it runs callbacks, decodes buffers (to floats at their own rate) and
// hands them to the audio engine's render thread, which mixes and resamples
// them. To play buffers back to back, a channel's next buffer (and the
// callbacks before it) is taken up while the current one has its last
// LOOKAHEAD seconds to go.
#include <mach/mach_time.h>
#import <AVFoundation/AVFoundation.h>
#include "ppcrt.h"
#include <pthread.h>

enum {
	nullCmd = 0, quietCmd = 3, flushCmd = 4, reInitCmd = 5, waitCmd = 10, pauseCmd = 11, resumeCmd = 12,
	callBackCmd = 13, syncCmd = 14, availableCmd = 24, versionCmd = 25, freqDurationCmd = 40, restCmd = 41,
	freqCmd = 42, ampCmd = 43, getAmpCmd = 45, volumeCmd = 46, getVolumeCmd = 47, soundCmd = 80,
	bufferCmd = 81, rateCmd = 82, getRateCmd = 85, rateMultiplierCmd = 86, getRateMultiplierCmd = 87,
};

#define LOOKAHEAD 0.15

typedef struct {
	float *pcm;          // interleaved frames
	int frames, chans;
	double rate;         // frames per second
	int base;            // baseFrequency (MIDI note)
	int loop0, loop1;    // loop frames (loop1 > loop0 + 1: a loop)
} Sound;

typedef struct Chan {
	uint32_t guest;
	int own;                 // the guest block is ours
	// the render thread's (under the lock)
	Sound *cur, *next;       // playing; to play when it ends
	double pos, pitch;       // position (frames), pitch factor (freqCmd)
	int looping;
	double wait;             // output frames left of a waitCmd, restCmd or freqDurationCmd
	int dur_stop;            // the wait ends the note
	float volL, volR, amp;
	double ratemul;
	int paused;
	// the guest thread's
	Sound *inst;             // soundCmd's sound
	struct Chan *link;
} Chan;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int dbg = -1;   // PPC_DBG_SND: log commands and callbacks
static Chan *chans;
static AVAudioEngine *engine;
static double out_rate = 44100;
static float master = 1;
// sounds the render thread is done with, freed on the guest's thread
static Sound *retired[1024];
static int nretired;

static void sound_free(Sound *s)
{
	if (s) {
		free(s->pcm);
		free(s);
	}
}
static void retire(Sound *s)   // with the lock
{
	if (!s)
		return;
	if (nretired < 1024)
		retired[nretired++] = s;
	else
		sound_free(s);   // never on a full list in practice
}

// ---- decoding ---------------------------------------------------------------------------------------

static const int ima_index[16] = {-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8};
static const int ima_step[89] = {
	7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97,
	107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724,
	796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026,
	4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500,
	20350, 22385, 24623, 27086, 29794, 32767};

// QuickTime 'ima4': per channel, 34-byte packets of 64 samples
static void ima4(const uint8_t *d, int packets, int nch, float *out)
{
	for (int p = 0; p < packets; p++)
		for (int ch = 0; ch < nch; ch++) {
			const uint8_t *k = d + (size_t)(p * nch + ch) * 34;
			int hdr = k[0] << 8 | k[1];
			int pred = (int16_t)(hdr & 0xff80), idx = hdr & 0x7f;
			if (idx > 88)
				idx = 88;
			for (int i = 0; i < 64; i++) {
				int nib = (k[2 + i / 2] >> (i & 1 ? 4 : 0)) & 15;
				int step = ima_step[idx];
				int diff = step >> 3;
				if (nib & 4) diff += step;
				if (nib & 2) diff += step >> 1;
				if (nib & 1) diff += step >> 2;
				pred += nib & 8 ? -diff : diff;
				if (pred > 32767) pred = 32767;
				if (pred < -32768) pred = -32768;
				idx += ima_index[nib];
				if (idx < 0) idx = 0;
				if (idx > 88) idx = 88;
				out[((size_t)p * 64 + i) * nch + ch] = pred / 32768.0f;
			}
		}
}

// a sound header (standard, extended or compressed) in guest memory
static Sound *decode_in(uint32_t h);
static Sound *decode(uint32_t h)
{
	Sound *s = decode_in(h);
	if (s && getenv("PPC_DBG_SND")) {
		float pk = 0;
		for (int i = 0; i < s->frames * s->chans; i++)
			pk = fabsf(s->pcm[i]) > pk ? fabsf(s->pcm[i]) : pk;
		uint32_t f = LD8(h + 20) == 0xfe ? LD32(h + 40) : 0;
		ppc_log("sound: raw rate %08x enc %d fmt %08x id %d bits %d rate %.1f chans %d frames %d base %d loop %d-%d peak %.3f", LD32(h + 8), LD8(h + 20), f, (int16_t)LD16(h + 56), LD16(h + 62), s->rate, s->chans, s->frames, s->base, s->loop0, s->loop1, pk);
	}
	return s;
}
static Sound *decode_in(uint32_t h)
{
	if (!h)
		return NULL;
	uint32_t data = LD32(h);
	int enc = LD8(h + 20);
	Sound *s = calloc(1, sizeof *s);
	s->rate = LD32(h + 8) / 65536.0;
	s->base = LD8(h + 21) ? LD8(h + 21) : 60;
	s->loop0 = (int)LD32(h + 12);
	s->loop1 = (int)LD32(h + 16);
	if ((s->rate < 1000 || s->rate > 200000) && enc == 0xfe) {   // a compressed header's rate is also in AIFFSampleRate, an 80-bit float
		int e = (int)(LD16(h + 26) & 0x7fff) - 16383;
		double m = (double)LD32(h + 28) / 2147483648.0;
		if (e >= 0 && e < 20)
			s->rate = ldexp(m, e);
	}
	if (s->rate < 1000 || s->rate > 200000)   // no rate at all: a compressed buffer is taken to be 44.1 kHz, like all the game's audio
		s->rate = enc == 0xfe ? 44100 : 22254.5454;
	if (enc == 0) {                        // stdSH: 8-bit offset binary, mono
		s->chans = 1;
		s->frames = (int)LD32(h + 4);
		if (!data)
			data = h + 22;
		s->pcm = malloc(sizeof(float) * (s->frames ? s->frames : 1));
		const uint8_t *d = G(data);
		for (int i = 0; i < s->frames; i++)
			s->pcm[i] = (d[i] - 128) / 128.0f;
		return s;
	}
	s->chans = (int)LD32(h + 4);
	if (s->chans < 1 || s->chans > 2)
		s->chans = 1;
	int n = (int)LD32(h + 22);
	if (!data)
		data = h + 64;
	const uint8_t *d = G(data);
	if (enc == 0xff) {                     // extSH: 8-bit offset binary or 16-bit big-endian
		int bits = LD16(h + 48);
		s->frames = n;
		s->pcm = malloc(sizeof(float) * (size_t)(n ? n : 1) * s->chans);
		for (int i = 0; i < n * s->chans; i++)
			s->pcm[i] = bits == 16 ? (int16_t)(d[2 * i] << 8 | d[2 * i + 1]) / 32768.0f : (d[i] - 128) / 128.0f;
		return s;
	}
	if (enc == 0xfe) {                     // cmpSH
		uint32_t fmt = LD32(h + 40);
		int id = (int16_t)LD16(h + 56), bits = LD16(h + 62);
		if (fmt == 'ima4') {
			s->frames = n * 64;
			s->pcm = malloc(sizeof(float) * (size_t)(s->frames ? s->frames : 1) * s->chans);
			ima4(d, n, s->chans, s->pcm);
			return s;
		}
		if (fmt == 'twos' || fmt == 'sowt' || fmt == 'raw ' || fmt == 'NONE' || id == 0 || id == -2) {
			s->frames = n;
			s->pcm = malloc(sizeof(float) * (size_t)(n ? n : 1) * s->chans);
			for (int i = 0; i < n * s->chans; i++) {
				if (bits == 16)
					s->pcm[i] = (fmt == 'sowt' ? (int16_t)(d[2 * i + 1] << 8 | d[2 * i]) : (int16_t)(d[2 * i] << 8 | d[2 * i + 1])) / 32768.0f;
				else
					s->pcm[i] = fmt == 'twos' ? (int8_t)d[i] / 128.0f : (d[i] - 128) / 128.0f;
			}
			return s;
		}
		ppc_log("Sound Manager: compressed format '%c%c%c%c' (id %d) not decoded", fmt >> 24, fmt >> 16, fmt >> 8, fmt, id);
	} else
		ppc_log("Sound Manager: sound header encoding %d not decoded", enc);
	free(s);
	return NULL;
}

// ---- the render thread ---------------------------------------------------------------------------------

static uint64_t t_wait;   // the longest wait for the lock (mach time, debug)
static void render(float *L, float *R, int n)
{
	memset(L, 0, sizeof(float) * n);
	memset(R, 0, sizeof(float) * n);
	// the guest's side holds the lock only for moments, but its event loop takes it very often: waiting
	// for it is far better than a silent buffer (a try-lock lost one render in five)
	uint64_t t_lock = mach_absolute_time();
	pthread_mutex_lock(&lock);
	t_wait = mach_absolute_time() - t_lock > t_wait ? mach_absolute_time() - t_lock : t_wait;
	for (Chan *ch = chans; ch; ch = ch->link) {
		if (ch->paused)
			continue;
		for (int i = 0; i < n; i++) {
			if (ch->wait > 0) {
				ch->wait -= 1;
				if (ch->wait <= 0 && ch->dur_stop) {
					retire(ch->cur);
					ch->cur = NULL;
					ch->dur_stop = 0;
				}
				if (!ch->cur)
					continue;
			}
			Sound *s = ch->cur;
			if (!s)
				break;
			int i0 = (int)ch->pos;
			if (i0 >= s->frames) {
				double over = ch->pos - s->frames;
				retire(s);
				ch->cur = ch->next;
				ch->next = NULL;
				ch->looping = 0;
				ch->pitch = 1;
				ch->pos = ch->cur && over < 1 ? over : 0;
				i--;
				continue;
			}
			double f = ch->pos - i0;
			int i1 = i0 + 1 < s->frames ? i0 + 1 : i0;
			float a, b;
			if (s->chans == 2) {
				a = s->pcm[2 * i0] + (float)f * (s->pcm[2 * i1] - s->pcm[2 * i0]);
				b = s->pcm[2 * i0 + 1] + (float)f * (s->pcm[2 * i1 + 1] - s->pcm[2 * i0 + 1]);
			} else
				a = b = s->pcm[i0] + (float)f * (s->pcm[i1] - s->pcm[i0]);
			float g = ch->amp * master;
			L[i] += a * ch->volL * g;
			R[i] += b * ch->volR * g;
			ch->pos += s->rate * ch->pitch * ch->ratemul / out_rate;
			if (ch->looping && ch->pos >= s->loop1)
				ch->pos -= s->loop1 - s->loop0;
		}
	}
	pthread_mutex_unlock(&lock);
	for (int i = 0; i < n; i++) {
		if (L[i] > 1) L[i] = 1;
		if (L[i] < -1) L[i] = -1;
		if (R[i] > 1) R[i] = 1;
		if (R[i] < -1) R[i] = -1;
	}
}

// the output device's last request for sound; when it stops asking (no device, or one that will not run), a
// timer renders the mix at the output rate into nothing, so the program's sounds still play out and end
static _Atomic double last_render;
static dispatch_source_t silent_clock;

static void silent_clock_start(void)
{
	silent_clock = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
	dispatch_source_set_timer(silent_clock, dispatch_time(DISPATCH_TIME_NOW, 0), 20 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(silent_clock, ^{
		static double last;
		static int said;
		double now = CACurrentMediaTime();
		if (now - last_render < 0.2) {
			last = 0;
			return;
		}
		if (!said) {
			ppc_log("Sound Manager: the audio output is not running; sounds play silently");
			said = 1;
		}
		if (last) {
			static float l[8192], r[8192];
			int n = (int)((now - last) * out_rate);
			while (n > 0) {
				int k = n > 8192 ? 8192 : n;
				render(l, r, k);
				n -= k;
			}
		}
		last = now;
	});
	dispatch_resume(silent_clock);
}

static void engine_start(void)
{
	if (engine)
		return;
	pthread_mutexattr_t a;
	pthread_mutexattr_init(&a);
	pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
	pthread_mutex_init(&lock, &a);
	engine = [[AVAudioEngine alloc] init];
	AVAudioFormat *hw = [engine.outputNode outputFormatForBus:0];
	if (hw.sampleRate > 0)
		out_rate = hw.sampleRate;
	AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:out_rate channels:2];
	AVAudioSourceNode *src = [[AVAudioSourceNode alloc] initWithFormat:fmt
		renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *ts, AVAudioFrameCount n, AudioBufferList *abl) {
			(void)ts;
			last_render = CACurrentMediaTime();
			float *l = abl->mBuffers[0].mData, *r = abl->mNumberBuffers > 1 ? abl->mBuffers[1].mData : NULL;
			if (r)
				render(l, r, (int)n);
			else {
				float tmp[4096];
				render(l, tmp, (int)(n > 4096 ? 4096 : n));
			}
			if (getenv("PPC_DBG_SND")) {   // the loudest sample of each second of output
				static float peak;
				static long frames;
				for (AVAudioFrameCount i = 0; i < n; i++) {
					float v = fabsf(l[i]);
					peak = v > peak ? v : peak;
				}
				frames += n;
				if (frames >= out_rate) {
					ppc_log("audio out: peak %.3f over %ld frames, longest lock wait %llu ticks", peak, frames, t_wait);
					t_wait = 0;
					peak = 0;
					frames = 0;
				}
			}
			*silence = NO;
			return noErr;
		}];
	[engine attachNode:src];
	[engine connect:src to:engine.mainMixerNode format:fmt];
	NSError *err = nil;
	if (![engine startAndReturnError:&err])
		ppc_log("Sound Manager: no audio output (%s)", err.description.UTF8String);
	[fmt release];
	last_render = CACurrentMediaTime();
	silent_clock_start();
}

// ---- the guest's side --------------------------------------------------------------------------------

static Chan *chan_of(uint32_t g)
{
	for (Chan *ch = chans; ch; ch = ch->link)
		if (ch->guest == g)
			return ch;
	return NULL;
}

// the queue in the SndChannel record
static int q_push(uint32_t g, uint32_t cmd)
{
	int len = (int16_t)LD16(g + 30), head = (int16_t)LD16(g + 32), tail = (int16_t)LD16(g + 34);
	if (len <= 0)
		return -203;
	if (tail < 0 || tail >= len)
		tail = 0;
	if (head == tail)
		return -203;   // queueFull
	memcpy(G(g + 36 + 8 * (uint32_t)tail), G(cmd), 8);
	if (head < 0)
		head = tail;
	ST16(g + 32, (uint16_t)head);
	ST16(g + 34, (uint16_t)((tail + 1) % len));
	return 0;
}
static int q_peek(uint32_t g, uint8_t out[8])
{
	int len = (int16_t)LD16(g + 30), head = (int16_t)LD16(g + 32);
	if (len <= 0 || head < 0 || head >= len)
		return 0;
	memcpy(out, G(g + 36 + 8 * (uint32_t)head), 8);
	return 1;
}
static void q_pop(uint32_t g)
{
	int len = (int16_t)LD16(g + 30), head = (int16_t)LD16(g + 32), tail = (int16_t)LD16(g + 34);
	if (len <= 0 || head < 0)
		return;
	head = (head + 1) % len;
	ST16(g + 32, (uint16_t)(head == tail ? -1 : head));
}
static void q_flush(uint32_t g) { ST16(g + 32, 0xffff); }

static double note_pitch(Sound *s, int note) { return pow(2.0, (note - (s ? s->base : 60)) / 12.0); }

static Sound *sound_copy(Sound *s)
{
	Sound *t = malloc(sizeof *t);
	*t = *s;
	size_t n = sizeof(float) * (size_t)(s->frames ? s->frames : 1) * s->chans;
	t->pcm = malloc(n);
	memcpy(t->pcm, s->pcm, n);
	return t;
}

static void start_now(Chan *ch, Sound *s, double pitch, int loop)   // with the lock
{
	retire(ch->cur);
	retire(ch->next);
	ch->next = NULL;
	ch->cur = s;
	ch->pos = 0;
	ch->pitch = pitch;
	ch->looping = loop && s && s->loop1 > s->loop0 + 1 && s->loop1 <= s->frames;
}

static void callback(Chan *ch, const uint8_t k[8])
{
	static uint32_t buf;
	static int depth;
	if (!buf)
		buf = gcalloc(8 * 16);
	uint32_t cb = LD32(ch->guest + 8), a = buf + 8 * (uint32_t)(depth & 15);
	if (dbg > 0)
		ppc_log("snd callback chan %08x p1 %d p2 %08x -> %08x", ch->guest, (int16_t)(k[2] << 8 | k[3]),
			(uint32_t)(k[4] << 24 | k[5] << 16 | k[6] << 8 | k[7]), cb);
	if (!cb)
		return;
	memcpy(G(a), k, 8);
	depth++;
	ppc_cb2(cb, ch->guest, a);
	depth--;
}

// a command that changes the channel's state at once: 1 if it was one
static int control(Chan *ch, uint16_t cmd, int16_t p1, int32_t p2)
{
	switch (cmd) {
	case ampCmd: ch->amp = (p1 & 0xff) / 255.0f; return 1;
	case volumeCmd:
		ch->volL = (p2 & 0xffff) / 256.0f;
		ch->volR = ((uint32_t)p2 >> 16) / 256.0f;
		return 1;
	case rateMultiplierCmd: ch->ratemul = (uint32_t)p2 / 65536.0; return 1;
	case rateCmd: ch->pitch = (uint32_t)p2 / 65536.0; return 1;
	case pauseCmd: ch->paused = 1; return 1;
	case resumeCmd: ch->paused = 0; return 1;
	case quietCmd:
		retire(ch->cur);
		retire(ch->next);
		ch->cur = ch->next = NULL;
		ch->wait = 0;
		return 1;
	case getAmpCmd: ST16((uint32_t)p2, (uint16_t)lroundf(ch->amp * 255)); return 1;
	case getVolumeCmd: ST32((uint32_t)p2, (uint32_t)lroundf(ch->volR * 256) << 16 | (uint32_t)lroundf(ch->volL * 256)); return 1;
	case getRateCmd: ST32((uint32_t)p2, (uint32_t)(ch->pitch * 65536)); return 1;
	case getRateMultiplierCmd: ST32((uint32_t)p2, (uint32_t)(ch->ratemul * 65536)); return 1;
	case nullCmd: case availableCmd: case versionCmd: case syncCmd: return 1;
	}
	return 0;
}

// seconds the channel is busy for (its sound, its wait)
static double busy_for(Chan *ch)
{
	double t = ch->wait > 0 ? ch->wait / out_rate : 0;
	if (ch->cur) {
		double r = ch->cur->rate * ch->pitch * ch->ratemul;
		double left = ch->looping ? 1e9 : (ch->cur->frames - ch->pos) / (r > 0 ? r : 1);
		if (left > t)
			t = left;
	}
	return t;
}

// the channel's queue, as far as it can go now
static void work(Chan *ch)
{
	uint8_t k[8];
	for (int guard = 0; guard < 256; guard++) {
		pthread_mutex_lock(&lock);
		double busy = busy_for(ch);
		int have_next = ch->next != NULL;
		pthread_mutex_unlock(&lock);
		if (have_next || busy > LOOKAHEAD || !q_peek(ch->guest, k))
			return;
		uint16_t cmd = (uint16_t)(k[0] << 8 | k[1]) & 0x7fff;
		int16_t p1 = (int16_t)(k[2] << 8 | k[3]);
		int32_t p2 = (int32_t)((uint32_t)k[4] << 24 | k[5] << 16 | k[6] << 8 | k[7]);
		if (busy > 0 && (cmd == waitCmd || cmd == restCmd || cmd == freqDurationCmd || cmd == freqCmd || cmd == soundCmd))
			return;   // these wait for the sound to end
		q_pop(ch->guest);
		if (dbg > 0 && cmd != callBackCmd)
			ppc_log("snd chan %08x runs %d p1 %d p2 %08x (busy %.3f)", ch->guest, cmd, p1, (uint32_t)p2, busy);
		if (cmd == callBackCmd) {
			callback(ch, k);
			continue;
		}
		if (cmd == bufferCmd) {
			Sound *s = decode((uint32_t)p2);
			pthread_mutex_lock(&lock);
			if (!s)
				;
			else if (ch->cur || ch->wait > 0)
				ch->next = s;
			else
				start_now(ch, s, 1, 0);
			pthread_mutex_unlock(&lock);
			continue;
		}
		if (cmd == soundCmd) {
			sound_free(ch->inst);
			ch->inst = decode((uint32_t)p2);
			continue;
		}
		pthread_mutex_lock(&lock);
		if (cmd == waitCmd || cmd == restCmd) {
			ch->wait = p1 * 0.0005 * out_rate;
			ch->dur_stop = cmd == restCmd;
		} else if ((cmd == freqDurationCmd || cmd == freqCmd) && ch->inst) {
			start_now(ch, sound_copy(ch->inst), note_pitch(ch->inst, p2 & 0xff), 1);
			if (cmd == freqDurationCmd && p1 > 0) {
				ch->wait = p1 * 0.0005 * out_rate;
				ch->dur_stop = 1;
			}
		} else if (cmd == flushCmd)
			q_flush(ch->guest);
		else if (cmd == reInitCmd) {
			retire(ch->cur);
			ch->cur = NULL;
		} else
			control(ch, cmd, p1, p2);
		pthread_mutex_unlock(&lock);
	}
}

// every channel's queue, and the sounds the render thread let go
void spb_service(void);
void snd_service(void)
{
	static int busy;
	spb_service();
	if (busy || !chans)
		return;
	busy = 1;
	Sound *dead[64];
	int nd = 0;
	pthread_mutex_lock(&lock);
	while (nretired && nd < 64)
		dead[nd++] = retired[--nretired];
	pthread_mutex_unlock(&lock);
	for (int i = 0; i < nd; i++)
		sound_free(dead[i]);
	for (Chan *ch = chans; ch; ch = ch->link)
		work(ch);
	busy = 0;
}

// SndNewChannel(SndChannelPtr *, synth, init, SndCallBackUPP)
static void sh_SndNewChannel(PPC *c)
{
	engine_start();
	Chan *ch = calloc(1, sizeof *ch);
	uint32_t g = LD32(A(0));
	if (!g) {
		g = gcalloc(36 + 8 * 128);
		ST16(g + 30, 128);   // qLength
		ch->own = 1;
	} else if ((int16_t)LD16(g + 30) <= 0)
		ST16(g + 30, 128);
	ST32(g + 8, A(3));       // callBack (callbacks read it from here: the game may set it itself)
	ST16(g + 32, 0xffff);    // qHead: empty
	ST16(g + 34, 0);         // qTail
	ch->guest = g;
	ch->volL = ch->volR = 1;
	ch->amp = 1;
	ch->ratemul = 1;
	ch->pitch = 1;
	ST32(A(0), g);
	pthread_mutex_lock(&lock);
	ch->link = chans;
	chans = ch;
	pthread_mutex_unlock(&lock);
	RET_OK(c);
}

// SndDisposeChannel(chan, quietNow)
static void sh_SndDisposeChannel(PPC *c)
{
	pthread_mutex_lock(&lock);
	Chan **pp = &chans, *ch = NULL;
	while (*pp && (*pp)->guest != A(0))
		pp = &(*pp)->link;
	if (*pp) {
		ch = *pp;
		*pp = ch->link;
		retire(ch->cur);
		retire(ch->next);
	}
	pthread_mutex_unlock(&lock);
	if (!ch)
		return RET(-204);   // badChannel
	sound_free(ch->inst);
	if (ch->own)
		gfree(ch->guest);
	free(ch);
	RET_OK(c);
}

// SndDoCommand(chan, const SndCommand *, noWait)
static void sh_SndDoCommand(PPC *c)
{
	uint32_t g = A(0), a = A(1);
	if (dbg < 0)
		dbg = getenv("PPC_DBG_SND") != NULL;
	if (dbg)
		ppc_log("snd chan %08x cmd %d p1 %d p2 %08x", g, LD16(a), (int16_t)LD16(a + 2), LD32(a + 4));
	Chan *ch = chan_of(g);
	if (!ch)
		return RET(-204);
	int err = q_push(g, a);
	work(ch);
	RET(err);
}

// SndDoImmediate(chan, const SndCommand *): past the queue
static void sh_SndDoImmediate(PPC *c)
{
	uint32_t g = A(0), a = A(1);
	uint16_t cmd = LD16(a) & 0x7fff;
	int16_t p1 = (int16_t)LD16(a + 2);
	int32_t p2 = (int32_t)LD32(a + 4);
	if (dbg > 0)
		ppc_log("snd chan %08x immediate %d p1 %d p2 %08x", g, cmd, p1, (uint32_t)p2);
	Chan *ch = chan_of(g);
	if (!ch)
		return RET(-204);
	if (cmd == callBackCmd) {
		uint8_t k[8];
		memcpy(k, G(a), 8);
		callback(ch, k);
		return RET_OK(c);
	}
	if (cmd == flushCmd) {
		q_flush(g);
		return RET_OK(c);
	}
	if (cmd == bufferCmd || cmd == soundCmd) {
		Sound *s = decode((uint32_t)p2);
		if (cmd == soundCmd) {
			sound_free(ch->inst);
			ch->inst = s;
			return RET_OK(c);
		}
		pthread_mutex_lock(&lock);
		if (s)
			start_now(ch, s, 1, 0);
		pthread_mutex_unlock(&lock);
		return RET_OK(c);
	}
	pthread_mutex_lock(&lock);
	if ((cmd == freqCmd || cmd == freqDurationCmd) && ch->inst) {
		if (ch->cur && cmd == freqCmd)
			ch->pitch = note_pitch(ch->inst, p2 & 0xff);
		else
			start_now(ch, sound_copy(ch->inst), note_pitch(ch->inst, p2 & 0xff), 1);
	} else
		control(ch, cmd, p1, p2);
	pthread_mutex_unlock(&lock);
	RET_OK(c);
}

// SndChannelStatus(chan, length, SCStatus *): scStartTime 0, scEndTime 4, scCurrentTime 8,
// scChannelBusy 12, scChannelDisposed 13, scChannelPaused 14, scUnused 15, scChannelAttributes 16, scCPULoad 20
static void sh_SndChannelStatus(PPC *c)
{
	pthread_mutex_lock(&lock);
	Chan *ch = chan_of(A(0));
	int busy = ch && (ch->cur || ch->wait > 0 || (int16_t)LD16(ch->guest + 32) >= 0), paused = ch && ch->paused;
	pthread_mutex_unlock(&lock);
	memset(G(A(2)), 0, A(1) < 24 ? A(1) : 24);
	ST8(A(2) + 12, busy);
	ST8(A(2) + 14, paused);
	RET(ch ? 0 : -204);
}

// SndGetInfo(chan, selector, void *)
static void sh_SndGetInfo(PPC *c)
{
	ppc_log("SndGetInfo '%c%c%c%c'", A(1) >> 24, A(1) >> 16, A(1) >> 8, A(1));
	RET(-231);   // siUnknownInfoType
}

// SndSoundManagerVersion() -> NumVersion 3.6: a structure result through r3
static void sh_SndSoundManagerVersion(PPC *c)
{
	if (A(0) >= HEAP_BASE && A(0) < STACK_TOP)
		ST32(A(0), 0x03608000);
}

static uint32_t out_volume = 0x01000100;
static void sh_GetDefaultOutputVolume(PPC *c)
{
	ST32(A(0), out_volume);
	RET_OK(c);
}
static void sh_SetDefaultOutputVolume(PPC *c)
{
	out_volume = A(0);
	master = ((out_volume & 0xffff) + (out_volume >> 16)) / 512.0f;
	if (master > 1)
		master = 1;
	RET_OK(c);
}

// GetCompressionInfo(compressionID, format, numChannels, sampleSize, CompressionInfoPtr):
// recordSize 0, format 4, compressionID 8, samplesPerPacket 10, bytesPerPacket 12, bytesPerFrame 14, bytesPerSample 16
static void sh_GetCompressionInfo(PPC *c)
{
	uint32_t ci = A(4), fmt = A(1);
	int nch = (int16_t)A(2), bits = (int16_t)A(3);
	if (nch < 1)
		nch = 1;
	ST32(ci, 20);
	ST32(ci + 4, fmt);
	ST16(ci + 8, (uint16_t)A(0));
	if (fmt == 'ima4') {
		ST16(ci + 10, 64);
		ST16(ci + 12, 34);
		ST16(ci + 14, (uint16_t)(34 * nch));
		ST16(ci + 16, 2);
	} else if (fmt == 'twos' || fmt == 'sowt' || fmt == 'raw ' || fmt == 'NONE' || (int16_t)A(0) == 0) {
		ST16(ci + 10, 1);
		ST16(ci + 12, (uint16_t)(bits / 8));
		ST16(ci + 14, (uint16_t)(bits / 8 * nch));
		ST16(ci + 16, (uint16_t)(bits / 8));
	} else {
		ppc_log("GetCompressionInfo '%c%c%c%c': unknown", fmt >> 24, fmt >> 16, fmt >> 8, fmt);
		return RET(-206);   // badFormat
	}
	RET_OK(c);
}

static const ShimDef sndchan_shims[] = {
	S(SndNewChannel), S(SndDisposeChannel), S(SndDoCommand), S(SndDoImmediate), S(SndChannelStatus),
	S(SndGetInfo), S(SndSoundManagerVersion), S(GetDefaultOutputVolume), S(SetDefaultOutputVolume),
	S(GetCompressionInfo),
};
REGISTER(sndchan_shims)
