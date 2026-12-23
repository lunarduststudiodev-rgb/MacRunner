/* Henge's AppKit Auto Layout engine: NSLayoutConstraint, NSLayoutAnchor (XAxis, YAxis, Dimension), NSLayoutGuide,
   and NSView's layout-anchor / constraint APIs + iterative constraint solver.
   Classes whose names collide with iOS's CoreAutoLayout (NSLayoutConstraint, NSLayoutAnchor, NSLayoutXAxisAnchor,
   NSLayoutYAxisAnchor, NSLayoutDimension) use HKLayout* ObjC runtime names and are routed in HKLookup.m so host
   UIKit/SwiftUI keeps using Apple's real Auto Layout untouched. */
#import "HKShim.h"
#include <math.h>
#import <objc/message.h>
#import <objc/runtime.h>

const CGFloat NSViewNoIntrinsicMetric = -1.0;

typedef NS_ENUM(NSInteger, HKLayoutAttribute) {
    HKLayoutAttributeLeft = 1,
    HKLayoutAttributeRight = 2,
    HKLayoutAttributeTop = 3,
    HKLayoutAttributeBottom = 4,
    HKLayoutAttributeLeading = 5,
    HKLayoutAttributeTrailing = 6,
    HKLayoutAttributeWidth = 7,
    HKLayoutAttributeHeight = 8,
    HKLayoutAttributeCenterX = 9,
    HKLayoutAttributeCenterY = 10,
    HKLayoutAttributeLastBaseline = 11,
    HKLayoutAttributeFirstBaseline = 12,
    HKLayoutAttributeNotAnAttribute = 0,
};

typedef NS_ENUM(NSInteger, HKLayoutRelation) {
    HKLayoutRelationLessThanOrEqual = -1,
    HKLayoutRelationEqual = 0,
    HKLayoutRelationGreaterThanOrEqual = 1,
};

@class HKLayoutConstraint;
@class HKLayoutAnchor;
@class HKLayoutXAxisAnchor;
@class HKLayoutYAxisAnchor;
@class HKLayoutDimension;
@class NSLayoutGuide;

__attribute__((objc_runtime_name("HKLayoutConstraint")))
@interface HKLayoutConstraint : NSObject
@property(nonatomic, weak) id firstItem;
@property(nonatomic) HKLayoutAttribute firstAttribute;
@property(nonatomic) HKLayoutRelation relation;
@property(nonatomic, weak) id secondItem;
@property(nonatomic) HKLayoutAttribute secondAttribute;
@property(nonatomic) CGFloat multiplier;
@property(nonatomic) CGFloat constant;
@property(nonatomic) float priority;
@property(nonatomic, getter=isActive) BOOL active;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic) BOOL shouldBeArchived;
@property(nonatomic, readonly) HKLayoutAnchor *firstAnchor;
@property(nonatomic, readonly) HKLayoutAnchor *secondAnchor;
+ (instancetype)constraintWithItem:(id)view1 attribute:(HKLayoutAttribute)attr1 relatedBy:(HKLayoutRelation)relation
                            toItem:(id)view2 attribute:(HKLayoutAttribute)attr2 multiplier:(CGFloat)multiplier
                          constant:(CGFloat)c;
+ (NSArray<HKLayoutConstraint *> *)constraintsWithVisualFormat:(NSString *)format options:(NSUInteger)opts
                                                       metrics:(NSDictionary<NSString *, id> *)metrics
                                                         views:(NSDictionary<NSString *, id> *)views;
+ (void)activateConstraints:(NSArray<HKLayoutConstraint *> *)constraints;
+ (void)deactivateConstraints:(NSArray<HKLayoutConstraint *> *)constraints;
@end

__attribute__((objc_runtime_name("HKLayoutAnchor")))
@interface HKLayoutAnchor : NSObject
@property(nonatomic, weak) id item;
@property(nonatomic) HKLayoutAttribute attribute;
- (instancetype)initWithItem:(id)item attribute:(HKLayoutAttribute)attr;
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutAnchor *)anchor;
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutAnchor *)anchor;
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutAnchor *)anchor;
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutAnchor *)anchor constant:(CGFloat)c;
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutAnchor *)anchor constant:(CGFloat)c;
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutAnchor *)anchor constant:(CGFloat)c;
@end

__attribute__((objc_runtime_name("HKLayoutXAxisAnchor")))
@interface HKLayoutXAxisAnchor : HKLayoutAnchor
- (HKLayoutConstraint *)constraintEqualToSystemSpacingAfterAnchor:(HKLayoutXAxisAnchor *)anchor multiplier:(CGFloat)multiplier;
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToSystemSpacingAfterAnchor:(HKLayoutXAxisAnchor *)anchor multiplier:(CGFloat)multiplier;
- (HKLayoutConstraint *)constraintLessThanOrEqualToSystemSpacingAfterAnchor:(HKLayoutXAxisAnchor *)anchor multiplier:(CGFloat)multiplier;
@end

