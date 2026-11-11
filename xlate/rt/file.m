// File Manager over POSIX paths: one volume (vRefNum -100, root directory 2
// = "/"), directory IDs given out as paths are met, FSSpecs, FSRefs (a path
// index inside the 80 bytes), data forks by reference number.
#import <Foundation/Foundation.h>
#include "ppcrt.h"
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>

enum { VREF = -100, ROOT_ID = 2 };

static NSMutableArray *dirs;          // dirID - 100 -> path
static NSMutableDictionary *dir_ids;  // path -> dirID
static NSMutableArray *refs;          // FSRef index -> path
static char default_dir[1024];

static int32_t dir_id(NSString *path)
{
	path = path.stringByStandardizingPath;
	if ([path isEqualToString:@"/"])
		return ROOT_ID;
	NSNumber *n = dir_ids[path];
	if (n)
		return n.intValue;
	[dirs addObject:path];
	int32_t id = 100 + (int32_t)dirs.count - 1;
	dir_ids[path] = @(id);
	return id;
}

static NSString *dir_path(int32_t id)
{
	if (id == ROOT_ID || id == 1)
		return @"/";
	if (id >= 100 && id - 100 < (int32_t)dirs.count)
		return dirs[id - 100];
	return nil;
}

// the application's folder as the guest sees it (HGetVol, relative paths): the
// folder of Application.rsrc unless the application's own shims say otherwise
const char *(*fs_app_folder_hook)(void);

void fs_init(void)
{
	dirs = [NSMutableArray new];
	dir_ids = [NSMutableDictionary new];
	refs = [NSMutableArray new];
	snprintf(default_dir, sizeof default_dir, "%s", fs_app_folder_hook ? fs_app_folder_hook() : ppc_app_dir);
}

// a Mac name component (Mac Roman, '/' allowed) -> host
static NSString *host_name(const uint8_t *s, size_t n)
{
	NSString *t = mac_ns(s, n);
	return [t stringByReplacingOccurrencesOfString:@"/" withString:@":"];
}

static NSString *mac_name(NSString *host) { return [host stringByReplacingOccurrencesOfString:@":" withString:@"/"]; }

// resolve vRefNum, dirID and a (partial) path name
static NSString *resolve(int16_t vref, int32_t dir, const uint8_t *name, size_t n)
{
	NSString *base;
	if (dir)
		base = dir_path(dir);
	else if (vref == VREF || vref == -1)
		base = @"/";
	else
		base = @(default_dir);
	if (!base)
		return nil;
	if (!n)
		return base;
	// a full path: "Volume:dir:file" (no leading colon, contains a colon)
	size_t i = 0;
	if (name[0] != ':' && memchr(name, ':', n)) {
		const uint8_t *e = memchr(name, ':', n);
		NSString *vol = host_name(name, e - name);
		NSString *root = @"/";
		if (![vol isEqualToString:@"Macintosh HD"] && ![vol isEqualToString:@":"] &&
			![vol isEqualToString:[NSFileManager.defaultManager displayNameAtPath:@"/"]])
			root = [@"/Volumes" stringByAppendingPathComponent:vol];
		base = root;
		i = e - name + 1;
	} else if (name[0] == ':')
		i = 1;
	NSString *p = base;
	while (i < n) {
		size_t j = i;
		while (j < n && name[j] != ':')
			j++;
		if (j == i) {
			p = p.stringByDeletingLastPathComponent;   // "::" goes up
		} else
			p = [p stringByAppendingPathComponent:host_name(name + i, j - i)];
		i = j + 1;
	}
	return p;
}

static void write_spec(uint32_t spec, NSString *path)
{
	path = path.stringByStandardizingPath;
	ST16(spec, VREF);
	ST32(spec + 2, dir_id(path.stringByDeletingLastPathComponent));
	NSString *nm = mac_name(path.lastPathComponent);
	ns_pstr(nm.length > 63 ? [nm substringToIndex:63] : nm, spec + 6);
}

int fs_make_spec_for(const char *path, uint32_t spec)
{
	write_spec(spec, @(path));
	return 0;
}

const char *fsspec_path(uint32_t spec, char *out, size_t n)
{
	if (!spec)
		return NULL;
	NSString *p = resolve((int16_t)LD16(spec), (int32_t)LD32(spec + 2), G(spec + 7), LD8(spec + 6));
	if (!p)
		return NULL;
	snprintf(out, n, "%s", p.fileSystemRepresentation);
	if (ppc_verbose > 1)
		ppc_log("fsspec %s", out);
	return out;
}

const char *fs_path3(int16_t vref, int32_t dir, uint32_t name, char *out, size_t n)
{
	NSString *p = resolve(vref, dir, name ? G(name + 1) : NULL, name ? LD8(name) : 0);
	if (!p)
		return NULL;
	snprintf(out, n, "%s", p.fileSystemRepresentation);
	return out;
}

static void write_ref(uint32_t ref, NSString *path)
{
	path = path.stringByStandardizingPath;
	NSUInteger i = [refs indexOfObject:path];
	if (i == NSNotFound) {
		[refs addObject:path];
		i = refs.count - 1;
	}
	memset(G(ref), 0, 80);
	ST32(ref, 'XLfr');
	ST32(ref + 4, (uint32_t)i);
}

int fs_make_ref_for(const char *path, uint32_t ref)
{
	write_ref(ref, @(path));
	return 0;
}

const char *fsref_path(uint32_t ref, char *out, size_t n)
{
	if (!ref || LD32(ref) != 'XLfr' || LD32(ref + 4) >= refs.count)
		return NULL;
	snprintf(out, n, "%s", [refs[LD32(ref + 4)] fileSystemRepresentation]);
	return out;
}

static BOOL exists(NSString *p, BOOL *isdir)
{
	return [NSFileManager.defaultManager fileExistsAtPath:p isDirectory:isdir];
}

// Finder info: type and creator in com.apple.FinderInfo
void fs_set_type(const char *path, uint32_t type, uint32_t creator)
{
	uint8_t fi[32] = {0};
	getxattr(path, "com.apple.FinderInfo", fi, 32, 0, 0);
	uint32_t t = __builtin_bswap32(type), cr = __builtin_bswap32(creator);
	memcpy(fi, &t, 4);
	memcpy(fi + 4, &cr, 4);
	setxattr(path, "com.apple.FinderInfo", fi, 32, 0, 0);
}

static void get_type(const char *path, uint32_t *type, uint32_t *creator, uint16_t *flags)
{
	uint8_t fi[32] = {0};
	*type = *creator = 0;
	*flags = 0;
	if (getxattr(path, "com.apple.FinderInfo", fi, 32, 0, 0) == 32) {
		*type = (uint32_t)fi[0] << 24 | fi[1] << 16 | fi[2] << 8 | fi[3];
		*creator = (uint32_t)fi[4] << 24 | fi[5] << 16 | fi[6] << 8 | fi[7];
		*flags = (uint16_t)(fi[8] << 8 | fi[9]);
	}
	if (!*type) {
		NSString *ext = @(path).pathExtension.lowercaseString;
		if ([ext isEqualToString:@"txt"] || [ext isEqualToString:@"text"])
			*type = 'TEXT';
		else if ([ext isEqualToString:@"pict"] || [ext isEqualToString:@"pct"])
			*type = 'PICT';
		else {
			static NSDictionary *types;
			if (!types)
				types = [@{@"mov": @"MooV", @"mp4": @"mpg4", @"m4v": @"M4V ", @"jpg": @"JPEG", @"jpeg": @"JPEG",
					@"gif": @"GIFf", @"png": @"PNGf", @"bmp": @"BMPf", @"tif": @"TIFF", @"tiff": @"TIFF",
					@"aif": @"AIFF", @"aiff": @"AIFF", @"wav": @"WAVE", @"mp3": @"MPG3", @"swf": @"SWFL",
					@"rtf": @"RTF ", @"pdf": @"PDF "} retain];
			NSString *t = types[ext];
			if (t)
				*type = (uint32_t)[t characterAtIndex:0] << 24 | (uint32_t)[t characterAtIndex:1] << 16 |
					(uint32_t)[t characterAtIndex:2] << 8 | [t characterAtIndex:3];
		}
	}
}

static uint32_t mac_date(time_t t) { return (uint32_t)(t + 2082844800u); }

// ---- FSSpec calls -----------------------------------------------------------------------------------

static void sh_FSMakeFSSpec(PPC *c)
{
	// FSMakeFSSpec(vRefNum, dirID, fileName, FSSpec *)
	uint32_t nm = A(2);
	NSString *p = resolve((int16_t)A(0), (int32_t)A(1), nm ? G(nm + 1) : NULL, nm ? LD8(nm) : 0);
	if (ppc_verbose >= 3)
		ppc_log("FSMakeFSSpec %d %d '%.*s' -> %s", (int16_t)A(0), (int32_t)A(1), nm ? LD8(nm) : 0, nm ? (char *)G(nm + 1) : "",
			p ? p.fileSystemRepresentation : "(none)");
	if (!p) {
		RET(-120);   // dirNFErr
		return;
	}
	BOOL d;
	if (!exists(p.stringByDeletingLastPathComponent, &d) || !d) {
		RET(-120);
		return;
	}
	write_spec(A(3), p);
	RET(exists(p, NULL) ? 0 : -43);
}

