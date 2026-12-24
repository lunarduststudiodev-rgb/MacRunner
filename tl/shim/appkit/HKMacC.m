/* Henge's AppKit, the Mac-only C calls a Mac app makes outside AppKit: Carbon and ApplicationServices (HIToolbox
   events and text input sources, accessibility, printing), CoreGraphics's displays, windows and events (one virtual
   display, the presenter's), CoreVideo's display link (a real 60 Hz timer thread), the keychain and authorization,
   LaunchServices and Apple events, SystemConfiguration, and a few others. Calls that would hand back something the
   system does not have here fail the way the real ones do when refused, clearing their out-parameters.

   Each function keeps the real prototype (read from the macOS SDK) but is defined under an hk_ name carrying the
   real symbol as an asm label: on the Mac, Foundation already declares most of these with the SDK's own types, and
   on iOS many are declared unavailable. Types here are this file's own, ABI-identical to the SDK's. */
#import "HKShim.h"
#import <CoreText/CoreText.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <TargetConditionals.h>
#include "HKMetallib.h"
#include "../../loader/tl_loader.h"
#if TARGET_OS_IPHONE
#include <os/proc.h>
#include <stdio.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
static void hk_install_mac_metal_compat(void);
#endif
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Frames presented by guest apps (Metal drawables and OpenGL flushes); read by the in-app FPS overlay. */
static _Atomic uint64_t g_hk_frame_count;
void henge_tl_frame_tick(void) { atomic_fetch_add_explicit(&g_hk_frame_count, 1, memory_order_relaxed); }
uint64_t henge_tl_frame_count(void) { return atomic_load_explicit(&g_hk_frame_count, memory_order_relaxed); }

#define HK_FN(ret, name, args) \
    ret hk_##name args __asm__("_" #name); \
    ret hk_##name args
#define HK_CFSTRING(name, value) const CFStringRef hk_##name __asm__("_" #name) = CFSTR(value)
#define HK_NSSTRING(name, value) NSString *const hk_##name __asm__("_" #name) = @value

typedef int32_t HKCGError;
typedef int32_t HKAXError;
enum {
    kHKCGErrorFailure = 1000, kHKAXErrorFailure = -25200, kHKEventNotHandled = -9874, kHKEventParameterNotFound = -9870,
    kHKEventLoopTimedOut = -9875, kHKEventHotKeyInvalid = -9879, kHKProcNotFound = -600, kHKPMNotImplemented = -30873,
    kHKErrSecUnimplemented = -4, kHKErrSecItemNotFound = -25300, kHKErrSecNoTrustSettings = -25263,
    kHKErrAuthorizationDenied = -60005, kHKErrAEEventNotHandled = -1708, kHKLSUnknownErr = -10810,
};
static const OSStatus kHKUnsupportedOperation = 'unop'; /* CoreAudio's and CoreMediaIO's */

/* ================================================================ HIToolbox: events, hot keys, text input sources */

typedef struct {
    uint32_t eventClass, eventKind;
} HKEventTypeSpec;
typedef struct {
    uint32_t signature, id;
} HKEventHotKeyID;
typedef OSStatus (*HKEventHandlerUPP)(void *callRef, void *event, void *userData);

static int g_event_target;

HK_FN(void *, GetApplicationEventTarget, (void)) { return &g_event_target; }
HK_FN(OSStatus, InstallEventHandler, (void *target, HKEventHandlerUPP handler, unsigned long ntypes, const HKEventTypeSpec *types,
                                      void *userData, void **outRef)) {
    if (outRef) *outRef = NULL;
    return kHKEventNotHandled;
}
HK_FN(OSStatus, RemoveEventHandler, (void *handler)) { return 0; }
HK_FN(OSStatus, CallNextEventHandler, (void *callRef, void *event)) { return kHKEventNotHandled; }
HK_FN(uint32_t, GetEventKind, (void *event)) { return 0; }
HK_FN(OSStatus, GetEventParameter, (void *event, uint32_t name, uint32_t desiredType, uint32_t *actualType,
                                    unsigned long bufferSize, unsigned long *actualSize, void *data)) {
    if (actualType) *actualType = 0;
    if (actualSize) *actualSize = 0;
    return kHKEventParameterNotFound;
}
HK_FN(OSStatus, ReceiveNextEvent, (unsigned long ntypes, const HKEventTypeSpec *types, double timeout, Boolean pull, void **outEvent)) {
    if (outEvent) *outEvent = NULL;
    return kHKEventLoopTimedOut;
}
HK_FN(void, ReleaseEvent, (void *event)) {}
HK_FN(OSStatus, AEProcessEvent, (void *event)) { return kHKErrAEEventNotHandled; }
HK_FN(OSStatus, RegisterEventHotKey, (uint32_t keyCode, uint32_t modifiers, HKEventHotKeyID hotKeyID, void *target,
                                      uint32_t options, void **outRef)) {
    if (outRef) *outRef = NULL;
    return kHKEventHotKeyInvalid;
}
HK_FN(OSStatus, UnregisterEventHotKey, (void *hotKey)) { return kHKEventHotKeyInvalid; }
HK_FN(OSStatus, EnableSecureEventInput, (void)) { return 0; }
HK_FN(OSStatus, DisableSecureEventInput, (void)) { return 0; }
HK_FN(uint32_t, GetCurrentKeyModifiers, (void)) { return 0; }
HK_FN(uint8_t, LMGetKbdType, (void)) { return 40; /* an ANSI keyboard */ }
HK_FN(uint8_t, LMGetKbdLast, (void)) { return 40; }
HK_FN(uint32_t, KBGetLayoutType, (int16_t keyboardType)) { return 'ANSI'; /* kKeyboardANSI */ }
HK_FN(OSStatus, TSMSetDocumentProperty, (void *doc, uint32_t tag, uint32_t size, void *data)) { return 0; }
HK_FN(OSStatus, TSMRemoveDocumentProperty, (void *doc, uint32_t tag)) { return 0; }

HK_CFSTRING(kTISPropertyInputSourceID, "TISPropertyInputSourceID");
HK_CFSTRING(kTISPropertyUnicodeKeyLayoutData, "TISPropertyUnicodeKeyLayoutData");

/* The one input source: the US keyboard layout, as a dictionary of its properties. */
static CFDictionaryRef us_keyboard(void) CF_RETURNS_RETAINED;
static CFDictionaryRef us_keyboard(void) {
    NSDictionary *d = @{
        (__bridge NSString *)hk_kTISPropertyInputSourceID : @"com.apple.keylayout.US",
        @"TISPropertyLocalizedName" : @"U.S.",
        @"TISPropertyInputSourceType" : @"TISTypeKeyboardLayout",
        @"TISPropertyInputSourceCategory" : @"TISCategoryKeyboardInputSource",
        @"TISPropertyInputSourceIsASCIICapable" : @YES,
        @"TISPropertyInputSourceIsEnabled" : @YES,
        @"TISPropertyInputSourceIsSelected" : @YES,
        @"TISPropertyInputSourceLanguages" : @[ @"en" ],
        /* a placeholder for the layout's 'uchr' data (UCKeyTranslate below knows the US layout without it); GLFW
           refuses to start without some */
        (__bridge NSString *)hk_kTISPropertyUnicodeKeyLayoutData : [NSData dataWithBytes:"uchr-us\0" length:8],
    };
    return CFBridgingRetain(d);
}
HK_FN(CFTypeRef, TISCopyCurrentKeyboardInputSource, (void)) { return us_keyboard(); }
HK_FN(CFTypeRef, TISCopyCurrentKeyboardLayoutInputSource, (void)) { return us_keyboard(); }
HK_FN(CFTypeRef, TISCopyCurrentASCIICapableKeyboardLayoutInputSource, (void)) { return us_keyboard(); }
HK_FN(CFArrayRef, TISCreateASCIICapableInputSourceList, (void)) {
    CFDictionaryRef s = us_keyboard();
    CFArrayRef a = CFArrayCreate(NULL, (const void **)&s, 1, &kCFTypeArrayCallBacks);
    CFRelease(s);
    return a;
}
HK_FN(void *, TISGetInputSourceProperty, (CFTypeRef source, CFStringRef key)) {
    if (!source || !key || CFGetTypeID(source) != CFDictionaryGetTypeID()) return NULL;
    return (void *)CFDictionaryGetValue((CFDictionaryRef)source, key);
}
/* The US layout's characters by Mac key code (ANSI positions), plain and with Shift. */
static const char kUSPlain[52] = "asdfhgzxcv\0bqweryt123465=97-80]ou[ip\0lj'k;\\,/nm.\t `";
static const char kUSShift[52] = "ASDFHGZXCV\0BQWERYT!@#$^%+(&_*)}OU{IP\0LJ\"K:|<?NM>\t ~";
HK_FN(OSStatus, UCKeyTranslate, (const void *layout, uint16_t keyCode, uint16_t action, uint32_t modifiers, uint32_t keyboardType,
                                 uint32_t options, uint32_t *deadKeyState, unsigned long maxLength, unsigned long *actualLength,
                                 UniChar *chars)) {
    /* modifiers: EventModifiers >> 8, where shift is 0x02 and caps lock 0x04 */
    if (deadKeyState) *deadKeyState = 0;
    unichar c = 0;
    if (keyCode < 51) c = (unsigned char)((modifiers & 0x02) ? kUSShift : kUSPlain)[keyCode];
    if (c && (modifiers & 0x04) && c >= 'a' && c <= 'z') c -= 32;
    if (keyCode == 36) c = '\r';
    if (keyCode == 51) c = 8;
    if (keyCode == 53) c = 27;
    if (actualLength) *actualLength = c && maxLength ? 1 : 0;
    if (c && maxLength && chars) chars[0] = c;
    return 0;
}

/* ================================================================ processes */

HK_FN(OSStatus, TransformProcessType, (const void *psn, uint32_t state)) { return 0; }
HK_FN(OSStatus, SetApplicationIsDaemon, (Boolean isDaemon)) { return 0; }
HK_FN(OSErr, GetProcessInformation, (const void *psn, void *info)) { return kHKProcNotFound; }
HK_FN(pid_t, responsibility_get_pid_responsible_for_pid, (pid_t pid)) { return pid; }
HK_FN(int, responsibility_spawnattrs_setdisclaim, (posix_spawnattr_t *attrs, bool disclaim)) { return 0; }

/* The program's JIT write toggle. On the Mac it is passed to libSystem's (anything else linked with this file may
   rely on it); on iOS there is nothing to toggle. */
HK_FN(void, pthread_jit_write_protect_np, (int enabled)) {
#if TARGET_OS_OSX
    static void (*real)(int);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/system/libsystem_pthread.dylib", RTLD_LAZY | RTLD_NOLOAD);
        if (h) real = (void (*)(int))dlsym(h, "pthread_jit_write_protect_np");
    });
    if (real) real(enabled);
#endif
}

/* ================================================================ accessibility (HIServices): no assistive client */

HK_FN(HKAXError, AXObserverCreateWithInfoCallback, (pid_t pid, void *callback, void **outObserver)) {
    if (outObserver) *outObserver = NULL;
    return kHKAXErrorFailure;
}
HK_FN(HKAXError, AXObserverAddNotification, (void *observer, void *element, CFStringRef notification, void *refcon)) {
    return kHKAXErrorFailure;
}
HK_FN(CFRunLoopSourceRef, AXObserverGetRunLoopSource, (void *observer)) { return NULL; }
HK_FN(void *, AXUIElementCreateApplication, (pid_t pid)) { return NULL; }
HK_FN(CFTypeID, AXUIElementGetTypeID, (void)) { return 0; /* _kCFRuntimeNotATypeID: matches nothing */ }
HK_FN(HKAXError, AXUIElementCopyAttributeNames, (void *element, CFArrayRef *names)) {
    if (names) *names = NULL;
    return kHKAXErrorFailure;
}
HK_FN(HKAXError, AXUIElementCopyActionNames, (void *element, CFArrayRef *names)) {
    if (names) *names = NULL;
    return kHKAXErrorFailure;
}
HK_FN(HKAXError, AXUIElementCopyParameterizedAttributeNames, (void *element, CFArrayRef *names)) {
    if (names) *names = NULL;
    return kHKAXErrorFailure;
}
HK_FN(HKAXError, AXUIElementCopyAttributeValue, (void *element, CFStringRef attribute, CFTypeRef *value)) {
    if (value) *value = NULL;
    return kHKAXErrorFailure;
}
HK_FN(HKAXError, AXUIElementCopyParameterizedAttributeValue, (void *element, CFStringRef attribute, CFTypeRef parameter,
                                                            CFTypeRef *result)) {
    if (result) *result = NULL;
    return kHKAXErrorFailure;
}
HK_FN(HKAXError, AXUIElementSetAttributeValue, (void *element, CFStringRef attribute, CFTypeRef value)) { return kHKAXErrorFailure; }
HK_FN(HKAXError, AXUIElementPerformAction, (void *element, CFStringRef action)) { return kHKAXErrorFailure; }

/* Text markers are opaque byte strings (CFData here) and marker ranges pairs of them (CFArray), so a program's own
   accessibility code that makes and reads them works. AXValues are CFData too: a 4-byte type, then the value. */
HK_FN(CFTypeRef, AXTextMarkerCreate, (CFAllocatorRef allocator, const UInt8 *bytes, CFIndex length)) {
    return CFDataCreate(allocator, bytes, length);
}
HK_FN(const UInt8 *, AXTextMarkerGetBytePtr, (CFTypeRef marker)) { return marker ? CFDataGetBytePtr((CFDataRef)marker) : NULL; }
HK_FN(CFIndex, AXTextMarkerGetLength, (CFTypeRef marker)) { return marker ? CFDataGetLength((CFDataRef)marker) : 0; }
HK_FN(CFTypeID, AXTextMarkerGetTypeID, (void)) { return CFDataGetTypeID(); }
HK_FN(CFTypeRef, AXTextMarkerRangeCreate, (CFAllocatorRef allocator, CFTypeRef start, CFTypeRef end)) {
    if (!start || !end) return NULL;
    const void *pair[2] = {start, end};
    return CFArrayCreate(allocator, pair, 2, &kCFTypeArrayCallBacks);
}
HK_FN(CFTypeRef, AXTextMarkerRangeCopyStartMarker, (CFTypeRef range)) {
    return range && CFArrayGetCount((CFArrayRef)range) == 2 ? CFRetain(CFArrayGetValueAtIndex((CFArrayRef)range, 0)) : NULL;
}
HK_FN(CFTypeRef, AXTextMarkerRangeCopyEndMarker, (CFTypeRef range)) {
    return range && CFArrayGetCount((CFArrayRef)range) == 2 ? CFRetain(CFArrayGetValueAtIndex((CFArrayRef)range, 1)) : NULL;
}
HK_FN(CFTypeID, AXTextMarkerRangeGetTypeID, (void)) { return CFArrayGetTypeID(); }

static size_t ax_value_size(uint32_t type) {
    switch (type) {
    case 1: return sizeof(CGPoint);
    case 2: return sizeof(CGSize);
    case 3: return sizeof(CGRect);
    case 4: return sizeof(CFRange);
    case 5: return sizeof(int32_t); /* AXError */
    default: return 0;
    }
}
HK_FN(CFTypeRef, AXValueCreate, (uint32_t type, const void *value)) {
    size_t n = ax_value_size(type);
    if (!n || !value) return NULL;
    CFMutableDataRef d = CFDataCreateMutable(NULL, 0);
    CFDataAppendBytes(d, (const UInt8 *)&type, sizeof type);
    CFDataAppendBytes(d, value, (CFIndex)n);
    return d;
}
HK_FN(uint32_t, AXValueGetType, (CFTypeRef value)) {
    uint32_t type = 0;
    if (value && CFGetTypeID(value) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)value) >= (CFIndex)sizeof type)
        memcpy(&type, CFDataGetBytePtr((CFDataRef)value), sizeof type);
    return ax_value_size(type) && CFDataGetLength((CFDataRef)value) == (CFIndex)(sizeof type + ax_value_size(type)) ? type : 0;
}
HK_FN(CFTypeID, AXValueGetTypeID, (void)) { return CFDataGetTypeID(); }
HK_FN(Boolean, AXValueGetValue, (CFTypeRef value, uint32_t type, void *out)) {
    if (!out || !type || hk_AXValueGetType(value) != type) return false;
    memcpy(out, CFDataGetBytePtr((CFDataRef)value) + sizeof type, ax_value_size(type));
    return true;
}
HK_FN(Boolean, UAZoomEnabled, (void)) { return false; }
HK_FN(OSStatus, UAZoomChangeFocus, (const CGRect *rect, const CGRect *highlight, uint32_t type)) { return 0; }

/* ================================================================ printing (PrintCore): no printers */

#define PM_OUT(p) \
    do { \
        if (p) *(p) = NULL; \
    } while (0)
