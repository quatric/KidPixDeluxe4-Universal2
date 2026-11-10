// String utilities, volume information, CFString conversions, minimal aliases,
// the Display Manager, the Carbon event queue and the Speech Manager.
#import <AppKit/AppKit.h>
#include "ppcrt.h"

uint32_t cf_tok(CFTypeRef o);
CFTypeRef cf_obj(uint32_t t);
NSString *cf_string(uint32_t t);
uint32_t cf_make_string(NSString *s);
int fs_make_spec_for(const char *path, uint32_t spec);
int fs_make_ref_for(const char *path, uint32_t ref);

// ---- Pascal and C strings ---------------------------------------------------------------------

static void sh_p2cstrcpy(PPC *c)
{
	// p2cstrcpy(char *dst, ConstStr255Param src): the two may be the same buffer
	uint32_t n = LD8(A(1));
	memmove(G(A(0)), G(A(1) + 1), n);
	ST8(A(0) + n, 0);
}

static void sh_c2pstrcpy(PPC *c)
{
	// c2pstrcpy(Str255 dst, const char *src)
	size_t n = strnlen(G(A(1)), 255);
	memmove(G(A(0) + 1), G(A(1)), n);
	ST8(A(0), (uint32_t)n);
}

// ---- volumes: the one the File Manager models ------------------------------------------------------

enum { VREF = -100 };

static void sh_FSGetVolumeInfo(PPC *c)
{
	// FSGetVolumeInfo(volume, volumeIndex, FSVolumeRefNum *actual, whichInfo, FSVolumeInfo *, HFSUniStr255 *name, FSRef *root)
	int16_t vol = (int16_t)A(0);
	int32_t idx = (int32_t)A(1);
	if ((idx > 0 && idx != 1) || (idx <= 0 && vol != VREF && vol != -1)) {
		RET(-35);   // nsvErr
		return;
	}
	if (A(2))
		ST16(A(2), (uint16_t)VREF);
	if (A(4)) {
		// FSVolumeInfo: dates 0..39, blockSize 40, totalBlocks 44, freeBlocks 48, ..., signature 100, filesystemID 102
		memset(G(A(4)), 0, 126);
		ST32(A(4) + 40, 4096);
		ST32(A(4) + 44, 0x10000000);
		ST32(A(4) + 48, 0x08000000);
		ST16(A(4) + 100, 0x482b);   // 'H+'
	}
	if (A(5)) {
		NSString *nm = [NSFileManager.defaultManager displayNameAtPath:@"/"] ?: @"Macintosh HD";
		NSUInteger n = MIN(nm.length, 255u);
		ST16(A(5), (uint16_t)n);
		for (NSUInteger i = 0; i < n; i++)
			ST16(A(5) + 2 + 2 * (uint32_t)i, [nm characterAtIndex:i]);
	}
	if (A(6))
		fs_make_ref_for("/", A(6));
	RET(0);
}

// ---- CFString ----------------------------------------------------------------------------------------

static void sh_CFStringCreateWithCharactersNoCopy(PPC *c)
{
	// (alloc, const UniChar *chars, CFIndex n, CFAllocatorRef contentsDeallocator): a copy; big-endian UTF-16
	int32_t n = (int32_t)A(2);
	if (n < 0)
		n = 0;
	unichar *u = malloc((size_t)n * 2 + 2);
	for (int32_t i = 0; i < n; i++)
		u[i] = (unichar)LD16(A(1) + 2 * (uint32_t)i);
	NSString *s = [[NSString alloc] initWithCharacters:u length:(NSUInteger)n];
	free(u);
	RET(cf_tok(CFBridgingRetain(s)));
	[s release];
}

static void sh_CFStringGetSmallestEncoding(PPC *c)
{
	NSString *s = cf_string(A(0));
	RET(s ? CFStringGetSmallestEncoding((CFStringRef)s) : kCFStringEncodingMacRoman);
}

static void sh_CFStringGetCString(PPC *c)
{
	// (str, char *buffer, CFIndex size, encoding) -> Boolean
	NSString *s = cf_string(A(0));
	int32_t n = (int32_t)A(2);
	if (!s || n <= 0) {
		RET(0);
		return;
	}
	char *b = malloc((size_t)n);
	Boolean ok = CFStringGetCString((CFStringRef)s, b, n, A(3));
	if (ok)
		memcpy(G(A(1)), b, strlen(b) + 1);
	free(b);
	RET(ok);
}

