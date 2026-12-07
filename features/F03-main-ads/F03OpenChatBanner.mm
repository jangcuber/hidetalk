// F03 오픈채팅 방 위 "추천 상품 광고" 웹 배너 숨김 (SPEC F03 EX-AD10, 2026-12-03).
// Glue only. The app's own OpenChatWebBannerNoticeContainerView is the notice-area card that
// holds the OpenChat market web banner (its error view is OpenChatMarketWebTopBannerErrorView;
// 2026-12-03, a test open chat: its web views load openchat-market.kakao.com/gift-affiliate/banner).
// Plain notices use the parent class NoticeContainerView and are never touched.
//
// While F03 is ON, after the card's own layout and when it joins a superview:
//  - a web view in the card that has loaded any other page marks it as not the ad: it is
//    left (or given back) as the app set it (fail-open, Codex openchat-ad-merge #1). While no
//    page has loaded yet the card is hidden; a held card is checked again every 2 s (Poll);
//  - otherwise the card is hidden and untouchable, and a later setHidden:NO is kept hidden;
//  - its parent NoticeView (an arranged view of the room's top layer stack) is hidden too while
//    the card is that view's only visible child, so the stack folds it: hiding only the card
//    left a clear 362x121 pt NoticeView that swallowed long presses on the messages under it
//    (test device 12/03, Codex #2). The parent is checked again whenever it gains a subview, lays out
//    or the app shows it: as soon as anything else in it is visible it is given back at once
//    (Codex merge-4 High: a later real announcement must not stay hidden).
// F03 turned OFF (user defaults change) gives both views back at once (Codex merge-4 Medium);
// a card that turns out not to be the ad is given back at its next check. Given back = the
// app's own hidden/touch values; an app setHidden: on the card while OFF wins over our save.
// Optional part: two F03 optional_sites (the card's layoutSubviews, hooked; NoticeView's
// didMoveToSuperview, class anchor for three inherited overrides). A mismatch disables only
// this part.
#import "KTCV2Runtime.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <atomic>

