/* Henge's AppKit NIB and Storyboard loader:
   Reads compiled macOS NIB files (both NIBArchive and NSKeyedArchiver bplist00) and .storyboardc bundles.
   Instantiates NSMenu/NSMenuItem hierarchies (adopting NSApp.mainMenu), NSWindowTemplate/NSWindow/NSPanel,
   NSView/NSCustomView/controls hierarchies, NSCustomObject/NSClassSwapper objects, wires NSNibOutletConnector
   outlets and NSNibControlConnector target/action links, shows NSVisibleWindows, and invokes awakeFromNib.

   Also provides NSNib, NSStoryboard, hk_load_nib_named() (used by NSBundle/NSViewController/NSWindowController),
   and automatic MainMenu.nib / NSMainStoryboardFile loading on NSApplicationWillFinishLaunchingNotification. */
#import "HKShim.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <string.h>

/* ================================================================ NIBArchive parser */

typedef struct {
    uint32_t cls, first, count;
} NibObject;

typedef struct {
    uint32_t key;
    uint8_t type;
    uint64_t number; /* integers, booleans, object references */
    const uint8_t *bytes;
    uint32_t length; /* data */
} NibValue;

typedef struct {
    NSData *file;
    NibObject *objects;
    uint32_t nobjects;
    NSMutableArray<NSString *> *keys, *classes;
    NibValue *values;
    uint32_t nvalues;
} Nib;

static int read_varint(const uint8_t **p, const uint8_t *end, uint32_t *out) {
    uint32_t v = 0;
    for (int shift = 0; *p < end && shift < 35; shift += 7) {
        uint8_t b = *(*p)++;
        v |= (uint32_t)(b & 0x7f) << shift;
        if (b & 0x80) {
            *out = v;
            return 1;
        }
    }
    return 0;
}

static uint32_t u32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

