// F28 더보기 Now 숨김 (SPEC F26~F29, EX-MORE3).
// Glue only: one reviewed instruction choice selects the app's own empty branch.
#import "KTCV2Runtime.h"
#include "../../core/more_policy.hpp"

namespace {
// 26.x: the empty branch calls the metadata accessor and the Optional.none witness thunk.
// 25.11.3 inlines both into the builder (its whole range is the content_branch row), so
// these rows are placeholders there: Ready or Absent, a half set stops F28.
const uint16_t kEmptyCalls[] = {
    ktcv2::gen::kSite_more_now_empty_metadata,
    ktcv2::gen::kSite_more_optional_none_store,
};

const char *Key() { return ktcv2::gen::kNodes[ktcv2::NodeIndex("F28")].prefKey; }
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F28(void) {
    // C2: the branch, the empty-result metadata and the Optional.none witness thunk all verify, or nothing.
    const char *why = nullptr;
    if (!ktcv2::VerifySite(ktcv2::gen::kSite_more_now_content_branch, &why)) return {false, why};
    if (ktcv2::CheckVariant(kEmptyCalls, 2, &why) == ktcv2::VariantState::Bad) return {false, why};
    const bool on = ktcv2::Pref(Key());
    if (!ktcv2::core::ApplyLaunchChoice(on, true)) {
        ktcv2::Log({{"f", "F28"}, {"ev", "patch"}, {"enabled", false}});
        return {true, nullptr};  // verified and available; applies from the next launch with the switch ON
    }
    const ktcv2::InstallOutcome outcome = ktcv2::PatchInstruction(ktcv2::gen::kSite_more_now_content_branch);
    ktcv2::Log({{"f", "F28"}, {"ev", "patch"}, {"enabled", true}, {"ok", outcome.ok}, {"reason", outcome.reason}});
    if (outcome.ok) ktcv2::CountRun("F28");
    return outcome;
}
