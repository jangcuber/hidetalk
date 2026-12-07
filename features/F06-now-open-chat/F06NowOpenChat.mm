// F06 지금 탭 숏폼·브랜드 숨김 (SPEC F06, EX-NOW1, C3).
// Glue only: header views -> core::ChipState, plan from core::PlanNowHeader.
// Open Chat is selected the app's own way (the chip's accessibilityActivate,
// which sends its touch-up action); other chips are only hidden, never removed.
// 25.11.3 (iOS 16): the header (same class) holds two TalkDesignSystemUIKit.ChipTab
// controls in its fields shortFormTabChip / openChatTabChip, no renderables, no brand chip
// and no own didMoveToWindow. That variant (k25113, optional_sites; placeholders on 26.x)
// reads the chips by ivar name, the selection from -[ChipTab isSelected], selects Open Chat
// by the chip's own touch-up action, and adds didMoveToWindow to the header class
// (HookObjCInherited, anchor now_tab.header.hit_test). The tab entry is svc.tabbar_touch's
// delegate path. 26.x (k26) runs exactly as before.
#import "KTCV2Runtime.h"
#include <atomic>
#import <UIKit/UIKit.h>
#import "../tabbar/TabBarTouch.h"
#include "../../core/now_chips.hpp"

namespace {
using AppearFn = void (*)(id, SEL, BOOL);
using VoidFn = void (*)(id, SEL);
AppearFn originalWillAppear = nullptr;
AppearFn originalDidAppear = nullptr;
VoidFn originalDidMove = nullptr;

Class containerClass = Nil, headerClass = Nil, openChipClass = Nil, shortChipClass = Nil, brandChipClass = Nil;
char pendingKey, rememberedKey, headerKey;

constexpr uint16_t kGuards[] = {
    ktcv2::gen::kSite_now_tab_container_will_appear_body,
    ktcv2::gen::kSite_now_tab_container_did_appear_body,
    ktcv2::gen::kSite_now_tab_container_view_will_appear,
    ktcv2::gen::kSite_now_tab_container_view_did_appear,
};
// Version variants (optional_sites): exactly one is this version's, the other placeholders.
constexpr uint16_t k26[] = {
    ktcv2::gen::kSite_now_tab_header_chip_build,
    ktcv2::gen::kSite_now_tab_header_did_move_to_window_body,
    ktcv2::gen::kSite_now_tab_open_chip_activate_body,
    ktcv2::gen::kSite_now_tab_open_chip_accessibility_activate,
    ktcv2::gen::kSite_now_tab_header_did_move_to_window,
    ktcv2::gen::kSite_tabbar_main_touch_up_inside,
};
constexpr uint16_t k25113[] = {
    ktcv2::gen::kSite_now_tab_header_hit_test,
    ktcv2::gen::kSite_now_tab_header_chips_init,
    ktcv2::gen::kSite_now_tab_header_open_chat_action,
    ktcv2::gen::kSite_now_tab_header_chip_action_send,
    ktcv2::gen::kSite_now_tab_header_fields,
    ktcv2::gen::kSite_now_tab_chip_tab_is_selected,
    ktcv2::gen::kSite_tabbar_main_should_select,
    ktcv2::gen::kSite_tabbar_main_should_select_body,
};
// 25.11.3 header: set once at install (k25113 Ready), read on the main thread only.
bool v25113 = false;
Class chipTabClass = Nil;
Ivar openIvar = nullptr, shortIvar = nullptr;

// Published after the last hook (review item 12): a partial install acts OFF and
// every placed replacement only forwards.
std::atomic<bool> active{false};

bool Enabled() {
    static const char *key = ktcv2::gen::kNodes[ktcv2::NodeIndex("F06")].prefKey;
    return active.load(std::memory_order_acquire) && ktcv2::Pref(key);
}

UIView *VisibleOfClass(UIView *view, Class expected, unsigned depth) {
    if (!view || view.hidden || depth == 0) return nil;
    if (object_getClass(view) == expected) return view;
    for (UIView *child in view.subviews)
        if (UIView *match = VisibleOfClass(child, expected, depth - 1)) return match;
    return nil;
}

// 25.11.3: the header's ChipTab field `ivar` when it is a chip inside the header (and
// visible, when asked: the Open Chat chip; the short-form chip may be hidden by us).
UIView *FieldChip(UIView *header, Ivar ivar, bool visible) {
    id value = object_getIvar(header, ivar);
    if (object_getClass(value) != chipTabClass) return nil;
    UIView *chip = value;
    return (!visible || !chip.hidden) && [chip isDescendantOfView:header] ? chip : nil;
}

// The verified Open Chat renderable, only when it sits in the header's stack.
UIView *OpenChip(UIView *header) {
    if (object_getClass(header) != headerClass) return nil;
    if (v25113) return FieldChip(header, openIvar, true);
    UIView *open = VisibleOfClass(header, openChipClass, 8);
    UIStackView *stack = [open.superview isKindOfClass:UIStackView.class] ? (UIStackView *)open.superview : nil;
    return [stack.arrangedSubviews containsObject:open] ? open : nil;
}

// The header's chips Apply plans over: 26.x the Open Chat renderable's stack, 25.11.3 the
// two ChipTab fields (short form first, as the app's init orders them).
NSArray<UIView *> *ChipsOf(UIView *header, UIView *open) {
    if (!open) return @[];
    if (!v25113) return [(UIStackView *)open.superview arrangedSubviews];
    UIView *shortChip = FieldChip(header, shortIvar, false);
    return shortChip && shortChip != open ? @[shortChip, open] : @[open];
}

bool OpenSelected(UIView *open) {
    if (v25113) return [open isKindOfClass:UIControl.class] && ((UIControl *)open).selected;
    return (open.accessibilityTraits & UIAccessibilityTraitSelected) != 0;
}

ktcv2::core::ChipKind KindOf(UIView *chip, UIView *header) {
    if (v25113) {
        if (chip == object_getIvar(header, openIvar)) return ktcv2::core::ChipKind::OpenChat;
        if (chip == object_getIvar(header, shortIvar)) return ktcv2::core::ChipKind::ShortForm;
        return ktcv2::core::ChipKind::Other;
    }
    Class type = object_getClass(chip);
    if (type == openChipClass) return ktcv2::core::ChipKind::OpenChat;
    if (type == shortChipClass) return ktcv2::core::ChipKind::ShortForm;
    if (type == brandChipClass) return ktcv2::core::ChipKind::Brand;
    return ktcv2::core::ChipKind::Other;
}

void Apply(UIView *header);

void Activate(UIView *header, UIView *open) {
    objc_setAssociatedObject(header, &pendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BOOL handled = NO;
    if (v25113) {
        // The chip's own touch-up action (chips_init: TalkUI actionHandle -> addTarget), as a tap.
        [(UIControl *)open sendActionsForControlEvents:UIControlEventTouchUpInside];
        handled = YES;
    } else {
        handled = [open accessibilityActivate];
    }
    ktcv2::Log({{"f", "F06"}, {"ev", "select_open_chat"}, {"ok", static_cast<bool>(handled)}});
    __weak UIView *weakHeader = header;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        UIView *strong = weakHeader;
        if (!strong) return;
        objc_setAssociatedObject(strong, &pendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (strong.window && OpenSelected(OpenChip(strong))) Apply(strong);
    });
}

// Main thread only. Codex round 4 R16: counts F06's own chip assignments in progress
// (nested-safe); only those, never the app callbacks Apply triggers, bypass the brand
// setter's plan.
unsigned ownWrites = 0;
void SetHiddenOwn(UIView *chip, BOOL hidden) {
    ++ownWrites;
    chip.hidden = hidden;
    --ownWrites;
}

void Apply(UIView *header) {
    if (!header) return;
    UIView *open = OpenChip(header);
    ktcv2::core::HeaderState state;
    state.enabled = Enabled();
    state.openChatFound = open != nil;
    state.openChatSelected = open && OpenSelected(open);
    state.inWindow = header.window != nil;
    state.activationPending = objc_getAssociatedObject(header, &pendingKey) != nil;
    NSArray<UIView *> *arranged = ChipsOf(header, open);
    std::vector<ktcv2::core::ChipState> chips;
    for (UIView *chip in arranged) {
        NSNumber *remembered = objc_getAssociatedObject(chip, &rememberedKey);
        ktcv2::core::ChipState c;
        c.kind = KindOf(chip, header);
        c.hidden = chip.hidden;
        c.remembered = remembered != nil;
        c.rememberedHidden = remembered.boolValue;
        chips.push_back(c);
    }
    const ktcv2::core::NowPlan plan = ktcv2::core::PlanNowHeader(state, chips);
    if (plan.activateOpenChat) return Activate(header, open);
    for (size_t i : plan.hide) {
        UIView *chip = arranged[i];
        objc_setAssociatedObject(chip, &rememberedKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SetHiddenOwn(chip, YES);
    }
    for (size_t i : plan.restore) {
        UIView *chip = arranged[i];
        SetHiddenOwn(chip, chips[i].rememberedHidden);
        objc_setAssociatedObject(chip, &rememberedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!plan.hide.empty()) {
        ktcv2::CountRun("F06");
        ktcv2::Log({{"f", "F06"}, {"ev", "hide_chips"}, {"count", static_cast<unsigned>(plan.hide.size())}});
    }
}

// The header found last time on this controller (weak), reused while it is still a visible
// header inside that controller's view; otherwise one tree search (2026-12-03 ad-hide review:
// will/didAppear searched the whole Now screen, list cells included, twice per appearance).
UIView *HeaderIn(UIViewController *controller) {
    UIView *root = controller.viewIfLoaded;
    if (!root) return nil;
    NSPointerArray *box = objc_getAssociatedObject(controller, &headerKey);
    UIView *cached = box.count ? (__bridge UIView *)[box pointerAtIndex:0] : nil;
    if (cached && object_getClass(cached) == headerClass && !cached.hidden && [cached isDescendantOfView:root]) {
        bool shown = true;
        for (UIView *v = cached.superview; v && v != root; v = v.superview)
            if (v.hidden) { shown = false; break; }
        if (shown) return cached;
    }
    UIView *found = VisibleOfClass(root, headerClass, 16);
    NSPointerArray *next = nil;
    if (found) {
        next = [NSPointerArray weakObjectsPointerArray];
        [next addPointer:(__bridge void *)found];
    }
    objc_setAssociatedObject(controller, &headerKey, next, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return found;
}

// ---- EX-NOW2 (2026-12-01): a brand chip the app shows again after its ad loads ----
// Two overrides added to TalkAppBase.BrandChipRenderable only (HookObjCInherited: the
// class does not implement them; UIView's are inherited). Optional: without the anchor
// site the rest of F06 works as before.
using SetHiddenFn = void (*)(id, SEL, BOOL);
using MoveFn = void (*)(id, SEL);
SetHiddenFn originalBrandSetHidden = nullptr;
MoveFn originalBrandMove = nullptr;
std::atomic<unsigned> rehideLogs{0};
// R14: the pair is used only once both overrides are in place; until then (or after a
// failed second install) each placed override only forwards.
std::atomic<bool> brandReady{false};

UIView *HeaderOf(UIView *chip) {
    UIView *v = chip.superview;
    for (unsigned depth = 0; v && depth < 6; ++depth, v = v.superview)
        if (object_getClass(v) == headerClass) return v;
    return nil;
}

// One body for the brand chip (EX-NOW2) and the short-form chip (EX-NOW3): a visible value the
// app sets on such a chip in the verified, Open Chat-selected header stays hidden while F06 is ON.
void ChipSetHidden(id self, SEL selector, BOOL hidden, Class expected, SetHiddenFn original, bool ready) {
    UIView *chip = self;
    // R16: the thread first, then main-thread state.
    if (!NSThread.isMainThread || !ready || ownWrites > 0 || object_getClass(chip) != expected)
        return original(self, selector, hidden);
    UIView *header = HeaderOf(chip);
    UIView *open = header ? OpenChip(header) : nil;
    // R15: the same membership the header pass restores by (the stack's arranged views).
    const bool inHeader = open && [[(UIStackView *)open.superview arrangedSubviews] containsObject:chip];
    const bool selected = open && (open.accessibilityTraits & UIAccessibilityTraitSelected);
    const ktcv2::core::BrandSet plan = ktcv2::core::PlanBrandSetHidden(Enabled(), inHeader, selected, hidden);
    if (plan.remember)
        objc_setAssociatedObject(chip, &rememberedKey, @(plan.rememberValue), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    else if (plan.forget && objc_getAssociatedObject(chip, &rememberedKey))
        objc_setAssociatedObject(chip, &rememberedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // R15
    original(self, selector, plan.value);
    if (plan.rehide && rehideLogs.fetch_add(1, std::memory_order_relaxed) < 8)
        ktcv2::Log({{"f", "F06"}, {"ev", expected == brandChipClass ? "brand_rehide" : "short_rehide"}, {"ok", true}});
}

void BrandSetHidden(id self, SEL selector, BOOL hidden) {
    ChipSetHidden(self, selector, hidden, brandChipClass, originalBrandSetHidden,
                  brandReady.load(std::memory_order_acquire));
}

// EX-NOW3 (2026-12-03 ad-hide review): the short-form chip gets the same setHidden: override
// (HookObjCInherited on that class only, anchor now_tab.short_chip.intrinsic_content_size).
SetHiddenFn originalShortSetHidden = nullptr;
std::atomic<bool> shortReady{false};
void ShortSetHidden(id self, SEL selector, BOOL hidden) {
    ChipSetHidden(self, selector, hidden, shortChipClass, originalShortSetHidden,
                  shortReady.load(std::memory_order_acquire));
}

void BrandDidMoveToWindow(id self, SEL selector) {
    originalBrandMove(self, selector);
    UIView *chip = self;
    if (!brandReady.load(std::memory_order_acquire) || !Enabled() || !chip.window || object_getClass(chip) != brandChipClass) return;
    // A brand chip added after the header was handled: run the header plan again.
    __weak UIView *weakHeader = HeaderOf(chip);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *strong = weakHeader;
        if (strong.window) Apply(strong);
    });
}

// Fail-closed: the anchor (the class's own @objc intrinsicContentSize, SHA-pinned) must
// verify and both inherited methods must have UIView's exact type encodings.
const char *InstallBrandRehide() {
    // Installed through a variable (tests/sites check_hook_installers):
    // ktcv2-hooks: now_tab_brand_chip_intrinsic_content_size/setHidden:, now_tab_brand_chip_intrinsic_content_size/didMoveToWindow
    const uint16_t anchor = ktcv2::gen::kSite_now_tab_brand_chip_intrinsic_content_size;
    const char *why = nullptr;
    if (!ktcv2::VerifySite(anchor, &why)) return why ? why : "brand_anchor";
    if (objc_lookUpClass(ktcv2::gen::kSites[anchor].cls) != brandChipClass) return "brand_class";
    ktcv2::InstallOutcome r = ktcv2::HookObjCInherited(anchor, "setHidden:", "v20@0:8B16",
                                                       reinterpret_cast<IMP>(&BrandSetHidden),
                                                       reinterpret_cast<IMP *>(&originalBrandSetHidden));
    if (!r.ok) return r.reason ? r.reason : "brand_set_hidden";
    r = ktcv2::HookObjCInherited(anchor, "didMoveToWindow", "v16@0:8", reinterpret_cast<IMP>(&BrandDidMoveToWindow),
                                 reinterpret_cast<IMP *>(&originalBrandMove));
    if (!r.ok) return r.reason ? r.reason : "brand_move";  // setHidden: stays a pure forward (R14)
    brandReady.store(true, std::memory_order_release);
    return nullptr;
}

const char *InstallShortRehide() {
    // Installed through a variable (tests/sites check_hook_installers):
    // ktcv2-hooks: now_tab_short_chip_intrinsic_content_size/setHidden:
    const uint16_t anchor = ktcv2::gen::kSite_now_tab_short_chip_intrinsic_content_size;
    const char *why = nullptr;
    if (!ktcv2::VerifySite(anchor, &why)) return why ? why : "short_anchor";
    if (objc_lookUpClass(ktcv2::gen::kSites[anchor].cls) != shortChipClass) return "short_class";
    const ktcv2::InstallOutcome r = ktcv2::HookObjCInherited(anchor, "setHidden:", "v20@0:8B16",
                                                             reinterpret_cast<IMP>(&ShortSetHidden),
                                                             reinterpret_cast<IMP *>(&originalShortSetHidden));
    if (!r.ok) return r.reason ? r.reason : "short_set_hidden";
    shortReady.store(true, std::memory_order_release);
    return nullptr;
}

void WillAppear(id self, SEL selector, BOOL animated) {
    originalWillAppear(self, selector, animated);
    Apply(HeaderIn(self));
}

void DidAppear(id self, SEL selector, BOOL animated) {
    originalDidAppear(self, selector, animated);
    Apply(HeaderIn(self));
}

void DidMoveToWindow(id self, SEL selector) {
    originalDidMove(self, selector);
    UIView *header = self;
    if (!Enabled() || !header.window) return;
    __weak UIView *weakHeader = header;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *strong = weakHeader;
        if (strong.window) Apply(strong);
    });
}

UITabBarController *TabsFor(UIControl *button) {
    if (UITabBarController *tabs = ktcv2::tabbar::DelegateTabs(button)) return tabs;  // 25.11.3 entry
    for (UIResponder *r = button; r; r = r.nextResponder)
        if ([r isKindOfClass:UITabBarController.class]) return (UITabBarController *)r;
    NSMutableArray<UIViewController *> *queue = [NSMutableArray array];
    if (UIViewController *root = button.window.rootViewController) [queue addObject:root];
    for (unsigned seen = 0; queue.count && seen < 64; ++seen) {
        UIViewController *c = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([c isKindOfClass:UITabBarController.class] && c.isViewLoaded && [button isDescendantOfView:c.view])
            return (UITabBarController *)c;
        [queue addObjectsFromArray:c.childViewControllers];
    }
    return nil;
}

// EX-NOW1: the native reselection would cycle to the next chip.
// svc.tabbar_touch handler: true when the Now-tab reselection is kept on Open Chat.
bool TouchUpInside(UIControl *control) {
    if (Enabled()) {
        const bool nowButton = [ktcv2::tabbar::IdentifierOf(control) isEqualToString:@"com.kakao.tabbaritem.now"];
        UIViewController *selected = nowButton ? TabsFor(control).selectedViewController : nil;
        UIViewController *top = [selected isKindOfClass:UINavigationController.class]
            ? [(UINavigationController *)selected topViewController] : selected;
        const bool shown = top && object_getClass(top) == containerClass;
        // C3 (2026-12-03 ad-hide review): an unrecognised header keeps the app's own reselection.
        UIView *header = shown ? HeaderIn(top) : nil;
        const bool known = header && OpenChip(header) != nil;
        if (ktcv2::core::DecideNowTouch(true, nowButton, shown, known) == ktcv2::core::NowTouch::KeepOpenChat) {
            // Swallowing the touch-up also drops the app's selection feedback; give it back once.
            UISelectionFeedbackGenerator *feedback = [UISelectionFeedbackGenerator new];
            [feedback selectionChanged];
            Apply(header);
            ktcv2::CountRun("F06");
            ktcv2::LogOnce("F06.reselect", {{"f", "F06"}, {"ev", "keep_open_chat"}, {"entry", "reselect"}});
            return true;
        }
    }
    return false;
}

// 25.11.3: the header class (anchor hit_test row), its two ChipTab fields by name (pinned by
// now_tab.header.fields) and the ChipTab class (is_selected row), a UIControl.
bool ResolveClasses25113() {
    containerClass = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_now_tab_container_view_will_appear].cls);
    headerClass = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_now_tab_header_hit_test].cls);
    chipTabClass = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_now_tab_chip_tab_is_selected].cls);
    openIvar = headerClass ? class_getInstanceVariable(headerClass, "openChatTabChip") : nullptr;
    shortIvar = headerClass ? class_getInstanceVariable(headerClass, "shortFormTabChip") : nullptr;
    return openIvar && shortIvar && [headerClass isSubclassOfClass:UIView.class] &&
           [chipTabClass isSubclassOfClass:UIControl.class] && [containerClass isSubclassOfClass:UIViewController.class];
}