static void sh_FSpMakeFSRef(PPC *c)
{
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p) || !exists(@(p), NULL)) {
		RET(-43);
		return;
	}
	write_ref(A(1), @(p));
	RET(0);
}

static void sh_FSMakeFSRefUnicode(PPC *c)
{
	// FSMakeFSRefUnicode(parentRef, nameLength, const UniChar *name, encodingHint, FSRef *newRef)
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p)) {
		RET(-35);
		return;
	}
	unichar *u = malloc(2 * (A(1) + 1));
	for (uint32_t i = 0; i < A(1); i++)
		u[i] = (unichar)LD16(A(2) + 2 * i);
	NSString *nm = [NSString stringWithCharacters:u length:A(1)];
	free(u);
	NSString *path = [@(p) stringByAppendingPathComponent:[nm stringByReplacingOccurrencesOfString:@"/" withString:@":"]];
	if (!exists(path, NULL)) {
		RET(-43);
		return;
	}
	write_ref(A(4), path);
	RET(0);
}

static void sh_FSCreateFileUnicode(PPC *c)
{
	// FSCreateFileUnicode(parentRef, nameLength, name, whichInfo, catalogInfo, FSRef *newRef, FSSpec *newSpec)
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p)) {
		RET(-35);
		return;
	}
	unichar *u = malloc(2 * (A(1) + 1));
	for (uint32_t i = 0; i < A(1); i++)
		u[i] = (unichar)LD16(A(2) + 2 * i);
	NSString *nm = [NSString stringWithCharacters:u length:A(1)];
	free(u);
	NSString *path = [@(p) stringByAppendingPathComponent:[nm stringByReplacingOccurrencesOfString:@"/" withString:@":"]];
	if (exists(path, NULL)) {
		RET(-48);   // dupFNErr
		return;
	}
	if (![[NSData data] writeToFile:path atomically:NO]) {
		RET(-61);
		return;
	}
	if (A(4) && (A(3) & 0x800)) {   // kFSCatInfoFinderInfo: type and creator at +80 of FSCatalogInfo
		fs_set_type(path.fileSystemRepresentation, LD32(A(4) + 80), LD32(A(4) + 84));
	}
	if (A(5))
		write_ref(A(5), path);
	if (A(6))
		write_spec(A(6), path);
	RET(0);
}

static void sh_FSDeleteObject(PPC *c)
{
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p)) {
		RET(-35);
		return;
	}
	RET(unlink(p) == 0 || rmdir(p) == 0 ? 0 : -43);
}

static void sh_FSGetDataForkName(PPC *c) { ST16(A(0), 0); RET(0); }

// ---- forks ------------------------------------------------------------------------------------------------

typedef struct { int fd; char path[1024]; } Fork;
static Fork forks[64];

static int16_t fork_open(const char *path, int perm)
{
	int flags = perm == 1 ? O_RDONLY : O_RDWR;
	int fd = open(path, flags);
	if (fd < 0 && perm != 1)
		fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	for (int i = 1; i < 64; i++)
		if (!forks[i].fd) {
			forks[i].fd = fd + 1;
			snprintf(forks[i].path, sizeof forks[i].path, "%s", path);
			if (ppc_verbose)
				ppc_log("fs: open %s -> %d", path, i * 2 + 1000);
			return (int16_t)(i * 2 + 1000);
		}
	close(fd);
	return 0;
}

static int fork_fd(int16_t ref)
{
	int i = (ref - 1000) / 2;
	if (i < 1 || i >= 64 || !forks[i].fd)
		return -1;
	return forks[i].fd - 1;
}


// ParseAIFFHeader(short fRefNum, SoundComponentData *sndInfo, unsigned long *numFrames, unsigned long *dataOffset):
// reads the FORM AIFF/AIFC header of the open file and leaves its position at the first sample
static double aiff_extended(const uint8_t *p)
{
	int e = ((p[0] & 0x7f) << 8) | p[1];
	uint64_t m = 0;
	for (int i = 0; i < 8; i++)
		m = m << 8 | p[2 + i];
	double v = e == 0 && m == 0 ? 0 : ldexp((double)m, e - 16383 - 63);
	return p[0] & 0x80 ? -v : v;
}

static void sh_ParseAIFFHeader(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	uint8_t h[12];
	if (pread(fd, h, 12, 0) != 12 || memcmp(h, "FORM", 4) || (memcmp(h + 8, "AIFF", 4) && memcmp(h + 8, "AIFC", 4))) {
		RET(-206);   // badFileFormat
		return;
	}
	BOOL aifc = !memcmp(h + 8, "AIFC", 4);
	off_t pos = 12;
	int have_comm = 0;
	uint16_t chans = 0, bits = 0;
	uint32_t frames = 0, ctype = 'twos';
	double rate = 0;
	uint32_t dataoff = 0;
	for (;;) {
		uint8_t ch[8];
		if (pread(fd, ch, 8, pos) != 8)
			break;
		uint32_t len = ch[4] << 24 | ch[5] << 16 | ch[6] << 8 | ch[7];
		if (!memcmp(ch, "COMM", 4)) {
			uint8_t cm[26];
			if (len < 18 || pread(fd, cm, len < 26 ? len : 26, pos + 8) < 18)
				break;
			chans = cm[0] << 8 | cm[1];
			frames = (uint32_t)cm[2] << 24 | cm[3] << 16 | cm[4] << 8 | cm[5];
			bits = cm[6] << 8 | cm[7];
			rate = aiff_extended(cm + 8);
			if (aifc && len >= 22) {
				uint32_t t = (uint32_t)cm[18] << 24 | cm[19] << 16 | cm[20] << 8 | cm[21];
				ctype = t == 'NONE' ? 'twos' : t == 'sowt' ? 'sowt' : t;
			}
			have_comm = 1;
		} else if (!memcmp(ch, "SSND", 4)) {
			uint8_t so[8];
			if (pread(fd, so, 8, pos + 8) != 8)
				break;
			dataoff = (uint32_t)(pos + 16 + ((uint32_t)so[0] << 24 | so[1] << 16 | so[2] << 8 | so[3]));
			if (have_comm)
				break;
		}
		pos += 8 + len + (len & 1);
	}
	if (!have_comm || !dataoff) {
		RET(-206);
		return;
	}
	uint32_t sd = A(1);
	if (sd) {
		ST32(sd, 0);                       // flags
		ST32(sd + 4, ctype);               // format
		ST16(sd + 8, chans);               // numChannels
		ST16(sd + 10, bits);               // sampleSize
		ST32(sd + 12, (uint32_t)(rate * 65536.0));   // sampleRate, Fixed
		ST32(sd + 16, frames);             // sampleCount
		ST32(sd + 20, 0);                  // buffer
		ST32(sd + 24, 0);                  // reserved
	}
	if (A(2))
		ST32(A(2), frames);
	if (A(3))
		ST32(A(3), dataoff);
	lseek(fd, dataoff, SEEK_SET);
	ppc_log("ParseAIFFHeader: %u ch %u bits %.0f Hz %u frames, data at %u", chans, bits, rate, frames, dataoff);
	RET(0);
}


static void aiff_put_extended(uint8_t *p, double v)
{
	memset(p, 0, 10);
	if (v <= 0)
		return;
	int e;
	double m = frexp(v, &e);   // v = m * 2^e, m in [0.5, 1)
	uint64_t mant = (uint64_t)ldexp(m, 64);
	int ex = e - 1 + 16383;
	p[0] = (uint8_t)(ex >> 8);
	p[1] = (uint8_t)ex;
	for (int i = 0; i < 8; i++)
		p[2 + i] = (uint8_t)(mant >> (56 - 8 * i));
}

static void be32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }

// SetupAIFFHeader(short fRefNum, short numChannels, UnsignedFixed sampleRate, short sampleSize, OSType compressionType,
// unsigned long numBytes, unsigned long numFrames): writes the FORM/COMM/SSND headers at the start of the open file;
// a new file is left at the first sample, one that has samples keeps its position
static void sh_SetupAIFFHeader(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	uint16_t chans = (uint16_t)A(1), bits = (uint16_t)A(3);
	double rate = A(2) / 65536.0;
	uint32_t ctype = A(4), nbytes = A(5), nframes = A(6);
	BOOL aifc = ctype && ctype != 'NONE';
	uint8_t h[128];
	size_t n = 0;
	memcpy(h, "FORM", 4);
	memcpy(h + 8, aifc ? "AIFC" : "AIFF", 4);
	n = 12;
	if (aifc) {
		memcpy(h + n, "FVER", 4); be32(h + n + 4, 4); be32(h + n + 8, 0xA2805140);
		n += 12;
	}
	const char *cname = ctype == 'ima4' ? "IMA 4:1" : ctype == 'sowt' ? "Intel 16-bit" : "not compressed";
	size_t pl = strlen(cname), comm = aifc ? 18 + 4 + ((1 + pl + 1) & ~(size_t)1) : 18;
	memcpy(h + n, "COMM", 4); be32(h + n + 4, (uint32_t)comm);
	h[n + 8] = chans >> 8; h[n + 9] = (uint8_t)chans;
	be32(h + n + 10, nframes);
	h[n + 14] = bits >> 8; h[n + 15] = (uint8_t)bits;
	aiff_put_extended(h + n + 16, rate);
	if (aifc) {
		be32(h + n + 26, ctype);
		h[n + 30] = (uint8_t)pl;
		memcpy(h + n + 31, cname, pl);
		if ((1 + pl) & 1)
			h[n + 31 + pl] = 0;
	}
	n += 8 + comm;
	memcpy(h + n, "SSND", 4); be32(h + n + 4, 8 + nbytes);
	be32(h + n + 8, 0); be32(h + n + 12, 0);
	n += 16;
	be32(h + 4, (uint32_t)(n - 8 + nbytes + (nbytes & 1)));
	off_t cur = lseek(fd, 0, SEEK_CUR), size = lseek(fd, 0, SEEK_END);
	if (pwrite(fd, h, n, 0) != (ssize_t)n) {
		RET(-61);
		return;
	}
	lseek(fd, size > (off_t)n ? cur : (off_t)n, SEEK_SET);
	ppc_log("SetupAIFFHeader: %u ch %u bits %.0f Hz '%c%c%c%c' %u bytes %u frames, header %zu", chans, bits, rate, ctype >> 24, ctype >> 16, ctype >> 8, ctype, nbytes, nframes, n);
	RET(0);
}

static void sh_FSpOpenDF(PPC *c)
{
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p)) {
		RET(-120);
		return;
	}
	BOOL d;
	if (!exists(@(p), &d) || d) {
		RET(-43);
		return;
	}
	int16_t ref = fork_open(p, (int8_t)A(1));
	if (!ref) {
		RET(-54);   // permErr
		return;
	}
	ST16(A(2), ref);
	RET(0);
}

static void sh_FSRead(PPC *c)
{
	// FSRead(refNum, long *count, void *buffer)
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);   // rfNumErr
		return;
	}
	uint32_t want = LD32(A(1));
	ssize_t got = read(fd, G(A(2)), want);
	if (got < 0)
		got = 0;
	ST32(A(1), (uint32_t)got);
	RET((uint32_t)got < want ? -39 : 0);
}

static void sh_FSWrite(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	uint32_t want = LD32(A(1));
	if (getenv("PPC_DBG_WRITE")) {
		char b[80] = {0};
		for (uint32_t i = 0; i < want && i < 24; i++)
			sprintf(b + strlen(b), "%02x", LD8(A(2) + i));
		ppc_log("fs: write %d at %lld: %u bytes from %08x: %s (lr %08x)", (int16_t)A(0), (long long)lseek(fd, 0, SEEK_CUR), want, A(2), b, c->lr);
	}
	ssize_t put = write(fd, G(A(2)), want);
	if (put < 0) {
		ST32(A(1), 0);
		RET(-61);   // wrPermErr
		return;
	}
	ST32(A(1), (uint32_t)put);
	RET(0);
}

static void sh_FSClose(PPC *c)
{
	int16_t ref = (int16_t)A(0);
	int fd = fork_fd(ref);
	if (fd < 0) {
		RET(-51);
		return;
	}
	close(fd);
	if (ppc_verbose)
		ppc_log("fs: close %d %s", ref, forks[(ref - 1000) / 2].path);
	forks[(ref - 1000) / 2].fd = 0;
	RET(0);
}

static void sh_FSCloseFork(PPC *c)
{
	// resource files opened with FSOpenResourceFile are closed with CloseResFile; data forks here
	int16_t ref = (int16_t)A(0);
	if (fork_fd(ref) >= 0) {
		sh_FSClose(c);
		return;
	}
	RET(0);
}

static void sh_GetEOF(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	struct stat st;
	if (fd < 0 || fstat(fd, &st)) {
		RET(-51);
		return;
	}
	ST32(A(1), (uint32_t)st.st_size);
	RET(0);
}

static void sh_SetEOF(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	RET(fd >= 0 && ftruncate(fd, A(1)) == 0 ? 0 : -51);
}

static void sh_GetFPos(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	ST32(A(1), (uint32_t)lseek(fd, 0, SEEK_CUR));
	RET(0);
}

static void sh_SetFPos(PPC *c)
{
	// SetFPos(refNum, posMode, offset)
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	int mode = (int16_t)A(1) & 3;
	int32_t off = (int32_t)A(2);
	struct stat st;
	fstat(fd, &st);
	off_t cur = lseek(fd, 0, SEEK_CUR), to = cur;
	switch (mode) {
	case 0: to = cur; break;
	case 1: to = off; break;
	case 2: to = st.st_size + off; break;
	case 3: to = cur + off; break;
	}
	if (to < 0) {
		RET(-40);   // posErr
		return;
	}
	int err = 0;
	if (to > st.st_size) {
		to = st.st_size;
		err = -39;
	}
	lseek(fd, to, SEEK_SET);
	RET(err);
}


static off_t fork_seek(int fd, int mode, int64_t off, int *err);

// ---- parameter block I/O: an IOParam (ioResult 16, ioRefNum 24, ioMisc 28, ioBuffer 32,
// ioReqCount 36, ioActCount 40, ioPosMode 44, ioPosOffset 46) ---------------------------------

static int pb_fd(PPC *c, uint32_t pb)
{
	int fd = fork_fd((int16_t)LD16(pb + 24));
	if (fd < 0) {
		ST16(pb + 16, (uint16_t)-51);
		RET((uint32_t)-51);
	}
	return fd;
}
static void pb_result(PPC *c, uint32_t pb, int err)
{
	ST16(pb + 16, (uint16_t)err);
	RET((uint32_t)err);
}
// the position ioPosMode and ioPosOffset ask for (-1, and *err set, when it is out of the file)
static off_t pb_seek(int fd, uint32_t pb, int *err)
{
	int64_t off = (int32_t)LD32(pb + 46);
	off_t to = fork_seek(fd, (int16_t)LD16(pb + 44), off, err);
	return *err ? -1 : to;
}
static NSString *hpb_path(uint32_t pb);

// PBHOpenDFSync / PBHOpenRFSync: HParamBlockRec ioNamePtr 18, ioVRefNum 22, ioRefNum 24 (out),
// ioPermssn 27, ioDirID 48
static void pb_open(PPC *c, int rsrc)
{
	uint32_t pb = A(0);
	NSString *p = hpb_path(pb);
	BOOL d;
	if (!p || !exists(p, &d) || d) {
		pb_result(c, pb, -43);
		return;
	}
	int perm = (int8_t)LD8(pb + 27);
	char q[1100];
	snprintf(q, sizeof q, rsrc ? "%s/..namedfork/rsrc" : "%s", p.fileSystemRepresentation);
	if (rsrc && perm != 1) {
		int fd = open(q, O_RDWR | O_CREAT, 0644);
		if (fd >= 0)
			close(fd);
	}
	int16_t ref = fork_open(q, perm);
	if (!ref) {
		pb_result(c, pb, -54);
		return;
	}
	ST16(pb + 24, (uint16_t)ref);
	pb_result(c, pb, 0);
}
static void sh_PBHOpenDFSync(PPC *c) { pb_open(c, 0); }
static void sh_PBHOpenRFSync(PPC *c) { pb_open(c, 1); }
static void sh_PBCloseSync(PPC *c)
{
	uint32_t pb = A(0);
	int16_t ref = (int16_t)LD16(pb + 24);
	if (fork_fd(ref) < 0) {
		pb_result(c, pb, -51);
		return;
	}
	close(fork_fd(ref));
	forks[(ref - 1000) / 2].fd = 0;
	pb_result(c, pb, 0);
}
// the path of an open fork (a File Manager reference number), NULL if none
const char *fref_path(int16_t ref)
{
	int i = (ref - 1000) / 2;
	return ref >= 1000 && i > 0 && i < 64 && forks[i].fd ? forks[i].path : NULL;
}

