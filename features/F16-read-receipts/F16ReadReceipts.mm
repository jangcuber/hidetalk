// F16 메시지 읽은 사람 보기 (SPEC F16, EX-RR1, EX-RR2, C2, C3, C7, C10).
// Glue only; who read what is core/read_receipts. One app hook: the bubble status
// stack's layoutSubviews (original first, then a tap is attached once to that
// cell). No hidden state, model or DB value is changed (display-only, the EX-HIS6
// rule). One label text is written, only with F15 ON at launch (SPEC EX-UNR9,
// 2026-12-02): the app's capped "99" becomes the exact unread-reader count from the
// same roster, with no app call. Every app read is a verified ObjC getter (sites) or a pinned
// Mirror field (F16Reflection.swift, abi.json); on 25.11.3 OpenLinkUser.isMe is its verified
// IMP called directly (IsMe below). The list itself is F16List.mm.
#import "KTCV2Runtime.h"
#import <UIKit/UIKit.h>
#import <CoreData/CoreData.h>
#import <objc/message.h>
#include <ptrauth.h>
#include <cmath>
#include <vector>
#include "../../core/read_receipts.hpp"

extern "C" int32_t KTCV2F16CellMessage(const void *cell, int64_t *facts);
extern "C" int32_t KTCV2F16RoomObjects(const void *controller, int32_t direct, void **chat, void **table);
void KTCV2F16PresentList(UIViewController *host, NSArray<NSDictionary *> *read, NSArray<NSDictionary *> *unread);

namespace {
using namespace ktcv2;
namespace rr = ktcv2::core::receipts;
using VoidFn = void (*)(id, SEL);

VoidFn originalLayout = nullptr;
bool active = false;
char kWrittenKey;  // EX-UNR9: @[chat, log, number] this tweak last wrote into that label
Class statusClass = Nil, tableClass = Nil, roomControllerClass = Nil;
Class chatClass = Nil, openChatClass = Nil, openUserClass = Nil, userClass = Nil;
char kHandlerKey;
// 26.x Swift bodies that 25.11.3 (iOS 16) inlines into the verified ObjC thunks
// (receipts.openchat.all_users, receipts.openlink_user.is_me): all verify or all are placeholders.
const uint16_t kOutlined[] = {gen::kSite_receipts_openchat_all_users_body, gen::kSite_receipts_openlink_user_is_me_body};
// The room screen's content controller and table surface (26.x). 25.11.3 has neither type:
// BaseChattingViewController keeps its chattingTableViewController directly (as F34 reads
// it), so the room objects come from the controller itself (directTable).
const uint16_t kContentSurface[] = {gen::kSite_receipts_fields_base_chatting_controller,
                                    gen::kSite_receipts_fields_message_content_controller,
                                    gen::kSite_receipts_fields_table_surface};
bool directTable = false;
// OpenLinkUser.isMe, one of two variants (exactly one Ready). 26.x: objc dispatch reaches the
// verified IMP (receipts.openlink_user.is_me). 25.11.3: a main-binary category overrides
// -[OpenLinkUser isMe] with a constant NO (is_me_category, `mov w0,#0; ret`), so the class's
// own verified IMP (is_me_direct, the same stored Bool read) is called directly, never
// through objc_msgSend, and only on objects whose class resolves isMe to that category.
const uint16_t kIsMeObjC[] = {gen::kSite_receipts_openlink_user_is_me};
const uint16_t kIsMeDirect[] = {gen::kSite_receipts_openlink_user_is_me_direct,
                                gen::kSite_receipts_openlink_user_is_me_category};
using IsMeFn = BOOL (*)(id, SEL);
IsMeFn isMeDirect = nullptr;    // 25.11.3: the signed is_me_direct IMP (install)
uintptr_t isMeCategory = 0;     // 25.11.3: the category IMP the class must resolve to
NSString *const kRecognizerName = @"KTCV2ReadReceipts";

bool On() {
    static const char *key = gen::kNodes[NodeIndex("F16")].prefKey;
    return active && Pref(key);
}

uintptr_t Strip(IMP imp) {
    return reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<const void *>(imp), ptrauth_key_function_pointer));
}

// The object's own class resolves `site`'s selector to exactly the verified IMP
// (a subclass override or a later swizzle refuses the read).
bool Verified(id object, uint16_t site) {
    if (!object) return false;
    Method m = class_getInstanceMethod(object_getClass(object), sel_registerName(gen::kSites[site].selector));
    return m && Strip(method_getImplementation(m)) == SiteAddress(site);
}

