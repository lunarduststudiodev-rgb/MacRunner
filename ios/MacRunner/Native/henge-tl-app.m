/* Mac apps with windows (experimental): an AppKit app loaded by Henge's translation layer and run on the main thread
   against Henge's AppKit (tl/shim/appkit), its windows shown by MacScreenView (Swift) through the calls below. */
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#if !TARGET_OS_OSX
#import <GameController/GameController.h>
#endif
#include <dlfcn.h>
#include <errno.h>
#include <execinfo.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

#include "henge-ios-jit.h"
#include "henge-tl.h"
#include "henge-vm.h"
#include "../../../tl/loader/tl_loader.h"
#include "../../../tl/shim/appkit/HKShim.h"

HengeDualMapping *henge_ios_jit_get_mapping(void);
extern _Atomic int henge_tl_ran;
void henge_tl_mark_ran(void); /* henge-tl.c: one program or app per launch */

static TlImage *g_exe;
static NSString *g_app;
static NSArray<NSString *> *g_args;
static void (*g_changed)(void);
static HKPresenter g_presenter = {{1180, 680}, 3, NULL};

static void log_line(const char *line) { fprintf(stderr, "%s\n", line); }

/* Henge's AppKit for what iOS lacks; iOS's own libraries for the rest. A library iOS keeps elsewhere (AudioUnit's
   calls are in AudioToolbox) is found by name among what is loaded. */
static void *shim_lookup(const char *install_name, const char *symbol) {
    void *s = hk_lookup(install_name, symbol);
    if (s) return s;
    if (symbol && symbol[0] == '_' && strncmp(symbol, "_OBJC_", 6))
        return dlsym(RTLD_DEFAULT, symbol + 1);
    return NULL;
}

/* iOS's library names. Built for the Mac (tests/test_tl_app), the frameworks whose Mac versions load the real
   AppKit are refused as well, as tl/tools/tlios does: on iOS they don't, and with AppKit loaded UIFoundation draws
   text the AppKit way, which iOS never does. */
static const char *map_name(const char *name, char *buf, size_t len) {
#if TARGET_OS_OSX
    static const char *const appkit_loaders[] = {"/AuthenticationServices.framework/", "/ScreenCaptureKit.framework/",
                                                 "/MediaPlayer.framework/", "/SafariServices.framework/",
                                                 "/LocalAuthenticationEmbeddedUI.framework/", "/Accessibility.framework/",
                                                 "/MetalKit.framework/", "/WebKit.framework/", "/AVKit.framework/", "/StoreKit.framework/", NULL};
    for (int i = 0; appkit_loaders[i]; i++)
        if (strstr(name, appkit_loaders[i])) return NULL;
#endif
    return tl_ios_map_install_name(name, buf, len);
}

/* A process the app starts inside Henge (processes as threads) runs as its own .app: a helper's bundle. */
static void process_started(int ns, const char *path) {
    const char *macos = strstr(path, ".app/Contents/MacOS/");
    if (!macos) return;
    char app[4096];
    snprintf(app, sizeof app, "%.*s", (int)(macos - path + 4), path);
    tl_adopt_ns_bundle(ns, app);
    fprintf(stderr, "henge: tl: process %d runs %s\n", ns, app);
}

/* Where each of the app's libraries went, for reading a crash's addresses later. */
static void image_linked(TlImage *im) {
    fprintf(stderr, "henge: tl: image %s at %p (%zu MB)\n", tl_image_path(im), tl_image_base(im), tl_image_size(im) >> 20);
}

static void window_changed(NSWindow *window, int visible) {
    (void)window, (void)visible;
    if (g_changed) g_changed();
}

/* Google Chrome itself (not Chromium): its pages need renderer processes. */
static BOOL is_branded_chrome(NSString *app) {
    NSString *fw = [app stringByAppendingPathComponent:@"Contents/Frameworks/Google Chrome Framework.framework"];
    return [[NSFileManager defaultManager] fileExistsAtPath:fw];
}

/* Whether a framework in the app's Contents/Frameworks is Chromium. Browsers ship "<Name> Framework.framework" with
   Chromium's helper apps inside (Chrome, Chromium, Helium, Brave, Edge...); CEF and Electron apps carry theirs by name. */
static BOOL is_chromium_framework(NSString *dir, NSString *name) {
    if ([name isEqualToString:@"Chromium Embedded Framework.framework"] || [name isEqualToString:@"Electron Framework.framework"])
        return YES;
    NSString *helpers = [dir stringByAppendingPathComponent:[name stringByAppendingPathComponent:@"Versions/Current/Helpers"]];
    return [name hasSuffix:@" Framework.framework"] && [[NSFileManager defaultManager] fileExistsAtPath:helpers];
}

/* What the app's main is given: for a browser built on Chromium (Chrome's open-source build, Electron and CEF apps
   alike) the switches that keep it in one process, without a JIT, drawing in software: what iOS allows. */
