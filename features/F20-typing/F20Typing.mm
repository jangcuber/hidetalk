// F20 입력 중 상태 숨김 (SPEC F20, EX-TYP1).
// The typing request body is a Swift method that takes only class-self in x20 and
// returns nothing (SPEC F20 규약, sites typing.ghost_mode.*). The replacement uses the
// Swift convention with that one context; no value type crosses the hook (C10).
// EX-TYP1: the main image is found by the exact bundle.executablePath (runtime identity).
#import "KTCV2Runtime.h"
#include "../../core/prefs.hpp"

namespace {
// Borrowed class-self in x20 (swift_context), no result.
typedef void (*RequestFn)(void *__attribute__((swift_context))) __attribute__((swiftcall));
// Filled by the engine before the hook can be reached (DEB inline / IPA static table).
void *original = nullptr;

const char *Key() {
    static const char *key = ktcv2::gen::kNodes[ktcv2::NodeIndex("F20")].prefKey;
    return key;
}

// The switch is read for each request (no restart needed).
__attribute__((swiftcall)) void SendTypingAction(void *context __attribute__((swift_context))) {
    if (ktcv2::core::PrivacyGate(ktcv2::Pref(Key())) == ktcv2::core::GateAction::Suppress) {
        ktcv2::CountRun("F20");
        ktcv2::LogOnce("F20.suppress", {{"f", "F20"}, {"ev", "suppress"}});
        return;
    }
    if (original) reinterpret_cast<RequestFn>(original)(context);
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F20(void) {
    const char *why = nullptr;
    // C2: the witness pins the only caller's self convention; both must match.
    if (!ktcv2::VerifySite(ktcv2::gen::kSite_typing_ghost_mode_witness, &why)) return {false, why};
    const ktcv2::InstallOutcome outcome = ktcv2::HookFunction(
        ktcv2::gen::kSite_typing_ghost_mode_request, reinterpret_cast<void *>(&SendTypingAction), &original);
    ktcv2::Log({{"f", "F20"}, {"ev", "install"}, {"ok", outcome.ok}, {"reason", outcome.reason}});
    return outcome;
}
