// svc.tabbar_touch API (F02, F06, svc.more_chips; review M2/11 2026-12-01). The
// bottom tab bar's handleButtonTouchUpInside: is hooked once, by this service;
// features register a handler instead of chaining their own hooks on it.
// 25.11.3 (iOS 16) has no MainTabBarView: the entry there is the tab controller's own
// tabBarController:shouldSelectViewController: (tabbar.main.should_select rows,
// placeholders on 26.x), and handlers are called with a nil button (see below).
#pragma once
#import <UIKit/UIKit.h>
#import "KTCV2Runtime.h"

namespace ktcv2 { namespace tabbar {
// Main thread, before the app's own touch-up handling. Return true when the touch
// was handled (the app's handler and later handlers are skipped). Handlers run in
// registration order; each one checks its own button identifier first.
using TouchHandler = bool (*)(UIControl *button);
// Places the hook on the first registration (site verified at service install).
// At most four handlers; a handler registered twice is accepted once.
InstallOutcome RegisterTouchHandler(TouchHandler handler);

// 25.11.3 delegate entry: no button exists, so the service sets the selected-to-be tab's
// item identifier and the asking controller for the duration of one dispatch and calls the
// handlers with button == nil. With a button (26.x) these are the button's own identifier
// and nil (each handler finds the controller from the button, as before).
struct DelegateTouch {
    __unsafe_unretained NSString *identifier;
    __unsafe_unretained UITabBarController *tabs;
};
inline DelegateTouch &CurrentDelegateTouch() {
    static DelegateTouch touch{nil, nil};  // main thread only
    return touch;
}
inline NSString *IdentifierOf(UIControl *button) {
    return button ? button.accessibilityIdentifier : CurrentDelegateTouch().identifier;
}
inline UITabBarController *DelegateTabs(UIControl *button) {
    return button ? nil : CurrentDelegateTouch().tabs;
}

// The entry this version uses verifies (C2): the 25.11.3 delegate rows when they are this
// version's (Ready), else the 26.x touch-up row. For services that only need to know the
// entry is there (svc.more_chips).
inline InstallOutcome VerifyTouchEntry() {
    const char *why = nullptr;
    const uint16_t delegate[] = {gen::kSite_tabbar_main_should_select, gen::kSite_tabbar_main_should_select_body};
    const VariantState variant = CheckVariant(delegate, 2, &why);
    if (variant == VariantState::Bad) return {false, why};
    if (variant == VariantState::Ready) return {true, nullptr};
    if (!VerifySite(gen::kSite_tabbar_main_touch_up_inside, &why)) return {false, why};
    return {true, nullptr};
}
}}  // namespace ktcv2::tabbar
