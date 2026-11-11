// Entry: an AppKit application whose main thread runs the translated program.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include "ppcrt.h"

// the application finds its data next to itself: in the
// bundle's Resources folder, beside the resource fork

void ppc_start(const char *rsrc_path);
void qd_use_display(CGDirectDisplayID d);

// The private CGVirtualDisplay classes: a display of its own for test runs, so that nothing opens on the user's screen
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)w height:(NSUInteger)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property (retain) NSArray *modes;
@property unsigned int hiDPI;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property (retain) dispatch_queue_t queue;
@property (retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property (readonly) unsigned int displayID;
@end

static void virtual_display(void)
{
	Class cd = NSClassFromString(@"CGVirtualDisplayDescriptor"), cm = NSClassFromString(@"CGVirtualDisplayMode"),
	      cs = NSClassFromString(@"CGVirtualDisplaySettings"), cv = NSClassFromString(@"CGVirtualDisplay");
	if (!cd || !cm || !cs || !cv) {
		fprintf(stderr, "no virtual displays here: windows open on the main display\n");
		return;
	}
	CGVirtualDisplayDescriptor *d = [cd new];
	d.queue = dispatch_get_main_queue();
	d.name = @"PPC test";
	d.maxPixelsWide = 1600;
	d.maxPixelsHigh = 1000;
	d.sizeInMillimeters = CGSizeMake(423, 264);
	d.vendorID = 0x4141;
	d.productID = 0x5757;
	d.serialNum = (unsigned int)getpid();   // each launch is its own display, whatever the last one is still tearing down
	CGVirtualDisplay *v = [[cv alloc] initWithDescriptor:d];
	CGVirtualDisplaySettings *s = [cs new];
	s.hiDPI = 0;
	s.modes = @[ [[cm alloc] initWithWidth:1280 height:800 refreshRate:60] ];
	if (!v || ![v applySettings:s]) {
		fprintf(stderr, "could not make a virtual display: windows open on the main display\n");
		return;
	}
	CGDirectDisplayID id = v.displayID;
	// the system settles the display's mode and place after a moment: use it once its bounds hold still
	CGRect last = CGRectZero;
	int steady = 0;
	for (int i = 0; i < 300; i++) {
		CGRect cur = CGDisplayBounds(id);
		if (CGDisplayIsActive(id) && cur.size.width >= 1024 && CGRectEqualToRect(cur, last))
			steady++;
		else
			steady = 0;
		last = cur;
		if (steady >= 20) {   // a full second
			// a place of its own, right of the main display, so that no rearrangement puts it over the user's
			CGRect main = CGDisplayBounds(CGMainDisplayID());
			if ((int)cur.origin.x != (int)main.size.width || (int)cur.origin.y != 0) {
				CGDisplayConfigRef cfg;
				if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess) {
					CGConfigureDisplayOrigin(cfg, id, (int32_t)main.size.width, 0);
					CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
				}
				steady = 0;
				continue;
			}
			qd_use_display(id);
			objc_setAssociatedObject(NSApp, "vdisplay", v, OBJC_ASSOCIATION_RETAIN);   // it lives as long as the app
			return;
		}
		[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
	}
	fprintf(stderr, "the virtual display did not appear: windows open on the main display\n");
}

int main(int argc, char **argv)
{
	(void)argc;
	(void)argv;
	@autoreleasepool {
		[NSApplication sharedApplication];
		// test runs: on a display of their own (PPC_VDISPLAY), or in invisible windows on the user's (PPC_HIDDEN)
		[NSApp setActivationPolicy:getenv("PPC_VDISPLAY") || getenv("PPC_HIDDEN") ? NSApplicationActivationPolicyAccessory
			: NSApplicationActivationPolicyRegular];
		if (getenv("PPC_VDISPLAY"))
			virtual_display();
		[NSApp finishLaunching];
		{   // a screen of a fixed size for the guest
			extern int qd_fixed_w, qd_fixed_h, qd_fullscreen;
			NSString *sz = getenv("PPC_SCREEN") ? @(getenv("PPC_SCREEN")) : NSBundle.mainBundle.infoDictionary[@"PPCScreenSize"];
			if (sz && sscanf(sz.UTF8String, "%dx%d", &qd_fixed_w, &qd_fixed_h) == 2 && qd_fixed_w > 0 && qd_fixed_h > 0)
				qd_fullscreen = !getenv("PPC_WINDOWED") && !getenv("PPC_HIDDEN");
			else
				qd_fixed_w = qd_fixed_h = 0;
		}
		NSString *r = getenv("PPC_RSRC") ? @(getenv("PPC_RSRC"))
			: [[NSBundle mainBundle] pathForResource:@"Application" ofType:@"rsrc"];
		if (!r) {
			fprintf(stderr, "no Application.rsrc in the bundle\n");
			return 1;
		}
		snprintf(ppc_app_dir, sizeof ppc_app_dir, "%s", r.stringByDeletingLastPathComponent.fileSystemRepresentation);
		ppc_start(r.fileSystemRepresentation);
	}
	return 0;
}