HK_FN(OSStatus, PMRelease, (void *object)) { return 0; }
HK_FN(OSStatus, PMCopyPageFormat, (void *src, void *dst)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMCopyPrintSettings, (void *src, void *dst)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMCreatePageFormatWithPMPaper, (void **format, void *paper)) {
    PM_OUT(format);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMGetAdjustedPageRect, (void *format, void *rect)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMGetAdjustedPaperRect, (void *format, void *rect)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMGetOrientation, (void *format, uint16_t *orientation)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMGetPageFormatPaper, (void *format, void **paper)) {
    PM_OUT(paper);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPageFormatCreateDataRepresentation, (void *format, CFDataRef *data, uint32_t dataFormat)) {
    PM_OUT(data);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPageFormatCreateWithDataRepresentation, (CFDataRef data, void **format)) {
    PM_OUT(format);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPaperCreateCustom, (void *printer, CFStringRef paperID, CFStringRef name, double width, double height,
                                      const void *margins, void **paper)) {
    PM_OUT(paper);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPaperGetHeight, (void *paper, double *height)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMPaperGetWidth, (void *paper, double *width)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMPaperGetMargins, (void *paper, void *margins)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMPaperGetPPDPaperName, (void *paper, CFStringRef *name)) {
    PM_OUT(name);
    return kHKPMNotImplemented;
}
HK_FN(void *, PMPrinterCreateFromPrinterID, (CFStringRef printerID)) { return NULL; }
HK_FN(CFStringRef, PMPrinterGetID, (void *printer)) { return NULL; }
HK_FN(OSStatus, PMPrinterGetIndexedPrinterResolution, (void *printer, uint32_t index, void *resolution)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMPrinterGetPaperList, (void *printer, CFArrayRef *list)) {
    PM_OUT(list);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPrinterGetPrinterResolutionCount, (void *printer, uint32_t *count)) {
    if (count) *count = 0;
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPrinterSetOutputResolution, (void *printer, void *settings, const void *resolution)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMPrintSettingsCreateDataRepresentation, (void *settings, CFDataRef *data, uint32_t format)) {
    PM_OUT(data);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPrintSettingsCreateWithDataRepresentation, (CFDataRef data, void **settings)) {
    PM_OUT(settings);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMPrintSettingsSetJobName, (void *settings, CFStringRef name)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMPrintSettingsSetValue, (void *settings, CFStringRef key, CFTypeRef value, Boolean locked)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSessionBeginCGDocumentNoDialog, (void *session, void *settings, void *format)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSessionBeginPageNoDialog, (void *session, void *format, const void *frame)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSessionEndDocumentNoDialog, (void *session)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSessionEndPageNoDialog, (void *session)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSessionCopyDestinationFormat, (void *session, void *settings, CFStringRef *format)) {
    PM_OUT(format);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMSessionCopyDestinationLocation, (void *session, void *settings, CFURLRef *location)) {
    PM_OUT(location);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMSessionGetCGGraphicsContext, (void *session, CGContextRef *context)) {
    PM_OUT(context);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMSessionGetCurrentPrinter, (void *session, void **printer)) {
    PM_OUT(printer);
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMSessionGetDestinationType, (void *session, void *settings, uint16_t *type)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSessionSetCurrentPMPrinter, (void *session, void *printer)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSessionSetDestination, (void *session, void *settings, uint16_t type, CFStringRef format, CFURLRef location)) {
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMSessionValidatePageFormat, (void *session, void *format, Boolean *changed)) {
    if (changed) *changed = false;
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMSessionValidatePrintSettings, (void *session, void *settings, Boolean *changed)) {
    if (changed) *changed = false;
    return kHKPMNotImplemented;
}
HK_FN(OSStatus, PMSetCollate, (void *settings, Boolean collate)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSetCopies, (void *settings, uint32_t copies, Boolean lock)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSetDuplex, (void *settings, uint32_t duplex)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSetFirstPage, (void *settings, uint32_t first, Boolean lock)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSetLastPage, (void *settings, uint32_t last, Boolean lock)) { return kHKPMNotImplemented; }
HK_FN(OSStatus, PMSetOrientation, (void *format, uint16_t orientation, Boolean lock)) { return kHKPMNotImplemented; }
#undef PM_OUT

/* ================================================================ CoreGraphics: one display (the presenter's screen) */

static const uint32_t kMainDisplay = 1;

static CGSize screen_points(void) {
    const HKPresenter *p = hk_presenter();
    return p && p->screen_size.width > 0 && p->screen_size.height > 0 ? p->screen_size : CGSizeMake(1280, 800);
}

HK_FN(uint32_t, CGMainDisplayID, (void)) { return kMainDisplay; }
/* The one display's UUID, fixed (winit refuses a display without one); the reverse for the main display only. */
HK_FN(CFUUIDRef, CGDisplayCreateUUIDFromDisplayID, (uint32_t display)) {
    return display == kMainDisplay ? CFUUIDCreateFromString(NULL, CFSTR("6E05DE6A-8E1F-4C1E-9D3A-48454E474531")) : NULL;
}
HK_FN(uint32_t, CGDisplayGetDisplayIDFromUUID, (CFUUIDRef uuid)) { return uuid ? kMainDisplay : 0; }
/* The display's place and size: the presenter's screen, in points and in pixels. */
static CGSize hk_display_points(void) {
    const HKPresenter *p = hk_presenter();
    return p && p->screen_size.width > 0 ? p->screen_size : CGSizeMake(1280, 800);
}
static CGFloat hk_display_scale(void) {
    const HKPresenter *p = hk_presenter();
    return p && p->scale > 0 ? p->scale : 2;
}
HK_FN(CGRect, CGDisplayBounds, (uint32_t display)) {
    CGSize s = hk_display_points();
    return display == kMainDisplay ? CGRectMake(0, 0, s.width, s.height) : CGRectZero;
}
HK_FN(size_t, CGDisplayPixelsWide, (uint32_t display)) { return display == kMainDisplay ? (size_t)(hk_display_points().width * hk_display_scale()) : 0; }
HK_FN(size_t, CGDisplayPixelsHigh, (uint32_t display)) { return display == kMainDisplay ? (size_t)(hk_display_points().height * hk_display_scale()) : 0; }
static HKCGError one_display(uint32_t max, uint32_t *displays, uint32_t *count) {
    if (displays && max > 0) displays[0] = kMainDisplay;
    if (count) *count = displays ? (max > 0 ? 1 : 0) : 1;
    return 0;
}
HK_FN(HKCGError, CGGetActiveDisplayList, (uint32_t max, uint32_t *displays, uint32_t *count)) { return one_display(max, displays, count); }
HK_FN(HKCGError, CGGetOnlineDisplayList, (uint32_t max, uint32_t *displays, uint32_t *count)) { return one_display(max, displays, count); }
HK_FN(CGColorSpaceRef, CGDisplayCopyColorSpace, (uint32_t display)) { return CGColorSpaceCreateWithName(kCGColorSpaceSRGB); }
/* The display's IOKit service, and the info dictionary SDL builds from it for the display's name. SDL calls
   CFRelease on the dictionary unconditionally, so a missing IODisplayCreateInfoDictionary (NULL) crashed it. */
HK_FN(uint32_t, CGDisplayIOServicePort, (uint32_t display)) { return display == kMainDisplay ? 0x1001 : 0; }
HK_FN(CFDictionaryRef, IODisplayCreateInfoDictionary, (uint32_t service, uint32_t options)) {
    (void)options;
    if (service == 0) return NULL;
    NSDictionary *names = @{@"en" : @"MacRunner Display"};
    NSDictionary *info = @{
        @"DisplayProductName" : names,
        @"DisplayVendorID" : @(0x610),
        @"DisplayProductID" : @(1),
        @"DisplaySerialNumber" : @(1),
    };
    return CFBridgingRetain(info);
}
/* A display mode is a dictionary here; its getters answer for the one display whatever mode they are given. */
static double hk_display_refresh_rate(void) {
    NSInteger fps = [NSScreen mainScreen].maximumFramesPerSecond;
    return fps >= 30 ? (double)fps : 60.0;
}
static NSDictionary *hk_mode_dict(size_t w, size_t h, size_t pw, size_t ph, int32_t mid) {
    return @{@"Width" : @(w), @"Height" : @(h), @"PixelWidth" : @(pw), @"PixelHeight" : @(ph),
             @"RefreshRate" : @(hk_display_refresh_rate()), @"ID" : @(mid)};
}
static NSDictionary *hk_mode_as_dict(CFTypeRef mode) {
    id obj = mode ? (__bridge id)mode : nil;
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}
HK_FN(CFTypeRef, CGDisplayCopyDisplayMode, (uint32_t display)) {
    (void)display;
    CGSize s = screen_points();
    CGFloat sc = hk_display_scale();
    return CFBridgingRetain(hk_mode_dict((size_t)s.width, (size_t)s.height, (size_t)(s.width * sc), (size_t)(s.height * sc), 1));
}
HK_FN(size_t, CGDisplayModeGetWidth, (CFTypeRef mode)) {
    NSDictionary *d = hk_mode_as_dict(mode);
    return d ? [d[@"Width"] unsignedLongValue] : (size_t)screen_points().width;
}
HK_FN(size_t, CGDisplayModeGetHeight, (CFTypeRef mode)) {
    NSDictionary *d = hk_mode_as_dict(mode);
    return d ? [d[@"Height"] unsignedLongValue] : (size_t)screen_points().height;
}
HK_FN(double, CGDisplayModeGetRefreshRate, (CFTypeRef mode)) {
    NSDictionary *d = hk_mode_as_dict(mode);
    return d ? [d[@"RefreshRate"] doubleValue] : hk_display_refresh_rate();
}
HK_FN(void, CGDisplayModeRelease, (CFTypeRef mode)) {
    if (mode) CFRelease(mode);
}
HK_FN(CFTypeRef, CGDisplayModeRetain, (CFTypeRef mode)) { return mode ? CFRetain(mode) : NULL; }
HK_FN(size_t, CGDisplayModeGetPixelWidth, (CFTypeRef mode)) {
    NSDictionary *d = hk_mode_as_dict(mode);
    return d ? [d[@"PixelWidth"] unsignedLongValue] : (size_t)(screen_points().width * hk_display_scale());
}
HK_FN(size_t, CGDisplayModeGetPixelHeight, (CFTypeRef mode)) {
    NSDictionary *d = hk_mode_as_dict(mode);
    return d ? [d[@"PixelHeight"] unsignedLongValue] : (size_t)(screen_points().height * hk_display_scale());
}
HK_FN(int32_t, CGDisplayModeGetIODisplayModeID, (CFTypeRef mode)) {
    NSDictionary *d = hk_mode_as_dict(mode);
    return d ? [d[@"ID"] intValue] : 1;
}
HK_FN(uint32_t, CGDisplayModeGetIOFlags, (CFTypeRef mode)) { return 0x7; /* valid, safe, default */ }
HK_FN(bool, CGDisplayModeIsUsableForDesktopGUI, (CFTypeRef mode)) { return true; }
HK_FN(CFStringRef, CGDisplayModeCopyPixelEncoding, (CFTypeRef mode)) { return CFSTR("--------RRRRRRRRGGGGGGGGBBBBBBBB"); }
HK_FN(CFArrayRef, CGDisplayCopyAllDisplayModes, (uint32_t display, CFDictionaryRef options)) {
    (void)options;
    if (display != kMainDisplay) return NULL;
    CGSize s = screen_points();
    CGFloat sc = hk_display_scale();
    size_t nw = (size_t)s.width, nh = (size_t)s.height;
    size_t pw = (size_t)(s.width * sc), ph = (size_t)(s.height * sc);
    NSArray *list = @[ hk_mode_dict(nw, nh, pw, ph, 1) ];
    return CFBridgingRetain(list);
}
HK_FN(HKCGError, CGDisplaySetDisplayMode, (uint32_t display, CFTypeRef mode, CFDictionaryRef options)) {
    (void)display; (void)mode; (void)options;
    return 0;
}
HK_FN(bool, CGDisplayIsInMirrorSet, (uint32_t display)) { (void)display; return false; }
HK_FN(uint32_t, CGDisplayIsMain, (uint32_t display)) { return display == kMainDisplay; }
HK_FN(uint32_t, CGDisplayIsActive, (uint32_t display)) { return display == kMainDisplay; }
HK_FN(uint32_t, CGDisplayIsOnline, (uint32_t display)) { return display == kMainDisplay; }
HK_FN(uint32_t, CGDisplayIsAsleep, (uint32_t display)) { return 0; }
/* The display's physical size in millimetres, at a Mac's 110 points per inch. */
HK_FN(CGSize, CGDisplayScreenSize, (uint32_t display)) {
    CGSize s = hk_display_points();
    return display == kMainDisplay ? CGSizeMake(s.width * 25.4 / 110, s.height * 25.4 / 110) : CGSizeZero;
}
HK_FN(uint32_t, CGDisplayVendorNumber, (uint32_t display)) { return 0x610; /* Apple */ }
HK_FN(uint32_t, CGDisplayModelNumber, (uint32_t display)) { return 1; }
HK_FN(uint32_t, CGDisplaySerialNumber, (uint32_t display)) { return 1; }
HK_FN(uint32_t, CGDisplayUnitNumber, (uint32_t display)) { return 0; }
/* The pointer is the finger's (or the trackpad's): hiding it is the screen's business. */
static void (*g_hk_cursor_cb)(void);
void hk_set_cursor_callback(void (*cb)(void)) { g_hk_cursor_cb = cb; }
void hk_cursor_state_changed(void) {
    void (*cb)(void) = g_hk_cursor_cb;
    if (cb) cb();
}
volatile int hk_cg_cursor_hides;
static int g_hk_cursor_logs;
HK_FN(HKCGError, CGDisplayHideCursor, (uint32_t display)) {
    (void)display;
    int prev = hk_cg_cursor_hides;
    if (hk_cg_cursor_hides < 16) hk_cg_cursor_hides++;
    if (prev == 0 && g_hk_cursor_logs++ < 40) fprintf(stderr, "hk: CGDisplayHideCursor (hides=%d)\n", hk_cg_cursor_hides);
    hk_cursor_state_changed();
    return 0;
}
HK_FN(HKCGError, CGDisplayShowCursor, (uint32_t display)) {
    (void)display;
    if (hk_cg_cursor_hides > 0) hk_cg_cursor_hides--;
    if (hk_cg_cursor_hides == 0 && g_hk_cursor_logs++ < 40) fprintf(stderr, "hk: CGDisplayShowCursor (hides=0)\n");
    hk_cursor_state_changed();
    return 0;
}
HK_FN(uint32_t, CGDisplayIsBuiltin, (uint32_t display)) { return 1; }
HK_FN(double, CGDisplayRotation, (uint32_t display)) { return 0; }
HK_FN(uint32_t, CGDisplayMirrorsDisplay, (uint32_t display)) { return 0; /* kCGNullDirectDisplay */ }
HK_FN(uint32_t, CGDisplayUsesForceToGray, (void)) { return 0; }
HK_FN(uint32_t, CGDisplayIDToOpenGLDisplayMask, (uint32_t display)) { return 1; }
id hk_CGDirectDisplayCopyCurrentMetalDevice(uint32_t display) __asm__("_CGDirectDisplayCopyCurrentMetalDevice") NS_RETURNS_RETAINED;
id hk_CGDirectDisplayCopyCurrentMetalDevice(uint32_t display) {
#if TARGET_OS_IPHONE
    hk_install_mac_metal_compat();
#endif
    return MTLCreateSystemDefaultDevice();
}
HK_FN(HKCGError, CGDisplayRegisterReconfigurationCallback, (void *callback, void *userInfo)) { return 0; }
HK_FN(HKCGError, CGDisplayRemoveReconfigurationCallback, (void *callback, void *userInfo)) { return 0; }
HK_FN(CGImageRef, CGDisplayCreateImage, (uint32_t display)) { return NULL; }
HK_FN(CGImageRef, CGWindowListCreateImage, (CGRect bounds, uint32_t option, uint32_t window, uint32_t imageOption)) { return NULL; }
HK_FN(CGImageRef, CGWindowListCreateImageFromArray, (CGRect bounds, CFArrayRef windows, uint32_t imageOption)) { return NULL; }
HK_FN(CFArrayRef, CGWindowListCopyWindowInfo, (uint32_t option, uint32_t relativeTo)) {
    return CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
}
HK_FN(CFArrayRef, CGWindowListCreateDescriptionFromArray, (CFArrayRef windows)) {
    return CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
}
HK_FN(Boolean, CGPreflightScreenCaptureAccess, (void)) { return false; }
HK_FN(Boolean, CGRequestScreenCaptureAccess, (void)) { return false; }
extern void hk_mouse_warped(CGPoint appkit_pt);
volatile int hk_mouse_disassociated;
int hk_mouse_is_locked(void) { return hk_mouse_disassociated != 0; }
HK_FN(HKCGError, CGWarpMouseCursorPosition, (CGPoint point)) {
    CGSize s = hk_presenter()->screen_size;
    hk_mouse_warped(CGPointMake(point.x, s.height - point.y));
    return 0;
}
HK_FN(HKCGError, CGDisplayMoveCursorToPoint, (uint32_t display, CGPoint point)) {
    (void)display;
    CGSize s = hk_presenter()->screen_size;
    hk_mouse_warped(CGPointMake(point.x, s.height - point.y));
    return 0;
}
HK_FN(uint32_t, GetCurrentEventButtonState, (void)) {
    return (uint32_t)[NSEvent pressedMouseButtons];
}
HK_FN(uint32_t, GetCurrentEventKeyModifiers, (void)) {
    NSEventModifierFlags f = [NSEvent modifierFlags];
    uint32_t m = 0;
    if (f & NSEventModifierFlagCommand)  m |= (1u << 8);  /* cmdKey */
    if (f & NSEventModifierFlagShift)    m |= (1u << 9);  /* shiftKey */
    if (f & NSEventModifierFlagCapsLock) m |= (1u << 10); /* alphaLock */
    if (f & NSEventModifierFlagOption)   m |= (1u << 11); /* optionKey */
    if (f & NSEventModifierFlagControl)  m |= (1u << 12); /* controlKey */
    return m;
}
HK_FN(HKCGError, CGAssociateMouseAndMouseCursorPosition, (uint32_t connected)) {
    int want = connected ? 0 : 1;
    if (want != hk_mouse_disassociated && g_hk_cursor_logs++ < 40)
        fprintf(stderr, "hk: CGAssociateMouse(%u) -> locked=%d\n", connected, want);
    hk_mouse_disassociated = want;
    hk_cursor_state_changed();
    return 0;
}
HK_FN(bool, CGFontRenderingGetFontSmoothingDisabled, (void)) { return false; }

HK_FN(void *, CGDisplayStreamCreate, (uint32_t display, size_t width, size_t height, int32_t format, CFDictionaryRef properties,
                                      id handler)) {
    return NULL;
}
HK_FN(CFRunLoopSourceRef, CGDisplayStreamGetRunLoopSource, (void *stream)) { return NULL; }
HK_FN(HKCGError, CGDisplayStreamStart, (void *stream)) { return kHKCGErrorFailure; }
HK_FN(HKCGError, CGDisplayStreamStop, (void *stream)) { return kHKCGErrorFailure; }
HK_FN(const CGRect *, CGDisplayStreamUpdateGetRects, (void *update, int32_t type, size_t *count)) {
    if (count) *count = 0;
    return NULL;
}

