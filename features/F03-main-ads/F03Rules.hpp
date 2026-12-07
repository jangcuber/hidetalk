// F03 list-ad identifiers (SPEC F03 ①, EX-AD2, C3): plain data shared by the app
// glue (F03ListAds.mm) and the host tests. Every entry is an exact type + case.
#pragma once
#include "../../core/snapshot_filter.hpp"

namespace ktcv2 { namespace f03 {
using namespace core::rule;
using core::SnapshotRule;

inline constexpr const char kFeedSection[] = "FriendsFeedPresentation.FriendsFeedDataSource.SectionType";
inline constexpr const char kFeedItem[] = "FriendsFeedPresentation.FriendsFeedDataSource.ItemType";
inline constexpr const char kListSection[] = "FriendsFeedPresentation.FriendsListDataSource.SectionType";
inline constexpr const char kListItem[] = "FriendsFeedPresentation.FriendsListDataSource.ItemType";
inline constexpr const char kClassicSectionType[] = "Friends.FriendsDataSource.SectionType";
inline constexpr const char kOpenSection[] = "OpenLink.OpenChatsTableSection";
inline constexpr const char kOpenItem[] = "OpenLink.OpenChatsTableItem";
// 25.11.3 (iOS 16 build): the friend feed is FriendsTabDataSource and the OpenChat list is
// KakaoTalk.NowOpenChats*. These types do not exist in 26.x, so their rows never match there.
inline constexpr const char kFeedSection25113[] = "FriendsFeedPresentation.FriendsTabDataSource.SectionType";
inline constexpr const char kFeedItem25113[] = "FriendsFeedPresentation.FriendsTabDataSource.ItemType";
inline constexpr const char kOpenSection25113[] = "KakaoTalk.NowOpenChatsTableSection";
inline constexpr const char kOpenItem25113[] = "KakaoTalk.NowOpenChatsTableItem";

// New Friends feed/list: top banner sections, banner and feed ad items.
inline constexpr SnapshotRule kFriends[] = {
    Enum(kSection, kFeedSection, "bizboard", kPayloadFree),
    Enum(kSection, kListSection, "bizboard", kPayloadFree),
    Enum(kItem, kFeedItem, "bizboard", kPayloadFree),
    Enum(kItem, kFeedItem, "feedADCell"),
    Enum(kItem, kListItem, "bizboard", kPayloadFree),
    Enum(kSection, kFeedSection25113, "bizboard", kPayloadFree),
    Enum(kItem, kFeedItem25113, "bizboard", kPayloadFree),
    Enum(kItem, kFeedItem25113, "feedADCell"),
};

// Classic Friends list (F02): banner section, banner/channel ad values, the removed
// section's header (reconfigured later, EX-AD5), the profile-update focus ad.
inline constexpr SnapshotRule kClassic[] = {
    Struct(kSection, "Friends.FriendsDataSource.Section", "type,isHeader,friendsSectionIndex", kClassicSectionType,
           "bizboard"),
    Enum(kSection, kClassicSectionType, "bizboard"),
    Enum(kItem, "Friends.FriendsDataSource.ValueType", "bizboard"),
    Enum(kItem, "Friends.FriendsDataSource.ValueType", "globalBizboard"),
    Enum(kItem, "Friends.FriendsDataSource.ValueType", "plusFriendAd"),
    Enum(kItem, "Friends.FriendsDataSource.ValueType", "header", kTyped, kClassicSectionType, "bizboard"),
    Enum(kItem, "Friends.UpdatedFriendsDataSource.ItemType", "focusAD"),
};

// New Friends list profile-update carousel: only its focus ad.
inline constexpr SnapshotRule kUpdateProfile[] = {
    Enum(kItem, "TalkSocialServiceBase.SocialUpdateProfileSectionItem", "focusAD"),
};

// Chat list (EX-AD2): the banner item and extra(.listAD) only. Other extra rows
// (bookmarks, AI, empty state) and every chat row stay. EX-AD8: the banner SECTION
// stays (empty): the app re-inserts it with insertSections...beforeSection: (not a
// hooked selector) after its own applies, so removing it on append made every return
// to the chats tab apply [main] then [bizboard, main] and animate all rows.
inline constexpr SnapshotRule kChats[] = {
    Enum(kItem, "KakaoTalk.ChatListItem", "bizboard", kPayloadFree),
    Enum(kItem, "KakaoTalk.ChatListItem", "extra", kTyped, "KakaoTalk.ChatListExtraItem", "listAD"),
};

// OpenChat list: banner section and banner/AdFit/feed-ad items. Room rows never.
// 25.11.3 has no feedAD case; its app reloads the banner section only when present.
inline constexpr SnapshotRule kOpenChat[] = {
    Enum(kSection, kOpenSection, "bizboard"),
    Enum(kItem, kOpenItem, "bizboard"),
    Enum(kItem, kOpenItem, "adFitBanner"),
    Enum(kItem, kOpenItem, "feedAD"),
    Enum(kSection, kOpenSection25113, "bizboard"),
    Enum(kItem, kOpenItem25113, "bizboard"),
    Enum(kItem, kOpenItem25113, "adFitBanner"),
};

}}  // namespace ktcv2::f03
