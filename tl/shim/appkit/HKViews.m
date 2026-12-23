/* Henge's AppKit, broader view/control/document classes that standard macOS apps import and subclass:
   scroll/clip/split/tab/box/stack/grid containers, table/outline/collection/text views, slider/stepper/progress/
   segmented/search/secure/combo/color/font/toolbar-item controls, and NSDocument/NSDocumentController. */
#import "HKShim.h"
#import <CoreText/CoreText.h>
#import <objc/message.h>

@interface NSScroller : NSControl @end
@interface NSTextField : NSControl
@property(nonatomic, copy) NSString *stringValue;
@end
@interface NSImageView : NSControl @end
@interface NSViewController : NSResponder
@property(nonatomic, copy) NSString *title;
@property(nonatomic, strong) NSView *view;
@end
@interface NSWindowController : NSResponder
@property(nonatomic, strong) NSWindow *window;
- (void)showWindow:(id)sender;
@end

@protocol HKViewsDelegateMethods <NSObject>
@optional
- (void)tabView:(id)tabView willSelectTabViewItem:(id)item;
- (void)tabView:(id)tabView didSelectTabViewItem:(id)item;
- (NSInteger)numberOfRowsInTableView:(id)tableView;
- (id)tableView:(id)tableView objectValueForTableColumn:(id)col row:(NSInteger)row;
- (NSView *)tableView:(id)tableView viewForTableColumn:(id)col row:(NSInteger)row;
- (void)tableViewSelectionDidChange:(NSNotification *)notification;
- (void)textDidChange:(NSNotification *)notification;
@end

static void hk_views_draw_text(NSString *s, NSFont *font, NSColor *color, NSRect rect, BOOL centered, BOOL wraps) {
    NSGraphicsContext *g = [NSGraphicsContext currentContext];
    CGContextRef c = g.CGContext;
    if (!c || !s.length || NSIsEmptyRect(rect)) return;
    CGContextSaveGState(c);
    if (g.isFlipped) {
        CGContextTranslateCTM(c, 0, NSMaxY(rect) + NSMinY(rect));
        CGContextScaleCTM(c, 1, -1);
    }
    CGContextSetTextMatrix(c, CGAffineTransformIdentity);
    NSDictionary *attrs = @{
        (id)kCTFontAttributeName : font ?: [NSFont systemFontOfSize:13],
        (id)kCTForegroundColorAttributeName : (__bridge id)(color ?: [NSColor whiteColor]).CGColor,
    };
    CFAttributedStringRef a = CFAttributedStringCreate(NULL, (__bridge CFStringRef)s, (__bridge CFDictionaryRef)attrs);
    if (wraps) {
        CTFramesetterRef fs = CTFramesetterCreateWithAttributedString(a);
        CGPathRef path = CGPathCreateWithRect(rect, NULL);
        CTFrameRef frame = CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), path, NULL);
        CTFrameDraw(frame, c);
        CFRelease(frame);
        CGPathRelease(path);
        CFRelease(fs);
    } else {
        CTLineRef line = CTLineCreateWithAttributedString(a);
        CGFloat asc = 0, desc = 0, lead = 0;
        double w = CTLineGetTypographicBounds(line, &asc, &desc, &lead);
        CGFloat x = centered ? (rect.origin.x + MAX(0, (rect.size.width - (CGFloat)w) * 0.5)) : rect.origin.x;
        CGFloat y = rect.origin.y + (rect.size.height - (asc + desc)) * 0.5 + desc;
        CGContextSetTextPosition(c, x, y);
        CTLineDraw(line, c);
        CFRelease(line);
    }
    CFRelease(a);
    CGContextRestoreGState(c);
}

/* ================================================================ containers */

@interface NSClipView : NSView
@property(nonatomic, strong) NSView *documentView;
@property(nonatomic) BOOL drawsBackground;
@property(nonatomic, copy) NSColor *backgroundColor;
@property(nonatomic) BOOL copiesOnScroll;
@property(nonatomic) NSEdgeInsets contentInsets;
@property(nonatomic) BOOL automaticallyAdjustsContentInsets;
@property(nonatomic, readonly) NSRect documentRect;
@property(nonatomic, readonly) NSRect documentVisibleRect;
- (void)scrollToPoint:(NSPoint)newOrigin;
- (NSPoint)constrainScrollPoint:(NSPoint)proposedNewOrigin;
@end

@implementation NSClipView {
    NSPoint _scrollOrigin;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _drawsBackground = YES;
    return self;
}
- (void)setDocumentView:(NSView *)v {
    if (_documentView == v) return;
    [_documentView removeFromSuperview];
    _documentView = v;
    if (v) [self addSubview:v];
}
- (NSRect)documentRect { return _documentView ? _documentView.frame : NSZeroRect; }
- (NSRect)documentVisibleRect {
    NSRect b = self.bounds;
    b.origin = _scrollOrigin;
    return b;
}
- (NSPoint)constrainScrollPoint:(NSPoint)p { return p; }
- (void)scrollToPoint:(NSPoint)newOrigin {
    _scrollOrigin = [self constrainScrollPoint:newOrigin];
    if (_documentView) {
        NSRect f = _documentView.frame;
        f.origin = NSMakePoint(-_scrollOrigin.x, -_scrollOrigin.y);
        _documentView.frame = f;
    }
    [self setNeedsDisplay:YES];
}
@end

@interface NSScrollView : NSView
@property(nonatomic, strong) NSClipView *contentView;
@property(nonatomic, strong) NSView *documentView;
@property(nonatomic) BOOL hasVerticalScroller;
@property(nonatomic) BOOL hasHorizontalScroller;
@property(nonatomic) BOOL autohidesScrollers;
@property(nonatomic, strong) NSScroller *verticalScroller;
@property(nonatomic, strong) NSScroller *horizontalScroller;
@property(nonatomic) NSUInteger borderType;
@property(nonatomic) BOOL drawsBackground;
@property(nonatomic, copy) NSColor *backgroundColor;
@property(nonatomic) NSEdgeInsets contentInsets;
@property(nonatomic) BOOL automaticallyAdjustsContentInsets;
@property(nonatomic) CGFloat magnification;
@property(nonatomic) CGFloat minMagnification;
@property(nonatomic) CGFloat maxMagnification;
@property(nonatomic) BOOL allowsMagnification;
@property(nonatomic) CGFloat lineScroll;
@property(nonatomic) CGFloat pageScroll;
@property(nonatomic, readonly) NSRect documentVisibleRect;
@property(nonatomic, readonly) NSSize contentSize;
@end

@implementation NSScrollView
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _contentView = [[NSClipView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    [self addSubview:_contentView];
    _drawsBackground = YES;
    _magnification = 1.0;
    _minMagnification = 0.25;
    _maxMagnification = 4.0;
    _lineScroll = 10.0;
    _pageScroll = 10.0;
    return self;
}
- (void)setFrameSize:(NSSize)s {
    [super setFrameSize:s];
    _contentView.frame = NSMakeRect(0, 0, s.width, s.height);
}
- (NSView *)documentView { return _contentView.documentView; }
- (void)setDocumentView:(NSView *)v { _contentView.documentView = v; }
- (NSRect)documentVisibleRect { return _contentView.documentVisibleRect; }
- (NSSize)contentSize { return _contentView.bounds.size; }
- (void)reflectScrolledClipView:(NSClipView *)clipView {}
- (void)scrollWheel:(NSEvent *)event {
    NSPoint o = _contentView.documentVisibleRect.origin;
    CGFloat scale = event.hasPreciseScrollingDeltas ? 1.0 : (_lineScroll > 0 ? _lineScroll : 10.0);
    [_contentView scrollToPoint:NSMakePoint(o.x - event.scrollingDeltaX * scale, o.y + event.scrollingDeltaY * scale)];
}
@end

@interface NSSplitView : NSView
@property(nonatomic, getter=isVertical) BOOL vertical;
@property(nonatomic) NSInteger dividerStyle;
@property(nonatomic, weak) id delegate;
@property(nonatomic, readonly) CGFloat dividerThickness;
@property(nonatomic, copy) NSString *autosaveName;
- (void)adjustSubviews;
- (void)setPosition:(CGFloat)position ofDividerAtIndex:(NSInteger)dividerIndex;
- (BOOL)isSubviewCollapsed:(NSView *)subview;
@end

@implementation NSSplitView
+ (void)load { hk_add_fallback(self); }
- (CGFloat)dividerThickness { return 1.0; }
- (BOOL)isSubviewCollapsed:(NSView *)subview { return subview.isHidden; }
- (void)setPosition:(CGFloat)position ofDividerAtIndex:(NSInteger)dividerIndex {}
- (void)adjustSubviews {
    NSArray<NSView *> *subs = self.subviews;
    if (!subs.count) return;
    NSSize sz = self.bounds.size;
    CGFloat n = (CGFloat)subs.count;
    for (NSUInteger i = 0; i < subs.count; i++) {
        if (_vertical) {
            CGFloat w = sz.width / n;
            subs[i].frame = NSMakeRect(w * i, 0, w, sz.height);
        } else {
            CGFloat h = sz.height / n;
            subs[i].frame = NSMakeRect(0, h * i, sz.width, h);
        }
    }
}
@end

@interface NSTabViewItem : NSObject
@property(nonatomic, strong) id identifier;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, strong) NSView *view;
@property(nonatomic, strong) NSViewController *viewController;
@property(nonatomic, copy) NSString *toolTip;
@property(nonatomic, readonly) NSUInteger tabState;
- (instancetype)initWithIdentifier:(id)identifier;
+ (instancetype)tabViewItemWithViewController:(NSViewController *)viewController;
@end

