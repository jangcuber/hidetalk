// F24 강퇴 버튼 항상 표시 (SPEC F24).
// Glue only: one reviewed instruction choice drops the display gate that follows
// the app's own host check in the member-profile action builder. The host check,
// the chat-kind checks and the real kick request stay native (no server rule changes).
#import "KTCV2Runtime.h"
#include "../../core/more_policy.hpp"  // ApplyLaunchChoice: launch-time instruction choice

namespace {
const char *Key() { return ktcv2::gen::kNodes[ktcv2::NodeIndex("F24")].prefKey; }
}  // namespace

// Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):

// ktcv2-hooks: native_openchat_host_kick_display
extern "C" ktcv2::InstallOutcome KTCV2Install_F24(void) {
    const uint16_t site = ktcv2::gen::kSite_native_openchat_host_kick_display;
    const char *why = nullptr;
    if (!ktcv2::VerifySite(site, &why)) return {false, why};  // C2: the whole builder function
    if (!ktcv2::core::ApplyLaunchChoice(ktcv2::Pref(Key()), true)) {
        ktcv2::Log({{"f", "F24"}, {"ev", "patch"}, {"enabled", false}});
        return {true, nullptr};  // verified; the switch applies from the next launch (legacy too)
    }
    const ktcv2::InstallOutcome outcome = ktcv2::PatchInstruction(site);
    ktcv2::Log({{"f", "F24"}, {"ev", "patch"}, {"enabled", true}, {"ok", outcome.ok}, {"reason", outcome.reason}});
    if (outcome.ok) ktcv2::CountRun("F24");
    return outcome;
}