static NSArray<NSString *> *arguments_for(NSString *app, NSString *exe) {
    NSMutableArray *args = [NSMutableArray arrayWithObject:exe];
    NSString *fw = [app stringByAppendingPathComponent:@"Contents/Frameworks"];
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:fw error:nil];
    BOOL chromium = NO, branded = NO, electron = NO;
    for (NSString *n in names) {
        if (is_chromium_framework(fw, n))
            chromium = YES;
        if ([n isEqualToString:@"Google Chrome Framework.framework"] || [n hasPrefix:@"Google Chrome for Testing"]) branded = YES;
        if ([n isEqualToString:@"Electron Framework.framework"]) electron = YES;
    }
    if (chromium) {
        NSString *data = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:[@"Mac Apps/" stringByAppendingString:app.lastPathComponent.stringByDeletingPathExtension]];
        [[NSFileManager defaultManager] createDirectoryAtPath:data withIntermediateDirectories:YES attributes:nil error:nil];
        [args addObject:[@"--user-data-dir=" stringByAppendingString:data]];
        if (electron && !getenv("HENGE_TL_ELECTRON_SINGLE"))
            /* Electron does not run as one process (its windows wait for a renderer that never comes): its helpers run
               as processes inside Henge, as few as it allows. */
            [args addObjectsFromArray:@[
                @"--in-process-gpu", @"--enable-features=NetworkServiceInProcess2", @"--renderer-process-limit=1",
                @"--disable-site-isolation-trials", @"--disable-features=RemoteCoreAnimationAPI,SpareRendererForSitePerProcess",
            ]];
        else if (branded)
            /* Google builds Chrome without its in-process renderer (content/browser/browser_main_loop.cc), so its
               renderers run as processes inside Henge, as few as Chrome allows: the GPU and network services in
               the browser, one renderer, no site isolation, no extensions, no WebUI toolbar or preloaded WebUI
               (each would be another renderer, another copy of Chrome's 250 MB of code). */
            [args addObjectsFromArray:@[
                @"--in-process-gpu", @"--enable-features=NetworkServiceInProcess2", @"--renderer-process-limit=1",
                @"--process-per-site", @"--disable-site-isolation-trials", @"--disable-extensions",
                @"--disable-component-extensions-with-background-pages", @"--disable-default-apps",
                @"--disable-features=RemoteCoreAnimationAPI,SpareRendererForSitePerProcess,PreloadTopChromeWebUI,"
                @"WebUIToolbar,WebUIReloadButton,WebUIBackForwardButton,WebUIHomeButton,WebUISplitTabsButton,"
                @"InitialWebUI,InitialWebUIWithoutExtensions",
            ]];
        else if (electron)
            /* Electron as one process (HENGE_TL_ELECTRON_SINGLE): its Node.js has already enabled V8's WebAssembly
               trap handler in this process, and the renderer's second enabling would be fatal. Keep GPU and network
               services in-process too so no helper process loads a second copy of Electron Framework. */
            [args addObjectsFromArray:@[
                @"--single-process", @"--in-process-gpu", @"--enable-features=NetworkServiceInProcess2",
                @"--disable-features=RemoteCoreAnimationAPI,WebAssemblyTrapHandler,SpareRendererForSitePerProcess",
            ]];
        else
            [args addObjectsFromArray:@[@"--single-process", @"--disable-features=RemoteCoreAnimationAPI"]];
        [args addObjectsFromArray:@[
            @"--no-sandbox", @"--test-type", /* no "unsupported command-line flag" bar over the page */
            @"--js-flags=--jitless", @"--use-mock-keychain", @"--no-first-run",
            @"--no-default-browser-check", @"--disable-component-update", @"--disable-background-networking",
            @"--disable-gpu", @"--disable-gpu-compositing", @"--disable-software-rasterizer", @"--window-position=0,0",
            [NSString stringWithFormat:@"--window-size=%d,%d", (int)g_presenter.screen_size.width, (int)g_presenter.screen_size.height],
        ]];
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:[fw stringByAppendingPathComponent:@"UnityPlayer.dylib"]])
        [args addObjectsFromArray:@[@"-logFile", @"-"]];
    if ([app.lastPathComponent rangeOfString:@"Cyberpunk" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [exe.lastPathComponent rangeOfString:@"Cyberpunk" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        [args addObject:@"--launcher-skip"];
    }
    const char *extra = getenv("HENGE_TL_EXTRA_ARGS");
    if (extra && *extra) {
        const char *p = extra;
        while (*p) {
            while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
            if (!*p) break;
            NSMutableString *tok = [NSMutableString string];
            char quote = 0;
            while (*p) {
                if (quote) {
                    if (*p == quote) { quote = 0; p++; continue; }
                    if (quote == '"' && *p == '\\' && p[1]) { p++; }
                    [tok appendFormat:@"%c", *p++];
                } else {
                    if (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') break;
                    if (*p == '\'' || *p == '"') { quote = *p++; continue; }
                    if (*p == '\\' && p[1]) { p++; }
                    [tok appendFormat:@"%c", *p++];
                }
            }
            if (tok.length) [args addObject:tok];
        }
    }
    return args;
}

void henge_tl_app_set_screen(double width, double height, double scale) {
    g_presenter.screen_size = CGSizeMake(width, height);
    g_presenter.scale = scale;
}

void henge_tl_app_on_change(void (*callback)(void)) { g_changed = callback; }

int henge_tl_app_load(const char *app_path, char *err, size_t errlen) {
    @autoreleasepool {
        if (atomic_load(&henge_tl_ran)) return snprintf(err, errlen, "One Mac app per launch: quit Henge (swipe it away) and open it again."), -1;
        int vm = henge_vm_state();
        if (vm == 1 || vm == 3 || vm == 4) return snprintf(err, errlen, "Stop the Mac first: a Mac app and a Mac cannot run at once."), -1;
        HengeDualMapping *jit = henge_ios_jit_get_mapping();
        if (!jit || !jit->rw_addr || !jit->rx_addr) return snprintf(err, errlen, "Turn on JIT first."), -1;
        if (jit->size < (size_t)400 << 20) return snprintf(err, errlen, "The JIT region is too small (Settings > Performance > Code cache: 1 GB or more)."), -1;
        /* Google Chrome runs a renderer and a storage helper beside the browser, each with its own copy of Chrome's
           code (about 250 MB): four copies need the largest code cache. */
        if (is_branded_chrome(@(app_path)) && jit->size < (size_t)1400 << 20)
            return snprintf(err, errlen, "Google Chrome needs the largest code cache (Settings > Performance > Code cache: 1.5 GB). Chromium runs in less."), -1;
        HengeTlInfo info;
        if (henge_tl_info(app_path, &info, err, errlen)) return -1;
        static TlHost host;
        memset(&host, 0, sizeof host);
        size_t keep = (size_t)16 << 20; /* the region's start stays QEMU's way of finding it; the rest is the app's */
        tl_host_init_region(&host, jit->rx_addr + keep, jit->rw_addr + keep, jit->size - keep);
        host.map_install_name = map_name;
        host.shim_lookup = shim_lookup;
        host.log = log_line;
        host.soft_missing = 1;
        host.case_insensitive_fs = 1;
        host.no_processes = 1; /* iOS starts no processes: the app's own programs run inside Henge (below) */
        host.processes_as_threads = 1;
        host.process_started = process_started;
        host.image_linked = image_linked;
        BOOL needsChromiumHighHold = NO;
        if (app_path) {
            NSString *fwDir = [@(app_path) stringByAppendingPathComponent:@"Contents/Frameworks"];
            NSArray<NSString *> *fws = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:fwDir error:nil];
            for (NSString *fw in fws) {
                if (is_chromium_framework(fwDir, fw) ||
                    [fw localizedCaseInsensitiveContainsString:@"Electron"] ||
                    [fw localizedCaseInsensitiveContainsString:@"Chromium"] ||
                    [fw localizedCaseInsensitiveContainsString:@"CEF"]) {
                    needsChromiumHighHold = YES;
                    break;
                }
            }
        }
        if (!needsChromiumHighHold) {
            henge_ios_release_high_hold();
            host.high_rooms = 0;
            fprintf(stderr, "henge: tl: released 62 GB Chromium high hold (non-Chromium app)\n");
        } else {
            host.high_rooms = henge_ios_take_high_room(host.high_room, host.high_room_bytes); /* Chromium's large reservations */
        }
        g_presenter.window_changed = window_changed;
        hk_set_presenter(&g_presenter);
#if !TARGET_OS_OSX
        extern void hk_swiftui_app_main(void);
        extern void hk_swiftui_color_from_nscolor(void);
        extern void hk_swiftui_image_from_nsimage(void);
        extern void hk_swiftui_set_callbacks(void *app_main_fn, void *color_fn, void *image_fn);
        hk_swiftui_set_callbacks((void *)&hk_swiftui_app_main,
                                 (void *)&hk_swiftui_color_from_nscolor,
                                 (void *)&hk_swiftui_image_from_nsimage);
        /* AppKit's font methods onto UIKit's font class (only those it lacks), now that a Mac app runs. Not on a Mac:
           there CoreText fonts are plain CF objects, and macOS's UIFoundation would take them for AppKit's. */
        hk_font_adopt(nil);
        hk_surfaces_as_images(); /* a compositor's IOSurface frames, shown */
        hk_layer_autoresizing(); /* and layers sized by their autoresizing masks, as on a Mac */
        extern void hk_install_mac_fs_compat(void);
        hk_install_mac_fs_compat(); /* expose MacRunner Files + linked iPad folders to Mac file browsers */
#else
        if (getenv("HK_SURFACE_COPY")) hk_surfaces_as_images(); /* the Mac test of the iOS way */
#endif
        atomic_store(&henge_tl_ran, 1);
        henge_tl_mark_ran();
        NSString *app_dir = [@(app_path) stringByDeletingLastPathComponent];
        if (app_dir.length > 1) {
            if (chdir(app_dir.fileSystemRepresentation) == 0)
                fprintf(stderr, "henge: tl: cwd -> %s\n", app_dir.fileSystemRepresentation);
            else
                fprintf(stderr, "henge: tl: chdir(%s) failed: %s\n", app_dir.fileSystemRepresentation, strerror(errno));
        }
        /* OpenImageIO probes the OCIO config with heuristics and catches the exception it raises for color spaces
           absent from Blender's config. Our loader's dynamic unwinder cannot catch that C++ exception across images,
           so ask OIIO to skip its built-in-config heuristics; Blender's own color management is unaffected. */
        if (!getenv("OIIO_DISABLE_BUILTIN_OCIO_CONFIGS"))
            setenv("OIIO_DISABLE_BUILTIN_OCIO_CONFIGS", "1", 1);
        fprintf(stderr, "henge: tl: loading the app %s\n", info.executable);
        g_exe = tl_load(&host, info.executable, err, errlen);
        if (!g_exe) return -1;
        g_app = @(app_path);
#if TARGET_OS_OSX
        tl_main_bundle_for_everyone(); /* the Mac test only: see tl_loader.h */
#endif
        /* The app's code sees its bundle as the main bundle; Henge keeps its own (tl_bundle.m). */
        if (tl_adopt_main_bundle(app_path)) fprintf(stderr, "henge: tl: %s has no bundle identifier\n", app_path);
        g_args = arguments_for(g_app, @(info.executable));
        fprintf(stderr, "henge: tl: loaded %zu MB at %p\n", tl_image_size(g_exe) >> 20, tl_image_base(g_exe));
        return 0;
    }
}

/* HENGE_TL_DUMP=1 (henge-env.txt on the phone): each shown window's layer tree, logged 15 and 40 s after the app starts,
   with where it hangs in Henge's screen: for seeing why something the app draws does not show. */
static const char *bg_text(CGColorRef c) {
    static char buf[96];
    if (!c) return "";
    const CGFloat *k = CGColorGetComponents(c);
    size_t n = CGColorGetNumberOfComponents(c);
    if (n >= 4) snprintf(buf, sizeof buf, " bg(%.2f,%.2f,%.2f a=%.2f)", k[0], k[1], k[2], k[3]);
    else if (n == 2) snprintf(buf, sizeof buf, " bg(gray %.2f a=%.2f)", k[0], k[1]);
    else snprintf(buf, sizeof buf, " bg(%zu comps)", n);
    return buf;
}

static void dump_layer(CALayer *l, int depth) {
    if (depth > 14) return;
    CGRect f = l.frame;
    id c = l.contents;
    const char *kind = !c ? "" : CFGetTypeID((__bridge CFTypeRef)c) == CGImageGetTypeID() ? " image" : " contents:other";
    if (c && CFGetTypeID((__bridge CFTypeRef)c) == CGImageGetTypeID())
        fprintf(stderr, "%*s%s {%.0f,%.0f,%.0f,%.0f}%s %zux%zu scale=%.1f grav=%s%s%s%s op=%.2f%s\n", depth * 2, "", object_getClassName(l),
                f.origin.x, f.origin.y, f.size.width, f.size.height, kind, CGImageGetWidth((__bridge CGImageRef)c),
                CGImageGetHeight((__bridge CGImageRef)c), l.contentsScale, l.contentsGravity.UTF8String, l.hidden ? " HIDDEN" : "",
                l.geometryFlipped ? " flipped" : "", l.masksToBounds ? " clip" : "", l.opacity,
                CATransform3DIsIdentity(l.transform) ? "" : " transform");
    else
        fprintf(stderr, "%*s%s {%.0f,%.0f,%.0f,%.0f}%s%s%s%s%s op=%.2f%s sub=%lu\n", depth * 2, "", object_getClassName(l), f.origin.x,
                f.origin.y, f.size.width, f.size.height, kind, bg_text(l.backgroundColor), l.hidden ? " HIDDEN" : "",
                l.geometryFlipped ? " flipped" : "", l.masksToBounds ? " clip" : "", l.opacity,
                CATransform3DIsIdentity(l.transform) ? "" : " transform", (unsigned long)l.sublayers.count);
    for (CALayer *sub in l.sublayers) dump_layer(sub, depth + 1);
}

static void dump_windows(void) {
    NSArray<NSWindow *> *ws = hk_visible_windows();
    fprintf(stderr, "henge: tl: dump: %lu windows\n", (unsigned long)ws.count);
    for (NSWindow *w in ws) {
        CALayer *root = [w hk_rootLayer];
        fprintf(stderr, "henge: tl: dump: window %s frame {%.0f,%.0f,%.0f,%.0f}; hangs in:", object_getClassName(w), w.frame.origin.x,
                w.frame.origin.y, w.frame.size.width, w.frame.size.height);
        for (CALayer *up = root.superlayer; up; up = up.superlayer)
            fprintf(stderr, " %s{%.0f,%.0f,%.0f,%.0f}%s", object_getClassName(up), up.frame.origin.x, up.frame.origin.y, up.frame.size.width,
                    up.frame.size.height, up.geometryFlipped ? "F" : "");
        fprintf(stderr, "\n");
        dump_layer(root, 1);
    }
}

static void tl_ensure_symlink(NSFileManager *fm, NSString *linkPath, NSString *targetPath) {
    if (!linkPath.length || !targetPath.length) return;
    NSString *existing = [fm destinationOfSymbolicLinkAtPath:linkPath error:nil];
    if (existing) {
        if ([existing isEqualToString:targetPath]) return;
        [fm removeItemAtPath:linkPath error:nil];
    } else if ([fm fileExistsAtPath:linkPath]) {
        return;
    }
    [fm createSymbolicLinkAtPath:linkPath withDestinationPath:targetPath error:nil];
}

static NSString *tl_shared_home(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *home = nil;
    const char *custom = getenv("HENGE_TL_HOME");
    if (custom && *custom) {
        home = @(custom);
    } else {
        home = [docs stringByAppendingPathComponent:@"Shared/MacHome"];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *sub in @[@"Desktop", @"Downloads", @"Documents", @"Movies", @"Music", @"Pictures",
                            @"Library/Application Support", @"Library/Preferences", @"Library/Fonts"]) {
        [fm createDirectoryAtPath:[home stringByAppendingPathComponent:sub]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
    }
    if (docs.length) {
        NSString *filesDir = [docs stringByAppendingPathComponent:@"Files"];
        NSString *ipadFoldersDir = [docs stringByAppendingPathComponent:@"iPad Folders"];
        [fm createDirectoryAtPath:filesDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:ipadFoldersDir withIntermediateDirectories:YES attributes:nil error:nil];
        tl_ensure_symlink(fm, [home stringByAppendingPathComponent:@"Files"], filesDir);
        tl_ensure_symlink(fm, [home stringByAppendingPathComponent:@"iPad Folders"], ipadFoldersDir);
        tl_ensure_symlink(fm, [home stringByAppendingPathComponent:@"MacRunner"], docs);
    }
    return home;
}

#if !TARGET_OS_OSX
/* Real gamepad bridge (ported from CYPort): keep authentic Sony DualSense / DualShock 4,
   present unknown third-party pads as Xbox One so games like Cyberpunk accept them, and
   announce pads connected before launch if the game has not installed handlers yet. */
static IMP g_tl_orig_gc_category;
static int g_tl_gc_installed;

static NSString *tl_gc_productCategory(GCController *self, SEL _cmd) {
    NSString *c = ((NSString *(*)(id, SEL))g_tl_orig_gc_category)(self, _cmd);
    const char *spoof = getenv("HENGE_TL_GC_SPOOF");
    if (spoof && !strcmp(spoof, "0")) return c;
    if (!self.extendedGamepad || [c isEqualToString:GCProductCategoryXboxOne]) return c;
    if ([c isEqualToString:GCProductCategoryDualShock4] || [c isEqualToString:GCProductCategoryDualSense]) {
        NSString *v = self.vendorName ?: @"";
        BOOL sony = !v.length || [v isEqualToString:@"Wireless Controller"];
        for (NSString *k in @[@"DualSense", @"DUALSHOCK", @"Sony"])
            if ([v rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) sony = YES;
        if (sony) return c;
    }
    fprintf(stderr, "henge: tl: controller '%s' (%s) presented as Xbox One\n",
            (self.vendorName ?: @"").UTF8String, (c ?: @"").UTF8String);
    return GCProductCategoryXboxOne;
}

static void tl_gc_announce_existing(void) {
    for (GCController *c in [GCController controllers]) {
        if (c.isSnapshot || !c.extendedGamepad) continue;
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (gp.valueChangedHandler || gp.leftThumbstick.valueChangedHandler ||
            gp.rightThumbstick.valueChangedHandler || gp.dpad.valueChangedHandler ||
            gp.buttonA.valueChangedHandler) continue;
        fprintf(stderr, "henge: tl: announcing already-connected controller '%s' (%s)\n",
                (c.vendorName ?: @"").UTF8String, (c.productCategory ?: @"").UTF8String);
        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:c];
    }
}

static void tl_gc_schedule(double delay_sec) {
    CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent() + delay_sec, 0, 0, 0,
                                                          ^(CFRunLoopTimerRef timer) {
                                                              (void)timer;
                                                              tl_gc_announce_existing();
                                                          });
    CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
    CFRelease(t);
}

static void tl_gc_install(void) {
    if (g_tl_gc_installed) return;
    g_tl_gc_installed = 1;
    Method pc = class_getInstanceMethod(GCController.class, @selector(productCategory));
    if (pc && !g_tl_orig_gc_category)
        g_tl_orig_gc_category = method_setImplementation(pc, (IMP)tl_gc_productCategory);
    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
    [NSNotificationCenter.defaultCenter addObserverForName:@"NSApplicationDidFinishLaunchingNotification" object:nil queue:nil
                                                usingBlock:^(NSNotification *note) {
                                                    (void)note;
                                                    tl_gc_schedule(2.0);
                                                    tl_gc_schedule(5.0);
                                                }];
    tl_gc_schedule(3.5);
    fprintf(stderr, "henge: tl: GameController bridge installed (controllers=%lu)\n",
            (unsigned long)[GCController controllers].count);
}
#else
static void tl_gc_install(void) {}
#endif

extern char **environ;

static pthread_t g_wd_main_thread;
static _Atomic int g_wd_running;
static _Atomic int g_wd_beat;

static void tl_freeze_sig_handler(int sig) {
    (void)sig;
    const char *hdr = "\n*** MAIN THREAD FREEZE DETECTED (>6s) ***\n--- main thread backtrace ---\n";
    (void)write(STDERR_FILENO, hdr, strlen(hdr));
    void *frames[64];
    int n = backtrace(frames, 64);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    tl_gap_dump_fd(STDERR_FILENO);
    const char *ftr = "--- end freeze dump ---\n";
    (void)write(STDERR_FILENO, ftr, strlen(ftr));
}

static void *tl_watchdog_thread(void *arg) {
    (void)arg;
    int elapsed = 0;
    int stalled = 0;
    int dumped_windows = 0;
    while (atomic_load(&g_wd_running)) {
        atomic_store(&g_wd_beat, 0);
        CFRunLoopRef main_rl = CFRunLoopGetMain();
        if (main_rl) {
            CFRunLoopPerformBlock(main_rl, kCFRunLoopCommonModes, ^{
                atomic_store(&g_wd_beat, 1);
            });
            CFRunLoopWakeUp(main_rl);
        }
        sleep(2);
        if (!atomic_load(&g_wd_running)) break;
        elapsed += 2;
        if (atomic_load(&g_wd_beat)) {
            stalled = 0;
            if (!dumped_windows && elapsed >= 10 && main_rl) {
                dumped_windows = 1;
                CFRunLoopPerformBlock(main_rl, kCFRunLoopCommonModes, ^{
                    fprintf(stderr, "henge: tl: watchdog alive at %ds (windows=%d, hosted=%d)\n",
                            elapsed, (int)hk_visible_windows().count, (int)hk_hosted_uiviews().count);
                    dump_windows();
                });
                CFRunLoopWakeUp(main_rl);
            }
        } else {
            stalled += 2;
            if (stalled == 6 || stalled == 20) {
                struct sigaction sa, prev;
                memset(&sa, 0, sizeof sa);
                sa.sa_handler = tl_freeze_sig_handler;
                sigemptyset(&sa.sa_mask);
                if (sigaction(SIGUSR2, &sa, &prev) == 0) {
                    pthread_kill(g_wd_main_thread, SIGUSR2);
                    usleep(200000);
                    sigaction(SIGUSR2, &prev, NULL);
                }
            }
        }
    }
    return NULL;
}

int henge_tl_app_run(void) {
    if (!g_exe) return -1;
    NSString *home = tl_shared_home();
    setenv("HOME", home.UTF8String, 1);
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length) setenv("TMPDIR", tmp.UTF8String, 1);
    /* Blender locates its bundled OpenColorIO config through its appdir heuristics; point the documented env
       overrides at <app>/Contents/Resources/<ver>/datafiles when present so color management always loads. */
    if (g_app) {
        NSString *res = [g_app stringByAppendingPathComponent:@"Contents/Resources"];
        BOOL blender = [g_app.lastPathComponent.lowercaseString containsString:@"blender"];
        BOOL found = NO;
        NSArray<NSString *> *vers = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:res error:nil];
        for (NSString *ver in vers) {
            NSString *data = [[res stringByAppendingPathComponent:ver] stringByAppendingPathComponent:@"datafiles"];
            NSString *ocio = [data stringByAppendingPathComponent:@"colormanagement/config.ocio"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:ocio]) {
                found = YES;
                if (!getenv("BLENDER_SYSTEM_DATAFILES")) {
                    setenv("BLENDER_SYSTEM_DATAFILES", data.fileSystemRepresentation, 1);
                    fprintf(stderr, "henge: tl: bundled datafiles -> %s\n", data.fileSystemRepresentation);
                }
                if (!getenv("OCIO")) {
                    setenv("OCIO", ocio.fileSystemRepresentation, 1);
                    fprintf(stderr, "henge: tl: bundled OCIO config -> %s\n", ocio.fileSystemRepresentation);
                }
                break;
            }
        }
        if (!found && blender)
            fprintf(stderr, "henge: tl: no bundled colormanagement config under %s\n", res.fileSystemRepresentation);
    }
    int argc = (int)g_args.count;
    const char **argv = calloc((size_t)argc + 1, sizeof *argv);
    for (int i = 0; i < argc; i++) argv[i] = strdup(g_args[i].UTF8String);
    size_t envc = 0;
    if (environ) while (environ[envc]) envc++;
    const char **envp = calloc(envc + 1, sizeof *envp);
    for (size_t i = 0; i < envc; i++) envp[i] = strdup(environ[i]);
    if (getenv("HENGE_TL_DUMP"))
        for (int i = 0; i < 2; i++) {
            CFRunLoopTimerRef d = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent() + (i ? 40 : 15), 0, 0, 0,
                                                                  ^(CFRunLoopTimerRef timer) { dump_windows(); });
            CFRunLoopAddTimer(CFRunLoopGetMain(), d, kCFRunLoopCommonModes);
            CFRelease(d);
        }
    tl_gc_install();
    g_wd_main_thread = pthread_self();
    atomic_store(&g_wd_running, 1);
    pthread_t wd_tid;
    if (pthread_create(&wd_tid, NULL, tl_watchdog_thread, NULL) == 0) pthread_detach(wd_tid);
    fprintf(stderr, "henge: tl: running the app's main on the main thread\n");
    int rc = tl_run_main(g_exe, argc, argv, envp);
    atomic_store(&g_wd_running, 0);
    fprintf(stderr, "henge: tl: the app's main returned %d\n", rc);
    return rc;
}

