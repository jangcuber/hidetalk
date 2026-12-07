// F13 step 5 views (F13Live.mm): the cell's own body views and the 25.11.3 caption.
// Kept apart from F13Live.mm so that file names no UIView API (host tests rename UIView).
// Views are found by the app's own class names, never by reflection or offsets (C10):
// the one ChatBubble.ChatTextView whose superview is a ChatBubble TextContentView, its
// TalkSharedBase.StyledLabel, and the bubble image view around it. ChatTextView.text is
// never set, called or hooked (EX-HIS2); the caption is a tweak-owned label in a
// tweak-owned view that fills the cell's contentView and places the label in its own
// layoutSubviews, i.e. after the app laid the bubble out for this row (cellForRow runs
// before the cell has its final geometry).
#import "F13Internal.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <cmath>
#include <cstring>
#import "../feed-cell/FeedCell.h"

@interface KTCV2F13CaptionView : UIView
@property(nonatomic, strong) UILabel *label;
@property(nonatomic, weak) UIView *bubble, *body;  // the app's own views of this binding
@property(nonatomic, copy) void (^report)(bool placed);  // kept until a pass places the caption
@property(nonatomic) unsigned retries;                    // later passes asked after a failed one
@property(nonatomic) bool failed;                         // report(false) already sent this binding
@property(nonatomic) bool waiting;                        // a timed retry is queued
@end

namespace {
using namespace ktcv2;
char kCaptionKey;

struct Body {
    UIView *text = nil, *label = nil;
    UIImageView *bubble = nil;
};

bool NameHas(UIView *view, const char *part) {
    const char *name = view ? class_getName(object_getClass(view)) : nullptr;
    return name && std::strstr(name, part);
}

const char *FindBody(UITableViewCell *cell, Body *out) {
    static Class textClass = objc_lookUpClass("_TtC10ChatBubble12ChatTextView");
    static Class labelClass = objc_lookUpClass("_TtC14TalkSharedBase11StyledLabel");
    if (!textClass || !labelClass) return "classes";
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:cell.contentView];
    unsigned visited = 0, found = 0;
    while (queue.count && visited++ < 160) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (object_getClass(view) == textClass && NameHas(view.superview, "TextContentView")) {
            out->text = view;
            ++found;
            continue;
        }
        if (![view isKindOfClass:KTCV2F13CaptionView.class]) [queue addObjectsFromArray:view.subviews];
    }
    if (found != 1) return "views";  // none, or a second body (quote, thread): fail closed
    for (UIView *child in out->text.subviews)
        if (object_getClass(child) == labelClass) {
            if (out->label) return "views";
            out->label = child;
        }
    UIView *up = out->text.superview;
    for (unsigned i = 0; up && up != cell.contentView && i < 4; ++i, up = up.superview)
        if ([up isKindOfClass:UIImageView.class]) {
            out->bubble = (UIImageView *)up;
            break;
        }
    return out->label && out->bubble ? nullptr : "views";
}
}  // namespace

@implementation KTCV2F13CaptionView
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _label = [UILabel new];
    _label.numberOfLines = 0;
    _label.lineBreakMode = NSLineBreakByTruncatingTail;
    _label.font = [UIFont systemFontOfSize:13];
    _label.textColor = UIColor.secondaryLabelColor;
    _label.isAccessibilityElement = YES;
    [self addSubview:_label];
    return self;
}