__attribute__((objc_runtime_name("HKLayoutYAxisAnchor")))
@interface HKLayoutYAxisAnchor : HKLayoutAnchor
- (HKLayoutConstraint *)constraintEqualToSystemSpacingBelowAnchor:(HKLayoutYAxisAnchor *)anchor multiplier:(CGFloat)multiplier;
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToSystemSpacingBelowAnchor:(HKLayoutYAxisAnchor *)anchor multiplier:(CGFloat)multiplier;
- (HKLayoutConstraint *)constraintLessThanOrEqualToSystemSpacingBelowAnchor:(HKLayoutYAxisAnchor *)anchor multiplier:(CGFloat)multiplier;
@end

__attribute__((objc_runtime_name("HKLayoutDimension")))
@interface HKLayoutDimension : HKLayoutAnchor
- (HKLayoutConstraint *)constraintEqualToConstant:(CGFloat)c;
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToConstant:(CGFloat)c;
- (HKLayoutConstraint *)constraintLessThanOrEqualToConstant:(CGFloat)c;
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutDimension *)anchor multiplier:(CGFloat)m;
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutDimension *)anchor multiplier:(CGFloat)m;
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutDimension *)anchor multiplier:(CGFloat)m;
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutDimension *)anchor multiplier:(CGFloat)m constant:(CGFloat)c;
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutDimension *)anchor multiplier:(CGFloat)m constant:(CGFloat)c;
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutDimension *)anchor multiplier:(CGFloat)m constant:(CGFloat)c;
@end

@interface NSLayoutGuide : NSObject
@property(nonatomic, weak) NSView *owningView;
@property(nonatomic) NSRect frame;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *leadingAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *trailingAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *leftAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *rightAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *topAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *bottomAnchor;
@property(nonatomic, readonly) HKLayoutDimension *widthAnchor;
@property(nonatomic, readonly) HKLayoutDimension *heightAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *centerXAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *centerYAnchor;
@end

@interface NSView (HKAutoLayout)
@property(nonatomic, readonly, copy) NSArray<HKLayoutConstraint *> *constraints;
@property(nonatomic, readonly, copy) NSArray<NSLayoutGuide *> *layoutGuides;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *leadingAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *trailingAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *leftAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *rightAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *topAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *bottomAnchor;
@property(nonatomic, readonly) HKLayoutDimension *widthAnchor;
@property(nonatomic, readonly) HKLayoutDimension *heightAnchor;
@property(nonatomic, readonly) HKLayoutXAxisAnchor *centerXAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *centerYAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *firstBaselineAnchor;
@property(nonatomic, readonly) HKLayoutYAxisAnchor *lastBaselineAnchor;
@property(nonatomic) BOOL needsUpdateConstraints;
@property(nonatomic, readonly) NSEdgeInsets alignmentRectInsets;
@property(nonatomic, readonly) CGFloat firstBaselineOffsetFromTop;
@property(nonatomic, readonly) CGFloat lastBaselineOffsetFromBottom;
@property(nonatomic, readonly) CGFloat baselineOffsetFromBottom;
@property(nonatomic, readonly) BOOL hasAmbiguousLayout;
- (void)addConstraint:(HKLayoutConstraint *)constraint;
- (void)addConstraints:(NSArray<HKLayoutConstraint *> *)constraints;
- (void)removeConstraint:(HKLayoutConstraint *)constraint;
- (void)removeConstraints:(NSArray<HKLayoutConstraint *> *)constraints;
- (void)addLayoutGuide:(NSLayoutGuide *)guide;
- (void)removeLayoutGuide:(NSLayoutGuide *)guide;
- (void)setContentHuggingPriority:(float)priority forOrientation:(NSInteger)orientation;
- (float)contentHuggingPriorityForOrientation:(NSInteger)orientation;
- (void)setContentCompressionResistancePriority:(float)priority forOrientation:(NSInteger)orientation;
- (float)contentCompressionResistancePriorityForOrientation:(NSInteger)orientation;
- (void)invalidateIntrinsicContentSize;
- (NSSize)intrinsicContentSize;
- (NSSize)fittingSize;
- (NSRect)alignmentRectForFrame:(NSRect)frame;
- (NSRect)frameForAlignmentRect:(NSRect)alignmentRect;
- (NSArray<HKLayoutConstraint *> *)constraintsAffectingLayoutForOrientation:(NSInteger)orientation;
- (void)exerciseAmbiguityInLayout;
- (void)hk_solveConstraints;
@end

static NSView *item_view(id item) {
    if ([item isKindOfClass:[NSView class]]) return (NSView *)item;
    if ([item isKindOfClass:[NSLayoutGuide class]]) return ((NSLayoutGuide *)item).owningView;
    return nil;
}

static NSView *common_ancestor(NSView *a, NSView *b) {
    if (!a) return b;
    if (!b) return a;
    if (a == b) return a;
    NSMutableSet *anc = [NSMutableSet set];
    for (NSView *v = a; v; v = v.superview) [anc addObject:v];
    for (NSView *v = b; v; v = v.superview) if ([anc containsObject:v]) return v;
    return a.superview ?: a;
}