// PBGetFCBInfoSync: an open fork's information (FCBPBRec: ioNamePtr 18, ioVRefNum 22, ioRefNum 24,
// ioFCBIndx 28, ioFCBFlNm 32, ioFCBFlags 36, ioFCBStBlk 38, ioFCBEOF 40, ioFCBPLen 44, ioFCBCrPs 48,
// ioFCBVRefNum 52, ioFCBClpSiz 54, ioFCBParID 58)
static void sh_PBGetFCBInfoSync(PPC *c)
{
	uint32_t pb = A(0);
	int16_t ref = (int16_t)LD16(pb + 24);
	int idx = (int16_t)LD16(pb + 28);
	if (idx > 0) {
		// the idx-th open fork
		int k = 0;
		ref = 0;
		for (int i = 1; i < 64; i++)
			if (forks[i].fd && ++k == idx) {
				ref = (int16_t)(i * 2 + 1000);
				break;
			}
		ST16(pb + 24, (uint16_t)ref);
	}
	int fd = fork_fd(ref);
	if (fd < 0) {
		pb_result(c, pb, idx > 0 ? -38 : -51);   // fnOpnErr past the last, rfNumErr
		return;
	}
	Fork *f = &forks[(ref - 1000) / 2];
	char base[1024];
	snprintf(base, sizeof base, "%s", f->path);
	char *nf = strstr(base, "/..namedfork/");
	if (nf)
		*nf = 0;
	NSString *ps = @(base);
	struct stat st;
	fstat(fd, &st);
	if (LD32(pb + 18))
		ns_pstr(mac_name(ps.lastPathComponent), LD32(pb + 18));
	ST16(pb + 22, (uint16_t)VREF);
	ST32(pb + 32, (uint32_t)st.st_ino);
	ST16(pb + 36, (uint16_t)((nf ? 0x0200 : 0) | 0x0100));   // resource fork, writable
	ST16(pb + 38, 0);
	ST32(pb + 40, (uint32_t)st.st_size);
	ST32(pb + 44, (uint32_t)((st.st_size + 511) & ~511));
	ST32(pb + 48, (uint32_t)lseek(fd, 0, SEEK_CUR));
	ST16(pb + 52, (uint16_t)VREF);
	ST32(pb + 54, 0);
	ST32(pb + 58, (uint32_t)dir_id(ps.stringByDeletingLastPathComponent));
	pb_result(c, pb, 0);
}
static void sh_PBGetEOFSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = pb_fd(c, pb);
	struct stat st;
	if (fd < 0)
		return;
	fstat(fd, &st);
	ST32(pb + 28, (uint32_t)st.st_size);
	pb_result(c, pb, 0);
}
static void sh_PBSetEOFSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = pb_fd(c, pb);
	if (fd >= 0)
		pb_result(c, pb, ftruncate(fd, LD32(pb + 28)) ? -34 : 0);
}
static void sh_PBGetFPosSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = pb_fd(c, pb);
	if (fd < 0)
		return;
	ST32(pb + 46, (uint32_t)lseek(fd, 0, SEEK_CUR));
	pb_result(c, pb, 0);
}
static void sh_PBSetFPosSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = pb_fd(c, pb), err;
	if (fd < 0)
		return;
	off_t to = pb_seek(fd, pb, &err);
	if (err) {
		pb_result(c, pb, err);
		return;
	}
	struct stat st;
	fstat(fd, &st);
	if (to > st.st_size) {
		to = st.st_size;
		err = -39;   // eofErr
	}
	lseek(fd, to, SEEK_SET);
	ST32(pb + 46, (uint32_t)to);
	pb_result(c, pb, err);
}
static void sh_PBReadSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = pb_fd(c, pb), err;
	if (fd < 0)
		return;
	ST32(pb + 40, 0);
	off_t to = pb_seek(fd, pb, &err);
	if (err) {
		pb_result(c, pb, err);
		return;
	}
	lseek(fd, to, SEEK_SET);
	uint32_t want = LD32(pb + 36);
	ssize_t got = want ? read(fd, G(LD32(pb + 32)), want) : 0;
	if (got < 0)
		got = 0;
	ST32(pb + 40, (uint32_t)got);
	ST32(pb + 46, (uint32_t)lseek(fd, 0, SEEK_CUR));
	pb_result(c, pb, (uint32_t)got < want ? -39 : 0);
}
static void sh_PBWriteSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = pb_fd(c, pb), err;
	if (fd < 0)
		return;
	ST32(pb + 40, 0);
	off_t to = pb_seek(fd, pb, &err);
	if (err) {
		pb_result(c, pb, err);
		return;
	}
	lseek(fd, to, SEEK_SET);
	uint32_t want = LD32(pb + 36);
	ssize_t put = want ? write(fd, G(LD32(pb + 32)), want) : 0;
	ST32(pb + 40, put < 0 ? 0 : (uint32_t)put);
	ST32(pb + 46, (uint32_t)lseek(fd, 0, SEEK_CUR));
	pb_result(c, pb, put < 0 ? -61 : 0);
}

// ---- FSRef forks (FSOpenFork and the 64-bit fork calls) -------------------------------------

static int fork_index(int16_t ref) { return fork_fd(ref) >= 0 ? (ref - 1000) / 2 : -1; }

static off_t fork_seek(int fd, int mode, int64_t off, int *err)
{
	struct stat st;
	fstat(fd, &st);
	off_t cur = lseek(fd, 0, SEEK_CUR), to = cur;
	switch (mode & 3) {
	case 0: to = cur; break;
	case 1: to = off; break;
	case 2: to = st.st_size + off; break;
	case 3: to = cur + off; break;
	}
	*err = 0;
	if (to < 0) {
		*err = -40;
		return cur;
	}
	return to;
}


// FSOpenFork(ref, nameLength, UniChar *name, permissions, short *refNum)
static void sh_FSOpenFork(PPC *c)
{
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p)) {
		RET(-35);   // nsvErr
		return;
	}
	BOOL d;
	if (!exists(@(p), &d) || d) {
		RET(-43);
		return;
	}
	int rsrc = 0;
	uint32_t n = A(1);
	if (n && A(2)) {
		// "RESOURCE_FORK"
		rsrc = n == 13 && LD16(A(2)) == 'R';
	}
	char q[1100];
	snprintf(q, sizeof q, rsrc ? "%s/..namedfork/rsrc" : "%s", p);
	int perm = (int8_t)A(3);
	if (rsrc && perm != 1) {
		int fd = open(q, O_RDWR | O_CREAT, 0644);
		if (fd >= 0)
			close(fd);
	}
	int16_t ref = fork_open(q, perm);
	if (!ref) {
		RET(rsrc ? -39 : -54);
		return;
	}
	if (A(4))
		ST16(A(4), ref);
	RET(0);
}

// FSReadFork(ref, mode, SInt64 offset, count, buffer, *actual)
static void sh_FSReadFork(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	int err;
	off_t to = fork_seek(fd, (int16_t)A(1), (int64_t)((uint64_t)A(2) << 32 | A(3)), &err);
	if (err) {
		if (A(6)) ST32(A(6), 0);
		RET(err);
		return;
	}
	lseek(fd, to, SEEK_SET);
	uint32_t want = A(4);
	ssize_t got = want ? read(fd, G(A(5)), want) : 0;
	if (got < 0)
		got = 0;
	if (A(6))
		ST32(A(6), (uint32_t)got);
	RET((uint32_t)got < want ? -39 : 0);
}

static void sh_FSWriteFork(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	int err;
	off_t to = fork_seek(fd, (int16_t)A(1), (int64_t)((uint64_t)A(2) << 32 | A(3)), &err);
	if (err) {
		if (A(6)) ST32(A(6), 0);
		RET(err);
		return;
	}
	lseek(fd, to, SEEK_SET);
	ssize_t put = A(4) ? write(fd, G(A(5)), A(4)) : 0;
	if (A(6))
		ST32(A(6), put < 0 ? 0 : (uint32_t)put);
	RET(put < 0 ? -61 : 0);
}

// FSSetForkPosition(ref, mode, SInt64 offset)
static void sh_FSSetForkPosition(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	int err;
	off_t to = fork_seek(fd, (int16_t)A(1), (int64_t)((uint64_t)A(2) << 32 | A(3)), &err);
	if (!err) {
		struct stat st;
		fstat(fd, &st);
		if (to > st.st_size) {
			to = st.st_size;
			err = -39;
		}
		lseek(fd, to, SEEK_SET);
	}
	RET(err);
}

static void sh_FSGetForkPosition(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	ST64(A(1), lseek(fd, 0, SEEK_CUR));
	RET(0);
}

static void sh_FSGetForkSize(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	struct stat st;
	if (fd < 0 || fstat(fd, &st)) {
		RET(-51);
		return;
	}
	ST64(A(1), st.st_size);
	RET(0);
}

// FSSetForkSize(ref, mode, SInt64 offset)
static void sh_FSSetForkSize(PPC *c)
{
	int fd = fork_fd((int16_t)A(0));
	if (fd < 0) {
		RET(-51);
		return;
	}
	int err;
	off_t to = fork_seek(fd, (int16_t)A(1), (int64_t)((uint64_t)A(2) << 32 | A(3)), &err);
	RET(err ? err : ftruncate(fd, to) ? -34 : 0);
}

static void sh_FSFlushFork(PPC *c) { RET(fork_fd((int16_t)A(0)) >= 0 ? 0 : -51); }