static void sh_CFStringCompare(PPC *c)
{
	NSString *a = cf_string(A(0)), *b = cf_string(A(1));
	if (!a || !b) {
		RET(!a && !b ? 0 : !a ? -1 : 1);
		return;
	}
	RET((uint32_t)(int32_t)CFStringCompare((CFStringRef)a, (CFStringRef)b, A(2)));
}

// ---- aliases: the path, as NewAlias keeps it -------------------------------------------------------

static uint32_t alias_for_path(const char *path)
{
	uint32_t n = (uint32_t)strlen(path);
	uint32_t h = NewHandleClearG(8 + n);
	ST32(HP(h), 0);
	ST16(HP(h) + 4, 8 + n);
	memcpy(G(HP(h) + 8), path, n);
	return h;
}

static void sh_NewAliasMinimal(PPC *c)
{
	char p[1024];
	extern const char *fsspec_path(uint32_t spec, char *out, size_t n);
	if (!fsspec_path(A(0), p, sizeof p)) {
		RET(-43);
		return;
	}
	ST32(A(1), alias_for_path(p));
	RET(0);
}

static void sh_NewAliasMinimalFromFullPath(PPC *c)
{
	// (fullPathLength, const void *fullPath, zoneName, serverName, AliasHandle *): an HFS path "Volume:dir:file"
	int n = (int16_t)A(0);
	if (n <= 0 || n > 1000) {
		RET(-50);
		return;
	}
	uint8_t pb[1024];
	pb[0] = (uint8_t)(n > 255 ? 255 : n);
	memcpy(pb + 1, G(A(1)), pb[0]);
	uint32_t g = gcalloc(256), spec = gcalloc(70);
	memcpy(G(g), pb, 256);
	uint32_t err = SHIM_CALL("FSMakeFSSpec", 0, 0, g, spec);
	char p[1024];
	extern const char *fsspec_path(uint32_t spec, char *out, size_t n);
	if ((int16_t)err && (int16_t)err != -43) {
		gfree(g);
		gfree(spec);
		RET(err);
		return;
	}
	fsspec_path(spec, p, sizeof p);
	ST32(A(4), alias_for_path(p));
	gfree(g);
	gfree(spec);
	RET(0);
}

// ---- Display Manager: the one screen, at the size it has ---------------------------------------------

static void sh_DMRegisterExtendedNotifyProc(PPC *c) { RET(0); }
static void sh_DMRemoveExtendedNotifyProc(PPC *c) { RET(0); }
static void sh_DMGetFirstScreenDevice(PPC *c) { RET(SHIM_CALL("GetMainDevice", 0)); }
static void sh_DMGetNextScreenDevice(PPC *c) { RET(0); }
static void sh_DMGetDisplayIDByGDevice(PPC *c)
{
	// (GDHandle, DisplayIDType *, Boolean failToMain)
	ST32(A(1), 1);
	RET(0);
}

// the display mode: one mode, the screen's size
extern void qd_screen_size(int *w, int *h);
static void screen_size(int *w, int *h)
{
	NSRect f = NSScreen.screens.count ? NSScreen.screens[0].frame : NSMakeRect(0, 0, 1440, 900);
	uint32_t gd = SHIM_CALL("GetMainDevice", 0);
	if (gd && HP(gd)) {   // gdRect 34
		uint32_t g = HP(gd);
		*h = (int16_t)LD16(g + 38) - (int16_t)LD16(g + 34);
		*w = (int16_t)LD16(g + 40) - (int16_t)LD16(g + 36);
		if (*w > 0 && *h > 0)
			return;
	}
	*w = (int)f.size.width;
	*h = (int)f.size.height;
}

static void sh_DMNewDisplayModeList(PPC *c)
{
	// (DisplayIDType, Ptr modeListReserved, Ptr, DMListIndexType *count, DMListType *list)
	if (A(3))
		ST32(A(3), 1);
	if (A(4))
		ST32(A(4), 0x4d4c7374);   // any nonzero list
	RET(0);
}

