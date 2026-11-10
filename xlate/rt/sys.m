// DrawSprocket, CFBundle (the HID Utilities and System bundles), Multiprocessing
// Services and other calls outside the main toolbox files.
#import <AppKit/AppKit.h>
#include "ppcrt.h"
#include "qd.h"
#include "win.h"
#include <mach/mach_time.h>

uint32_t cf_tok(CFTypeRef o);
CFTypeRef cf_obj(uint32_t t);
NSString *cf_string(uint32_t t);
int fs_make_ref_for(const char *path, uint32_t ref);
const char *fsref_path(uint32_t ref, char *out, size_t n);

// ---- Core Foundation bundles -----------------------------------------------------------------------
//
// A CFM application outside a bundle is its folder's "main bundle": the game
// finds " Data" there. Ours is the bundle's Resources folder. The one bundle it
// loads is " Data/HID.bundle" (HID Utilities, a Mach-O library), whose
// functions are the host's (hid.m).

uint32_t hid_function(NSString *name);

static uint32_t hid_bundle_tok, sys_bundle_tok;

// System.framework: the C library calls the game takes from it (fopen and
// fclose for the HID configuration file, errno, exit, signal, atexit)
static FILE *files[32];
static void sys_fopen(PPC *c)
{
	for (int i = 1; i < 32; i++)
		if (!files[i]) {
			files[i] = fopen((const char *)G(A(0)), (const char *)G(A(1)));
			return RET(files[i] ? 0x00e00000 + 16 * i : 0);
		}
	RET(0);
}
FILE *sys_file(uint32_t f)
{
	uint32_t i = (f - 0x00e00000) / 16;
	return f >= 0x00e00000 && i < 32 ? files[i] : NULL;
}
static void sys_fclose(PPC *c)
{
	FILE *f = sys_file(A(0));
	if (!f)
		return RET(-1);
	files[(A(0) - 0x00e00000) / 16] = NULL;
	RET(fclose(f));
}
static void sys_exit(PPC *c) { exit((int)A(0)); }
static void sys_zero(PPC *c) { RET(0); }

static uint32_t sys_function(NSString *n)
{
	static uint32_t err_no;
	if ([n isEqualToString:@"fopen"]) return ppc_host_tvec(sys_fopen);
	if ([n isEqualToString:@"fclose"]) return ppc_host_tvec(sys_fclose);
	if ([n isEqualToString:@"exit"]) return ppc_host_tvec(sys_exit);
	if ([n isEqualToString:@"signal"] || [n isEqualToString:@"atexit"]) return ppc_host_tvec(sys_zero);
	if ([n isEqualToString:@"errno"]) return err_no ? err_no : (err_no = gcalloc(4));
	return 0;
}

NSString *fs_folder_path(uint32_t type);


static void sh_CFBundleCopyBundleURL(PPC *c)
{
	(void)c;
	RET(cf_tok(CFBridgingRetain([NSURL fileURLWithPath:@(ppc_app_dir) isDirectory:YES])));
}

static void sh_CFBundleCreate(PPC *c)
{
	NSURL *u = (__bridge NSURL *)cf_obj(A(1));
	if ([u isKindOfClass:NSURL.class] && [u.lastPathComponent isEqualToString:@"System.framework"]) {
		if (!sys_bundle_tok)
			sys_bundle_tok = cf_tok(CFBridgingRetain(@"System.framework"));
		return RET(sys_bundle_tok);
	}
	if (![u isKindOfClass:NSURL.class] || ![u.lastPathComponent isEqualToString:@"HID.bundle"]) {
		ppc_log("CFBundleCreate %s: no such bundle here", u.description.UTF8String);
		return RET(0);
	}
	if (!hid_bundle_tok)
		hid_bundle_tok = cf_tok(CFBridgingRetain(@"HID.bundle"));
	RET(hid_bundle_tok);
}
static void sh_CFBundleLoadExecutable(PPC *c) { RET(A(0) && (A(0) == hid_bundle_tok || A(0) == sys_bundle_tok)); }
static void sh_CFBundleUnloadExecutable(PPC *c) { (void)c; }

// a Mach-O function pointer, which the game calls as a transition vector (ppc_call
// also takes a host transition vector's address as code)
static void sh_CFBundleGetFunctionPointerForName(PPC *c)
{
	NSString *n = cf_string(A(1));
	uint32_t tv = !n ? 0 : A(0) == hid_bundle_tok ? hid_function(n) : A(0) == sys_bundle_tok ? sys_function(n) : 0;
	if (!tv)
		ppc_log("CFBundleGetFunctionPointerForName %s: none", n.UTF8String);
	RET(tv);
}

