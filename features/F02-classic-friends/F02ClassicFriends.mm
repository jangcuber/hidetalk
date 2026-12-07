// F02 기존 친구 목록 사용 (SPEC F02, EX-FR1). Glue only; decisions are core/classic_friends.
// The classic FriendsViewController is attached as a child of the new friends tab
// container and kept in front. A re-tap of the selected Friends tab skips the
// native touch-up (which switches to the new screen). C2: every site verifies,
// or nothing is hooked. The switch is read on each event (no restart).
// 25.11.3 (iOS 16): the container's @objc entries call their Swift bodies without a
// MainActor isolation thunk (viewDidAppear: has its body inline) and the tab entry is the
// controller's shouldSelect delegate (svc.tabbar_touch). The 26.x-only rows are a variant
// group in optional_sites (kNative26), the 25.11.3-only rows another (kNative25113).
#import "KTCV2Runtime.h"
#import <UIKit/UIKit.h>
#import "../tabbar/TabBarTouch.h"
#include <cstring>
#include "../../core/classic_friends.hpp"

namespace {
using namespace ktcv2;
using VoidFn = void (*)(id, SEL);
using BoolFn = void (*)(id, SEL, BOOL);

const char *const kHostClass = "_TtC23FriendsFeedPresentation33FriendsTabContainerViewController";
const char *const kClassicClass = "_TtC9KakaoTalk21FriendsViewController";
NSString *const kFriendsTab = @"com.kakao.tabbaritem.friends";

VoidFn originalDidLoad = nullptr, originalLayout = nullptr;
BoolFn originalWillAppear = nullptr, originalDidAppear = nullptr;
Class hostClass = Nil, classicClass = Nil;
char kClassicKey;

bool active = false;  // set only when every hook is in place (C2: a partial install acts OFF)

bool On() {
    static const char *key = gen::kNodes[NodeIndex("F02")].prefKey;
    return active && Pref(key);
}

UIViewController *Attached(UIViewController *host) {
    UIViewController *classic = objc_getAssociatedObject(host, &kClassicKey);
    if (classic && classic.parentViewController == host && classic.view.superview == host.view) return classic;
    if (classic) objc_setAssociatedObject(host, &kClassicKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return nil;
}

void Show(UIViewController *host, UIViewController *classic, bool visible) {
    classic.view.hidden = !visible;
    if (visible) [host.view bringSubviewToFront:classic.view];
}

UIViewController *Attach(UIViewController *host) {
    UIViewController *classic = [[classicClass alloc] init];  // init -> verified initWithNibName:bundle:
    if (!classic) return nil;
    [host addChildViewController:classic];
    classic.view.frame = host.view.bounds;
    classic.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host.view addSubview:classic.view];
    [classic didMoveToParentViewController:host];
    objc_setAssociatedObject(host, &kClassicKey, classic, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CountRun("F02");
    LogOnce("F02.attach", {{"f", "F02"}, {"ev", "classic_attach"}, {"ok", true}});
    return classic;
}

void Refresh(UIViewController *host) {
    if (!host.isViewLoaded) return;
    UIViewController *classic = Attached(host);
    switch (core::ClassicOnAppear(On(), classic != nil)) {
        case core::ClassicAction::AttachAndShow:
            if ((classic = Attach(host))) Show(host, classic, true);
            break;
        case core::ClassicAction::Show:
            classic.view.frame = host.view.bounds;
            Show(host, classic, true);
            break;
        case core::ClassicAction::Hide: Show(host, classic, false); break;
        case core::ClassicAction::None: break;
    }
}

void DidLoad(id self, SEL sel) { originalDidLoad(self, sel); Refresh(self); }
void WillAppear(id self, SEL sel, BOOL animated) { originalWillAppear(self, sel, animated); Refresh(self); }
void DidAppear(id self, SEL sel, BOOL animated) { originalDidAppear(self, sel, animated); Refresh(self); }

void Layout(id self, SEL sel) {
    originalLayout(self, sel);
    UIViewController *host = self;
    UIViewController *classic = Attached(host);
    if (classic && core::NeedsFrontFix(On(), true, classic.view.hidden,
                                       host.view.subviews.lastObject == classic.view))
        [host.view bringSubviewToFront:classic.view];
}

// The friends tab's container when the Friends tab is the selected one, else nil.
UIViewController *SelectedFriendsHost(UIControl *button) {
    UITabBarController *tabs = tabbar::DelegateTabs(button);  // 25.11.3 delegate entry (button nil)
    if (!tabs) {
        UIResponder *r = button;
        while (r && ![r isKindOfClass:UITabBarController.class]) r = r.nextResponder;
        tabs = (UITabBarController *)r;
    }
    UIViewController *selected = tabs.selectedViewController;
    if (!selected || selected != tabs.viewControllers.firstObject ||
        ![selected isKindOfClass:UINavigationController.class]) return nil;
    UIViewController *top = ((UINavigationController *)selected).topViewController;
    return [top isKindOfClass:hostClass] ? top : nil;
}

// svc.tabbar_touch handler: true when the friends-tab reselection is kept here.
bool TouchUp(UIControl *button) {
    if (![tabbar::IdentifierOf(button) isEqualToString:kFriendsTab]) return false;
    UIViewController *host = SelectedFriendsHost(button);
    UIViewController *classic = host ? Attached(host) : nil;
    if (core::FriendsTouchUp(On(), true, host != nil, classic != nil) != core::TouchUp::KeepClassic) return false;
    Show(host, classic, true);  // EX-FR1: no extra haptic, touch-down already played it
    CountRun("F02");
    LogOnce("F02.reselect", {{"f", "F02"}, {"ev", "reselect_kept"}});
    return true;
}

// viewDidLayoutSubviews is inherited from UIKit: add ours to the container only.
bool ExtendLayout() {
    SEL sel = @selector(viewDidLayoutSubviews);
    Method own = class_getInstanceMethod(hostClass, sel);
    Method base = class_getInstanceMethod(class_getSuperclass(hostClass), sel);
    if (!own || own != base || std::strcmp(method_getTypeEncoding(own), "v16@0:8")) return false;
    originalLayout = reinterpret_cast<VoidFn>(method_getImplementation(base));
    return class_addMethod(hostClass, sel, reinterpret_cast<IMP>(&Layout), method_getTypeEncoding(base));
}


// Version variants (optional_sites; exactly one is this version's, the other placeholders).
constexpr uint16_t kNative26[] = {
    gen::kSite_classic_friends_host_view_did_appear_body, gen::kSite_classic_friends_host_isolation_thunk,
    gen::kSite_classic_friends_host_isolation_thunk_bool, gen::kSite_classic_friends_tab_touch_up_body,
    gen::kSite_tabbar_main_touch_up_inside,
};
constexpr uint16_t kNative25113[] = {gen::kSite_tabbar_main_should_select, gen::kSite_tabbar_main_should_select_body};
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F02(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F02")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    {
        const char *why = nullptr;
        const VariantState v26 = CheckVariant(kNative26, sizeof kNative26 / sizeof kNative26[0], &why);
        if (v26 == VariantState::Bad) return {false, why};
        const VariantState v25 = CheckVariant(kNative25113, sizeof kNative25113 / sizeof kNative25113[0], &why);
        if (v25 == VariantState::Bad) return {false, why};
        if (v26 != VariantState::Ready && v25 != VariantState::Ready) return {false, "variant"};
    }
    hostClass = objc_lookUpClass(kHostClass);
    classicClass = objc_lookUpClass(kClassicClass);
    Method init = classicClass ? class_getInstanceMethod(classicClass, @selector(init)) : nullptr;
    if (![hostClass isSubclassOfClass:UIViewController.class] || ![classicClass isSubclassOfClass:UIViewController.class] ||
        !init || std::strcmp(method_getTypeEncoding(init), "@16@0:8"))
        return {false, "classes"};
    if (!ExtendLayout()) return {false, "layout"};
    // Live slots: the engine publishes each original before the hook is reachable (review H3).
    InstallOutcome r = HookObjC(gen::kSite_classic_friends_host_view_did_load, reinterpret_cast<IMP>(&DidLoad),
                                reinterpret_cast<IMP *>(&originalDidLoad));
    if (!r.ok) return r;
    r = HookObjC(gen::kSite_classic_friends_host_view_will_appear, reinterpret_cast<IMP>(&WillAppear),
                 reinterpret_cast<IMP *>(&originalWillAppear));
    if (!r.ok) return r;
    r = HookObjC(gen::kSite_classic_friends_host_view_did_appear, reinterpret_cast<IMP>(&DidAppear),
                 reinterpret_cast<IMP *>(&originalDidAppear));
    if (!r.ok) return r;
    r = tabbar::RegisterTouchHandler(&TouchUp);  // svc.tabbar_touch owns the hook
    if (!r.ok) return r;
    active = true;
    return {true, nullptr};
}