id Object(id object, uint16_t site) {
    if (!Verified(object, site)) return nil;
    @try {
        return reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(object, sel_registerName(gen::kSites[site].selector));
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// OpenLinkUser.isMe of an object already known to be an OpenLinkUser (openUserClass).
bool IsMe(id member) {
    SEL sel = sel_registerName("isMe");
    if (!isMeDirect)
        return Verified(member, gen::kSite_receipts_openlink_user_is_me) &&
               reinterpret_cast<BOOL (*)(id, SEL)>(objc_msgSend)(member, sel);
    // 25.11.3: the object's class resolves isMe to exactly the known category (no other
    // subclass override, KVO subclass override or swizzle); the class's own IMP is then
    // the Swift-backed getter checked at install.
    Method m = class_getInstanceMethod(object_getClass(member), sel);
    if (!m || Strip(method_getImplementation(m)) != isMeCategory) return false;
    @try {
        return isMeDirect(member, sel);
    } @catch (__unused NSException *e) {
        return false;
    }
}

int64_t Int64Of(id object, uint16_t site) {
    if (!Verified(object, site)) return 0;
    return reinterpret_cast<int64_t (*)(id, SEL)>(objc_msgSend)(object, sel_registerName(gen::kSites[site].selector));
}

// An integral NSNumber, or a string of decimal digits (the legacy-accepted shapes);
// floats, booleans' neighbours and anything else are unknown (C3).
bool Int64Value(id value, int64_t *out) {
    if ([value isKindOfClass:NSNumber.class]) {
        const char *t = [(NSNumber *)value objCType];
        if (!t || t[1] || !std::strchr("qlicsQLICS", t[0])) return false;
        *out = [(NSNumber *)value longLongValue];
        return true;
    }
    if (![value isKindOfClass:NSString.class]) return false;
    NSString *s = (NSString *)value;
    if (!s.length || s.length > 18) return false;
    int64_t v = 0;
    for (NSUInteger i = 0; i < s.length; ++i) {
        const unichar ch = [s characterAtIndex:i];
        if (ch < '0' || ch > '9') return false;
        v = v * 10 + (ch - '0');
    }
    *out = v;
    return true;
}

NSArray *Items(id collection) {
    if ([collection isKindOfClass:NSArray.class]) return collection;
    if ([collection isKindOfClass:NSSet.class]) return [(NSSet *)collection allObjects];
    return nil;
}

UITableViewCell *CellOf(UIView *view) {
    for (UIView *v = view; v; v = v.superview)
        if ([v isKindOfClass:UITableViewCell.class]) return (UITableViewCell *)v;
    return nil;
}

UITableView *TableOf(UIView *view) {
    for (UIView *v = view.superview; v; v = v.superview)
        if ([v isKindOfClass:UITableView.class]) return (UITableView *)v;
    return nil;
}

UIViewController *RoomControllerFor(UIView *view) {
    for (UIResponder *r = view; r; r = r.nextResponder) {
        if ([r isKindOfClass:roomControllerClass]) return (UIViewController *)r;
        if ([r isKindOfClass:UIViewController.class])
            for (UIViewController *p = ((UIViewController *)r).parentViewController; p; p = p.parentViewController)
                if ([p isKindOfClass:roomControllerClass]) return p;
    }
    return nil;
}

// Everything the tap needs, read now from the cell the status view is in (EX-RR1).
struct Context {
    UIViewController *controller = nil;
    id chat = nil, table = nil;
    rr::Message message;
    rr::Room room;
};

const char *Resolve(UIView *status, Context *c) {
    UITableViewCell *cell = CellOf(status);
    UITableView *tableView = TableOf(cell);
    c->controller = RoomControllerFor(status);
    if (!cell || !tableView || !c->controller) return "room";
    void *chat = nullptr, *table = nullptr;
    if (!KTCV2F16RoomObjects((__bridge const void *)c->controller, directTable ? 1 : 0, &chat, &table)) return "room";
    c->chat = (__bridge_transfer id)chat;
    c->table = (__bridge_transfer id)table;
    // The cell must sit in this room's own table, drawn by its verified controller.
    if (object_getClass(c->table) != tableClass || tableView.delegate != c->table ||
        ![c->chat isKindOfClass:chatClass])
        return "room";
    int64_t facts[4] = {};
    if (!KTCV2F16CellMessage((__bridge const void *)cell, facts)) return "message";
    c->message = {facts[1], facts[2], facts[3]};
    c->room.openChat = openChatClass && [c->chat isKindOfClass:openChatClass];
    if (facts[0] != (c->room.openChat ? 1 : 0)) return "message";
    c->room.id = Int64Of(c->chat, gen::kSite_receipts_chat_id);
    c->room.tableMyUserID = Int64Of(c->table, gen::kSite_receipts_table_my_user_id);
    switch (rr::CheckIdentity(c->message, c->room)) {
        case rr::Refusal::None: return nullptr;
        case rr::Refusal::OtherRoom: return "other_room";
        default: return "identity";  // EX-RR2
    }
}

// Member id: User.id (verified thunk) or the Core Data Int64 `id` of an OpenLinkUser.
int64_t MemberID(id member) {
    if ([member isKindOfClass:userClass]) return Int64Of(member, gen::kSite_receipts_user_id);
    if (![member isKindOfClass:openUserClass] || ![member isKindOfClass:NSManagedObject.class]) return 0;
    NSAttributeDescription *a = ((NSManagedObject *)member).entity.attributesByName[@"id"];
    if (!a || a.attributeType != NSInteger64AttributeType) return 0;
    @try {
        int64_t v = 0;
        return Int64Value([(NSManagedObject *)member valueForKey:@"id"], &v) ? v : 0;
    } @catch (__unused NSException *e) {
        return 0;
    }
}

NSString *Text(id value) {
    if ([value isKindOfClass:NSURL.class]) value = [(NSURL *)value absoluteString];
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *t = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return t.length ? t : nil;
}

struct Members {
    std::vector<rr::Profile> profiles;
    NSMutableDictionary<NSNumber *, NSString *> *photos = [NSMutableDictionary dictionary];
};

Members Profiles(const Context &c) {
    Members out;
    NSArray *list = c.room.openChat ? Items(Object(c.chat, gen::kSite_receipts_openchat_all_users))
                                    : Items(Object(c.chat, gen::kSite_receipts_chat_user_members));
    for (id member in list) {
        rr::Profile p;
        p.id = MemberID(member);
        if (p.id <= 0) continue;
        NSString *name = nil, *photo = nil;
        if ([member isKindOfClass:openUserClass]) {
            name = Text(Object(member, gen::kSite_receipts_openlink_user_nick_name));
            photo = Text(Object(member, gen::kSite_receipts_openlink_user_thumbnail_url))
                        ?: Text(Object(member, gen::kSite_receipts_openlink_user_large_thumbnail_url));
            p.isMe = IsMe(member);
        } else {
            name = Text(Object(member, gen::kSite_receipts_user_name));
            photo = Text(Object(member, gen::kSite_receipts_user_thumbnail_url));
        }
        if (name) p.name = name.UTF8String;
        if ([photo hasPrefix:@"https://"]) out.photos[@(p.id)] = photo;  // ATS: HTTPS only
        out.profiles.push_back(std::move(p));
    }
    return out;
}

bool Numbers(id collection, std::vector<int64_t> *out) {
    NSArray *items = [collection isKindOfClass:NSArray.class] ? collection : nil;
    if (!items) return false;
    for (id v in items) {
        int64_t n = 0;
        if (!Int64Value(v, &n)) return false;
        out->push_back(n);
    }
    return true;
}

void Alert(UIViewController *host, NSString *text) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"메시지 읽음 확인" message:text
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:nil]];
    [host presentViewController:a animated:YES completion:nil];
}

