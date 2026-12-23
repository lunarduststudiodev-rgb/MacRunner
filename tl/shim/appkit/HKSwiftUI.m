/* Henge's macOS SwiftUI bridge:
   1. Intercepts SwiftUI.App.main() so guest macOS SwiftUI apps mount their Scene's root View inside a real iOS
      UIHostingController on MacScreenUIView (instead of calling UIApplicationMain a second time and crashing).
   2. Bridges Color(nsColor:) and Image(nsImage:) to real iOS SwiftUI Color(cgColor:) / Image(decorative:scale:).
   3. Dynamically rewrites macOS-only SwiftUI mangled symbols (NSHostingController -> UIHostingController,
      NSHostingView -> _UIHostingView, NSViewRepresentable -> UIViewRepresentable,
      NSViewControllerRepresentable -> UIViewControllerRepresentable,
      NSApplicationDelegateAdaptor -> UIApplicationDelegateAdaptor) when missing from iOS's SwiftUI.framework.
   4. Provides ObjC NSHostingView / NSHostingController classes, NSWindow.contentViewController /
      +windowWithContentViewController:, and safe AppKit compatibility methods on UIView & UIViewController. */
#import "HKShim.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <string.h>

@interface NSViewController : NSResponder
@property(nonatomic, strong) NSView *view;
@property(nonatomic, copy) NSString *title;
@property(nonatomic) NSSize preferredContentSize;
- (void)loadView;
@end

static void *g_swiftui_app_main_fn = NULL;
static void *g_swiftui_color_fn = NULL;
static void *g_swiftui_image_fn = NULL;

void hk_swiftui_set_callbacks(void *app_main_fn, void *color_fn, void *image_fn) {
    g_swiftui_app_main_fn = app_main_fn;
    g_swiftui_color_fn = color_fn;
    g_swiftui_image_fn = image_fn;
}

/* ================================================================ NSColor / NSImage -> CG helpers for Swift */

CGColorRef hk_object_cgcolor(id obj) {
    if (!obj) return NULL;
    if ([obj respondsToSelector:@selector(CGColor)]) {
        return ((CGColorRef (*)(id, SEL))objc_msgSend)(obj, @selector(CGColor));
    }
    return NULL;
}

CGImageRef hk_object_cgimage(id obj) {
    if (!obj) return NULL;
    if ([obj respondsToSelector:@selector(CGImageForProposedRect:context:hints:)]) {
        return ((CGImageRef (*)(id, SEL, NSRect *, id, id))objc_msgSend)(
            obj, @selector(CGImageForProposedRect:context:hints:), NULL, nil, nil);
    }
    return NULL;
}

/* ================================================================ Hosting a SwiftUI UIView inside NSWindow */

static NSMutableArray *g_swiftui_windows;

void hk_swiftui_mount_hosted_view(void *ui_view_ptr) {
    id uiView = (__bridge id)ui_view_ptr;
    if (!uiView) return;
    [NSApplication sharedApplication];
    NSRect frame = [NSScreen mainScreen].frame;
    if (frame.size.width <= 0 || frame.size.height <= 0) frame = NSMakeRect(0, 0, 1024, 768);
    NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                           NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    NSString *appName = hk_app_bundle().infoDictionary[@"CFBundleName"];
    if (appName.length) win.title = appName;
    win.contentView = (NSView *)uiView;
    hk_register_hosted_uiview(uiView);
    if (!g_swiftui_windows) g_swiftui_windows = [NSMutableArray array];
    [g_swiftui_windows addObject:win];
    [win makeKeyAndOrderFront:nil];
    hk_log("SwiftUI bridge: mounted hosted UIView (%s) in NSWindow %.0fx%.0f",
           object_getClassName(uiView), frame.size.width, frame.size.height);
}

void hk_swiftui_run_app(void) {
    NSApplication *app = [NSApplication sharedApplication];
    [app run];
}

/* ================================================================ NSWindow.contentViewController */

static char kWindowContentVCKey;

@interface NSWindow (HKContentViewController)
@property(nonatomic, strong) id contentViewController;
+ (instancetype)windowWithContentViewController:(id)contentViewController;
@end