static NSView *constraint_owner(HKLayoutConstraint *c) {
    NSView *v1 = item_view(c.firstItem);
    NSView *v2 = item_view(c.secondItem);
    if (!v1) return v2;
    if (!v2) return v1;
    return common_ancestor(v1, v2);
}

static char kConstraintsKey, kGuidesKey, kHugHKey, kHugVKey, kCompHKey, kCompVKey, kNeedsUpdateConstraintsKey;

static NSMutableArray<HKLayoutConstraint *> *view_constraints_mut(NSView *v, BOOL create) {
    NSMutableArray *arr = objc_getAssociatedObject(v, &kConstraintsKey);
    if (!arr && create) {
        arr = [NSMutableArray array];
        objc_setAssociatedObject(v, &kConstraintsKey, arr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return arr;
}

static HKLayoutAnchor *anchor_for(id item, HKLayoutAttribute attr) {
    if (!item || attr == HKLayoutAttributeNotAnAttribute) return nil;
    switch (attr) {
    case HKLayoutAttributeLeft: case HKLayoutAttributeRight:
    case HKLayoutAttributeLeading: case HKLayoutAttributeTrailing:
    case HKLayoutAttributeCenterX:
        return [[HKLayoutXAxisAnchor alloc] initWithItem:item attribute:attr];
    case HKLayoutAttributeTop: case HKLayoutAttributeBottom:
    case HKLayoutAttributeCenterY: case HKLayoutAttributeFirstBaseline:
    case HKLayoutAttributeLastBaseline:
        return [[HKLayoutYAxisAnchor alloc] initWithItem:item attribute:attr];
    case HKLayoutAttributeWidth: case HKLayoutAttributeHeight:
        return [[HKLayoutDimension alloc] initWithItem:item attribute:attr];
    default:
        return [[HKLayoutAnchor alloc] initWithItem:item attribute:attr];
    }
}

/* ================================================================ HKLayoutConstraint */

@implementation HKLayoutConstraint {
    __weak NSView *_installedOn;
}
+ (void)load { hk_add_fallback(self); }

+ (instancetype)constraintWithItem:(id)view1 attribute:(HKLayoutAttribute)attr1 relatedBy:(HKLayoutRelation)relation
                            toItem:(id)view2 attribute:(HKLayoutAttribute)attr2 multiplier:(CGFloat)multiplier
                          constant:(CGFloat)c {
    HKLayoutConstraint *con = [self new];
    con.firstItem = view1;
    con.firstAttribute = attr1;
    con.relation = relation;
    con.secondItem = view2;
    con.secondAttribute = attr2;
    con.multiplier = multiplier;
    con.constant = c;
    con.priority = 1000.0f;
    return con;
}

- (HKLayoutAnchor *)firstAnchor { return anchor_for(_firstItem, _firstAttribute); }
- (HKLayoutAnchor *)secondAnchor { return anchor_for(_secondItem, _secondAttribute); }

- (void)setActive:(BOOL)active {
    if (_active == active) return;
    _active = active;
    if (active) {
        NSView *owner = constraint_owner(self);
        if (owner) {
            _installedOn = owner;
            [owner addConstraint:self];
        }
    } else if (_installedOn) {
        NSView *owner = _installedOn;
        _installedOn = nil;
        [owner removeConstraint:self];
    }
}

+ (void)activateConstraints:(NSArray<HKLayoutConstraint *> *)constraints {
    for (HKLayoutConstraint *c in constraints) c.active = YES;
}

+ (void)deactivateConstraints:(NSArray<HKLayoutConstraint *> *)constraints {
    for (HKLayoutConstraint *c in constraints) c.active = NO;
}

static CGFloat vfl_number(NSString *tok, NSDictionary<NSString *, id> *metrics, CGFloat def) {
    if (!tok.length) return def;
    id m = metrics[tok];
    if ([m respondsToSelector:@selector(doubleValue)]) return [m doubleValue];
    return tok.doubleValue;
}

/* Basic parser for Visual Format Language strings like @"H:|-10-[a(>=80)]-[b(==a)]-10-|" and @"V:|[top(40)][body]|". */
+ (NSArray<HKLayoutConstraint *> *)constraintsWithVisualFormat:(NSString *)format options:(NSUInteger)opts
                                                       metrics:(NSDictionary<NSString *, id> *)metrics
                                                         views:(NSDictionary<NSString *, id> *)views {
    (void)opts;
    if (!format.length) return @[];
    NSMutableArray<HKLayoutConstraint *> *out = [NSMutableArray array];
    BOOL vertical = NO;
    NSString *s = format;
    if ([s hasPrefix:@"V:"]) { vertical = YES; s = [s substringFromIndex:2]; }
    else if ([s hasPrefix:@"H:"]) { s = [s substringFromIndex:2]; }

    HKLayoutAttribute startAttr = vertical ? HKLayoutAttributeTop : HKLayoutAttributeLeading;
    HKLayoutAttribute endAttr = vertical ? HKLayoutAttributeBottom : HKLayoutAttributeTrailing;
    HKLayoutAttribute sizeAttr = vertical ? HKLayoutAttributeHeight : HKLayoutAttributeWidth;

    NSUInteger i = 0, len = s.length;
    id prevItem = nil;
    BOOL prevIsSuper = NO;
    BOOL hasPendingGap = NO;
    CGFloat pendingGap = 0;

    while (i < len) {
        unichar ch = [s characterAtIndex:i];
        if (ch == ' ') { i++; continue; }
        if (ch == '|') {
            if (!prevItem && !prevIsSuper) {
                prevIsSuper = YES;
            } else if (prevItem) {
                NSView *sup = item_view(prevItem).superview;
                if (sup) {
                    CGFloat gap = hasPendingGap ? pendingGap : 0;
                    [out addObject:[self constraintWithItem:prevItem attribute:endAttr relatedBy:HKLayoutRelationEqual
                                                     toItem:sup attribute:endAttr multiplier:1.0 constant:-gap]];
                }
            }
            hasPendingGap = NO; pendingGap = 0;
            i++;
            continue;
        }
        if (ch == '-') {
            i++;
            NSUInteger start = i;
            while (i < len && [s characterAtIndex:i] != '-' && [s characterAtIndex:i] != '[' && [s characterAtIndex:i] != '|') i++;
            if (i < len && [s characterAtIndex:i] == '-') {
                NSString *num = [s substringWithRange:NSMakeRange(start, i - start)];
                pendingGap = vfl_number(num, metrics, 8.0);
                hasPendingGap = YES;
                i++;
            } else {
                pendingGap = 8.0;
                hasPendingGap = YES;
            }
            continue;
        }
        if (ch == '[') {
            i++;
            NSUInteger nameStart = i;
            while (i < len && [s characterAtIndex:i] != '(' && [s characterAtIndex:i] != ']') i++;
            NSString *name = [s substringWithRange:NSMakeRange(nameStart, i - nameStart)];
            id view = views[name];
            NSString *pred = nil;
            if (i < len && [s characterAtIndex:i] == '(') {
                i++;
                NSUInteger pStart = i;
                while (i < len && [s characterAtIndex:i] != ')') i++;
                pred = [s substringWithRange:NSMakeRange(pStart, i - pStart)];
                if (i < len) i++;
            }
            while (i < len && [s characterAtIndex:i] != ']') i++;
            if (i < len) i++;

            if (view) {
                if (pred.length) {
                    for (NSString *part in [pred componentsSeparatedByString:@","]) {
                        NSString *p = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                        NSRange at = [p rangeOfString:@"@"];
                        if (at.location != NSNotFound) p = [p substringToIndex:at.location];
                        HKLayoutRelation rel = HKLayoutRelationEqual;
                        if ([p hasPrefix:@">="]) { rel = HKLayoutRelationGreaterThanOrEqual; p = [p substringFromIndex:2]; }
                        else if ([p hasPrefix:@"<="]) { rel = HKLayoutRelationLessThanOrEqual; p = [p substringFromIndex:2]; }
                        else if ([p hasPrefix:@"=="]) { p = [p substringFromIndex:2]; }
                        id other = views[p];
                        if (other) {
                            [out addObject:[self constraintWithItem:view attribute:sizeAttr relatedBy:rel
                                                             toItem:other attribute:sizeAttr multiplier:1.0 constant:0]];
                        } else {
                            CGFloat val = vfl_number(p, metrics, 0);
                            [out addObject:[self constraintWithItem:view attribute:sizeAttr relatedBy:rel
                                                             toItem:nil attribute:HKLayoutAttributeNotAnAttribute multiplier:1.0 constant:val]];
                        }
                    }
                }
                CGFloat gap = hasPendingGap ? pendingGap : 0;
                if (prevIsSuper) {
                    NSView *sup = item_view(view).superview;
                    if (sup) {
                        [out addObject:[self constraintWithItem:view attribute:startAttr relatedBy:HKLayoutRelationEqual
                                                         toItem:sup attribute:startAttr multiplier:1.0 constant:gap]];
                    }
                    prevIsSuper = NO;
                } else if (prevItem) {
                    [out addObject:[self constraintWithItem:view attribute:startAttr relatedBy:HKLayoutRelationEqual
                                                     toItem:prevItem attribute:endAttr multiplier:1.0 constant:gap]];
                }
                prevItem = view;
            }
            hasPendingGap = NO; pendingGap = 0;
            continue;
        }
        i++;
    }
    return out;
}
@end

/* ================================================================ anchors */

@implementation HKLayoutAnchor
+ (void)load { hk_add_fallback(self); }
- (instancetype)initWithItem:(id)item attribute:(HKLayoutAttribute)attr {
    if (!(self = [super init])) return nil;
    _item = item;
    _attribute = attr;
    return self;
}
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutAnchor *)a { return [self constraintEqualToAnchor:a constant:0]; }
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutAnchor *)a { return [self constraintGreaterThanOrEqualToAnchor:a constant:0]; }
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutAnchor *)a { return [self constraintLessThanOrEqualToAnchor:a constant:0]; }
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutAnchor *)a constant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:_item attribute:_attribute relatedBy:HKLayoutRelationEqual
                                           toItem:a.item attribute:a.attribute multiplier:1.0 constant:c];
}
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutAnchor *)a constant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:_item attribute:_attribute relatedBy:HKLayoutRelationGreaterThanOrEqual
                                           toItem:a.item attribute:a.attribute multiplier:1.0 constant:c];
}
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutAnchor *)a constant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:_item attribute:_attribute relatedBy:HKLayoutRelationLessThanOrEqual
                                           toItem:a.item attribute:a.attribute multiplier:1.0 constant:c];
}
@end