static void sh_DMGetIndexedDisplayModeFromList(PPC *c)
{
	// (DMListType, DMListIndexType, Ptr, DMDisplayModeListIteratorUPP, void *userData): the iterator gets
	// (userData, index, DMDisplayModeListEntryPtr)
	if (A(1) != 0) {
		RET(-50);
		return;
	}
	int w, h;
	screen_size(&w, &h);
	// DMDisplayModeListEntryRec: displayModeFlags 0, displayModeSwitchInfo 4, displayModeResolutionInfo 8,
	// displayModeTimingInfo 12, displayModeDepthBlockInfo 16, displayModeVersion 20, displayModeName 24, displayModeDisplayInfo 28
	uint32_t e = gcalloc(64), name = gcalloc(32), res = gcalloc(32), sw = gcalloc(32), dbi = gcalloc(32), dep = gcalloc(32), vp = gcalloc(64);
	ST32(e + 4, sw);
	ST32(e + 8, res);
	ST32(e + 16, dbi);
	ST32(e + 24, name);
	c2p("Screen", name);
	// DMDisplayModeSwitchInfoRec: csMode 0 (short), csData 2 (long), csPage 6, csBaseAddr 8, csReserved 12
	ST32(sw + 2, 0x80);
	// DMDisplayModeResolutionInfoRec... as VDResolutionInfoRec: csPreviousDisplayModeID 0, csDisplayModeID 4,
	// csHorizontalPixels 8, csVerticalLines 12, csRefreshRate 16 (Fixed), csMaxDepthMode 20
	ST32(res + 4, 0x80);
	ST32(res + 8, (uint32_t)w);
	ST32(res + 12, (uint32_t)h);
	ST32(res + 16, 60u << 16);
	ST32(res + 20, 0x82);
	// DMDepthInfoBlockRec: depthBlockCount 0, depthVPBlock 4 (DMDepthInfoPtr array), depthBlockFlags 8
	ST32(dbi, 1);
	ST32(dbi + 4, dep);
	// DMDepthInfoRec: depthSwitchInfo 0, depthVPBlock 4 (VPBlockPtr), depthFlags 8, depthReserved 12
	ST32(dep, sw);
	ST32(dep + 4, vp);
	// VPBlock: vpBaseOffset 0, vpRowBytes 4, vpBounds 6, vpVersion 14, vpPackType 16, vpPackSize 18,
	// vpHRes 22, vpVRes 26, vpPixelType 30, vpPixelSize 32, vpCmpCount 34, vpCmpSize 36, vpPlaneBytes 38
	ST16(vp + 4, (uint16_t)(w * 4));
	ST16(vp + 10, (uint16_t)h);
	ST16(vp + 12, (uint16_t)w);
	ST16(vp + 30, 16);
	ST16(vp + 32, 32);
	ST16(vp + 34, 3);
	ST16(vp + 36, 8);
	if (A(3))
		ppc_cb3(A(3), A(4), 0, e);
	RET(0);
}

static void sh_DMDisposeList(PPC *c) { RET(0); }

static void sh_DMGetDisplayMode(PPC *c)
{
	// (GDHandle, VDSwitchInfoPtr): csMode 0, csData 2
	if (A(1)) {
		ST16(A(1), 0x82);
		ST32(A(1) + 2, 0x80);
	}
	RET(0);
}

static void sh_DMSetDisplayMode(PPC *c)
{
	// (GDHandle, displayMode, unsigned long *depthMode, displayModeReserved, Handle displayState): the screen stays as it is
	if (ppc_verbose)
		ppc_log("DMSetDisplayMode %08x (left as it is)", A(1));
	RET(0);
}

// ---- Carbon event queue: the queue is the runtime's own event list -----------------------------------

static void sh_GetMainEventQueue(PPC *c) { RET(0x45517565); }   // 'EQue'
static void sh_FlushEventsMatchingListFromQueue(PPC *c)
{
	// (queue, numTypes, const EventTypeSpec *list): low-level events are flushed by FlushEvents
	for (uint32_t i = 0; i < A(1); i++) {
		uint32_t cls = LD32(A(2) + 8 * i);
		if (cls == 'mous' || cls == 'keyb')
			SHIM_CALL("FlushEvents", 0xffff, 0);
	}
	RET(0);
}

static void sh_GetCurrentEventTime(PPC *c)
{
	(void)c;
	c->f[1].d = [NSProcessInfo processInfo].systemUptime;
}

// ---- Speech Manager on the host's synthesizer ----------------------------------------------------------

@interface KPSpeech : NSObject <NSSpeechSynthesizerDelegate>
@property (retain) NSSpeechSynthesizer *synth;
@property uint32_t chan, done_cb, refcon;
@property int busy;
@end

