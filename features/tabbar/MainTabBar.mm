// svc.main_tabbar: one layoutSubviews override on the app's bottom tab bar view,
// shared by F08~F10 (SPEC F08~F10, EX-TAB1, EX-TAB2). The bar view inherits
// layoutSubviews from UIView, so the override is added to that class only,
// after the anchor site has verified it (C2). Decisions: core/tab_layout.
// 25.11.3 (iOS 16) has no MainTabBarView: see the TalkTab variant below.
#import "KTCV2Runtime.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#include "../../core/tab_layout.hpp"

namespace {
using LayoutFn = void (*)(id, SEL);
LayoutFn originalLayout = nullptr;

// A feature hides its button only when its switch is ON and it was installed
// (an absent or failed feature leaves the button alone).
bool Effective(const char *feature) {
    const int node = ktcv2::NodeIndex(feature);
    if (node < 0) return false;
    if (ktcv2::StatusOf(node).state != ktcv2::NodeState::Installed) return false;
    return ktcv2::Pref(ktcv2::gen::kNodes[node].prefKey);
}

UIView *FindButton(UIView *view, NSString *identifier, unsigned depth) {
    if (!view || depth == 0) return nil;
    if ([view isKindOfClass:UIControl.class] && [view.accessibilityIdentifier isEqualToString:identifier]) return view;
    for (UIView *child in view.subviews)
        if (UIView *match = FindButton(child, identifier, depth - 1)) return match;
    return nil;
}

const char *FeatureOf(ktcv2::core::Tab tab) {
    switch (tab) {
        case ktcv2::core::Tab::Shopping: return "F08";
        case ktcv2::core::Tab::Now: return "F09";
        case ktcv2::core::Tab::More: return "F10";
        default: return nullptr;
    }
}

// EX-TAB1: only the button view leaves its stack; the controllers stay.
void Remove(UIView *bar, NSString *identifier, ktcv2::core::Tab tab) {
    UIView *button = FindButton(bar, identifier, 8);
    if (!button) return;  // already gone (or not this layout): nothing to do
    UIView *parent = button.superview;
    if ([parent isKindOfClass:UIStackView.class]) [(UIStackView *)parent removeArrangedSubview:button];
    [button removeFromSuperview];
    const char *feature = FeatureOf(tab);
    ktcv2::CountRun(feature);
    ktcv2::LogOnce(identifier.UTF8String, {{"f", feature}, {"ev", "remove"}, {"entry", "tab_button"}});
}

void Balance(UIView *bar, const ktcv2::core::TabHide &hide) {
    UIView *friends = FindButton(bar, @"com.kakao.tabbaritem.friends", 8);
    UIView *chats = FindButton(bar, @"com.kakao.tabbaritem.chats", 8);
    UIStackView *stack = [friends.superview isKindOfClass:UIStackView.class] ? (UIStackView *)friends.superview : nil;
    if (!stack || chats.superview != stack) return;
    ktcv2::core::RemainingStack state;
    state.arranged = static_cast<unsigned>(stack.arrangedSubviews.count);
    state.hasFriends = [stack.arrangedSubviews containsObject:friends];
    state.hasChats = [stack.arrangedSubviews containsObject:chats];
    state.alreadyEqual = stack.distribution == UIStackViewDistributionFillEqually;
    if (!ktcv2::core::ShouldBalance(hide, state)) return;
    stack.distribution = UIStackViewDistributionFillEqually;
    ktcv2::LogOnce("tabbar_balance", {{"f", "F10"}, {"ev", "balance"}, {"count", 2}});
}

void Layout(id self, SEL selector) {
    if (originalLayout) originalLayout(self, selector);
    ktcv2::core::TabHide hide;
    hide.shopping = Effective("F08");
    hide.now = Effective("F09");
    hide.more = Effective("F10");
    if (!hide.shopping && !hide.now && !hide.more) return;
    UIView *bar = (UIView *)self;
    static NSString *const ids[] = {@"com.kakao.tabbaritem.shopping", @"com.kakao.tabbaritem.now",
                                    @"com.kakao.tabbaritem.more"};
    for (NSString *identifier : ids) {
        const ktcv2::core::Tab tab = ktcv2::core::TabFromIdentifier(identifier.UTF8String);
        if (ktcv2::core::ShouldRemoveButton(tab, hide)) Remove(bar, identifier, tab);
    }
    Balance(bar, hide);
}

// 25.11.3 variant (optional_sites tabbar.talk_tab.*; placeholders on 26.x). The bottom bar
// is a stock UITabBar under MainTabBarController. TalkTabProvider.reloadAll asks
// -[TalkTab setVisible:] for every tab, keeps only visible tabs in visibleTabs, and the
// controller's items and view controllers are built from that list (the app's own path for
// a tab it does not show). A hidden tab is set invisible there, so items, controllers and
// the app's tab indexes stay in step (the EX-TAB1 mismatch cannot arise). The hidden set is
// fixed at the first call of the launch: a switch change applies at the next cold launch
// (26.x also restores a removed button only then).
using SetVisibleFn = void (*)(id, SEL, BOOL);
SetVisibleFn originalSetVisible = nullptr;
const uint16_t kTalkTab[] = {ktcv2::gen::kSite_tabbar_talk_tab_set_visible, ktcv2::gen::kSite_tabbar_talk_tab_id};

ktcv2::core::TabHide LaunchHide() {
    static ktcv2::core::TabHide hide;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hide.shopping = Effective("F08");
        hide.now = Effective("F09");
        hide.more = Effective("F10");
    });
    return hide;
}