@implementation NSTabViewItem
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithIdentifier:(id)identifier {
    if (!(self = [super init])) return nil;
    _identifier = identifier;
    _label = @"";
    return self;
}
+ (instancetype)tabViewItemWithViewController:(NSViewController *)vc {
    NSTabViewItem *it = [[self alloc] initWithIdentifier:vc.title ?: @""];
    it.viewController = vc;
    it.view = vc.view;
    it.label = vc.title ?: @"";
    return it;
}
@end

@interface NSTabView : NSView
@property(nonatomic, weak) id delegate;
@property(nonatomic) NSUInteger tabViewType;
@property(nonatomic, readonly, copy) NSArray<NSTabViewItem *> *tabViewItems;
@property(nonatomic, readonly) NSInteger numberOfTabViewItems;
@property(nonatomic, readonly, strong) NSTabViewItem *selectedTabViewItem;
@property(nonatomic, readonly) NSRect contentRect;
- (void)addTabViewItem:(NSTabViewItem *)item;
- (void)insertTabViewItem:(NSTabViewItem *)item atIndex:(NSInteger)index;
- (void)removeTabViewItem:(NSTabViewItem *)item;
- (void)selectTabViewItem:(NSTabViewItem *)item;
- (void)selectTabViewItemAtIndex:(NSInteger)index;
- (void)selectTabViewItemWithIdentifier:(id)identifier;
- (void)selectFirstTabViewItem:(id)sender;
- (void)selectLastTabViewItem:(id)sender;
- (NSInteger)indexOfTabViewItem:(NSTabViewItem *)item;
- (NSInteger)indexOfTabViewItemWithIdentifier:(id)identifier;
- (NSTabViewItem *)tabViewItemAtIndex:(NSInteger)index;
@end

@implementation NSTabView {
    NSMutableArray<NSTabViewItem *> *_items;
    NSTabViewItem *_selected;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _items = [NSMutableArray new];
    return self;
}
- (NSArray<NSTabViewItem *> *)tabViewItems { return [_items copy]; }
- (NSInteger)numberOfTabViewItems { return (NSInteger)_items.count; }
- (NSTabViewItem *)selectedTabViewItem { return _selected; }
- (CGFloat)hk_tabBarHeight { return (_tabViewType == 5 /* NSNoTabsNoBorder */ || _tabViewType == 4 || !_items.count) ? 0.0 : 28.0; }
- (NSRect)contentRect {
    NSRect b = self.bounds;
    CGFloat bar = [self hk_tabBarHeight];
    return NSMakeRect(0, 0, b.size.width, MAX(0, b.size.height - bar));
}
- (void)layout {
    if (_selected.view) _selected.view.frame = self.contentRect;
}
- (void)addTabViewItem:(NSTabViewItem *)item {
    if (!item) return;
    [_items addObject:item];
    if (!_selected) [self selectTabViewItem:item];
    [self setNeedsDisplay:YES];
}
- (void)insertTabViewItem:(NSTabViewItem *)item atIndex:(NSInteger)index {
    if (!item) return;
    NSUInteger idx = (index < 0) ? 0 : MIN((NSUInteger)index, _items.count);
    [_items insertObject:item atIndex:idx];
    if (!_selected) [self selectTabViewItem:item];
    [self setNeedsDisplay:YES];
}
- (void)removeTabViewItem:(NSTabViewItem *)item {
    if (_selected == item) { [_selected.view removeFromSuperview]; _selected = nil; }
    [_items removeObject:item];
    if (!_selected && _items.count) [self selectTabViewItem:_items.firstObject];
    [self setNeedsDisplay:YES];
}
- (void)selectTabViewItem:(NSTabViewItem *)item {
    if (_selected == item) return;
    if ([_delegate respondsToSelector:@selector(tabView:willSelectTabViewItem:)])
        ((void (*)(id, SEL, id, id))objc_msgSend)(_delegate, @selector(tabView:willSelectTabViewItem:), self, item);
    [_selected.view removeFromSuperview];
    _selected = item;
    if (item.view) {
        item.view.frame = self.contentRect;
        [self addSubview:item.view];
    }
    if ([_delegate respondsToSelector:@selector(tabView:didSelectTabViewItem:)])
        ((void (*)(id, SEL, id, id))objc_msgSend)(_delegate, @selector(tabView:didSelectTabViewItem:), self, item);
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    CGFloat bar = [self hk_tabBarHeight];
    if (bar <= 0 || !_items.count) return;
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    NSRect barRect = NSMakeRect(0, b.size.height - bar, b.size.width, bar);
    CGContextSetRGBFillColor(c, 0.16, 0.16, 0.18, 1);
    CGContextFillRect(c, barRect);
    CGFloat tw = b.size.width / (CGFloat)_items.count;
    for (NSUInteger i = 0; i < _items.count; i++) {
        NSTabViewItem *it = _items[i];
        NSRect r = NSMakeRect(tw * i, barRect.origin.y, tw, bar);
        if (it == _selected) {
            CGContextSetRGBFillColor(c, 0.04, 0.52, 1.0, 0.85);
            CGContextFillRect(c, NSInsetRect(r, 2, 2));
        }
        hk_views_draw_text(it.label ?: @"", [NSFont systemFontOfSize:12], [NSColor whiteColor], r, YES, NO);
    }
}
- (void)mouseDown:(NSEvent *)event {
    CGFloat bar = [self hk_tabBarHeight];
    if (bar <= 0 || !_items.count) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (p.y >= self.bounds.size.height - bar) {
        CGFloat tw = MAX(1.0, self.bounds.size.width / (CGFloat)_items.count);
        NSInteger idx = (NSInteger)(p.x / tw);
        if (idx >= 0 && (NSUInteger)idx < _items.count) [self selectTabViewItemAtIndex:idx];
    }
}
- (void)selectTabViewItemAtIndex:(NSInteger)index {
    if (index >= 0 && (NSUInteger)index < _items.count) [self selectTabViewItem:_items[(NSUInteger)index]];
}
- (void)selectTabViewItemWithIdentifier:(id)identifier {
    for (NSTabViewItem *it in _items) {
        if ([it.identifier isEqual:identifier]) { [self selectTabViewItem:it]; return; }
    }
}
- (void)selectFirstTabViewItem:(id)sender { [self selectTabViewItemAtIndex:0]; }
- (void)selectLastTabViewItem:(id)sender { [self selectTabViewItemAtIndex:(NSInteger)_items.count - 1]; }
- (NSInteger)indexOfTabViewItem:(NSTabViewItem *)item {
    NSUInteger i = [_items indexOfObject:item];
    return i == NSNotFound ? NSNotFound : (NSInteger)i;
}
- (NSInteger)indexOfTabViewItemWithIdentifier:(id)identifier {
    for (NSUInteger i = 0; i < _items.count; i++) {
        if ([_items[i].identifier isEqual:identifier]) return (NSInteger)i;
    }
    return NSNotFound;
}
- (NSTabViewItem *)tabViewItemAtIndex:(NSInteger)index {
    return (index >= 0 && (NSUInteger)index < _items.count) ? _items[(NSUInteger)index] : nil;
}
@end

@interface NSBox : NSView
@property(nonatomic, copy) NSString *title;
@property(nonatomic) NSUInteger titlePosition;
@property(nonatomic) NSUInteger boxType;
@property(nonatomic) NSUInteger borderType;
@property(nonatomic, strong) NSView *contentView;
@property(nonatomic) NSSize contentViewMargins;
@property(nonatomic, copy) NSColor *fillColor;
@property(nonatomic, copy) NSColor *borderColor;
@property(nonatomic) CGFloat borderWidth;
@property(nonatomic) CGFloat cornerRadius;
@property(nonatomic, getter=isTransparent) BOOL transparent;
@property(nonatomic, strong) NSFont *titleFont;
@end