static NSMutableDictionary<NSNumber *, KPSpeech *> *channels;
static NSArray<NSString *> *voices;

static NSArray<NSString *> *voice_list(void)
{
	if (!voices) {
		NSMutableArray *v = [NSMutableArray array];
		for (NSString *s in NSSpeechSynthesizer.availableVoices) {
			NSDictionary *a = [NSSpeechSynthesizer attributesForVoice:s];
			NSString *loc = a[NSVoiceLocaleIdentifier];
			if ([loc hasPrefix:@"en"] || [loc hasPrefix:@"es"])
				[v addObject:s];
		}
		NSString *def = NSSpeechSynthesizer.defaultVoice;
		if (def && [v containsObject:def]) {   // voice 1 is the default one
			[v removeObject:def];
			[v insertObject:def atIndex:0];
		}
		voices = [v copy];
	}
	return voices;
}

@implementation KPSpeech
- (void)speechSynthesizer:(NSSpeechSynthesizer *)s didFinishSpeaking:(BOOL)ok
{
	(void)s;
	(void)ok;
	self.busy = 0;
	if (self.done_cb)
		ppc_cb2(self.done_cb, self.chan, self.refcon);
}
@end

static KPSpeech *chan_of(uint32_t ch) { return ch ? channels[@(ch)] : nil; }

static void sh_CountVoices(PPC *c)
{
	ST16(A(0), (uint16_t)voice_list().count);
	RET(0);
}

static void sh_GetIndVoice(PPC *c)
{
	// (short index (1-based), VoiceSpec *): creator 'appl', id the index
	NSArray *v = voice_list();
	int i = (int16_t)A(0);
	if (i < 1 || i > (int)v.count) {
		RET(-244);   // voiceNotFound
		return;
	}
	ST32(A(1), 'appl');
	ST32(A(1) + 4, (uint32_t)i);
	RET(0);
}

static NSString *voice_for(uint32_t spec)
{
	NSArray *v = voice_list();
	if (!spec || !v.count)
		return NSSpeechSynthesizer.defaultVoice;
	uint32_t i = LD32(spec + 4);
	return i >= 1 && i <= v.count ? v[i - 1] : NSSpeechSynthesizer.defaultVoice;
}