void SetVisible(id self, SEL selector, BOOL visible) {
    const ktcv2::core::TabHide hide = LaunchHide();
    if (visible && (hide.shopping || hide.now || hide.more)) {
        // The app's item identifier is "com.kakao.tabbaritem." + -[TalkTab id].
        SEL getter = sel_registerName(ktcv2::gen::kSites[ktcv2::gen::kSite_tabbar_talk_tab_id].selector);
        id name = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(self, getter);
        NSString *identifier = [name isKindOfClass:NSString.class]
            ? [@"com.kakao.tabbaritem." stringByAppendingString:(NSString *)name] : nil;
        const ktcv2::core::Tab tab = ktcv2::core::TabFromIdentifier(identifier.UTF8String);
        if (ktcv2::core::ShouldRemoveButton(tab, hide)) {
            visible = NO;
            const char *feature = FeatureOf(tab);
            ktcv2::CountRun(feature);
            ktcv2::LogOnce(identifier.UTF8String, {{"f", feature}, {"ev", "remove"}, {"entry", "talk_tab"}});
        }
    }
    if (originalSetVisible) originalSetVisible(self, selector, visible);
}

ktcv2::InstallOutcome InstallTalkTab() {
    // Both rows verified (CheckVariant Ready): the class is the app's tab model.
    Class tab = objc_lookUpClass(ktcv2::gen::kSites[kTalkTab[0]].cls);
    if (!tab || tab != objc_lookUpClass(ktcv2::gen::kSites[kTalkTab[1]].cls)) return {false, "class_shape"};
    return ktcv2::HookObjC(ktcv2::gen::kSite_tabbar_talk_tab_set_visible, reinterpret_cast<IMP>(&SetVisible),
                           reinterpret_cast<IMP *>(&originalSetVisible));
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_MainTabBar(void) {
    // Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):
    // ktcv2-hooks: tabbar_main_touch_up_inside/layoutSubviews
    const char *why = nullptr;
    // 25.11.3: the TalkTab rows are this version's (Ready); on 26.x they are placeholders
    // (Absent) and the MainTabBarView path below runs as before.
    const ktcv2::VariantState talkTab = ktcv2::CheckVariant(kTalkTab, 2, &why);
    if (talkTab == ktcv2::VariantState::Bad) return {false, why};
    if (talkTab == ktcv2::VariantState::Ready) return InstallTalkTab();
    const uint16_t anchor = ktcv2::gen::kSite_tabbar_main_touch_up_inside;
    if (!ktcv2::VerifySite(anchor, &why)) return {false, why};
    Class bar = objc_lookUpClass(ktcv2::gen::kSites[anchor].cls);
    if (![bar isSubclassOfClass:UIView.class]) return {false, "class_shape"};
    // The live slot Layout reads (Codex full H3): the engine publishes the original
    // there before the replacement is reachable, so a racing layout never skips
    // UIKit's own layoutSubviews (a stack copy was assigned only after the swap).
    const ktcv2::InstallOutcome outcome = ktcv2::HookObjCInherited(
        anchor, "layoutSubviews", "v16@0:8", reinterpret_cast<IMP>(&Layout), reinterpret_cast<IMP *>(&originalLayout));
    if (!outcome.ok) return outcome;
    return {true, nullptr};
}