/* Enters the app's main from a run-loop timer on the main thread, not from a main-queue block: the app's run loop
   then owns the main thread, and a block would keep every later main-queue block (SwiftUI's, Swift concurrency's
   main actor) waiting until the app quits. */
void henge_tl_app_run_soon(void (*finished)(int)) {
    CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent() + 0.05, 0, 0, 0, ^(CFRunLoopTimerRef timer) {
        (void)timer;
        int rc = henge_tl_app_run();
        if (finished) finished(rc);
    });
    CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
    CFRelease(t);
}

/* ---- windows, for MacScreenView ---- */

static NSArray<NSWindow *> *shown(void) { return hk_visible_windows(); }

int henge_tl_app_window_count(void) { return (int)shown().count; }

int henge_tl_app_hosted_uiview_count(void) { return (int)hk_hosted_uiviews().count; }

void *henge_tl_app_hosted_uiview(int index) {
    NSArray *vs = hk_hosted_uiviews();
    return index >= 0 && index < (int)vs.count ? (__bridge void *)vs[index] : NULL;
}

void *henge_tl_app_window_layer(int index) {
    NSArray *ws = shown();
    return index >= 0 && index < (int)ws.count ? (__bridge void *)[ws[index] hk_rootLayer] : NULL;
}

int henge_tl_app_window_frame(int index, double *x, double *y, double *w, double *h) {
    NSArray<NSWindow *> *ws = shown();
    if (index < 0 || index >= (int)ws.count) return -1;
    NSRect f = ws[index].frame;
    *x = f.origin.x, *y = f.origin.y, *w = f.size.width, *h = f.size.height;
    return 0;
}

