// F26/F27 identifiers (SPEC F26~F29): the More top chips' content type. Plain data
// shared by the F26/F27 glue and the host tests.
#pragma once
#include "../../core/snapshot_filter.hpp"

namespace ktcv2 { namespace more_chips {
using namespace core::rule;
inline constexpr const char kContentType[] = "KakaoTalk.MoreTabContentType";
inline constexpr core::SnapshotRule kWallet[] = {Enum(kItem, kContentType, "wallet", kPayloadFree)};
inline constexpr core::SnapshotRule kGame[] = {Enum(kItem, kContentType, "game", kPayloadFree)};
// 25.11.3 (iOS 16): no MoreTabContentType; the chip snapshot holds MoreTabChipTabView.ItemType
// (home, wallet only: that version has no game chip, so F27 has no 25.11.3 rule).
inline constexpr const char kItemType25113[] = "KakaoTalk.MoreTabChipTabView.ItemType";
inline constexpr core::SnapshotRule kWallet25113[] = {Enum(kItem, kItemType25113, "wallet", kPayloadFree)};
}}  // namespace ktcv2::more_chips