@implementation NSBox
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _title = @"";
    _contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    [self addSubview:_contentView];
    _borderWidth = 1.0;
    return self;
}
- (void)setContentView:(NSView *)v {
    if (_contentView == v) return;
    [_contentView removeFromSuperview];
    _contentView = v;
    if (v) [self addSubview:v];
}
- (void)drawRect:(NSRect)dirtyRect {
    if (_transparent) return;
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    if (_fillColor) {
        CGContextSetFillColorWithColor(c, _fillColor.CGColor);
        CGContextFillRect(c, self.bounds);
    }
    if (_borderWidth > 0 && _borderColor) {
        CGContextSetStrokeColorWithColor(c, _borderColor.CGColor);
        CGContextSetLineWidth(c, _borderWidth);
        CGContextStrokeRect(c, NSInsetRect(self.bounds, _borderWidth * 0.5, _borderWidth * 0.5));
    }
}
@end

@interface NSStackView : NSView
@property(nonatomic) NSInteger orientation;
@property(nonatomic) NSInteger alignment;
@property(nonatomic) NSInteger distribution;
@property(nonatomic) CGFloat spacing;
@property(nonatomic) NSEdgeInsets edgeInsets;
@property(nonatomic) BOOL detachesHiddenViews;
@property(nonatomic, readonly, copy) NSArray<NSView *> *arrangedSubviews;
@property(nonatomic, readonly, copy) NSArray<NSView *> *views;
+ (instancetype)stackViewWithViews:(NSArray<NSView *> *)views;
- (void)addArrangedSubview:(NSView *)view;
- (void)insertArrangedSubview:(NSView *)view atIndex:(NSInteger)index;
- (void)removeArrangedSubview:(NSView *)view;
- (void)addView:(NSView *)view inGravity:(NSInteger)gravity;
- (void)removeView:(NSView *)view;
@end

@implementation NSStackView {
    NSMutableArray<NSView *> *_arranged;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _arranged = [NSMutableArray new];
    _spacing = 8.0;
    return self;
}
+ (instancetype)stackViewWithViews:(NSArray<NSView *> *)views {
    NSStackView *sv = [[self alloc] initWithFrame:NSZeroRect];
    for (NSView *v in views) [sv addArrangedSubview:v];
    return sv;
}
- (NSArray<NSView *> *)arrangedSubviews { return [_arranged copy]; }
- (NSArray<NSView *> *)views { return [_arranged copy]; }
- (void)addArrangedSubview:(NSView *)view {
    if (!view) return;
    if (![_arranged containsObject:view]) [_arranged addObject:view];
    if (view.superview != self) [self addSubview:view];
}
- (void)insertArrangedSubview:(NSView *)view atIndex:(NSInteger)index {
    if (!view) return;
    NSUInteger idx = (index < 0) ? 0 : MIN((NSUInteger)index, _arranged.count);
    [_arranged insertObject:view atIndex:idx];
    if (view.superview != self) [self addSubview:view];
}
- (void)removeArrangedSubview:(NSView *)view { [_arranged removeObject:view]; }
- (void)addView:(NSView *)view inGravity:(NSInteger)gravity { [self addArrangedSubview:view]; }
- (void)removeView:(NSView *)view { [_arranged removeObject:view]; [view removeFromSuperview]; }
- (void)layout {
    NSMutableArray<NSView *> *vis = [NSMutableArray array];
    for (NSView *v in _arranged) if (!v.isHidden) [vis addObject:v];
    if (!vis.count) return;
    NSRect b = self.bounds;
    CGFloat innerW = MAX(0, b.size.width - _edgeInsets.left - _edgeInsets.right);
    CGFloat innerH = MAX(0, b.size.height - _edgeInsets.top - _edgeInsets.bottom);
    BOOL vertical = (_orientation == 1); /* NSUserInterfaceLayoutOrientationVertical */
    CGFloat totalGap = _spacing * (CGFloat)(vis.count > 1 ? vis.count - 1 : 0);
    if (vertical) {
        CGFloat y = b.size.height - _edgeInsets.top;
        CGFloat defH = MAX(0, (innerH - totalGap) / (CGFloat)vis.count);
        for (NSView *v in vis) {
            CGFloat h = v.frame.size.height > 0 ? v.frame.size.height : defH;
            y -= h;
            v.frame = NSMakeRect(_edgeInsets.left, y, innerW, h);
            y -= _spacing;
        }
    } else {
        CGFloat x = _edgeInsets.left;
        CGFloat defW = MAX(0, (innerW - totalGap) / (CGFloat)vis.count);
        for (NSView *v in vis) {
            CGFloat w = v.frame.size.width > 0 ? v.frame.size.width : defW;
            v.frame = NSMakeRect(x, _edgeInsets.bottom, w, innerH);
            x += w + _spacing;
        }
    }
}
- (NSSize)intrinsicContentSize {
    CGFloat w = _edgeInsets.left + _edgeInsets.right, h = _edgeInsets.top + _edgeInsets.bottom;
    NSUInteger count = 0;
    BOOL vertical = (_orientation == 1);
    for (NSView *v in _arranged) {
        if (v.isHidden) continue;
        NSSize sz = v.frame.size;
        if (vertical) { w = MAX(w, sz.width + _edgeInsets.left + _edgeInsets.right); h += sz.height; }
        else { w += sz.width; h = MAX(h, sz.height + _edgeInsets.top + _edgeInsets.bottom); }
        count++;
    }
    if (count > 1) {
        CGFloat gap = _spacing * (CGFloat)(count - 1);
        if (vertical) h += gap; else w += gap;
    }
    return NSMakeSize(w > 0 ? w : -1, h > 0 ? h : -1);
}
@end

@interface NSGridView : NSView
@property(nonatomic) CGFloat rowSpacing;
@property(nonatomic) CGFloat columnSpacing;
@property(nonatomic, readonly) NSInteger numberOfRows;
@property(nonatomic, readonly) NSInteger numberOfColumns;
+ (instancetype)gridViewWithViews:(NSArray<NSArray<NSView *> *> *)rows;
- (id)addRowWithViews:(NSArray<NSView *> *)views;
@end

@implementation NSGridView {
    NSMutableArray<NSArray<NSView *> *> *_rows;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _rows = [NSMutableArray new];
    _rowSpacing = 6.0;
    _columnSpacing = 6.0;
    return self;
}
+ (instancetype)gridViewWithViews:(NSArray<NSArray<NSView *> *> *)rows {
    NSGridView *g = [[self alloc] initWithFrame:NSZeroRect];
    for (NSArray<NSView *> *r in rows) [g addRowWithViews:r];
    return g;
}
- (NSInteger)numberOfRows { return (NSInteger)_rows.count; }
- (NSInteger)numberOfColumns { return (NSInteger)(_rows.firstObject.count); }
- (id)addRowWithViews:(NSArray<NSView *> *)views {
    [_rows addObject:[views copy] ?: @[]];
    for (NSView *v in views) [self addSubview:v];
    self.needsLayout = YES;
    return views;
}
- (void)layout {
    NSUInteger nr = _rows.count;
    NSUInteger nc = _rows.firstObject.count;
    if (!nr || !nc) return;
    NSRect b = self.bounds;
    CGFloat cellW = MAX(0, (b.size.width - _columnSpacing * (CGFloat)(nc > 1 ? nc - 1 : 0)) / (CGFloat)nc);
    CGFloat cellH = MAX(0, (b.size.height - _rowSpacing * (CGFloat)(nr > 1 ? nr - 1 : 0)) / (CGFloat)nr);
    for (NSUInteger r = 0; r < nr; r++) {
        NSArray<NSView *> *row = _rows[r];
        CGFloat y = b.size.height - (CGFloat)(r + 1) * cellH - (CGFloat)r * _rowSpacing;
        for (NSUInteger c = 0; c < row.count; c++) {
            CGFloat x = (CGFloat)c * (cellW + _columnSpacing);
            row[c].frame = NSMakeRect(x, y, cellW, cellH);
        }
    }
}
@end

/* ================================================================ tables, outlines, collections, text */

@interface NSTableColumn : NSObject
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *title;
@property(nonatomic) CGFloat width;
@property(nonatomic) CGFloat minWidth;
@property(nonatomic) CGFloat maxWidth;
@property(nonatomic) NSUInteger resizingMask;
@property(nonatomic, getter=isEditable) BOOL editable;
@property(nonatomic, getter=isHidden) BOOL hidden;
@property(nonatomic, strong) id headerCell;
@property(nonatomic, strong) id dataCell;
@property(nonatomic, weak) id tableView;
- (instancetype)initWithIdentifier:(NSString *)identifier;
@end

@implementation NSTableColumn
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithIdentifier:(NSString *)identifier {
    if (!(self = [super init])) return nil;
    _identifier = [identifier copy] ?: @"";
    _title = @"";
    _width = 100.0;
    _minWidth = 10.0;
    _maxWidth = 10000.0;
    return self;
}
@end

@interface NSTableRowView : NSView
@property(nonatomic, getter=isSelected) BOOL selected;
@property(nonatomic, getter=isEmphasized) BOOL emphasized;
@property(nonatomic, getter=isGroupRowStyle) BOOL groupRowStyle;
@property(nonatomic, copy) NSColor *backgroundColor;
@end

