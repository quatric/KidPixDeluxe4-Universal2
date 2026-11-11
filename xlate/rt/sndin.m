// Sound input (the Sound Input Manager on an AudioQueue) and QuickTime Music's
// Note Allocator (on the system's General MIDI synthesizer).
//
// The game records the child's own sounds through its Windows-style waveIn
// layer, which sits on SPBOpenDevice/SPBRecord: an asynchronous record into
// the game's buffer that ends with its completion routine. The queue's
// thread collects samples; the main thread (snd_service) copies them into
// the buffer in the format the game set (16-bit big-endian or 8-bit offset)
// and calls the routines.
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <pthread.h>
#include "ppcrt.h"

// ---- recording ------------------------------------------------------------------------------------------


static struct {
	int open;
	double rate;
	int bits, channels, chan_set;
	uint32_t comp;
	int16_t gain;
	AudioQueueRef q;
	pthread_mutex_t lock;
	int16_t *ring;          // captured samples (host order, interleaved)
	size_t ring_n, ring_cap;
	uint32_t spb;           // the SPB being recorded into (0 none)
	uint32_t done;          // bytes of it filled
	uint32_t want;          // bytes to record
	int stop;               // SPBStopRecording asked
} in = {.rate = 22050, .bits = 16, .channels = 1, .comp = 'NONE', .lock = PTHREAD_MUTEX_INITIALIZER};