namespace {
using namespace ktcv2;
using VoidFn = void (*)(id, SEL);
using HiddenFn = void (*)(id, SEL, BOOL);
using AddFn = void (*)(id, SEL, UIView *);
VoidFn originalLayout = nullptr, originalMove = nullptr, originalNoticeLayout = nullptr;
HiddenFn originalHidden = nullptr, originalNoticeHidden = nullptr;
AddFn originalNoticeAdd = nullptr;
Class bannerClass = Nil, noticeClass = Nil, webClass = Nil;
std::atomic<bool> ready{false};  // all overrides placed (else each only forwards)
NSHashTable<UIView *> *cards;     // main thread: cards we hid (weak)
NSHashTable<UIView *> *seen;      // main thread: every card that laid out or moved (weak), for OFF->ON
char kSaved;        // on a view we hid: NSNumber, bit0 app hidden, bit1 app touch, bit2 set
char kNoticeHeld;   // on the card: weak box of the NoticeView we hid with it
char kCardOf;       // on that NoticeView: weak box of the card

enum class Kind { Market, Unknown, Other };

// -class, not object_getClass: a KVO-observed card (NSKVONotifying_ subclass; the parent
// NoticeView already is one on a test device) is still the card (2026-12-03 ad-hide review Low).
bool Ours(id self) { return ready.load(std::memory_order_acquire) && [self class] == bannerClass; }
bool On() {
    static const char *key = gen::kNodes[NodeIndex("F03")].prefKey;
    return Pref(key);
}

UIView *Weak(id owner, const void *key) {
    NSPointerArray *box = objc_getAssociatedObject(owner, key);
    return box.count ? (__bridge UIView *)[box pointerAtIndex:0] : nil;
}
void SetWeak(id owner, const void *key, UIView *value) {
    NSPointerArray *box = nil;
    if (value) {
        box = [NSPointerArray weakObjectsPointerArray];
        [box addPointer:(__bridge void *)value];
    }
    objc_setAssociatedObject(owner, key, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// A web view the reader can see: not hidden, not transparent, not empty (the card itself is
// hidden by us, so only its descendants are judged). A blank page ("about:") shows nothing.
// Size is judged only while the card is laid out as the app placed it (post-0.9.15 review
// Medium, C3): once we fold its NoticeView, the stack can squeeze the card's web views to zero,
// and a late non-ad page would then never count. While folded (or the card itself is empty), a
// web view keeps the emptiness it had when last judged unfolded; one never judged unfolded
// is judged by its size now.
char kWasEmpty;  // on a web view: NSNumber, its emptiness at the last unfolded judgement
bool Showing(UIView *v) { return !v.hidden && v.alpha > 0.01; }
bool EmptyWebView(UIView *web, bool judgeSize) {
    if (judgeSize) {
        const bool empty = CGRectIsEmpty(web.bounds);
        objc_setAssociatedObject(web, &kWasEmpty, @(empty), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return empty;
    }
    NSNumber *was = objc_getAssociatedObject(web, &kWasEmpty);
    return was ? was.boolValue : CGRectIsEmpty(web.bounds);  // never judged unfolded: as it is now
}

// Market when every shown, loaded web view in the card shows the market banner page; Other when
// any shown web view has loaded something else; Unknown before any page has loaded. Hidden,
// transparent or empty web views and blank "about:" pages are not judged (2026-12-03 ad-hide
// review Low: the test device's card also holds a second, 466x678 web view; Mythos final Low: a blank page
// before the ad page made the card flash).
Kind KindOf(UIView *card) {
    Kind kind = Kind::Unknown;
    const bool judgeSize = !CGRectIsEmpty(card.bounds) && !Weak(card, &kNoticeHeld);
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:card];
    for (unsigned count = 0; queue.count && count < 96; ++count) {
        UIView *v = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (v != card && !Showing(v)) continue;  // nothing in a hidden subtree is on screen
        if ([v isKindOfClass:webClass]) {
            if (EmptyWebView(v, judgeSize)) continue;
            NSURL *url = ((NSURL * (*)(id, SEL)) objc_msgSend)(v, @selector(URL));
            if (url && ![url.scheme.lowercaseString isEqualToString:@"about"]) {
                const bool market = [url.host isEqualToString:@"openchat-market.kakao.com"] &&
                                    [url.path hasPrefix:@"/gift-affiliate/"];
                if (!market) return Kind::Other;
                kind = Kind::Market;
            }
            continue;  // a web view's own subviews are WebKit's
        }
        [queue addObjectsFromArray:v.subviews];
    }
    return kind;
}

void Save(UIView *view) {
    if (objc_getAssociatedObject(view, &kSaved)) return;
    const unsigned saved = (view.hidden ? 1u : 0u) | (view.userInteractionEnabled ? 2u : 0u) | 4u;
    objc_setAssociatedObject(view, &kSaved, @(saved), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void GiveBack(UIView *view, HiddenFn setHidden) {
    NSNumber *saved = objc_getAssociatedObject(view, &kSaved);
    if (!saved) return;
    objc_setAssociatedObject(view, &kSaved, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const unsigned v = saved.unsignedIntValue;
    view.userInteractionEnabled = (v & 2u) != 0;
    setHidden(view, @selector(setHidden:), (v & 1u) != 0);
}

void ReleaseNotice(UIView *card) {
    UIView *notice = Weak(card, &kNoticeHeld);
    SetWeak(card, &kNoticeHeld, nil);
    if (!notice) return;
    if (Weak(notice, &kCardOf) == card) SetWeak(notice, &kCardOf, nil);
    GiveBack(notice, originalNoticeHidden);
}

bool OnlyVisibleChild(UIView *notice, UIView *card) {
    if (card.superview != notice) return false;
    for (UIView *other in notice.subviews)
        if (other != card && !other.hidden && other.alpha > 0.01) return false;
    return true;
}

// The card's parent NoticeView is folded only while the card is its only visible child.
void HideNotice(UIView *card) {
    UIView *notice = card.superview;
    if (![notice isKindOfClass:noticeClass] || !OnlyVisibleChild(notice, card)) return ReleaseNotice(card);
    if (Weak(card, &kNoticeHeld) != notice) {
        ReleaseNotice(card);
        SetWeak(card, &kNoticeHeld, notice);
        SetWeak(notice, &kCardOf, card);
    }
    Save(notice);
    notice.userInteractionEnabled = NO;
    if (!notice.hidden) originalNoticeHidden(notice, @selector(setHidden:), YES);
}

void Restore(UIView *card, const char *why) {
    const bool had = objc_getAssociatedObject(card, &kSaved) != nil || Weak(card, &kNoticeHeld) != nil;
    GiveBack(card, originalHidden);
    ReleaseNotice(card);
    [cards removeObject:card];
    if (had) LogOnce(why, {{"f", "F03"}, {"ev", "openchat_banner"}, {"ok", false}, {"reason", why}});
}

void Apply(UIView *card);

// While we hold a card, look again every 2 s (Mythos rc3 review, two Mediums): a web page
// that names a non-ad URL late (after any fixed delay) brings the card back, and a real notice
// that appears in the folded NoticeView by an unhide or fade-in of a view already there (no
// didAddSubview:/layout of the parent) gives the NoticeView back. One poll per card; it ends
// when the card is gone or no longer held (given back), and the card's next layout or move
// starts it again. Off-window cards are skipped (cheap: a few subviews and web view URLs).
char kPolling;
void Poll(UIView *card) {
    if (objc_getAssociatedObject(card, &kPolling)) return;
    objc_setAssociatedObject(card, &kPolling, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *weakCard = card;
    __block void (^tick)(void);
    void (^step)(void) = ^{
        UIView *c = weakCard;
        if (!c) { tick = nil; return; }
        if (![cards containsObject:c]) {
            objc_setAssociatedObject(c, &kPolling, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            tick = nil;  // break the block's self reference
            return;
        }
        if (c.window) Apply(c);
        if (![cards containsObject:c]) {
            objc_setAssociatedObject(c, &kPolling, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            tick = nil;
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), tick);
    };
    tick = step;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), tick);
}

void Hide(UIView *card, Kind kind) {
    Save(card);
    card.userInteractionEnabled = NO;
    if (!card.hidden) originalHidden(card, @selector(setHidden:), YES);
    HideNotice(card);
    [cards addObject:card];
    (void)kind;
    Poll(card);
    LogOnce("F03.openchat_banner", {{"f", "F03"}, {"ev", "openchat_banner"}, {"ok", true}, {"reason", "hidden"}});
}

void Apply(UIView *card) {
    if (!Ours(card)) return;
    [seen addObject:card];
    if (!On()) return Restore(card, "off");
    const Kind kind = KindOf(card);
    if (kind == Kind::Other) return Restore(card, "not_market");
    Hide(card, kind);
}

// ---- card overrides ----
void Layout(id self, SEL cmd) {
    originalLayout(self, cmd);
    Apply(self);
}
void Move(id self, SEL cmd) {
    originalMove(self, cmd);
    if (!Ours(self)) return;
    UIView *held = Weak(self, &kNoticeHeld);
    if (held && held != ((UIView *)self).superview) ReleaseNotice(self);  // moved out of that notice view
    Apply(self);
}
void Hidden(id self, SEL cmd, BOOL hidden) {
    if (Ours(self) && On() && KindOf(self) != Kind::Other) {
        // the app's own later value is what GiveBack restores
        NSNumber *saved = objc_getAssociatedObject(self, &kSaved);
        const unsigned touch = saved ? (saved.unsignedIntValue & 2u) : (((UIView *)self).userInteractionEnabled ? 2u : 0u);
        objc_setAssociatedObject(self, &kSaved, @(touch | (hidden ? 1u : 0u) | 4u), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        originalHidden(self, cmd, YES);
        ((UIView *)self).userInteractionEnabled = NO;
        return;
    }
    if (Ours(self)) {
        // OFF (or not the ad): the app's own call wins over a pending save, and the parent is
        // given back now, not at the next callback (Codex re-check Low, merge-4 Medium).
        if (NSNumber *saved = objc_getAssociatedObject(self, &kSaved)) {
            objc_setAssociatedObject(self, &kSaved, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ((UIView *)self).userInteractionEnabled = (saved.unsignedIntValue & 2u) != 0;
        }
        ReleaseNotice(self);
        [cards removeObject:self];
    }
    originalHidden(self, cmd, hidden);
}

// ---- NoticeView overrides (inherited, act only on a notice view we hold) ----
void NoticeCheck(UIView *notice) {
    UIView *card = Weak(notice, &kCardOf);
    if (card && (!On() || !OnlyVisibleChild(notice, card))) ReleaseNotice(card);
}
void NoticeAdd(id self, SEL cmd, UIView *child) {
    originalNoticeAdd(self, cmd, child);
    NoticeCheck(self);
}
void NoticeLayout(id self, SEL cmd) {
    originalNoticeLayout(self, cmd);
    NoticeCheck(self);
}
void NoticeHidden(id self, SEL cmd, BOOL hidden) {
    UIView *card = Weak(self, &kCardOf);
    if (card && !hidden && On() && OnlyVisibleChild(self, card)) {
        // the app shows the notice area for the ad card alone: record its value, stay folded
        NSNumber *saved = objc_getAssociatedObject(self, &kSaved);
        const unsigned touch = saved ? (saved.unsignedIntValue & 2u) : 2u;
        objc_setAssociatedObject(self, &kSaved, @(touch | 4u), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (card) {  // anything else: the app's call wins and we let go of this notice view
        NSNumber *saved = objc_getAssociatedObject(self, &kSaved);
        objc_setAssociatedObject(self, &kSaved, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (saved) ((UIView *)self).userInteractionEnabled = (saved.unsignedIntValue & 2u) != 0;
        SetWeak(self, &kCardOf, nil);
        SetWeak(card, &kNoticeHeld, nil);
    }
    originalNoticeHidden(self, cmd, hidden);
}

// queue:nil runs the block on the posting thread and only hops to main asynchronously. With
// queue:mainQueue a background defaults write waits for the main thread, and the app hung at
// launch when its main thread was waiting for that writer (test device 12/03, first build of this fix).
std::atomic<bool> switchPending{false};
void WatchSwitch() {
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *) {
        if (switchPending.exchange(true)) return;  // one main-thread check per burst
        dispatch_async(dispatch_get_main_queue(), ^{
            switchPending.store(false);
            if (!On()) {
                for (UIView *card in cards.allObjects) Restore(card, "off");
                return;
            }
            // Turned ON while a card is on screen: hide it now, not at its next layout
            // (2026-12-03 ad-hide review Low). Cards held already are checked by their poll.
            for (UIView *card in seen.allObjects)
                if (card.window && ![cards containsObject:card]) Apply(card);
        });
    }];
}
}  // namespace

// ktcv2-hooks: f03_openchat_banner_layout, f03_openchat_banner_layout/didMoveToSuperview, f03_openchat_banner_layout/setHidden:, f03_openchat_banner_notice_view/didAddSubview:, f03_openchat_banner_notice_view/layoutSubviews, f03_openchat_banner_notice_view/setHidden:
ktcv2::InstallOutcome KTCV2F03InstallOpenChatBanner() {
    using namespace ktcv2;
    for (uint16_t site : {gen::kSite_f03_openchat_banner_layout, gen::kSite_f03_openchat_banner_notice_view}) {
        const char *why = nullptr;
        if (!VerifySite(site, &why)) return {false, why ? why : "site"};
    }
    bannerClass = objc_lookUpClass(gen::kSites[gen::kSite_f03_openchat_banner_layout].cls);
    noticeClass = objc_lookUpClass(gen::kSites[gen::kSite_f03_openchat_banner_notice_view].cls);
    webClass = objc_lookUpClass("WKWebView");
    if (![bannerClass isSubclassOfClass:UIView.class] || ![noticeClass isSubclassOfClass:UIView.class]) return {false, "class"};
    if (![webClass instancesRespondToSelector:@selector(URL)]) return {false, "web_class"};
    cards = [NSHashTable weakObjectsHashTable];
    seen = [NSHashTable weakObjectsHashTable];
    const uint16_t card = gen::kSite_f03_openchat_banner_layout, notice = gen::kSite_f03_openchat_banner_notice_view;
    InstallOutcome r = HookObjC(card, reinterpret_cast<IMP>(&Layout), reinterpret_cast<IMP *>(&originalLayout));
    if (r.ok) r = HookObjCInherited(card, "didMoveToSuperview", "v16@0:8", reinterpret_cast<IMP>(&Move),
                                    reinterpret_cast<IMP *>(&originalMove));
    if (r.ok) r = HookObjCInherited(card, "setHidden:", "v20@0:8B16", reinterpret_cast<IMP>(&Hidden),
                                    reinterpret_cast<IMP *>(&originalHidden));
    if (r.ok) r = HookObjCInherited(notice, "didAddSubview:", "v24@0:8@16", reinterpret_cast<IMP>(&NoticeAdd),
                                    reinterpret_cast<IMP *>(&originalNoticeAdd));
    if (r.ok) r = HookObjCInherited(notice, "layoutSubviews", "v16@0:8", reinterpret_cast<IMP>(&NoticeLayout),
                                    reinterpret_cast<IMP *>(&originalNoticeLayout));
    if (r.ok) r = HookObjCInherited(notice, "setHidden:", "v20@0:8B16", reinterpret_cast<IMP>(&NoticeHidden),
                                    reinterpret_cast<IMP *>(&originalNoticeHidden));
    if (!r.ok) return r;
    WatchSwitch();
    ready.store(true, std::memory_order_release);
    return {true, nullptr};
}