void Open(UIView *status) {
    Context c;
    if (const char *why = Resolve(status, &c)) {
        Log({{"f", "F16"}, {"ev", "open"}, {"ok", false}, {"reason", why}});
        if (c.controller && std::strcmp(why, "room")) Alert(c.controller, @"이 메시지의 식별 정보를 가져오지 못했습니다.");
        return;
    }
    std::vector<int64_t> members, marks;
    const bool numbers = Numbers(Object(c.chat, gen::kSite_receipts_chat_active_member_ids), &members) &&
                         Numbers(Object(c.chat, gen::kSite_receipts_chat_read_marks), &marks);
    Members m = Profiles(c);
    const rr::Roster roster = numbers ? rr::Build(c.message, c.room, members, marks, m.profiles) : rr::Roster{rr::Refusal::Marks, {}};
    if (roster.refusal != rr::Refusal::None) {  // C3: no partial list
        Log({{"f", "F16"}, {"ev", "open"}, {"ok", false}, {"reason", "marks"}});
        Alert(c.controller, @"현재 방의 읽음 정보를 가져오지 못했습니다.");
        return;
    }
    NSMutableArray *read = [NSMutableArray array], *unread = [NSMutableArray array];
    for (const rr::Row &row : roster.rows) {
        NSString *detail = row.detail == rr::Detail::Me ? @"나" : row.detail == rr::Detail::Sender ? @"보낸 사람" : @"";
        NSMutableDictionary *entry = [@{@"name": @(row.name.c_str()) ?: @"사용자", @"detail": detail} mutableCopy];
        if (NSString *photo = m.photos[@(row.member)]) entry[@"photo"] = photo;
        [(row.read ? read : unread) addObject:entry];
    }
    NSComparator byName = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    };
    [read sortUsingComparator:byName];
    [unread sortUsingComparator:byName];
    CountRun("F16");
    Log({{"f", "F16"}, {"ev", "open"}, {"ok", true}, {"state", c.room.openChat ? 1 : 0},
         {"count", roster.ReadCount()}, {"status", roster.UnreadCount()}});  // counts only (C7)
    KTCV2F16PresentList(c.controller, read, unread);
}