static void sh_GetVoiceDescription(PPC *c)
{
	// (const VoiceSpec *, VoiceDescription *, long infoLength): length 0, voice 4, version 12, name 16 (Str63),
	// comment 80 (Str255), gender 336, age 338, script 340, language 342, region 344, reserved 346
	NSString *v = voice_for(A(0));
	NSDictionary *a = [NSSpeechSynthesizer attributesForVoice:v];
	uint32_t d = A(1), n = A(2) < 362 ? A(2) : 362;
	uint8_t buf[362] = {0};
	memcpy(G(d), buf, n);
	if (n >= 4)
		ST32(d, 362);
	if (n >= 12) {
		ST32(d + 4, 'appl');
		ST32(d + 8, A(0) ? LD32(A(0) + 4) : 1);
	}
	if (n >= 80) {
		NSString *nm = a[NSVoiceName] ?: @"Voice";
		NSData *nd = [nm dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
		uint32_t l = (uint32_t)MIN(nd.length, 63u);
		ST8(d + 16, l);
		memcpy(G(d + 17), nd.bytes, l);
	}
	if (n >= 346) {
		NSString *g = a[NSVoiceGender];
		ST16(d + 336, [g isEqualToString:NSVoiceGenderMale] ? 1 : [g isEqualToString:NSVoiceGenderFemale] ? 2 : 0);
		ST16(d + 338, (uint16_t)[a[NSVoiceAge] intValue]);
		ST16(d + 342, [a[NSVoiceLocaleIdentifier] hasPrefix:@"es"] ? 6 : 0);   // langSpanish 6, langEnglish 0
	}
	RET(0);
}

static void sh_NewSpeechChannel(PPC *c)
{
	// (VoiceSpec *, SpeechChannel *)
	static uint32_t next = 0x53500001;   // 'SP..'
	KPSpeech *k = [KPSpeech new];
	k.synth = [[[NSSpeechSynthesizer alloc] initWithVoice:voice_for(A(0))] autorelease];
	k.synth.delegate = k;
	k.chan = next++;
	if (!channels)
		channels = [NSMutableDictionary new];
	channels[@(k.chan)] = k;
	[k release];
	ST32(A(1), k.chan);
	RET(0);
}

static void sh_DisposeSpeechChannel(PPC *c)
{
	KPSpeech *k = chan_of(A(0));
	if (k) {
		k.synth.delegate = nil;
		[k.synth stopSpeaking];
		[channels removeObjectForKey:@(A(0))];
	}
	RET(0);
}

static void sh_SpeakText(PPC *c)
{
	// (SpeechChannel, const void *text, unsigned long length)
	KPSpeech *k = chan_of(A(0));
	if (!k) {
		RET(-50);
		return;
	}
	NSString *s = [[[NSString alloc] initWithBytes:G(A(1)) length:A(2) encoding:NSMacOSRomanStringEncoding] autorelease];
	k.busy = 1;
	if (![k.synth startSpeakingString:s ?: @""])
		k.busy = 0;
	RET(0);
}

static void sh_StopSpeech(PPC *c)
{
	KPSpeech *k = chan_of(A(0));
	if (k) {
		k.busy = 0;
		[k.synth stopSpeaking];
	}
	RET(0);
}

static void sh_SpeechBusy(PPC *c)
{
	(void)c;
	int n = 0;
	for (KPSpeech *k in channels.allValues)
		n += k.synth.isSpeaking || k.busy;
	RET(n);
}

static void sh_SetSpeechRate(PPC *c)
{
	// Fixed words a minute
	KPSpeech *k = chan_of(A(0));
	if (k && A(1))
		k.synth.rate = (float)((int32_t)A(1) / 65536.0);
	RET(0);
}

static void sh_SetSpeechPitch(PPC *c)
{
	// Fixed: a base pitch of 30..65 for most voices
	KPSpeech *k = chan_of(A(0));
	if (k && A(1))
		[k.synth setObject:@((int32_t)A(1) / 65536.0) forProperty:NSSpeechPitchBaseProperty error:NULL];
	RET(0);
}

static void sh_SetSpeechInfo(PPC *c)
{
	// (SpeechChannel, OSType selector, const void *speechInfo)
	KPSpeech *k = chan_of(A(0));
	if (!k) {
		RET(-50);
		return;
	}
	switch (A(1)) {
	case 'sdcb': k.done_cb = A(2); break;   // soSpeechDoneCallBack
	case 'refc': k.refcon = A(2); break;    // soRefCon
	case 'rate': if (A(2)) k.synth.rate = (float)((int32_t)LD32(A(2)) / 65536.0); break;
	case 'volm': if (A(2)) k.synth.volume = (float)((int32_t)LD32(A(2)) / 65536.0); break;
	default:
		if (ppc_verbose)
			ppc_log("SetSpeechInfo '%.4s' ignored", (char *)&(uint32_t){__builtin_bswap32(A(1))});
	}
	RET(0);
}

// ---- odds and ends ------------------------------------------------------------------------------------

static void sh_PBFlushVolSync(PPC *c) { RET(0); }
static void sh_SetPt(PPC *c) { ST16(A(0), A(2)); ST16(A(0) + 2, A(1)); }   // SetPt(Point *, h, v)
static void sh_FMGetFontFamilyName(PPC *c) { SHIM_CALL("GetFontName", A(0), A(1)); RET(0); }
static void sh_ActivateWindow(PPC *c) { RET(0); }   // the front window is the active one
static void sh_ActiveNonFloatingWindow(PPC *c) { RET(SHIM_CALL("FrontNonFloatingWindow", 0)); }
static void sh_SetEventMask(PPC *c) { (void)c; }
// the menu bar of a full-screen program: hidden with the window that covers the screen
static int menubar_shown = 1;
static void sh_IsMenuBarVisible(PPC *c) { RET(menubar_shown); }
static void sh_ShowMenuBar(PPC *c) { (void)c; menubar_shown = 1; }
static void sh_HideMenuBar(PPC *c) { (void)c; menubar_shown = 0; }

// FSSetCatalogInfo(const FSRef *, whichInfo, const FSCatalogInfo *): the Finder type and creator
// (kFSCatInfoFinderInfo; finderInfo at 72); permissions and dates stay as the host has them
static void sh_FSSetCatalogInfo(PPC *c)
{
	extern const char *fsref_path(uint32_t ref, char *out, size_t n);
	extern void fs_set_type(const char *path, uint32_t type, uint32_t creator);
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p)) {
		RET(-43);
		return;
	}
	if (A(1) & 0x800)
		fs_set_type(p, LD32(A(2) + 72), LD32(A(2) + 76));
	RET(0);
}
// screen depths: the screen is drawn at 32 bits, and any depth a program asks for is there
static void sh_HasDepth(PPC *c)
{
	int d = (int16_t)A(1);
	RET(d == 1 || d == 2 || d == 4 || d == 8 || d == 16 || d == 32 ? 0x80 + (d == 32 ? 5 : d == 16 ? 4 : 3) : 0);
}
static void sh_SetDepth(PPC *c) { RET(0); }
// directory access privileges: a local volume has none to report (AppleShare only)
static void sh_PBHGetDirAccessSync(PPC *c) { RET(-50); }
static void sh_PBHSetDirAccessSync(PPC *c) { RET(-50); }
static void sh_SetGDevice(PPC *c) { (void)c; }