double henge_tl_app_screen_height(void) { return g_presenter.screen_size.height; }

/* A point on the screen (points, origin bottom left) to the frontmost window under it and a point in it. */
static NSWindow *window_at(double sx, double sy, CGPoint *local) {
    for (NSWindow *w in [shown() reverseObjectEnumerator]) {
        NSRect f = w.frame;
        if (sx >= f.origin.x && sx < NSMaxX(f) && sy >= f.origin.y && sy < NSMaxY(f)) {
            *local = CGPointMake(sx - f.origin.x, sy - f.origin.y);
            return w;
        }
    }
    return nil;
}

static __weak NSWindow *g_grab; /* the window a drag started in keeps it */
static uint32_t g_grab_buttons;

static BOOL is_mouse_down(int type) {
    return type == NSEventTypeLeftMouseDown || type == NSEventTypeRightMouseDown || type == NSEventTypeOtherMouseDown;
}
static BOOL is_mouse_up(int type) {
    return type == NSEventTypeLeftMouseUp || type == NSEventTypeRightMouseUp || type == NSEventTypeOtherMouseUp;
}
static BOOL is_mouse_drag(int type) {
    return type == NSEventTypeLeftMouseDragged || type == NSEventTypeRightMouseDragged || type == NSEventTypeOtherMouseDragged;
}
static uint32_t grab_bit(int type, int button) {
    if (button >= 0 && button < 32) return 1u << button;
    if (type == NSEventTypeRightMouseDown || type == NSEventTypeRightMouseUp || type == NSEventTypeRightMouseDragged) return 2u;
    if (type == NSEventTypeOtherMouseDown || type == NSEventTypeOtherMouseUp || type == NSEventTypeOtherMouseDragged) return 4u;
    return 1u;
}