// FSGetForkCBInfo(refNum, volume, short *iterator, short *actualRefNum, FSForkInfo *, FSRef *, HFSUniStr255 *)
static void sh_FSGetForkCBInfo(PPC *c)
{
	int16_t ref = (int16_t)A(0);
	if (!ref && A(2)) {
		// iterate the open forks
		int it = (int16_t)LD16(A(2));
		int i = it ? (it - 1000) / 2 + 1 : 1;
		for (; i < 64 && !forks[i].fd; i++)
			;
		if (i >= 64) {
			RET(-1302);   // errFSNoMoreItems
			return;
		}
		ref = (int16_t)(i * 2 + 1000);
		ST16(A(2), ref);
	}
	int i = fork_index(ref);
	if (i < 0) {
		RET(-51);
		return;
	}
	int fd = forks[i].fd - 1;
	char base[1024];
	snprintf(base, sizeof base, "%s", forks[i].path);
	char *nf = strstr(base, "/..namedfork/");
	int rsrc = nf != NULL;
	if (nf)
		*nf = 0;
	if (A(3))
		ST16(A(3), ref);
	if (A(4)) {
		struct stat st;
		fstat(fd, &st);
		uint32_t fi = A(4);
		memset(G(fi), 0, 48);
		ST8(fi + 1, 3);
		ST16(fi + 2, (uint16_t)-1);
		ST32(fi + 8, (uint32_t)st.st_ino);
		ST32(fi + 12, rsrc);
		ST64(fi + 16, lseek(fd, 0, SEEK_CUR));
		ST64(fi + 24, st.st_size);
		ST64(fi + 32, (st.st_size + 511) & ~511LL);
	}
	if (A(5))
		write_ref(A(5), @(base));
	if (A(6)) {
		static const char *rn = "RESOURCE_FORK";
		uint32_t u = A(6);
		int n = rsrc ? 13 : 0;
		ST16(u, n);
		for (int k = 0; k < n; k++)
			ST16(u + 2 + 2 * k, rn[k]);
	}
	RET(0);
}

static void sh_FSpCreate(PPC *c)
{
	// FSpCreate(spec, creator, fileType, scriptTag)
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p)) {
		RET(-120);
		return;
	}
	if (exists(@(p), NULL)) {
		RET(-48);
		return;
	}
	int fd = open(p, O_CREAT | O_WRONLY | O_EXCL, 0644);
	if (fd < 0) {
		RET(-120);
		return;
	}
	close(fd);
	fs_set_type(p, A(2), A(1));
	RET(0);
}

static void sh_FSpDelete(PPC *c)
{
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p)) {
		RET(-120);
		return;
	}
	if (ppc_verbose)
		ppc_log("fs: delete %s", p);
	RET(unlink(p) == 0 || rmdir(p) == 0 ? 0 : -43);
}

// FSpSetFLock / FSpRstFLock: a file's lock is the Finder's, the user-immutable flag
static void set_lock(PPC *c, int on)
{
	char p[1024];
	struct stat st;
	if (!fsspec_path(A(0), p, sizeof p) || stat(p, &st)) {
		RET(-43);
		return;
	}
	unsigned fl = on ? st.st_flags | UF_IMMUTABLE : st.st_flags & ~UF_IMMUTABLE;
	RET(fl == st.st_flags || chflags(p, fl) == 0 ? 0 : -54);
}
static void sh_FSpSetFLock(PPC *c) { set_lock(c, 1); }
static void sh_FSpRstFLock(PPC *c) { set_lock(c, 0); }

// FSpRename(spec, newName): in the same folder
static void sh_FSpRename(PPC *c)
{
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p) || !exists(@(p), NULL)) {
		RET(-43);
		return;
	}
	NSString *to = [@(p).stringByDeletingLastPathComponent stringByAppendingPathComponent:host_name(G(A(1) + 1), LD8(A(1)))];
	if (exists(to, NULL)) {
		RET(-48);   // dupFNErr
		return;
	}
	if (ppc_verbose)
		ppc_log("fs: rename %s -> %s", p, to.fileSystemRepresentation);
	RET(rename(p, to.fileSystemRepresentation) ? -120 : 0);
}

// HParamBlockRec: ioResult 16, ioNamePtr 18, ioVRefNum 22, ioDirID 48
static NSString *hpb_path(uint32_t pb)
{
	uint32_t np = LD32(pb + 18);
	return resolve((int16_t)LD16(pb + 22), (int32_t)LD32(pb + 48), np ? G(np + 1) : NULL, np ? LD8(np) : 0);
}
static void pb_done(PPC *c, uint32_t pb, int16_t err)
{
	ST16(pb + 16, (uint16_t)err);
	RET((uint32_t)(int32_t)err);
}
static void sh_PBHCreateSync(PPC *c)
{
	NSString *p = hpb_path(A(0));
	if (!p) {
		pb_done(c, A(0), -120);
		return;
	}
	if (exists(p, NULL)) {
		pb_done(c, A(0), -48);
		return;
	}
	int fd = open(p.fileSystemRepresentation, O_CREAT | O_WRONLY | O_EXCL, 0644);
	if (fd >= 0)
		close(fd);
	pb_done(c, A(0), fd >= 0 ? 0 : -120);
}
static void sh_HDelete(PPC *c)
{
	// HDelete(vRefNum, dirID, fileName)
	char p[1024];
	if (!fs_path3((int16_t)A(0), (int32_t)A(1), A(2), p, sizeof p)) {
		RET(-120);
		return;
	}
	if (ppc_verbose)
		ppc_log("fs: delete %s", p);
	RET(unlink(p) == 0 || rmdir(p) == 0 ? 0 : -43);
}
static void sh_PBHDeleteSync(PPC *c)
{
	NSString *p = hpb_path(A(0));
	const char *s = p.fileSystemRepresentation;
	pb_done(c, A(0), !p ? -120 : unlink(s) == 0 || rmdir(s) == 0 ? 0 : -43);
}

static void write_unistr255(uint32_t a, NSString *s)
{
	NSUInteger n = s.length > 255 ? 255 : s.length;
	ST16(a, (uint16_t)n);
	for (NSUInteger i = 0; i < n; i++)
		ST16(a + 2 + 2 * (uint32_t)i, [s characterAtIndex:i]);
}
static void write_utc(uint32_t a, struct timespec t)
{
	ST16(a, 0);
	ST32(a + 2, (uint32_t)(t.tv_sec + 2082844800u));
	ST16(a + 6, (uint16_t)(t.tv_nsec * 65536.0 / 1e9));
}

// FSGetCatalogInfo(ref, whichInfo, FSCatalogInfo *, HFSUniStr255 *outName, FSSpec *, FSRef *parentRef)
static void sh_FSGetCatalogInfo(PPC *c)
{
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p)) {
		RET(-35);
		return;
	}
	struct stat st;
	if (stat(p, &st)) {
		RET(-43);
		return;
	}
	NSString *ps = @(p);
	int dir = S_ISDIR(st.st_mode);
	uint32_t ci = A(2), want = A(1);
	if (ci) {
		memset(G(ci), 0, 144);
		ST16(ci, dir ? 0x10 : 0);                                   // nodeFlags: kFSNodeIsDirectoryMask
		ST16(ci + 2, (uint16_t)VREF);                                // volume
		ST32(ci + 4, (uint32_t)dir_id(ps.stringByDeletingLastPathComponent));   // parentDirID
		ST32(ci + 8, dir ? (uint32_t)dir_id(ps) : (uint32_t)st.st_ino);         // nodeID
		write_utc(ci + 16, st.st_birthtimespec);                     // createDate
		write_utc(ci + 24, st.st_mtimespec);                         // contentModDate
		write_utc(ci + 32, st.st_ctimespec);                         // attributeModDate
		write_utc(ci + 40, st.st_atimespec);                         // accessDate
		ST32(ci + 56, st.st_uid);                                    // permissions: owner, group, mode
		ST32(ci + 60, st.st_gid);
		ST16(ci + 66, (uint16_t)(st.st_mode & 07777));
		if (dir) {
			int n = 0;
			DIR *d = opendir(p);
			for (struct dirent *e; d && (e = readdir(d));)
				if (e->d_name[0] != '.')
					n++;
			if (d)
				closedir(d);
			ST32(ci + 136, (uint32_t)n);                             // valence
		} else {
			uint32_t t, cr;
			uint16_t fl;
			get_type(p, &t, &cr, &fl);
			ST32(ci + 72, t);                                        // finderInfo: FileInfo
			ST32(ci + 76, cr);
			ST16(ci + 80, fl);
			ST64(ci + 104, (uint64_t)st.st_size);                    // dataLogicalSize
			ST64(ci + 112, (uint64_t)(st.st_blocks * 512));
			char q[1100];
			snprintf(q, sizeof q, "%s/..namedfork/rsrc", p);
			struct stat rs;
			if (stat(q, &rs) == 0) {
				ST64(ci + 120, (uint64_t)rs.st_size);                // rsrcLogicalSize
				ST64(ci + 128, (uint64_t)((rs.st_size + 4095) / 4096 * 4096));
			}
		}
	}
	(void)want;
	if (A(3))
		write_unistr255(A(3), [ps isEqualToString:@"/"] ? @"Macintosh HD" : mac_name(ps.lastPathComponent));
	if (A(4))
		write_spec(A(4), ps);
	if (A(5))
		write_ref(A(5), ps.stringByDeletingLastPathComponent);
	RET(0);
}

static void sh_FSpDirCreate(PPC *c)
{
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p)) {
		RET(-120);
		return;
	}
	if (exists(@(p), NULL)) {
		RET(-48);
		return;
	}
	if (mkdir(p, 0755)) {
		RET(-120);
		return;
	}
	if (A(2))
		ST32(A(2), dir_id(@(p)));
	RET(0);
}