// Below the bubble and whatever the app shows under it in the bubble's column, inside
// the row height the height pass measured with the display text.
- (bool)place {
    UIView *bubbleView = self.bubble, *bodyView = self.body;
    if (!bubbleView || !bodyView || !self.superview || ![bubbleView isDescendantOfView:self.superview]) return false;
    const CGRect bubble = [bubbleView convertRect:bubbleView.bounds toView:self];
    const CGRect body = [bodyView convertRect:bodyView.bounds toView:self];
    CGFloat top = CGRectGetMaxY(bubble);
    for (UIView *view in bubbleView.superview.subviews) {
        if (view == bubbleView || view == self || !ktcv2::feed_cell::Visible(view) || CGRectIsEmpty(view.bounds)) continue;
        const CGRect frame = [view convertRect:view.bounds toView:self];
        if (CGRectGetMinY(frame) >= CGRectGetMinY(bubble) && CGRectGetMaxX(frame) > CGRectGetMinX(bubble) &&
            CGRectGetMinX(frame) < CGRectGetMaxX(bubble))
            top = MAX(top, CGRectGetMaxY(frame));
    }
    const CGFloat line = self.label.font.lineHeight, y = top + 2, room = CGRectGetHeight(self.bounds) - 2 - y;
    const bool left = CGRectGetMidX(bubble) <= CGRectGetMidX(self.bounds);
    const CGFloat width = MIN(CGRectGetWidth(self.bounds) * 0.75,
                              left ? CGRectGetWidth(self.bounds) - CGRectGetMinX(body) - 12 : CGRectGetMaxX(body) - 12);
    const NSInteger lines = std::isfinite(room) && line > 0 ? NSInteger(std::floor(room / line)) : 0;
    if (lines < 1 || width < 40) return false;  // the row was not measured with the display text
    self.label.numberOfLines = lines;
    self.label.textAlignment = left ? NSTextAlignmentLeft : NSTextAlignmentRight;
    const CGSize size = [self.label sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
    const CGFloat w = MIN(std::ceil(size.width), width), height = MIN(std::ceil(size.height), lines * line);
    self.label.frame = CGRectMake(left ? CGRectGetMinX(body) : CGRectGetMaxX(body) - w, y, w, height);
    return !CGRectIsEmpty(self.label.frame);
}

// Device r9 (25.11.3): the first pass often runs before the app moved the bubble or gave
// the row its measured height, and a bubble move alone does not lay this view out again.
// So a failed pass keeps the report and asks for up to three more passes (60/120/180 ms);
// only when those fail too it reports false, once. Any pass that places the caption,
// later natural ones included, reports true.
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.hidden) return;
    const bool placed = [self place];
    self.label.hidden = !placed;
    void (^report)(bool) = self.report;
    if (placed) {
        self.report = nil;
        if (report) report(true);
        return;
    }
    if (!report || self.waiting) return;  // natural passes between timed retries count for nothing
    if (self.retries >= 3) {  // still no room after the timed retries: one honest failure report
        if (!self.failed) {
            self.failed = true;
            report(false);
        }
        return;
    }
    const unsigned attempt = ++self.retries;
    self.waiting = true;
    __weak KTCV2F13CaptionView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(attempt) * 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        KTCV2F13CaptionView *again = weakSelf;
        if (!again) return;
        again.waiting = false;
        if (!again.hidden && again.report) [again setNeedsLayout];
    });
}
@end

namespace ktcv2::f13 {
const char *BodyText(UITableViewCell *cell, bool readable, NSString **shown) {
    *shown = nil;
    Body b;
    if (const char *reason = FindBody(cell, &b)) return reason;
    if (!readable) return "unread";
    *shown = feed_cell::ShownText(b.label);
    return nullptr;
}

double CaptionExtraHeight(NSString *history, UITableView *table) {
    const CGFloat width = CGRectGetWidth(table.bounds);
    if (!history.length || !(width > 120)) return 0;
    UIFont *font = [UIFont systemFontOfSize:13];
    // place: min(75% of the row, the bubble column minus 12); the left column starts after
    // the avatar, so assume the narrower of the two (a little spare room is harmless).
    const CGFloat w = MIN(width * 0.75, width - 72);
    const CGRect r = [history boundingRectWithSize:CGSizeMake(w, CGFLOAT_MAX)
                                           options:NSStringDrawingUsesLineFragmentOrigin
                                        attributes:@{NSFontAttributeName : font}
                                           context:nil];
    const double text = MIN(std::ceil(CGRectGetHeight(r)), std::ceil(font.lineHeight * 8));
    return text + 6;  // 2 above the caption (place: top + 2), 2 below, 2 spare
}

void HideCaption(UITableViewCell *cell) {
    KTCV2F13CaptionView *mine = objc_getAssociatedObject(cell, &kCaptionKey);
    mine.hidden = YES;
    mine.report = nil;
}

bool ShowCaption(UITableViewCell *cell, NSString *history, void (^report)(bool placed)) {
    Body b;
    UIView *host = cell.contentView;
    if (!host || FindBody(cell, &b) || !history.length) {
        HideCaption(cell);
        return false;
    }
    KTCV2F13CaptionView *mine = objc_getAssociatedObject(cell, &kCaptionKey);
    if (!mine) {
        mine = [[KTCV2F13CaptionView alloc] initWithFrame:host.bounds];
        objc_setAssociatedObject(cell, &kCaptionKey, mine, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    mine.bubble = b.bubble;
    mine.body = b.text;
    mine.label.text = history;
    mine.label.accessibilityLabel = history;
    mine.report = report;
    mine.retries = 0;
    mine.failed = false;
    mine.waiting = false;
    if (mine.superview != host) [host addSubview:mine];
    mine.frame = host.bounds;
    [host bringSubviewToFront:mine];
    mine.hidden = NO;
    [mine setNeedsLayout];  // placed with the cell's own layout pass (layoutSubviews above)
    return true;
}
}  // namespace ktcv2::f13