@implementation NSTableRowView
+ (void)load { hk_add_fallback(self); }
@end

@interface NSTableCellView : NSView
@property(nonatomic, strong) id objectValue;
@property(nonatomic, strong) NSTextField *textField;
@property(nonatomic, strong) NSImageView *imageView;
@property(nonatomic) NSInteger rowSizeStyle;
@end

@implementation NSTableCellView
+ (void)load { hk_add_fallback(self); }
@end

@interface NSTableHeaderView : NSView
@property(nonatomic, weak) id tableView;
- (NSRect)headerRectOfColumn:(NSInteger)column;
@end

@implementation NSTableHeaderView
+ (void)load { hk_add_fallback(self); }
- (NSRect)headerRectOfColumn:(NSInteger)column { return NSMakeRect(column * 100, 0, 100, 22); }
@end

@interface NSTableView : NSControl
@property(nonatomic, weak) id dataSource;
@property(nonatomic, weak) id delegate;
@property(nonatomic, readonly, copy) NSArray<NSTableColumn *> *tableColumns;
@property(nonatomic, readonly) NSInteger numberOfRows;
@property(nonatomic, readonly) NSInteger numberOfColumns;
@property(nonatomic) CGFloat rowHeight;
@property(nonatomic) NSSize intercellSpacing;
@property(nonatomic, strong) NSTableHeaderView *headerView;
@property(nonatomic) BOOL usesAlternatingRowBackgroundColors;
@property(nonatomic) BOOL allowsMultipleSelection;
@property(nonatomic) BOOL allowsEmptySelection;
@property(nonatomic) BOOL allowsColumnReordering;
@property(nonatomic) BOOL allowsColumnResizing;
@property(nonatomic) BOOL allowsColumnSelection;
@property(nonatomic) NSUInteger gridStyleMask;
@property(nonatomic, copy) NSColor *backgroundColor;
@property(nonatomic) SEL doubleAction;
@property(nonatomic, readonly) NSInteger selectedRow;
@property(nonatomic, readonly, copy) NSIndexSet *selectedRowIndexes;
@property(nonatomic, readonly) NSInteger clickedRow;
@property(nonatomic, readonly) NSInteger clickedColumn;
- (void)addTableColumn:(NSTableColumn *)col;
- (void)removeTableColumn:(NSTableColumn *)col;
- (NSTableColumn *)tableColumnWithIdentifier:(NSString *)identifier;
- (void)reloadData;
- (void)selectRowIndexes:(NSIndexSet *)indexes byExtendingSelection:(BOOL)extend;
- (void)deselectAll:(id)sender;
- (void)deselectRow:(NSInteger)row;
- (NSView *)makeViewWithIdentifier:(NSString *)identifier owner:(id)owner;
- (NSRect)rectOfRow:(NSInteger)row;
- (void)scrollRowToVisible:(NSInteger)row;
@end

@implementation NSTableView {
    NSMutableArray<NSTableColumn *> *_columns;
    NSMutableIndexSet *_selectedRows;
}
+ (void)load { hk_add_fallback(self); }
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _columns = [NSMutableArray new];
    _selectedRows = [NSMutableIndexSet new];
    _rowHeight = 20.0;
    _intercellSpacing = NSMakeSize(3.0, 2.0);
    _allowsEmptySelection = YES;
    _clickedRow = -1;
    _clickedColumn = -1;
    return self;
}
- (NSArray<NSTableColumn *> *)tableColumns { return [_columns copy]; }
- (NSInteger)numberOfColumns { return (NSInteger)_columns.count; }
- (NSInteger)numberOfRows {
    if ([_dataSource respondsToSelector:@selector(numberOfRowsInTableView:)]) {
        return ((NSInteger (*)(id, SEL, id))objc_msgSend)(_dataSource, @selector(numberOfRowsInTableView:), self);
    }
    return 0;
}
- (void)addTableColumn:(NSTableColumn *)col {
    if (!col) return;
    col.tableView = self;
    [_columns addObject:col];
}
- (void)removeTableColumn:(NSTableColumn *)col { [_columns removeObject:col]; }
- (NSTableColumn *)tableColumnWithIdentifier:(NSString *)identifier {
    for (NSTableColumn *c in _columns) if ([c.identifier isEqualToString:identifier]) return c;
    return nil;
}
- (void)reloadData { [self setNeedsDisplay:YES]; }
- (NSInteger)selectedRow { return _selectedRows.count ? (NSInteger)_selectedRows.firstIndex : -1; }
- (NSIndexSet *)selectedRowIndexes { return [_selectedRows copy]; }
- (void)selectRowIndexes:(NSIndexSet *)indexes byExtendingSelection:(BOOL)extend {
    if (!extend) [_selectedRows removeAllIndexes];
    if (indexes) [_selectedRows addIndexes:indexes];
    [self setNeedsDisplay:YES];
    NSNotification *note = [NSNotification notificationWithName:@"NSTableViewSelectionDidChangeNotification" object:self];
    [[NSNotificationCenter defaultCenter] postNotification:note];
    if ([_delegate respondsToSelector:@selector(tableViewSelectionDidChange:)])
        ((void (*)(id, SEL, id))objc_msgSend)(_delegate, @selector(tableViewSelectionDidChange:), note);
}
- (void)deselectAll:(id)sender { [_selectedRows removeAllIndexes]; [self setNeedsDisplay:YES]; }
- (void)deselectRow:(NSInteger)row { if (row >= 0) [_selectedRows removeIndex:(NSUInteger)row]; }
- (NSView *)makeViewWithIdentifier:(NSString *)identifier owner:(id)owner {
    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, self.bounds.size.width, _rowHeight)];
    NSTextField *tf = [[NSTextField alloc] initWithFrame:cell.bounds];
    cell.textField = tf;
    [cell addSubview:tf];
    return cell;
}
- (NSRect)rectOfRow:(NSInteger)row {
    CGFloat h = _rowHeight + _intercellSpacing.height;
    CGFloat y = self.isFlipped ? (row * h) : (self.bounds.size.height - (row + 1) * h);
    return NSMakeRect(0, y, self.bounds.size.width, _rowHeight);
}
- (void)scrollRowToVisible:(NSInteger)row {}
- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    if (_backgroundColor) {
        CGContextSetFillColorWithColor(c, _backgroundColor.CGColor);
        CGContextFillRect(c, b);
    } else {
        CGContextSetRGBFillColor(c, 0.13, 0.13, 0.15, 1);
        CGContextFillRect(c, b);
    }
    NSInteger rows = self.numberOfRows;
    CGFloat step = MAX(14.0, _rowHeight + _intercellSpacing.height);
    for (NSInteger r = 0; r < rows; r++) {
        NSRect rr = [self rectOfRow:r];
        if (NSMaxY(rr) < 0 || NSMinY(rr) > b.size.height) continue;
        if ([_selectedRows containsIndex:(NSUInteger)r]) {
            CGContextSetRGBFillColor(c, 0.04, 0.52, 1.0, 0.85);
            CGContextFillRect(c, rr);
        } else if (_usesAlternatingRowBackgroundColors && (r & 1)) {
            CGContextSetRGBFillColor(c, 1, 1, 1, 0.04);
            CGContextFillRect(c, rr);
        }
        CGFloat x = 6;
        NSUInteger colCount = _columns.count ? _columns.count : 1;
        for (NSUInteger ci = 0; ci < colCount; ci++) {
            NSTableColumn *col = ci < _columns.count ? _columns[ci] : nil;
            CGFloat cw = col ? MAX(40.0, col.width) : (b.size.width - 12);
            NSString *txt = nil;
            if ([_dataSource respondsToSelector:@selector(tableView:objectValueForTableColumn:row:)]) {
                id val = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
                    _dataSource, @selector(tableView:objectValueForTableColumn:row:), self, col, r);
                if (val) txt = [val description];
            } else if ([_delegate respondsToSelector:@selector(tableView:viewForTableColumn:row:)]) {
                NSView *cv = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
                    _delegate, @selector(tableView:viewForTableColumn:row:), self, col, r);
                if ([cv isKindOfClass:[NSTableCellView class]]) txt = ((NSTableCellView *)cv).textField.stringValue;
                else if ([cv respondsToSelector:@selector(stringValue)]) txt = [(id)cv stringValue];
            }
            if (txt.length) {
                hk_views_draw_text(txt, [NSFont systemFontOfSize:13], [NSColor whiteColor],
                                   NSMakeRect(x, rr.origin.y, cw - 6, step), NO, NO);
            }
            x += cw + _intercellSpacing.width;
        }
    }
}
- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat step = MAX(14.0, _rowHeight + _intercellSpacing.height);
    NSInteger row = self.isFlipped ? (NSInteger)(p.y / step) : (NSInteger)((self.bounds.size.height - p.y) / step);
    NSInteger rows = self.numberOfRows;
    if (row >= 0 && row < rows) {
        _clickedRow = row;
        _clickedColumn = 0;
        [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
        if (event.clickCount >= 2 && _doubleAction) [self sendAction:_doubleAction to:self.target];
        else if (self.action) [self sendAction:self.action to:self.target];
    }
}
@end

