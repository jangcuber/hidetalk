// F23 입장·퇴장 알림에 답글 달기 (SPEC F23, EX-FEED1~3, C2, C3, C7, C10).
// Binding: svc.feed_cell's display callbacks attach one pan recognizer to each
// visible join/leave notice (room-body notice with a server log ID). A left
// swipe (core/feed_reply: EX-FEED2 zero-velocity begin) moves only the row's
// content view with an additive presentation animation; on release past 56pt
// the row is read again and must still be the notice the swipe started on
// (EX-FEED1). Then the app's own ObjC entry
// -[ChatMessageCellViewSubmenuHandler performReplyActionWith:triggerSource:]
// is sent with +[CommandTriggerSource swipe], which opens the native reply
// composer exactly like the app's swipe on a normal message (no sending; no
// Swift closure or stored action block is read or called). The notice sentence
// is remembered per (room, link, source) and answered through the quote
// caption registry for the quote composer (SPEC F23 인용 문구 계약). The switch
// is read on every touch and every query; EX-FEED3 is Pref()'s keys.json
// fallback. Logs carry event names, Booleans and reason codes only (C7).
// 25.11.3 (iOS 16 DEB, variant kOwner; the legacy 25.11.3 port, device-checked): there is
// no performReplyActionWith:triggerSource: and no CommandTriggerSource, and the system
// cell's submenu handler has no reply block, so the swipe above is the only gesture and
// the release calls the room screen's own reply action instead: the
// ChattingTableViewControllerDelegate witness of BaseChattingViewController
// (feed_reply.owner.reply_witness, vtable +0x1f58 = feed_reply.owner.reply_action) with
// the cell's table in x0, the notice message in x1 and the OpenChattingViewController in
// x20 (Swift self). That action keeps every app check (message eligibility, walkie-talkie,
// input editable, mention view) and only selects the reply: it sets the screen's
// replyMessage (reply_source), sends beginReplyMode: to its input bar controller
// (reply_prepare, begin_reply_mode) and focuses the input. Nothing is sent or stored.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <ptrauth.h>
#include <array>
#include <string>
#include <vector>
#import "KTCV2Runtime.h"
#import "KTCV2QuoteCaption.h"
#import "../../runtime/abi/KTCV2SwiftCall.h"
#import "../feed-cell/FeedCell.h"
#include "../../core/feed_reply.hpp"

extern "C" void *KTCV2F23Source(const void *cell);
extern "C" void *KTCV2F23Owner(const void *cell);  // 25.11.3: +1 {owner, table, message} or nil

// 25.11.3 native Swift call through the C10 call bridge (runtime/abi SwiftCall,
// swift_call_borrowed_pair; abi.json feed_reply.call.owner_reply): the witness takes the
// table (x0, unused by the action), the ChatMessage? (x1, borrowed; the action retains and
// releases it itself) and the room screen as Swift self (x20, guaranteed); no result.
// x19-x28 are saved and restored by the action (stp/ldp pairs at entry and exit).

@interface KTCV2F23Swipe : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, weak) UIView *cell;
@property(nonatomic, weak) UIPanGestureRecognizer *gesture;
@property(nonatomic, weak) UIView *moved;
@property(nonatomic, copy) NSString *key;  // the notice the current swipe started on
@property(nonatomic) CGFloat offset;
@end

