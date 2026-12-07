// F01 흔들어서 설정 열기 끄기 (SPEC F01, C5, EX-SET3).
// Nothing is hooked here: the shake handler lives in settings/ and asks
// core::ShakeOpensSettings with this node's state. The node needs
// svc.settings_entry, so it is Installed only when the header long press is
// there to replace the shake (EX-SET3).
#import "KTCV2Runtime.h"

extern "C" ktcv2::InstallOutcome KTCV2Install_F01(void) { return {true, nullptr}; }