@implementation NSWindow (HKContentViewController)
+ (instancetype)windowWithContentViewController:(id)contentViewController {
    NSSize sz = NSMakeSize(800, 600);
    if ([contentViewController respondsToSelector:@selector(preferredContentSize)]) {
        NSSize p = ((NSSize (*)(id, SEL))objc_msgSend)(contentViewController, @selector(preferredContentSize));
        if (p.width > 1 && p.height > 1) sz = p;
    }
    NSWindow *w = [[self alloc] initWithContentRect:NSMakeRect(40, 40, sz.width, sz.height)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                     NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    if ([contentViewController respondsToSelector:@selector(title)]) {
        NSString *t = ((NSString *(*)(id, SEL))objc_msgSend)(contentViewController, @selector(title));
        if (t.length) w.title = t;
    }
    w.contentViewController = contentViewController;
    return w;
}

- (id)contentViewController {
    return objc_getAssociatedObject(self, &kWindowContentVCKey);
}

- (void)setContentViewController:(id)vc {
    objc_setAssociatedObject(self, &kWindowContentVCKey, vc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (vc && [vc respondsToSelector:@selector(view)]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(vc, @selector(view));
        if (v) self.contentView = (NSView *)v;
    }
}
@end

/* ================================================================ ObjC NSHostingView & NSHostingController */

@interface NSHostingView : NSView
@property(nonatomic, strong) id rootView;
@property(nonatomic) NSUInteger sizingOptions;
@property(nonatomic) NSUInteger sceneBridgingOptions;
@property(nonatomic) NSUInteger safeAreaRegions;
- (instancetype)initWithRootView:(id)rootView;
- (NSSize)sizeThatFits:(NSSize)size;
@end

@implementation NSHostingView
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithRootView:(id)rootView {
    if (!(self = [super initWithFrame:NSMakeRect(0, 0, 400, 300)])) return nil;
    _rootView = rootView;
    return self;
}
- (NSSize)sizeThatFits:(NSSize)size { return self.frame.size.width > 0 ? self.frame.size : size; }
@end

@interface NSHostingController : NSViewController
@property(nonatomic, strong) id rootView;
@property(nonatomic) NSUInteger sizingOptions;
@property(nonatomic) NSUInteger sceneBridgingOptions;
@property(nonatomic) NSUInteger safeAreaRegions;
- (instancetype)initWithRootView:(id)rootView;
- (instancetype)initWithCoder:(NSCoder *)coder rootView:(id)rootView;
- (NSSize)sizeThatFitsInSize:(NSSize)size;
@end

@implementation NSHostingController
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithRootView:(id)rootView {
    if (!(self = [super init])) return nil;
    _rootView = rootView;
    return self;
}
- (instancetype)initWithCoder:(NSCoder *)coder rootView:(id)rootView {
    return [self initWithRootView:rootView];
}
- (void)loadView {
    self.view = [[NSHostingView alloc] initWithRootView:_rootView];
}
- (NSSize)sizeThatFitsInSize:(NSSize)size { return size; }
@end

/* ================================================================ iOS UIView / UIViewController AppKit compat */

#if TARGET_OS_IPHONE
static void hk_uiview_setFrameSize(id self, SEL _cmd, CGSize size) {
    (void)_cmd;
    CGRect f = ((CGRect (*)(id, SEL))objc_msgSend)(self, sel_registerName("frame"));
    f.size = size;
    ((void (*)(id, SEL, CGRect))objc_msgSend)(self, sel_registerName("setFrame:"), f);
}
static void hk_uiview_setFrameOrigin(id self, SEL _cmd, CGPoint origin) {
    (void)_cmd;
    CGRect f = ((CGRect (*)(id, SEL))objc_msgSend)(self, sel_registerName("frame"));
    f.origin = origin;
    ((void (*)(id, SEL, CGRect))objc_msgSend)(self, sel_registerName("setFrame:"), f);
}
static BOOL hk_uiview_yes(id self, SEL _cmd) { (void)self; (void)_cmd; return YES; }
static void hk_uiview_noop(id self, SEL _cmd) { (void)self; (void)_cmd; }
static void hk_uiview_noop_obj(id self, SEL _cmd, id arg) { (void)self; (void)_cmd; (void)arg; }
static void hk_uiview_noop_bool(id self, SEL _cmd, BOOL flag) { (void)self; (void)_cmd; (void)flag; }
static void hk_uiview_setNeedsDisplayBool(id self, SEL _cmd, BOOL flag) {
    (void)_cmd;
    if (flag) ((void (*)(id, SEL))objc_msgSend)(self, sel_registerName("setNeedsDisplay"));
}
static NSUInteger hk_uiview_getUInt(id self, SEL _cmd) {
    return [objc_getAssociatedObject(self, _cmd) unsignedIntegerValue];
}
static void hk_uiview_setUInt(id self, SEL _cmd, NSUInteger val) {
    objc_setAssociatedObject(self, sel_registerName("sizingOptions"), @(val), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static id hk_uivc_getRepObj(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, sel_registerName("representedObject"));
}
static void hk_uivc_setRepObj(id self, SEL _cmd, id obj) {
    (void)_cmd;
    objc_setAssociatedObject(self, sel_registerName("representedObject"), obj, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void hk_install_uikit_swiftui_compat(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class uiv = objc_getClass("UIView");
        if (uiv) {
            /* class_addMethod never overwrites an existing UIKit implementation. */
            class_addMethod(uiv, sel_registerName("setFrameSize:"), (IMP)hk_uiview_setFrameSize, "v@:{CGSize=dd}");
            class_addMethod(uiv, sel_registerName("setFrameOrigin:"), (IMP)hk_uiview_setFrameOrigin, "v@:{CGPoint=dd}");
            class_addMethod(uiv, sel_registerName("wantsLayer"), (IMP)hk_uiview_yes, "B@:");
            class_addMethod(uiv, sel_registerName("setWantsLayer:"), (IMP)hk_uiview_noop_bool, "v@:B");
            class_addMethod(uiv, sel_registerName("isFlipped"), (IMP)hk_uiview_yes, "B@:");
            class_addMethod(uiv, sel_registerName("viewWillMoveToSuperview:"), (IMP)hk_uiview_noop_obj, "v@:@");
            class_addMethod(uiv, sel_registerName("viewDidMoveToSuperview"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uiv, sel_registerName("viewWillMoveToWindow:"), (IMP)hk_uiview_noop_obj, "v@:@");
            class_addMethod(uiv, sel_registerName("viewDidMoveToWindow"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uiv, sel_registerName("setNeedsDisplay:"), (IMP)hk_uiview_setNeedsDisplayBool, "v@:B");
            class_addMethod(uiv, sel_registerName("displayIfNeeded"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uiv, sel_registerName("display"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uiv, sel_registerName("layoutSubtreeIfNeeded"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uiv, sel_registerName("updateConstraintsForSubtreeIfNeeded"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uiv, sel_registerName("sizingOptions"), (IMP)hk_uiview_getUInt, "Q@:");
            class_addMethod(uiv, sel_registerName("setSizingOptions:"), (IMP)hk_uiview_setUInt, "v@:Q");
        }
        Class uivc = objc_getClass("UIViewController");
        if (uivc) {
            class_addMethod(uivc, sel_registerName("viewWillLayout"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uivc, sel_registerName("viewDidLayout"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uivc, sel_registerName("updateViewConstraints"), (IMP)hk_uiview_noop, "v@:");
            class_addMethod(uivc, sel_registerName("sizingOptions"), (IMP)hk_uiview_getUInt, "Q@:");
            class_addMethod(uivc, sel_registerName("setSizingOptions:"), (IMP)hk_uiview_setUInt, "v@:Q");
            class_addMethod(uivc, sel_registerName("representedObject"), (IMP)hk_uivc_getRepObj, "@@:");
            class_addMethod(uivc, sel_registerName("setRepresentedObject:"), (IMP)hk_uivc_setRepObj, "v@:@");
            class_addMethod(uivc, sel_registerName("dismissController:"), (IMP)hk_uiview_noop_obj, "v@:@");
            class_addMethod(uivc, sel_registerName("presentViewControllerAsSheet:"), (IMP)hk_uiview_noop_obj, "v@:@");
            class_addMethod(uivc, sel_registerName("presentViewControllerAsModalWindow:"), (IMP)hk_uiview_noop_obj, "v@:@");
        }
    });
}

__attribute__((constructor)) static void hk_swiftui_compat_ctor(void) {
    hk_install_uikit_swiftui_compat();
}
#endif

/* ================================================================ Dynamic SwiftUI symbol rewriter */

static void *swiftui_framework_handle(void) {
    static void *h = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = dlopen("/System/Library/Frameworks/SwiftUI.framework/SwiftUI", RTLD_LAZY | RTLD_NOLOAD);
        if (!h) h = dlopen("/System/Library/Frameworks/SwiftUI.framework/SwiftUI", RTLD_LAZY);
    });
    return h;
}

static int replace_all(const char *in, const char *from, const char *to, char *out, size_t out_cap) {
    size_t flen = strlen(from), tlen = strlen(to);
    const char *p = in;
    char *w = out, *end = out + out_cap - 1;
    int replaced = 0;
    while (*p) {
        const char *hit = strstr(p, from);
        if (!hit) {
            size_t rem = strlen(p);
            if (w + rem > end) return 0;
            memcpy(w, p, rem);
            w += rem;
            break;
        }
        size_t pre = (size_t)(hit - p);
        if (w + pre + tlen > end) return 0;
        memcpy(w, p, pre);
        w += pre;
        memcpy(w, to, tlen);
        w += tlen;
        p = hit + flen;
        replaced = 1;
    }
    *w = '\0';
    return replaced;
}

void *hk_swiftui_lookup(const char *install_name, const char *symbol) {
    if (!symbol || symbol[0] != '_') return NULL;

    /* Exact SwiftUI macOS intercepts that must override iOS SwiftUI.framework. */
    if (g_swiftui_app_main_fn && !strcmp(symbol, "_$s7SwiftUI3AppPAAE4mainyyFZ")) {
        hk_log("SwiftUI bridge: intercepting SwiftUI.App.main()");
        return g_swiftui_app_main_fn;
    }
    if (g_swiftui_color_fn && !strcmp(symbol, "_$s7SwiftUI5ColorV7nsColorACSo7NSColorC_tcfC")) {
        return g_swiftui_color_fn;
    }
    if (g_swiftui_image_fn && !strcmp(symbol, "_$s7SwiftUI5ImageV7nsImageACSo7NSImageC_tcfC")) {
        return g_swiftui_image_fn;
    }

    int is_swiftui = (install_name && strstr(install_name, "/SwiftUI.framework/")) ||
                     !strncmp(symbol, "_$s7SwiftUI", 11) || !strncmp(symbol, "_$S7SwiftUI", 11);
    if (!is_swiftui) return NULL;

    void *h = swiftui_framework_handle();
    if (!h) return NULL;

    /* If iOS SwiftUI.framework already exports the exact symbol, let the loader bind natively. */
    if (dlsym(h, symbol + 1)) return NULL;

    /* Otherwise rewrite macOS-specific SwiftUI types onto their iOS SwiftUI equivalents. */
    static const struct { const char *mac; const char *ios; } rewrites[] = {
        {"19NSHostingController", "19UIHostingController"},
        {"13NSHostingView", "14_UIHostingView"},
        {"26NSViewRepresentableContext", "26UIViewRepresentableContext"},
        {"36NSViewControllerRepresentableContext", "36UIViewControllerRepresentableContext"},
        {"19NSViewRepresentable", "19UIViewRepresentable"},
        {"29NSViewControllerRepresentable", "29UIViewControllerRepresentable"},
        {"28NSApplicationDelegateAdaptor", "28UIApplicationDelegateAdaptor"},
    };
    char buf1[1024], buf2[1024];
    if (strlen(symbol) >= sizeof buf1) return NULL;
    strcpy(buf1, symbol);
    int changed = 0;
    for (size_t i = 0; i < sizeof rewrites / sizeof *rewrites; i++) {
        if (replace_all(buf1, rewrites[i].mac, rewrites[i].ios, buf2, sizeof buf2)) {
            strcpy(buf1, buf2);
            changed = 1;
        }
    }
    if (changed) {
        void *resolved = dlsym(h, buf1 + 1);
        if (resolved) {
            hk_log("SwiftUI bridge: %s -> %s", symbol, buf1);
            return resolved;
        }
    }
    return NULL;
}
