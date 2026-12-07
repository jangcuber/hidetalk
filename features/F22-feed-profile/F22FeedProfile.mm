// F22 입장·퇴장 알림에서 프로필 열기 (SPEC F22, C2, C3, C7, C9, C10).
// Binding: svc.feed_cell's willDisplay/didEndDisplaying callbacks and the feed
// label's layoutSubviews (F22's own site) attach one tap recognizer per visible
// join/leave cell; it accepts a touch only on the nickname glyphs and only
// while the switch is ON (read on every touch). Opening: F22Reflection.swift
// names the member; a throwaway CoreData context re-reads the room by objectID
// and fetches exactly one OpenLinkMember (id, linkID) - read only, reset, never
// saved (C9); the app's own conversion (toDomainModel) and profile function are
// called through the reviewed C10 call bridge (runtime/abi SwiftCall). Logs
// carry event names, Booleans and reason codes only (C7).
// Optional sites, one variant per version: 26.x outlines three helpers of the
// profile function (ranges.01, abi.begin_access, abi.release_x21), has the
// departure-ID function (ranges.03 and its guards) and joins through
// OpenLinkJoinMember (ranges.13/14). KakaoTalk 25.11.3 (iOS 16) inlines those
// helpers (abi override of feed_profile.call.show_profile), has no departure-ID
// function we verified (a leave notice then needs record.leaveMemberUserID) and
// joins through HashableTalkOpenLinkUser (added row fields.join_user_entry).
#import <UIKit/UIKit.h>
#import <CoreData/CoreData.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#import "KTCV2Runtime.h"
#import "../../runtime/abi/KTCV2SwiftCall.h"
#import "../feed-cell/FeedCell.h"

extern "C" void *KTCV2F22Source(const void *cell, int32_t full, int32_t joinUsers);
extern "C" int32_t KTCV2F22MemberIdentity(const void *user, int64_t memberID, int64_t linkID);
extern "C" int32_t KTCV2F22JoinShape(int32_t *feedType, int32_t *members);

@interface KTCV2F22Target : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, weak) UIView *cell;
@property(nonatomic, weak) UIView *label;
@property(nonatomic, weak) UITapGestureRecognizer *gesture;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *text;
@property(nonatomic) NSRange range;
@property(nonatomic, strong) NSArray *held;  // native recognizers / control paused for a name touch
@property(nonatomic) unsigned holdGeneration;
- (void)releaseNativeTaps;
@end