HK_FN(void *, CGEventCreate, (void *source)) {
    (void)source;
    NSEvent *e = [NSEvent mouseEventWithType:NSEventTypeMouseMoved location:[NSEvent mouseLocation]
                               modifierFlags:[NSEvent modifierFlags] timestamp:0 windowNumber:0
                                     context:nil eventNumber:0 clickCount:0 pressure:0];
    return e ? (void *)CFBridgingRetain(e) : NULL;
}
HK_FN(CFDataRef, CGEventCreateData, (CFAllocatorRef allocator, void *event)) { return NULL; }
HK_FN(void *, CGEventCreateFromData, (CFAllocatorRef allocator, CFDataRef data)) { return NULL; }
HK_FN(void *, CGEventCreateNextEvent, (int32_t connection)) { return NULL; }
/* An NSEvent's CGEvent is the NSEvent itself (HKCore.m): the fields apps read from it come from the NSEvent. */
static NSEvent *hk_event_of(void *event) {
    id e = (__bridge id)event;
    return e && [e isKindOfClass:[NSEvent class]] ? (NSEvent *)e : nil;
}
HK_FN(int64_t, CGEventGetIntegerValueField, (void *event, uint32_t field)) {
    NSEvent *e = hk_event_of(event);
    if (!e) return 0;
    switch (field) {
    case 1: return e.clickCount;                                     /* kCGMouseEventClickState */
    case 3: return e.buttonNumber;                                   /* kCGMouseEventButtonNumber */
    case 4: return (int64_t)lround(e.deltaX);                        /* kCGMouseEventDeltaX */
    case 5: return (int64_t)lround(e.deltaY);                        /* kCGMouseEventDeltaY */
    case 9: return e.keyCode;                                        /* kCGKeyboardEventKeycode */
    case 8: return e.isARepeat;                                      /* kCGKeyboardEventAutorepeat */
    case 11: { /* kCGScrollWheelEventDeltaAxis1 */
        double v = e.scrollingDeltaY;
        if (!e.hasPreciseScrollingDeltas) return v > 0 ? (int64_t)ceil(v) : (v < 0 ? (int64_t)floor(v) : 0);
        int64_t n = (int64_t)lround(v / 10);
        return n ? n : (v >= 0.5 ? 1 : (v <= -0.5 ? -1 : 0));
    }
    case 12: { /* kCGScrollWheelEventDeltaAxis2 */
        double v = e.scrollingDeltaX;
        if (!e.hasPreciseScrollingDeltas) return v > 0 ? (int64_t)ceil(v) : (v < 0 ? (int64_t)floor(v) : 0);
        int64_t n = (int64_t)lround(v / 10);
        return n ? n : (v >= 0.5 ? 1 : (v <= -0.5 ? -1 : 0));
    }
    case 88: return e.hasPreciseScrollingDeltas;                     /* kCGScrollWheelEventIsContinuous */
    case 93: return (int64_t)((e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 10 : e.scrollingDeltaY) * 65536); /* kCGScrollWheelEventFixedPtDeltaAxis1 */
    case 94: return (int64_t)((e.hasPreciseScrollingDeltas ? e.scrollingDeltaX / 10 : e.scrollingDeltaX) * 65536); /* kCGScrollWheelEventFixedPtDeltaAxis2 */
    case 96: return (int64_t)lround(e.scrollingDeltaY);              /* kCGScrollWheelEventPointDeltaAxis1 */
    case 97: return (int64_t)lround(e.scrollingDeltaX);              /* kCGScrollWheelEventPointDeltaAxis2 */
    case 99: return e.phase;                                         /* kCGScrollWheelEventScrollPhase */
    case 123: return e.momentumPhase;                                /* kCGScrollWheelEventMomentumPhase */
    default: return 0;
    }
}
HK_FN(CGPoint, CGEventGetLocation, (void *event)) {
    NSEvent *e = hk_event_of(event);
    if (!e) return CGPointZero;
    NSPoint p = e.window ? [e.window convertPointToScreen:e.locationInWindow] : e.locationInWindow;
    return CGPointMake(p.x, hk_presenter()->screen_size.height - p.y); /* CG's global coordinates: origin top left */
}
HK_FN(uint32_t, CGEventGetType, (void *event)) {
    NSEvent *e = hk_event_of(event);
    return e ? (uint32_t)e.type : 0; /* NSEventType and CGEventType agree for mouse, key and scroll events */
}
HK_FN(void *, CGEventSourceCreate, (int32_t stateID)) {
    (void)stateID;
    return (void *)CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}
extern double hk_mouse_dx_acc, hk_mouse_dy_acc;
HK_FN(void, CGGetLastMouseDelta, (int32_t *dx, int32_t *dy)) {
    if (dx) *dx = (int32_t)lround(hk_mouse_dx_acc);
    if (dy) *dy = (int32_t)lround(hk_mouse_dy_acc);
    hk_mouse_dx_acc = 0; hk_mouse_dy_acc = 0;
}
HK_FN(bool, CGEventSourceKeyState, (int32_t state, uint16_t key)) { return false; }
HK_FN(double, CGEventSourceSecondsSinceLastEventType, (int32_t state, uint32_t type)) { return 0; }
HK_FN(void, CGEventSourceSetLocalEventsSuppressionInterval, (void *source, double seconds)) { (void)source; (void)seconds; }
HK_FN(CFMachPortRef, CGEventTapCreate, (uint32_t tap, uint32_t place, uint32_t options, uint64_t mask, void *callback, void *userInfo)) {
    return NULL;
}
HK_FN(void, CGEventTapEnable, (CFMachPortRef tap, bool enable)) {}

/* The private window-server calls: there is no window server connection. */
HK_FN(int32_t, _CGSDefaultConnection, (void)) { return 0; }
HK_FN(int32_t, CGSMainConnectionID, (void)) { return 0; }
HK_FN(HKCGError, CGSGetEventPort, (int32_t connection, mach_port_t *port)) {
    if (port) *port = MACH_PORT_NULL;
    return 0;
}
HK_FN(HKCGError, CGSSetDenyWindowServerConnections, (bool deny)) { return 0; }
HK_FN(HKCGError, CGSSetWindowAlpha, (int32_t connection, uint32_t window, float alpha)) { return 0; }
HK_FN(HKCGError, CGSSetWindowTransform, (int32_t connection, uint32_t window, CGAffineTransform transform)) { return 0; }
HK_FN(HKCGError, CGSSetWindowWarp, (int32_t connection, uint32_t window, int w, int h, const void *mesh)) { return 0; }
HK_FN(HKCGError, CGSSetWindowCaptureExcludeShape, (int32_t connection, uint32_t window, const void *region)) { return 0; }

HK_CFSTRING(kCGWindowBounds, "kCGWindowBounds");
HK_CFSTRING(kCGWindowIsOnscreen, "kCGWindowIsOnscreen");
HK_CFSTRING(kCGWindowLayer, "kCGWindowLayer");
HK_CFSTRING(kCGWindowName, "kCGWindowName");
HK_CFSTRING(kCGWindowNumber, "kCGWindowNumber");
HK_CFSTRING(kCGWindowOwnerName, "kCGWindowOwnerName");
HK_CFSTRING(kCGWindowOwnerPID, "kCGWindowOwnerPID");
HK_CFSTRING(kCGDisplayStreamColorSpace, "kCGDisplayStreamColorSpace");
HK_CFSTRING(kCGDisplayStreamDestinationRect, "kCGDisplayStreamDestinationRect");
HK_CFSTRING(kCGDisplayStreamMinimumFrameTime, "kCGDisplayStreamMinimumFrameTime");
HK_CFSTRING(kCGDisplayStreamPreserveAspectRatio, "kCGDisplayStreamPreserveAspectRatio");
HK_CFSTRING(kCGDisplayStreamShowCursor, "kCGDisplayStreamShowCursor");

/* ================================================================ CoreVideo's display link: a 60 Hz thread */

/* The link calls its output callback from its own thread every 1/60 s, with timestamps in CoreVideo's layout: video
   time in nanoseconds of mach time, host time in mach units. Each start makes a thread with a new generation, which
   runs while the link's generation is its own; a thread stopped from inside its own callback finishes on its own,
   and the last such thread frees a link released meanwhile. */
typedef struct HKDisplayLink {
    _Atomic int refs;
    _Atomic uint64_t gen; /* the running thread's generation; 0 when stopped */
    pthread_mutex_t lock; /* guards the rest */
    void *callback, *context;
    pthread_t thread;
    bool has_thread, free_on_exit;
    int live_threads;
    uint64_t next_gen;
} HKDisplayLink;

typedef CVReturn (*HKDisplayLinkCallback)(HKDisplayLink *, const CVTimeStamp *, const CVTimeStamp *, CVOptionFlags, CVOptionFlags *,
                                          void *);
typedef struct {
    HKDisplayLink *link;
    uint64_t gen;
} HKLinkThreadArg;

static const int64_t kRefreshNs = 16666667;

static uint64_t ns_of_mach(uint64_t t) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return t * tb.numer / tb.denom;
}
static uint64_t mach_of_ns(uint64_t ns) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return ns * tb.denom / tb.numer;
}
static void fill_stamp(CVTimeStamp *ts, uint64_t host) {
    memset(ts, 0, sizeof *ts);
    ts->version = 0;
    ts->videoTimeScale = 1000000000;
    ts->videoTime = (int64_t)ns_of_mach(host);
    ts->hostTime = host;
    ts->rateScalar = 1;
    ts->videoRefreshPeriod = kRefreshNs;
    ts->flags = kCVTimeStampVideoTimeValid | kCVTimeStampHostTimeValid | kCVTimeStampVideoRefreshPeriodValid;
}

static void link_free(HKDisplayLink *link) {
    pthread_mutex_destroy(&link->lock);
    free(link);
}

static void *link_thread(void *arg) {
    HKLinkThreadArg a = *(HKLinkThreadArg *)arg;
    free(arg);
    HKDisplayLink *link = a.link;
    pthread_setname_np("CVDisplayLink");
    uint64_t period = mach_of_ns(kRefreshNs), next = mach_absolute_time() + period;
    while (atomic_load(&link->gen) == a.gen) {
        mach_wait_until(next);
        if (atomic_load(&link->gen) != a.gen) break;
        CVTimeStamp now, out;
        fill_stamp(&now, mach_absolute_time());
        fill_stamp(&out, next + period);
        pthread_mutex_lock(&link->lock);
        HKDisplayLinkCallback cb = (HKDisplayLinkCallback)link->callback;
        void *ctx = link->context;
        pthread_mutex_unlock(&link->lock);
        if (cb) {
            CVOptionFlags flagsOut = 0;
            @autoreleasepool {
                cb(link, &now, &out, 0, &flagsOut, ctx);
            }
        }
        next += period;
        uint64_t t = mach_absolute_time();
        if (next < t) next = t + period - (t - next) % period; /* skipped frames are not made up */
    }
    pthread_mutex_lock(&link->lock);
    bool last = --link->live_threads == 0 && link->free_on_exit;
    pthread_mutex_unlock(&link->lock);
    if (last) link_free(link);
    return NULL;
}

/* Stops the link: its thread is joined from any other thread, or left to finish when this is that thread. */
static void link_stop(HKDisplayLink *link) {
    pthread_mutex_lock(&link->lock);
    atomic_store(&link->gen, 0);
    bool had = link->has_thread;
    pthread_t t = link->thread;
    link->has_thread = false;
    pthread_mutex_unlock(&link->lock);
    if (!had) return;
    if (pthread_equal(t, pthread_self())) pthread_detach(t);
    else pthread_join(t, NULL);
}

static CVReturn link_create(HKDisplayLink **out) {
    if (!out) return kCVReturnInvalidArgument;
    HKDisplayLink *link = calloc(1, sizeof *link);
    if (!link) return kCVReturnAllocationFailed;
    atomic_init(&link->refs, 1);
    atomic_init(&link->gen, 0);
    pthread_mutex_init(&link->lock, NULL);
    *out = link;
    return kCVReturnSuccess;
}
HK_FN(CVReturn, CVDisplayLinkCreateWithCGDisplay, (uint32_t display, HKDisplayLink **out)) { return link_create(out); }
HK_FN(CVReturn, CVDisplayLinkCreateWithActiveCGDisplays, (HKDisplayLink **out)) { return link_create(out); }
HK_FN(CVReturn, CVDisplayLinkCreateWithCGDisplays, (uint32_t *displays, CFIndex count, HKDisplayLink **out)) { return link_create(out); }
HK_FN(HKDisplayLink *, CVDisplayLinkRetain, (HKDisplayLink *link)) {
    if (link) atomic_fetch_add(&link->refs, 1);
    return link;
}
HK_FN(void, CVDisplayLinkRelease, (HKDisplayLink *link)) {
    if (!link || atomic_fetch_sub(&link->refs, 1) != 1) return;
    link_stop(link);
    pthread_mutex_lock(&link->lock);
    bool threads_left = link->live_threads > 0;
    link->free_on_exit = threads_left;
    pthread_mutex_unlock(&link->lock);
    if (!threads_left) link_free(link);
}
HK_FN(CVReturn, CVDisplayLinkSetOutputCallback, (HKDisplayLink *link, HKDisplayLinkCallback callback, void *context)) {
    if (!link) return kCVReturnInvalidArgument;
    pthread_mutex_lock(&link->lock);
    link->callback = callback;
    link->context = context;
    pthread_mutex_unlock(&link->lock);
    return kCVReturnSuccess;
}
HK_FN(CVReturn, CVDisplayLinkStart, (HKDisplayLink *link)) {
    if (!link) return kCVReturnInvalidArgument;
    pthread_mutex_lock(&link->lock);
    CVReturn r = kCVReturnSuccess;
    if (!link->has_thread) {
        HKLinkThreadArg *arg = malloc(sizeof *arg);
        arg->link = link;
        arg->gen = ++link->next_gen;
        atomic_store(&link->gen, arg->gen);
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
        if (pthread_create(&link->thread, &attr, link_thread, arg) == 0) {
            link->has_thread = true;
            link->live_threads++;
        } else {
            free(arg);
            atomic_store(&link->gen, 0);
            r = kCVReturnError;
        }
        pthread_attr_destroy(&attr);
    }
    pthread_mutex_unlock(&link->lock);
    return r;
}
HK_FN(CVReturn, CVDisplayLinkStop, (HKDisplayLink *link)) {
    if (!link) return kCVReturnInvalidArgument;
    link_stop(link);
    return kCVReturnSuccess;
}
HK_FN(Boolean, CVDisplayLinkIsRunning, (HKDisplayLink *link)) { return link && atomic_load(&link->gen) != 0; }
HK_FN(CVReturn, CVDisplayLinkGetCurrentTime, (HKDisplayLink *link, CVTimeStamp *out)) {
    if (!link || !out) return kCVReturnInvalidArgument;
    fill_stamp(out, mach_absolute_time());
    return kCVReturnSuccess;
}
HK_FN(CVTime, CVDisplayLinkGetNominalOutputVideoRefreshPeriod, (HKDisplayLink *link)) {
    return (CVTime){.timeValue = kRefreshNs, .timeScale = 1000000000, .flags = 0};
}
HK_FN(double, CVDisplayLinkGetActualOutputVideoRefreshPeriod, (HKDisplayLink *link)) { return kRefreshNs / 1e9; }
HK_FN(uint32_t, CVDisplayLinkGetCurrentCGDisplay, (HKDisplayLink *link)) { return kMainDisplay; }
HK_FN(CVReturn, CVDisplayLinkSetCurrentCGDisplay, (HKDisplayLink *link, uint32_t display)) { return kCVReturnSuccess; }

/* ================================================================ Metal, CoreText, CoreAudio, CoreMediaIO */

#if TARGET_OS_IPHONE
/* macOS-only Metal / QuartzCore / NSProcessInfo selectors and MTLStorageModeManaged -> Shared rewrite (ported from CyPort). */
static void hk_ms_add(Class c, SEL s, IMP imp, const char *types) {
    if (!c || class_respondsToSelector(c, s)) return;
    class_addMethod(c, s, imp, types);
    fprintf(stderr, "[HKMetal] added macOS-only %s -[%s %s]\n", types, class_getName(c), sel_getName(s));
}
static BOOL hk_ms_no(id self, SEL _cmd) { return NO; }
static void hk_ms_nop(id self, SEL _cmd) {}
static void hk_ms_nop1(id self, SEL _cmd, id a) {}
static void hk_ms_nopB(id self, SEL _cmd, BOOL a) {}
/* MTLDevice's concurrent-compilation switch is macOS-only in practice; iOS has no such property. */
static void hk_ms_setMaximize(id self, SEL _cmd, BOOL on) {
    static _Atomic int said;
    if (atomic_fetch_add(&said, 1) == 0)
        fprintf(stderr, "[HKMetal] guest setShouldMaximizeConcurrentCompilation:%d ignored (macOS-only)\n", (int)on);
}
static void hk_ms_nopRange(id self, SEL _cmd, NSRange r) {}
static void hk_ms_nopU(id self, SEL _cmd, unsigned int u) {}
static void hk_ms_nopSync3(id self, SEL _cmd, id t, NSUInteger slice, NSUInteger level) {}
static id hk_ms_nil(id self, SEL _cmd) { return nil; }
static id hk_ms_userName(id self, SEL _cmd) { return @"mobile"; }
static void hk_ms_textureBarrier(id self, SEL _cmd) {
    if ([self respondsToSelector:@selector(memoryBarrierWithScope:afterStages:beforeStages:)]) {
        ((void (*)(id, SEL, NSUInteger, NSUInteger, NSUInteger))objc_msgSend)(
            self, @selector(memoryBarrierWithScope:afterStages:beforeStages:),
            MTLBarrierScopeTextures, MTLRenderStageFragment, MTLRenderStageFragment);
    }
}

static uint64_t hk_ms_recommendedMaxWorkingSetSize(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    size_t avail = os_proc_available_memory();
    uint64_t phys = [NSProcessInfo processInfo].physicalMemory;
    uint64_t fallback = phys ? (phys * 60ull / 100ull) : (4ull << 30);
    return avail > (256ull << 20) ? (uint64_t)avail : fallback;
}

static BOOL hk_ms_isDepthOrStencil(MTLPixelFormat fmt) {
    NSUInteger f = (NSUInteger)fmt;
    return f == 250 || f == 252 || f == 253 || f == 255 || f == 260 || f == 261 || f == 262;
}
static MTLPixelFormat hk_ms_fixPixelFormat(MTLPixelFormat fmt) {
    NSUInteger f = (NSUInteger)fmt;
    if (f == 255) return MTLPixelFormatDepth32Float_Stencil8;
    if (f == 262) return MTLPixelFormatX32_Stencil8;
    return fmt;
}

