// HID Utilities (the game's " Data/HID.bundle", a Mach-O library) on the host.
// The game looks its functions up by name; each is a host procedure.
// No devices yet: the game plays from the keyboard (GetKeys).
#import <Foundation/Foundation.h>
#include "ppcrt.h"

static void h_zero(PPC *c) { RET(0); }
static void h_void(PPC *c) { (void)c; }
// HIDGetTypeName(type, char *) / HIDGetUsageName(page, usage, char *)
static void h_type_name(PPC *c) { if (A(1)) ST8(A(1), 0); }
static void h_usage_name(PPC *c) { if (A(2)) ST8(A(2), 0); }
// HIDCalibrateValue / HIDScaleValue (value, element): the value as it is
static void h_value(PPC *c) { RET(A(0)); }

static const struct { const char *name; Shim fn; } hid_fns[] = {
	{"HIDBuildDeviceList", h_zero}, {"HIDReleaseDeviceList", h_void}, {"HIDHaveDeviceList", h_zero},
	{"HIDCountDevices", h_zero}, {"HIDCountDeviceElements", h_zero}, {"HIDGetFirstDevice", h_zero},
	{"HIDGetNextDevice", h_zero}, {"HIDGetFirstDeviceElement", h_zero}, {"HIDGetNextDeviceElement", h_zero},
	{"HIDGetPreviousDeviceElement", h_zero}, {"HIDGetTypeName", h_type_name}, {"HIDGetUsageName", h_usage_name},
	{"HIDQueueElement", h_zero}, {"HIDQueueDevice", h_zero}, {"HIDDequeueElement", h_zero},
	{"HIDDequeueDevice", h_zero}, {"HIDGetEvent", h_zero}, {"HIDGetElementValue", h_zero},
	{"HIDCalibrateValue", h_value}, {"HIDScaleValue", h_value}, {"HIDConfigureAction", h_zero},
	{"HIDSaveElementConfig", h_zero}, {"HIDRestoreElementConfig", h_zero},
};

uint32_t hid_function(NSString *name)
{
	for (size_t i = 0; i < sizeof hid_fns / sizeof *hid_fns; i++)
		if ([name isEqualToString:@(hid_fns[i].name)])
			return ppc_host_tvec(hid_fns[i].fn);
	return 0;
}