@interface NSOutlineView : NSTableView
@property(nonatomic, strong) NSTableColumn *outlineTableColumn;
@property(nonatomic) CGFloat indentationPerLevel;
@property(nonatomic) BOOL indentationMarkerFollowsCell;
@property(nonatomic) BOOL autoresizesOutlineColumn;
- (void)expandItem:(id)item;
- (void)expandItem:(id)item expandChildren:(BOOL)expandChildren;
- (void)collapseItem:(id)item;
- (void)collapseItem:(id)item collapseChildren:(BOOL)collapseChildren;
- (BOOL)isItemExpanded:(id)item;
- (id)itemAtRow:(NSInteger)row;
- (NSInteger)rowForItem:(id)item;
- (id)parentForItem:(id)item;
- (NSInteger)levelForItem:(id)item;
- (NSInteger)levelForRow:(NSInteger)row;
@end

@implementation NSOutlineView {
    NSMutableSet *_expanded;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _expanded = [NSMutableSet new];
    _indentationPerLevel = 16.0;
    return self;
}
- (void)expandItem:(id)item { if (item) [_expanded addObject:item]; }
- (void)expandItem:(id)item expandChildren:(BOOL)expandChildren { [self expandItem:item]; }
- (void)collapseItem:(id)item { if (item) [_expanded removeObject:item]; }
- (void)collapseItem:(id)item collapseChildren:(BOOL)collapseChildren { [self collapseItem:item]; }
- (BOOL)isItemExpanded:(id)item { return item ? [_expanded containsObject:item] : NO; }
- (id)itemAtRow:(NSInteger)row { return nil; }
- (NSInteger)rowForItem:(id)item { return -1; }
- (id)parentForItem:(id)item { return nil; }
- (NSInteger)levelForItem:(id)item { return 0; }
- (NSInteger)levelForRow:(NSInteger)row { return 0; }
@end

@interface NSCollectionViewLayout : NSObject
@end
@implementation NSCollectionViewLayout
+ (void)load { hk_add_fallback(self); }
@end

@interface NSCollectionViewFlowLayout : NSCollectionViewLayout
@property(nonatomic) NSSize itemSize;
@property(nonatomic) CGFloat minimumLineSpacing;
@property(nonatomic) CGFloat minimumInteritemSpacing;
@property(nonatomic) NSEdgeInsets sectionInset;
@property(nonatomic) NSInteger scrollDirection;
@end
@implementation NSCollectionViewFlowLayout
+ (void)load { hk_add_fallback(self); }
@end

@interface NSCollectionViewItem : NSViewController
@property(nonatomic, getter=isSelected) BOOL selected;
@property(nonatomic) NSInteger highlightState;
@property(nonatomic, strong) NSTextField *textField;
@property(nonatomic, strong) NSImageView *imageView;
@property(nonatomic, weak) id collectionView;
@end
@implementation NSCollectionViewItem
+ (void)load { hk_add_fallback(self); }
@end

@interface NSCollectionView : NSView
@property(nonatomic, weak) id dataSource;
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) NSCollectionViewLayout *collectionViewLayout;
@property(nonatomic) BOOL selectable;
@property(nonatomic) BOOL allowsMultipleSelection;
@property(nonatomic, copy) NSSet<NSIndexPath *> *selectionIndexPaths;
- (void)reloadData;
- (void)registerClass:(Class)itemClass forItemWithIdentifier:(NSString *)identifier;
- (void)registerNib:(id)nib forItemWithIdentifier:(NSString *)identifier;
- (NSCollectionViewItem *)makeItemWithIdentifier:(NSString *)identifier forIndexPath:(NSIndexPath *)indexPath;
@end

@implementation NSCollectionView {
    NSMutableDictionary<NSString *, Class> *_itemClasses;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _itemClasses = [NSMutableDictionary new];
    _selectionIndexPaths = [NSSet set];
    return self;
}
- (void)reloadData { [self setNeedsDisplay:YES]; }
- (void)registerClass:(Class)itemClass forItemWithIdentifier:(NSString *)identifier {
    if (itemClass && identifier) _itemClasses[identifier] = itemClass;
}
- (void)registerNib:(id)nib forItemWithIdentifier:(NSString *)identifier {}
- (NSCollectionViewItem *)makeItemWithIdentifier:(NSString *)identifier forIndexPath:(NSIndexPath *)indexPath {
    Class cls = _itemClasses[identifier] ?: [NSCollectionViewItem class];
    NSCollectionViewItem *it = [[cls alloc] init];
    it.collectionView = self;
    return it;
}
@end

@interface NSText : NSView
@property(nonatomic, copy) NSString *string;
@property(nonatomic, weak) id delegate;
@property(nonatomic, getter=isEditable) BOOL editable;
@property(nonatomic, getter=isSelectable) BOOL selectable;
@property(nonatomic, getter=isRichText) BOOL richText;
@property(nonatomic) BOOL importsGraphics;
@property(nonatomic, strong) NSFont *font;
@property(nonatomic, copy) NSColor *textColor;
@property(nonatomic, copy) NSColor *backgroundColor;
@property(nonatomic) BOOL drawsBackground;
@property(nonatomic) NSRange selectedRange;
- (void)scrollRangeToVisible:(NSRange)range;
@end

@implementation NSText
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _string = @"";
    _editable = YES;
    _selectable = YES;
    _drawsBackground = YES;
    return self;
}
- (void)scrollRangeToVisible:(NSRange)range {}
@end

@interface NSTextView : NSText
@property(nonatomic) BOOL allowsUndo;
@property(nonatomic) BOOL automaticQuoteSubstitutionEnabled;
@property(nonatomic) BOOL automaticDashSubstitutionEnabled;
@property(nonatomic) BOOL automaticTextReplacementEnabled;
@property(nonatomic) BOOL automaticSpellingCorrectionEnabled;
@property(nonatomic) BOOL continuousSpellCheckingEnabled;
@property(nonatomic) BOOL usesFindBar;
@property(nonatomic) NSSize textContainerInset;
- (void)insertText:(id)string;
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange;
@end

@implementation NSTextView
+ (void)load { hk_add_fallback(self); }
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return self.isEditable || self.isSelectable; }
- (void)insertText:(id)string {
    NSString *s = [string isKindOfClass:[NSAttributedString class]] ? ((NSAttributedString *)string).string : [string description];
    if (s) {
        self.string = [(self.string ?: @"") stringByAppendingString:s];
        NSNotification *n = [NSNotification notificationWithName:@"NSTextDidChangeNotification" object:self];
        [[NSNotificationCenter defaultCenter] postNotification:n];
        if ([self.delegate respondsToSelector:@selector(textDidChange:)])
            ((void (*)(id, SEL, id))objc_msgSend)(self.delegate, @selector(textDidChange:), n);
    }
    [self setNeedsDisplay:YES];
}
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange { [self insertText:string]; }
- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    [self setNeedsDisplay:YES];
}
- (void)keyDown:(NSEvent *)event {
    if (!self.isEditable) return;
    NSString *chars = event.characters;
    if (event.keyCode == 51 || (chars.length && [chars characterAtIndex:0] == 0x7f)) {
        NSString *cur = self.string ?: @"";
        if (cur.length) {
            self.string = [cur substringToIndex:cur.length - 1];
            NSNotification *n = [NSNotification notificationWithName:@"NSTextDidChangeNotification" object:self];
            [[NSNotificationCenter defaultCenter] postNotification:n];
            if ([self.delegate respondsToSelector:@selector(textDidChange:)])
                ((void (*)(id, SEL, id))objc_msgSend)(self.delegate, @selector(textDidChange:), n);
            [self setNeedsDisplay:YES];
        }
        return;
    }
    if (event.keyCode == 36 || (chars.length && [chars characterAtIndex:0] == '\r')) {
        [self insertText:@"\n"];
        return;
    }
    if (chars.length) [self insertText:chars];
}
- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    if (self.drawsBackground) {
        if (self.backgroundColor) CGContextSetFillColorWithColor(c, self.backgroundColor.CGColor);
        else CGContextSetRGBFillColor(c, 0.14, 0.14, 0.16, 1);
        CGContextFillRect(c, b);
    }
    CGFloat ix = MAX(4.0, _textContainerInset.width), iy = MAX(4.0, _textContainerInset.height);
    NSRect tr = NSInsetRect(b, ix, iy);
    hk_views_draw_text(self.string ?: @"", self.font ?: [NSFont systemFontOfSize:13],
                       self.textColor ?: [NSColor whiteColor], tr, NO, YES);
}
@end

