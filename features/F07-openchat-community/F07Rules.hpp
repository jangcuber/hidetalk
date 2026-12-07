// F07 identifiers (SPEC F07): OpenChat community/event feed sections and items.
// Plain data shared by F07OpenChatCommunity.mm and the host tests.
#pragma once
#include "../../core/snapshot_filter.hpp"

namespace ktcv2 { namespace f07 {
using namespace core::rule;
inline constexpr const char kSectionType[] = "OpenLink.OpenChatsTableSection";
inline constexpr const char kItemType[] = "OpenLink.OpenChatsTableItem";
// 25.11.3 (iOS 16 build): the same list is KakaoTalk.NowOpenChats* and the feed cases are
// named community (Si_SSt payload, as feed) / communityRecommends; no feedHidden or feedAD.
// The types do not exist in 26.x, so these rows never match there.
inline constexpr const char kSectionType25113[] = "KakaoTalk.NowOpenChatsTableSection";
inline constexpr const char kItemType25113[] = "KakaoTalk.NowOpenChatsTableItem";
inline constexpr core::SnapshotRule kRules[] = {
    Enum(kSection, kSectionType, "feed"),
    Enum(kSection, kSectionType, "feedRecommends"),
    Enum(kItem, kItemType, "feed"),
    Enum(kItem, kItemType, "feedHidden"),
    Enum(kItem, kItemType, "feedAD"),
    Enum(kSection, kSectionType25113, "community"),
    Enum(kSection, kSectionType25113, "communityRecommends"),
    Enum(kItem, kItemType25113, "community"),
};
}}  // namespace ktcv2::f07
