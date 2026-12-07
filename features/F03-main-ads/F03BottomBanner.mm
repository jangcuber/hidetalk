// F03 쇼핑 탭 하단 쿠폰 배너·말풍선 숨김 (SPEC F03 EX-AD4, 2026-12-02 전체 감사 #5).
// Glue only, ported from the legacy KTCBottomBannerAds : the app's own
// FullBottomBannerView and LightBottomBannerView are hidden and made untouchable after
// they join a superview, and any later setHidden:NO is kept hidden, while F03 is ON.
// F03 OFF gives the app's own hidden/touch values back at once (user defaults change).
// Optional part: its sites are F03 optional_sites, so a mismatch disables only this part.
#import "KTCV2Runtime.h"
#import <UIKit/UIKit.h>
#include <atomic>

namespace {
using namespace ktcv2;
using MoveFn = void (*)(id, SEL);
using HiddenFn = void (*)(id, SEL, BOOL);
MoveFn originalFullMove = nullptr, originalLightMove = nullptr;
HiddenFn originalFullHidden = nullptr, originalLightHidden = nullptr;
Class fullClass = Nil, lightClass = Nil;
std::atomic<bool> ready{false};  // all four overrides placed (else each only forwards)
// 2026-12-03 ad-hide review Low: the app's own values are kept on each view we hid, so F03
// OFF gives them back (before, the banner stayed hidden and untouchable until it was rebuilt).
NSHashTable<UIView *> *held;     // main thread: banners we hid (weak)
NSHashTable<UIView *> *seen;     // main thread: banners that joined a superview (weak), for OFF->ON
char kSaved;                     // NSNumber on a view we hid: bit0 app hidden, bit1 app touch

bool On() {
    static const char *key = gen::kNodes[NodeIndex("F03")].prefKey;
    return Pref(key);
}
bool Ours(id self, Class cls) { return ready.load(std::memory_order_acquire) && [self class] == cls; }
HiddenFn OriginalFor(UIView *view) { return [view class] == fullClass ? originalFullHidden : originalLightHidden; }

void Hide(UIView *view) {
    if (!objc_getAssociatedObject(view, &kSaved))
        objc_setAssociatedObject(view, &kSaved, @((view.hidden ? 1u : 0u) | (view.userInteractionEnabled ? 2u : 0u)),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.userInteractionEnabled = NO;
    if (!view.hidden) OriginalFor(view)(view, @selector(setHidden:), YES);
    [held addObject:view];
    LogOnce("F03.bottom_banner", {{"f", "F03"}, {"ev", "bottom_banner"}, {"ok", true}, {"reason", "hidden"}});
}

void GiveBack(UIView *view) {
    NSNumber *saved = objc_getAssociatedObject(view, &kSaved);
    [held removeObject:view];
    if (!saved) return;
    objc_setAssociatedObject(view, &kSaved, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.userInteractionEnabled = (saved.unsignedIntValue & 2u) != 0;
    OriginalFor(view)(view, @selector(setHidden:), (saved.unsignedIntValue & 1u) != 0);
    LogOnce("F03.bottom_banner.off", {{"f", "F03"}, {"ev", "bottom_banner"}, {"ok", false}, {"reason", "off"}});
}

void Moved(UIView *view) {
    [seen addObject:view];
    if (On()) Hide(view);
    else GiveBack(view);
}
void FullMove(id self, SEL cmd) {
    originalFullMove(self, cmd);
    if (Ours(self, fullClass)) Moved(self);
}
void LightMove(id self, SEL cmd) {
    originalLightMove(self, cmd);
    if (Ours(self, lightClass)) Moved(self);
}

// ON: the app's value is recorded for the give-back and the banner stays hidden.
// OFF: the app's value goes through, and a pending save is dropped (the app's call wins).
void SetHidden(UIView *view, SEL cmd, BOOL hidden, HiddenFn original) {
    NSNumber *saved = objc_getAssociatedObject(view, &kSaved);
    if (On()) {
        const unsigned touch = saved ? (saved.unsignedIntValue & 2u) : (view.userInteractionEnabled ? 2u : 0u);
        objc_setAssociatedObject(view, &kSaved, @(touch | (hidden ? 1u : 0u)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [held addObject:view];
        original(view, cmd, YES);
        view.userInteractionEnabled = NO;
        return;
    }
    if (saved) {
        objc_setAssociatedObject(view, &kSaved, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.userInteractionEnabled = (saved.unsignedIntValue & 2u) != 0;
        [held removeObject:view];
    }
    original(view, cmd, hidden);
}
void FullHidden(id self, SEL cmd, BOOL hidden) {
    if (!Ours(self, fullClass)) return originalFullHidden(self, cmd, hidden);
    SetHidden(self, cmd, hidden, originalFullHidden);
}
void LightHidden(id self, SEL cmd, BOOL hidden) {
    if (!Ours(self, lightClass)) return originalLightHidden(self, cmd, hidden);
    SetHidden(self, cmd, hidden, originalLightHidden);
}

// The switch is read on the posting thread and handled once per burst on the main thread
// (queue:nil, as F03OpenChatBanner: a mainQueue observer froze launch on a test device 12/03).
std::atomic<bool> switchPending{false};
void WatchSwitch() {
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *) {
        if (switchPending.exchange(true)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            switchPending.store(false);
            if (!On()) {
                for (UIView *view in held.allObjects) GiveBack(view);
                return;
            }
            for (UIView *view in seen.allObjects)
                if (view.superview && ![held containsObject:view]) Hide(view);
        });
    }];
}
}  // namespace

// ktcv2-hooks: f03_bottom_banner_full_did_move_to_superview, f03_bottom_banner_full_did_move_to_superview/setHidden:, f03_bottom_banner_light_init_frame/didMoveToSuperview, f03_bottom_banner_light_init_frame/setHidden:
ktcv2::InstallOutcome KTCV2F03InstallBottomBanner() {
    using namespace ktcv2;
    for (uint16_t site : {gen::kSite_f03_bottom_banner_full_did_move_to_superview, gen::kSite_f03_bottom_banner_light_init_frame}) {
        const char *why = nullptr;
        if (!VerifySite(site, &why)) return {false, why ? why : "site"};
    }
    // 25.11.3 (iOS 16): LightBottomBannerView has no pointInside:withEvent: of its own (Absent);
    // initWithFrame: still pins the class there. Present but not verified: this part stays off.
    const uint16_t lightHit[] = {gen::kSite_f03_bottom_banner_light_point_inside};
    const char *hitWhy = nullptr;
    if (CheckVariant(lightHit, 1, &hitWhy) == VariantState::Bad) return {false, hitWhy ? hitWhy : "site"};
    fullClass = objc_lookUpClass(gen::kSites[gen::kSite_f03_bottom_banner_full_did_move_to_superview].cls);
    lightClass = objc_lookUpClass(gen::kSites[gen::kSite_f03_bottom_banner_light_init_frame].cls);
    if (![fullClass isSubclassOfClass:UIView.class] || ![lightClass isSubclassOfClass:UIView.class]) return {false, "class"};
    held = [NSHashTable weakObjectsHashTable];
    seen = [NSHashTable weakObjectsHashTable];
    InstallOutcome r = HookObjC(gen::kSite_f03_bottom_banner_full_did_move_to_superview, reinterpret_cast<IMP>(&FullMove),
                                reinterpret_cast<IMP *>(&originalFullMove));
    if (!r.ok) return r;
    r = HookObjCInherited(gen::kSite_f03_bottom_banner_full_did_move_to_superview, "setHidden:", "v20@0:8B16",
                          reinterpret_cast<IMP>(&FullHidden), reinterpret_cast<IMP *>(&originalFullHidden));
    if (!r.ok) return r;
    r = HookObjCInherited(gen::kSite_f03_bottom_banner_light_init_frame, "didMoveToSuperview", "v16@0:8",
                          reinterpret_cast<IMP>(&LightMove), reinterpret_cast<IMP *>(&originalLightMove));
    if (!r.ok) return r;
    r = HookObjCInherited(gen::kSite_f03_bottom_banner_light_init_frame, "setHidden:", "v20@0:8B16",
                          reinterpret_cast<IMP>(&LightHidden), reinterpret_cast<IMP *>(&originalLightHidden));
    if (!r.ok) return r;
    WatchSwitch();
    ready.store(true, std::memory_order_release);
    return {true, nullptr};
}