static IMP g_hk_oBufLen, g_hk_oBufBytes, g_hk_oNoCopy, g_hk_oTex, g_hk_oHeap, g_hk_oHeapBuf, g_hk_oHeapTex;
static IMP g_hk_oBufTex, g_hk_oTexView1, g_hk_oTexView4, g_hk_oTexView5, g_hk_oSampler;
static _Atomic int g_hk_managedSeen;
static NSUInteger hk_ms_fixOpts(NSUInteger o, const char *what) {
    if ((o & MTLResourceStorageModeMask) == ((NSUInteger)1 << MTLResourceStorageModeShift)) {
        if (atomic_fetch_add(&g_hk_managedSeen, 1) < 5)
            fprintf(stderr, "[HKMetal] %s asked for Managed storage -> Shared\n", what);
        o = (o & ~MTLResourceStorageModeMask) | MTLResourceStorageModeShared;
    }
    return o;
}
static void hk_ms_fixDesc(id d, const char *what) {
    if ([d isKindOfClass:[MTLTextureDescriptor class]]) {
        MTLTextureDescriptor *td = (MTLTextureDescriptor *)d;
        MTLPixelFormat fixedFmt = hk_ms_fixPixelFormat(td.pixelFormat);
        if (fixedFmt != td.pixelFormat) td.pixelFormat = fixedFmt;
        if (td.storageMode == (MTLStorageMode)1) {
            BOOL needPrivate = hk_ms_isDepthOrStencil(td.pixelFormat) || td.sampleCount > 1 ||
                               td.textureType == MTLTextureType2DMultisample ||
                               td.textureType == MTLTextureType2DMultisampleArray;
            MTLStorageMode target = needPrivate ? MTLStorageModePrivate : MTLStorageModeShared;
            if (atomic_fetch_add(&g_hk_managedSeen, 1) < 5)
                fprintf(stderr, "[HKMetal] %s asked for Managed storage -> %s\n", what,
                        needPrivate ? "Private" : "Shared");
            td.storageMode = target;
        }
    } else if ([d respondsToSelector:@selector(storageMode)] &&
               [(MTLHeapDescriptor *)d storageMode] == (MTLStorageMode)1) {
        if (atomic_fetch_add(&g_hk_managedSeen, 1) < 5)
            fprintf(stderr, "[HKMetal] %s asked for Managed storage -> Shared\n", what);
        [(MTLHeapDescriptor *)d setStorageMode:MTLStorageModeShared];
    }
}
static void hk_ms_logTexFail(const char *what, MTLTextureDescriptor *d) {
    if (!d) {
        fprintf(stderr, "[HKMetal] %s FAILED (nil descriptor)\n", what);
        return;
    }
    fprintf(stderr, "[HKMetal] %s FAILED: type=%lu fmt=%lu size=%lux%lux%lu arr=%lu mips=%lu samples=%lu usage=%#lx storage=%lu\n",
            what, (unsigned long)d.textureType, (unsigned long)d.pixelFormat,
            (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.depth,
            (unsigned long)d.arrayLength, (unsigned long)d.mipmapLevelCount,
            (unsigned long)d.sampleCount, (unsigned long)d.usage, (unsigned long)d.storageMode);
}

typedef id (*HKNewBufLenFn)(id, SEL, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
typedef id (*HKNewBufBytesFn)(id, SEL, const void *, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
typedef id (*HKNewNoCopyFn)(id, SEL, void *, NSUInteger, NSUInteger, id) NS_RETURNS_RETAINED;
typedef id (*HKNewDescFn)(id, SEL, id) NS_RETURNS_RETAINED;
typedef id (*HKNewBufTexFn)(id, SEL, MTLTextureDescriptor *, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
typedef id (*HKNewTexView1Fn)(id, SEL, MTLPixelFormat) NS_RETURNS_RETAINED;
typedef id (*HKNewTexView4Fn)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange) NS_RETURNS_RETAINED;
typedef id (*HKNewTexView5Fn)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange, MTLTextureSwizzleChannels) NS_RETURNS_RETAINED;

static id hk_ms_bufLen(id self, SEL c, NSUInteger len, NSUInteger o) NS_RETURNS_RETAINED;
static id hk_ms_bufBytes(id self, SEL c, const void *ptr, NSUInteger len, NSUInteger o) NS_RETURNS_RETAINED;
static id hk_ms_noCopy(id self, SEL c, void *ptr, NSUInteger len, NSUInteger o, id dealloc) NS_RETURNS_RETAINED;
static id hk_ms_tex(id self, SEL c, MTLTextureDescriptor *d) NS_RETURNS_RETAINED;
static id hk_ms_bufTex(id self, SEL c, MTLTextureDescriptor *d, NSUInteger off, NSUInteger bpr) NS_RETURNS_RETAINED;
static id hk_ms_newHeap(id self, SEL c, id d) NS_RETURNS_RETAINED;
static id hk_ms_heapBuf(id self, SEL c, NSUInteger len, NSUInteger o) NS_RETURNS_RETAINED;
static id hk_ms_heapTex(id self, SEL c, MTLTextureDescriptor *d) NS_RETURNS_RETAINED;
static id hk_ms_sampler(id self, SEL c, MTLSamplerDescriptor *d) NS_RETURNS_RETAINED;
static id hk_ms_texView1(id self, SEL c, MTLPixelFormat fmt) NS_RETURNS_RETAINED;
static id hk_ms_texView4(id self, SEL c, MTLPixelFormat fmt, MTLTextureType type, NSRange levels, NSRange slices) NS_RETURNS_RETAINED;
static id hk_ms_texView5(id self, SEL c, MTLPixelFormat fmt, MTLTextureType type, NSRange levels, NSRange slices, MTLTextureSwizzleChannels swizzle) NS_RETURNS_RETAINED;

/* Absorbs unknown macOS-only selectors sent to concrete iOS Metal classes (logs once, returns 0) while leaving
   respondsToSelector: truthful for apps that check availability before calling. */
@interface HKMetalSink : NSProxy
@end
@implementation HKMetalSink
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSUInteger args = [[NSStringFromSelector(sel) componentsSeparatedByString:@":"] count] - 1;
    NSString *types = [@"Q@:" stringByPaddingToLength:3 + args withString:@"Q" startingAtIndex:0];
    return [NSMethodSignature signatureWithObjCTypes:types.UTF8String];
}
- (void)forwardInvocation:(NSInvocation *)inv {
    static NSMutableSet<NSString *> *seen;
    @synchronized (HKMetalSink.class) {
        if (!seen) seen = [NSMutableSet new];
        NSString *name = NSStringFromSelector(inv.selector);
        if (![seen containsObject:name]) {
            [seen addObject:name];
            fprintf(stderr, "[HKMetal] absorbed macOS-only selector -%s\n", name.UTF8String ?: "?");
        }
    }
    uint64_t zero = 0;
    [inv setReturnValue:&zero];
}
@end

static id hk_ms_forward_to_sink(id self, SEL _cmd, SEL sel) {
    (void)self; (void)_cmd; (void)sel;
    static HKMetalSink *sink;
    if (!sink) sink = [HKMetalSink alloc];
    return sink;
}

static void hk_ms_absorb_missing(Class c) {
    if (c) class_addMethod(c, @selector(forwardingTargetForSelector:), (IMP)hk_ms_forward_to_sink, "@@::");
}

static void hk_ms_didModifyRange(id self, SEL c, NSRange r) { (void)self; (void)c; (void)r; }

static id hk_ms_bufLen(id self, SEL c, NSUInteger len, NSUInteger o) {
    NSUInteger fixed = hk_ms_fixOpts(o, "buffer");
    id r = ((HKNewBufLenFn)g_hk_oBufLen)(self, c, len, fixed);
    if (!r) fprintf(stderr, "[HKMetal] newBufferWithLength:%lu options:%#lx (fixed %#lx) FAILED\n",
                    (unsigned long)len, (unsigned long)o, (unsigned long)fixed);
    return r;
}
static id hk_ms_bufBytes(id self, SEL c, const void *ptr, NSUInteger len, NSUInteger o) {
    NSUInteger fixed = hk_ms_fixOpts(o, "buffer(bytes)");
    id r = ((HKNewBufBytesFn)g_hk_oBufBytes)(self, c, ptr, len, fixed);
    if (!r) fprintf(stderr, "[HKMetal] newBufferWithBytes:%lu options:%#lx (fixed %#lx) FAILED\n",
                    (unsigned long)len, (unsigned long)o, (unsigned long)fixed);
    return r;
}
static id hk_ms_noCopy(id self, SEL c, void *ptr, NSUInteger len, NSUInteger o, id dealloc) {
    NSUInteger fixed = hk_ms_fixOpts(o, "buffer(noCopy)");
    id r = ((HKNewNoCopyFn)g_hk_oNoCopy)(self, c, ptr, len, fixed, dealloc);
    if (!r) fprintf(stderr, "[HKMetal] newBufferWithBytesNoCopy:%lu options:%#lx (fixed %#lx) FAILED\n",
                    (unsigned long)len, (unsigned long)o, (unsigned long)fixed);
    return r;
}
static id hk_ms_tex(id self, SEL c, MTLTextureDescriptor *d) {
    hk_ms_fixDesc(d, "texture");
    id r = ((HKNewDescFn)g_hk_oTex)(self, c, d);
    if (!r && d && (d.storageMode == MTLStorageModeMemoryless || d.storageMode == MTLStorageModeShared)) {
        MTLStorageMode orig = d.storageMode;
        d.storageMode = MTLStorageModePrivate;
        r = ((HKNewDescFn)g_hk_oTex)(self, c, d);
        d.storageMode = orig;
        fprintf(stderr, "[HKMetal] newTextureWithDescriptor retry storage %lu -> Private ok=%d\n",
                (unsigned long)orig, r != nil);
    }
    if (!r) hk_ms_logTexFail("newTextureWithDescriptor", d);
    return r;
}
static id hk_ms_bufTex(id self, SEL c, MTLTextureDescriptor *d, NSUInteger off, NSUInteger bpr) {
    hk_ms_fixDesc(d, "buffer texture");
    id r = ((HKNewBufTexFn)g_hk_oBufTex)(self, c, d, off, bpr);
    if (!r) {
        fprintf(stderr, "[HKMetal] buffer newTextureWithDescriptor off=%lu bpr=%lu bufLen=%lu bufStorage=%lu FAILED\n",
                (unsigned long)off, (unsigned long)bpr,
                (unsigned long)[(id<MTLBuffer>)self length], (unsigned long)[(id<MTLBuffer>)self storageMode]);
        hk_ms_logTexFail("buffer newTextureWithDescriptor", d);
    }
    return r;
}
static id hk_ms_newHeap(id self, SEL c, id d) {
    hk_ms_fixDesc(d, "heap");
    id r = ((HKNewDescFn)g_hk_oHeap)(self, c, d);
    if (!r) fprintf(stderr, "[HKMetal] newHeapWithDescriptor FAILED\n");
    return r;
}
static id hk_ms_heapBuf(id self, SEL c, NSUInteger len, NSUInteger o) {
    NSUInteger fixed = hk_ms_fixOpts(o, "heap buffer");
    id r = ((HKNewBufLenFn)g_hk_oHeapBuf)(self, c, len, fixed);
    if (!r) fprintf(stderr, "[HKMetal] heap newBufferWithLength:%lu options:%#lx FAILED\n",
                    (unsigned long)len, (unsigned long)fixed);
    return r;
}
static id hk_ms_heapTex(id self, SEL c, MTLTextureDescriptor *d) {
    hk_ms_fixDesc(d, "heap texture");
    id r = ((HKNewDescFn)g_hk_oHeapTex)(self, c, d);
    if (!r) hk_ms_logTexFail("heap newTextureWithDescriptor", d);
    return r;
}
static id hk_ms_sampler(id self, SEL c, MTLSamplerDescriptor *d) {
    id r = ((HKNewDescFn)g_hk_oSampler)(self, c, d);
    if (!r) fprintf(stderr, "[HKMetal] newSamplerStateWithDescriptor FAILED (s=%lu t=%lu r=%lu min=%lu mag=%lu mip=%lu aniso=%lu argbuf=%d)\n",
                    (unsigned long)d.sAddressMode, (unsigned long)d.tAddressMode, (unsigned long)d.rAddressMode,
                    (unsigned long)d.minFilter, (unsigned long)d.magFilter, (unsigned long)d.mipFilter,
                    (unsigned long)d.maxAnisotropy, (int)d.supportArgumentBuffers);
    return r;
}
static id hk_ms_texView1(id self, SEL c, MTLPixelFormat fmt) {
    MTLPixelFormat fixed = hk_ms_fixPixelFormat(fmt);
    id r = ((HKNewTexView1Fn)g_hk_oTexView1)(self, c, fixed);
    if (!r) fprintf(stderr, "[HKMetal] newTextureViewWithPixelFormat:%lu (srcFmt=%lu usage=%#lx) FAILED\n",
                    (unsigned long)fixed, (unsigned long)[(id<MTLTexture>)self pixelFormat],
                    (unsigned long)[(id<MTLTexture>)self usage]);
    return r;
}
static id hk_ms_texView4(id self, SEL c, MTLPixelFormat fmt, MTLTextureType type, NSRange levels, NSRange slices) {
    MTLPixelFormat fixed = hk_ms_fixPixelFormat(fmt);
    id r = ((HKNewTexView4Fn)g_hk_oTexView4)(self, c, fixed, type, levels, slices);
    if (!r) fprintf(stderr, "[HKMetal] newTextureViewWithPixelFormat:%lu type=%lu levels=%lu+%lu slices=%lu+%lu (srcFmt=%lu usage=%#lx) FAILED\n",
                    (unsigned long)fixed, (unsigned long)type,
                    (unsigned long)levels.location, (unsigned long)levels.length,
                    (unsigned long)slices.location, (unsigned long)slices.length,
                    (unsigned long)[(id<MTLTexture>)self pixelFormat], (unsigned long)[(id<MTLTexture>)self usage]);
    return r;
}
static id hk_ms_texView5(id self, SEL c, MTLPixelFormat fmt, MTLTextureType type, NSRange levels, NSRange slices, MTLTextureSwizzleChannels swizzle) {
    MTLPixelFormat fixed = hk_ms_fixPixelFormat(fmt);
    id r = ((HKNewTexView5Fn)g_hk_oTexView5)(self, c, fixed, type, levels, slices, swizzle);
    if (!r) fprintf(stderr, "[HKMetal] newTextureViewWithPixelFormat:%lu type=%lu levels=%lu+%lu slices=%lu+%lu swizzle (srcFmt=%lu usage=%#lx) FAILED\n",
                    (unsigned long)fixed, (unsigned long)type,
                    (unsigned long)levels.location, (unsigned long)levels.length,
                    (unsigned long)slices.location, (unsigned long)slices.length,
                    (unsigned long)[(id<MTLTexture>)self pixelFormat], (unsigned long)[(id<MTLTexture>)self usage]);
    return r;
}

typedef id (*HKNewVoidFn)(id, SEL) NS_RETURNS_RETAINED;
typedef id (*HKNewBundleFn)(id, SEL, NSBundle *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewSourceFn)(id, SEL, NSString *, MTLCompileOptions *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef void (*HKNewSourceAsyncFn)(id, SEL, NSString *, MTLCompileOptions *, MTLNewLibraryCompletionHandler);
typedef id (*HKNewFileFn)(id, SEL, NSString *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewURLFn)(id, SEL, NSURL *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewDataFn)(id, SEL, dispatch_data_t, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewDescErrFn)(id, SEL, id, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewFuncNameFn)(id, SEL, NSString *) NS_RETURNS_RETAINED;
typedef id (*HKNewFuncConstFn)(id, SEL, NSString *, MTLFunctionConstantValues *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewFuncDescFn)(id, SEL, MTLFunctionDescriptor *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewPipeErrFn)(id, SEL, MTLRenderPipelineDescriptor *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewPipeReflFn)(id, SEL, MTLRenderPipelineDescriptor *, NSUInteger, void *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewCompFnErrFn)(id, SEL, id, NSError * __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*HKNewCompDescReflFn)(id, SEL, MTLComputePipelineDescriptor *, NSUInteger, void *, NSError * __autoreleasing *) NS_RETURNS_RETAINED;

static HKNewVoidFn g_hk_oDefaultLib;
static HKNewBundleFn g_hk_oDefaultLibBundle;
static HKNewSourceFn g_hk_oLibSource;
static HKNewSourceAsyncFn g_hk_oLibSourceAsync;
static HKNewFileFn g_hk_oLibFile;
static HKNewURLFn g_hk_oLibURL;
static HKNewDataFn g_hk_oLibData;
static HKNewDescErrFn g_hk_oLibDesc;
static HKNewFuncNameFn g_hk_oFuncName;
static HKNewFuncConstFn g_hk_oFuncConst;
static HKNewFuncDescFn g_hk_oFuncDesc;
static HKNewPipeErrFn g_hk_oPipeErr;
static HKNewPipeReflFn g_hk_oPipeRefl;
static HKNewCompFnErrFn g_hk_oCompFnErr;
static HKNewCompDescReflFn g_hk_oCompDescRefl;

static id hk_ms_newFunc(id self, SEL c, NSString *name) NS_RETURNS_RETAINED;
static id hk_ms_newFunc(id self, SEL c, NSString *name) {
    id f = g_hk_oFuncName ? g_hk_oFuncName(self, c, name) : nil;
    if (!f) fprintf(stderr, "[HKMetal] library function NOT FOUND: %s\n", name.UTF8String ?: "?");
    return f;
}
static id hk_ms_newFuncConst(id self, SEL c, NSString *name, MTLFunctionConstantValues *vals, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_newFuncConst(id self, SEL c, NSString *name, MTLFunctionConstantValues *vals, NSError **err) {
    NSError * __autoreleasing localErr = nil;
    id f = g_hk_oFuncConst ? g_hk_oFuncConst(self, c, name, vals, err ? err : &localErr) : nil;
    NSError *e = (err && *err) ? *err : localErr;
    if (!f) fprintf(stderr, "[HKMetal] library function(const) NOT FOUND: %s%s%s\n", name.UTF8String ?: "?",
                    e ? " -- " : "", e ? (e.localizedDescription.UTF8String ?: "") : "");
    return f;
}
static id hk_ms_newFuncDesc(id self, SEL c, MTLFunctionDescriptor *desc, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_newFuncDesc(id self, SEL c, MTLFunctionDescriptor *desc, NSError **err) {
    id f = g_hk_oFuncDesc ? g_hk_oFuncDesc(self, c, desc, err) : nil;
    if (!f) fprintf(stderr, "[HKMetal] library function descriptor NOT FOUND: %s%s%s\n", desc.name.UTF8String ?: "?",
                        (err && *err) ? " -- " : "", (err && *err) ? ((*err).localizedDescription.UTF8String ?: "") : "");
    return f;
}

static void hk_ms_watch_library_class(Class L) {
    Method m = class_getInstanceMethod(L, NSSelectorFromString(@"newFunctionWithName:"));
    if (m && !g_hk_oFuncName) {
        g_hk_oFuncName = (HKNewFuncNameFn)method_getImplementation(m);
        method_setImplementation(m, (IMP)hk_ms_newFunc);
        fprintf(stderr, "[HKMetal] watching library class %s\n", class_getName(L));
    }
    Method mc = class_getInstanceMethod(L, NSSelectorFromString(@"newFunctionWithName:constantValues:error:"));
    if (mc && !g_hk_oFuncConst) {
        g_hk_oFuncConst = (HKNewFuncConstFn)method_getImplementation(mc);
        method_setImplementation(mc, (IMP)hk_ms_newFuncConst);
    }
    Method md = class_getInstanceMethod(L, NSSelectorFromString(@"newFunctionWithDescriptor:error:"));
    if (md && !g_hk_oFuncDesc) {
        g_hk_oFuncDesc = (HKNewFuncDescFn)method_getImplementation(md);
        method_setImplementation(md, (IMP)hk_ms_newFuncDesc);
    }
}

/* Compiles finish on several threads at once; a second install would save our own hook as the original and recurse. */
static void hk_ms_watch_library(id lib) {
    if (!lib) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ hk_ms_watch_library_class(object_getClass(lib)); });
}

static void hk_ms_report_library(const char *what, id lib, NSError *err, NSString *detail) {
    if (lib) {
        hk_ms_watch_library(lib);
        fprintf(stderr, "[HKMetal] %s OK%s%s\n", what, detail.length ? " " : "", detail.length ? detail.UTF8String : "");
    } else {
        fprintf(stderr, "[HKMetal] %s FAILED%s%s%s%s\n", what, detail.length ? " " : "", detail.length ? detail.UTF8String : "",
                err ? " -- " : "", err ? (err.localizedDescription.UTF8String ?: "") : "");
    }
}

/* macOS MSL 2.1-2.3 includes SIMD-group reductions (simd_min, simd_max, simd_or, simd_and, simd_xor,
   simd_sum, simd_product, simd_prefix_*) that iOS/iPadOS Metal only exposes starting in MSL 2.4+.
   Upgrade explicit <2.4 compile options so macOS shaders (such as Blender EEVEE) compile cleanly. */
static MTLCompileOptions *hk_ms_fixCompileOptions(MTLCompileOptions *o, MTLLanguageVersion minVer) {
    if (!o) return nil;
    if (o.languageVersion == 0 || o.languageVersion >= minVer) return o;
    MTLCompileOptions *opts = [o copy];
    opts.languageVersion = minVer;
    return opts;
}

/* "ray_data" is an address space keyword from MSL 2.3 on, and a plain name to a source written for an older version
   (Blender's eevee_raytracing_denoise_spatial has a variable of that name), which hk_ms_fixCompileOptions moves past
   2.3. Rename it there; the same length keeps the columns of compile errors right. o is the caller's own options. */
static NSString *hk_ms_fixSource(NSString *src, MTLCompileOptions *o) {
    if (!src || !o || o.languageVersion == 0 || o.languageVersion >= MTLLanguageVersion2_3) return src;
    if ([src rangeOfString:@"ray_data"].location == NSNotFound) return src;
    NSRegularExpression *word = [NSRegularExpression regularExpressionWithPattern:@"(?<![A-Za-z0-9_])ray_data(?![A-Za-z0-9_])"
                                                                          options:0 error:NULL];
    NSRange all = NSMakeRange(0, src.length);
    if (![word numberOfMatchesInString:src options:0 range:all]) return src;
    NSString *fixed = [word stringByReplacingMatchesInString:src options:0 range:all withTemplate:@"ray_dat_"];
    fprintf(stderr, "[HKMetal] renamed \"ray_data\" (a keyword since MSL 2.3) in shader source (%lu chars)\n",
            (unsigned long)src.length);
    return fixed;
}

static void hk_ms_log_msl_bump(MTLCompileOptions *o, MTLCompileOptions *opts) {
    if (!o || !opts || o.languageVersion == opts.languageVersion) return;
    static _Atomic int bumped;
    if (atomic_fetch_add(&bumped, 1) < 5)
        fprintf(stderr, "[HKMetal] raised shader MSL version 0x%lx -> 0x%lx for iPadOS SIMD compat\n",
                (unsigned long)o.languageVersion, (unsigned long)opts.languageVersion);
}

/* Options for a second attempt at MSL 3.1 after a failed compile, or nil when a retry would change nothing. */
static MTLCompileOptions *hk_ms_retryCompileOptions(MTLCompileOptions *opts) {
    MTLCompileOptions *r = hk_ms_fixCompileOptions(opts, MTLLanguageVersion3_1);
    return r == opts ? nil : r;
}

/* The retry's error is only logged: the caller gets the first attempt's, which is about the version it asked for. */
static void hk_ms_report_retry(const char *what, id lib, NSError *err, MTLCompileOptions *opts, NSUInteger len) {
    fprintf(stderr, "[HKMetal] %s retry msl=0x%lx %s (%lu chars)%s%s\n", what,
            (unsigned long)opts.languageVersion, lib ? "OK" : "FAILED", (unsigned long)len,
            !lib && err ? " -- " : "", !lib && err ? (err.localizedDescription.UTF8String ?: "") : "");
}

static id hk_ms_defaultLib(id self, SEL c) NS_RETURNS_RETAINED;
static id hk_ms_defaultLib(id self, SEL c) {
    id r = g_hk_oDefaultLib ? g_hk_oDefaultLib(self, c) : nil;
    hk_ms_report_library("newDefaultLibrary", r, nil, nil);
    return r;
}
static id hk_ms_defaultLibBundle(id self, SEL c, NSBundle *b, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_defaultLibBundle(id self, SEL c, NSBundle *b, NSError **err) {
    id r = g_hk_oDefaultLibBundle ? g_hk_oDefaultLibBundle(self, c, b, err) : nil;
    hk_ms_report_library("newDefaultLibraryWithBundle", r, r || !err ? nil : *err, b.bundlePath);
    return r;
}
static id hk_ms_libSource(id self, SEL c, NSString *src, MTLCompileOptions *o, NSError * __autoreleasing *err) NS_RETURNS_RETAINED;
static id hk_ms_libSource(id self, SEL c, NSString *src, MTLCompileOptions *o, NSError * __autoreleasing *err) {
    static dispatch_semaphore_t sem;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sem = dispatch_semaphore_create(2); });
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    id r = nil;
    NSError *savedErr = nil;
    @autoreleasepool {
        MTLCompileOptions *opts = hk_ms_fixCompileOptions(o, MTLLanguageVersion2_4);
        NSError * __autoreleasing callErr = nil;
        hk_ms_log_msl_bump(o, opts);
        NSString *text = hk_ms_fixSource(src, o);
        fprintf(stderr, "[HKMetal] compile source begin (%lu chars)\n", (unsigned long)src.length);
        r = g_hk_oLibSource ? g_hk_oLibSource(self, c, text, opts, &callErr) : nil;
        MTLCompileOptions *retry = r ? nil : hk_ms_retryCompileOptions(opts);
        if (retry && g_hk_oLibSource) {
            NSError * __autoreleasing retryErr = nil;
            r = g_hk_oLibSource(self, c, text, retry, &retryErr);
            hk_ms_report_retry("newLibraryWithSource", r, retryErr, retry, src.length);
            if (r) callErr = retryErr;
        }
        savedErr = callErr;
        hk_ms_report_library("newLibraryWithSource", r, r ? nil : savedErr,
                             [NSString stringWithFormat:@"(%lu chars)", (unsigned long)src.length]);
    }
    dispatch_semaphore_signal(sem);
    if (err) *err = savedErr;
    return r;
}
static void hk_ms_libSourceAsync(id self, SEL c, NSString *src, MTLCompileOptions *o, MTLNewLibraryCompletionHandler handler) {
    if (!g_hk_oLibSourceAsync) {
        if (handler) handler(nil, nil);
        return;
    }
    if (!handler) {
        g_hk_oLibSourceAsync(self, c, src, o, handler);
        return;
    }
    static const char *what = "newLibraryWithSource(async)";
    MTLCompileOptions *opts = hk_ms_fixCompileOptions(o, MTLLanguageVersion2_4);
    hk_ms_log_msl_bump(o, opts);
    /* The caller may change its source or options once this returns, before the retry reads them. */
    NSString *text = [hk_ms_fixSource(src, o) copy];
    MTLCompileOptions *retry = hk_ms_retryCompileOptions(opts);
    NSString *detail = [NSString stringWithFormat:@"(%lu chars)", (unsigned long)text.length];
    g_hk_oLibSourceAsync(self, c, text, opts, ^(id<MTLLibrary> lib, NSError *err) {
        if (lib || !retry) {
            hk_ms_report_library(what, lib, lib ? nil : err, detail);
            handler(lib, err);
            return;
        }
        g_hk_oLibSourceAsync(self, c, text, retry, ^(id<MTLLibrary> lib2, NSError *err2) {
            hk_ms_report_retry(what, lib2, err2, retry, text.length);
            hk_ms_report_library(what, lib2, lib2 ? nil : err, detail);
            handler(lib2, lib2 ? err2 : err);
        });
    });
}
static int hk_ms_guest_caller(void *ra) { return tl_image_containing(ra) != NULL; }

static NSMutableData *hk_ms_dispatch_copy(dispatch_data_t data) {
    if (!data) return nil;
    const void *ptr = NULL;
    size_t len = 0;
    dispatch_data_t map = dispatch_data_create_map(data, &ptr, &len);
    if (!map) return nil;
    NSMutableData *copy = (ptr && len) ? [NSMutableData dataWithBytes:ptr length:len] : [NSMutableData data];
    (void)map;
    return copy;
}

/* A macOS metallib (or one from a newer SDK than this Metal loads) relabelled as an iOS 17 library (HKMetallib.m,
   Henge's devices/metallib.c): header and function tags, and each function's bitcode target triple and hash.
   Stage 2 handles macOS 15/AIR 2.7 libraries; stage 3 also lowers the AIR and Metal version metadata. */
static id hk_ms_libdata_relabelled(id self, NSData *bytes, NSError **out_err, int *out_stage) {
    if (!g_hk_oLibData || !bytes) return nil;
    SEL sel = NSSelectorFromString(@"newLibraryWithData:error:");
    for (int stage = 2; stage <= 3; stage++) {
        NSMutableData *try = [bytes mutableCopy];
        const char *why = NULL;
        int changed = hv_metallib_relabel(try.mutableBytes, try.length, stage, &why);
        if (changed <= 0) {
            if (stage == 2)
                fprintf(stderr, "[HKMetal] metallib relabel stage 2 skipped: %s\n", why ? why : "not a macOS metallib");
            continue;
        }
        NSError *e = nil;
        dispatch_data_t dd = dispatch_data_create(try.bytes, try.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id lib = g_hk_oLibData(self, sel, dd, &e);
        if (lib) {
            if (out_stage) *out_stage = stage;
            return lib;
        }
        fprintf(stderr, "[HKMetal] metallib relabel stage %d load failed: %s\n", stage,
                e.localizedDescription.UTF8String ?: "?");
        if (out_err) *out_err = e;
    }
    return nil;
}

static id hk_ms_libFile(id self, SEL c, NSString *path, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_libFile(id self, SEL c, NSString *path, NSError **err) {
    NSError *e = nil;
    id r = g_hk_oLibFile ? g_hk_oLibFile(self, c, path, &e) : nil;
    int stage = 0;
    if (!r && path && hk_ms_guest_caller(__builtin_return_address(0))) {
        NSData *bytes = [NSData dataWithContentsOfFile:path];
        if (bytes) r = hk_ms_libdata_relabelled(self, bytes, &e, &stage);
    }
    if (!r && err) *err = e;
    if (r)
        hk_ms_report_library("newLibraryWithFile", r, nil,
                             stage ? [NSString stringWithFormat:@"%@ (relabelled for iOS, stage %d)", path, stage] : path);
    else
        hk_ms_report_library("newLibraryWithFile", nil, e, path);
    return r;
}
static id hk_ms_libURL(id self, SEL c, NSURL *url, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_libURL(id self, SEL c, NSURL *url, NSError **err) {
    NSError *e = nil;
    id r = g_hk_oLibURL ? g_hk_oLibURL(self, c, url, &e) : nil;
    int stage = 0;
    if (!r && url && hk_ms_guest_caller(__builtin_return_address(0))) {
        NSData *bytes = [NSData dataWithContentsOfURL:url];
        if (bytes) r = hk_ms_libdata_relabelled(self, bytes, &e, &stage);
    }
    NSString *detail = url.path ?: url.absoluteString;
    if (!r && err) *err = e;
    if (r)
        hk_ms_report_library("newLibraryWithURL", r, nil,
                             stage ? [NSString stringWithFormat:@"%@ (relabelled for iOS, stage %d)", detail, stage] : detail);
    else
        hk_ms_report_library("newLibraryWithURL", nil, e, detail);
    return r;
}
static id hk_ms_libData(id self, SEL c, dispatch_data_t data, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_libData(id self, SEL c, dispatch_data_t data, NSError **err) {
    NSError *e = nil;
    size_t len = data ? dispatch_data_get_size(data) : 0;
    id r = g_hk_oLibData ? g_hk_oLibData(self, c, data, &e) : nil;
    int stage = 0;
    if (!r && data && hk_ms_guest_caller(__builtin_return_address(0))) {
        NSMutableData *bytes = hk_ms_dispatch_copy(data);
        if (bytes.length >= 88) r = hk_ms_libdata_relabelled(self, bytes, &e, &stage);
    }
    if (!r && err) *err = e;
    if (r)
        hk_ms_report_library("newLibraryWithData", r, nil,
                             [NSString stringWithFormat:@"(%zu bytes%s)", len, stage ? ", relabelled for iOS" : ""]);
    else
        hk_ms_report_library("newLibraryWithData", nil, e, [NSString stringWithFormat:@"(%zu bytes)", len]);
    return r;
}
static id hk_ms_libDesc(id self, SEL c, id d, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_libDesc(id self, SEL c, id d, NSError **err) {
    id r = g_hk_oLibDesc ? g_hk_oLibDesc(self, c, d, err) : nil;
    hk_ms_report_library("newLibraryWithDescriptor", r, r || !err ? nil : *err, nil);
    return r;
}

static void hk_ms_check_pipe(MTLRenderPipelineDescriptor *d, const char *what) {
    if (!d) return;
    MTLPixelFormat df = hk_ms_fixPixelFormat(d.depthAttachmentPixelFormat);
    if (df != d.depthAttachmentPixelFormat) d.depthAttachmentPixelFormat = df;
    MTLPixelFormat sf = hk_ms_fixPixelFormat(d.stencilAttachmentPixelFormat);
    if (sf != d.stencilAttachmentPixelFormat) d.stencilAttachmentPixelFormat = sf;
    id vf = d.vertexFunction, ff = d.fragmentFunction;
    if (!vf || !ff)
        fprintf(stderr, "[HKMetal] %s with nil function: label=%s vertex=%s fragment=%s\n", what,
                d.label.UTF8String ?: "", vf ? "yes" : "NIL", ff ? "yes" : "NIL");
}
static id hk_ms_newPipeErr(id self, SEL c, MTLRenderPipelineDescriptor *d, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_newPipeErr(id self, SEL c, MTLRenderPipelineDescriptor *d, NSError **err) {
    hk_ms_check_pipe(d, "newRenderPipelineStateWithDescriptor:error:");
    NSError * __autoreleasing localErr = nil;
    id p = g_hk_oPipeErr ? g_hk_oPipeErr(self, c, d, err ? err : &localErr) : nil;
    NSError *e = (err && *err) ? *err : localErr;
    if (!p)
        fprintf(stderr, "[HKMetal] PSO(err) FAILED label=%s err=%s\n", d.label.UTF8String ?: "",
                e ? (e.localizedDescription.UTF8String ?: "") : "(none)");
    return p;
}
/* reflection is an out-parameter (MTLAutoreleasedRenderPipelineReflection *), not an object: keep it out of ARC. */
static id hk_ms_newPipeRefl(id self, SEL c, MTLRenderPipelineDescriptor *d, NSUInteger o, void *refl, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_newPipeRefl(id self, SEL c, MTLRenderPipelineDescriptor *d, NSUInteger o, void *refl, NSError **err) {
    static _Atomic int calls;
    int n = atomic_fetch_add(&calls, 1);
    if (n < 120)
        fprintf(stderr, "[HKMetal] PSO begin label=%s vertex=%s fragment=%s\n",
                d.label.UTF8String ?: "", d.vertexFunction ? "yes" : "NIL", d.fragmentFunction ? "yes" : "NIL");
    hk_ms_check_pipe(d, "newRenderPipelineStateWithDescriptor:options:reflection:error:");
    NSError * __autoreleasing localErr = nil;
    id p = g_hk_oPipeRefl ? g_hk_oPipeRefl(self, c, d, o, refl, err ? err : &localErr) : nil;
    NSError *e = (err && *err) ? *err : localErr;
    if (n < 120 || !p)
        fprintf(stderr, "[HKMetal] PSO end label=%s ok=%d%s%s\n", d.label.UTF8String ?: "", p != nil,
                e ? " err=" : "", e ? (e.localizedDescription.UTF8String ?: "") : "");
    return p;
}
static id hk_ms_newCompFnErr(id self, SEL c, id fn, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_newCompFnErr(id self, SEL c, id fn, NSError **err) {
    NSError * __autoreleasing localErr = nil;
    id p = g_hk_oCompFnErr ? g_hk_oCompFnErr(self, c, fn, err ? err : &localErr) : nil;
    NSError *e = (err && *err) ? *err : localErr;
    if (!p)
        fprintf(stderr, "[HKMetal] compute PSO(fn) FAILED name=%s err=%s\n",
                [fn respondsToSelector:@selector(name)] ? ([(id<MTLFunction>)fn name].UTF8String ?: "") : "",
                e ? (e.localizedDescription.UTF8String ?: "") : "(none)");
    return p;
}
static id hk_ms_newCompDescRefl(id self, SEL c, MTLComputePipelineDescriptor *d, NSUInteger o, void *refl, NSError **err) NS_RETURNS_RETAINED;
static id hk_ms_newCompDescRefl(id self, SEL c, MTLComputePipelineDescriptor *d, NSUInteger o, void *refl, NSError **err) {
    NSError * __autoreleasing localErr = nil;
    id p = g_hk_oCompDescRefl ? g_hk_oCompDescRefl(self, c, d, o, refl, err ? err : &localErr) : nil;
    NSError *e = (err && *err) ? *err : localErr;
    if (!p)
        fprintf(stderr, "[HKMetal] compute PSO(desc) FAILED label=%s fn=%s err=%s\n",
                d.label.UTF8String ?: "", d.computeFunction.name.UTF8String ?: "NIL",
                e ? (e.localizedDescription.UTF8String ?: "") : "(none)");
    return p;
}

typedef BOOL (*HKSupportsFamilyFn)(id, SEL, NSInteger);
static HKSupportsFamilyFn g_hk_oSupportsFamily;

/* Blender requires MTLGPUFamilyMac2 in metal_is_supported() and capabilities_init(); an iPad's Apple GPU reports
   Apple families only, so the guest sees NO and Blender falls back to the Dummy backend (no storage buffers,
   crash in DebugDraw). Answer Mac/MacCatalyst families YES for guest callers; the hardware is the same M1 GPU. */
static BOOL hk_ms_supportsFamily(id self, SEL c, NSInteger family) {
    BOOL real = g_hk_oSupportsFamily ? g_hk_oSupportsFamily(self, c, family) : NO;
    if (real) return YES;
    if (tl_image_containing(__builtin_return_address(0)) == NULL) return NO;
    if (family == 2001 || family == 2002 || family == 4001 || family == 4002) {
        static int said;
        if (__atomic_exchange_n(&said, 1, __ATOMIC_RELAXED) == 0)
            fprintf(stderr, "[HKMetal] guest supportsFamily %ld (Mac family) -> YES\n", (long)family);
        return YES;
    }
    return NO;
}

typedef BOOL (*HKSupportsBaryFn)(id, SEL);
static HKSupportsBaryFn g_hk_oSupportsBary;
static BOOL hk_ms_supportsBary(id self, SEL c) {
    BOOL real = g_hk_oSupportsBary ? g_hk_oSupportsBary(self, c) : NO;
    if (real) return YES;
    if (tl_image_containing(__builtin_return_address(0)) != NULL) return YES;
    return NO;
}

/* Count each Metal drawable handed to a guest window layer as one presented frame. Guest windows live under
   MacScreenUIView's named stage layer; host SwiftUI/Metal layers are not counted (and never touch the loader's
   image list). */
typedef id (*HKNextDrawableFn)(id, SEL);
static HKNextDrawableFn g_hk_oNextDrawable;
static id hk_ms_nextDrawable(id self, SEL c) {
    CAMetalLayer *ml = (CAMetalLayer *)self;
    BOOL onStage = NO;
    CALayer *l = ml;
    for (int i = 0; l && i < 32; i++, l = l.superlayer) {
        if ([l.name isEqualToString:@"MacScreenStage"]) {
            onStage = YES;
            break;
        }
    }
    if (onStage && (ml.drawableSize.width <= 0 || ml.drawableSize.height <= 0) &&
        ml.bounds.size.width > 0 && ml.bounds.size.height > 0) {
        CGFloat sc = ml.contentsScale > 0 ? ml.contentsScale : 1.0;
        ml.drawableSize = CGSizeMake(ml.bounds.size.width * sc, ml.bounds.size.height * sc);
    }
    id d = g_hk_oNextDrawable ? g_hk_oNextDrawable(self, c) : nil;
    if (onStage) {
        static int logged = 0;
        if (logged < 5) {
            logged++;
            fprintf(stderr, "[HKMetal] nextDrawable #%d ok=%d frame=%.0fx%.0f drawable=%.0fx%.0f scale=%.1f hidden=%d\n",
                    logged, d != nil, ml.frame.size.width, ml.frame.size.height,
                    ml.drawableSize.width, ml.drawableSize.height, ml.contentsScale, (int)ml.hidden);
        }
        if (d) henge_tl_frame_tick();
    }
    return d;
}

static void hk_install_mac_metal_compat(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            if (!dev) {
                fprintf(stderr, "[HKMetal] no Metal device; compat skipped\n");
                return;
            }
            Class D = object_getClass(dev);

            /* Probe concrete private Metal subclasses BEFORE replacing new* IMPs. */
            id<MTLBuffer> buf = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
            Class B = buf ? object_getClass(buf) : Nil;

            MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
            hd.size = 1u << 16;
            hd.storageMode = MTLStorageModePrivate;
            id<MTLHeap> h = [dev newHeapWithDescriptor:hd];
            Class H = h ? object_getClass(h) : Nil;

            id<MTLBuffer> probeBuf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
            Class BUF = probeBuf ? object_getClass(probeBuf) : Nil;
            if (BUF) {
                SEL dmrSel = NSSelectorFromString(@"didModifyRange:");
                Method bm = class_getInstanceMethod(BUF, dmrSel);
                if (bm) method_setImplementation(bm, (IMP)hk_ms_didModifyRange);
                else class_addMethod(BUF, dmrSel, (IMP)hk_ms_didModifyRange, "v@:{_NSRange=QQ}");
            }

            Class BL = Nil, RE = Nil, SE = Nil, CE = Nil, AE = Nil, TEX = Nil, CB = Nil;
            id<MTLCommandQueue> q = [dev newCommandQueue];
            id<MTLCommandBuffer> cb = q ? [q commandBuffer] : nil;
            if (cb) {
                CB = object_getClass(cb);
                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                if (bl) { BL = object_getClass(bl); [bl endEncoding]; }
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                if (ce) { CE = object_getClass(ce); [ce endEncoding]; }
                if ([dev supportsRaytracing]) {
                    id<MTLAccelerationStructureCommandEncoder> ae = [cb accelerationStructureCommandEncoder];
                    if (ae) { AE = object_getClass(ae); [ae endEncoding]; }
                }

                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                              width:4
                                                                                             height:4
                                                                                          mipmapped:NO];
                td.usage = MTLTextureUsageRenderTarget;
                td.storageMode = MTLStorageModePrivate;
                id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
                if (tex) {
                    TEX = object_getClass(tex);
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = tex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                    if (re) { RE = object_getClass(re); [re endEncoding]; }
                    id<MTLParallelRenderCommandEncoder> pe = [cb parallelRenderCommandEncoderWithDescriptor:rp];
                    if (pe) {
                        id<MTLRenderCommandEncoder> se = [pe renderCommandEncoder];
                        if (se) { SE = object_getClass(se); [se endEncoding]; }
                        [pe endEncoding];
                    }
                }
                [cb commit];
            }

            hk_ms_absorb_missing(D);
            hk_ms_absorb_missing(BUF);
            hk_ms_absorb_missing(TEX);
            hk_ms_absorb_missing(H);
            hk_ms_absorb_missing(CB);
            hk_ms_absorb_missing(BL);
            hk_ms_absorb_missing(RE);
            hk_ms_absorb_missing(SE);
            hk_ms_absorb_missing(CE);
            hk_ms_absorb_missing(AE);

            Method m;
            if ((m = class_getInstanceMethod(D, @selector(newBufferWithLength:options:))))
                g_hk_oBufLen = method_setImplementation(m, (IMP)hk_ms_bufLen);
            if ((m = class_getInstanceMethod(D, @selector(newBufferWithBytes:length:options:))))
                g_hk_oBufBytes = method_setImplementation(m, (IMP)hk_ms_bufBytes);
            if ((m = class_getInstanceMethod(D, @selector(newBufferWithBytesNoCopy:length:options:deallocator:))))
                g_hk_oNoCopy = method_setImplementation(m, (IMP)hk_ms_noCopy);
            if ((m = class_getInstanceMethod(D, @selector(newTextureWithDescriptor:))))
                g_hk_oTex = method_setImplementation(m, (IMP)hk_ms_tex);
            if ((m = class_getInstanceMethod(D, @selector(newHeapWithDescriptor:))))
                g_hk_oHeap = method_setImplementation(m, (IMP)hk_ms_newHeap);
            if ((m = class_getInstanceMethod(D, @selector(newSamplerStateWithDescriptor:))))
                g_hk_oSampler = method_setImplementation(m, (IMP)hk_ms_sampler);
            if (BUF) {
                if ((m = class_getInstanceMethod(BUF, @selector(newTextureWithDescriptor:offset:bytesPerRow:))))
                    g_hk_oBufTex = method_setImplementation(m, (IMP)hk_ms_bufTex);
            }
            if (TEX) {
                if ((m = class_getInstanceMethod(TEX, @selector(newTextureViewWithPixelFormat:))))
                    g_hk_oTexView1 = method_setImplementation(m, (IMP)hk_ms_texView1);
                if ((m = class_getInstanceMethod(TEX, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:))))
                    g_hk_oTexView4 = method_setImplementation(m, (IMP)hk_ms_texView4);
                if ((m = class_getInstanceMethod(TEX, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:))))
                    g_hk_oTexView5 = method_setImplementation(m, (IMP)hk_ms_texView5);
            }
            if (H) {
                if ((m = class_getInstanceMethod(H, @selector(newBufferWithLength:options:))))
                    g_hk_oHeapBuf = method_setImplementation(m, (IMP)hk_ms_heapBuf);
                if ((m = class_getInstanceMethod(H, @selector(newTextureWithDescriptor:))))
                    g_hk_oHeapTex = method_setImplementation(m, (IMP)hk_ms_heapTex);
            }

            fprintf(stderr, "[HKMetal] device probe: unified=%d argbuf=%lu bary=%d mac2=%d\n",
                    (int)dev.hasUnifiedMemory, (unsigned long)dev.argumentBuffersSupport,
                    (int)[dev supportsShaderBarycentricCoordinates], (int)[dev supportsFamily:(MTLGPUFamily)2002]);
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"supportsFamily:")))) {
                g_hk_oSupportsFamily = (HKSupportsFamilyFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_supportsFamily);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"supportsShaderBarycentricCoordinates")))) {
                g_hk_oSupportsBary = (HKSupportsBaryFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_supportsBary);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newDefaultLibrary")))) {
                g_hk_oDefaultLib = (HKNewVoidFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_defaultLib);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newDefaultLibraryWithBundle:error:")))) {
                g_hk_oDefaultLibBundle = (HKNewBundleFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_defaultLibBundle);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newLibraryWithSource:options:error:")))) {
                g_hk_oLibSource = (HKNewSourceFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_libSource);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newLibraryWithSource:options:completionHandler:")))) {
                g_hk_oLibSourceAsync = (HKNewSourceAsyncFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_libSourceAsync);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newLibraryWithFile:error:")))) {
                g_hk_oLibFile = (HKNewFileFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_libFile);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newLibraryWithURL:error:")))) {
                g_hk_oLibURL = (HKNewURLFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_libURL);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newLibraryWithData:error:")))) {
                g_hk_oLibData = (HKNewDataFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_libData);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newLibraryWithDescriptor:error:")))) {
                g_hk_oLibDesc = (HKNewDescErrFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_libDesc);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newRenderPipelineStateWithDescriptor:error:")))) {
                g_hk_oPipeErr = (HKNewPipeErrFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_newPipeErr);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newRenderPipelineStateWithDescriptor:options:reflection:error:")))) {
                g_hk_oPipeRefl = (HKNewPipeReflFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_newPipeRefl);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newComputePipelineStateWithFunction:error:")))) {
                g_hk_oCompFnErr = (HKNewCompFnErrFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_newCompFnErr);
            }
            if ((m = class_getInstanceMethod(D, NSSelectorFromString(@"newComputePipelineStateWithDescriptor:options:reflection:error:")))) {
                g_hk_oCompDescRefl = (HKNewCompDescReflFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_newCompDescRefl);
            }

            hk_ms_add(D, NSSelectorFromString(@"isDepth24Stencil8PixelFormatSupported"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(D, NSSelectorFromString(@"depth24Stencil8PixelFormatSupported"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(D, NSSelectorFromString(@"isHeadless"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(D, NSSelectorFromString(@"headless"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(D, NSSelectorFromString(@"isLowPower"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(D, NSSelectorFromString(@"isRemovable"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(D, NSSelectorFromString(@"recommendedMaxWorkingSetSize"), (IMP)hk_ms_recommendedMaxWorkingSetSize, "Q@:");
            hk_ms_add(D, NSSelectorFromString(@"setShouldMaximizeConcurrentCompilation:"), (IMP)hk_ms_setMaximize, "v@:B");
            hk_ms_add(D, NSSelectorFromString(@"shouldMaximizeConcurrentCompilation"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(B, NSSelectorFromString(@"didModifyRange:"), (IMP)hk_ms_nopRange, "v@:{_NSRange=QQ}");
            hk_ms_add(BL, NSSelectorFromString(@"synchronizeResource:"), (IMP)hk_ms_nop1, "v@:@");
            hk_ms_add(BL, NSSelectorFromString(@"synchronizeTexture:slice:level:"), (IMP)hk_ms_nopSync3, "v@:@QQ");
            hk_ms_add(RE, NSSelectorFromString(@"textureBarrier"), (IMP)hk_ms_textureBarrier, "v@:");
            hk_ms_add(SE, NSSelectorFromString(@"textureBarrier"), (IMP)hk_ms_textureBarrier, "v@:");

            Class L = CAMetalLayer.class, CL = CALayer.class;
            if ((m = class_getInstanceMethod(L, NSSelectorFromString(@"nextDrawable"))) && !g_hk_oNextDrawable) {
                g_hk_oNextDrawable = (HKNextDrawableFn)method_getImplementation(m);
                method_setImplementation(m, (IMP)hk_ms_nextDrawable);
            }
            hk_ms_add(L, NSSelectorFromString(@"setDisplaySyncEnabled:"), (IMP)hk_ms_nopB, "v@:B");
            hk_ms_add(L, NSSelectorFromString(@"displaySyncEnabled"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(L, NSSelectorFromString(@"setWantsExtendedDynamicRangeContent:"), (IMP)hk_ms_nopB, "v@:B");
            hk_ms_add(L, NSSelectorFromString(@"wantsExtendedDynamicRangeContent"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(CL, NSSelectorFromString(@"setAutoresizingMask:"), (IMP)hk_ms_nopU, "v@:I");
            hk_ms_add(CL, NSSelectorFromString(@"filter"), (IMP)hk_ms_nil, "@@:");

            Class P = NSProcessInfo.class;
            for (NSString *sel in @[ @"disableSuddenTermination", @"enableSuddenTermination" ])
                hk_ms_add(P, NSSelectorFromString(sel), (IMP)hk_ms_nop, "v@:");
            for (NSString *sel in @[ @"disableAutomaticTermination:", @"enableAutomaticTermination:" ])
                hk_ms_add(P, NSSelectorFromString(sel), (IMP)hk_ms_nop1, "v@:@");
            hk_ms_add(P, NSSelectorFromString(@"setAutomaticTerminationSupportEnabled:"), (IMP)hk_ms_nopB, "v@:B");
            hk_ms_add(P, NSSelectorFromString(@"automaticTerminationSupportEnabled"), (IMP)hk_ms_no, "B@:");
            hk_ms_add(P, NSSelectorFromString(@"userName"), (IMP)hk_ms_userName, "@@:");
            hk_ms_add(P, NSSelectorFromString(@"fullUserName"), (IMP)hk_ms_userName, "@@:");
        }
    });
}

__attribute__((constructor)) static void hk_mac_metal_compat_ctor(void) {
    hk_install_mac_metal_compat();
}
#endif

NSArray *hk_MTLCopyAllDevices(void) __asm__("_MTLCopyAllDevices") NS_RETURNS_RETAINED;
NSArray *hk_MTLCopyAllDevices(void) {
#if TARGET_OS_IPHONE
    hk_install_mac_metal_compat();
#endif
    id device = MTLCreateSystemDefaultDevice();
    return device ? @[ device ] : @[];
}
HK_FN(void, MTLRemoveDeviceObserver, (id observer)) { (void)observer; }

NSArray *hk_MTLCopyAllDevicesWithObserver(__strong id *observer, id handler) __asm__("_MTLCopyAllDevicesWithObserver")
    NS_RETURNS_RETAINED;
NSArray *hk_MTLCopyAllDevicesWithObserver(__strong id *observer, id handler) {
#if TARGET_OS_IPHONE
    hk_install_mac_metal_compat();
#endif
    if (observer) *observer = nil;
    id device = MTLCreateSystemDefaultDevice();
    return device ? @[ device ] : @[];
}
HK_NSSTRING(MTLDeviceWasRemovedNotification, "MTLDeviceWasRemoved");
HK_NSSTRING(MTLDeviceRemovalRequestedNotification, "MTLDeviceRemovalRequested");

/* Every face of a family (the collection is taken to be all fonts, as CTFontCollectionCreateFromAvailableFonts's). */
HK_FN(CFArrayRef, CTFontCollectionCreateMatchingFontDescriptorsForFamily, (CFTypeRef collection, CFStringRef family,
                                                                          CFDictionaryRef options)) {
    if (!family) return NULL;
    const void *key = kCTFontFamilyNameAttribute;
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, &key, (const void **)&family, 1, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CTFontDescriptorRef d = CTFontDescriptorCreateWithAttributes(attrs);
    CFSetRef mandatory = CFSetCreate(NULL, &key, 1, &kCFTypeSetCallBacks);
    CFArrayRef r = CTFontDescriptorCreateMatchingFontDescriptors(d, mandatory);
    CFRelease(mandatory);
    CFRelease(d);
    CFRelease(attrs);
    return r;
}

HK_FN(OSStatus, AudioHardwareCreateProcessTap, (void *description, uint32_t *outTap)) {
    if (outTap) *outTap = 0; /* kAudioObjectUnknown */
    return kHKUnsupportedOperation;
}
HK_FN(OSStatus, AudioHardwareDestroyProcessTap, (uint32_t tap)) { return kHKUnsupportedOperation; }
HK_FN(OSStatus, CMIOObjectGetPropertyData, (uint32_t object, const void *address, uint32_t qualifierSize, const void *qualifier,
                                            uint32_t dataSize, uint32_t *dataUsed, void *data)) {
    if (dataUsed) *dataUsed = 0;
    return kHKUnsupportedOperation;
}

/* ================================================================ Security: persistent macOS Keychain shim */

#define SEC_OUT(p) \
    do { \
        if (p) *(p) = NULL; \
    } while (0)

enum {
    kHKErrSecDuplicateItem = -25299,
};

static NSString *hk_keychain_path(void) {
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *dir = docs.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"MacRunnerKeychain.plist"];
}

static NSMutableDictionary<NSString *, NSData *> *hk_keychain_store(void) {
    static NSMutableDictionary<NSString *, NSData *> *store = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *loaded = [NSDictionary dictionaryWithContentsOfFile:hk_keychain_path()];
        store = loaded ? [loaded mutableCopy] : [NSMutableDictionary new];
    });
    return store;
}

static void hk_keychain_save(void) {
    NSMutableDictionary<NSString *, NSData *> *store = hk_keychain_store();
    [store writeToFile:hk_keychain_path() atomically:YES];
}

static NSString *hk_keychain_key(uint32_t serviceLen, const char *service, uint32_t accountLen, const char *account) {
    NSString *s = (service && serviceLen) ? [[NSString alloc] initWithBytes:service length:serviceLen encoding:NSUTF8StringEncoding] : @"";
    NSString *a = (account && accountLen) ? [[NSString alloc] initWithBytes:account length:accountLen encoding:NSUTF8StringEncoding] : @"";
    return [NSString stringWithFormat:@"%@\x1f%@", s ?: @"", a ?: @""];
}

static CFTypeRef hk_keychain_default_ref(void) {
    return CFStringCreateCopy(NULL, CFSTR("MacRunnerDefaultKeychain"));
}

HK_FN(OSStatus, SecKeychainCopyDefault, (void **keychain)) {
    if (keychain) *keychain = (void *)hk_keychain_default_ref();
    return 0;
}
HK_FN(OSStatus, SecKeychainCopyDomainDefault, (uint32_t domain, void **keychain)) {
    (void)domain;
    if (keychain) *keychain = (void *)hk_keychain_default_ref();
    return 0;
}
HK_FN(OSStatus, SecKeychainCopySearchList, (CFArrayRef *searchList)) {
    if (searchList) {
        CFTypeRef kc = hk_keychain_default_ref();
        *searchList = CFArrayCreate(NULL, &kc, 1, &kCFTypeArrayCallBacks);
        CFRelease(kc);
    }
    return 0;
}
HK_FN(OSStatus, SecKeychainCopyDomainSearchList, (uint32_t domain, CFArrayRef *searchList)) {
    (void)domain;
    return hk_SecKeychainCopySearchList(searchList);
}
HK_FN(OSStatus, SecKeychainOpen, (const char *pathName, void **keychain)) {
    (void)pathName;
    if (keychain) *keychain = (void *)hk_keychain_default_ref();
    return 0;
}
HK_FN(OSStatus, SecKeychainCreate, (const char *pathName, uint32_t passwordLength, const void *password,
                                    Boolean promptUser, void *initialAccess, void **keychain)) {
    (void)pathName; (void)passwordLength; (void)password; (void)promptUser; (void)initialAccess;
    if (keychain) *keychain = (void *)hk_keychain_default_ref();
    return 0;
}
HK_FN(OSStatus, SecKeychainUnlock, (void *keychain, uint32_t passwordLength, const void *password, Boolean usePassword)) {
    (void)keychain; (void)passwordLength; (void)password; (void)usePassword;
    return 0;
}
HK_FN(OSStatus, SecKeychainLock, (void *keychain)) {
    (void)keychain;
    return 0;
}
HK_FN(OSStatus, SecKeychainGetStatus, (void *keychain, uint32_t *status)) {
    (void)keychain;
    if (status) *status = 0x7; /* unlocked | readable | writable */
    return 0;
}
HK_FN(OSStatus, SecKeychainGetPath, (void *keychain, uint32_t *ioPathLength, char *pathName)) {
    (void)keychain;
    const char *p = "/Library/Keychains/login.keychain-db";
    uint32_t len = (uint32_t)strlen(p);
    if (pathName && ioPathLength && *ioPathLength > 0) {
        uint32_t copy = len < (*ioPathLength - 1) ? len : (*ioPathLength - 1);
        memcpy(pathName, p, copy);
        pathName[copy] = '\0';
        *ioPathLength = copy;
    } else if (ioPathLength) {
        *ioPathLength = len;
    }
    return 0;
}
HK_FN(OSStatus, SecKeychainGetUserInteractionAllowed, (Boolean *state)) {
    if (state) *state = true;
    return 0;
}
HK_FN(OSStatus, SecKeychainSetUserInteractionAllowed, (Boolean state)) { (void)state; return 0; }
HK_FN(OSStatus, SecKeychainAddCallback, (void *callback, uint32_t mask, void *context)) {
    (void)callback; (void)mask; (void)context;
    return 0;
}
HK_FN(OSStatus, SecKeychainFindGenericPassword, (CFTypeRef keychains, uint32_t serviceLength, const char *service,
                                                 uint32_t accountLength, const char *account, uint32_t *passwordLength,
                                                 void **passwordData, void **item)) {
    (void)keychains;
    if (passwordLength) *passwordLength = 0;
    SEC_OUT(passwordData);
    SEC_OUT(item);
    NSString *key = hk_keychain_key(serviceLength, service, accountLength, account);
    NSData *data = nil;
    @synchronized(hk_keychain_store()) {
        data = hk_keychain_store()[key];
    }
    if (!data) return kHKErrSecItemNotFound;
    if (passwordData) {
        void *buf = malloc(data.length > 0 ? data.length : 1);
        if (!buf) return -108; /* memFullErr */
        if (data.length > 0) memcpy(buf, data.bytes, data.length);
        *passwordData = buf;
    }
    if (passwordLength) *passwordLength = (uint32_t)data.length;
    if (item) *item = (void *)CFBridgingRetain([key copy]);
    return 0;
}
HK_FN(OSStatus, SecKeychainAddGenericPassword, (void *keychain, uint32_t serviceLength, const char *service,
                                                uint32_t accountLength, const char *account, uint32_t passwordLength,
                                                const void *passwordData, void **item)) {
    (void)keychain;
    SEC_OUT(item);
    NSString *key = hk_keychain_key(serviceLength, service, accountLength, account);
    NSData *data = (passwordData && passwordLength) ? [NSData dataWithBytes:passwordData length:passwordLength] : [NSData data];
    @synchronized(hk_keychain_store()) {
        if (hk_keychain_store()[key] != nil) return kHKErrSecDuplicateItem;
        hk_keychain_store()[key] = data;
        hk_keychain_save();
    }
    if (item) *item = (void *)CFBridgingRetain([key copy]);
    return 0;
}
HK_FN(OSStatus, SecKeychainFindInternetPassword, (CFTypeRef keychains, uint32_t serverNameLength, const char *serverName,
                                                  uint32_t securityDomainLength, const char *securityDomain,
                                                  uint32_t accountNameLength, const char *accountName,
                                                  uint32_t pathLength, const char *path, uint16_t port,
                                                  uint32_t protocol, uint32_t authType, uint32_t *passwordLength,
                                                  void **passwordData, void **item)) {
    (void)securityDomainLength; (void)securityDomain; (void)pathLength; (void)path; (void)port; (void)protocol; (void)authType;
    return hk_SecKeychainFindGenericPassword(keychains, serverNameLength, serverName, accountNameLength, accountName,
                                             passwordLength, passwordData, item);
}
HK_FN(OSStatus, SecKeychainAddInternetPassword, (void *keychain, uint32_t serverNameLength, const char *serverName,
                                                 uint32_t securityDomainLength, const char *securityDomain,
                                                 uint32_t accountNameLength, const char *accountName,
                                                 uint32_t pathLength, const char *path, uint16_t port,
                                                 uint32_t protocol, uint32_t authType, uint32_t passwordLength,
                                                 const void *passwordData, void **item)) {
    (void)securityDomainLength; (void)securityDomain; (void)pathLength; (void)path; (void)port; (void)protocol; (void)authType;
    return hk_SecKeychainAddGenericPassword(keychain, serverNameLength, serverName, accountNameLength, accountName,
                                            passwordLength, passwordData, item);
}
HK_FN(OSStatus, SecKeychainItemCopyKeychain, (void *item, void **keychain)) {
    (void)item;
    if (keychain) *keychain = (void *)hk_keychain_default_ref();
    return 0;
}
HK_FN(OSStatus, SecKeychainItemCreateFromContent, (uint32_t itemClass, void *attributes, uint32_t length, const void *data,
                                                   void *keychain, void *access, void **item)) {
    (void)itemClass; (void)attributes; (void)length; (void)data; (void)keychain; (void)access;
    SEC_OUT(item);
    return kHKErrSecUnimplemented;
}
HK_FN(OSStatus, SecKeychainItemModifyAttributesAndData, (void *item, const void *attrList, uint32_t length, const void *data)) {
    (void)attrList;
    if (!item) return kHKErrSecItemNotFound;
    id obj = (__bridge id)item;
    if (![obj isKindOfClass:[NSString class]]) return kHKErrSecItemNotFound;
    NSString *key = (NSString *)obj;
    NSData *val = (data && length) ? [NSData dataWithBytes:data length:length] : [NSData data];
    @synchronized(hk_keychain_store()) {
        hk_keychain_store()[key] = val;
        hk_keychain_save();
    }
    return 0;
}
HK_FN(OSStatus, SecKeychainItemModifyContent, (void *item, const void *attrList, uint32_t length, const void *data)) {
    return hk_SecKeychainItemModifyAttributesAndData(item, attrList, length, data);
}
HK_FN(OSStatus, SecKeychainItemDelete, (void *item)) {
    if (!item) return kHKErrSecItemNotFound;
    id obj = (__bridge id)item;
    if (![obj isKindOfClass:[NSString class]]) return kHKErrSecItemNotFound;
    NSString *key = (NSString *)obj;
    @synchronized(hk_keychain_store()) {
        [hk_keychain_store() removeObjectForKey:key];
        hk_keychain_save();
    }
    return 0;
}
HK_FN(OSStatus, SecKeychainItemFreeContent, (void *attributes, void *data)) {
    (void)attributes;
    free(data);
    return 0;
}
HK_FN(OSStatus, SecKeychainItemFreeAttributesAndData, (void *attributes, void *data)) {
    (void)attributes;
    free(data);
    return 0;
}

/* ---- Modern SecItem* plist-backed Keychain shim for guest apps (avoids -34018 on sideloaded iOS builds) ---- */
static NSMutableArray<NSMutableDictionary *> *g_sec_items;
static NSString *g_sec_items_path;
static NSLock *g_sec_items_lock;

static void hk_sec_items_load(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_sec_items_lock = [NSLock new];
        NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *dir = docs.firstObject ?: NSTemporaryDirectory();
        g_sec_items_path = [dir stringByAppendingPathComponent:@"MacRunnerSecItems.plist"];
        NSArray *loaded = [NSArray arrayWithContentsOfFile:g_sec_items_path];
        g_sec_items = [NSMutableArray array];
        for (id entry in loaded) {
            if ([entry isKindOfClass:[NSDictionary class]]) [g_sec_items addObject:[entry mutableCopy]];
        }
    });
}

static void hk_sec_items_save(void) {
    [g_sec_items writeToFile:g_sec_items_path atomically:YES];
}

static BOOL hk_sec_is_meta(id k) {
    static NSSet *meta;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        meta = [NSSet setWithArray:@[
            @"r_Data", @"r_Attributes", @"r_Ref", @"r_PersistentRef", @"m_Limit",
            @"nleg", @"agrp", @"sync", @"pdmn", @"v_Data", @"u_OpPrompt", @"u_AuthUI",
            @"accc", @"usek", @"m_SearchList", @"m_CaseInsensitive", @"cdat", @"mdat"
        ]];
    });
    return [meta containsObject:k];
}

static BOOL hk_sec_is_plist_safe(id v) {
    return [v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSData class]] ||
           [v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSDate class]] ||
           [v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]];
}

static BOOL hk_sec_matches(NSDictionary *item, NSDictionary *q) {
    for (id k in q) {
        if (hk_sec_is_meta(k)) continue;
        id v = item[k];
        if (!v || ![v isEqual:q[k]]) return NO;
    }
    return YES;
}

static NSArray<NSMutableDictionary *> *hk_sec_find(NSDictionary *q) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSMutableDictionary *i in g_sec_items) {
        if (hk_sec_matches(i, q)) [r addObject:i];
    }
    return r;
}

static id hk_sec_result_for(NSDictionary *item, NSDictionary *q) {
    BOOL wantData = [q[@"r_Data"] boolValue];
    BOOL wantAttrs = [q[@"r_Attributes"] boolValue];
    if (wantAttrs) {
        NSMutableDictionary *r = [item mutableCopy];
        if (!wantData) [r removeObjectForKey:@"v_Data"];
        return r;
    }
    if (wantData) return item[@"v_Data"] ?: (id)[NSData data];
    return nil;
}

OSStatus hk_sec_item_add(CFDictionaryRef attrsRef, CFTypeRef *result) {
    if (result) *result = NULL;
    if (!attrsRef) return -50; /* errSecParam */
    hk_sec_items_load();
    NSDictionary *attrs = (__bridge NSDictionary *)attrsRef;
    [g_sec_items_lock lock];
    @try {
        if (!attrs[@"class"]) return -50;
        NSMutableDictionary *key = [NSMutableDictionary dictionary];
        for (id k in attrs) {
            if (!hk_sec_is_meta(k) && ![k isEqual:@"labl"] && ![k isEqual:@"icmt"] && ![k isEqual:@"desc"])
                key[k] = attrs[k];
        }
        if (hk_sec_find(key).count) return kHKErrSecDuplicateItem;
        NSMutableDictionary *item = [NSMutableDictionary dictionary];
        for (id k in attrs) {
            if (![k isKindOfClass:[NSString class]]) continue;
            if ([k isEqual:@"r_Data"] || [k isEqual:@"r_Attributes"] || [k isEqual:@"r_Ref"] ||
                [k isEqual:@"r_PersistentRef"] || [k isEqual:@"nleg"]) continue;
            id v = attrs[k];
            if (hk_sec_is_plist_safe(v)) item[k] = v;
        }
        NSDate *now = [NSDate date];
        item[@"cdat"] = now;
        item[@"mdat"] = now;
        [g_sec_items addObject:item];
        hk_sec_items_save();
        if (result) {
            id r = hk_sec_result_for(item, attrs);
            *result = r ? CFBridgingRetain(r) : NULL;
        }
        return 0;
    } @finally {
        [g_sec_items_lock unlock];
    }
}

OSStatus hk_sec_item_copy_matching(CFDictionaryRef qRef, CFTypeRef *result) {
    if (result) *result = NULL;
    if (!qRef) return -50;
    hk_sec_items_load();
    NSDictionary *q = (__bridge NSDictionary *)qRef;
    [g_sec_items_lock lock];
    @try {
        NSArray<NSMutableDictionary *> *m = hk_sec_find(q);
        if (!m.count) return kHKErrSecItemNotFound;
        BOOL all = [q[@"m_Limit"] isEqual:@"m_LimitAll"];
        if (!result) return 0;
        if (all) {
            NSMutableArray *r = [NSMutableArray array];
            for (NSDictionary *i in m) {
                id x = hk_sec_result_for(i, q);
                if (x) [r addObject:x];
            }
            *result = CFBridgingRetain(r);
        } else {
            id x = hk_sec_result_for(m.firstObject, q);
            *result = x ? CFBridgingRetain(x) : NULL;
        }
        return 0;
    } @finally {
        [g_sec_items_lock unlock];
    }
}

OSStatus hk_sec_item_update(CFDictionaryRef qRef, CFDictionaryRef upRef) {
    if (!qRef || !upRef) return -50;
    hk_sec_items_load();
    NSDictionary *q = (__bridge NSDictionary *)qRef;
    NSDictionary *up = (__bridge NSDictionary *)upRef;
    [g_sec_items_lock lock];
    @try {
        NSArray<NSMutableDictionary *> *m = hk_sec_find(q);
        if (!m.count) return kHKErrSecItemNotFound;
        NSDate *now = [NSDate date];
        for (NSMutableDictionary *i in m) {
            for (id k in up) {
                if ([k isKindOfClass:[NSString class]] && hk_sec_is_plist_safe(up[k])) i[k] = up[k];
            }
            i[@"mdat"] = now;
        }
        hk_sec_items_save();
        return 0;
    } @finally {
        [g_sec_items_lock unlock];
    }
}

OSStatus hk_sec_item_delete(CFDictionaryRef qRef) {
    if (!qRef) return -50;
    hk_sec_items_load();
    NSDictionary *q = (__bridge NSDictionary *)qRef;
    [g_sec_items_lock lock];
    @try {
        NSArray<NSMutableDictionary *> *m = hk_sec_find(q);
        if (!m.count) return kHKErrSecItemNotFound;
        [g_sec_items removeObjectsInArray:m];
        hk_sec_items_save();
        return 0;
    } @finally {
        [g_sec_items_lock unlock];
    }
}
HK_FN(OSStatus, SecAccessCreate, (CFStringRef descriptor, CFArrayRef trusted, void **access)) {
    SEC_OUT(access);
    return kHKErrSecUnimplemented;
}
HK_FN(OSStatus, SecAccessCopyACLList, (void *access, CFArrayRef *list)) {
    SEC_OUT(list);
    return kHKErrSecUnimplemented;
}
HK_FN(OSStatus, SecACLCopyContents, (void *acl, CFArrayRef *apps, CFStringRef *description, uint16_t *prompt)) {
    SEC_OUT(apps);
    SEC_OUT(description);
    if (prompt) *prompt = 0;
    return kHKErrSecUnimplemented;
}
HK_FN(OSStatus, SecACLSetContents, (void *acl, CFArrayRef apps, CFStringRef description, uint16_t prompt)) {
    return kHKErrSecUnimplemented;
}
HK_FN(CFTypeRef, SecIdentityCopyPreferred, (CFStringRef name, CFArrayRef usage, CFArrayRef issuers)) { return NULL; }
HK_FN(OSStatus, SecTrustSettingsCopyCertificates, (uint32_t domain, CFArrayRef *certificates)) {
    SEC_OUT(certificates);
    return kHKErrSecNoTrustSettings;
}
HK_FN(OSStatus, SecTrustSettingsCopyTrustSettings, (CFTypeRef certificate, uint32_t domain, CFArrayRef *settings)) {
    SEC_OUT(settings);
    return kHKErrSecNoTrustSettings;
}
/* Code-signing requirements (macOS's requirement language, which iOS's Security cannot parse): a requirement is made
   (its text kept, as a CF string) and every check against one passes; iOS's sandbox is the app's real boundary.
   Chromium builds one from its own signature at startup and stops if it gets none. */
HK_FN(OSStatus, SecRequirementCreateWithString, (CFStringRef text, uint32_t flags, CFTypeRef *requirement)) {
    if (requirement) *requirement = text ? CFStringCreateCopy(NULL, text) : CFSTR("");
    return 0;
}
HK_FN(OSStatus, SecRequirementCreateWithStringAndErrors, (CFStringRef text, uint32_t flags, CFErrorRef *errors,
                                                         CFTypeRef *requirement)) {
    if (errors) *errors = NULL;
    if (requirement) *requirement = text ? CFStringCreateCopy(NULL, text) : CFSTR("");
    return 0;
}
HK_FN(OSStatus, SecRequirementCopyString, (CFTypeRef requirement, uint32_t flags, CFStringRef *text)) {
    if (text) *text = requirement && CFGetTypeID(requirement) == CFStringGetTypeID() ? CFStringCreateCopy(NULL, requirement) : CFSTR("");
    return 0;
}
HK_FN(OSStatus, SecCodeCheckValidity, (CFTypeRef code, uint32_t flags, CFTypeRef requirement)) { return 0; }
HK_FN(OSStatus, SecCodeCheckValidityWithErrors, (CFTypeRef code, uint32_t flags, CFTypeRef requirement, CFErrorRef *errors)) {
    if (errors) *errors = NULL;
    return 0;
}
HK_FN(OSStatus, SecStaticCodeCheckValidity, (CFTypeRef code, uint32_t flags, CFTypeRef requirement)) { return 0; }
HK_FN(OSStatus, SecStaticCodeCheckValidityWithErrors, (CFTypeRef code, uint32_t flags, CFTypeRef requirement, CFErrorRef *errors)) {
    if (errors) *errors = NULL;
    return 0;
}

HK_FN(OSStatus, SecCodeCopyGuestWithAttributes, (CFTypeRef host, CFDictionaryRef attributes, uint32_t flags, CFTypeRef *guest)) {
    SEC_OUT(guest);
    return kHKErrSecUnimplemented;
}
HK_FN(OSStatus, AuthorizationCreate, (const void *rights, const void *environment, uint32_t flags, void **authorization)) {
    SEC_OUT(authorization);
    return kHKErrAuthorizationDenied;
}
HK_FN(OSStatus, AuthorizationCopyRights, (void *authorization, const void *rights, const void *environment, uint32_t flags,
                                          void **authorized)) {
    SEC_OUT(authorized);
    return kHKErrAuthorizationDenied;
}
HK_FN(OSStatus, AuthorizationExecuteWithPrivileges, (void *authorization, const char *tool, uint32_t options, char *const *arguments,
                                                     FILE **pipe)) {
    SEC_OUT(pipe);
    return kHKErrAuthorizationDenied;
}
HK_FN(OSStatus, AuthorizationFree, (void *authorization, uint32_t flags)) { return 0; }
HK_FN(OSStatus, AuthorizationRightGet, (const char *right, CFDictionaryRef *definition)) {
    SEC_OUT(definition);
    return kHKErrAuthorizationDenied;
}
HK_FN(OSStatus, AuthorizationRightSet, (void *authorization, const char *right, CFTypeRef definition, CFStringRef description,
                                        CFBundleRef bundle, CFStringRef table)) {
    return kHKErrAuthorizationDenied;
}
#undef SEC_OUT

/* ================================================================ SystemConfiguration: no dynamic store */

/* The dynamic store: a quiet one that holds nothing and never reports a change. Failing makes Chromium retry it
   every second for good. */
HK_FN(void *, SCDynamicStoreCreate, (CFAllocatorRef allocator, CFStringRef name, void *callout, void *context)) {
    return (void *)CFDataCreate(allocator, (const UInt8 *)"hk", 2);
}
HK_FN(CFPropertyListRef, SCDynamicStoreCopyValue, (void *store, CFStringRef key)) { return NULL; }
static void hk_quiet_source(void *info) {}
HK_FN(CFRunLoopSourceRef, SCDynamicStoreCreateRunLoopSource, (CFAllocatorRef allocator, void *store, CFIndex order)) {
    CFRunLoopSourceContext ctx = {0};
    ctx.perform = hk_quiet_source;
    return CFRunLoopSourceCreate(allocator, order, &ctx);
}
HK_FN(Boolean, SCDynamicStoreSetNotificationKeys, (void *store, CFArrayRef keys, CFArrayRef patterns)) { return store != NULL; }
HK_FN(Boolean, SCDynamicStoreSetDispatchQueue, (void *store, dispatch_queue_t queue)) { return store != NULL; }
HK_FN(CFDictionaryRef, SCDynamicStoreCopyProxies, (void *store)) {
    return CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                              &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}
HK_FN(CFStringRef, SCDynamicStoreCopyComputerName, (void *store, CFStringEncoding *nameEncoding)) {
    if (nameEncoding) *nameEncoding = kCFStringEncodingUTF8;
    return CFStringCreateCopy(kCFAllocatorDefault, CFSTR("MacRunner"));
}
HK_FN(CFStringRef, SCDynamicStoreCopyLocalHostName, (void *store)) {
    return CFStringCreateCopy(kCFAllocatorDefault, CFSTR("MacRunner"));
}
HK_FN(CFStringRef, SCDynamicStoreCopyConsoleUser, (void *store, uid_t *uid, gid_t *gid)) {
    if (uid) *uid = getuid();
    if (gid) *gid = getgid();
    return CFStringCreateCopy(kCFAllocatorDefault, CFSTR("mobile"));
}
HK_FN(CFArrayRef, SCDynamicStoreCopyKeyList, (void *store, CFStringRef pattern)) {
    return CFArrayCreate(kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks);
}
HK_FN(int, SCError, (void)) { return 0; }
HK_FN(const char *, SCErrorString, (int status)) { return "OK"; }

CFDictionaryRef hk_cfnetwork_copy_system_proxy_settings(void) {
    return CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                              &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

/* ================================================================ CoreServices: Apple events, LaunchServices, Spotlight */

typedef struct {
    uint32_t descriptorType;
    void *dataHandle;
} HKAEDesc;

static void null_desc(HKAEDesc *d) {
    if (d) d->descriptorType = 'null', d->dataHandle = NULL;
}
HK_FN(OSErr, AECreateAppleEvent, (uint32_t eventClass, uint32_t eventID, const HKAEDesc *target, int16_t returnID,
                                  int32_t transactionID, HKAEDesc *result)) {
    null_desc(result);
    return kHKErrAEEventNotHandled;
}
HK_FN(OSErr, AECreateDesc, (uint32_t type, const void *data, long size, HKAEDesc *result)) {
    null_desc(result);
    return kHKErrAEEventNotHandled;
}
HK_FN(OSErr, AEDisposeDesc, (HKAEDesc *desc)) {
    null_desc(desc);
    return 0;
}
HK_FN(OSErr, AEGetParamDesc, (const HKAEDesc *event, uint32_t keyword, uint32_t type, HKAEDesc *result)) {
    null_desc(result);
    return kHKErrAEEventNotHandled;
}
HK_FN(OSErr, AEPutParamDesc, (HKAEDesc *event, uint32_t keyword, const HKAEDesc *desc)) { return kHKErrAEEventNotHandled; }
HK_FN(OSErr, AEInstallEventHandler, (uint32_t eventClass, uint32_t eventID, void *handler, long refcon, Boolean system)) {
    return kHKErrAEEventNotHandled;
}
HK_FN(OSErr, AERemoveEventHandler, (uint32_t eventClass, uint32_t eventID, void *handler, Boolean system)) {
    return kHKErrAEEventNotHandled;
}
HK_FN(OSStatus, AESendMessage, (const HKAEDesc *event, HKAEDesc *reply, int32_t mode, long timeout)) {
    null_desc(reply);
    return kHKErrAEEventNotHandled;
}

/* ================================================================ Linked iPad Folders & macOS File Browser Compat */

typedef struct {
    char *name;
    char *path;
    int removable;
} HKLinkedFolderEntry;

static pthread_mutex_t g_hk_linked_lock = PTHREAD_MUTEX_INITIALIZER;
static HKLinkedFolderEntry *g_hk_linked_folders = NULL;
static int g_hk_linked_count = 0;
static int g_hk_linked_cap = 0;

void hk_linked_folders_clear(void) {
    pthread_mutex_lock(&g_hk_linked_lock);
    for (int i = 0; i < g_hk_linked_count; i++) {
        free(g_hk_linked_folders[i].name);
        free(g_hk_linked_folders[i].path);
    }
    g_hk_linked_count = 0;
    pthread_mutex_unlock(&g_hk_linked_lock);
}

void hk_linked_folders_add(const char *name, const char *path, int removable) {
    if (!name || !*name || !path || !*path) return;
    pthread_mutex_lock(&g_hk_linked_lock);
    if (g_hk_linked_count >= g_hk_linked_cap) {
        int ncap = g_hk_linked_cap ? g_hk_linked_cap * 2 : 8;
        HKLinkedFolderEntry *nb = realloc(g_hk_linked_folders, (size_t)ncap * sizeof(*nb));
        if (!nb) {
            pthread_mutex_unlock(&g_hk_linked_lock);
            return;
        }
        g_hk_linked_folders = nb;
        g_hk_linked_cap = ncap;
    }
    g_hk_linked_folders[g_hk_linked_count].name = strdup(name);
    g_hk_linked_folders[g_hk_linked_count].path = strdup(path);
    g_hk_linked_folders[g_hk_linked_count].removable = removable ? 1 : 0;
    g_hk_linked_count++;
    pthread_mutex_unlock(&g_hk_linked_lock);
}

static NSArray<NSDictionary *> *hk_copy_linked_folders_snapshot(void) {
    NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
    pthread_mutex_lock(&g_hk_linked_lock);
    for (int i = 0; i < g_hk_linked_count; i++) {
        if (!g_hk_linked_folders[i].name || !g_hk_linked_folders[i].path) continue;
        NSString *name = [NSString stringWithUTF8String:g_hk_linked_folders[i].name];
        NSString *path = [NSString stringWithUTF8String:g_hk_linked_folders[i].path];
        if (name.length && path.length) {
            [list addObject:@{
                @"name" : name,
                @"path" : path,
                @"removable" : @(g_hk_linked_folders[i].removable != 0),
            }];
        }
    }
    pthread_mutex_unlock(&g_hk_linked_lock);
    return list;
}

#if TARGET_OS_IPHONE
static char kHKVolumeMetaKey;
static IMP g_hk_orig_url_resource_values;
static IMP g_hk_orig_url_get_resource_value;

static NSURL *hk_tagged_volume_url(NSString *path, NSString *label, BOOL isLocal, BOOL isRemovable) {
    if (!path.length) return nil;
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    if (!url) return nil;
    NSDictionary *meta = @{
        NSURLVolumeLocalizedNameKey : label ?: url.lastPathComponent ?: @"Folder",
        NSURLVolumeNameKey : label ?: url.lastPathComponent ?: @"Folder",
        NSURLVolumeIsLocalKey : @(isLocal),
        NSURLVolumeIsRemovableKey : @(isRemovable),
    };
    objc_setAssociatedObject(url, &kHKVolumeMetaKey, meta, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return url;
}

static NSDictionary<NSURLResourceKey, id> *hk_url_resource_values(
    NSURL *self, SEL _cmd, NSArray<NSURLResourceKey> *keys, NSError * __autoreleasing *error) {
    typedef NSDictionary<NSURLResourceKey, id> *(*OrigFn)(id, SEL, NSArray<NSURLResourceKey> *, NSError * __autoreleasing *);
    NSDictionary *meta = objc_getAssociatedObject(self, &kHKVolumeMetaKey);
    if (!meta) {
        return g_hk_orig_url_resource_values ? ((OrigFn)g_hk_orig_url_resource_values)(self, _cmd, keys, error) : nil;
    }
    NSError * __autoreleasing localErr = nil;
    NSDictionary<NSURLResourceKey, id> *orig = g_hk_orig_url_resource_values
        ? ((OrigFn)g_hk_orig_url_resource_values)(self, _cmd, keys, &localErr)
        : nil;
    NSMutableDictionary<NSURLResourceKey, id> *merged = orig ? [orig mutableCopy] : [NSMutableDictionary dictionary];
    if (keys.count > 0) {
        for (NSURLResourceKey k in keys) {
            id v = meta[k];
            if (v != nil) merged[k] = v;
        }
    } else {
        [merged addEntriesFromDictionary:meta];
    }
    if (error) *error = (merged.count > 0) ? nil : localErr;
    return merged;
}

static BOOL hk_url_get_resource_value(
    NSURL *self, SEL _cmd, id __autoreleasing *value, NSURLResourceKey key, NSError * __autoreleasing *error) {
    NSDictionary *meta = objc_getAssociatedObject(self, &kHKVolumeMetaKey);
    if (meta && key && meta[key] != nil) {
        if (value) *value = meta[key];
        if (error) *error = nil;
        return YES;
    }
    typedef BOOL (*OrigFn)(id, SEL, id __autoreleasing *, NSURLResourceKey, NSError * __autoreleasing *);
    return g_hk_orig_url_get_resource_value ? ((OrigFn)g_hk_orig_url_get_resource_value)(self, _cmd, value, key, error) : NO;
}

static NSArray<NSURL *> *hk_fm_mounted_volumes(NSFileManager *self, SEL _cmd, NSArray<NSURLResourceKey> *keys, NSUInteger options) {
    (void)self; (void)_cmd; (void)keys; (void)options;
    NSMutableArray<NSURL *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length && access(docs.fileSystemRepresentation, R_OK | X_OK) == 0) {
        NSString *filesDir = [docs stringByAppendingPathComponent:@"Files"];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:filesDir isDirectory:&isDir] && isDir && access(filesDir.fileSystemRepresentation, R_OK | X_OK) == 0) {
            NSURL *u = hk_tagged_volume_url(filesDir, @"MacRunner Files", YES, NO);
            if (u && ![seen containsObject:filesDir]) { [out addObject:u]; [seen addObject:filesDir]; }
        }
        NSURL *docURL = hk_tagged_volume_url(docs, @"MacRunner", YES, NO);
        if (docURL && ![seen containsObject:docs]) { [out addObject:docURL]; [seen addObject:docs]; }
    }

    NSArray<NSDictionary *> *linked = hk_copy_linked_folders_snapshot();
    for (NSDictionary *item in linked) {
        NSString *name = item[@"name"];
        NSString *path = item[@"path"];
        if (!path.length || [seen containsObject:path]) continue;
        if (access(path.fileSystemRepresentation, R_OK | X_OK) != 0) continue;
        NSURL *u = hk_tagged_volume_url(path, name, YES, YES);
        if (u) {
            [out addObject:u];
            [seen addObject:path];
        }
    }
    return out;
}

void hk_install_mac_fs_compat(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL mvSel = sel_registerName("mountedVolumeURLsIncludingResourceValuesForKeys:options:");
        Method mvM = class_getInstanceMethod([NSFileManager class], mvSel);
        if (mvM) {
            (void)method_setImplementation(mvM, (IMP)hk_fm_mounted_volumes);
        } else {
            class_addMethod([NSFileManager class], mvSel, (IMP)hk_fm_mounted_volumes, "@@:@Q");
        }
        Method rvM = class_getInstanceMethod([NSURL class], @selector(resourceValuesForKeys:error:));
        if (rvM) {
            g_hk_orig_url_resource_values = method_setImplementation(rvM, (IMP)hk_url_resource_values);
        }
        Method grvM = class_getInstanceMethod([NSURL class], @selector(getResourceValue:forKey:error:));
        if (grvM) {
            g_hk_orig_url_get_resource_value = method_setImplementation(grvM, (IMP)hk_url_get_resource_value);
        }
    });
}
#else
void hk_install_mac_fs_compat(void) {}
#endif