bool ResolveClasses() {
    containerClass = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_now_tab_container_view_will_appear].cls);
    headerClass = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_now_tab_header_did_move_to_window].cls);
    openChipClass = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_now_tab_open_chip_accessibility_activate].cls);
    // Sibling renderables built by now_tab.header.chip_build; identified by class only.
    shortChipClass = objc_lookUpClass("_TtC11TalkAppBase23ShortFormChipRenderable");
    brandChipClass = objc_lookUpClass("_TtC11TalkAppBase19BrandChipRenderable");
    for (Class c : {headerClass, openChipClass, shortChipClass, brandChipClass})
        if (![c isSubclassOfClass:UIView.class]) return false;
    return [containerClass isSubclassOfClass:UIViewController.class];
}

template <typename Fn>
bool Hook(uint16_t site, Fn replacement, Fn *original, ktcv2::InstallOutcome *outcome) {
    // The live slot: the engine publishes the original before the hook is reachable (review H3).
    *outcome = ktcv2::HookObjC(site, reinterpret_cast<IMP>(replacement), reinterpret_cast<IMP *>(original));
    return outcome->ok;
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F06(void) {
    // C2: every guard and hook site verifies, or nothing is hooked.
    for (uint16_t site : kGuards) {
        const char *why = nullptr;
        if (!ktcv2::VerifySite(site, &why)) return {false, why};
    }
    {
        const char *why = nullptr;
        const ktcv2::VariantState native = ktcv2::CheckVariant(k26, sizeof k26 / sizeof k26[0], &why);
        if (native == ktcv2::VariantState::Bad) return {false, why};
        const ktcv2::VariantState old = ktcv2::CheckVariant(k25113, sizeof k25113 / sizeof k25113[0], &why);
        if (old == ktcv2::VariantState::Bad) return {false, why};
        if (native != ktcv2::VariantState::Ready && old != ktcv2::VariantState::Ready) return {false, "variant"};
        v25113 = native != ktcv2::VariantState::Ready;
    }
    if (!(v25113 ? ResolveClasses25113() : ResolveClasses())) return {false, "class_shape"};
    ktcv2::InstallOutcome outcome{true, nullptr};
    if (!Hook(ktcv2::gen::kSite_now_tab_container_view_will_appear, &WillAppear, &originalWillAppear, &outcome) ||
        !Hook(ktcv2::gen::kSite_now_tab_container_view_did_appear, &DidAppear, &originalDidAppear, &outcome))
        return outcome;  // verified above; a failure here is a runtime error
    if (v25113) {
        // The header does not implement didMoveToWindow (UIView's): add ours to that class only.
        outcome = ktcv2::HookObjCInherited(ktcv2::gen::kSite_now_tab_header_hit_test, "didMoveToWindow", "v16@0:8",
                                           reinterpret_cast<IMP>(&DidMoveToWindow),
                                           reinterpret_cast<IMP *>(&originalDidMove));
        if (!outcome.ok) return outcome;
    } else if (!Hook(ktcv2::gen::kSite_now_tab_header_did_move_to_window, &DidMoveToWindow, &originalDidMove, &outcome)) {
        return outcome;
    }
    // The tab bar touch-up entry is hooked once by svc.tabbar_touch (review M2).
    if (const ktcv2::InstallOutcome r = ktcv2::tabbar::RegisterTouchHandler(&TouchUpInside); !r.ok) return r;
    active.store(true, std::memory_order_release);
    if (v25113) {
        // 25.11.3 has no brand chip and its short-form chip is a field the app never shows
        // again after init (EX-NOW2/EX-NOW3 rows are placeholders there): the header pass only.
        ktcv2::Log({{"f", "F06"}, {"ev", "variant"}, {"entry", "25.11.3"}});
        return {true, nullptr};
    }
    // EX-NOW2: optional; a failure leaves the brand chip to the header pass only.
    const char *brand = InstallBrandRehide();
    ktcv2::Log({{"f", "F06"}, {"ev", "brand_rehide_install"}, {"ok", brand == nullptr}, {"reason", brand}});
    // EX-NOW3: optional; a failure leaves the short-form chip to the header pass only.
    const char *shortChip = InstallShortRehide();
    ktcv2::Log({{"f", "F06"}, {"ev", "short_rehide_install"}, {"ok", shortChip == nullptr}, {"reason", shortChip}});
    return {true, nullptr};
}