@implementation HKLayoutXAxisAnchor
+ (void)load { hk_add_fallback(self); }
- (HKLayoutConstraint *)constraintEqualToSystemSpacingAfterAnchor:(HKLayoutXAxisAnchor *)a multiplier:(CGFloat)m {
    return [self constraintEqualToAnchor:a constant:8.0 * m];
}
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToSystemSpacingAfterAnchor:(HKLayoutXAxisAnchor *)a multiplier:(CGFloat)m {
    return [self constraintGreaterThanOrEqualToAnchor:a constant:8.0 * m];
}
- (HKLayoutConstraint *)constraintLessThanOrEqualToSystemSpacingAfterAnchor:(HKLayoutXAxisAnchor *)a multiplier:(CGFloat)m {
    return [self constraintLessThanOrEqualToAnchor:a constant:8.0 * m];
}
@end

@implementation HKLayoutYAxisAnchor
+ (void)load { hk_add_fallback(self); }
- (HKLayoutConstraint *)constraintEqualToSystemSpacingBelowAnchor:(HKLayoutYAxisAnchor *)a multiplier:(CGFloat)m {
    return [self constraintEqualToAnchor:a constant:8.0 * m];
}
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToSystemSpacingBelowAnchor:(HKLayoutYAxisAnchor *)a multiplier:(CGFloat)m {
    return [self constraintGreaterThanOrEqualToAnchor:a constant:8.0 * m];
}
- (HKLayoutConstraint *)constraintLessThanOrEqualToSystemSpacingBelowAnchor:(HKLayoutYAxisAnchor *)a multiplier:(CGFloat)m {
    return [self constraintLessThanOrEqualToAnchor:a constant:8.0 * m];
}
@end