static void sh_FSpGetFInfo(PPC *c)
{
	char p[1024];
	BOOL d;
	if (!fsspec_path(A(0), p, sizeof p) || !exists(@(p), &d) || d) {
		RET(-43);
		return;
	}
	uint32_t t, cr;
	uint16_t fl;
	get_type(p, &t, &cr, &fl);
	uint32_t fi = A(1);
	memset(G(fi), 0, 16);
	ST32(fi, t);
	ST32(fi + 4, cr);
	ST16(fi + 8, fl);
	RET(0);
}

static void sh_FSpSetFInfo(PPC *c)
{
	char p[1024];
	if (!fsspec_path(A(0), p, sizeof p) || !exists(@(p), NULL)) {
		RET(-43);
		return;
	}
	fs_set_type(p, LD32(A(1)), LD32(A(1) + 4));
	RET(0);
}

static void sh_FSpExchangeFiles(PPC *c)
{
	char a[1024], b[1024];
	if (!fsspec_path(A(0), a, sizeof a) || !fsspec_path(A(1), b, sizeof b)) {
		RET(-43);
		return;
	}
	char t[1100];
	snprintf(t, sizeof t, "%s.xlswap", a);
	if (rename(a, t) || rename(b, a) || rename(t, b)) {
		RET(-43);
		return;
	}
	RET(0);
}

// ---- catalog information ---------------------------------------------------------------------------------

static NSArray *listing(NSString *dir)
{
	NSArray *a = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
	NSMutableArray *v = [NSMutableArray array];
	for (NSString *s in [a sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)])
		if (![s hasPrefix:@"."] || [s hasPrefix:@".World Book"])
			[v addObject:s];
	return v;
}

static void sh_PBGetCatInfoSync(PPC *c)
{
	uint32_t pb = A(0);
	int16_t vref = (int16_t)LD16(pb + 22);
	int16_t index = (int16_t)LD16(pb + 28);
	int32_t dir = (int32_t)LD32(pb + 48);
	uint32_t namep = LD32(pb + 18);
	NSString *path;
	if (index > 0) {
		NSString *d = resolve(vref, dir, NULL, 0);
		NSArray *l = d ? listing(d) : nil;
		if (!l || index > (int)l.count) {
			ST16(pb + 16, -43);
			RET(-43);
			return;
		}
		path = [d stringByAppendingPathComponent:l[index - 1]];
		if (namep)
			ns_pstr([path isEqualToString:@"/"] ? @"Macintosh HD" : mac_name([path lastPathComponent]), namep);
	} else if (index < 0) {
		path = resolve(vref, dir, NULL, 0);
		if (namep && path)
			ns_pstr([path isEqualToString:@"/"] ? @"Macintosh HD" : mac_name([path lastPathComponent]), namep);
	} else {
		path = resolve(vref, dir, namep ? G(namep + 1) : NULL, namep ? LD8(namep) : 0);
	}
	BOOL d;
	if (!path || !exists(path, &d)) {
		ST16(pb + 16, -43);
		RET(-43);
		return;
	}
	struct stat st;
	stat(path.fileSystemRepresentation, &st);
	ST16(pb + 22, VREF);
	if (d) {
		ST8(pb + 30, 0x10);
		memset(G(pb + 32), 0, 16);
		ST32(pb + 48, dir_id(path));
		ST16(pb + 52, (uint16_t)listing(path).count);
		ST32(pb + 72, mac_date(st.st_birthtime));
		ST32(pb + 76, mac_date(st.st_mtime));
		ST32(pb + 100, dir_id(path.stringByDeletingLastPathComponent));
	} else {
		ST8(pb + 30, 0);
		uint32_t t, cr;
		uint16_t fl;
		get_type(path.fileSystemRepresentation, &t, &cr, &fl);
		memset(G(pb + 32), 0, 16);
		ST32(pb + 32, t);
		ST32(pb + 36, cr);
		ST16(pb + 40, fl);
		ST32(pb + 54, (uint32_t)st.st_size);
		ST32(pb + 58, (uint32_t)((st.st_size + 511) & ~511));
		ssize_t rl = getxattr(path.fileSystemRepresentation, "com.apple.ResourceFork", NULL, 0, 0, 0);
		ST32(pb + 64, rl > 0 ? (uint32_t)rl : 0);
		ST32(pb + 72, mac_date(st.st_birthtime));
		ST32(pb + 76, mac_date(st.st_mtime));
		ST32(pb + 100, dir_id(path.stringByDeletingLastPathComponent));
	}
	ST16(pb + 16, 0);
	RET(0);
}

// PBHGetFInfoSync: a file's information (an HFileParam, laid out as the file case of a CInfoPBRec)
static void sh_PBHGetFInfoSync(PPC *c)
{
	uint32_t pb = A(0);
	if ((int16_t)LD16(pb + 28) > 0) {
		// by index: the index-th file of the directory (folders not counted)
		uint32_t namep = LD32(pb + 18);
		NSString *d = resolve((int16_t)LD16(pb + 22), (int32_t)LD32(pb + 48), NULL, 0);
		int want = (int16_t)LD16(pb + 28), k = 0;
		NSString *found = nil;
		for (NSString *e in d ? listing(d) : @[]) {
			BOOL isdir;
			if (exists([d stringByAppendingPathComponent:e], &isdir) && !isdir && ++k == want) {
				found = e;
				break;
			}
		}
		if (!found) {
			pb_done(c, pb, -43);
			return;
		}
		if (!namep) {
			pb_done(c, pb, -43);
			return;
		}
		ns_pstr(mac_name(found), namep);
		ST16(pb + 28, 0);
		sh_PBGetCatInfoSync(c);
		ST16(pb + 28, (uint16_t)want);
		return;
	}
	ST16(pb + 28, 0);
	sh_PBGetCatInfoSync(c);
	if ((int16_t)LD16(pb + 16) == 0 && (LD8(pb + 30) & 0x10))
		pb_done(c, pb, -43);   // a folder, not a file
}

static void sh_PBSetCatInfoSync(PPC *c)
{
	uint32_t pb = A(0);
	uint32_t namep = LD32(pb + 18);
	NSString *path = resolve((int16_t)LD16(pb + 22), (int32_t)LD32(pb + 48), namep ? G(namep + 1) : NULL, namep ? LD8(namep) : 0);
	BOOL d;
	if (path && exists(path, &d) && !d)
		fs_set_type(path.fileSystemRepresentation, LD32(pb + 32), LD32(pb + 36));
	ST16(pb + 16, 0);
	RET(0);
}

// HVolumeParam / XVolumeParam: ioResult 16, ioNamePtr 18, ioVRefNum 22, ioVolIndex 28, ioVCrDate 30,
// ioVLsMod 34, ioVAtrb 38, ioVNmFls 40, ioVNmAlBlks 46, ioVAlBlkSiz 48, ioVClpSiz 52, ioVFrBlk 62,
// ioVSigWord 64, ioVDRefNum 68, ioVFilCnt 82, ioVDirCnt 86; XVolumeParam adds ioVTotalBytes 122 and
// ioVFreeBytes 130. One large volume with room to spare.
static void sh_PBHGetVInfoSync(PPC *c)
{
	uint32_t pb = A(0);
	if (LD32(pb + 18))
		c2p("Macintosh HD", LD32(pb + 18));
	ST16(pb + 22, VREF);
	ST32(pb + 30, mac_date(0));      // ioVCrDate
	ST32(pb + 34, mac_date(time(NULL)));
	ST16(pb + 38, 0);                // ioVAtrb: not locked
	ST16(pb + 40, 1000);             // ioVNmFls
	ST16(pb + 46, 0xfffe);           // ioVNmAlBlks
	ST32(pb + 48, 32768);            // ioVAlBlkSiz
	ST32(pb + 52, 32768);            // ioVClpSiz
	ST16(pb + 62, 0xfff0);           // ioVFrBlk
	ST16(pb + 64, 0x482b);           // ioVSigWord: 'H+'
	ST16(pb + 68, VREF);             // ioVDRefNum
	ST32(pb + 82, 1000);             // ioVFilCnt
	ST32(pb + 86, 100);              // ioVDirCnt
	ST16(pb + 16, 0);
	RET(0);
}

static void sh_PBXGetVolInfoSync(PPC *c)
{
	uint32_t pb = A(0);   // (before the call below sets r3, the result)
	sh_PBHGetVInfoSync(c);
	ST64(pb + 122, 1ull << 40);   // ioVTotalBytes
	ST64(pb + 130, 1ull << 39);   // ioVFreeBytes
	RET(0);
}

static void sh_FlushVol(PPC *c) { RET(0); }

NSString *fs_folder_path(uint32_t type)
{
	// a test run (PPC_HOME) keeps preferences, documents and temporary files in a home of its own
	const char *th = getenv("PPC_HOME");
	NSString *home = th ? @(th) : NSHomeDirectory(), *p;
	switch (type) {
	case 'pref': p = [home stringByAppendingPathComponent:@"Library/Preferences"]; break;
	case 'temp': case 'tmp ': p = th ? [home stringByAppendingPathComponent:@"tmp"] : NSTemporaryDirectory(); break;
	case 'desk': p = [home stringByAppendingPathComponent:@"Desktop"]; break;
	case 'docs': p = [home stringByAppendingPathComponent:@"Documents"]; break;
	case 'asup': p = [home stringByAppendingPathComponent:@"Library/Application Support"]; break;
	case 'trsh': p = [home stringByAppendingPathComponent:@".Trash"]; break;
	case 'apps': p = @"/Applications"; break;
	case 'macs': p = @"/System"; break;
	case 'font': p = [home stringByAppendingPathComponent:@"Library/Fonts"]; break;
	default: p = [home stringByAppendingPathComponent:@"Library/Application Support"]; break;
	}
	return p;
}