// ---- DrawSprocket ------------------------------------------------------------------------------------
//
// One context: the 640x480 display the game asks for. The game draws into a
// window of that size, which the window layer shows scaled to the screen while
// the context is active (dsp_active).

int dsp_active;
static uint32_t dsp_ctx;
static int dsp_w = 640, dsp_h = 480, dsp_state;

static void sh_DSpStartup(PPC *c) { RET_OK(c); }
static void sh_DSpShutdown(PPC *c) { RET_OK(c); }
// DSpGetVersion() -> NumVersion: 1.7.3 final, a structure result written through r3
static void sh_DSpGetVersion(PPC *c)
{
	if (A(0) >= HEAP_BASE && A(0) < STACK_TOP)
		ST32(A(0), 0x01738000);
}
static void sh_DSpSetBlankingColor(PPC *c) { RET_OK(c); }

// DSpContextAttributes: frequency, displayWidth +4, displayHeight +8, reserved1, reserved2,
// colorNeeds +20, colorTable +24, contextOptions +28, backBufferDepthMask +32,
// displayDepthMask +36, backBufferBestDepth +40, displayBestDepth +44, pageCount +48, ...
static void sh_DSpFindBestContext(PPC *c)
{
	uint32_t a = A(0);
	if (a) {
		dsp_w = (int)LD32(a + 4);
		dsp_h = (int)LD32(a + 8);
	}
	if (!dsp_ctx)
		dsp_ctx = gcalloc(64);
	ppc_log("DSpFindBestContext %dx%d depth mask %x", dsp_w, dsp_h, a ? LD32(a + 36) : 0);
	ST32(A(1), dsp_ctx);
	RET_OK(c);
}
static void sh_DSpContext_Reserve(PPC *c) { RET_OK(c); }
static void sh_DSpContext_Release(PPC *c)
{
	(void)c;
	dsp_active = 0;
	dsp_state = 0;
	qd_fullscreen = 0;
	for (Win *w = win_list(); w; w = w->next)
		win_set_fullscreen(w, 0);
	RET_OK(c);
}
// kDSpContextState_Active 0, _Paused 1, _Inactive 2
static void sh_DSpContext_SetState(PPC *c)
{
	dsp_state = (int)A(1);
	dsp_active = dsp_state == 0;
	qd_fullscreen = dsp_active && !getenv("PPC_WINDOWED");
	ppc_log("DSpContext_SetState %d", dsp_state);
	RET_OK(c);
}
static void sh_DSpContext_GetState(PPC *c)
{
	ST32(A(1), dsp_state);
	RET_OK(c);
}
// the display as a port: the game takes its bounds for the window it covers the screen with
static void sh_DSpContext_GetFrontBuffer(PPC *c)
{
	static uint32_t front;
	if (!front) {
		uint32_t r = gcalloc(8), out = gcalloc(4);
		PUTRECT(r, (QRect){0, 0, (int16_t)dsp_h, (int16_t)dsp_w});
		SHIM_CALL("NewGWorld", out, 32, r, 0, 0, 0);
		front = LD32(out);
	}
	ST32(A(1), front);
	RET_OK(c);
}
static void sh_DSpProcessEvent(PPC *c)
{
	if (A(1))
		ST8(A(1), 0);
	RET_OK(c);
}

// ---- Multiprocessing Services: one task (the application's) ------------------------------------------

static uint32_t mp_storage[64];
static int mp_nstorage;
static int32_t sem_count[256], sem_max[256];
static int nsem;