namespace {
using namespace ktcv2;
namespace fr = core::feed_reply;

bool active = false;
bool ownerReply = false;  // 25.11.3 variant kOwner (bridge armed), set once at install
unsigned replies = 0, reports = 0;
char swipeKey;
NSString *const kMotion = @"KTCV2F23Motion";
fr::CaptionCache &Captions() {  // main thread
    static auto *cache = new fr::CaptionCache(128);
    return *cache;
}

const char *SwitchKey() { return gen::kNodes[NodeIndex("F23")].prefKey; }
bool On() { return active && Pref(SwitchKey()); }

void Report(const char *event, bool ok, const char *why) {
    if (reports >= 16) return;
    ++reports;
    Log({{"f", "F23"}, {"ev", event}, {"ok", ok}, {"reason", why}});
}

NSDictionary *Source(UIView *cell) {
    return (__bridge_transfer NSDictionary *)KTCV2F23Source((__bridge const void *)cell);
}

NSString *KeyOf(NSDictionary *source) {
    const long long room = [source[@"roomID"] longLongValue], link = [source[@"linkID"] longLongValue],
                    log = [source[@"sourceID"] longLongValue];
    if (room <= 0 || link <= 0 || log <= 0) return nil;
    return [NSString stringWithFormat:@"%lld/%lld/%lld", room, link, log];
}

// The single join/leave sentence the row shows, searched over every visible view
// (Codex round 4 R11: a local hit no longer stops the walk; two hits, even identical
// ones, or a search cut short by depth or budget give no caption).
fr::CaptionSearch FindCaption(UIView *view, unsigned depth, unsigned *budget) {
    fr::CaptionSearch r;
    if (!feed_cell::Visible(view)) return r;
    if (depth > 8 || *budget == 0) { r.kind = fr::CaptionSearch::Incomplete; return r; }
    --*budget;
    // EX-FEED4: the row's text may carry the sentence and the app's guide lines below it.
    if (NSString *text = feed_cell::ShownText(view)) r = fr::CaptionSearch::Of(std::string(text.UTF8String ?: ""));
    for (UIView *child in view.subviews) {
        r.Add(FindCaption(child, depth + 1, budget));
        if (r.kind == fr::CaptionSearch::Incomplete) break;
    }
    return r;
}

// Diagnosis (C7: codes and counts only, at most 8 lines per outcome): why a row's
// sentence was or was not remembered for the caption registry (2026-12-01 VM: the
// query answered no_entry, no remembered key for the room).
void RememberLog(const char *how, bool ok, unsigned left, NSUInteger count) {
    static NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionary];
    NSString *k = @(how);
    if (seen[k].unsignedIntValue >= 8) return;
    seen[k] = @(seen[k].unsignedIntValue + 1);
    Log({{"f", "F23"}, {"ev", "remember"}, {"ok", ok}, {"reason", how}, {"budget", left}, {"count", (unsigned)count}});
}

void Remember(UIView *cell, NSString *key) {
    unsigned budget = 48;
    if (!key) { RememberLog("no_key", false, budget, Captions().Size()); return; }
    const fr::CaptionSearch found = FindCaption(cell, 0, &budget);
    // No single sentence on this re-read (none, several, or the search was cut short):
    // the earlier caption of this row is cleared, never kept (M5 Codex round 3, R11).
    const bool one = found.kind == fr::CaptionSearch::One;
    const bool stored = Captions().Update(std::string(key.UTF8String ?: ""),
                                          one ? std::optional<std::string>(found.text) : std::nullopt);
    RememberLog(stored ? "stored"
                : found.kind == fr::CaptionSearch::Many ? "ambiguous"
                : found.kind == fr::CaptionSearch::Incomplete ? "incomplete" : "no_sentence",
                stored, budget, Captions().Size());
}

// Quote caption registry provider (main thread). Each call logs (C7: codes and
// the remembered key count only) whether the exact key was known, a key of the
// same room with another link/source was (key_mismatch), or none (no_entry).
NSString *Caption(int64_t room, int64_t link, int64_t source) {
    static unsigned logs = 0;
    auto log = [](bool ok, const char *why) {
        if (logs >= 16) return;
        ++logs;
        Log({{"f", "F23"}, {"ev", "caption"}, {"ok", ok}, {"reason", why},
             {"count", (unsigned)Captions().Size()}});
    };
    if (!NSThread.isMainThread) return nil;
    if (!On()) { log(false, "off"); return nil; }
    const std::string *found = Captions().Get(
        [NSString stringWithFormat:@"%lld/%lld/%lld", (long long)room, (long long)link, (long long)source].UTF8String);
    NSString *caption = found ? [NSString stringWithUTF8String:found->c_str()] : nil;
    std::vector<std::array<int64_t, 3>> keys;
    for (const std::string &key : Captions().Keys()) {
        NSArray<NSString *> *parts = [@(key.c_str()) componentsSeparatedByString:@"/"];
        if (parts.count == 3) keys.push_back({parts[0].longLongValue, parts[1].longLongValue, parts[2].longLongValue});
    }
    log(caption.length > 0, caption.length ? "called" : fr::CaptionLookupReason(keys, room, link, source));
    return caption;
}