static void sh_FindFolder(PPC *c)
{
	// FindFolder(vRefNum, folderType, createFolder, short *foundVRefNum, long *foundDirID)
	NSString *p = fs_folder_path(A(1));
	BOOL d;
	if (!exists(p, &d)) {
		if (A(2) & 0xff)
			[NSFileManager.defaultManager createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
		else {
			RET(-43);
			return;
		}
	}
	ST16(A(3), VREF);
	ST32(A(4), dir_id(p));
	RET(0);
}

static void sh_NewAlias(PPC *c)
{
	// NewAlias(fromFile, target, AliasHandle *): the path, enough for the guest to keep around
	char p[1024];
	const char *path = fsspec_path(A(1), p, sizeof p);
	uint32_t n = path ? (uint32_t)strlen(path) : 0;
	uint32_t h = NewHandleClearG(8 + n);
	ST32(HP(h), 0);
	ST16(HP(h) + 4, 8 + n);
	if (n)
		memcpy(G(HP(h) + 8), path, n);
	ST32(A(2), h);
	RET(0);
}

// ResolveAlias(fromFile, alias, FSSpec *target, Boolean *wasChanged): the path NewAlias kept
static void sh_ResolveAlias(PPC *c)
{
	uint32_t h = A(1);
	if (!h || !HP(h) || HSize(h) < 8) {
		RET(-35);
		return;
	}
	uint32_t n = HSize(h) - 8;
	char p[1024];
	if (n >= sizeof p)
		n = sizeof p - 1;
	memcpy(p, G(HP(h) + 8), n);
	p[n] = 0;
	if (A(3))
		ST8(A(3), 0);
	if (!n) {
		RET(-35);
		return;
	}
	write_spec(A(2), @(p));
	RET(exists(@(p), NULL) ? 0 : -43);
}

// GetAliasInfo(alias, index, Str63): 0 the target's name, 1.. its folders upward, -1 the volume
static void sh_GetAliasInfo(PPC *c)
{
	uint32_t h = A(0), out = A(2);
	ST8(out, 0);
	if (!h || !HP(h) || HSize(h) <= 8) {
		RET(-35);
		return;
	}
	NSString *p = [[NSString alloc] initWithBytes:G(HP(h) + 8) length:HSize(h) - 8 encoding:NSUTF8StringEncoding];
	int idx = (int16_t)A(1);
	NSString *r = @"";
	if (idx == -1)
		r = @"Macintosh HD";
	else if (idx >= 0) {
		NSArray *parts = p.pathComponents;
		NSInteger k = (NSInteger)parts.count - 1 - idx;
		if (k >= 1)
			r = mac_name(parts[k]);
	}
	ns_pstr(r.length > 63 ? [r substringToIndex:63] : r, out);
	RET(0);
}


// ---- asynchronous calls: done at once, then the completion routine (ioCompletion 12) ----------

static void pb_async(PPC *c, Shim sync)
{
	uint32_t pb = A(0);
	sync(c);
	uint32_t r = c->r[3], done = LD32(pb + 12);
	if (done)
		ppc_cb1(done, pb);
	c->r[3] = r;
}
static void sh_PBReadAsync(PPC *c) { pb_async(c, sh_PBReadSync); }
static void sh_PBWriteAsync(PPC *c) { pb_async(c, sh_PBWriteSync); }
static void sh_PBGetEOFAsync(PPC *c) { pb_async(c, sh_PBGetEOFSync); }
static void sh_PBSetEOFAsync(PPC *c) { pb_async(c, sh_PBSetEOFSync); }
static void sh_PBSetFPosAsync(PPC *c) { pb_async(c, sh_PBSetFPosSync); }

// FSForkIOParam: ioResult 16, forkRefNum 24, buffer 32, requestCount 36, actualCount 40,
// positionMode 44, positionOffset 46 (SInt64)
static int fpb_fd(PPC *c, uint32_t pb)
{
	int fd = fork_fd((int16_t)LD16(pb + 24));
	if (fd < 0)
		pb_result(c, pb, -51);
	return fd;
}
static void sh_PBReadForkSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = fpb_fd(c, pb), err;
	if (fd < 0)
		return;
	ST32(pb + 40, 0);
	off_t to = fork_seek(fd, (int16_t)LD16(pb + 44), (int64_t)LD64(pb + 46), &err);
	if (err)
		return pb_result(c, pb, err);
	lseek(fd, to, SEEK_SET);
	uint32_t want = LD32(pb + 36);
	ssize_t got = want ? read(fd, G(LD32(pb + 32)), want) : 0;
	if (got < 0)
		got = 0;
	ST32(pb + 40, (uint32_t)got);
	ST64(pb + 46, lseek(fd, 0, SEEK_CUR));
	pb_result(c, pb, (uint32_t)got < want ? -39 : 0);
}
static void sh_PBWriteForkSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = fpb_fd(c, pb), err;
	if (fd < 0)
		return;
	ST32(pb + 40, 0);
	off_t to = fork_seek(fd, (int16_t)LD16(pb + 44), (int64_t)LD64(pb + 46), &err);
	if (err)
		return pb_result(c, pb, err);
	lseek(fd, to, SEEK_SET);
	uint32_t want = LD32(pb + 36);
	ssize_t put = want ? write(fd, G(LD32(pb + 32)), want) : 0;
	ST32(pb + 40, put < 0 ? 0 : (uint32_t)put);
	ST64(pb + 46, lseek(fd, 0, SEEK_CUR));
	pb_result(c, pb, put < 0 ? -61 : 0);
}
static void sh_PBSetForkPositionSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = fpb_fd(c, pb), err;
	if (fd < 0)
		return;
	off_t to = fork_seek(fd, (int16_t)LD16(pb + 44), (int64_t)LD64(pb + 46), &err);
	if (!err) {
		struct stat st;
		fstat(fd, &st);
		if (to > st.st_size) {
			to = st.st_size;
			err = -39;
		}
		lseek(fd, to, SEEK_SET);
	}
	pb_result(c, pb, err);
}
static void sh_PBGetForkSizeSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = fpb_fd(c, pb);
	struct stat st;
	if (fd < 0)
		return;
	fstat(fd, &st);
	ST64(pb + 46, st.st_size);
	pb_result(c, pb, 0);
}
static void sh_PBSetForkSizeSync(PPC *c)
{
	uint32_t pb = A(0);
	int fd = fpb_fd(c, pb), err;
	if (fd < 0)
		return;
	off_t to = fork_seek(fd, (int16_t)LD16(pb + 44), (int64_t)LD64(pb + 46), &err);
	pb_result(c, pb, err ? err : ftruncate(fd, to) ? -34 : 0);
}
static void sh_PBReadForkAsync(PPC *c) { pb_async(c, sh_PBReadForkSync); }
static void sh_PBWriteForkAsync(PPC *c) { pb_async(c, sh_PBWriteForkSync); }
static void sh_PBSetForkPositionAsync(PPC *c) { pb_async(c, sh_PBSetForkPositionSync); }
static void sh_PBGetForkSizeAsync(PPC *c) { pb_async(c, sh_PBGetForkSizeSync); }
static void sh_PBSetForkSizeAsync(PPC *c) { pb_async(c, sh_PBSetForkSizeSync); }

// Allocate / AllocContig(refNum, long *count): space is never short
static void sh_Allocate(PPC *c) { RET(fork_fd((int16_t)A(0)) >= 0 ? 0 : -51); }

