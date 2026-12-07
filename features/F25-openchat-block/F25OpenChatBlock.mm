// F25 관리자 멤버 차단 허용 (SPEC F25, EX-ADM1).
// Glue only: two reviewed instruction choices in the member-profile action builder,
// selected together or not at all. The kick tail appends [kick, block] and keeps
// block outside the count when the app's own isBlindMember bit is set (EX-ADM1);
// the report entry that used the replaced tail moves to the existing copy path.
// The server refuses the owner's block (SPEC F25); that is not worked around.
// 25.11.3 (iOS 16) builds the same list inline and calls the copy body directly, so
// the 26.x outlined helpers and grow thunk (boundaries 01-03) are optional there; its
// decisions put the count+2 capacity of the kick copy path on the tail row (alone it
// only reserves room, so it goes first) and the kick tail [kick, block] on the report
// entry row. Either way the two choices are applied together or not at all.
#import "KTCV2Runtime.h"
#include "../../core/more_policy.hpp"  // ApplyLaunchChoice: launch-time instruction choice

namespace {
// 26.x only (optional_sites): the outlined helpers and the grow thunk.
const uint16_t kOutlined[] = {
    ktcv2::gen::kSite_openchat_admin_manager_block_menu_boundaries_01,
    ktcv2::gen::kSite_openchat_admin_manager_block_menu_boundaries_02,
    ktcv2::gen::kSite_openchat_admin_manager_block_menu_boundaries_03,
};
const uint16_t kCopyBody = ktcv2::gen::kSite_openchat_admin_manager_block_menu_boundaries_04;
// Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):
// ktcv2-hooks: native_openchat_manager_block, openchat_admin_manager_block_menu_boundaries_00
const uint16_t kTail = ktcv2::gen::kSite_native_openchat_manager_block;
const uint16_t kReportEntry = ktcv2::gen::kSite_openchat_admin_manager_block_menu_boundaries_00;

const char *Key() { return ktcv2::gen::kNodes[ktcv2::NodeIndex("F25")].prefKey; }
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F25(void) {
    const char *why = nullptr;
    if (ktcv2::CheckVariant(kOutlined, sizeof(kOutlined) / sizeof(kOutlined[0]), &why) == ktcv2::VariantState::Bad)
        return {false, why};
    if (!ktcv2::VerifySite(kCopyBody, &why)) return {false, why};
    if (!ktcv2::VerifySite(kTail, &why) || !ktcv2::VerifySite(kReportEntry, &why)) return {false, why};
    if (!ktcv2::core::ApplyLaunchChoice(ktcv2::Pref(Key()), true)) {
        ktcv2::Log({{"f", "F25"}, {"ev", "patch"}, {"enabled", false}});
        return {true, nullptr};
    }
    ktcv2::InstallOutcome outcome = ktcv2::PatchInstruction(kTail);
    if (outcome.ok) {
        outcome = ktcv2::PatchInstruction(kReportEntry);
        // The report entry must leave the replaced tail; never keep one choice alone.
        if (!outcome.ok && !ktcv2::RevertInstruction(kTail)) outcome = {false, "rollback_incomplete"};  // round 2 B8
    }
    ktcv2::Log({{"f", "F25"}, {"ev", "patch"}, {"enabled", true}, {"ok", outcome.ok}, {"reason", outcome.reason}});
    if (outcome.ok) ktcv2::CountRun("F25");
    return outcome;
}