void henge_tl_app_mouse_button(int type, double sx, double sy, int clicks, unsigned long flags, int button) {
    CGPoint local = CGPointZero;
    NSWindow *w = nil;
    if (g_grab && (is_mouse_drag(type) || is_mouse_up(type))) {
        w = g_grab;
        local = CGPointMake(sx - w.frame.origin.x, sy - w.frame.origin.y);
    } else {
        w = window_at(sx, sy, &local);
    }
    if (!w && (is_mouse_drag(type) || is_mouse_up(type))) {
        w = NSApp.keyWindow ?: shown().lastObject;
        if (w) local = CGPointMake(sx - w.frame.origin.x, sy - w.frame.origin.y);
    }
    if (getenv("HK_LOG_EVENTS") && type != NSEventTypeMouseMoved && !is_mouse_drag(type))
        fprintf(stderr, "henge: tl: mouse %d (btn %d) at %.0f,%.0f (%d clicks): %s\n", type, button, sx, sy, clicks, w ? "a window" : "no window there");
    if (!w) return;
    if (is_mouse_down(type)) {
        g_grab = w;
        g_grab_buttons |= grab_bit(type, button);
    }
    if (is_mouse_up(type)) {
        g_grab_buttons &= ~grab_bit(type, button);
        if (!g_grab_buttons) g_grab = nil;
    }
    hk_post_mouse_button(w, (NSEventType)type, local, flags, clicks, button);
}

