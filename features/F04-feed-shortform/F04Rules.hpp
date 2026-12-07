// F04 identifiers (SPEC F04): the friend feed's short-form cases. Plain data shared
// by F04FeedShortForm.mm and the host tests.
#pragma once
#include "../../core/snapshot_filter.hpp"

namespace ktcv2 { namespace f04 {
using namespace core::rule;
inline constexpr const char kFeedItem[] = "FriendsFeedPresentation.FriendsFeedDataSource.ItemType";
// 25.11.3 (iOS 16 build): the feed is FriendsTabDataSource and its one short-form case is
// shortForm (FriendPresentableShortForm). The type does not exist in 26.x.
inline constexpr const char kFeedItem25113[] = "FriendsFeedPresentation.FriendsTabDataSource.ItemType";
inline constexpr core::SnapshotRule kRules[] = {
    Enum(kItem, kFeedItem, "shortFormV2"),
    Enum(kItem, kFeedItem, "shortFormPost"),
    Enum(kItem, kFeedItem25113, "shortForm"),
};
}}  // namespace ktcv2::f04