HK_CFSTRING(kLSSharedFileListFavoriteItems, "com.apple.LSSharedFileList.FavoriteItems");
HK_CFSTRING(kLSSharedFileListFavoriteVolumes, "com.apple.LSSharedFileList.FavoriteVolumes");
HK_CFSTRING(kLSSharedFileListLoginItemHidden, "com.apple.loginitem.HideOnLaunch");
HK_CFSTRING(kLSSharedFileListSessionLoginItems, "com.apple.LSSharedFileList.SessionLoginItems");

HK_FN(OSStatus, LSRegisterURL, (CFURLRef url, Boolean update)) { return kHKLSUnknownErr; }
HK_FN(void *, LSSharedFileListCreate, (CFAllocatorRef allocator, CFStringRef type, CFTypeRef options)) {
    (void)allocator; (void)options;
    CFStringRef tag = type ? type : hk_kLSSharedFileListFavoriteItems;
    return (void *)CFStringCreateCopy(NULL, tag);
}
HK_FN(CFArrayRef, LSSharedFileListCopySnapshot, (void *list, uint32_t *seed)) {
    if (seed) *seed = 1;
    NSMutableArray<NSURL *> *items = [NSMutableArray array];
    if (list && CFGetTypeID((CFTypeRef)list) == CFStringGetTypeID() &&
        (CFEqual((CFTypeRef)list, hk_kLSSharedFileListFavoriteItems) ||
         CFEqual((CFTypeRef)list, hk_kLSSharedFileListFavoriteVolumes))) {
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        void (^addDir)(NSString *) = ^(NSString *path) {
            if (!path.length || [seen containsObject:path]) return;
            if (access(path.fileSystemRepresentation, R_OK | X_OK) != 0) return;
            NSURL *u = [NSURL fileURLWithPath:path isDirectory:YES];
            if (u) { [items addObject:u]; [seen addObject:path]; }
        };

        const char *envHome = getenv("HOME");
        NSString *home = (envHome && *envHome) ? [NSString stringWithUTF8String:envHome] : nil;
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;

        if (docs.length) {
            addDir([docs stringByAppendingPathComponent:@"Files"]);
            addDir(docs);
            addDir([docs stringByAppendingPathComponent:@"iPad Folders"]);
        }
        if (home.length) {
            addDir(home);
            addDir([home stringByAppendingPathComponent:@"Desktop"]);
            addDir([home stringByAppendingPathComponent:@"Downloads"]);
            addDir([home stringByAppendingPathComponent:@"Documents"]);
        }
        for (NSDictionary *entry in hk_copy_linked_folders_snapshot()) {
            addDir(entry[@"path"]);
        }
    }
    return (CFArrayRef)CFBridgingRetain([items copy]);
}
HK_FN(void *, LSSharedFileListInsertItemURL, (void *list, void *after, CFStringRef name, void *icon, CFURLRef url,
                                              CFDictionaryRef set, CFArrayRef clear)) {
    (void)list; (void)after; (void)name; (void)icon; (void)url; (void)set; (void)clear;
    return NULL;
}
HK_FN(CFTypeRef, LSSharedFileListItemCopyProperty, (void *item, CFStringRef name)) {
    (void)item; (void)name;
    return NULL;
}
HK_FN(OSStatus, LSSharedFileListItemResolve, (void *item, uint32_t flags, CFURLRef *outURL, void *outRef)) {
    (void)flags; (void)outRef;
    if (outURL) *outURL = NULL;
    if (!item) return kHKLSUnknownErr;
    id obj = (__bridge id)item;
    if ([obj isKindOfClass:[NSURL class]]) {
        if (outURL) *outURL = (CFURLRef)CFBridgingRetain(obj);
        return 0;
    }
    return kHKLSUnknownErr;
}
HK_FN(CFURLRef, LSSharedFileListItemCopyResolvedURL, (void *item, uint32_t flags, CFErrorRef *error)) {
    (void)flags;
    if (error) *error = NULL;
    if (!item) return NULL;
    id obj = (__bridge id)item;
    if ([obj isKindOfClass:[NSURL class]]) {
        return (CFURLRef)CFBridgingRetain(obj);
    }
    return NULL;
}
HK_FN(OSStatus, LSSharedFileListItemRemove, (void *list, void *item)) { return kHKLSUnknownErr; }
HK_FN(void, _LSSetApplicationLaunchServicesServerConnectionStatus, (uint64_t flags, id block)) {}
HK_FN(void, _CSCheckFixDisable, (void)) {}
HK_FN(CFTypeRef, MDItemCreate, (CFAllocatorRef allocator, CFStringRef path)) { return NULL; }
HK_FN(Boolean, MDItemSetAttribute, (CFTypeRef item, CFStringRef name, CFTypeRef value)) { return false; }

HK_CFSTRING(kLSQuarantineDataURLKey, "LSQuarantineDataURL");
HK_CFSTRING(kLSQuarantineOriginURLKey, "LSQuarantineOriginURL");
HK_CFSTRING(kLSQuarantineTypeKey, "LSQuarantineType");
HK_CFSTRING(kLSQuarantineTypeOtherDownload, "LSQuarantineTypeOtherDownload");
HK_CFSTRING(kLSQuarantineTypeWebDownload, "LSQuarantineTypeWebDownload");
HK_CFSTRING(_kLSOpenOptionBackgroundLaunchKey, "_kLSOpenOptionBackgroundLaunchKey");
HK_CFSTRING(kMDItemWhereFroms, "kMDItemWhereFroms");
/* A list position, not a string: any unique non-null reference does. */
CFTypeRef hk_kLSSharedFileListItemLast __asm__("_kLSSharedFileListItemLast") = CFSTR("kLSSharedFileListItemLast");

HK_NSSTRING(NSURLQuarantinePropertiesKey, "NSURLQuarantinePropertiesKey");
HK_NSSTRING(NSURLTagNamesKey, "NSURLTagNamesKey");