/* ================================================================ controls & panels */

@interface NSSliderCell : NSCell
@property(nonatomic) double minValue;
@property(nonatomic) double maxValue;
@property(nonatomic) NSUInteger sliderType;
@property(nonatomic) NSInteger numberOfTickMarks;
@property(nonatomic) BOOL allowsTickMarkValuesOnly;
@end

@implementation NSSliderCell
+ (void)load { hk_add_fallback(self); }
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _minValue = 0.0;
    _maxValue = 100.0;
    return self;
}
@end

@interface NSSlider : NSControl
@property(nonatomic) double minValue;
@property(nonatomic) double maxValue;
@property(nonatomic) NSUInteger sliderType;
@property(nonatomic) NSInteger numberOfTickMarks;
@property(nonatomic) BOOL allowsTickMarkValuesOnly;
@property(nonatomic, getter=isVertical) BOOL vertical;
@property(nonatomic) double altIncrementValue;
@end

@implementation NSSlider
+ (void)load { hk_add_fallback(self); }
+ (Class)cellClass { return [NSSliderCell class]; }
- (NSSize)intrinsicContentSize { return _vertical ? NSMakeSize(22, 120) : NSMakeSize(120, 22); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _minValue = 0.0;
    _maxValue = 100.0;
    return self;
}
- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    CGFloat t = (_maxValue > _minValue) ? (CGFloat)((self.doubleValue - _minValue) / (_maxValue - _minValue)) : 0;
    t = MAX(0, MIN(1, t));
    CGContextSetRGBFillColor(c, 0.35, 0.35, 0.38, 1);
    CGContextFillRect(c, NSMakeRect(6, b.size.height * 0.5 - 2, MAX(0, b.size.width - 12), 4));
    CGFloat kx = 6 + t * MAX(0, b.size.width - 12);
    CGContextSetRGBFillColor(c, 0.9, 0.9, 0.92, 1);
    CGContextFillEllipseInRect(c, NSMakeRect(kx - 7, b.size.height * 0.5 - 7, 14, 14));
}
- (void)hk_updateFromEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat w = MAX(1, self.bounds.size.width - 12);
    double t = MAX(0, MIN(1, (p.x - 6) / w));
    self.doubleValue = _minValue + t * (_maxValue - _minValue);
    [self setNeedsDisplay:YES];
    [self sendAction:self.action to:self.target];
}
- (void)mouseDown:(NSEvent *)event { [self hk_updateFromEvent:event]; }
- (void)mouseDragged:(NSEvent *)event { [self hk_updateFromEvent:event]; }
@end

@interface NSStepper : NSControl
@property(nonatomic) double minValue;
@property(nonatomic) double maxValue;
@property(nonatomic) double increment;
@property(nonatomic) BOOL valueWraps;
@property(nonatomic) BOOL autorepeat;
@end

@implementation NSStepper
+ (void)load { hk_add_fallback(self); }
- (NSSize)intrinsicContentSize { return NSMakeSize(22, 26); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _minValue = 0.0;
    _maxValue = 100.0;
    _increment = 1.0;
    _valueWraps = YES;
    _autorepeat = YES;
    return self;
}
- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    CGContextSetRGBFillColor(c, 0.24, 0.24, 0.27, 1);
    CGContextFillRect(c, b);
    CGContextSetRGBFillColor(c, 1, 1, 1, 0.18);
    CGContextFillRect(c, NSMakeRect(2, b.size.height * 0.5 - 0.5, MAX(0, b.size.width - 4), 1));
    hk_views_draw_text(@"+", [NSFont systemFontOfSize:11], [NSColor whiteColor],
                       NSMakeRect(0, b.size.height * 0.5, b.size.width, b.size.height * 0.5), YES, NO);
    hk_views_draw_text(@"-", [NSFont systemFontOfSize:11], [NSColor whiteColor],
                       NSMakeRect(0, 0, b.size.width, b.size.height * 0.5), YES, NO);
}
- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    double v = self.doubleValue + (p.y >= self.bounds.size.height * 0.5 ? _increment : -_increment);
    if (v > _maxValue) v = _valueWraps ? _minValue : _maxValue;
    if (v < _minValue) v = _valueWraps ? _maxValue : _minValue;
    self.doubleValue = v;
    [self setNeedsDisplay:YES];
    [self sendAction:self.action to:self.target];
}
@end

@interface NSProgressIndicator : NSView
@property(nonatomic) double minValue;
@property(nonatomic) double maxValue;
@property(nonatomic) double doubleValue;
@property(nonatomic, getter=isIndeterminate) BOOL indeterminate;
@property(nonatomic) NSUInteger style;
@property(nonatomic) NSUInteger controlSize;
@property(nonatomic) BOOL displayedWhenStopped;
@property(nonatomic) BOOL usesThreadedAnimation;
- (void)startAnimation:(id)sender;
- (void)stopAnimation:(id)sender;
- (void)incrementBy:(double)delta;
@end