@implementation HKLayoutDimension
+ (void)load { hk_add_fallback(self); }
- (HKLayoutConstraint *)constraintEqualToConstant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:self.item attribute:self.attribute relatedBy:HKLayoutRelationEqual
                                           toItem:nil attribute:HKLayoutAttributeNotAnAttribute multiplier:1.0 constant:c];
}
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToConstant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:self.item attribute:self.attribute relatedBy:HKLayoutRelationGreaterThanOrEqual
                                           toItem:nil attribute:HKLayoutAttributeNotAnAttribute multiplier:1.0 constant:c];
}
- (HKLayoutConstraint *)constraintLessThanOrEqualToConstant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:self.item attribute:self.attribute relatedBy:HKLayoutRelationLessThanOrEqual
                                           toItem:nil attribute:HKLayoutAttributeNotAnAttribute multiplier:1.0 constant:c];
}
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutDimension *)a multiplier:(CGFloat)m {
    return [self constraintEqualToAnchor:a multiplier:m constant:0];
}
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutDimension *)a multiplier:(CGFloat)m {
    return [self constraintGreaterThanOrEqualToAnchor:a multiplier:m constant:0];
}
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutDimension *)a multiplier:(CGFloat)m {
    return [self constraintLessThanOrEqualToAnchor:a multiplier:m constant:0];
}
- (HKLayoutConstraint *)constraintEqualToAnchor:(HKLayoutDimension *)a multiplier:(CGFloat)m constant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:self.item attribute:self.attribute relatedBy:HKLayoutRelationEqual
                                           toItem:a.item attribute:a.attribute multiplier:m constant:c];
}
- (HKLayoutConstraint *)constraintGreaterThanOrEqualToAnchor:(HKLayoutDimension *)a multiplier:(CGFloat)m constant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:self.item attribute:self.attribute relatedBy:HKLayoutRelationGreaterThanOrEqual
                                           toItem:a.item attribute:a.attribute multiplier:m constant:c];
}
- (HKLayoutConstraint *)constraintLessThanOrEqualToAnchor:(HKLayoutDimension *)a multiplier:(CGFloat)m constant:(CGFloat)c {
    return [HKLayoutConstraint constraintWithItem:self.item attribute:self.attribute relatedBy:HKLayoutRelationLessThanOrEqual
                                           toItem:a.item attribute:a.attribute multiplier:m constant:c];
}
@end

/* ================================================================ NSLayoutGuide */