// HGetVol(volName, short *vRefNum, long *dirID): the default directory (the application's)
static void sh_HGetVol(PPC *c)
{
	if (A(0))
		ST8(A(0), 0);
	if (A(1))
		ST16(A(1), (uint16_t)VREF);
	if (A(2))
		ST32(A(2), dir_id(@(default_dir)));
	RET(0);
}
// HCreate(vRefNum, dirID, fileName, creator, fileType)
static void sh_HCreate(PPC *c)
{
	char p[1024];
	if (!fs_path3((int16_t)A(0), (int32_t)A(1), A(2), p, sizeof p))
		return RET(-120);
	if (exists(@(p), NULL))
		return RET(-48);
	int fd = open(p, O_CREAT | O_WRONLY | O_EXCL, 0644);
	if (fd < 0)
		return RET(-120);
	close(fd);
	fs_set_type(p, A(4), A(3));
	RET(0);
}
// HOpen(vRefNum, dirID, fileName, permission, short *refNum)
static void sh_HOpen(PPC *c)
{
	char p[1024];
	BOOL d;
	if (!fs_path3((int16_t)A(0), (int32_t)A(1), A(2), p, sizeof p) || !exists(@(p), &d) || d)
		return RET(-43);
	int16_t ref = fork_open(p, (int8_t)A(3));
	if (!ref)
		return RET(-54);
	ST16(A(4), ref);
	RET(0);
}
// PBHSetFInfoSync: ioFlFndrInfo at 32 (fdType, fdCreator)
static void sh_PBHSetFInfoSync(PPC *c)
{
	NSString *p = hpb_path(A(0));
	if (!p || !exists(p, NULL))
		return pb_done(c, A(0), -43);
	fs_set_type(p.fileSystemRepresentation, LD32(A(0) + 32), LD32(A(0) + 36));
	pb_done(c, A(0), 0);
}
// ResolveAliasFile(FSSpec *, resolveChains, Boolean *targetIsFolder, Boolean *wasAliased): no aliases
static void sh_ResolveAliasFile(PPC *c)
{
	char p[1024];
	BOOL d = NO;
	if (A(3))
		ST8(A(3), 0);
	if (!fsspec_path(A(0), p, sizeof p) || !exists(@(p), &d))
		return RET(-43);
	if (A(2))
		ST8(A(2), d);
	RET(0);
}
// FSPathMakeRef(const UInt8 *path, FSRef *, Boolean *isDirectory)
static void sh_FSPathMakeRef(PPC *c)
{
	BOOL d;
	NSString *p = @((const char *)G(A(0)));
	if (!exists(p, &d))
		return RET(-43);
	write_ref(A(1), p);
	if (A(2))
		ST8(A(2), d);
	RET(0);
}
// FSRefMakePath(ref, UInt8 *path, maxPathSize)
static void sh_FSRefMakePath(PPC *c)
{
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p))
		return RET(-35);
	if (strlen(p) + 1 > A(2))
		return RET(-2110);
	strcpy((char *)G(A(1)), p);
	RET(0);
}


static void write_ref(uint32_t ref, NSString *p);

// PBHOpenDenySync / PBHOpenRFDenySync: ioDenyModes (26) in place of ioPermssn; its low bits are the permission
static void pb_open_deny(PPC *c, int rsrc)
{
	uint32_t pb = A(0);
	uint8_t save = LD8(pb + 27);
	ST8(pb + 27, save & 3);
	pb_open(c, rsrc);
	ST8(pb + 27, save);
}
static void sh_PBHOpenDenySync(PPC *c) { pb_open_deny(c, 0); }
static void sh_PBHOpenRFDenySync(PPC *c) { pb_open_deny(c, 1); }

// PBHCopyFileSync: source ioVRefNum 22, ioDirID 48, ioNamePtr 18; destination ioDstVRefNum 24, ioNewDirID 36,
// ioNewName 28 (the folder, when not nil), ioCopyName 32 (a new name, when not nil)
static void sh_PBHCopyFileSync(PPC *c)
{
	uint32_t pb = A(0);
	NSString *src = hpb_path(pb);
	uint32_t nn = LD32(pb + 28), cn = LD32(pb + 32);
	NSString *dir = resolve((int16_t)LD16(pb + 24), (int32_t)LD32(pb + 36), nn ? G(nn + 1) : NULL, nn ? LD8(nn) : 0);
	if (!src || !dir) {
		ST16(pb + 16, (uint16_t)-43);
		return RET((uint32_t)-43);
	}
	NSString *name = cn ? pstr_ns(cn) : src.lastPathComponent;
	NSString *to = [dir stringByAppendingPathComponent:name];
	int err = 0;
	if ([NSFileManager.defaultManager fileExistsAtPath:to])
		err = -48;   // dupFNErr
	else if (![NSFileManager.defaultManager copyItemAtPath:src toPath:to error:NULL])
		err = -36;
	if (ppc_verbose)
		ppc_log("fs: copy %s -> %s: %d", src.fileSystemRepresentation, to.fileSystemRepresentation, err);
	ST16(pb + 16, (uint16_t)err);
	RET((uint32_t)(int32_t)err);
}

// file locks: nothing to do
static void sh_PBHSetFLockSync(PPC *c) { ST16(A(0) + 16, 0); RET(0); }
static void sh_PBHRstFLockSync(PPC *c) { ST16(A(0) + 16, 0); RET(0); }

// the Desktop database: Finder comments are not kept
static void sh_PBDTGetPath(PPC *c) { ST16(A(0) + 24, 0x7ff0); ST16(A(0) + 16, 0); RET(0); }   // ioDTRefNum
static void sh_PBDTOpenInform(PPC *c) { ST16(A(0) + 24, 0x7ff0); ST16(A(0) + 16, 0); RET(0); }
static void sh_PBDTGetCommentSync(PPC *c) { ST32(A(0) + 36, 0); ST16(A(0) + 16, (uint16_t)-5012); RET((uint32_t)-5012); }   // afpItemNotFound
static void sh_PBDTSetCommentSync(PPC *c) { ST16(A(0) + 16, 0); RET(0); }

// volumes: no mounting or ejecting
static void sh_PBVolumeMount(PPC *c) { RET((uint32_t)-50); }
static void sh_PBUnmountVol(PPC *c) { ST16(A(0) + 16, (uint16_t)-47); RET((uint32_t)-47); }   // fBsyErr: the one volume stays

// FSResolveAliasFileWithMountFlags(FSRef *, Boolean resolveAliasChains, Boolean *targetIsFolder, Boolean *wasAliased, flags):
// symbolic links and Finder aliases, followed
static void sh_FSResolveAliasFileWithMountFlags(PPC *c)
{
	char p[1024];
	if (!fsref_path(A(0), p, sizeof p))
		return RET((uint32_t)-43);
	NSURL *u = [NSURL fileURLWithPath:@(p)];
	NSNumber *alias = nil;
	[u getResourceValue:&alias forKey:NSURLIsAliasFileKey error:NULL];
	NSURL *t = alias.boolValue ? [NSURL URLByResolvingAliasFileAtURL:u options:NSURLBookmarkResolutionWithoutUI error:NULL] : nil;
	BOOL dir = NO;
	[NSFileManager.defaultManager fileExistsAtPath:(t ?: u).path isDirectory:&dir];
	if (A(2))
		ST8(A(2), dir);
	if (A(3))
		ST8(A(3), t != nil);
	if (t)
		write_ref(A(0), t.path);
	RET(0);
}

static const ShimDef fileshims[] = {
	S(FSMakeFSSpec), S(FSpMakeFSRef), S(FSMakeFSRefUnicode), S(FSCreateFileUnicode), S(FSDeleteObject),
	S(FSGetDataForkName), S(FSpOpenDF), S(FSRead), S(FSWrite), S(FSClose), S(FSCloseFork), S(GetEOF), S(SetEOF),
	S(GetFPos), S(SetFPos), S(FSpCreate), S(FSpDelete), S(FSpRename), S(FSpSetFLock), S(FSpRstFLock), S(PBHCreateSync), S(PBHDeleteSync), S(FSGetCatalogInfo), S(FSpDirCreate), S(FSpGetFInfo), S(FSpSetFInfo),
	S(FSpExchangeFiles), S(PBGetCatInfoSync), S(PBSetCatInfoSync), S(PBHGetVInfoSync), S(PBXGetVolInfoSync),
	S(FlushVol), S(FindFolder), S(NewAlias), S(ResolveAlias), S(GetAliasInfo), S(HDelete), S(PBHGetFInfoSync), S(FSOpenFork), S(FSReadFork), S(FSWriteFork), S(ParseAIFFHeader), S(SetupAIFFHeader),
	S(FSSetForkPosition), S(FSGetForkPosition), S(FSGetForkSize), S(FSSetForkSize), S(FSFlushFork), S(FSGetForkCBInfo),
	S(PBHOpenDFSync), S(PBHOpenDenySync), S(PBHOpenRFDenySync), S(PBHCopyFileSync), S(PBHSetFLockSync), S(PBHRstFLockSync),
	S(PBDTGetPath), S(PBDTOpenInform), S(PBDTGetCommentSync), S(PBDTSetCommentSync), S(PBVolumeMount), S(PBUnmountVol),
	S(FSResolveAliasFileWithMountFlags), {"PBHOpenSync", sh_PBHOpenDFSync}, S(PBHOpenRFSync), S(PBCloseSync), S(PBGetFCBInfoSync), S(PBGetEOFSync), S(PBSetEOFSync), S(PBGetFPosSync), S(PBSetFPosSync), S(PBReadSync), S(PBWriteSync),
	S(PBReadAsync), S(PBWriteAsync), S(PBGetEOFAsync), S(PBSetEOFAsync), S(PBSetFPosAsync), S(PBReadForkSync),
	S(PBWriteForkSync), S(PBSetForkPositionSync), S(PBGetForkSizeSync), S(PBSetForkSizeSync), S(PBReadForkAsync),
	S(PBWriteForkAsync), S(PBSetForkPositionAsync), S(PBGetForkSizeAsync), S(PBSetForkSizeAsync), S(Allocate),
	{"AllocContig", sh_Allocate}, S(HGetVol), S(HCreate), S(HOpen), S(PBHSetFInfoSync), S(ResolveAliasFile),
	S(FSPathMakeRef), S(FSRefMakePath),
};
REGISTER(fileshims)
