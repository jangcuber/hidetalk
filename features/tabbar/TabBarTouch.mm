// svc.tabbar_touch: the single hook on the main tab bar's touch-up entry
// (tabbar.main.touch_up_inside), dispatching to the registered handlers of F02, F06
// and svc.more_chips. Before 2026-12-01 each of the three chained its own HookObjC
// on the same selector (review M2/11: one installer per method, ARCHITECTURE).
// 25.11.3: the entry is -[MainTabBarController tabBarController:shouldSelectViewController:]
// (tabbar.main.should_select; the controller is its own delegate). A handled touch returns NO
// there, so UIKit neither selects nor runs the app's reselection.
#import "TabBarTouch.h"

namespace {
using TouchFn = void (*)(id, SEL, id);
using ShouldSelectFn = BOOL (*)(id, SEL, id, id);
TouchFn originalTouch = nullptr;
ShouldSelectFn originalShouldSelect = nullptr;
bool ready = false, hooked = false, delegateEntry = false;  // main thread only
ktcv2::tabbar::TouchHandler handlers[4];
unsigned handlerCount = 0;
const uint16_t kDelegate[] = {ktcv2::gen::kSite_tabbar_main_should_select, ktcv2::gen::kSite_tabbar_main_should_select_body};

void TouchUpInside(id self, SEL selector, id button) {
    if (NSThread.isMainThread && [button isKindOfClass:UIControl.class])
        for (unsigned i = 0; i < handlerCount; ++i)
            if (handlers[i]((UIControl *)button)) return;
    originalTouch(self, selector, button);
}

// 25.11.3: the item identifier is "com.kakao.tabbaritem." + -[TalkTab id], set by the app on
// the UITabBarItem of each tab's controller (svc.main_tabbar TalkTab rows). The selection is
// still the previous one here, so a handler sees a reselection exactly as on 26.x.
BOOL ShouldSelect(id self, SEL selector, id tabs, id candidate) {
    if (NSThread.isMainThread && handlerCount && [tabs isKindOfClass:UITabBarController.class] &&
        [candidate isKindOfClass:UIViewController.class]) {
        NSString *identifier = ((UIViewController *)candidate).tabBarItem.accessibilityIdentifier;
        if ([identifier hasPrefix:@"com.kakao.tabbaritem."]) {
            ktcv2::tabbar::DelegateTouch &touch = ktcv2::tabbar::CurrentDelegateTouch();
            const ktcv2::tabbar::DelegateTouch outer = touch;
            touch = {identifier, (UITabBarController *)tabs};
            bool handled = false;
            for (unsigned i = 0; i < handlerCount && !handled; ++i) handled = handlers[i](nil);
            touch = outer;
            if (handled) return NO;
        }
    }
    return originalShouldSelect(self, selector, tabs, candidate);
}
}  // namespace

namespace ktcv2 { namespace tabbar {
InstallOutcome RegisterTouchHandler(TouchHandler handler) {
    if (!handler || !NSThread.isMainThread) return {false, "argument"};
    if (!ready) return {false, "tabbar_touch"};
    for (unsigned i = 0; i < handlerCount; ++i)
        if (handlers[i] == handler) return {true, nullptr};
    if (handlerCount == sizeof handlers / sizeof handlers[0]) return {false, "full"};
    if (!hooked) {
        const InstallOutcome r = delegateEntry
            ? HookObjC(gen::kSite_tabbar_main_should_select, reinterpret_cast<IMP>(&ShouldSelect),
                       reinterpret_cast<IMP *>(&originalShouldSelect))
            : HookObjC(gen::kSite_tabbar_main_touch_up_inside, reinterpret_cast<IMP>(&TouchUpInside),
                       reinterpret_cast<IMP *>(&originalTouch));
        if (!r.ok) return r;
        hooked = true;
    }
    handlers[handlerCount++] = handler;  // called only from here on
    return {true, nullptr};
}
}}  // namespace ktcv2::tabbar

extern "C" ktcv2::InstallOutcome KTCV2Install_TabBarTouch(void) {
    const char *why = nullptr;
    // 25.11.3: the delegate rows are this version's (Ready); on 26.x they are placeholders
    // (Absent) and the MainTabBarView touch-up path below runs as before.
    const ktcv2::VariantState variant = ktcv2::CheckVariant(kDelegate, 2, &why);
    if (variant == ktcv2::VariantState::Bad) return {false, why};
    if (variant == ktcv2::VariantState::Ready) {
        Class controller = objc_lookUpClass(ktcv2::gen::kSites[kDelegate[0]].cls);
        if (![controller isSubclassOfClass:UITabBarController.class]) return {false, "class_shape"};
        delegateEntry = true;
        ready = true;
        return {true, nullptr};
    }
    if (!ktcv2::VerifySite(ktcv2::gen::kSite_tabbar_main_touch_up_inside, &why)) return {false, why};  // C2
    Class bar = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_tabbar_main_touch_up_inside].cls);
    if (![bar isSubclassOfClass:UIView.class]) return {false, "class_shape"};
    ready = true;
    return {true, nullptr};
}
