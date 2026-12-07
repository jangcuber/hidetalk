// F07 오픈채팅 커뮤니티 숨김 (SPEC F07, EX-AD5, C3). Data only: the OpenChat
// list's community/event feed sections and items (F07Rules.hpp) behind the two
// OpenChat list descriptor guards. A removed section also drops the items appended
// to it (svc.snapshot). Room rows (chat, threadChat), Fold end and room round trips stay.
#import "../snapshot/SnapshotService.h"
#include "F07Rules.hpp"

namespace {
constexpr uint16_t kGuards[] = {
    ktcv2::gen::kSite_openchat_list_section_fields, ktcv2::gen::kSite_openchat_list_item_fields,
};
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F07(void) {
    return ktcv2::snapshot::Register("F07", ktcv2::f07::kRules, kGuards);
}
