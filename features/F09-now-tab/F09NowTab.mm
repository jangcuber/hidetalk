// F09 오픈채팅 탭 숨김 (SPEC F08~F10). The button is removed by svc.main_tabbar
// (features/tabbar) while this feature is installed and its switch is ON; this
// installer only confirms the verified bottom tab bar it relies on (C2): the 26.x
// MainTabBarView or the 25.11.3 tab list (tabbar/MainTabBar.h).
#import "KTCV2Runtime.h"
#import "../tabbar/MainTabBar.h"

extern "C" ktcv2::InstallOutcome KTCV2Install_F09(void) {
    return ktcv2::tabbar::VerifyMainTabBar();
}