@implementation NSProgressIndicator {
    BOOL _animating;
}
+ (void)load { hk_add_fallback(self); }
- (NSSize)intrinsicContentSize { return (_style == 1) ? NSMakeSize(24, 24) : NSMakeSize(140, 8); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _minValue = 0.0;
    _maxValue = 100.0;
    _indeterminate = YES;
    _displayedWhenStopped = YES;
    return self;
}
- (void)startAnimation:(id)sender { _animating = YES; [self setNeedsDisplay:YES]; }
- (void)stopAnimation:(id)sender { _animating = NO; [self setNeedsDisplay:YES]; }
- (void)incrementBy:(double)delta { _doubleValue = MIN(_maxValue, _doubleValue + delta); [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirtyRect {
    if (!_animating && !_displayedWhenStopped) return;
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    CGContextSetRGBFillColor(c, 0.25, 0.25, 0.28, 1);
    CGContextFillRect(c, b);
    CGFloat t = _indeterminate ? 0.4 : ((_maxValue > _minValue) ? (CGFloat)((_doubleValue - _minValue) / (_maxValue - _minValue)) : 0);
    t = MAX(0, MIN(1, t));
    CGContextSetRGBFillColor(c, 0.2, 0.55, 0.98, 1);
    CGContextFillRect(c, NSMakeRect(0, 0, b.size.width * t, b.size.height));
}
@end

@interface NSSegmentedControl : NSControl
@property(nonatomic) NSInteger segmentCount;
@property(nonatomic) NSInteger selectedSegment;
@property(nonatomic) NSInteger segmentStyle;
@property(nonatomic) NSUInteger trackingMode;
- (void)setLabel:(NSString *)label forSegment:(NSInteger)segment;
- (NSString *)labelForSegment:(NSInteger)segment;
- (void)setImage:(NSImage *)image forSegment:(NSInteger)segment;
- (NSImage *)imageForSegment:(NSInteger)segment;
- (void)setWidth:(CGFloat)width forSegment:(NSInteger)segment;
- (CGFloat)widthForSegment:(NSInteger)segment;
- (void)setEnabled:(BOOL)enabled forSegment:(NSInteger)segment;
- (BOOL)isEnabledForSegment:(NSInteger)segment;
- (void)setSelected:(BOOL)selected forSegment:(NSInteger)segment;
- (BOOL)isSelectedForSegment:(NSInteger)segment;
@end

@implementation NSSegmentedControl {
    NSMutableArray<NSString *> *_labels;
    NSMutableArray<id> *_images;
    NSMutableArray<NSNumber *> *_widths;
    NSMutableArray<NSNumber *> *_enabled;
    NSMutableArray<NSNumber *> *_selected;
}
+ (void)load { hk_add_fallback(self); }
- (NSSize)intrinsicContentSize { return NSMakeSize(MAX(60.0, (CGFloat)MAX(1, _segmentCount) * 64.0), 26.0); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _labels = [NSMutableArray new];
    _images = [NSMutableArray new];
    _widths = [NSMutableArray new];
    _enabled = [NSMutableArray new];
    _selected = [NSMutableArray new];
    _selectedSegment = -1;
    return self;
}
- (void)setSegmentCount:(NSInteger)count {
    _segmentCount = MAX(0, count);
    while ((NSInteger)_labels.count < _segmentCount) {
        [_labels addObject:@""];
        [_images addObject:[NSNull null]];
        [_widths addObject:@(0.0)];
        [_enabled addObject:@YES];
        [_selected addObject:@NO];
    }
}
- (void)setLabel:(NSString *)label forSegment:(NSInteger)s { if (s >= 0 && s < _segmentCount) _labels[(NSUInteger)s] = [label copy] ?: @""; }
- (NSString *)labelForSegment:(NSInteger)s { return (s >= 0 && s < _segmentCount) ? _labels[(NSUInteger)s] : nil; }
- (void)setImage:(NSImage *)image forSegment:(NSInteger)s { if (s >= 0 && s < _segmentCount) _images[(NSUInteger)s] = image ?: (id)[NSNull null]; }
- (NSImage *)imageForSegment:(NSInteger)s {
    if (s < 0 || s >= _segmentCount) return nil;
    id img = _images[(NSUInteger)s];
    return img == [NSNull null] ? nil : img;
}
- (void)setWidth:(CGFloat)w forSegment:(NSInteger)s { if (s >= 0 && s < _segmentCount) _widths[(NSUInteger)s] = @(w); }
- (CGFloat)widthForSegment:(NSInteger)s { return (s >= 0 && s < _segmentCount) ? _widths[(NSUInteger)s].doubleValue : 0; }
- (void)setEnabled:(BOOL)e forSegment:(NSInteger)s { if (s >= 0 && s < _segmentCount) _enabled[(NSUInteger)s] = @(e); }
- (BOOL)isEnabledForSegment:(NSInteger)s { return (s >= 0 && s < _segmentCount) ? _enabled[(NSUInteger)s].boolValue : NO; }
- (void)setSelected:(BOOL)sel forSegment:(NSInteger)s {
    if (s < 0 || s >= _segmentCount) return;
    _selected[(NSUInteger)s] = @(sel);
    if (sel) _selectedSegment = s;
    [self setNeedsDisplay:YES];
}
- (BOOL)isSelectedForSegment:(NSInteger)s { return (s >= 0 && s < _segmentCount) ? _selected[(NSUInteger)s].boolValue : NO; }
- (void)drawRect:(NSRect)dirtyRect {
    if (_segmentCount <= 0) return;
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    CGContextSetRGBFillColor(c, 0.22, 0.22, 0.25, 1);
    CGContextFillRect(c, b);
    CGFloat sw = b.size.width / (CGFloat)_segmentCount;
    for (NSInteger i = 0; i < _segmentCount; i++) {
        NSRect r = NSMakeRect(sw * i, 0, sw, b.size.height);
        BOOL sel = (i == _selectedSegment) || _selected[(NSUInteger)i].boolValue;
        if (sel) {
            CGContextSetRGBFillColor(c, 0.04, 0.52, 1.0, 0.9);
            CGContextFillRect(c, NSInsetRect(r, 1, 1));
        } else if (i > 0) {
            CGContextSetRGBFillColor(c, 1, 1, 1, 0.16);
            CGContextFillRect(c, NSMakeRect(r.origin.x, 3, 1, MAX(0, b.size.height - 6)));
        }
        NSString *lbl = _labels[(NSUInteger)i];
        if (lbl.length) hk_views_draw_text(lbl, [NSFont systemFontOfSize:12], [NSColor whiteColor], r, YES, NO);
    }
}
- (void)mouseDown:(NSEvent *)event {
    if (_segmentCount <= 0) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger idx = (NSInteger)(p.x / MAX(1.0, self.bounds.size.width / (CGFloat)_segmentCount));
    idx = MAX(0, MIN(_segmentCount - 1, idx));
    for (NSInteger i = 0; i < _segmentCount; i++) _selected[(NSUInteger)i] = @(i == idx);
    _selectedSegment = idx;
    [self setNeedsDisplay:YES];
    [self sendAction:self.action to:self.target];
}
@end

@interface NSSecureTextField : NSTextField
@end
@implementation NSSecureTextField
+ (void)load { hk_add_fallback(self); }
@end

@interface NSSearchField : NSTextField
@property(nonatomic, copy) NSArray<NSString *> *recentSearches;
@property(nonatomic) BOOL sendsWholeSearchString;
@property(nonatomic) BOOL sendsSearchStringImmediately;
@property(nonatomic) NSInteger maximumRecents;
@end
@implementation NSSearchField
+ (void)load { hk_add_fallback(self); }
@end

@interface NSComboBox : NSTextField
@property(nonatomic, weak) id dataSource;
@property(nonatomic) BOOL usesDataSource;
@property(nonatomic) BOOL completes;
@property(nonatomic) NSInteger numberOfVisibleItems;
@property(nonatomic, readonly) NSInteger numberOfItems;
@property(nonatomic, readonly) NSInteger indexOfSelectedItem;
@property(nonatomic, readonly, strong) id objectValueOfSelectedItem;
- (void)addItemWithObjectValue:(id)object;
- (void)addItemsWithObjectValues:(NSArray *)objects;
- (void)removeAllItems;
- (void)selectItemAtIndex:(NSInteger)index;
@end

@implementation NSComboBox {
    NSMutableArray *_items;
    NSInteger _selectedIndex;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _items = [NSMutableArray new];
    _selectedIndex = -1;
    return self;
}
- (NSInteger)numberOfItems { return (NSInteger)_items.count; }
- (NSInteger)indexOfSelectedItem { return _selectedIndex; }
- (id)objectValueOfSelectedItem {
    return (_selectedIndex >= 0 && (NSUInteger)_selectedIndex < _items.count) ? _items[(NSUInteger)_selectedIndex] : nil;
}
- (void)addItemWithObjectValue:(id)object { if (object) [_items addObject:object]; }
- (void)addItemsWithObjectValues:(NSArray *)objects { if (objects) [_items addObjectsFromArray:objects]; }
- (void)removeAllItems { [_items removeAllObjects]; _selectedIndex = -1; }
- (void)selectItemAtIndex:(NSInteger)index {
    if (index >= 0 && (NSUInteger)index < _items.count) {
        _selectedIndex = index;
        self.stringValue = [_items[(NSUInteger)index] description];
    }
}
@end

@interface NSColorWell : NSControl
@property(nonatomic, copy) NSColor *color;
@property(nonatomic, getter=isBordered) BOOL bordered;
@property(nonatomic, readonly, getter=isActive) BOOL active;
- (void)activate:(BOOL)exclusive;
- (void)deactivate;
@end

@implementation NSColorWell {
    BOOL _active;
}
+ (void)load { hk_add_fallback(self); }
- (NSSize)intrinsicContentSize { return NSMakeSize(44, 24); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _color = [NSColor whiteColor];
    _bordered = YES;
    return self;
}
- (BOOL)isActive { return _active; }
- (void)activate:(BOOL)exclusive { _active = YES; }
- (void)deactivate { _active = NO; }
- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c || !_color) return;
    CGContextSetFillColorWithColor(c, _color.CGColor);
    CGContextFillRect(c, self.bounds);
}
@end

@interface NSColorPanel : NSPanel
@property(nonatomic, copy) NSColor *color;
@property(nonatomic) BOOL showsAlpha;
@property(nonatomic, getter=isContinuous) BOOL continuous;
@property(nonatomic) NSInteger mode;
+ (NSColorPanel *)sharedColorPanel;
+ (BOOL)sharedColorPanelExists;
- (void)setTarget:(id)target;
- (void)setAction:(SEL)action;
@end

@implementation NSColorPanel {
    __weak id _target;
    SEL _action;
}
+ (void)load { hk_add_fallback(self); }
static NSColorPanel *g_color_panel;
+ (NSColorPanel *)sharedColorPanel {
    if (!g_color_panel) {
        g_color_panel = [[self alloc] initWithContentRect:NSMakeRect(100, 100, 260, 320) styleMask:15 backing:2 defer:NO];
        g_color_panel.color = [NSColor whiteColor];
    }
    return g_color_panel;
}
+ (BOOL)sharedColorPanelExists { return g_color_panel != nil; }
- (void)setTarget:(id)target { _target = target; }
- (void)setAction:(SEL)action { _action = action; }
@end

@interface NSFontPanel : NSPanel
@property(nonatomic, getter=isEnabled) BOOL enabled;
+ (NSFontPanel *)sharedFontPanel;
+ (BOOL)sharedFontPanelExists;
- (void)setPanelFont:(NSFont *)fontObj isMultiple:(BOOL)flag;
@end

@implementation NSFontPanel
+ (void)load { hk_add_fallback(self); }
static NSFontPanel *g_font_panel;
+ (NSFontPanel *)sharedFontPanel {
    if (!g_font_panel) {
        g_font_panel = [[self alloc] initWithContentRect:NSMakeRect(100, 100, 320, 360) styleMask:15 backing:2 defer:NO];
        g_font_panel.enabled = YES;
    }
    return g_font_panel;
}
+ (BOOL)sharedFontPanelExists { return g_font_panel != nil; }
- (void)setPanelFont:(NSFont *)fontObj isMultiple:(BOOL)flag {}
@end

@interface NSToolbarItem : NSObject <NSCopying>
@property(nonatomic, readonly, copy) NSString *itemIdentifier;
@property(nonatomic, copy) NSString *label;
@property(nonatomic, copy) NSString *paletteLabel;
@property(nonatomic, copy) NSString *toolTip;
@property(nonatomic, strong) NSImage *image;
@property(nonatomic, strong) NSView *view;
@property(nonatomic, weak) id target;
@property(nonatomic) SEL action;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@property(nonatomic) NSInteger tag;
@property(nonatomic) NSSize minSize;
@property(nonatomic) NSSize maxSize;
- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier;
@end

