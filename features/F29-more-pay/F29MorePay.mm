// F29 더보기 Pay 숨김 (SPEC F26~F29, EX-MORE3).
// Glue only: one reviewed instruction choice selects the app's own empty branch
// of the Pay builder (metadata accessor -> outlined arguments -> Optional.none store).
#import "KTCV2Runtime.h"
#include "../../core/more_policy.hpp"

namespace {
// The empty path after the branch, one shape per version: 26.x calls the metadata accessor,
// the outlined arguments and the Optional.none witness thunk; 25.11.3 inlines the Pay builder
// into the More sections builder and fills the empty value with its own initializer. Exactly
// one group is Ready and the other Absent, or F29 stops.
const uint16_t kEmptyCalls[] = {
    ktcv2::gen::kSite_more_pay_empty_metadata,
    ktcv2::gen::kSite_more_pay_empty_arguments,
    ktcv2::gen::kSite_more_optional_none_store,
};
const uint16_t kEmptyInit[] = {ktcv2::gen::kSite_more_pay_empty_value_init};

const char *Key() { return ktcv2::gen::kNodes[ktcv2::NodeIndex("F29")].prefKey; }
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F29(void) {
    // C2: the branch, the empty-result metadata, the argument setup and the
    // Optional.none witness thunk all verify, or nothing.
    const char *why = nullptr;
    if (!ktcv2::VerifySite(ktcv2::gen::kSite_more_pay_content_branch, &why)) return {false, why};
    const ktcv2::VariantState calls = ktcv2::CheckVariant(kEmptyCalls, 3, &why);
    if (calls == ktcv2::VariantState::Bad) return {false, why};
    const ktcv2::VariantState init = ktcv2::CheckVariant(kEmptyInit, 1, &why);
    if (init == ktcv2::VariantState::Bad) return {false, why};
    if ((calls == ktcv2::VariantState::Ready) == (init == ktcv2::VariantState::Ready)) return {false, "variant"};
    const bool on = ktcv2::Pref(Key());
    if (!ktcv2::core::ApplyLaunchChoice(on, true)) {
        ktcv2::Log({{"f", "F29"}, {"ev", "patch"}, {"enabled", false}});
        return {true, nullptr};  // verified and available; applies from the next launch with the switch ON
    }
    const ktcv2::InstallOutcome outcome = ktcv2::PatchInstruction(ktcv2::gen::kSite_more_pay_content_branch);
    ktcv2::Log({{"f", "F29"}, {"ev", "patch"}, {"enabled", true}, {"ok", outcome.ok}, {"reason", outcome.reason}});
    if (outcome.ok) ktcv2::CountRun("F29");
    return outcome;
}