void henge_tl_app_mouse(int type, double sx, double sy, int clicks, unsigned long flags) {
    henge_tl_app_mouse_button(type, sx, sy, clicks, flags, -1);
}

void henge_tl_app_tablet_mouse(int type, double sx, double sy, int clicks, unsigned long flags,
                               float pressure, double tilt_x, double tilt_y, float rotation, int device_type) {
    CGPoint local = CGPointZero;
    NSWindow *w = nil;
    if (g_grab && (is_mouse_drag(type) || is_mouse_up(type))) {
        w = g_grab;
        local = CGPointMake(sx - w.frame.origin.x, sy - w.frame.origin.y);
    } else {
        w = window_at(sx, sy, &local);
    }
    if (!w && (is_mouse_drag(type) || is_mouse_up(type))) {
        w = NSApp.keyWindow ?: shown().lastObject;
        if (w) local = CGPointMake(sx - w.frame.origin.x, sy - w.frame.origin.y);
    }
    if (!w) return;
    if (is_mouse_down(type)) {
        g_grab = w;
        g_grab_buttons |= grab_bit(type, -1);
    }
    if (is_mouse_up(type)) {
        g_grab_buttons &= ~grab_bit(type, -1);
        if (!g_grab_buttons) g_grab = nil;
    }
    hk_post_tablet_mouse(w, (NSEventType)type, local, flags, clicks, pressure, NSMakePoint(tilt_x, tilt_y), rotation, (NSUInteger)device_type);
}

