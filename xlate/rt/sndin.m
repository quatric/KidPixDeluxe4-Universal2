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

static void sh_SoundConverterOpen(PPC *c) { if (A(2)) ST32(A(2), 0); RET((uint32_t)-50); }
static void sh_SoundConverterClose(PPC *c) { RET_OK(c); }
static void sh_SoundConverterGetBufferSizes(PPC *c) { RET((uint32_t)-50); }
static void sh_SoundConverterBeginConversion(PPC *c) { RET((uint32_t)-50); }
static void sh_SoundConverterConvertBuffer(PPC *c) { RET((uint32_t)-50); }
static void sh_SoundConverterEndConversion(PPC *c) { RET((uint32_t)-50); }
static void sh_ParseAIFFHeader(PPC *c) { RET((uint32_t)-206); }   // badFileFormat
static void sh_SetupAIFFHeader(PPC *c) { RET((uint32_t)-50); }

static const ShimDef sndin_shims[] = {
	S(SPBOpenDevice), S(SPBCloseDevice), S(SPBGetDeviceInfo), S(SPBSetDeviceInfo), S(SPBRecord), S(SPBStopRecording),
	S(SPBPauseRecording), S(SPBResumeRecording), S(SPBGetRecordingStatus),
	S(NANewNoteChannel), S(NADisposeNoteChannel), S(NAPrerollNoteChannel), S(NAUnrollNoteChannel), S(NAResetNoteChannel),
	S(NAPlayNote), S(NASetController), S(OpenDefaultComponent),
	S(SoundConverterOpen), S(SoundConverterClose), S(SoundConverterGetBufferSizes), S(SoundConverterBeginConversion),
	S(SoundConverterConvertBuffer), S(SoundConverterEndConversion), S(ParseAIFFHeader), S(SetupAIFFHeader),
};
REGISTER(sndin_shims)