static void sh_GetSoundOutputInfo(PPC *c)
{
	// (Component, OSType selector, void *info)
	switch (A(1)) {
	case 'hwfm':   // siHardwareFormat: a SoundComponentData
		memset(G(A(2)), 0, 28);
		ST32(A(2) + 4, 'twos');
		ST16(A(2) + 8, 2);
		ST16(A(2) + 10, 16);
		ST32(A(2) + 12, 44100u << 16);
		ST32(A(2) + 16, 512);   // sampleCount: frames in a hardware buffer (Mohawk's mixer counts its position by it)
		RET(0);
		return;
	case 'srat':   // siSampleRate
		ST32(A(2), 44100u << 16);
		RET(0);
		return;
	case 'ssiz':   // siSampleSize
		ST16(A(2), 16);
		RET(0);
		return;
	case 'chan':   // siNumberChannels
		ST16(A(2), 2);
		RET(0);
		return;
	case 'volu':   // siVolume: left and right, 0x0100 each
		ST32(A(2), 0x01000100);
		RET(0);
		return;
	}
	RET(-231);   // siUnknownInfoType
}

// NewPalette(entries, CTabHandle srcColors, srcUsage, srcTolerance): the 'pltt' layout (16-byte header,
// ColorInfo entries of 16 bytes: RGBColor, usage, tolerance)
static void sh_NewPalette(PPC *c)
{
	int n = (int16_t)A(0);
	if (n < 0)
		n = 0;
	uint32_t h = NewHandleClearG(16 + 16 * (uint32_t)n), p = HP(h);
	ST16(p, (uint16_t)n);
	uint32_t ct = A(1) && HP(A(1)) ? HP(A(1)) : 0;
	int cn = ct ? (int16_t)LD16(ct + 6) + 1 : 0;
	for (int i = 0; i < n; i++) {
		uint32_t e = p + 16 + 16 * (uint32_t)i;
		if (i < cn)
			memcpy(G(e), G(ct + 8 + 8 * (uint32_t)i + 2), 6);
		ST16(e + 6, A(2));
		ST16(e + 8, A(3));
	}
	RET(h);
}
static void sh_DisposePalette(PPC *c) { if (A(0)) DisposeHandleG(A(0)); }
static void sh_CTab2Palette(PPC *c)
{
	// (CTabHandle src, PaletteHandle dst, srcUsage, srcTolerance)
	uint32_t ct = A(0) && HP(A(0)) ? HP(A(0)) : 0;
	if (!ct || !A(1))
		return;
	int n = (int16_t)LD16(ct + 6) + 1;
	HSetSize(A(1), 16 + 16 * (uint32_t)n);
	uint32_t p = HP(A(1));
	memset(G(p), 0, 16 + 16 * (size_t)n);
	ST16(p, (uint16_t)n);
	for (int i = 0; i < n; i++) {
		uint32_t e = p + 16 + 16 * (uint32_t)i;
		memcpy(G(e), G(ct + 8 + 8 * (uint32_t)i + 2), 6);
		ST16(e + 6, A(2));
		ST16(e + 8, A(3));
	}
}


// ---- the rest -------------------------------------------------------------------------------------------