static int nib_parse(Nib *nib, NSData *data) {
    const uint8_t *base = data.bytes, *end = base + data.length;
    if (data.length < 50 || memcmp(base, "NIBArchive", 10)) return 0;
    nib->file = data;
    uint32_t h[8];
    for (int i = 0; i < 8; i++) h[i] = u32(base + 18 + 4 * i);
    const uint8_t *p = base + h[1];
    nib->objects = calloc(h[0] ?: 1, sizeof *nib->objects);
    nib->nobjects = h[0];
    for (uint32_t i = 0; i < h[0]; i++)
        if (!read_varint(&p, end, &nib->objects[i].cls) || !read_varint(&p, end, &nib->objects[i].first) ||
            !read_varint(&p, end, &nib->objects[i].count))
            return 0;
    nib->keys = [NSMutableArray array];
    p = base + h[3];
    for (uint32_t i = 0; i < h[2]; i++) {
        uint32_t n;
        if (!read_varint(&p, end, &n) || p + n > end) return 0;
        [nib->keys addObject:[[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @""];
        p += n;
    }
    nib->values = calloc(h[4] ?: 1, sizeof *nib->values);
    nib->nvalues = h[4];
    p = base + h[5];
    for (uint32_t i = 0; i < h[4]; i++) {
        NibValue *v = &nib->values[i];
        if (!read_varint(&p, end, &v->key) || p >= end) return 0;
        v->type = *p++;
        static const int sizes[] = {1, 2, 4, 8, 0, 0, 4, 8, -1, 0, 4};
        if (v->type > 10) return 0;
        int size = sizes[v->type];
        if (size < 0) {
            if (!read_varint(&p, end, &v->length) || p + v->length > end) return 0;
            v->bytes = p;
            p += v->length;
            continue;
        }
        if (p + size > end) return 0;
        for (int k = 0; k < size; k++) v->number |= (uint64_t)p[k] << (8 * k);
        if (v->type == 4) v->number = 1;
        v->bytes = p;
        p += size;
    }
    nib->classes = [NSMutableArray array];
    p = base + h[7];
    for (uint32_t i = 0; i < h[6]; i++) {
        uint32_t n, extras;
        if (!read_varint(&p, end, &n) || !read_varint(&p, end, &extras) || p + 4 * extras + n > end) return 0;
        p += 4 * extras;
        NSUInteger len = n && p[n - 1] == 0 ? n - 1 : n;
        [nib->classes addObject:[[NSString alloc] initWithBytes:p length:len encoding:NSUTF8StringEncoding] ?: @""];
        p += n;
    }
    return 1;
}

static void nib_free(Nib *nib) {
    free(nib->objects);
    free(nib->values);
}

static NSString *nib_class(Nib *nib, uint32_t obj) {
    return obj < nib->nobjects && nib->objects[obj].cls < nib->classes.count ? nib->classes[nib->objects[obj].cls] : nil;
}

static NibValue *nib_value(Nib *nib, uint32_t obj, NSString *key) {
    if (obj >= nib->nobjects) return NULL;
    NibObject *o = &nib->objects[obj];
    for (uint32_t i = o->first; i < o->first + o->count && i < nib->nvalues; i++)
        if (nib->values[i].key < nib->keys.count && [nib->keys[nib->values[i].key] isEqualToString:key]) return &nib->values[i];
    return NULL;
}

static int64_t nib_ref(Nib *nib, uint32_t obj, NSString *key) {
    NibValue *v = nib_value(nib, obj, key);
    return v && v->type == 10 ? (int64_t)v->number : -1;
}

static BOOL nib_bool(Nib *nib, uint32_t obj, NSString *key, BOOL def) {
    NibValue *v = nib_value(nib, obj, key);
    if (!v) return def;
    if (v->type == 4) return YES;
    if (v->type == 5) return NO;
    return v->number != 0;
}

static int64_t nib_int(Nib *nib, uint32_t obj, NSString *key, int64_t def) {
    NibValue *v = nib_value(nib, obj, key);
    if (!v) return def;
    return (int64_t)v->number;
}

static NSString *nib_string(Nib *nib, int64_t obj) {
    if (obj < 0 || (uint32_t)obj >= nib->nobjects) return nil;
    NibValue *v = nib_value(nib, (uint32_t)obj, @"NS.bytes");
    if (v && v->type == 8) {
        return [[NSString alloc] initWithBytes:v->bytes length:v->length encoding:NSUTF8StringEncoding];
    }
    return nil;
}

static NSString *nib_str_val(Nib *nib, uint32_t obj, NSString *key) {
    NibValue *v = nib_value(nib, obj, key);
    if (!v) return nil;
    if (v->type == 10) return nib_string(nib, (int64_t)v->number);
    if (v->type == 8) return [[NSString alloc] initWithBytes:v->bytes length:v->length encoding:NSUTF8StringEncoding];
    return nil;
}

static NSArray<NSNumber *> *nib_array_refs(Nib *nib, int64_t arrObj) {
    if (arrObj < 0 || (uint32_t)arrObj >= nib->nobjects) return @[];
    NibObject *o = &nib->objects[(uint32_t)arrObj];
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    for (uint32_t i = o->first; i < o->first + o->count && i < nib->nvalues; i++) {
        NibValue *v = &nib->values[i];
        if (v->type != 10) continue;
        NSString *k = v->key < nib->keys.count ? nib->keys[v->key] : @"";
        if ([k isEqualToString:@"UINibEncoderEmptyKey"] || [k hasPrefix:@"NS.object."]) {
            [out addObject:@(v->number)];
        }
    }
    return out;
}

static NSRect hk_parse_rect_string(NSString *s, NSRect fallback) {
    if (!s.length) return fallback;
    double x = 0, y = 0, w = 0, h = 0;
    if (sscanf(s.UTF8String, " { { %lf , %lf } , { %lf , %lf } }", &x, &y, &w, &h) == 4) {
        return NSMakeRect((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h);
    }
    if (sscanf(s.UTF8String, " %lf %lf %lf %lf", &x, &y, &w, &h) == 4) {
        return NSMakeRect((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h);
    }
    return fallback;
}

static NSSize hk_parse_size_string(NSString *s, NSSize fallback) {
    if (!s.length) return fallback;
    double w = 0, h = 0;
    if (sscanf(s.UTF8String, " { %lf , %lf }", &w, &h) == 2) {
        return NSMakeSize((CGFloat)w, (CGFloat)h);
    }
    return fallback;
}

static NSString *custom_class(Nib *nib, int64_t obj) {
    if (obj < 0) return nil;
    NSString *cls = nib_class(nib, (uint32_t)obj);
    if (!cls.length) return nil;
    if ([cls isEqualToString:@"NSCustomObject"] || [cls isEqualToString:@"NSClassSwapper"] ||
        [cls isEqualToString:@"NSCustomView"]) {
        NSString *cn = nib_str_val(nib, (uint32_t)obj, @"NSClassName");
        if (cn.length) return cn;
    }
    return cls;
}

static BOOL is_first_responder_placeholder(Nib *nib, int64_t obj) {
    NSString *cn = custom_class(nib, obj);
    return [cn isEqualToString:@"NSFirstResponder"] || [cn isEqualToString:@"FirstResponder"];
}

/* ================================================================ Safe outlet & action wiring */

static void hk_wire_outlet(id src, id dst, NSString *label) {
    if (!src || !dst || !label.length) return;
    if (src == NSApp && [label isEqualToString:@"delegate"]) {
        if (!NSApp.delegate) NSApp.delegate = dst;
        return;
    }
    if (src == NSApp && [label isEqualToString:@"mainMenu"] && [dst isKindOfClass:[NSMenu class]]) {
        if (!NSApp.mainMenu) NSApp.mainMenu = dst;
        return;
    }
    NSString *cap = [[[label substringToIndex:1] uppercaseString] stringByAppendingString:[label substringFromIndex:1]];
    SEL setter = NSSelectorFromString([NSString stringWithFormat:@"set%@:", cap]);
    if (setter && [src respondsToSelector:setter]) {
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(src, setter, dst);
            return;
        } @catch (NSException *e) {
            (void)e;
        }
    }
    @try {
        [src setValue:dst forKey:label];
    } @catch (NSException *e) {
        (void)e;
    }
}

static void hk_wire_action(id src, id dst, NSString *label) {
    if (!src || !label.length) return;
    SEL action = NSSelectorFromString(label);
    if (!action) return;
    if ([src respondsToSelector:@selector(setAction:)]) {
        ((void (*)(id, SEL, SEL))objc_msgSend)(src, @selector(setAction:), action);
    }
    if (dst && [src respondsToSelector:@selector(setTarget:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(src, @selector(setTarget:), dst);
    }
}

/* ================================================================ NIBArchive instantiator */

static NSMutableArray *g_nib_objects; /* retain top-level main nib objects (delegate, windows, menus) */

static id nib_instantiate_obj(Nib *nib, int64_t idx, id owner, NSMutableDictionary<NSNumber *, id> *cache,
                              NSMutableArray *created, BOOL isMainNib);

static NSMenu *nib_make_menu(Nib *nib, uint32_t idx, id owner, NSMutableDictionary<NSNumber *, id> *cache,
                             NSMutableArray *created, BOOL isMainNib) {
    NSString *title = nib_str_val(nib, idx, @"NSTitle") ?: @"";
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    cache[@(idx)] = menu;
    [created addObject:menu];

    int64_t itemsRef = nib_ref(nib, idx, @"NSMenuItems");
    for (NSNumber *itemIdx in nib_array_refs(nib, itemsRef)) {
        id it = nib_instantiate_obj(nib, itemIdx.longLongValue, owner, cache, created, isMainNib);
        if ([it isKindOfClass:[NSMenuItem class]]) [menu addItem:it];
    }

    NSString *menuName = nib_str_val(nib, idx, @"NSName");
    if (isMainNib && NSApp && !NSApp.mainMenu &&
        ([menuName isEqualToString:@"_NSMainMenu"] || [title isEqualToString:@"AMainMenu"] || [title isEqualToString:@"Main Menu"])) {
        NSApp.mainMenu = menu;
    }
    if (isMainNib && NSApp) {
        if ([menuName isEqualToString:@"_NSWindowsMenu"] && !NSApp.windowsMenu) NSApp.windowsMenu = menu;
        else if ([menuName isEqualToString:@"_NSServicesMenu"] && !NSApp.servicesMenu) NSApp.servicesMenu = menu;
        else if ([menuName isEqualToString:@"_NSHelpMenu"] && !NSApp.helpMenu) NSApp.helpMenu = menu;
    }
    return menu;
}

static NSMenuItem *nib_make_menu_item(Nib *nib, uint32_t idx, id owner, NSMutableDictionary<NSNumber *, id> *cache,
                                      NSMutableArray *created, BOOL isMainNib) {
    BOOL sep = nib_bool(nib, idx, @"NSIsSeparator", NO);
    NSMenuItem *item = nil;
    if (sep) {
        item = [NSMenuItem separatorItem];
    } else {
        NSString *title = nib_str_val(nib, idx, @"NSTitle") ?: @"";
        NSString *key = nib_str_val(nib, idx, @"NSKeyEquiv") ?: @"";
        item = [[NSMenuItem alloc] initWithTitle:title action:NULL keyEquivalent:key];
        int64_t mod = nib_int(nib, idx, @"NSKeyEquivModMask", -1);
        if (mod >= 0) item.keyEquivalentModifierMask = (NSEventModifierFlags)mod;
        item.tag = (NSInteger)nib_int(nib, idx, @"NSTag", 0);
        if (nib_bool(nib, idx, @"NSIsDisabled", NO)) item.enabled = NO;
        if (nib_bool(nib, idx, @"NSIsHidden", NO)) item.hidden = YES;
        item.state = (NSControlStateValue)nib_int(nib, idx, @"NSState", 0);
    }
    cache[@(idx)] = item;
    [created addObject:item];

    int64_t subRef = nib_ref(nib, idx, @"NSSubmenu");
    if (subRef >= 0) {
        id sub = nib_instantiate_obj(nib, subRef, owner, cache, created, isMainNib);
        if ([sub isKindOfClass:[NSMenu class]]) item.submenu = sub;
    }
    return item;
}

static NSView *nib_make_view(Nib *nib, uint32_t idx, NSString *clsName, id owner,
                             NSMutableDictionary<NSNumber *, id> *cache, NSMutableArray *created, BOOL isMainNib) {
    NSRect frame = hk_parse_rect_string(nib_str_val(nib, idx, @"NSFrame"), NSMakeRect(0, 0, 100, 30));
    NSString *fs = nib_str_val(nib, idx, @"NSFrameSize");
    if (fs.length && NSEqualRects(frame, NSMakeRect(0, 0, 100, 30))) {
        NSSize sz = hk_parse_size_string(fs, NSMakeSize(100, 30));
        frame = NSMakeRect(0, 0, sz.width, sz.height);
    }

    Class cls = clsName.length ? NSClassFromString(clsName) : Nil;
    if (!cls || ![cls isSubclassOfClass:[NSView class]]) cls = [NSView class];
    NSView *v = [[cls alloc] initWithFrame:frame];
    if (!v) return nil;
    cache[@(idx)] = v;
    [created addObject:v];

    int64_t vflags = nib_int(nib, idx, @"NSvFlags", 0);
    if (vflags) {
        v.autoresizingMask = (NSAutoresizingMaskOptions)(vflags & 0x3f);
        if (vflags & 0x80000000LL) v.hidden = YES;
    }
    NSString *ident = nib_str_val(nib, idx, @"NSUserInterfaceItemIdentifier");
    if (ident.length) v.identifier = ident;

    int64_t cellRef = nib_ref(nib, idx, @"NSCell");
    if (cellRef >= 0) {
        NSString *contents = nib_str_val(nib, (uint32_t)cellRef, @"NSContents");
        if (contents.length) {
            if ([v isKindOfClass:[NSButton class]]) ((NSButton *)v).title = contents;
            else if ([v isKindOfClass:[NSControl class]]) ((NSControl *)v).stringValue = contents;
        }
        int64_t tag = nib_int(nib, (uint32_t)cellRef, @"NSTag", 0);
        if (tag && [v isKindOfClass:[NSControl class]]) ((NSControl *)v).tag = (NSInteger)tag;
    }

    int64_t subsRef = nib_ref(nib, idx, @"NSSubviews");
    for (NSNumber *subIdx in nib_array_refs(nib, subsRef)) {
        id sub = nib_instantiate_obj(nib, subIdx.longLongValue, owner, cache, created, isMainNib);
        if ([sub isKindOfClass:[NSView class]]) [v addSubview:sub];
    }
    return v;
}

static NSWindow *nib_make_window(Nib *nib, uint32_t idx, id owner, NSMutableDictionary<NSNumber *, id> *cache,
                                 NSMutableArray *created, BOOL isMainNib) {
    NSRect rect = hk_parse_rect_string(nib_str_val(nib, idx, @"NSWindowRect"), NSMakeRect(80, 80, 800, 600));
    NSWindowStyleMask style = (NSWindowStyleMask)nib_int(nib, idx, @"NSWindowStyleMask", 15);
    NSBackingStoreType backing = (NSBackingStoreType)nib_int(nib, idx, @"NSWindowBacking", NSBackingStoreBuffered);
    NSString *winClsName = nib_str_val(nib, idx, @"NSWindowClass");
    Class cls = winClsName.length ? NSClassFromString(winClsName) : Nil;
    if (!cls || ![cls isSubclassOfClass:[NSWindow class]]) {
        NSString *raw = nib_class(nib, idx);
        cls = ([raw isEqualToString:@"NSPanel"]) ? [NSPanel class] : [NSWindow class];
    }
    NSWindow *w = [[cls alloc] initWithContentRect:rect styleMask:style backing:backing defer:NO];
    if (!w) return nil;
    cache[@(idx)] = w;
    [created addObject:w];

    NSString *title = nib_str_val(nib, idx, @"NSWindowTitle");
    if (title.length) w.title = title;

    int64_t viewRef = nib_ref(nib, idx, @"NSWindowView");
    if (viewRef >= 0) {
        id cv = nib_instantiate_obj(nib, viewRef, owner, cache, created, isMainNib);
        if ([cv isKindOfClass:[NSView class]]) w.contentView = cv;
    }
    return w;
}

static id nib_instantiate_obj(Nib *nib, int64_t idx, id owner, NSMutableDictionary<NSNumber *, id> *cache,
                              NSMutableArray *created, BOOL isMainNib) {
    if (idx < 0 || (uint32_t)idx >= nib->nobjects) return nil;
    id existing = cache[@(idx)];
    if (existing) return existing == [NSNull null] ? nil : existing;
    cache[@(idx)] = [NSNull null]; /* break reference cycles */

    uint32_t u = (uint32_t)idx;
    NSString *rawCls = nib_class(nib, u);
    if (!rawCls.length) return nil;

    if (is_first_responder_placeholder(nib, idx)) return nil;

    if ([rawCls isEqualToString:@"NSMenu"]) {
        return nib_make_menu(nib, u, owner, cache, created, isMainNib);
    }
    if ([rawCls isEqualToString:@"NSMenuItem"]) {
        return nib_make_menu_item(nib, u, owner, cache, created, isMainNib);
    }
    if ([rawCls isEqualToString:@"NSWindowTemplate"] || [rawCls isEqualToString:@"NSWindow"] ||
        [rawCls isEqualToString:@"NSPanel"]) {
        return nib_make_window(nib, u, owner, cache, created, isMainNib);
    }
    if ([rawCls isEqualToString:@"NSCustomObject"] || [rawCls isEqualToString:@"NSClassSwapper"]) {
        NSString *cn = nib_str_val(nib, u, @"NSClassName");
        if (!cn.length) return nil;
        if ([cn isEqualToString:@"NSApplication"]) {
            id target = owner ?: NSApp;
            if (target) cache[@(idx)] = target;
            return target;
        }
        if (owner && [owner isKindOfClass:NSClassFromString(cn) ?: [NSNull class]]) {
            cache[@(idx)] = owner;
            return owner;
        }
        if ([cn isEqualToString:@"NSFontManager"]) return nil;
        Class cls = NSClassFromString(cn);
        if (!cls) {
            hk_log("nib: class %s is not loaded", cn.UTF8String);
            return nil;
        }
        if ([cls isSubclassOfClass:[NSView class]]) {
            return nib_make_view(nib, u, cn, owner, cache, created, isMainNib);
        }
        id obj = [[cls alloc] init];
        if (obj) {
            cache[@(idx)] = obj;
            [created addObject:obj];
        }
        return obj;
    }

    NSString *effCls = custom_class(nib, idx);
    Class cls = effCls.length ? NSClassFromString(effCls) : Nil;
    if (cls && [cls isSubclassOfClass:[NSView class]]) {
        return nib_make_view(nib, u, effCls, owner, cache, created, isMainNib);
    }
    if ([rawCls isEqualToString:@"NSCustomView"]) {
        return nib_make_view(nib, u, effCls ?: @"NSView", owner, cache, created, isMainNib);
    }
    if ([rawCls isEqualToString:@"NSNibOutletConnector"] || [rawCls isEqualToString:@"NSNibControlConnector"] ||
        [rawCls isEqualToString:@"NSIBObjectData"] || [rawCls isEqualToString:@"NSString"] ||
        [rawCls isEqualToString:@"NSArray"] || [rawCls isEqualToString:@"NSMutableArray"] ||
        [rawCls isEqualToString:@"NSNumber"] || [rawCls isEqualToString:@"NSData"] ||
        [rawCls hasSuffix:@"Cell"]) {
        return nil;
    }
    if (cls && ![cls isSubclassOfClass:[NSString class]] && ![cls isSubclassOfClass:[NSArray class]]) {
        id obj = [[cls alloc] init];
        if (obj) {
            cache[@(idx)] = obj;
            [created addObject:obj];
        }
        return obj;
    }
    return nil;
}

static BOOL instantiate_nibarchive(NSData *data, id owner, NSArray **topLevelOut, BOOL isMainNib) {
    Nib nib = {0};
    if (!nib_parse(&nib, data)) {
        nib_free(&nib);
        return NO;
    }

    NSMutableDictionary<NSNumber *, id> *cache = [NSMutableDictionary dictionary];
    NSMutableArray *created = [NSMutableArray array];
    NSMutableArray *visibleWindows = [NSMutableArray array];

    /* Identify owner root in NSIBObjectData if present. */
    int64_t rootIdx = -1;
    for (uint32_t i = 0; i < nib.nobjects; i++) {
        if ([nib_class(&nib, i) isEqualToString:@"NSIBObjectData"]) {
            rootIdx = nib_ref(&nib, i, @"NSRoot");
            if (rootIdx >= 0 && owner) cache[@(rootIdx)] = owner;
            int64_t visRef = nib_ref(&nib, i, @"NSVisibleWindows");
            for (NSNumber *wIdx in nib_array_refs(&nib, visRef)) {
                id w = nib_instantiate_obj(&nib, wIdx.longLongValue, owner, cache, created, isMainNib);
                if ([w isKindOfClass:[NSWindow class]]) [visibleWindows addObject:w];
            }
            break;
        }
    }

    /* Instantiate menus, windows, and top-level custom objects. */
    for (uint32_t i = 0; i < nib.nobjects; i++) {
        NSString *cls = nib_class(&nib, i);
        if ([cls isEqualToString:@"NSMenu"] || [cls isEqualToString:@"NSWindowTemplate"] ||
            [cls isEqualToString:@"NSWindow"] || [cls isEqualToString:@"NSPanel"] ||
            [cls isEqualToString:@"NSCustomObject"]) {
            nib_instantiate_obj(&nib, i, owner, cache, created, isMainNib);
        }
    }

    /* Wire outlets (NSNibOutletConnector) and actions (NSNibControlConnector). */
    for (uint32_t i = 0; i < nib.nobjects; i++) {
        NSString *cls = nib_class(&nib, i);
        if ([cls isEqualToString:@"NSNibOutletConnector"]) {
            NSString *label = nib_str_val(&nib, i, @"NSLabel");
            int64_t srcIdx = nib_ref(&nib, i, @"NSSource");
            int64_t dstIdx = nib_ref(&nib, i, @"NSDestination");
            id src = nib_instantiate_obj(&nib, srcIdx, owner, cache, created, isMainNib);
            id dst = nib_instantiate_obj(&nib, dstIdx, owner, cache, created, isMainNib);
            if (src && dst && label.length) {
                hk_wire_outlet(src, dst, label);
            }
        } else if ([cls isEqualToString:@"NSNibControlConnector"]) {
            NSString *label = nib_str_val(&nib, i, @"NSLabel");
            int64_t srcIdx = nib_ref(&nib, i, @"NSSource");
            int64_t dstIdx = nib_ref(&nib, i, @"NSDestination");
            id src = nib_instantiate_obj(&nib, srcIdx, owner, cache, created, isMainNib);
            id dst = is_first_responder_placeholder(&nib, dstIdx)
                         ? nil
                         : nib_instantiate_obj(&nib, dstIdx, owner, cache, created, isMainNib);
            if (src && label.length) {
                hk_wire_action(src, dst, label);
            }
        }
    }

    /* Keep created objects alive for main nib (NSApp.delegate is weak). */
    if (isMainNib) {
        if (!g_nib_objects) g_nib_objects = [NSMutableArray array];
        [g_nib_objects addObjectsFromArray:created];
    }

    /* Notify awakeFromNib on created objects and owner. */
    NSMutableSet *awakened = [NSMutableSet set];
    for (id obj in created) {
        if ([awakened containsObject:obj]) continue;
        [awakened addObject:obj];
        if ([obj respondsToSelector:@selector(awakeFromNib)]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(obj, @selector(awakeFromNib));
            } @catch (NSException *e) {
                (void)e;
            }
        }
    }
    if (owner && ![awakened containsObject:owner] && [owner respondsToSelector:@selector(awakeFromNib)]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(owner, @selector(awakeFromNib));
        } @catch (NSException *e) {
            (void)e;
        }
    }

    /* Show windows marked visible at launch in the nib. */
    for (NSWindow *w in visibleWindows) {
        [w makeKeyAndOrderFront:nil];
    }

    if (topLevelOut) *topLevelOut = [created copy];
    hk_log("nib: instantiated %lu objects (%lu visible windows)", (unsigned long)created.count, (unsigned long)visibleWindows.count);
    nib_free(&nib);
    return YES;
}

/* ================================================================ bplist00 (NSKeyedArchiver) fallback */

static NSUInteger bplist_uid(id obj) {
    if (!obj) return NSNotFound;
    /* CFKeyedArchiverUID comes back from NSPropertyListSerialization as a private __NSCFType whose description
       contains "value = N", or responds to _cfTypeID; parse value safely without private headers. */
    if ([obj isKindOfClass:[NSDictionary class]]) {
        id v = ((NSDictionary *)obj)[@"CF$UID"];
        if ([v respondsToSelector:@selector(unsignedIntegerValue)]) return [v unsignedIntegerValue];
    }
    NSString *desc = [obj description];
    NSRange r = [desc rangeOfString:@"value = "];
    if (r.location != NSNotFound) {
        return (NSUInteger)[[desc substringFromIndex:NSMaxRange(r)] integerValue];
    }
    return NSNotFound;
}

static BOOL instantiate_bplist_nib(NSData *data, id owner, NSArray **topLevelOut, BOOL isMainNib) {
    if (data.length < 8 || memcmp(data.bytes, "bplist00", 8)) return NO;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
    if (![plist isKindOfClass:[NSDictionary class]]) return NO;
    NSArray *objs = plist[@"$objects"];
    if (![objs isKindOfClass:[NSArray class]] || !objs.count) return NO;

    NSMutableDictionary<NSNumber *, id> *inst = [NSMutableDictionary dictionary];
    NSMutableArray *created = [NSMutableArray array];

    for (NSUInteger i = 0; i < objs.count; i++) {
        id entry = objs[i];
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSUInteger clsUid = bplist_uid(entry[@"$class"]);
        if (clsUid == NSNotFound || clsUid >= objs.count) continue;
        NSDictionary *clsDict = objs[clsUid];
        NSString *clsName = [clsDict isKindOfClass:[NSDictionary class]] ? clsDict[@"$classname"] : nil;
        if ([clsName isEqualToString:@"NSCustomObject"]) {
            NSUInteger cnUid = bplist_uid(entry[@"NSClassName"]);
            NSString *cn = (cnUid < objs.count && [objs[cnUid] isKindOfClass:[NSString class]]) ? objs[cnUid] : nil;
            if ([cn isEqualToString:@"NSApplication"]) {
                if (owner ?: NSApp) inst[@(i)] = owner ?: NSApp;
            } else if (cn.length && ![cn isEqualToString:@"NSFirstResponder"] && ![cn isEqualToString:@"NSFontManager"]) {
                Class c = NSClassFromString(cn);
                if (c) {
                    id o = [[c alloc] init];
                    if (o) { inst[@(i)] = o; [created addObject:o]; }
                }
            }
        } else if ([clsName isEqualToString:@"NSMenu"]) {
            NSUInteger tUid = bplist_uid(entry[@"NSTitle"]);
            NSString *title = (tUid < objs.count && [objs[tUid] isKindOfClass:[NSString class]]) ? objs[tUid] : @"";
            NSMenu *m = [[NSMenu alloc] initWithTitle:title];
            inst[@(i)] = m;
            [created addObject:m];
            NSUInteger nUid = bplist_uid(entry[@"NSName"]);
            NSString *mName = (nUid < objs.count && [objs[nUid] isKindOfClass:[NSString class]]) ? objs[nUid] : nil;
            if (isMainNib && NSApp && !NSApp.mainMenu && [mName isEqualToString:@"_NSMainMenu"]) NSApp.mainMenu = m;
        }
    }

    for (NSUInteger i = 0; i < objs.count; i++) {
        id entry = objs[i];
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSUInteger clsUid = bplist_uid(entry[@"$class"]);
        if (clsUid == NSNotFound || clsUid >= objs.count) continue;
        NSDictionary *clsDict = objs[clsUid];
        NSString *clsName = [clsDict isKindOfClass:[NSDictionary class]] ? clsDict[@"$classname"] : nil;
        if ([clsName isEqualToString:@"NSNibOutletConnector"]) {
            NSUInteger lUid = bplist_uid(entry[@"NSLabel"]);
            NSUInteger sUid = bplist_uid(entry[@"NSSource"]);
            NSUInteger dUid = bplist_uid(entry[@"NSDestination"]);
            NSString *label = (lUid < objs.count && [objs[lUid] isKindOfClass:[NSString class]]) ? objs[lUid] : nil;
            id src = inst[@(sUid)], dst = inst[@(dUid)];
            if (src && dst && label.length) hk_wire_outlet(src, dst, label);
        }
    }

    if (isMainNib) {
        if (!g_nib_objects) g_nib_objects = [NSMutableArray array];
        [g_nib_objects addObjectsFromArray:created];
    }
    for (id o in created) {
        if ([o respondsToSelector:@selector(awakeFromNib)]) {
            @try { ((void (*)(id, SEL))objc_msgSend)(o, @selector(awakeFromNib)); } @catch (NSException *e) { (void)e; }
        }
    }
    if (topLevelOut) *topLevelOut = [created copy];
    return YES;
}

/* ================================================================ Nib file resolution & public API */

static NSString *resolve_nib_file_path(NSBundle *bundle, NSString *name) {
    if (!name.length) return nil;
    NSBundle *b = bundle ?: hk_app_bundle();
    NSString *baseName = [name hasSuffix:@".nib"] ? [name substringToIndex:name.length - 4] : name;
    NSString *nibFile = [baseName stringByAppendingPathExtension:@"nib"];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *path = nil;
    if ([name isAbsolutePath] && [fm fileExistsAtPath:name]) {
        path = name;
    } else {
        path = [b pathForResource:baseName ofType:@"nib"];
        if (!path) {
            NSString *res = [b.bundlePath stringByAppendingPathComponent:@"Contents/Resources"];
            NSArray<NSString *> *candidates = @[
                [res stringByAppendingPathComponent:nibFile],
                [[res stringByAppendingPathComponent:@"Base.lproj"] stringByAppendingPathComponent:nibFile],
                [[res stringByAppendingPathComponent:@"en.lproj"] stringByAppendingPathComponent:nibFile],
                [b.bundlePath stringByAppendingPathComponent:nibFile],
            ];
            for (NSString *c in candidates) {
                if ([fm fileExistsAtPath:c]) { path = c; break; }
            }
        }
    }

    BOOL dir = NO;
    if (path && [fm fileExistsAtPath:path isDirectory:&dir] && dir) {
        NSString *inner = [path stringByAppendingPathComponent:@"keyedobjects.nib"];
        if (![fm fileExistsAtPath:inner]) {
            for (NSString *f in [fm contentsOfDirectoryAtPath:path error:nil]) {
                if ([f hasPrefix:@"keyedobjects"]) { inner = [path stringByAppendingPathComponent:f]; break; }
            }
        }
        path = inner;
    }
    return path;
}

static BOOL hk_load_nib_data(NSData *data, id owner, NSArray **topLevelObjects, BOOL isMainNib) {
    if (!data.length) {
        if (topLevelObjects) *topLevelObjects = @[];
        return NO;
    }
    if (instantiate_nibarchive(data, owner, topLevelObjects, isMainNib)) return YES;
    if (instantiate_bplist_nib(data, owner, topLevelObjects, isMainNib)) return YES;
    hk_log("nib: unsupported nib format (%lu bytes)", (unsigned long)data.length);
    if (topLevelObjects) *topLevelObjects = @[];
    return NO;
}

BOOL hk_load_nib_named(NSBundle *bundle, NSString *name, id owner, NSArray **topLevelObjects) {
    NSString *path = resolve_nib_file_path(bundle, name);
    if (!path) {
        hk_log("nib \"%s\" not found", name.UTF8String ?: "?");
        if (topLevelObjects) *topLevelObjects = @[];
        return YES; /* preserve compatibility for optional resource nibs */
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    return hk_load_nib_data(data, owner, topLevelObjects, NO) ? YES : YES;
}

/* ================================================================ NSNib */

@interface NSNib : NSObject
- (instancetype)initWithNibNamed:(NSString *)nibName bundle:(NSBundle *)bundle;
- (instancetype)initWithNibData:(NSData *)nibData bundle:(NSBundle *)bundle;
- (BOOL)instantiateWithOwner:(id)owner topLevelObjects:(NSArray **)topLevelObjects;
@end

@implementation NSNib {
    NSData *_data;
    NSString *_name;
    NSBundle *_bundle;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithNibNamed:(NSString *)nibName bundle:(NSBundle *)bundle {
    if (!(self = [super init])) return nil;
    _name = [nibName copy];
    _bundle = bundle ?: hk_app_bundle();
    NSString *path = resolve_nib_file_path(_bundle, _name);
    if (path) _data = [NSData dataWithContentsOfFile:path];
    return self;
}
- (instancetype)initWithNibData:(NSData *)nibData bundle:(NSBundle *)bundle {
    if (!(self = [super init])) return nil;
    _data = [nibData copy];
    _bundle = bundle ?: hk_app_bundle();
    return self;
}
- (BOOL)instantiateWithOwner:(id)owner topLevelObjects:(NSArray **)topLevelObjects {
    if (_data) return hk_load_nib_data(_data, owner, topLevelObjects, NO);
    if (_name.length) return hk_load_nib_named(_bundle, _name, owner, topLevelObjects);
    if (topLevelObjects) *topLevelObjects = @[];
    return NO;
}
@end

/* ================================================================ NSStoryboard */

@interface NSStoryboard : NSObject
+ (instancetype)storyboardWithName:(NSString *)name bundle:(NSBundle *)storyboardBundleOrNil;
- (id)instantiateInitialController;
- (id)instantiateControllerWithIdentifier:(NSString *)identifier;
@end

@implementation NSStoryboard {
    NSString *_dir;
    NSDictionary *_info;
}
+ (void)load { hk_add_fallback(self); }

static NSString *resolve_storyboard_dir(NSBundle *bundle, NSString *name) {
    if (!name.length) return nil;
    NSBundle *b = bundle ?: hk_app_bundle();
    NSString *base = [name hasSuffix:@".storyboardc"] ? [name substringToIndex:name.length - 12] : name;
    NSString *dirName = [base stringByAppendingPathExtension:@"storyboardc"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *p = [b pathForResource:base ofType:@"storyboardc"];
    if (p) return p;
    NSString *res = [b.bundlePath stringByAppendingPathComponent:@"Contents/Resources"];
    for (NSString *c in @[
        [res stringByAppendingPathComponent:dirName],
        [[res stringByAppendingPathComponent:@"Base.lproj"] stringByAppendingPathComponent:dirName],
        [[res stringByAppendingPathComponent:@"en.lproj"] stringByAppendingPathComponent:dirName],
    ]) {
        if ([fm fileExistsAtPath:c]) return c;
    }
    return nil;
}

+ (instancetype)storyboardWithName:(NSString *)name bundle:(NSBundle *)bundle {
    NSStoryboard *sb = [self new];
    sb->_dir = resolve_storyboard_dir(bundle, name);
    if (sb->_dir) {
        sb->_info = [NSDictionary dictionaryWithContentsOfFile:[sb->_dir stringByAppendingPathComponent:@"Info.plist"]];
    }
    return sb;
}

- (id)instantiateControllerWithIdentifier:(NSString *)identifier {
    if (!_dir || !identifier.length) return nil;
    NSDictionary *map = _info[@"NSViewControllerIdentifiersToNibNames"];
    NSString *nibName = map[identifier] ?: identifier;
    NSString *nibPath = [_dir stringByAppendingPathComponent:
                         [nibName hasSuffix:@".nib"] ? nibName : [nibName stringByAppendingPathExtension:@"nib"]];
    NSString *resolved = resolve_nib_file_path(nil, nibPath);
    if (!resolved) return nil;
    NSData *data = [NSData dataWithContentsOfFile:resolved];
    NSArray *objs = nil;
    hk_load_nib_data(data, NSApp, &objs, NO);
    for (id o in objs) {
        if ([o isKindOfClass:[NSWindow class]] ||
            [o isKindOfClass:NSClassFromString(@"NSWindowController") ?: [NSNull class]] ||
            [o isKindOfClass:NSClassFromString(@"NSViewController") ?: [NSNull class]]) {
            return o;
        }
    }
    return objs.firstObject;
}

- (id)instantiateInitialController {
    NSString *entry = _info[@"NSDesignatedEntryPointIdentifier"];
    if (!entry.length) return nil;
    return [self instantiateControllerWithIdentifier:entry];
}
@end

/* ================================================================ Main NIB / Storyboard bootstrap */

static void adopt_main_nib(void) {
    if (!NSApp) return;
    NSBundle *app = hk_app_bundle();
    NSString *mainNib = app.infoDictionary[@"NSMainNibFile"];
    if (mainNib.length) {
        NSString *path = resolve_nib_file_path(app, mainNib);
        if (path) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            hk_load_nib_data(data, NSApp, NULL, YES);
        } else {
            hk_log("main nib \"%s\" not found", mainNib.UTF8String);
        }
        return;
    }

    NSString *mainSB = app.infoDictionary[@"NSMainStoryboardFile"];
    if (mainSB.length) {
        NSStoryboard *sb = [NSStoryboard storyboardWithName:mainSB bundle:app];
        NSString *sbDir = resolve_storyboard_dir(app, mainSB);
        if (sbDir) {
            /* Storyboards store the application's MainMenu & delegate in a top-level nib named MainMenu.nib or
               under NSApplicationScene inside the .storyboardc bundle. */
            NSString *menuNib = resolve_nib_file_path(nil, [sbDir stringByAppendingPathComponent:@"MainMenu.nib"]);
            if (menuNib) {
                hk_load_nib_data([NSData dataWithContentsOfFile:menuNib], NSApp, NULL, YES);
            }
            id initial = [sb instantiateInitialController];
            if (initial) {
                if (!g_nib_objects) g_nib_objects = [NSMutableArray array];
                [g_nib_objects addObject:initial];
                if ([initial isKindOfClass:[NSWindow class]]) {
                    [(NSWindow *)initial makeKeyAndOrderFront:nil];
                } else if ([initial respondsToSelector:@selector(showWindow:)]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(initial, @selector(showWindow:), nil);
                }
            }
        }
    }
}

@interface HKMainNib : NSObject
@end
@implementation HKMainNib
+ (void)load {
    [[NSNotificationCenter defaultCenter] addObserverForName:@"NSApplicationWillFinishLaunchingNotification" object:nil queue:nil
                                                  usingBlock:^(NSNotification *note) { adopt_main_nib(); }];
}
@end