namespace {
using namespace ktcv2;
using LayoutFn = void (*)(id, SEL);
using feed_cell::ShownText;
using feed_cell::Visible;

LayoutFn originalLayout = nullptr;
bool active = false;
bool joinUsers = false;  // 25.11.3: join members are TalkOpenLinkUser (kJoinUser Ready)
unsigned opened = 0, reports = 0;
char targetKey, displayedKey;  // displayed: @YES bind pending, @NO not a join/leave cell

const char *SwitchKey() { return gen::kNodes[NodeIndex("F22")].prefKey; }

NSDictionary *Source(UIView *cell, bool full) {
    return (__bridge_transfer NSDictionary *)KTCV2F22Source((__bridge const void *)cell, full ? 1 : 0, joinUsers ? 1 : 0);
}

// The leading nickname of the app's single-departure sentence (ko/en), or nil.
NSString *DepartureName(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for (NSString *suffix in @[ @"님이 나갔습니다.", @" left this chatroom." ]) {
        if (![trimmed hasSuffix:suffix]) continue;
        NSString *name = [[trimmed substringToIndex:trimmed.length - suffix.length]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (name.length == 0 || name.length > 128 ||
            [name rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) return nil;
        return name;
    }
    return nil;
}

// The nickname at the start of the sentence, or its only occurrence elsewhere.
NSRange NameRange(NSString *text, NSString *name) {
    if (text.length == 0 || name.length == 0) return NSMakeRange(NSNotFound, 0);
    const NSRange first = [text rangeOfString:name];
    if (first.location == NSNotFound || first.location == 0) return first;
    const NSRange rest = NSMakeRange(NSMaxRange(first), text.length - NSMaxRange(first));
    if ([text rangeOfString:name options:0 range:rest].location != NSNotFound) return NSMakeRange(NSNotFound, 0);
    return first;
}

NSString *FindDepartureName(UIView *view, unsigned depth, unsigned *budget) {
    if (!view || depth > 6 || *budget == 0 || !Visible(view)) return nil;
    --*budget;
    if (NSString *name = DepartureName(ShownText(view))) return name;
    for (UIView *child in view.subviews)
        if (NSString *name = FindDepartureName(child, depth + 1, budget)) return name;
    return nil;
}

UIView *FindNameLabel(UIView *view, NSArray<NSString *> *names, NSString **name, NSRange *range, unsigned depth,
                      unsigned *budget) {
    if (!view || depth > 6 || *budget == 0) return nil;
    --*budget;
    NSString *text = Visible(view) ? ShownText(view) : nil;
    for (NSString *candidate in text ? names : @[]) {
        const NSRange r = NameRange(text, candidate);
        if (r.location == NSNotFound || r.length == 0) continue;
        *name = candidate;
        *range = r;
        return view;
    }
    for (UIView *child in view.subviews)
        if (UIView *found = FindNameLabel(child, names, name, range, depth + 1, budget)) return found;
    return nil;
}

// StyledLabel draws its stored CTFrame after translating by bounds.height +
// yOffset and flipping Y; the touch is mapped the same way onto its lines.
// nullptr on a nickname hit, else a reason code (C7).
const char *StyledMiss(KTCV2F22Target *target, UIView *label, CGPoint point) {
    NSDictionary *snapshot = feed_cell::StyledLabelSnapshot(label);
    if (!CGRectContainsPoint(label.bounds, point)) return "outside";
    if (![snapshot[@"text"] isEqualToString:target.text]) return "text_changed";
    id frameObject = snapshot[@"frame"];
    NSNumber *offset = snapshot[@"yOffset"];
    if (!frameObject || !offset || CFGetTypeID((__bridge CFTypeRef)frameObject) != CTFrameGetTypeID()) return "no_frame";
    CTFrameRef frame = (__bridge CTFrameRef)frameObject;
    CFArrayRef lines = CTFrameGetLines(frame);
    const CFIndex count = CFArrayGetCount(lines);
    if (count <= 0 || count > 16) return "lines";
    CGPoint origins[16];
    CTFrameGetLineOrigins(frame, CFRangeMake(0, count), origins);
    const CGPoint local = CGPointMake(point.x, label.bounds.size.height + offset.doubleValue - point.y);
    for (CFIndex i = 0; i < count; ++i) {
        CTLineRef line = (CTLineRef)CFArrayGetValueAtIndex(lines, i);
        CGFloat ascent = 0, descent = 0;
        const double width = CTLineGetTypographicBounds(line, &ascent, &descent, nullptr);
        const CGRect box = CGRectMake(origins[i].x, origins[i].y - descent, width, ascent + descent);
        if (!CGRectContainsPoint(CGRectInset(box, -2, -2), local)) continue;
        const CFIndex at = CTLineGetStringIndexForPosition(line, CGPointMake(local.x - origins[i].x, local.y - origins[i].y));
        if (at >= 0 && NSLocationInRange((NSUInteger)at, target.range)) return nullptr;
    }
    return "range";
}

// UILabel: lay the shown text out again with the label's font, alignment and
// line break in its bounds width, then test the nickname glyph rects (padded
// to a 24pt touch target).
const char *LabelMiss(KTCV2F22Target *target, UILabel *label, CGPoint point) {
    if (!CGRectContainsPoint(CGRectInset(label.bounds, -12, -12), point)) return "outside";
    if (![ShownText(label) isEqualToString:target.text]) return "text_changed";
    NSMutableAttributedString *text = label.attributedText.length
        ? [label.attributedText mutableCopy] : [[NSMutableAttributedString alloc] initWithString:label.text ?: @""];
    if (text.length == 0 || NSMaxRange(target.range) > text.length) return "text_changed";
    const NSRange all = NSMakeRange(0, text.length);
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = label.textAlignment;
    style.lineBreakMode = label.lineBreakMode;
    [text enumerateAttributesInRange:all options:0 usingBlock:^(NSDictionary *attributes, NSRange range, BOOL *) {
        if (!attributes[NSFontAttributeName] && label.font) [text addAttribute:NSFontAttributeName value:label.font range:range];
        if (!attributes[NSParagraphStyleAttributeName]) [text addAttribute:NSParagraphStyleAttributeName value:style range:range];
    }];
    const CGRect rect = [label textRectForBounds:label.bounds limitedToNumberOfLines:label.numberOfLines];
    if (CGRectIsEmpty(rect)) return "layout";
    NSTextStorage *storage = [[NSTextStorage alloc] initWithAttributedString:text];
    NSLayoutManager *layout = [NSLayoutManager new];
    NSTextContainer *container = [[NSTextContainer alloc]
        initWithSize:CGSizeMake(label.bounds.size.width, MAX(rect.size.height, label.bounds.size.height))];
    container.lineFragmentPadding = 0;
    container.maximumNumberOfLines = label.numberOfLines;
    container.lineBreakMode = label.lineBreakMode;
    [layout addTextContainer:container];
    [storage addLayoutManager:layout];
    [layout ensureLayoutForTextContainer:container];
    const CGRect used = [layout usedRectForTextContainer:container];
    const CGPoint local = CGPointMake(point.x - label.bounds.origin.x, point.y - rect.origin.y + used.origin.y);
    const NSRange glyphs = [layout glyphRangeForCharacterRange:target.range actualCharacterRange:nullptr];
    if (glyphs.length == 0 || NSMaxRange(glyphs) > layout.numberOfGlyphs) return "layout";
    __block bool hit = false;
    [layout enumerateLineFragmentsForGlyphRange:glyphs usingBlock:^(CGRect, CGRect, NSTextContainer *, NSRange lineRange, BOOL *) {
        const NSRange part = NSIntersectionRange(glyphs, lineRange);
        if (part.length == 0) return;
        const CGRect nameRect = [layout boundingRectForGlyphRange:part inTextContainer:container];
        const CGFloat padX = MAX(6.0, (24.0 - nameRect.size.width) * 0.5);
        const CGFloat padY = MAX(6.0, (24.0 - nameRect.size.height) * 0.5);
        if (CGRectContainsPoint(CGRectInset(nameRect, -padX, -padY), local)) hit = true;
    }];
    return hit ? nullptr : "range";
}

const char *NicknameMiss(KTCV2F22Target *target, CGPoint point) {
    UIView *label = target.label;
    if (!label || !Visible(label)) return "no_label";
    if ([label isKindOfClass:UILabel.class]) return LabelMiss(target, (UILabel *)label, point);
    return StyledMiss(target, label, point);
}

// Device diagnosis lines (C7: ev/ok/reason/state only), a few per
// (ev, reason, state) and per run so layout retries cannot flood the log.
void StageLog(const char *ev, bool ok, const char *reason, int state) {
    struct Slot { const char *ev, *reason; int state; unsigned count; };
    static Slot slots[32];
    static unsigned used = 0, total = 0;
    if (!NSThread.isMainThread || total >= 64) return;
    reason = reason ? reason : "-";
    Slot *slot = nullptr;
    for (unsigned i = 0; i < used && !slot; ++i)
        if (!strcmp(slots[i].ev, ev) && !strcmp(slots[i].reason, reason) && slots[i].state == state) slot = &slots[i];
    if (!slot) {
        if (used == 32) return;
        slot = &slots[used++];
        *slot = {ev, reason, state, 0};
    }
    if (slot->count >= 3) return;
    ++slot->count;
    ++total;
    Log({{"f", "F22"}, {"ev", ev}, {"ok", ok}, {"reason", reason}, {"state", state}});
}

bool SharedImageClass(Class cls) {
    Dl_info info{};
    return cls && dladdr((__bridge const void *)cls, &info) && info.dli_fbase == ImageHeader(gen::kImage_shared);
}

bool Int64Attribute(NSEntityDescription *entity, NSString *name) {
    NSAttributeDescription *attribute = entity.attributesByName[name];
    return attribute && attribute.attributeType == NSInteger64AttributeType;
}

// The converted TalkOpenLinkMember (+1, ARC) for exactly one stored member, or
// nil with *why. The room is re-read by objectID in a fresh context first.
id FetchMember(NSManagedObject *chat, NSDictionary *source, int64_t memberID, const char **why) {
    Class chatClass = objc_lookUpClass("OpenChat"), memberClass = objc_lookUpClass("OpenLinkMember"),
          userClass = objc_lookUpClass("OpenLinkUser");
    if (![chat isKindOfClass:NSManagedObject.class] || ![chat isKindOfClass:chatClass] || !SharedImageClass(chatClass) ||
        !SharedImageClass(memberClass) || !SharedImageClass(userClass)) {
        *why = "classes";
        return nil;
    }
    NSManagedObjectID *roomID = chat.objectID;
    NSPersistentStoreCoordinator *coordinator = roomID.persistentStore.persistentStoreCoordinator;
    NSEntityDescription *memberEntity = coordinator.managedObjectModel.entitiesByName[@"OpenLinkMember"];
    if (!roomID || roomID.temporaryID || !coordinator || ![memberEntity.managedObjectClassName isEqual:@"OpenLinkMember"] ||
        !Int64Attribute(memberEntity, @"id") || !Int64Attribute(memberEntity, @"linkID")) {
        *why = "store";
        return nil;
    }
    NSManagedObjectContext *context = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    context.persistentStoreCoordinator = coordinator;
    context.undoManager = nil;
    __block id domain = nil;
    __block const char *reason = "fetch";
    [context performBlockAndWait:^{
        @try {
            NSError *error = nil;
            NSManagedObject *room = [context existingObjectWithID:roomID error:&error];
            if (!room || ![room.entity.managedObjectClassName isEqual:@"OpenChat"] || !Int64Attribute(room.entity, @"id") ||
                !Int64Attribute(room.entity, @"linkID") || ![[room valueForKey:@"id"] isEqual:source[@"roomID"]] ||
                ![[room valueForKey:@"linkID"] isEqual:source[@"linkID"]]) { reason = "room"; return; }
            NSMutableArray *stores = [NSMutableArray array];
            for (NSPersistentStore *store in coordinator.persistentStores)
                if ([[coordinator.managedObjectModel entitiesForConfiguration:store.configurationName] containsObject:memberEntity])
                    [stores addObject:store];
            if (!stores.count) { reason = "store"; return; }
            NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:memberEntity.name];
            request.predicate = [NSPredicate predicateWithFormat:@"id == %@ AND linkID == %@", @(memberID), source[@"linkID"]];
            request.fetchLimit = 2;
            request.includesPendingChanges = NO;
            request.affectedStores = stores;
            NSArray *users = [context executeFetchRequest:request error:&error];
            NSManagedObject *user = users.count == 1 ? users.firstObject : nil;
            if (!user || ![user isKindOfClass:memberClass] || ![user isKindOfClass:userClass] || user.entity != memberEntity ||
                ![stores containsObject:user.objectID.persistentStore] || ![[user valueForKey:@"id"] isEqual:@(memberID)] ||
                ![[user valueForKey:@"linkID"] isEqual:source[@"linkID"]]) { reason = users.count == 1 ? "member" : "member_count"; return; }
            domain = abi::SwiftCallOwnedObject(gen::kSite_feed_profile_member_conversion, user);
            reason = domain ? nullptr : "convert";
        } @catch (NSException *) {
            domain = nil;
            reason = "exception";
        } @finally {
            [context reset];
        }
    }];
    *why = reason;
    return reason ? nil : domain;
}

// The room table must be exactly the hooked ChattingTableViewController class
// (the profile function's self). Compared as Class objects, like the hook
// itself; a name compare misses when the instance's runtime class name differs
// from the site's spelling. A key-value observing subclass of exactly that
// class is accepted (the object is still that controller). Reason codes only.
const char *TableCheck(id table) {
    Class cls = objc_lookUpClass(gen::kSites[gen::kSite_feed_cell_will_display].cls);  // as HookObjC
    if (!table || !cls) return "table";
    Class actual = object_getClass(table);
    const char *site = gen::kSites[gen::kSite_feed_cell_will_display].cls;
    // state bit 0: the instance's runtime name is the looked-up class's name;
    // bit 1: that name is the site's (mangled) spelling.
    const int named = (strcmp(object_getClassName(table), class_getName(cls)) == 0 ? 1 : 0) |
                      (strcmp(class_getName(cls), site) == 0 ? 2 : 0);
    const char *why = nullptr;
    if (actual == cls) {
        why = nullptr;
    } else if (class_getSuperclass(actual) == cls && [table class] == cls &&
               strncmp(class_getName(actual), "NSKVONotifying_", 15) == 0) {
        why = nullptr;
    } else {
        why = [table class] == cls ? "table_subclass" : "table_class";
    }
    // Which form the room table had (exact class / observed subclass) and how
    // the runtime names compare (state bits above): codes only (C7).
    StageLog("table", !why, actual == cls ? "exact" : why ? why : "kvo", named);
    return why;
}

const char *Open(KTCV2F22Target *target) {
    UIView *cell = target.cell;
    if (!NSThread.isMainThread || !cell.window) return "window";
    NSDictionary *source = Source(cell, true);
    if (!source) {
        StageLog("open", false, "source", feed_cell::LastStage());
        return "source";
    }
    const bool departure = [source[@"departure"] boolValue];
    if (departure) {
        unsigned budget = 32;
        if (![FindDepartureName(cell, 0, &budget) isEqualToString:target.name]) return "name";
    } else if (![source[@"names"] containsObject:target.name]) {
        return "name";
    }
    int64_t memberID = [source[@"memberID"] longLongValue];
    if (memberID <= 0 && departure &&
        !abi::SwiftCallOptionalInt64(gen::kSite_feed_profile_ranges_03, source[@"message"], &memberID)) return "departure";
    if (memberID <= 0) return "member_id";
    id table = source[@"table"];
    if (const char *why = TableCheck(table)) return why;
    const char *why = nullptr;
    id member = FetchMember(source[@"chat"], source, memberID, &why);
    if (!member) return why;
    if (KTCV2F22MemberIdentity((__bridge const void *)member, memberID, [source[@"linkID"] longLongValue]) != 1)
        return "identity";
    if (!abi::SwiftCallBorrowedObject(gen::kSite_feed_profile_ranges_02, table, member)) return "call";
    return nullptr;
}

void Clear(UIView *cell) {
    KTCV2F22Target *target = objc_getAssociatedObject(cell, &targetKey);
    if (!target) return;
    [target releaseNativeTaps];
    if (UITapGestureRecognizer *gesture = target.gesture) [cell removeGestureRecognizer:gesture];
    objc_setAssociatedObject(cell, &targetKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// origin: 1 willDisplay (svc.feed_cell), 2 the feed label's layoutSubviews retry.
void Bind(UIView *cell, int origin) {
    Clear(cell);
    if (!active || !Pref(SwitchKey())) return;
    NSDictionary *source = Source(cell, false);
    if (!source) {
        // Stages 1 and 6 of svc.feed_cell mean "not a join/leave notice": not logged.
        // Others: 2-19 shared snapshot, 21 linkableUsers set, 23 several leavers,
        // 30-37 join member set, 40-46 join feed JSON (F22Reflection.swift).
        const int stage = feed_cell::LastStage();
        if (stage != 1 && stage != 6) StageLog("bind", false, "no_source", stage);
        if (stage != 1 && stage != 6)
            StageLog("rebind", false, origin == 1 ? "will_display" : "layout", stage);
        if (stage >= 40 && stage <= 46) {
            // Shape of the stored feed JSON that refused (state code, count =
            // feedType, status = innerMembers: 0 no field, 1 nil, 2 + count).
            int32_t feedType = -1, members = 0;
            const int32_t shape = KTCV2F22JoinShape(&feedType, &members);
            static unsigned shapeLogs = 0;
            if (shapeLogs < 6) {
                ++shapeLogs;
                Log({{"f", "F22"}, {"ev", "json_shape"}, {"reason", origin == 1 ? "will_display" : "layout"},
                     {"state", (int)shape}, {"count", (int)feedType}, {"status", (int)members}});
            }
        }
        // Only a definitive "not a single join/leave notice" stops here: a type
        // mismatch of the cell (1), view model (4), message (6) or record (8), or
        // several leavers (23). Anything else may still be filled after
        // willDisplay: a view model, message or record that is nil for now
        // (2, 3, 5, 7), the member set or coordinator arriving later, a view-only
        // record without stored feed JSON. Those stay pending and the label's
        // layoutSubviews retries, as the legacy tweak's binding did on every
        // layout (ios18 run: stage 43 at display; Codex review 2: nil model).
        if (stage == 1 || stage == 4 || stage == 6 || stage == 8 || stage == 23)
            objc_setAssociatedObject(cell, &displayedKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    NSArray<NSString *> *names = source[@"names"];
    if ([source[@"departure"] boolValue]) {
        unsigned budget = 32;
        NSString *name = FindDepartureName(cell, 0, &budget);
        names = name ? @[ name ] : nil;
    }
    if (!names.count) {  // the text may arrive later: layoutSubviews retries
        StageLog("bind", false, "no_names", 10 * [source[@"path"] intValue]);
        return;
    }
    NSString *name = nil;
    NSRange range = NSMakeRange(NSNotFound, 0);
    unsigned budget = 32;
    UIView *label = FindNameLabel(cell, names, &name, &range, 0, &budget);
    if (!label) {
        StageLog("bind", false, "no_label", 10 * [source[@"path"] intValue]);
        return;
    }
    // state: label kind (1 UILabel, 2 styled) + 10 x source path (1 member set, 2 feed JSON, 3 leave,
    // 4 member set with its name from the feed JSON)
    StageLog("bind", true, "bound", ([label isKindOfClass:UILabel.class] ? 1 : 2) + 10 * [source[@"path"] intValue]);
    StageLog("rebind", true, origin == 1 ? "will_display" : "layout", 0);
    KTCV2F22Target *target = [KTCV2F22Target new];
    target.cell = cell;
    target.label = label;
    target.name = name;
    target.text = ShownText(label);
    target.range = range;
    UITapGestureRecognizer *gesture = [[UITapGestureRecognizer alloc] initWithTarget:target action:@selector(open:)];
    gesture.delegate = target;
    // Only name touches reach this recognizer (shouldReceiveTouch). For those it
    // owns the tap: the views below see touchesCancelled once it recognizes, so a
    // native label action (25.11.3 opens the notice's policy link) does not run too.
    gesture.cancelsTouchesInView = YES;
    gesture.delaysTouchesBegan = NO;
    gesture.delaysTouchesEnded = YES;
    target.gesture = gesture;
    objc_setAssociatedObject(cell, &targetKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // On the cell: the label subtree may have interaction disabled. Native recognizers are
    // paused only while a name touch is tracked (holdNative) and always restored.
    [cell addGestureRecognizer:gesture];
}

// svc.feed_cell callbacks (main thread): before the table's willDisplay and
// didEndDisplaying for every cell, and after willDisplay for system cells.
void ClearCell(UIView *cell) {
    Clear(cell);
    objc_setAssociatedObject(cell, &displayedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void BindCell(UIView *cell) {
    if (!active) return;
    objc_setAssociatedObject(cell, &displayedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    Bind(cell, 1);
}

void Layout(id self, SEL cmd) {
    originalLayout(self, cmd);
    if (!active || !NSThread.isMainThread) return;
    UIView *view = self;
    for (unsigned depth = 0; view && depth < 8; ++depth, view = view.superview) {
        if (!feed_cell::IsSystemCell(view)) continue;
        if ([objc_getAssociatedObject(view, &displayedKey) isEqual:@YES] && !objc_getAssociatedObject(view, &targetKey))
            Bind(view, 2);
        return;
    }
}
}  // namespace

@implementation KTCV2F22Target
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    if (!active || !Pref(SwitchKey())) return NO;
    const char *miss = NicknameMiss(self, [touch locationInView:self.label]);
    if (!miss) [self holdNative:gesture touch:touch];
    // state: label kind (1 UILabel, 2 styled) + 10 x paused recognizers (max 9)
    //        + 100 x hit view kind (1 UIControl, 2 UITextView, 3 other)
    UIView *hit = touch.view;
    const int hitKind = [hit isKindOfClass:UIControl.class] ? 1 : [hit isKindOfClass:UITextView.class] ? 2 : 3;
    StageLog("touch", !miss, miss ? miss : (self.held.count ? "hit_held" : "hit"),
             ([self.label isKindOfClass:UILabel.class] ? 1 : 2) + 10 * (int)MIN(self.held.count, (NSUInteger)9) + 100 * hitKind);
    return !miss;
}
// A name touch: pause the app's own recognizers on the label, its subtree and its
// ancestors up to the cell (not scroll views), and a UIControl hit view, so the
// app's action (25.11.3: the notice's policy link) cannot win over the profile open.
// Restored when this recognizer recognizes, on Clear, or after a short fallback.
- (void)holdNative:(UIGestureRecognizer *)mine touch:(UITouch *)touch {
    [self releaseNativeTaps];
    NSMutableArray *held = [NSMutableArray array];
    auto pause = [&](UIView *view) {
        if ([view isKindOfClass:UIScrollView.class]) return;
        for (UIGestureRecognizer *other in view.gestureRecognizers) {
            if (other == mine || !other.enabled) continue;
            other.enabled = NO;
            [held addObject:other];
        }
    };
    UIView *label = self.label, *cell = self.cell;
    if (!label || !cell || ![label isDescendantOfView:cell]) return;
    unsigned budget = 16;
    for (UIView *view = label.superview; view && budget; view = view.superview, --budget) {
        pause(view);
        if (view == cell) break;
    }
    budget = 64;
    NSMutableArray<UIView *> *queue = label ? [NSMutableArray arrayWithObject:label] : [NSMutableArray array];
    while (queue.count && budget) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        --budget;
        pause(view);
        [queue addObjectsFromArray:view.subviews];
    }
    UIView *hit = touch.view;
    if ([hit isKindOfClass:UIControl.class] && ((UIControl *)hit).enabled && [hit isDescendantOfView:cell]) {
        ((UIControl *)hit).enabled = NO;
        [held addObject:hit];
    }
    self.held = held;
    if (!held.count) return;
    const unsigned generation = ++self.holdGeneration;
    __weak KTCV2F22Target *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        KTCV2F22Target *strongSelf = weakSelf;
        if (strongSelf.holdGeneration == generation) [strongSelf releaseNativeTaps];
    });
}
- (void)releaseNativeTaps {
    NSArray *held = self.held;
    self.held = nil;
    for (id item in held) {
        if ([item isKindOfClass:UIControl.class]) ((UIControl *)item).enabled = YES;
        else ((UIGestureRecognizer *)item).enabled = YES;
    }
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}
- (void)open:(UITapGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateRecognized) [self releaseNativeTaps];
    if (gesture.state != UIGestureRecognizerStateRecognized || !active || !Pref(SwitchKey())) return;
    if (const char *miss = NicknameMiss(self, [gesture locationInView:self.label])) {
        StageLog("open", false, miss, 0);  // touched the name, lifted elsewhere
        return;
    }
    const char *why = Open(self);
    if (!why && opened++ == 0) CountRun("F22");
    if (reports < 16) {
        ++reports;
        Log({{"f", "F22"}, {"ev", "open"}, {"ok", !why}, {"reason", why}});
    }
}
@end

extern "C" ktcv2::InstallOutcome KTCV2Install_F22(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F22")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};  // C2
    }
    if (!feed_cell::Ready()) return {false, "feed_cell"};
    // Variants (optional sites): each group verifies wholly (Ready) or is wholly this
    // version's placeholder (Absent); a half-verified group stops F22 (CheckVariant).
    const uint16_t kOutlined[] = {gen::kSite_feed_profile_ranges_01, gen::kSite_feed_profile_abi_begin_access,
                                  gen::kSite_feed_profile_abi_release_x21};
    const uint16_t kDeparture[] = {gen::kSite_feed_profile_ranges_03, gen::kSite_feed_profile_ranges_04,
                                   gen::kSite_feed_profile_abi_optional_tag_test, gen::kSite_feed_profile_abi_record_getter};
    const uint16_t kJoinMember[] = {gen::kSite_feed_profile_ranges_13, gen::kSite_feed_profile_ranges_14};
    const uint16_t kJoinUser[] = {gen::kSite_feed_profile_fields_join_user_entry};
    const char *variantWhy = nullptr;
    const VariantState outlined = CheckVariant(kOutlined, 3, &variantWhy);
    if (outlined == VariantState::Bad) return {false, variantWhy};
    const VariantState departure = CheckVariant(kDeparture, 4, &variantWhy);
    if (departure == VariantState::Bad) return {false, variantWhy};
    const VariantState member = CheckVariant(kJoinMember, 2, &variantWhy);
    if (member == VariantState::Bad) return {false, variantWhy};
    const VariantState user = CheckVariant(kJoinUser, 1, &variantWhy);
    if (user == VariantState::Bad) return {false, variantWhy};
    if ((member == VariantState::Ready) == (user == VariantState::Ready)) return {false, "join_variant"};
    joinUsers = user == VariantState::Ready;
    for (uint16_t site : {gen::kSite_feed_profile_ranges_02, gen::kSite_feed_profile_ranges_03,
                          gen::kSite_feed_profile_member_conversion}) {
        if (site == gen::kSite_feed_profile_ranges_03 && departure == VariantState::Absent) continue;  // 25.11.3
        const InstallOutcome armed = abi::ArmSwiftCall(site);
        if (!armed.ok) return armed;
    }
    InstallOutcome r = HookObjC(gen::kSite_feed_profile_conversion_2, reinterpret_cast<IMP>(&Layout),
                                reinterpret_cast<IMP *>(&originalLayout));
    if (!r.ok) return r;
    r = feed_cell::RegisterBinder({&ClearCell, &BindCell, nullptr});
    if (!r.ok) return r;  // the layout hook stays a pass-through (active is false)
    active = true;
    if (joinUsers)  // 25.11.3: which optional groups this build has (C7: codes only)
        Log({{"f", "F22"}, {"ev", "variant"}, {"ok", true}, {"reason", "join_user"},
             {"state", (outlined == VariantState::Ready ? 1 : 0) | (departure == VariantState::Ready ? 2 : 0)}});
    Log({{"f", "F22"}, {"ev", "install"}, {"ok", true}});
    return r;
}