// app-modal state for a window, and constraining one to the screen: the windows already behave
static void sh_BeginAppModalStateForWindow(PPC *c) { RET_OK(c); }
static void sh_EndAppModalStateForWindow(PPC *c) { RET_OK(c); }
static void sh_ConstrainWindowToScreen(PPC *c) { RET_OK(c); }
// DebugStr(ConstStr255Param): logged
static void sh_DebugStr(PPC *c)
{
	uint32_t s = A(0);
	ppc_log("DebugStr: %.*s", s ? LD8(s) : 0, s ? (const char *)G(s + 1) : "");
}
// Fix2Long(Fixed): rounded
static void sh_Fix2Long(PPC *c) { RET((uint32_t)(((int32_t)A(0) + 0x8000) >> 16)); }
static void sh_NMRemove(PPC *c) { RET_OK(c); }
// NavCustomControl(context, selector, parms): the dialog does what it does
static void sh_NavCustomControl(PPC *c) { RET_OK(c); }
// NewWindow(storage, bounds, title, visible, procID, behind, goAwayFlag, refCon): as a color window
static void sh_NewWindow(PPC *c) { RET(SHIM_CALL("NewCWindow", A(0), A(1), A(2), A(3), A(4), A(5), A(6), A(7))); }
// QuitApplicationEventLoop: the game's own event loop ends on its own
static void sh_QuitApplicationEventLoop(PPC *c) { (void)c; }
// components the game registers from its resources and opens by Component: none
static void sh_RegisterComponentResource(PPC *c) { RET(0); }
static void sh_OpenComponent(PPC *c) { RET(0); }
static void sh_SetQDGlobalsArrow(PPC *c) { (void)c; }
// printing: the current printer and its resolution
static void sh_PMSessionGetCurrentPrinter(PPC *c) { if (A(1)) ST32(A(1), 'PMPr'); RET_OK(c); }
// PMPrinterGetPrinterResolution(printer, PMTag, PMResolution *): hRes and vRes (doubles)
static void sh_PMPrinterGetPrinterResolution(PPC *c)
{
	if (A(2)) {
		ST64(A(2), 0x4072c00000000000ull);       // 300.0
		ST64(A(2) + 8, 0x4072c00000000000ull);
	}
	RET_OK(c);
}

static const ShimDef more_shims[] = {
	S(BeginAppModalStateForWindow), S(EndAppModalStateForWindow), S(ConstrainWindowToScreen), S(DebugStr), S(Fix2Long),
	S(NMRemove), S(NavCustomControl), S(NewWindow), S(QuitApplicationEventLoop), S(RegisterComponentResource), S(OpenComponent),
	S(SetQDGlobalsArrow), S(PMSessionGetCurrentPrinter), S(PMPrinterGetPrinterResolution),
	S(PBFlushVolSync), S(SetPt), S(FMGetFontFamilyName), S(ActivateWindow), S(ActiveNonFloatingWindow), S(SetEventMask),
	S(IsMenuBarVisible), S(ShowMenuBar), S(HideMenuBar), S(FSSetCatalogInfo), S(HasDepth), S(SetDepth), S(PBHGetDirAccessSync), S(PBHSetDirAccessSync), S(SetGDevice), S(GetSoundOutputInfo),
	S(NewPalette), S(DisposePalette), S(CTab2Palette),
	S(p2cstrcpy), S(c2pstrcpy), S(FSGetVolumeInfo),
	S(CFStringCreateWithCharactersNoCopy), S(CFStringGetSmallestEncoding), S(CFStringGetCString), S(CFStringCompare),
	S(NewAliasMinimal), S(NewAliasMinimalFromFullPath),
	S(DMRegisterExtendedNotifyProc), S(DMRemoveExtendedNotifyProc), S(DMGetFirstScreenDevice), S(DMGetNextScreenDevice),
	S(DMGetDisplayIDByGDevice), S(DMNewDisplayModeList), S(DMGetIndexedDisplayModeFromList), S(DMDisposeList),
	S(DMGetDisplayMode), S(DMSetDisplayMode),
	S(GetMainEventQueue), S(FlushEventsMatchingListFromQueue), S(GetCurrentEventTime),
	S(CountVoices), S(GetIndVoice), S(GetVoiceDescription), S(NewSpeechChannel), S(DisposeSpeechChannel),
	S(SpeakText), S(StopSpeech), S(SpeechBusy), S(SetSpeechRate), S(SetSpeechPitch), S(SetSpeechInfo),
};
REGISTER(more_shims)