@implementation NSLayoutGuide
+ (void)load { hk_add_fallback(self); }
- (HKLayoutXAxisAnchor *)leadingAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeLeading]; }
- (HKLayoutXAxisAnchor *)trailingAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeTrailing]; }
- (HKLayoutXAxisAnchor *)leftAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeLeft]; }
- (HKLayoutXAxisAnchor *)rightAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeRight]; }
- (HKLayoutYAxisAnchor *)topAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeTop]; }
- (HKLayoutYAxisAnchor *)bottomAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeBottom]; }
- (HKLayoutDimension *)widthAnchor { return [[HKLayoutDimension alloc] initWithItem:self attribute:HKLayoutAttributeWidth]; }
- (HKLayoutDimension *)heightAnchor { return [[HKLayoutDimension alloc] initWithItem:self attribute:HKLayoutAttributeHeight]; }
- (HKLayoutXAxisAnchor *)centerXAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeCenterX]; }
- (HKLayoutYAxisAnchor *)centerYAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeCenterY]; }
@end

/* ================================================================ NSView Auto Layout + solver */

static CGRect rect_in_parent(id item, NSView *parent) {
    if (item == parent) return (CGRect){CGPointZero, parent.bounds.size};
    if ([item isKindOfClass:[NSView class]]) {
        NSView *v = (NSView *)item;
        if (v.superview == parent) return v.frame;
        return [parent convertRect:v.bounds fromView:v];
    }
    if ([item isKindOfClass:[NSLayoutGuide class]]) {
        NSLayoutGuide *g = (NSLayoutGuide *)item;
        if (g.owningView == parent) return g.frame;
    }
    return CGRectZero;
}

static CGFloat read_attr(id item, HKLayoutAttribute attr, NSView *parent) {
    if (!item || attr == HKLayoutAttributeNotAnAttribute) return 0;
    CGRect r = rect_in_parent(item, parent);
    BOOL flipped = [parent isFlipped];
    switch (attr) {
    case HKLayoutAttributeLeft: case HKLayoutAttributeLeading: return CGRectGetMinX(r);
    case HKLayoutAttributeRight: case HKLayoutAttributeTrailing: return CGRectGetMaxX(r);
    case HKLayoutAttributeTop: return flipped ? CGRectGetMinY(r) : CGRectGetMaxY(r);
    case HKLayoutAttributeBottom: return flipped ? CGRectGetMaxY(r) : CGRectGetMinY(r);
    case HKLayoutAttributeWidth: return CGRectGetWidth(r);
    case HKLayoutAttributeHeight: return CGRectGetHeight(r);
    case HKLayoutAttributeCenterX: return CGRectGetMidX(r);
    case HKLayoutAttributeCenterY: return CGRectGetMidY(r);
    case HKLayoutAttributeFirstBaseline: return flipped ? CGRectGetMinY(r) + 14 : CGRectGetMaxY(r) - 14;
    case HKLayoutAttributeLastBaseline: return flipped ? CGRectGetMaxY(r) - 4 : CGRectGetMinY(r) + 4;
    default: return 0;
    }
}

@implementation NSView (HKAutoLayout)
- (NSArray<HKLayoutConstraint *> *)constraints { return [view_constraints_mut(self, NO) copy] ?: @[]; }
- (void)addConstraint:(HKLayoutConstraint *)constraint {
    if (!constraint) return;
    NSMutableArray *arr = view_constraints_mut(self, YES);
    if (![arr containsObject:constraint]) [arr addObject:constraint];
    self.needsLayout = YES;
}
- (void)addConstraints:(NSArray<HKLayoutConstraint *> *)constraints {
    for (HKLayoutConstraint *c in constraints) [self addConstraint:c];
}
- (void)removeConstraint:(HKLayoutConstraint *)constraint {
    [view_constraints_mut(self, NO) removeObject:constraint];
    self.needsLayout = YES;
}
- (void)removeConstraints:(NSArray<HKLayoutConstraint *> *)constraints {
    for (HKLayoutConstraint *c in constraints) [self removeConstraint:c];
}

- (NSArray<NSLayoutGuide *> *)layoutGuides {
    NSMutableArray *arr = objc_getAssociatedObject(self, &kGuidesKey);
    return arr ? [arr copy] : @[];
}
- (void)addLayoutGuide:(NSLayoutGuide *)guide {
    if (!guide) return;
    NSMutableArray *arr = objc_getAssociatedObject(self, &kGuidesKey);
    if (!arr) { arr = [NSMutableArray array]; objc_setAssociatedObject(self, &kGuidesKey, arr, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    if (![arr containsObject:guide]) [arr addObject:guide];
    guide.owningView = self;
    self.needsLayout = YES;
}
- (void)removeLayoutGuide:(NSLayoutGuide *)guide {
    if (!guide) return;
    [objc_getAssociatedObject(self, &kGuidesKey) removeObject:guide];
    if (guide.owningView == self) guide.owningView = nil;
}

- (HKLayoutXAxisAnchor *)leadingAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeLeading]; }
- (HKLayoutXAxisAnchor *)trailingAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeTrailing]; }
- (HKLayoutXAxisAnchor *)leftAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeLeft]; }
- (HKLayoutXAxisAnchor *)rightAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeRight]; }
- (HKLayoutYAxisAnchor *)topAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeTop]; }
- (HKLayoutYAxisAnchor *)bottomAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeBottom]; }
- (HKLayoutDimension *)widthAnchor { return [[HKLayoutDimension alloc] initWithItem:self attribute:HKLayoutAttributeWidth]; }
- (HKLayoutDimension *)heightAnchor { return [[HKLayoutDimension alloc] initWithItem:self attribute:HKLayoutAttributeHeight]; }
- (HKLayoutXAxisAnchor *)centerXAnchor { return [[HKLayoutXAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeCenterX]; }
- (HKLayoutYAxisAnchor *)centerYAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeCenterY]; }
- (HKLayoutYAxisAnchor *)firstBaselineAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeFirstBaseline]; }
- (HKLayoutYAxisAnchor *)lastBaselineAnchor { return [[HKLayoutYAxisAnchor alloc] initWithItem:self attribute:HKLayoutAttributeLastBaseline]; }

