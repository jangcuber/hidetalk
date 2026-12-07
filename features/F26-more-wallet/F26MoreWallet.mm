// F26 더보기 지갑 탭 숨김 (SPEC F26~F29, EX-MORE1, EX-MORE2). Data only: the
// wallet chip case behind the More chip guards; svc.snapshot removes it from the
// chip snapshot and svc.more_chips skips it on More reselection.
// 25.11.3 (iOS 16): its own identifier type (MoreTabChipTabView.ItemType, no
// MoreTabContentType) and the tab controller's delegate entry (kVariant25113, optional_sites;
// placeholders on 26.x, where the original guards and rule run as before).
#import "../snapshot/SnapshotService.h"
#include "../more-chips/MoreChips.h"

namespace {
constexpr uint16_t kVariant25113[] = {
    ktcv2::gen::kSite_more_chips_item_type_fields, ktcv2::gen::kSite_tabbar_main_should_select,
    ktcv2::gen::kSite_tabbar_main_should_select_body,
};
// The same selection body, view fields and thunk at that version's addresses, plus the variant.
constexpr uint16_t kGuards25113[] = {
    ktcv2::gen::kSite_more_chips_select_body, ktcv2::gen::kSite_more_chips_item_type_fields,
    ktcv2::gen::kSite_more_chips_view_fields, ktcv2::gen::kSite_more_chips_select_thunk,
    ktcv2::gen::kSite_tabbar_main_should_select, ktcv2::gen::kSite_tabbar_main_should_select_body,
};
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F26(void) {
    const char *why = nullptr;
    switch (ktcv2::CheckVariant(kVariant25113, sizeof kVariant25113 / sizeof kVariant25113[0], &why)) {
        case ktcv2::VariantState::Bad: return {false, why};
        case ktcv2::VariantState::Ready:
            return ktcv2::snapshot::Register("F26", ktcv2::more_chips::kWallet25113, kGuards25113);
        case ktcv2::VariantState::Absent: break;
    }
    return ktcv2::snapshot::Register("F26", ktcv2::more_chips::kWallet, ktcv2::more_chips::kGuards);
}