// 25.11.3: the witness branches through the class vtable slot +0x1f58 (abi.json
// feed_reply.call.owner_reply). The live slot of this class must be the verified
// reply action, else the call would go elsewhere (checked at install and per call).
constexpr size_t kReplyVtableSlot = 0x1f58;
bool ReplySlotMatches(Class cls) {
    if (!cls) return false;
    const void *slot = *reinterpret_cast<void *const *>(reinterpret_cast<const char *>((__bridge const void *)cls) + kReplyVtableSlot);
    return reinterpret_cast<uintptr_t>(ptrauth_strip(slot, ptrauth_key_function_pointer)) ==
           SiteAddress(gen::kSite_feed_reply_owner_reply_action);
}

// 25.11.3: the room screen's own reply action for the row as it is now. The screen must be
// the table's current delegate, the exact OpenChattingViewController, loaded and in the
// cell's window, and the snapshot's message the same object as the swiped row's.
const char *ReplyOwner(UIView *cell, NSDictionary *source) {
    id message = source[@"message"];
    if (!ownerReply || !message) return "handler";
    NSDictionary *chain = (__bridge_transfer NSDictionary *)KTCV2F23Owner((__bridge const void *)cell);
    id owner = chain[@"owner"], table = chain[@"table"];
    if (!owner || !table) return "owner";
    if (chain[@"message"] != message) return "row_changed";
    if (![owner isKindOfClass:UIViewController.class] || !((UIViewController *)owner).isViewLoaded ||
        ((UIViewController *)owner).view.window != cell.window)
        return "owner_window";
    if (!ReplySlotMatches(object_getClass(owner))) return "vtable";
    if (!abi::SwiftCallBorrowedPair(gen::kSite_feed_reply_owner_reply_witness, owner, table, message)) return "call";
    return nullptr;
}

const char *Reply(KTCV2F23Swipe *swipe, NSString *expected) {
    UIView *cell = swipe.cell;
    if (!cell.window || swipe.gesture.view != cell) return "window";
    NSDictionary *source = Source(cell);  // the row as it is now
    if (!source) return "source";
    if (![expected isEqualToString:KeyOf(source)]) return "row_changed";  // EX-FEED1
    Remember(cell, expected);
    if (ownerReply) return ReplyOwner(cell, source);  // 25.11.3 (variant kOwner)
    const Site &reply = gen::kSites[gen::kSite_feed_reply_feed_reply_ranges_06];
    const Site &trigger = gen::kSites[gen::kSite_feed_reply_feed_reply_ranges_07];
    Class handlerClass = objc_lookUpClass(reply.cls), triggerClass = objc_lookUpClass(trigger.cls);
    id handler = source[@"handler"], message = source[@"message"];
    if (!handlerClass || object_getClass(handler) != handlerClass || !message) return "handler";
    id via = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(triggerClass, sel_registerName(trigger.selector));
    if (!triggerClass || object_getClass(via) != triggerClass) return "trigger";
    @try {
        reinterpret_cast<void (*)(id, SEL, id, id)>(objc_msgSend)(handler, sel_registerName(reply.selector), message, via);
    } @catch (NSException *) {
        return "exception";
    }
    return nullptr;
}

