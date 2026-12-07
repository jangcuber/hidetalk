// F27 더보기 게임칩 숨김 (SPEC F26~F29, EX-MORE1, EX-MORE2). Data only: the game
// chip case behind the More chip guards; svc.snapshot removes it from the chip
// snapshot and svc.more_chips never lands on it on More reselection.
#import "../snapshot/SnapshotService.h"
#include "../more-chips/MoreChips.h"

extern "C" ktcv2::InstallOutcome KTCV2Install_F27(void) {
    return ktcv2::snapshot::Register("F27", ktcv2::more_chips::kGame, ktcv2::more_chips::kGuards);
}