static void sh_MPCurrentTaskID(PPC *c) { RET(1); }
static void sh_MPYield(PPC *c) { (void)c; }
static void sh_MPAllocateTaskStorageIndex(PPC *c)
{
	if (mp_nstorage >= 64)
		return RET(-29275);
	ST32(A(0), ++mp_nstorage);
	RET_OK(c);
}
static void sh_MPDeallocateTaskStorageIndex(PPC *c) { RET_OK(c); }
static void sh_MPSetTaskStorageValue(PPC *c)
{
	if (A(0) - 1 < 64)
		mp_storage[A(0) - 1] = A(1);
	RET_OK(c);
}
static void sh_MPGetTaskStorageValue(PPC *c) { RET(A(0) - 1 < 64 ? mp_storage[A(0) - 1] : 0); }
static void sh_MPCreateSemaphore(PPC *c)
{
	if (nsem >= 255)
		return RET(-29275);
	nsem++;
	sem_max[nsem] = (int32_t)A(0);
	sem_count[nsem] = (int32_t)A(1);
	ST32(A(2), nsem);
	RET_OK(c);
}
static void sh_MPDeleteSemaphore(PPC *c) { RET_OK(c); }
static void sh_MPSignalSemaphore(PPC *c)
{
	uint32_t s = A(0);
	if (s && s <= 255 && sem_count[s] < sem_max[s])
		sem_count[s]++;
	RET_OK(c);
}
static void sh_MPWaitOnSemaphore(PPC *c)
{
	uint32_t s = A(0);
	if (s && s <= 255 && sem_count[s] > 0) {
		sem_count[s]--;
		return RET_OK(c);
	}
	RET(-29292);   // kMPTimeoutErr: nobody else could signal it
}
// MPAllocateAligned(size, alignment (log2), options)
static void sh_MPAllocateAligned(PPC *c)
{
	uint32_t n = A(0), al = 1u << (A(1) & 31);
	if (al < 16)
		al = 16;
	uint32_t raw = gmalloc(n + al + 4);
	if (!raw)
		return RET(0);
	uint32_t p = (raw + 4 + al - 1) & ~(al - 1);
	ST32(p - 4, raw);
	if (A(2) & 1)   // kMPAllocateClearMask
		memset(G(p), 0, n);
	RET(p);
}
static void sh_MPFree(PPC *c)
{
	if (A(0))
		gfree(LD32(A(0) - 4));
}

// Open Transport atomics and notifiers (nothing runs at interrupt time)
static void sh_OTEnterNotifier(PPC *c) { RET(1); }
static void sh_OTLeaveNotifier(PPC *c) { (void)c; }
// OTAtomicSetBit(UInt8 *bytePtr, OTByteCount bitNumber) -> Boolean (the old value); bit 0 is the high bit
static void sh_OTAtomicSetBit(PPC *c)
{
	uint8_t m = (uint8_t)(0x80 >> (A(1) & 7));
	uint32_t a = A(0) + (A(1) >> 3);
	uint8_t v = LD8(a);
	ST8(a, v | m);
	RET((v & m) != 0);
}

// ---- time ----------------------------------------------------------------------------------------------
//
// AbsoluteTime here counts nanoseconds.

static uint64_t ns_now(void)
{
	static mach_timebase_info_data_t tb;
	if (!tb.denom)
		mach_timebase_info(&tb);
	return mach_absolute_time() * tb.numer / tb.denom;
}
// UpTime(void) -> AbsoluteTime: a structure result, returned through r3
static void sh_UpTime(PPC *c)
{
	uint64_t t = ns_now();
	ST32(A(0), (uint32_t)(t >> 32));
	ST32(A(0) + 4, (uint32_t)t);
}
// AbsoluteToNanoseconds(AbsoluteTime) -> Nanoseconds: result at r3, the argument in r4:r5
static void sh_AbsoluteToNanoseconds(PPC *c)
{
	ST32(A(0), A(1));
	ST32(A(0) + 4, A(2));
}

// ---- memory and odds and ends -------------------------------------------------------------------------

static void sh_MakeDataExecutable(PPC *c)
{
	if (ppc_verbose)
		ppc_log("MakeDataExecutable %08x %u: %08x %08x %08x %08x %08x %08x", A(0), A(1), LD32(A(0)), LD32(A(0) + 4),
			LD32(A(0) + 8), LD32(A(0) + 12), LD32(A(0) + 16), LD32(A(0) + 20));
}
static void sh_HoldMemory(PPC *c) { RET_OK(c); }
static void sh_UnholdMemory(PPC *c) { RET_OK(c); }
static void sh_BlockZero(PPC *c) { memset(G(A(0)), 0, A(1)); }
static void sh_BitAnd(PPC *c) { RET(A(0) & A(1)); }
static void sh_MoreMasters(PPC *c) { (void)c; }
static void sh_TempDisposeHandle(PPC *c)
{
	DisposeHandleG(A(0));
	ST16(A(1), 0);
}
// ldexp(double, int): the double takes r3-r4 as well as f1, so the int is in r5
static void sh_ldexp(PPC *c) { FRET(ldexp(c->f[1].d, (int)A(2))); }


// ---- Text Encoding Converter: Mac Roman (and the encodings Core Foundation knows) to UTF-16 --------