void Restore(KTCV2F23Swipe *swipe, bool animated) {
    swipe.key = nil;
    UIView *view = swipe.moved;
    const CGFloat from = swipe.offset;
    swipe.offset = 0;
    if (!view) return;
    // Only our own keyed, additive presentation animation: native transforms,
    // frames and layout are never written.
    [view.layer removeAnimationForKey:kMotion];
    if (!animated || !view.window || from == 0) return;
    CABasicAnimation *back = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    back.additive = YES;
    back.fromValue = @(from);
    back.toValue = @0;
    back.duration = UIAccessibilityIsReduceMotionEnabled() ? 0.1 : 0.2;
    back.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [view.layer addAnimation:back forKey:kMotion];
}

void ClearCell(UIView *cell) {
    KTCV2F23Swipe *swipe = objc_getAssociatedObject(cell, &swipeKey);
    if (!swipe) return;
    Restore(swipe, false);
    if (UIPanGestureRecognizer *gesture = swipe.gesture) {
        gesture.delegate = nil;
        [cell removeGestureRecognizer:gesture];
    }
    objc_setAssociatedObject(cell, &swipeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void BindCell(UIView *cell) {
    ClearCell(cell);
    if (!On() || ![cell isKindOfClass:UITableViewCell.class]) return;
    NSDictionary *source = Source(cell);
    NSString *key = KeyOf(source);
    if (!key) {
        feed_cell::LogBind("F23", false, "source", feed_cell::LastStage());
        return;
    }
    feed_cell::LogBind("F23", true, nullptr, 0);
    Remember(cell, key);
    KTCV2F23Swipe *swipe = [KTCV2F23Swipe new];
    swipe.cell = cell;
    UIPanGestureRecognizer *gesture = [[UIPanGestureRecognizer alloc] initWithTarget:swipe action:@selector(panned:)];
    gesture.minimumNumberOfTouches = 1;
    gesture.maximumNumberOfTouches = 1;
    gesture.cancelsTouchesInView = NO;
    gesture.delaysTouchesBegan = NO;
    gesture.delaysTouchesEnded = NO;
    gesture.delegate = swipe;
    swipe.gesture = gesture;
    objc_setAssociatedObject(cell, &swipeKey, swipe, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [cell addGestureRecognizer:gesture];
}
}  // namespace

@implementation KTCV2F23Swipe
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    UIView *cell = self.cell;
    if (!On() || !cell.window || gesture.view != cell) return NO;
    // The screen's left edge stays with the system back gesture.
    return [touch locationInView:cell.window].x > 56 && CGRectContainsPoint(cell.bounds, [touch locationInView:cell]);
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    UIView *cell = self.cell;
    if (gesture != self.gesture || !cell.window || !NSThread.isMainThread || !On()) return NO;
    const CGPoint v = [self.gesture velocityInView:cell], t = [self.gesture translationInView:cell];
    const bool direction = fr::ShouldBegin(v.x, v.y, t.x, t.y);  // EX-FEED2
    const bool begin = direction && Source(cell) != nil;
    LogOnce(begin ? "F23.begin.1" : direction ? "F23.begin.source" : "F23.begin.direction",
            {{"f", "F23"}, {"ev", "begin"}, {"ok", begin}, {"reason", begin ? nullptr : direction ? "source" : "direction"}});
    return begin;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)first
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)second {
    return YES;
}
- (void)panned:(UIPanGestureRecognizer *)gesture {
    UIView *cell = self.cell;
    if (gesture != self.gesture || gesture.view != cell || !cell.window || !NSThread.isMainThread || !On()) {
        Restore(self, false);
        return;
    }
    const CGFloat x = [gesture translationInView:cell].x;
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            Restore(self, false);
            self.key = KeyOf(Source(cell));  // EX-FEED1: the row this swipe started on
            self.moved = [(UITableViewCell *)cell contentView];
            [[fallthrough]];
        case UIGestureRecognizerStateChanged: {
            UIView *view = self.moved;
            if (!self.key || !view) return;
            self.offset = fr::Offset(x);
            CABasicAnimation *motion = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
            motion.additive = YES;
            motion.fromValue = @(self.offset);
            motion.toValue = @(self.offset);
            motion.duration = 1;
            motion.fillMode = kCAFillModeBoth;
            motion.removedOnCompletion = NO;
            [view.layer addAnimation:motion forKey:kMotion];
            return;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            NSString *expected = self.key;
            const bool select = expected && gesture.state == UIGestureRecognizerStateEnded && fr::Selects(x);
            Restore(self, true);
            if (!select) return;
            const char *why = Reply(self, expected);
            if (!why && replies++ == 0) CountRun("F23");
            Report("reply", !why, why);
            return;
        }
        default:
            return;
    }
}
@end

