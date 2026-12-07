// F04 피드 숏폼 숨김 (SPEC F04, EX-AD5, C3). Data only: the friend feed's
// short-form cases ("추천 크리에이터" module, F04Rules.hpp) behind the four friend
// descriptor guards; svc.snapshot removes them at insertion. Photo posts and ads
// (F03) stay.
#import "../snapshot/SnapshotService.h"
#include "F04Rules.hpp"

namespace {
constexpr uint16_t kGuards[] = {
    ktcv2::gen::kSite_friends_feed_section_type_fields, ktcv2::gen::kSite_friends_feed_item_type_fields,
    ktcv2::gen::kSite_friends_list_section_type_fields, ktcv2::gen::kSite_friends_list_item_type_fields,
};
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F04(void) {
    return ktcv2::snapshot::Register("F04", ktcv2::f04::kRules, kGuards);
}