void henge_tl_app_tablet_proximity(double sx, double sy, int entering, int device_type) {
    CGPoint local = CGPointZero;
    NSWindow *w = window_at(sx, sy, &local) ?: NSApp.keyWindow ?: shown().lastObject;
    if (!w) return;
    hk_post_tablet_proximity(w, local, entering != 0, (NSUInteger)device_type);
}

void henge_tl_app_scroll(double sx, double sy, double dx, double dy, int phase) {
    CGPoint local = CGPointZero;
    NSWindow *w = window_at(sx, sy, &local) ?: NSApp.keyWindow ?: shown().lastObject;
    if (w) {
        if (!window_at(sx, sy, &local)) local = CGPointMake(sx - w.frame.origin.x, sy - w.frame.origin.y);
        hk_post_scroll(w, local, dx, dy, (NSEventPhase)phase);
    }
}

void henge_tl_app_magnify(double sx, double sy, double magnification, int phase) {
    CGPoint local = CGPointZero;
    NSWindow *w = window_at(sx, sy, &local) ?: NSApp.keyWindow ?: shown().lastObject;
    if (w) {
        if (!window_at(sx, sy, &local)) local = CGPointMake(sx - w.frame.origin.x, sy - w.frame.origin.y);
        hk_post_magnify(w, local, magnification, (NSEventPhase)phase);
    }
}