@implementation NSToolbarItem
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier {
    if (!(self = [super init])) return nil;
    _itemIdentifier = [itemIdentifier copy] ?: @"";
    _label = @"";
    _paletteLabel = @"";
    _enabled = YES;
    return self;
}
- (id)copyWithZone:(NSZone *)zone {
    NSToolbarItem *c = [[NSToolbarItem alloc] initWithItemIdentifier:_itemIdentifier];
    c.label = _label; c.paletteLabel = _paletteLabel; c.toolTip = _toolTip;
    c.image = _image; c.view = _view; c.target = _target; c.action = _action;
    c.enabled = _enabled; c.tag = _tag; c.minSize = _minSize; c.maxSize = _maxSize;
    return c;
}
@end

@interface NSDatePicker : NSControl
@property(nonatomic, copy) NSDate *dateValue;
@property(nonatomic, copy) NSDate *minDate;
@property(nonatomic, copy) NSDate *maxDate;
@property(nonatomic) NSUInteger datePickerStyle;
@property(nonatomic) NSUInteger datePickerElements;
@end
@implementation NSDatePicker
+ (void)load { hk_add_fallback(self); }
- (NSSize)intrinsicContentSize { return NSMakeSize(140, 24); }
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _dateValue = [NSDate date];
    return self;
}
- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    CGContextSetRGBFillColor(c, 0.2, 0.2, 0.23, 1);
    CGContextFillRect(c, b);
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateStyle = NSDateFormatterMediumStyle;
    df.timeStyle = NSDateFormatterShortStyle;
    NSString *s = _dateValue ? [df stringFromDate:_dateValue] : @"";
    hk_views_draw_text(s, [NSFont systemFontOfSize:12], [NSColor whiteColor], NSInsetRect(b, 6, 2), NO, NO);
}
@end

@interface NSLevelIndicator : NSControl
@property(nonatomic) double minValue;
@property(nonatomic) double maxValue;
@property(nonatomic) double warningValue;
@property(nonatomic) double criticalValue;
@property(nonatomic) NSUInteger levelIndicatorStyle;
@end
@implementation NSLevelIndicator
+ (void)load { hk_add_fallback(self); }
- (NSSize)intrinsicContentSize { return NSMakeSize(100, 16); }
- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef c = [NSGraphicsContext currentContext].CGContext;
    if (!c) return;
    NSRect b = self.bounds;
    CGContextSetRGBFillColor(c, 0.22, 0.22, 0.25, 1);
    CGContextFillRect(c, b);
    double span = _maxValue > _minValue ? (_maxValue - _minValue) : 10.0;
    CGFloat t = MAX(0, MIN(1, (CGFloat)((self.doubleValue - _minValue) / span)));
    if (_criticalValue > 0 && self.doubleValue >= _criticalValue) CGContextSetRGBFillColor(c, 0.95, 0.25, 0.25, 1);
    else if (_warningValue > 0 && self.doubleValue >= _warningValue) CGContextSetRGBFillColor(c, 0.98, 0.72, 0.15, 1);
    else CGContextSetRGBFillColor(c, 0.2, 0.8, 0.35, 1);
    CGContextFillRect(c, NSMakeRect(0, 0, b.size.width * t, b.size.height));
}
@end

/* ================================================================ documents */

@interface NSDocument : NSObject
@property(nonatomic, copy) NSURL *fileURL;
@property(nonatomic, copy) NSString *fileType;
@property(nonatomic, copy) NSString *displayName;
@property(nonatomic, readonly, copy) NSArray<NSWindowController *> *windowControllers;
@property(nonatomic, strong) NSUndoManager *undoManager;
@property(nonatomic, readonly, getter=isDocumentEdited) BOOL documentEdited;
- (void)addWindowController:(NSWindowController *)wc;
- (void)removeWindowController:(NSWindowController *)wc;
- (void)makeWindowControllers;
- (void)showWindows;
- (BOOL)readFromURL:(NSURL *)url ofType:(NSString *)typeName error:(NSError **)outError;
- (NSData *)dataOfType:(NSString *)typeName error:(NSError **)outError;
- (BOOL)writeToURL:(NSURL *)url ofType:(NSString *)typeName error:(NSError **)outError;
- (void)updateChangeCount:(NSUInteger)change;
- (void)close;
@end

@implementation NSDocument {
    NSMutableArray<NSWindowController *> *_wcs;
    NSInteger _changeCount;
}
+ (void)load { hk_add_fallback(self); }
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _wcs = [NSMutableArray new];
    _undoManager = [NSUndoManager new];
    _displayName = @"Untitled";
    return self;
}
- (NSArray<NSWindowController *> *)windowControllers { return [_wcs copy]; }
- (BOOL)isDocumentEdited { return _changeCount != 0; }
- (void)addWindowController:(NSWindowController *)wc { if (wc && ![_wcs containsObject:wc]) [_wcs addObject:wc]; }
- (void)removeWindowController:(NSWindowController *)wc { [_wcs removeObject:wc]; }
- (void)makeWindowControllers {}
- (void)showWindows {
    for (NSWindowController *wc in _wcs) [wc showWindow:self];
}
- (BOOL)readFromURL:(NSURL *)url ofType:(NSString *)typeName error:(NSError **)outError {
    _fileURL = [url copy];
    _fileType = [typeName copy];
    return YES;
}
- (NSData *)dataOfType:(NSString *)typeName error:(NSError **)outError { return [NSData data]; }
- (BOOL)writeToURL:(NSURL *)url ofType:(NSString *)typeName error:(NSError **)outError {
    NSData *d = [self dataOfType:typeName error:outError];
    return d ? [d writeToURL:url options:NSDataWritingAtomic error:outError] : NO;
}
- (void)updateChangeCount:(NSUInteger)change { _changeCount = (change == 2 /* NSChangeCleared */) ? 0 : (_changeCount + 1); }
- (void)close {
    for (NSWindowController *wc in [_wcs copy]) [wc.window close];
}
@end

@interface NSDocumentController : NSObject
@property(nonatomic, readonly, copy) NSArray<NSDocument *> *documents;
@property(nonatomic, readonly, strong) NSDocument *currentDocument;
@property(nonatomic, readonly, copy) NSString *currentDirectory;
@property(nonatomic, readonly, copy) NSString *defaultType;
+ (NSDocumentController *)sharedDocumentController;
- (void)addDocument:(NSDocument *)document;
- (void)removeDocument:(NSDocument *)document;
- (NSDocument *)documentForURL:(NSURL *)url;
- (NSDocument *)documentForWindow:(NSWindow *)window;
- (void)newDocument:(id)sender;
- (void)openDocument:(id)sender;
- (void)openDocumentWithContentsOfURL:(NSURL *)url display:(BOOL)display completionHandler:(void (^)(NSDocument *, BOOL, NSError *))completionHandler;
@end

@implementation NSDocumentController {
    NSMutableArray<NSDocument *> *_docs;
}
+ (void)load { hk_add_fallback(self); }
static NSDocumentController *g_doc_controller;
+ (NSDocumentController *)sharedDocumentController {
    if (!g_doc_controller) g_doc_controller = [self new];
    return g_doc_controller;
}
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _docs = [NSMutableArray new];
    return self;
}
- (NSArray<NSDocument *> *)documents { return [_docs copy]; }
- (NSDocument *)currentDocument { return _docs.lastObject; }
- (NSString *)currentDirectory { return NSHomeDirectory(); }
- (NSString *)defaultType { return @"public.data"; }
- (void)addDocument:(NSDocument *)document { if (document && ![_docs containsObject:document]) [_docs addObject:document]; }
- (void)removeDocument:(NSDocument *)document { [_docs removeObject:document]; }
- (NSDocument *)documentForURL:(NSURL *)url {
    for (NSDocument *d in _docs) if ([d.fileURL isEqual:url]) return d;
    return nil;
}
- (NSDocument *)documentForWindow:(NSWindow *)window {
    for (NSDocument *d in _docs) {
        for (NSWindowController *wc in d.windowControllers) if (wc.window == window) return d;
    }
    return nil;
}
- (void)newDocument:(id)sender {}
- (void)openDocument:(id)sender {}
- (void)openDocumentWithContentsOfURL:(NSURL *)url display:(BOOL)display completionHandler:(void (^)(NSDocument *, BOOL, NSError *))completionHandler {
    if (completionHandler) completionHandler(nil, NO, nil);
}
- (NSArray<NSURL *> *)recentDocumentURLs { return @[]; }
- (void)noteNewRecentDocumentURL:(NSURL *)url { (void)url; }
- (void)clearRecentDocuments:(id)sender { (void)sender; }
@end
