// svc.main_tabbar: the check F08~F10 make before they count as installed (C2). 26.x hides
// buttons of the verified MainTabBarView; 25.11.3 has no such view and hides tabs through the
// app's tab list (tabbar.talk_tab.* rows, placeholders on 26.x). See MainTabBar.mm.
#pragma once
#import "KTCV2Runtime.h"

namespace ktcv2 { namespace tabbar {
inline InstallOutcome VerifyMainTabBar() {
    const char *why = nullptr;
    const uint16_t talkTab[] = {gen::kSite_tabbar_talk_tab_set_visible, gen::kSite_tabbar_talk_tab_id};
    const VariantState variant = CheckVariant(talkTab, 2, &why);
    if (variant == VariantState::Bad) return {false, why};
    if (variant == VariantState::Ready) return {true, nullptr};
    if (!VerifySite(gen::kSite_tabbar_main_touch_up_inside, &why)) return {false, why};
    return {true, nullptr};
}
}}  // namespace ktcv2::tabbar