// The hit area: the status stack (time and unread number) widened like the legacy tap.
bool InStatus(UIView *status, CGPoint pointInStatus) {
    return CGRectContainsPoint(CGRectInset(status.bounds, -12.0, -10.0), pointInStatus);
}
}  // namespace

@interface KTCV2F16Tap : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, weak) UIView *status;
@end

@implementation KTCV2F16Tap
// Only touches on the status stack of a confirmed message in an idle room reach
// the recognizer; every other touch of the cell is the app's alone.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    UIView *status = self.status;
    if (!On() || !status.window || status.hidden || !InStatus(status, [touch locationInView:status])) return NO;
    Context c;
    return !Resolve(status, &c) && !c.controller.presentedViewController;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    return YES;  // never steal the app's own taps
}
- (void)didTap:(UITapGestureRecognizer *)recognizer {
    UIView *status = self.status;
    if (recognizer.state != UIGestureRecognizerStateEnded || !On() || !status.window) return;
    if (!InStatus(status, [recognizer locationInView:status])) return;
    Open(status);
}
@end

namespace {
void Attach(UIView *status) {
    if (objc_getAssociatedObject(status, &kHandlerKey)) return;
    UITableViewCell *cell = CellOf(status);
    if (!cell) return;
    KTCV2F16Tap *handler = [KTCV2F16Tap new];
    handler.status = status;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:handler action:@selector(didTap:)];
    tap.name = kRecognizerName;
    tap.cancelsTouchesInView = NO;
    tap.delegate = handler;
    [cell addGestureRecognizer:tap];
    objc_setAssociatedObject(status, &kHandlerKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// EX-UNR9: who is "me" for the count (Build's rule). Normal rooms need no profile (the
// table account); an open chat needs only its isMe profiles: those alone are read (no
// names or photos), cached per room for 10 s once found so a layout does not walk every
// profile on the main thread each time (re-check 20b); an empty result is never cached.
// Only one distinct positive id is a settled answer: none may mean not loaded yet, two
// isMe profiles are ambiguous and may resolve on the next load (re-check 20 #2, 22).
bool SettledMe(const std::vector<rr::Profile> &me) {
    if (me.empty()) return false;
    for (const rr::Profile &p : me) if (p.id <= 0 || p.id != me.front().id) return false;
    return true;
}

std::vector<rr::Profile> MeProfiles(const Context &c) {
    if (!c.room.openChat) return {};
    static int64_t cachedRoom = 0;
    static CFAbsoluteTime cachedAt = 0;
    static std::vector<rr::Profile> cached;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cachedRoom == c.room.id && now - cachedAt < 10.0) return cached;
    std::vector<rr::Profile> me;
    for (id member in Items(Object(c.chat, gen::kSite_receipts_openchat_all_users))) {
        if (![member isKindOfClass:openUserClass] || !IsMe(member)) continue;
        rr::Profile p;
        p.id = MemberID(member);
        p.isMe = true;
        if (p.id > 0) me.push_back(p);
    }
    // Only a found isMe profile is cached: an empty result may mean the collection has not
    // loaded yet (Codex re-check 20 #2), so the next layout asks again.
    if (SettledMe(me)) { cachedRoom = c.room.id; cachedAt = now; cached = me; }
    return me;
}

// EX-UNR9: the status stack's unread number, a visible label of digits only (the time
// label has a colon and AM/PM text). Breadth-first, three levels, the first one found.
UILabel *UnreadLabel(UIView *status) {
    NSMutableArray<UIView *> *level = [status.subviews mutableCopy];
    for (int depth = 0; depth < 3 && level.count; ++depth) {
        NSMutableArray<UIView *> *next = [NSMutableArray array];
        for (UIView *v in level) {
            if ([v isKindOfClass:UILabel.class] && !v.hidden) {
                NSString *t = ((UILabel *)v).text;
                if (t.length && [t rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound)
                    return (UILabel *)v;
            }
            [next addObjectsFromArray:v.subviews];
        }
        level = next;
    }
    return nil;
}

// EX-UNR9 width (partial recheck 2026-12-04, a 2,059-member room on a test device): the status stack
// lays the number label out in its own layoutSubviews from the text it has then; this
// hook runs after that pass, so a 4-digit number we write sat in the frame laid out for
// "99" and showed as "…" until some later layout of that cell (a room re-entry usually
// had none). After writing, and on every later pass that still shows our number, a label
// that is too narrow for it is made wide enough: a frame-laid label (the app sets its
// frame) is widened in place, keeping the edge it sits against in the stack; a label
// under constraints gets one more layout pass asked for that number (its intrinsic size
// is already invalidated), and no more. Display only; the app's "99" is never touched
// when we did not write (F15 OFF or a count the app shows itself).
char kRelaidKey;  // @1 once a relayout was asked for the written number, @2 when done
bool TooNarrow(UILabel *label, CGFloat *width, CGFloat *need) {
    *width = label.bounds.size.width;
    *need = std::ceil([label sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)].width);
    return *width + 0.5 < *need;
}

void FitWritten(UIView *status, UILabel *label) {
    CGFloat width = 0, need = 0;
    const bool narrow = TooNarrow(label, &width, &need);
    NSNumber *relaid = objc_getAssociatedObject(label, &kRelaidKey);
    static unsigned logs = 0;
    if (!narrow) {
        if (relaid.intValue == 1) {
            if (logs < 24) { ++logs; Log({{"f", "F16"}, {"ev", "bubble_fit"}, {"ok", true}, {"count", static_cast<int>(width)},
                                          {"budget", static_cast<int>(need)}, {"via", "relayout"}}); }
            objc_setAssociatedObject(label, &kRelaidKey, @2, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    if (label.translatesAutoresizingMaskIntoConstraints) {
        CGRect f = label.frame;
        const CGFloat leftGap = CGRectGetMinX(f), rightGap = status.bounds.size.width - CGRectGetMaxX(f);
        const bool right = rightGap < leftGap;  // the label sits against the stack's right edge
        if (right) f.origin.x -= need - f.size.width;
        f.size.width = need;
        label.frame = f;
        if (logs < 24) { ++logs; Log({{"f", "F16"}, {"ev", "bubble_fit"}, {"ok", true}, {"count", static_cast<int>(width)},
                                      {"budget", static_cast<int>(need)}, {"via", right ? "widen_right" : "widen_left"}}); }
        return;
    }
    if (relaid.intValue >= 1) {  // the pass we asked for left it narrow: no more asks
        if (relaid.intValue == 1 && logs < 24) {
            ++logs;
            Log({{"f", "F16"}, {"ev", "bubble_fit"}, {"ok", false}, {"count", static_cast<int>(width)},
                 {"budget", static_cast<int>(need)}, {"via", "relayout"}});
        }
        objc_setAssociatedObject(label, &kRelaidKey, @2, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (logs < 24) { ++logs; Log({{"f", "F16"}, {"ev", "bubble_relayout"}, {"count", static_cast<int>(width)},
                                  {"budget", static_cast<int>(need)}, {"via", "constraints"}}); }
    objc_setAssociatedObject(label, &kRelaidKey, @1, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [status setNeedsLayout];
}

// EX-UNR9 (full audit round 3 C-05): the app's bubble calculator stops at 99. When the
// label shows that cap, or the number this tweak wrote there before (it may be stale
// after a read-mark change, Codex re-check 20), the unread length of this cell's roster
// (the same one the F16 list shows, per room type own account; Resolve, EX-RR1) is
// written; any doubt leaves the app's text. The app setting its text again lays the
// stack out again, so this runs again. Only while F15 is installed and active.
void ExactBubble(UIView *status) {
    UILabel *label = UnreadLabel(status);
    if (!label) return;
    const int64_t shown = label.text.longLongValue;
    // The marker names the message it was written for (re-check 22): after cell reuse
    // the app's own number on another message is never taken for ours.
    NSArray *marker = objc_getAssociatedObject(label, &kWrittenKey);
    if (shown != 99 && !(marker && shown == [marker[2] longLongValue])) return;
    Context c;
    const char *why = Resolve(status, &c);
    const bool sameMessage = !why && marker && [marker[0] longLongValue] == c.message.chat &&
                             [marker[1] longLongValue] == c.message.log;
    if (marker && !sameMessage) objc_setAssociatedObject(label, &kWrittenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const int64_t written = sameMessage ? [marker[2] longLongValue] : 0;
    if (shown != 99 && !(written > 0 && shown == written)) return;
    std::vector<int64_t> members, marks;
    const bool numbers = !why && Numbers(Object(c.chat, gen::kSite_receipts_chat_active_member_ids), &members) &&
                         Numbers(Object(c.chat, gen::kSite_receipts_chat_read_marks), &marks);
    const int64_t exact = numbers ? rr::BubbleUnread(c.message, c.room, members, marks, MeProfiles(c)) : -1;
    const int64_t text = rr::BubbleExactText(shown, written, exact);
    static unsigned logs = 0;
    if (logs < 16) { ++logs; Log({{"f", "F16"}, {"ev", "bubble_exact"}, {"ok", text >= 0}, {"reason", why ? why : numbers ? "-" : "marks"}}); }
    if (text < 0) {
        if (sameMessage && written > 0 && shown == written) FitWritten(status, label);  // the relayout pass
        return;
    }
    if (text == 0) {  // everyone read: no number, as legacy (re-check 20b)
        objc_setAssociatedObject(label, &kWrittenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(label, &kRelaidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        label.text = nil;
    } else {
        // The app may set its "99" again in the pass we asked for: the same number for the
        // same message keeps its relayout state (one ask per number, no layout loop).
        if (!(sameMessage && written == text)) objc_setAssociatedObject(label, &kRelaidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(label, &kWrittenKey, @[@(c.message.chat), @(c.message.log), @(text)],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        label.text = [NSString stringWithFormat:@"%lld", text];
    }
    [label invalidateIntrinsicContentSize];
    if (text > 0) FitWritten(status, label);
}

// EX-UNR9 only while F15 is part of this build, installed and ON this launch (EX-UNR8: a
// failed F15 changes nothing; Codex re-check 20). The runtime's node status, no symbol
// of F15 (an F16-only build has no F15 node: NodeIndex -1, never used as an index).
bool f15OnAtLaunch = false;  // F15's switch when F16 installed (launch, C6; re-check 20b)
bool F15Shown() {
    static const int node = NodeIndex("F15");
    return node >= 0 && f15OnAtLaunch && StatusOf(size_t(node)).state == NodeState::Installed;
}

void Layout(id self, SEL sel) {
    originalLayout(self, sel);
    if (!NSThread.isMainThread || ![self isKindOfClass:statusClass]) return;
    if (On()) Attach((UIView *)self);
    if (active && F15Shown()) ExactBubble((UIView *)self);
}

const char *Classes() {
    statusClass = objc_lookUpClass(gen::kSites[gen::kSite_receipts_status_stack_layout_subviews].cls);
    tableClass = objc_lookUpClass(gen::kSites[gen::kSite_receipts_table_my_user_id].cls);
    chatClass = objc_lookUpClass(gen::kSites[gen::kSite_receipts_chat_id].cls);
    openChatClass = objc_lookUpClass(gen::kSites[gen::kSite_receipts_openchat_all_users].cls);
    // nick_name is a required site on every version (is_me is a 25.11.3 placeholder).
    openUserClass = objc_lookUpClass(gen::kSites[gen::kSite_receipts_openlink_user_nick_name].cls);
    userClass = objc_lookUpClass(gen::kSites[gen::kSite_receipts_user_id].cls);
    // The room screen whose `chat`/`messageContentController` the descriptor site pins
    // (25.11.3: `chat`/`chattingTableViewController`, checked by class and delegate below).
    roomControllerClass = objc_lookUpClass("_TtC9KakaoTalk26BaseChattingViewController");
    if (!statusClass || !tableClass || !chatClass || !openChatClass || !openUserClass || !userClass ||
        !roomControllerClass || ![statusClass isSubclassOfClass:UIView.class] ||
        ![openChatClass isSubclassOfClass:chatClass] || ![chatClass isSubclassOfClass:NSManagedObject.class])
        return "classes";
    return nullptr;
}

// 25.11.3: OpenLinkUser's method list holds isMe exactly twice, the main-binary category
// (resolved first, constant NO) and the class's own verified IMP; nothing else serves it.
const char *DirectIsMe() {
    isMeCategory = SiteAddress(gen::kSite_receipts_openlink_user_is_me_category);
    const uintptr_t own = SiteAddress(gen::kSite_receipts_openlink_user_is_me_direct);
    SEL sel = sel_registerName("isMe");
    Method resolved = class_getInstanceMethod(openUserClass, sel);
    if (!isMeCategory || !own || !resolved || Strip(method_getImplementation(resolved)) != isMeCategory) return "is_me_category";
    unsigned count = 0, category = 0, direct = 0, other = 0;
    Method *list = class_copyMethodList(openUserClass, &count);
    for (unsigned i = 0; i < count; ++i) {
        if (method_getName(list[i]) != sel) continue;
        const char *types = method_getTypeEncoding(list[i]);
        const uintptr_t imp = Strip(method_getImplementation(list[i]));
        if (!types || std::strcmp(types, "B16@0:8")) ++other;
        else if (imp == isMeCategory) ++category;
        else if (imp == own) ++direct;
        else ++other;
    }
    free(list);
    if (category != 1 || direct != 1 || other) return "is_me_direct";
    isMeDirect = reinterpret_cast<IsMeFn>(SiteFunction(gen::kSite_receipts_openlink_user_is_me_direct));
    return isMeDirect ? nullptr : "is_me_direct";
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F16(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F16")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    // 25.11.3 (iOS 16) groups: each is wholly verified (Ready, 26.x) or wholly this
    // version's placeholder (Absent); a half set stops F16 before the hook.
    const char *variantWhy = nullptr;
    if (CheckVariant(kOutlined, sizeof(kOutlined) / sizeof(kOutlined[0]), &variantWhy) == VariantState::Bad)
        return {false, variantWhy};
    const VariantState surface = CheckVariant(kContentSurface, sizeof(kContentSurface) / sizeof(kContentSurface[0]), &variantWhy);
    if (surface == VariantState::Bad) return {false, variantWhy};
    directTable = surface == VariantState::Absent;
    // isMe: exactly one variant (26.x objc, 25.11.3 direct) is Ready.
    const VariantState isMeObjC = CheckVariant(kIsMeObjC, sizeof(kIsMeObjC) / sizeof(kIsMeObjC[0]), &variantWhy);
    if (isMeObjC == VariantState::Bad) return {false, variantWhy};
    const VariantState isMeDirectState = CheckVariant(kIsMeDirect, sizeof(kIsMeDirect) / sizeof(kIsMeDirect[0]), &variantWhy);
    if (isMeDirectState == VariantState::Bad) return {false, variantWhy};
    if ((isMeObjC == VariantState::Ready) == (isMeDirectState == VariantState::Ready)) return {false, "is_me_variant"};
    if (const char *why = Classes()) return {false, why};
    if (isMeDirectState == VariantState::Ready)
        if (const char *why = DirectIsMe()) return {false, why};
    const InstallOutcome r = HookObjC(gen::kSite_receipts_status_stack_layout_subviews, reinterpret_cast<IMP>(&Layout),
                                      reinterpret_cast<IMP *>(&originalLayout));
    if (!r.ok) return r;
    if (const int f15 = NodeIndex("F15"); f15 >= 0) f15OnAtLaunch = Pref(gen::kNodes[size_t(f15)].prefKey);
    active = true;
    return {true, nullptr};
}