- (BOOL)needsUpdateConstraints {
    return [objc_getAssociatedObject(self, &kNeedsUpdateConstraintsKey) boolValue];
}
- (void)setNeedsUpdateConstraints:(BOOL)flag {
    objc_setAssociatedObject(self, &kNeedsUpdateConstraintsKey, @(flag), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (flag) self.needsLayout = YES;
}
- (NSEdgeInsets)alignmentRectInsets { return NSEdgeInsetsZero; }
- (NSRect)alignmentRectForFrame:(NSRect)frame { return frame; }
- (NSRect)frameForAlignmentRect:(NSRect)alignmentRect { return alignmentRect; }
- (CGFloat)firstBaselineOffsetFromTop { return 14.0; }
- (CGFloat)lastBaselineOffsetFromBottom { return 4.0; }
- (CGFloat)baselineOffsetFromBottom { return 4.0; }
- (BOOL)hasAmbiguousLayout { return NO; }
- (void)exerciseAmbiguityInLayout {}
- (NSArray<HKLayoutConstraint *> *)constraintsAffectingLayoutForOrientation:(NSInteger)orientation {
    (void)orientation;
    return self.constraints;
}

- (void)setContentHuggingPriority:(float)p forOrientation:(NSInteger)o {
    objc_setAssociatedObject(self, o == 0 ? &kHugHKey : &kHugVKey, @(p), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (float)contentHuggingPriorityForOrientation:(NSInteger)o {
    NSNumber *n = objc_getAssociatedObject(self, o == 0 ? &kHugHKey : &kHugVKey);
    return n ? n.floatValue : 250.0f;
}
- (void)setContentCompressionResistancePriority:(float)p forOrientation:(NSInteger)o {
    objc_setAssociatedObject(self, o == 0 ? &kCompHKey : &kCompVKey, @(p), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (float)contentCompressionResistancePriorityForOrientation:(NSInteger)o {
    NSNumber *n = objc_getAssociatedObject(self, o == 0 ? &kCompHKey : &kCompVKey);
    return n ? n.floatValue : 750.0f;
}
- (void)invalidateIntrinsicContentSize { self.needsLayout = YES; }
- (NSSize)intrinsicContentSize { return NSMakeSize(NSViewNoIntrinsicMetric, NSViewNoIntrinsicMetric); }
- (NSSize)fittingSize {
    NSSize intr = [self intrinsicContentSize];
    if (intr.width > 0 && intr.height > 0) return intr;
    NSSize sz = self.frame.size;
    if (sz.width <= 0 || sz.height <= 0) {
        CGRect u = CGRectZero;
        for (NSView *sub in self.subviews) u = CGRectUnion(u, sub.frame);
        if (sz.width <= 0) sz.width = u.size.width;
        if (sz.height <= 0) sz.height = u.size.height;
    }
    return sz;
}

/* Iterative Auto Layout solver for constraints installed on self and its direct subviews. */
- (void)hk_solveConstraints {
    NSMutableArray<HKLayoutConstraint *> *all = [NSMutableArray array];
    NSArray *mine = view_constraints_mut(self, NO);
    if (mine.count) [all addObjectsFromArray:mine];
    for (NSView *sub in self.subviews) {
        NSArray *sc = view_constraints_mut(sub, NO);
        if (sc.count) [all addObjectsFromArray:sc];
    }
    if (!all.count) return;

    BOOL flipped = [self isFlipped];
    NSMutableSet *children = [NSMutableSet setWithArray:self.subviews];
    NSArray *guides = self.layoutGuides;
    if (guides.count) [children addObjectsFromArray:guides];

    for (int pass = 0; pass < 4; pass++) {
        for (id child in children) {
            if ([child isKindOfClass:[NSView class]] && ((NSView *)child).translatesAutoresizingMaskIntoConstraints)
                continue;
            BOOL hasL = NO, hasR = NO, hasW = NO, hasCX = NO;
            BOOL hasT = NO, hasB = NO, hasH = NO, hasCY = NO;
            CGFloat valL = 0, valR = 0, valW = 0, valCX = 0;
            CGFloat valT = 0, valB = 0, valH = 0, valCY = 0;
            CGFloat minW = 0, minH = 0, maxW = 1e9, maxH = 1e9;

            for (HKLayoutConstraint *c in all) {
                id other = nil;
                HKLayoutAttribute myAttr = HKLayoutAttributeNotAnAttribute, otherAttr = HKLayoutAttributeNotAnAttribute;
                CGFloat mult = c.multiplier, cst = c.constant;
                HKLayoutRelation rel = c.relation;
                if (c.firstItem == child) {
                    myAttr = c.firstAttribute; other = c.secondItem; otherAttr = c.secondAttribute;
                } else if (c.secondItem == child && fabs(mult) > 1e-6) {
                    /* Invert constraint: firstItem = secondItem * mult + cst => secondItem = (firstItem - cst) / mult */
                    myAttr = c.secondAttribute; other = c.firstItem; otherAttr = c.firstAttribute;
                    cst = -cst / mult; mult = 1.0 / mult;
                    rel = (HKLayoutRelation)(-rel);
                } else continue;

                CGFloat rhs = (other ? read_attr(other, otherAttr, self) * mult : 0) + cst;
                if (rel == HKLayoutRelationEqual) {
                    switch (myAttr) {
                    case HKLayoutAttributeLeft: case HKLayoutAttributeLeading: valL = rhs; hasL = YES; break;
                    case HKLayoutAttributeRight: case HKLayoutAttributeTrailing: valR = rhs; hasR = YES; break;
                    case HKLayoutAttributeWidth: valW = rhs; hasW = YES; break;
                    case HKLayoutAttributeCenterX: valCX = rhs; hasCX = YES; break;
                    case HKLayoutAttributeTop: case HKLayoutAttributeFirstBaseline: valT = rhs; hasT = YES; break;
                    case HKLayoutAttributeBottom: case HKLayoutAttributeLastBaseline: valB = rhs; hasB = YES; break;
                    case HKLayoutAttributeHeight: valH = rhs; hasH = YES; break;
                    case HKLayoutAttributeCenterY: valCY = rhs; hasCY = YES; break;
                    default: break;
                    }
                } else if (rel == HKLayoutRelationGreaterThanOrEqual) {
                    if (myAttr == HKLayoutAttributeWidth) minW = MAX(minW, rhs);
                    if (myAttr == HKLayoutAttributeHeight) minH = MAX(minH, rhs);
                } else if (rel == HKLayoutRelationLessThanOrEqual) {
                    if (myAttr == HKLayoutAttributeWidth) maxW = MIN(maxW, rhs);
                    if (myAttr == HKLayoutAttributeHeight) maxH = MIN(maxH, rhs);
                }
            }

            if (!(hasL || hasR || hasW || hasCX || hasT || hasB || hasH || hasCY || minW > 0 || minH > 0)) continue;

            CGRect f = [child isKindOfClass:[NSView class]] ? ((NSView *)child).frame : ((NSLayoutGuide *)child).frame;
            NSSize intr = [child isKindOfClass:[NSView class]] ? [(NSView *)child intrinsicContentSize] : NSMakeSize(NSViewNoIntrinsicMetric, NSViewNoIntrinsicMetric);

            /* Horizontal solve */
            if (hasL && hasR) { f.origin.x = valL; f.size.width = MAX(0, valR - valL); }
            else {
                if (hasW) f.size.width = MAX(0, valW);
                else if (f.size.width <= 0 && intr.width > 0) f.size.width = intr.width;
                f.size.width = MAX(minW, MIN(maxW, f.size.width));
                if (hasL) f.origin.x = valL;
                else if (hasR) f.origin.x = valR - f.size.width;
                else if (hasCX) f.origin.x = valCX - f.size.width * 0.5;
            }

            /* Vertical solve (respecting flipped vs AppKit y-up coordinates) */
            if (hasT && hasB) {
                if (flipped) { f.origin.y = valT; f.size.height = MAX(0, valB - valT); }
                else { f.origin.y = valB; f.size.height = MAX(0, valT - valB); }
            } else {
                if (hasH) f.size.height = MAX(0, valH);
                else if (f.size.height <= 0 && intr.height > 0) f.size.height = intr.height;
                f.size.height = MAX(minH, MIN(maxH, f.size.height));
                if (hasT) f.origin.y = flipped ? valT : (valT - f.size.height);
                else if (hasB) f.origin.y = flipped ? (valB - f.size.height) : valB;
                else if (hasCY) f.origin.y = valCY - f.size.height * 0.5;
            }

            if ([child isKindOfClass:[NSView class]]) ((NSView *)child).frame = f;
            else ((NSLayoutGuide *)child).frame = f;
        }
    }
}
@end

@implementation NSButton (HKIntrinsicSize)
- (NSSize)intrinsicContentSize {
    CGFloat tw = self.title.length ? (CGFloat)self.title.length * 7.5 + 24.0 : 60.0;
    return NSMakeSize(MAX(44.0, tw), 26.0);
}
@end

@interface NSTextField : NSControl
@end
@implementation NSTextField (HKIntrinsicSize)
- (NSSize)intrinsicContentSize {
    NSString *s = self.stringValue;
    CGFloat tw = s.length ? (CGFloat)s.length * 7.2 + 12.0 : 96.0;
    return NSMakeSize(MAX(40.0, tw), 22.0);
}
@end