static void aq_input(void *ud, AudioQueueRef q, AudioQueueBufferRef b, const AudioTimeStamp *t, UInt32 npk,
	const AudioStreamPacketDescription *pd)
{
	size_t n = b->mAudioDataByteSize / 2;
	pthread_mutex_lock(&in.lock);
	if (in.ring_n + n > in.ring_cap) {
		in.ring_cap = (in.ring_n + n) * 2;
		in.ring = realloc(in.ring, in.ring_cap * 2);
	}
	memcpy(in.ring + in.ring_n, b->mAudioData, n * 2);
	in.ring_n += n;
	pthread_mutex_unlock(&in.lock);
	AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static void aq_stop(void)
{
	if (in.q) {
		AudioQueueStop(in.q, true);
		AudioQueueDispose(in.q, true);
		in.q = NULL;
	}
	pthread_mutex_lock(&in.lock);
	in.ring_n = 0;
	pthread_mutex_unlock(&in.lock);
}

// PPC_FAKE_MIC: a 440 Hz tone instead of the microphone (for tests)
static double fake_t0;
static size_t fake_sent;
static void fake_fill(void)
{
	size_t want = (size_t)((CFAbsoluteTimeGetCurrent() - fake_t0) * in.rate);
	pthread_mutex_lock(&in.lock);
	for (; fake_sent < want; fake_sent++) {
		if (in.ring_n + (size_t)in.channels > in.ring_cap) {
			in.ring_cap = in.ring_cap ? in.ring_cap * 2 : 65536;
			in.ring = realloc(in.ring, in.ring_cap * 2);
		}
		int16_t v = (int16_t)(12000 * sin(2 * M_PI * 440 * fake_sent / in.rate));
		for (int k = 0; k < in.channels; k++)
			in.ring[in.ring_n++] = v;
	}
	pthread_mutex_unlock(&in.lock);
}

static int aq_start(void)
{
	aq_stop();
	if (getenv("PPC_FAKE_MIC")) {
		fake_t0 = CFAbsoluteTimeGetCurrent();
		fake_sent = 0;
		return 1;
	}
	AudioStreamBasicDescription f = {0};
	f.mSampleRate = in.rate;
	f.mFormatID = kAudioFormatLinearPCM;
	f.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
	f.mChannelsPerFrame = (UInt32)in.channels;
	f.mBitsPerChannel = 16;
	f.mBytesPerFrame = f.mBytesPerPacket = 2 * (UInt32)in.channels;
	f.mFramesPerPacket = 1;
	OSStatus e = AudioQueueNewInput(&f, aq_input, NULL, NULL, kCFRunLoopCommonModes, 0, &in.q);
	if (e) {
		ppc_log("sound input: no queue (%d)", (int)e);
		in.q = NULL;
		return 0;
	}
	for (int i = 0; i < 4; i++) {
		AudioQueueBufferRef b;
		UInt32 sz = (UInt32)(in.rate / 20) * f.mBytesPerFrame;
		AudioQueueAllocateBuffer(in.q, sz, &b);
		AudioQueueEnqueueBuffer(in.q, b, 0, NULL);
	}
	e = AudioQueueStart(in.q, NULL);
	if (e) {
		ppc_log("sound input: cannot start (%d)", (int)e);
		aq_stop();
		return 0;
	}
	return 1;
}

// SPBOpenDevice(ConstStr255Param deviceName, short permission, long *inRefNum)
static void sh_SPBOpenDevice(PPC *c)
{
	if (getenv("PPC_DBG_SND"))
		ppc_log("SPBOpenDevice");
	in.open = 1;
	if (A(2))
		ST32(A(2), 1);
	RET_OK(c);
}
static void sh_SPBCloseDevice(PPC *c)
{
	aq_stop();
	in.open = 0;
	in.spb = 0;
	in.chan_set = 0;
	RET_OK(c);
}

// SPBGetDeviceInfo(long inRefNum, OSType infoType, void *infoData)
static void sh_SPBGetDeviceInfo(PPC *c)
{
	uint32_t p = A(2);
	if (getenv("PPC_DBG_SND"))
		ppc_log("SPBGetDeviceInfo '%c%c%c%c'", A(1) >> 24, A(1) >> 16, A(1) >> 8, A(1));
	switch (A(1)) {
	case 'srat': ST32(p, (uint32_t)(in.rate * 65536)); break;
	case 'ssiz': ST16(p, (uint32_t)in.bits); break;
	case 'chan': ST16(p, in.chan_set ? (uint32_t)in.channels : 2); break;   // what it can do, until set
	case 'comp': ST32(p, in.comp); break;
	case 'gain': ST32(p, 0x10000); break;
	case 'agc ': case 'cont': case 'pass': ST16(p, 0); break;
	case 'levl': ST16(p, 0); break;
	case 'name': {
		const char *n = "Built-in Input";
		ST8(p, (uint32_t)strlen(n));
		memcpy(G(p + 1), n, strlen(n));
		break;
	}
	case 'srav': {   // a count and a handle of rates (0: a range)
		static const uint32_t rates[] = {8000, 11025, 11127, 16000, 22050, 22254, 32000, 44100, 48000};
		int n = (int)(sizeof rates / sizeof *rates);
		uint32_t h = NewHandleClearG(4 * (uint32_t)n);
		for (int i = 0; i < n; i++)
			ST32(HP(h) + 4 * (uint32_t)i, i == 2 ? 0x2b7745d1 : i == 5 ? 0x56ee8ba3 : rates[i] << 16);
		ST16(p, (uint32_t)n);
		ST32(p + 2, h);
		break;
	}
	case 'ssav': {
		uint32_t h = NewHandleClearG(4);
		ST16(HP(h), 8);
		ST16(HP(h) + 2, 16);
		ST16(p, 2);
		ST32(p + 2, h);
		break;
	}
	case 'chav': ST16(p, 2); break;
	case 'cmav': {
		uint32_t h = NewHandleClearG(4);
		ST32(HP(h), 'NONE');
		ST16(p, 1);
		ST32(p + 2, h);
		break;
	}
	default:
		return RET((uint32_t)siUnknownInfoType);
	}
	RET_OK(c);
}
// SPBSetDeviceInfo(long inRefNum, OSType infoType, void *infoData)
static void sh_SPBSetDeviceInfo(PPC *c)
{
	uint32_t p = A(2);
	switch (A(1)) {
	case 'srat': {
		double r = LD32(p) / 65536.0;
		if (r >= 4000 && r <= 96000)
			in.rate = r;
		break;
	}
	case 'ssiz': in.bits = LD16(p) == 8 ? 8 : 16; break;
	case 'chan': in.channels = LD16(p) == 2 ? 2 : 1; in.chan_set = 1; break;
	case 'comp': in.comp = LD32(p); break;
	case 'gain': case 'agc ': case 'cont': case 'pass': case 'levl': case 'volu': break;
	default:
		break;
	}
	if (getenv("PPC_DBG_SND"))
		ppc_log("SPBSetDeviceInfo '%c%c%c%c' %08x", A(1) >> 24, A(1) >> 16, A(1) >> 8, A(1), LD32(p));
	RET_OK(c);
}

// SPB: inRefNum count milliseconds bufferLength bufferPtr completionRoutine interruptRoutine userLong error(short)
static uint32_t frame_bytes(void) { return (uint32_t)(in.bits / 8 * in.channels); }

// SPBRecord(SPBPtr, Boolean async)
static void sh_SPBRecord(PPC *c)
{
	uint32_t spb = A(0);
	if (!in.open)
		return RET((uint32_t)siBadSoundInDevice);
	uint32_t want = LD32(spb + 4);
	if (!want && LD32(spb + 8))
		want = (uint32_t)(LD32(spb + 8) / 1000.0 * in.rate) * frame_bytes();
	uint32_t len = LD32(spb + 12);
	if (!want || (len && want > len))
		want = len;
	if (!aq_start())
		return RET((uint32_t)siBadSoundInDevice);
	in.spb = spb;
	in.want = want;
	in.done = 0;
	in.stop = 0;
	ST16(spb + 32, 1);   // in progress
	if (getenv("PPC_DBG_SND"))
		ppc_log("SPBRecord %u bytes at %.0f Hz %d-bit %d ch async %d", want, in.rate, in.bits, in.channels, A(1) & 0xff);
	if (!(A(1) & 0xff)) {
		// synchronous: until the buffer is full
		while (in.spb && in.done < in.want) {
			[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
			extern void snd_service(void);
			snd_service();
		}
	}
	RET_OK(c);
}

static void finish(int16_t err)
{
	uint32_t spb = in.spb;
	in.spb = 0;
	aq_stop();
	ST32(spb + 4, in.done);
	ST16(spb + 32, (uint32_t)err);
	uint32_t done = LD32(spb + 20);
	if (getenv("PPC_DBG_SND"))
		ppc_log("SPBRecord done: %u bytes, error %d", in.done, err);
	if (done)
		ppc_cb1(done, spb);
}

// the main thread: samples into the game's buffer
void spb_service(void)
{
	static int busy;
	if (!in.spb || busy)
		return;
	busy = 1;
	if (fake_t0 && getenv("PPC_FAKE_MIC"))
		fake_fill();
	uint32_t spb = in.spb;
	pthread_mutex_lock(&in.lock);
	size_t n = in.ring_n;
	uint32_t fb = 2 * (uint32_t)in.channels;   // host frames: 16-bit
	uint32_t room = (in.want - in.done) / frame_bytes();
	size_t frames = n / (size_t)in.channels;
	if (frames > room)
		frames = room;
	uint32_t buf = LD32(spb + 16) + in.done, start = buf;
	int peak = 0;
	for (size_t i = 0; i < frames * in.channels; i++) {
		int16_t v = in.ring[i];
		if (abs(v) > peak)
			peak = abs(v);
		if (in.bits == 8)
			ST8(buf++, (uint32_t)((v >> 8) + 128));
		else {
			ST16(buf, (uint16_t)v);
			buf += 2;
		}
	}
	size_t used = frames * in.channels;
	memmove(in.ring, in.ring + used, (n - used) * 2);
	in.ring_n = n - used;
	pthread_mutex_unlock(&in.lock);
	(void)fb;
	if (frames) {
		in.done += (uint32_t)(buf - start);
		uint32_t intr = LD32(spb + 24);
		if (intr)   // SIInterruptProcPtr(SPBPtr, Ptr dataBuffer, short peakAmplitude, long sampleSize)
			ppc_cb4(intr, spb, start, (uint32_t)(peak >> 8), (uint32_t)(buf - start) / (in.bits / 8));
	}
	if (in.spb == spb && (in.done >= in.want || in.stop))
		finish(in.stop && in.done < in.want ? abortErr : 0);
	busy = 0;
}

static void sh_SPBStopRecording(PPC *c)
{
	if (in.spb) {
		in.stop = 1;
		spb_service();
		if (in.spb)
			finish(abortErr);
	}
	RET_OK(c);
}
static void sh_SPBPauseRecording(PPC *c) { if (in.q) AudioQueuePause(in.q); RET_OK(c); }
static void sh_SPBResumeRecording(PPC *c) { if (in.q) AudioQueueStart(in.q, NULL); RET_OK(c); }
static void sh_SPBGetRecordingStatus(PPC *c)
{
	// (refNum, short *recordingStatus, short *meterLevel, unsigned long *totalSamplesToRecord,
	//  unsigned long *numberOfSamplesRecorded, unsigned long *totalMsecsToRecord, unsigned long *numberOfMsecsRecorded)
	uint32_t fb = frame_bytes();
	if (A(1)) ST16(A(1), in.spb ? 1 : 0);
	if (A(2)) ST16(A(2), 0);
	if (A(3)) ST32(A(3), in.want / fb);
	if (A(4)) ST32(A(4), in.done / fb);
	if (A(5)) ST32(A(5), (uint32_t)(in.want / fb * 1000.0 / in.rate));
	if (A(6)) ST32(A(6), (uint32_t)(in.done / fb * 1000.0 / in.rate));
	RET_OK(c);
}

// ---- the Note Allocator: QuickTime Music on the DLS synthesizer ----------------------------------------

enum { TAG_NA = 'nota', TAG_NC = 'noch' };

static AVAudioEngine *na_engine;
static AVAudioUnitMIDIInstrument *na_synth;
static uint32_t na_tok;
static uint32_t na_chans[16];   // note channel token per MIDI channel

static int na_start(void)
{
	if (na_synth)
		return 1;
	AudioComponentDescription d = {kAudioUnitType_MusicDevice, kAudioUnitSubType_DLSSynth, kAudioUnitManufacturer_Apple, 0, 0};
	na_engine = [AVAudioEngine new];
	na_synth = [[AVAudioUnitMIDIInstrument alloc] initWithAudioComponentDescription:d];
	[na_engine attachNode:na_synth];
	[na_engine connect:na_synth to:na_engine.mainMixerNode format:nil];
	NSError *e = nil;
	if (![na_engine startAndReturnError:&e]) {
		ppc_log("note allocator: %s", e.localizedDescription.UTF8String);
		[na_synth release];
		[na_engine release];
		na_synth = nil;
		na_engine = nil;
		return 0;
	}
	return 1;
}

static uint32_t na_open(void)
{
	if (!na_tok)
		na_tok = tok_new(NULL, 16, TAG_NA);
	na_start();
	return na_tok;
}

static int chan_of(uint32_t nc)
{
	for (int i = 0; i < 16; i++)
		if (na_chans[i] && na_chans[i] == nc)
			return i;
	return -1;
}

// NANewNoteChannel(NoteAllocator, NoteRequest *, NoteChannel *): NoteRequest = NoteRequestInfo (16 bytes),
// ToneDescription (synthesizerType, synthesizerName[32], instrumentName[32], instrumentNumber, gmNumber)
static void sh_NANewNoteChannel(PPC *c)
{
	uint32_t nr = A(1);
	int32_t gm = nr ? (int32_t)LD32(nr + 16 + 4 + 32 + 32 + 4) : 1;
	if (gm <= 0 && nr)
		gm = (int32_t)LD32(nr + 16 + 4 + 32 + 32);
	int drums = gm >= 16384;
	int ch = drums ? 9 : -1;
	for (int i = 0; i < 16 && ch < 0; i++)
		if (i != 9 && !na_chans[i])
			ch = i;
	if (ch < 0) {
		ST32(A(2), 0);
		return RET((uint32_t)-2000);
	}
	uint32_t t = tok_new(NULL, 16, TAG_NC);
	na_chans[ch] = t;
	if (na_start() && !drums && gm >= 1 && gm <= 128)
		[na_synth sendProgramChange:(uint8_t)(gm - 1) onChannel:(uint8_t)ch];
	if (getenv("PPC_DBG_SND"))
		ppc_log("NANewNoteChannel gm %d -> channel %d", gm, ch);
	ST32(A(2), t);
	RET_OK(c);
}
static void sh_NADisposeNoteChannel(PPC *c)
{
	int ch = chan_of(A(1));
	if (ch >= 0) {
		if (na_synth)
			[na_synth sendController:123 withValue:0 onChannel:(uint8_t)ch];
		na_chans[ch] = 0;
		tok_free(A(1));
	}
	RET_OK(c);
}
static void sh_NAPrerollNoteChannel(PPC *c) { RET_OK(c); }
static void sh_NAUnrollNoteChannel(PPC *c) { RET_OK(c); }
static void sh_NAResetNoteChannel(PPC *c)
{
	int ch = chan_of(A(1));
	if (ch >= 0 && na_synth) {
		[na_synth sendController:123 withValue:0 onChannel:(uint8_t)ch];
		[na_synth sendController:121 withValue:0 onChannel:(uint8_t)ch];
	}
	RET_OK(c);
}
// NAPlayNote(na, NoteChannel, long pitch, long velocity): pitch a MIDI note (or Fixed with a fraction)
static void sh_NAPlayNote(PPC *c)
{
	int ch = chan_of(A(1));
	if (ch < 0 || !na_synth)
		return RET_OK(c);
	int32_t pitch = (int32_t)A(2), vel = (int32_t)A(3);
	if (pitch > 0xffff)
		pitch >>= 16;
	if (pitch < 0 || pitch > 127)
		return RET_OK(c);
	if (vel > 0)
		[na_synth startNote:(uint8_t)pitch withVelocity:(uint8_t)(vel > 127 ? 127 : vel) onChannel:(uint8_t)ch];
	else
		[na_synth stopNote:(uint8_t)pitch onChannel:(uint8_t)ch];
	RET_OK(c);
}
// NASetController(na, NoteChannel, long controllerNumber, long controllerValue): values 8.8 fixed
static void sh_NASetController(PPC *c)
{
	int ch = chan_of(A(1));
	if (ch < 0 || !na_synth)
		return RET_OK(c);
	int num = (int)A(2), v = (int32_t)A(3);
	if (num == 32) {   // pitch bend, in semitones (8.8): the synth's range is two
		int b = 8192 + v * 8192 / (2 << 8);
		if (b < 0) b = 0;
		if (b > 16383) b = 16383;
		[na_synth sendPitchBend:(uint16_t)b onChannel:(uint8_t)ch];
	} else if (num >= 0 && num < 120) {
		int x = v >> 8;
		[na_synth sendController:(uint8_t)num withValue:(uint8_t)(x < 0 ? 0 : x > 127 ? 127 : x) onChannel:(uint8_t)ch];
	}
	RET_OK(c);
}

// OpenDefaultComponent(componentType, componentSubType): ComponentInstance
static void sh_OpenDefaultComponent(PPC *c)
{
	if (A(0) == 'nota')
		return RET(na_open());
	if (A(0) == 'grip') {
		uint32_t tmp = gcalloc(4);
		SHIM_CALL("OpenADefaultComponent", A(0), A(1), tmp);
		uint32_t ci = LD32(tmp);
		gfree(tmp);
		return RET(ci);
	}
	ppc_log("OpenDefaultComponent '%c%c%c%c' '%c%c%c%c': none", A(0) >> 24, A(0) >> 16, A(0) >> 8, A(0), A(1) >> 24, A(1) >> 16,
		A(1) >> 8, A(1));
	RET(0);
}

// ---- the Sound Converter and AIFF headers: for making movies, which is not here --------------------------

// A PCM-only Sound Converter: sample format (8/16/24/32-bit, either byte order), channel count and sample
// rate, converted through floats with a linear resampler that keeps its place between buffers.
typedef struct {
	int used;
	uint32_t ifmt, ofmt;
	int ich, och, ibits, obits;
	double irate, orate;
	double nextp;        // the next output frame's position, in input frames from the start
	int64_t inpos;       // input frames consumed so far
	float prev[8];       // the last input frame
	int have_prev;
	BOOL ima4;           // output is IMA 4:1 ADPCM: 64-frame packets of 34 bytes per channel
	int16_t *pend;       // converted frames not yet packed into a whole packet
	uint32_t npend, cap;
	int pred[8], idx[8]; // the encoders' state, one per channel
} SConv;
static SConv sconv[16];

static BOOL sc_fmt_ok(uint32_t f, int bits)
{
	if (f == 'raw ')
		return bits == 8;
	return (f == 'twos' || f == 'sowt' || f == 'NONE') && (bits == 8 || bits == 16 || bits == 24 || bits == 32);
}

static float sc_get(const uint8_t *p, uint32_t fmt, int bits)
{
	if (fmt == 'raw ')
		return ((int)p[0] - 128) / 128.0f;
	BOOL le = fmt == 'sowt';
	int32_t v = 0;
	int nb = bits / 8;
	for (int i = 0; i < nb; i++)
		v = (int32_t)((uint32_t)v << 8 | p[le ? nb - 1 - i : i]);
	int sh = 32 - bits;
	v = (int32_t)((uint32_t)v << sh) >> sh;   // sign-extend
	return (float)((double)v / (double)(1u << (bits - 1)));
}

static void sc_put(uint8_t *p, uint32_t fmt, int bits, float f)
{
	if (f > 1) f = 1;
	if (f < -1) f = -1;
	if (fmt == 'raw ') {
		int v = (int)lrintf(f * 127.0f) + 128;
		p[0] = (uint8_t)v;
		return;
	}
	BOOL le = fmt == 'sowt';
	int nb = bits / 8;
	double m = (double)(1u << (bits - 1));
	int64_t v = llrint((double)f * (m - 1));
	for (int i = 0; i < nb; i++)
		p[le ? i : nb - 1 - i] = (uint8_t)(v >> (8 * i));
}


static const int ima_step[89] = {7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
	157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272,
	2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385,
	24623, 27086, 29794, 32767};
static const int ima_adj[16] = {-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8};

// one channel's 64 frames (stride in int16s) as a 34-byte QuickTime IMA4 packet
static void ima4_encode(SConv *s, int ch, const int16_t *pcm, int stride, uint8_t *out)
{
	int pred = (s->pred[ch] + 0x40) & ~0x7f;
	if (pred > 32767) pred = 32640;   // 0x7f80
	if (pred < -32768) pred = -32768;
	int idx = s->idx[ch];
	out[0] = (uint8_t)((pred >> 8) & 0xff);
	out[1] = (uint8_t)((pred & 0x80) | idx);
	for (int i = 0; i < 64; i++) {
		int step = ima_step[idx];
		int diff = pcm[i * stride] - pred;
		int code = 0;
		if (diff < 0) { code = 8; diff = -diff; }
		int d = step >> 3;
		if (diff >= step) { code |= 4; diff -= step; d += step; }
		if (diff >= step >> 1) { code |= 2; diff -= step >> 1; d += step >> 1; }
		if (diff >= step >> 2) { code |= 1; d += step >> 2; }
		pred += code & 8 ? -d : d;
		if (pred > 32767) pred = 32767;
		if (pred < -32768) pred = -32768;
		idx += ima_adj[code];
		if (idx < 0) idx = 0;
		if (idx > 88) idx = 88;
		if (i & 1)
			out[2 + i / 2] |= (uint8_t)(code << 4);
		else
			out[2 + i / 2] = (uint8_t)code;
	}
	s->pred[ch] = pred;
	s->idx[ch] = idx;
}

// packs the whole packets of the pending frames into out; returns the bytes
static uint32_t ima4_pack(SConv *s, uint8_t *out, BOOL flush)
{
	uint32_t bytes = 0;
	if (flush && s->npend % 64) {
		uint32_t to = (s->npend + 63) / 64 * 64;
		if (to > s->cap) {
			s->pend = realloc(s->pend, (size_t)to * s->och * 2);
			s->cap = to;
		}
		memset(s->pend + (size_t)s->npend * s->och, 0, (size_t)(to - s->npend) * s->och * 2);
		s->npend = to;
	}
	uint32_t pk = s->npend / 64;
	for (uint32_t p = 0; p < pk; p++)
		for (int k = 0; k < s->och; k++) {
			ima4_encode(s, k, s->pend + (size_t)p * 64 * s->och + k, s->och, out + bytes);
			bytes += 34;
		}
	uint32_t rest = s->npend - pk * 64;
	memmove(s->pend, s->pend + (size_t)pk * 64 * s->och, (size_t)rest * s->och * 2);
	s->npend = rest;
	return bytes;
}

static void sh_SoundConverterOpen(PPC *c)
{
	uint32_t in = A(0), out = A(1);
	if (A(2))
		ST32(A(2), 0);
	if (!in) {
		RET((uint32_t)-50);
		return;
	}
	int slot = -1;
	for (int i = 0; i < 16; i++)
		if (!sconv[i].used) { slot = i; break; }
	if (slot < 0) {
		RET((uint32_t)-108);
		return;
	}
	SConv *s = &sconv[slot];
	memset(s, 0, sizeof *s);
	s->ifmt = LD32(in + 4);
	s->ich = (int16_t)LD16(in + 8);
	s->ibits = (int16_t)LD16(in + 10);
	s->irate = LD32(in + 12) / 65536.0;
	s->ofmt = out ? LD32(out + 4) : 0;
	s->och = out ? (int16_t)LD16(out + 8) : 0;
	s->obits = out ? (int16_t)LD16(out + 10) : 0;
	s->orate = out ? LD32(out + 12) / 65536.0 : 0;
	if (!s->ofmt) s->ofmt = s->ifmt;
	if (!s->och) s->och = s->ich;
	if (!s->obits) s->obits = s->ibits;
	if (s->orate <= 0) s->orate = s->irate;
	if (s->ofmt == 'ima4') {
		s->ima4 = YES;
		s->ofmt = 'sowt';   // converted as 16-bit host-order, then packed
		s->obits = 16;
	}
	if (s->ich < 1 || s->ich > 8 || s->och < 1 || s->och > 8 || s->irate <= 0 || !sc_fmt_ok(s->ifmt, s->ibits) || !sc_fmt_ok(s->ofmt, s->obits)) {
		ppc_log("SoundConverterOpen: unsupported '%c%c%c%c' %d ch %d bits %.0f Hz -> '%c%c%c%c' %d ch %d bits %.0f Hz", s->ifmt >> 24, s->ifmt >> 16, s->ifmt >> 8, s->ifmt,
			s->ich, s->ibits, s->irate, s->ofmt >> 24, s->ofmt >> 16, s->ofmt >> 8, s->ofmt, s->och, s->obits, s->orate);
		RET((uint32_t)-50);
		return;
	}
	if (out) {   // leave the output format filled in
		ST32(out + 4, s->ima4 ? 'ima4' : s->ofmt);
		ST16(out + 8, s->och);
		ST16(out + 10, s->ima4 ? 16 : s->obits);
		ST32(out + 12, (uint32_t)(s->orate * 65536.0));
	}
	s->used = 1;
	ppc_log("SoundConverterOpen: '%c%c%c%c' %d ch %d bits %.0f Hz -> '%c%c%c%c' %d ch %d bits %.0f Hz", s->ifmt >> 24, s->ifmt >> 16, s->ifmt >> 8, s->ifmt,
		s->ich, s->ibits, s->irate, s->ofmt >> 24, s->ofmt >> 16, s->ofmt >> 8, s->ofmt, s->och, s->obits, s->orate);
	if (A(2))
		ST32(A(2), (uint32_t)slot + 1);
	RET(0);
}

static SConv *sc_of(uint32_t h)
{
	return h >= 1 && h <= 16 && sconv[h - 1].used ? &sconv[h - 1] : NULL;
}

static void sh_SoundConverterClose(PPC *c)
{
	SConv *s = sc_of(A(0));
	if (s) {
		free(s->pend);
		s->used = 0;
	}
	RET_OK(c);
}

// (sc, inputBytesTarget, *inputFrames, *inputBytes, *outputBytes)
static void sh_SoundConverterGetBufferSizes(PPC *c)
{
	SConv *s = sc_of(A(0));
	if (!s) {
		RET((uint32_t)-50);
		return;
	}
	uint32_t ibpf = (uint32_t)(s->ibits / 8 * s->ich);
	uint32_t frames = A(1) / ibpf;
	if (!frames)
		frames = 1;
	uint32_t ofr = (uint32_t)ceil(frames * s->orate / s->irate) + 2;
	uint32_t obytes = s->ima4 ? ((ofr + 63 + 64) / 64) * 34 * (uint32_t)s->och : ofr * (uint32_t)(s->obits / 8 * s->och);
	if (A(2)) ST32(A(2), frames);
	if (A(3)) ST32(A(3), frames * ibpf);
	if (A(4)) ST32(A(4), obytes);
	RET(0);
}

static void sh_SoundConverterBeginConversion(PPC *c)
{
	SConv *s = sc_of(A(0));
	if (!s) {
		RET((uint32_t)-50);
		return;
	}
	s->nextp = 0;
	s->inpos = 0;
	s->have_prev = 0;
	s->npend = 0;
	memset(s->pred, 0, sizeof s->pred);
	memset(s->idx, 0, sizeof s->idx);
	RET(0);
}

// the input frame at absolute index i: from the chunk, or the last frame of the one before
static void sc_frame(SConv *s, const uint8_t *in, int64_t base, uint32_t n, int64_t i, float *f)
{
	if (i < base) {
		for (int k = 0; k < s->ich; k++)
			f[k] = s->have_prev ? s->prev[k] : 0;
		return;
	}
	if (i >= base + n)
		i = base + n - 1;
	int nb = s->ibits / 8;
	const uint8_t *p = in + (size_t)(i - base) * (size_t)(nb * s->ich);
	for (int k = 0; k < s->ich; k++)
		f[k] = sc_get(p + k * nb, s->ifmt, s->ibits);
}

static void sc_emit(SConv *s, uint8_t *o, const float *f)
{
	int nb = s->obits / 8;
	for (int k = 0; k < s->och; k++) {
		float v;
		if (s->och == s->ich)
			v = f[k];
		else if (s->ich == 1)
			v = f[0];
		else if (s->och == 1) {
			v = 0;
			for (int j = 0; j < s->ich; j++)
				v += f[j];
			v /= s->ich;
		} else
			v = k < s->ich ? f[k] : 0;
		sc_put(o + k * nb, s->ofmt, s->obits, v);
	}
}

// converts n input frames; returns the output frames written
static uint32_t sc_run(SConv *s, const uint8_t *in, uint32_t n, uint8_t *out)
{
	double step = s->irate / s->orate;
	uint32_t made = 0;
	int64_t base = s->inpos, end = base + n;   // frames base..end-1 are here
	size_t obpf = (size_t)(s->obits / 8 * s->och);
	float a[8], b[8], m[8];
	for (;;) {
		int64_t i0 = (int64_t)floor(s->nextp);
		if (i0 + 1 > end - 1)   // both neighbouring input frames are needed
			break;
		sc_frame(s, in, base, n, i0, a);
		sc_frame(s, in, base, n, i0 + 1, b);
		double fr = s->nextp - (double)i0;
		for (int k = 0; k < s->ich; k++)
			m[k] = (float)(a[k] + (b[k] - a[k]) * fr);
		sc_emit(s, out + made * obpf, m);
		made++;
		s->nextp += step;
	}
	if (n) {
		int nb = s->ibits / 8;
		const uint8_t *p = in + (size_t)(n - 1) * (size_t)(nb * s->ich);
		for (int k = 0; k < s->ich; k++)
			s->prev[k] = sc_get(p + k * nb, s->ifmt, s->ibits);
		s->have_prev = 1;
	}
	s->inpos = end;
	return made;
}

// (sc, inputPtr, inputFrames, outputPtr, *outputFrames, *outputBytes)
static void sh_SoundConverterConvertBuffer(PPC *c)
{
	SConv *s = sc_of(A(0));
	if (!s) {
		RET((uint32_t)-50);
		return;
	}
	if (s->ima4) {
		uint32_t room = (uint32_t)ceil(A(2) * s->orate / s->irate) + 4;
		uint8_t *tmp = malloc((size_t)room * s->och * 2);
		uint32_t made = sc_run(s, G(A(1)), A(2), tmp);
		if (s->npend + made > s->cap) {
			s->cap = s->npend + made + 64;
			s->pend = realloc(s->pend, (size_t)s->cap * s->och * 2);
		}
		memcpy(s->pend + (size_t)s->npend * s->och, tmp, (size_t)made * s->och * 2);
		free(tmp);
		s->npend += made;
		uint32_t bytes = ima4_pack(s, G(A(3)), NO);
		if (A(4)) ST32(A(4), bytes / 34 / (uint32_t)s->och * 64);
		if (A(5)) ST32(A(5), bytes);
		RET(0);
		return;
	}
	uint32_t made = sc_run(s, G(A(1)), A(2), G(A(3)));
	if (A(4)) ST32(A(4), made);
	if (A(5)) ST32(A(5), made * (uint32_t)(s->obits / 8 * s->och));
	RET(0);
}

// (sc, outputPtr, *outputFrames, *outputBytes)
static void sh_SoundConverterEndConversion(PPC *c)
{
	SConv *s = sc_of(A(0));
	if (!s) {
		RET((uint32_t)-50);
		return;
	}
	uint32_t bytes = s->ima4 && s->npend ? ima4_pack(s, G(A(1)), YES) : 0;   // the partial last packet, padded with silence
	if (A(2)) ST32(A(2), bytes / 34 / (uint32_t)s->och * 64);
	if (A(3)) ST32(A(3), bytes);
	RET(0);
}


static const ShimDef sndin_shims[] = {
	S(SPBOpenDevice), S(SPBCloseDevice), S(SPBGetDeviceInfo), S(SPBSetDeviceInfo), S(SPBRecord), S(SPBStopRecording),
	S(SPBPauseRecording), S(SPBResumeRecording), S(SPBGetRecordingStatus),
	S(NANewNoteChannel), S(NADisposeNoteChannel), S(NAPrerollNoteChannel), S(NAUnrollNoteChannel), S(NAResetNoteChannel),
	S(NAPlayNote), S(NASetController), S(OpenDefaultComponent),
	S(SoundConverterOpen), S(SoundConverterClose), S(SoundConverterGetBufferSizes), S(SoundConverterBeginConversion),
	S(SoundConverterConvertBuffer), S(SoundConverterEndConversion),
};
REGISTER(sndin_shims)