// UpgradeScriptInfoToTextEncoding(script, language, region, fontName, TextEncoding *)
static void sh_UpgradeScriptInfoToTextEncoding(PPC *c)
{
	int16_t script = (int16_t)A(0);
	ST32(A(4), script < 0 ? 0 : (uint32_t)script);   // kTextEncodingMacRoman 0, the script code otherwise
	RET_OK(c);
}
// CreateTextToUnicodeInfoByEncoding(TextEncoding, TextToUnicodeInfo *): the info is the encoding
static void sh_CreateTextToUnicodeInfoByEncoding(PPC *c)
{
	uint32_t i = gcalloc(4);
	ST32(i, A(0));
	ST32(A(1), i);
	RET_OK(c);
}
static void sh_DisposeTextToUnicodeInfo(PPC *c)
{
	if (A(0) && LD32(A(0)))
		gfree(LD32(A(0)));
	RET_OK(c);
}
// ConvertFromTextToUnicode(info, srcLen, src, options, offsetCount, offsets, *offsetOut, offsetsOut,
//                          outBufLen (bytes), *srcRead, *uniLen (bytes), UniChar *out)
static void sh_ConvertFromTextToUnicode(PPC *c)
{
	uint32_t enc = A(0) ? LD32(A(0)) : 0, n = A(1);
	CFStringEncoding ce = enc == 0x08000100 ? kCFStringEncodingUTF8 : (CFStringEncoding)(enc & 0xffff);
	CFStringRef s = CFStringCreateWithBytes(NULL, G(A(2)), n, ce, false);
	if (!s)
		s = CFStringCreateWithBytes(NULL, G(A(2)), n, kCFStringEncodingMacRoman, false);
	CFIndex len = s ? CFStringGetLength(s) : 0, room = (CFIndex)(A(8) / 2);
	int err = 0;
	if (len > room) {
		len = room;
		err = -8792;   // kTECOutputBufferFullStatus
	}
	uint32_t out = A(11);
	for (CFIndex i = 0; i < len; i++)
		ST16(out + 2 * (uint32_t)i, CFStringGetCharacterAtIndex(s, i));
	if (s)
		CFRelease(s);
	if (A(6))
		ST32(A(6), 0);
	if (A(9))
		ST32(A(9), err ? (uint32_t)len : n);
	if (A(10))
		ST32(A(10), (uint32_t)len * 2);
	RET(err);
}


// GetPixRowBytes(PixMapHandle)
static void sh_GetPixRowBytes(PPC *c) { RET(A(0) && HP(A(0)) ? LD16(HP(A(0)) + 4) & 0x3fff : 0); }

// ReadLocation(MachineLocation *): latitude, longitude, gmtFlags/gmtDelta of here
static void sh_ReadLocation(PPC *c)
{
	int32_t off = (int32_t)[NSTimeZone.localTimeZone secondsFromGMT];
	ST32(A(0), 0);
	ST32(A(0) + 4, 0);
	ST32(A(0) + 8, (uint32_t)off & 0xffffff);
}

static const ShimDef dr_shims[] = {
	S(CFBundleCopyBundleURL), S(CFBundleCreate), S(CFBundleLoadExecutable), S(CFBundleUnloadExecutable),
	S(CFBundleGetFunctionPointerForName),
	S(DSpStartup), S(DSpShutdown), S(DSpGetVersion), S(DSpSetBlankingColor), S(DSpFindBestContext),
	S(DSpContext_Reserve), S(DSpContext_Release), S(DSpContext_SetState), S(DSpContext_GetState),
	S(DSpContext_GetFrontBuffer), S(DSpProcessEvent),
	S(MPCurrentTaskID), S(MPYield), S(MPAllocateTaskStorageIndex), S(MPDeallocateTaskStorageIndex),
	S(MPSetTaskStorageValue), S(MPGetTaskStorageValue), S(MPCreateSemaphore), S(MPDeleteSemaphore),
	S(MPSignalSemaphore), S(MPWaitOnSemaphore), S(MPAllocateAligned), S(MPFree),
	S(OTEnterNotifier), S(OTLeaveNotifier), S(OTAtomicSetBit),
	S(UpTime), S(AbsoluteToNanoseconds),
	S(MakeDataExecutable), S(HoldMemory), S(UnholdMemory), S(BlockZero), S(BitAnd), S(MoreMasters),
	S(TempDisposeHandle), S(ldexp),
	S(UpgradeScriptInfoToTextEncoding), S(CreateTextToUnicodeInfoByEncoding), S(DisposeTextToUnicodeInfo),
	S(ConvertFromTextToUnicode), S(GetPixRowBytes), S(ReadLocation),
};
REGISTER(dr_shims)