void henge_tl_app_key(int down, unsigned short keycode, const char *chars, unsigned long flags) {
    NSWindow *w = NSApp.keyWindow ?: shown().lastObject;
    if (!w) return;
    NSString *c = chars ? @(chars) : @"";
    hk_post_key(w, down ? NSEventTypeKeyDown : NSEventTypeKeyUp, keycode, c, c, flags);
}

void henge_tl_app_flags_changed(unsigned long flags) {
    NSWindow *w = NSApp.keyWindow ?: shown().lastObject;
    if (!w) return;
    hk_post_flags_changed(w, flags);
}

uint64_t henge_tl_app_cursor_warp_sync(double *x, double *y) {
    return hk_mouse_warp_sync(x, y);
}

extern int hk_cursor_is_hidden(void);
extern int hk_mouse_is_locked(void);
extern void hk_set_cursor_callback(void (*cb)(void));
extern void hk_post_mouse_delta(NSWindow *window, CGFloat dx, CGFloat dy, NSEventModifierFlags flags);

int henge_tl_app_cursor_hidden(void) { return hk_cursor_is_hidden(); }
int henge_tl_app_mouse_locked(void) { return hk_mouse_is_locked(); }
void henge_tl_app_on_cursor_change(void (*callback)(void)) { hk_set_cursor_callback(callback); }
void henge_tl_app_mouse_delta(double dx, double dy, unsigned long flags) {
    NSWindow *w = NSApp.keyWindow ?: shown().lastObject;
    if (!w) return;
    hk_post_mouse_delta(w, dx, dy, flags);
}

/* ---- the menu bar's menus, for MacScreenView's menu button ---- */

static NSArray *menu_items(NSMenu *menu, NSArray<NSNumber *> *path, int depth) {
    if (depth) [menu hk_prepare]; /* menuNeedsUpdate: (menus filled as they open) and the items' enabling */
    NSMutableArray *out = [NSMutableArray array];
    NSArray<NSMenuItem *> *items = menu.itemArray;
    for (NSUInteger i = 0; i < items.count; i++) {
        NSMenuItem *it = items[i];
        if (it.isHidden || ([it respondsToSelector:NSSelectorFromString(@"isAlternate")] && ((BOOL (*)(id, SEL))objc_msgSend)(it, NSSelectorFromString(@"isAlternate")))) continue;
        NSArray *here = [path arrayByAddingObject:@(i)];
        if (it.isSeparatorItem) {
            [out addObject:@{@"separator" : @YES, @"path" : here}];
            continue;
        }
        NSString *title = it.title ?: @"";
        if (!depth && i == 0 && it.submenu) /* the application menu: titled with the app's name */
            title = [[g_app lastPathComponent] stringByDeletingPathExtension] ?: title;
        if (!title.length) continue;
        NSMutableDictionary *d = [@{@"title" : title, @"enabled" : @(it.isEnabled || (!depth && it.submenu)), @"state" : @(it.state),
                                    @"path" : here} mutableCopy];
        if (it.submenu && depth < 4) d[@"children"] = menu_items(it.submenu, here, depth + 1);
        [out addObject:d];
    }
    return out;
}

const void *henge_tl_app_main_menu(void) {
    NSMenu *bar = NSApp.mainMenu;
    if (!bar.numberOfItems) return NULL;
    @autoreleasepool {
        return (__bridge_retained const void *)menu_items(bar, @[], 0);
    }
}

void henge_tl_app_menu_choose(const int *path, int depth) {
    NSMenu *menu = NSApp.mainMenu;
    for (int d = 0; menu && d < depth; d++) {
        NSMenuItem *it = [menu itemAtIndex:path[d]];
        if (!it) return;
        if (d == depth - 1) {
            if (getenv("HK_LOG_EVENTS")) fprintf(stderr, "henge: tl: menu bar item \"%s\" chosen\n", it.title.UTF8String);
            if (!it.isEnabled) return;
            /* sent from the app's run loop, as a menu's action is, not from inside iOS's menu callback */
            NSMenu *m = menu;
            NSInteger at = path[d];
            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ [m performActionForItemAtIndex:at]; });
            CFRunLoopWakeUp(CFRunLoopGetMain());
            return;
        }
        menu = it.submenu;
    }
}