namespace ktcv2 {
// The registry's query diagnosis line (KTCV2QuoteCaption.h), C7 codes only.
void QuoteCaptionQueryLog(bool ok, const char *why, unsigned count) {
    Log({{"f", "svc.quote_caption"}, {"ev", "query"}, {"ok", ok}, {"reason", why}, {"count", count}});
}
}  // namespace ktcv2

extern "C" ktcv2::InstallOutcome KTCV2Install_F23(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F23")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};  // C2
    }
    // Variants (optional sites): each group verifies wholly (Ready) or is wholly this
    // version's placeholder (Absent); a half-verified group stops F23 (CheckVariant).
    // kSwipe: 26.x handler entry and swipe trigger. kOwner: 25.11.3 room screen action.
    const uint16_t kSwipe[] = {gen::kSite_feed_reply_feed_reply_ranges_06, gen::kSite_feed_reply_feed_reply_ranges_07,
                               gen::kSite_feed_reply_feed_reply_ranges_00, gen::kSite_feed_reply_feed_reply_ranges_01};
    const uint16_t kOwner[] = {gen::kSite_feed_reply_owner_reply_witness, gen::kSite_feed_reply_owner_reply_action,
                               gen::kSite_feed_reply_owner_reply_prepare, gen::kSite_feed_reply_owner_reply_source,
                               gen::kSite_feed_reply_owner_begin_reply_mode};
    const char *variantWhy = nullptr;
    const VariantState swipe = CheckVariant(kSwipe, 4, &variantWhy);
    if (swipe == VariantState::Bad) return {false, variantWhy};
    const VariantState owner = CheckVariant(kOwner, 5, &variantWhy);
    if (owner == VariantState::Bad) return {false, variantWhy};
    if ((swipe == VariantState::Ready) == (owner == VariantState::Ready)) return {false, "reply_variant"};
    if (owner == VariantState::Ready) {
        // The fields the owner path reads (table.delegate, the owner's type name).
        for (uint16_t site : {gen::kSite_feed_profile_ranges_10, gen::kSite_feed_profile_fields_open_chatting_view_controller}) {
            const char *why = nullptr;
            if (!VerifySite(site, &why)) return {false, why};  // C2
        }
        // C10 call bridge: verifies the witness and its guards (abi.json feed_reply.call.owner_reply).
        const InstallOutcome armed = abi::ArmSwiftCall(gen::kSite_feed_reply_owner_reply_witness);
        if (!armed.ok) return armed;
        // The live vtable slot the witness uses must be the verified reply action (C10).
        if (!ReplySlotMatches(objc_lookUpClass("_TtC9KakaoTalk26OpenChattingViewController"))) return {false, "vtable"};
    }
    if (!feed_cell::Ready()) return {false, "feed_cell"};
    const InstallOutcome r = feed_cell::RegisterBinder({&ClearCell, &BindCell, nullptr});
    if (!r.ok) return r;
    if (!RegisterQuoteCaptionProvider(&Caption)) return {false, "caption_registry"};
    ownerReply = owner == VariantState::Ready;
    active = true;
    if (ownerReply) Log({{"f", "F23"}, {"ev", "variant"}, {"ok", true}, {"reason", "owner"}});  // 25.11.3 (C7)
    Log({{"f", "F23"}, {"ev", "install"}, {"ok", true}});
    return r;
}
