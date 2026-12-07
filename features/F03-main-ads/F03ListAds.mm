// F03 주요 화면 광고 숨김 — list part (SPEC F03 ①, EX-AD2, EX-AD5, C3).
// Data only: the identifiers F03 positively knows, each group behind its own app
// guard sites. Filtering itself is svc.snapshot (the C10 exception). A group whose
// guards do not verify adds nothing; the others still work.
#import "../snapshot/SnapshotService.h"
#include "F03Rules.hpp"

namespace {
using namespace ktcv2::f03;
using ktcv2::snapshot::Register;
namespace gen = ktcv2::gen;

constexpr uint16_t kFriendsGuards[] = {
    gen::kSite_friends_feed_section_type_fields, gen::kSite_friends_feed_item_type_fields,
    gen::kSite_friends_list_section_type_fields, gen::kSite_friends_list_item_type_fields,
};
constexpr uint16_t kClassicGuards[] = {
    gen::kSite_friends_classic_section_fields, gen::kSite_friends_classic_section_type_fields,
    gen::kSite_friends_classic_value_type_fields, gen::kSite_friends_updated_item_type_fields,
};
constexpr uint16_t kUpdateProfileGuards[] = {gen::kSite_social_update_profile_item_fields};
constexpr uint16_t kChatsGuards[] = {
    gen::kSite_chats_list_section_fields, gen::kSite_chats_list_item_fields,
    gen::kSite_chats_list_extra_item_fields, gen::kSite_chats_list_select_thunk,
    gen::kSite_chats_list_select_body, gen::kSite_chats_list_preselect,
    gen::kSite_chats_list_select_indirect_call, gen::kSite_chats_list_select_lookup,
    gen::kSite_chats_list_select_lookup_value,
};
// 26.9.2: the select body calls no pre-selection step (chats.list.preselect is this
// version's placeholder); it deselects and finds the tapped item through select_lookup ->
// select_lookup_value (diffable itemIdentifier(for:)), so the same guards minus preselect,
// plus the row pinning that body (chats.list.select_body_direct, optional), keep the
// row-to-room match. Used only when that row is present.
constexpr uint16_t kChatsDirect[] = {gen::kSite_chats_list_select_body_direct};
constexpr uint16_t kChatsDirectGuards[] = {
    gen::kSite_chats_list_section_fields, gen::kSite_chats_list_item_fields,
    gen::kSite_chats_list_extra_item_fields, gen::kSite_chats_list_select_thunk,
    gen::kSite_chats_list_select_body, gen::kSite_chats_list_select_body_direct,
    gen::kSite_chats_list_select_indirect_call, gen::kSite_chats_list_select_lookup,
    gen::kSite_chats_list_select_lookup_value,
};
constexpr uint16_t kOpenChatGuards[] = {
    gen::kSite_openchat_list_section_fields, gen::kSite_openchat_list_item_fields,
    gen::kSite_openchat_list_select_thunk, gen::kSite_openchat_list_select_entry,
    gen::kSite_openchat_list_select_body, gen::kSite_openchat_list_select_result_helper,
};
// 25.11.3 (iOS 16): the selection thunk calls the body itself, so the 26.x entry and result
// helpers (F03 optional_sites) are this version's placeholders. Only when both are absent
// is the group guarded without them; otherwise every guard above is verified as before.
constexpr uint16_t kOpenChatHelpers[] = {
    gen::kSite_openchat_list_select_entry, gen::kSite_openchat_list_select_result_helper,
};
constexpr uint16_t kOpenChatGuardsDirect[] = {
    gen::kSite_openchat_list_section_fields, gen::kSite_openchat_list_item_fields,
    gen::kSite_openchat_list_select_thunk, gen::kSite_openchat_list_select_body,
};
// 26.9.2: the thunk does the entry helper's work itself and calls the body directly (the
// thunk row's verified bytes pin that call), so only the entry helper is a placeholder; the
// result helper is still verified.
constexpr uint16_t kOpenChatEntry[] = {gen::kSite_openchat_list_select_entry};
constexpr uint16_t kOpenChatResult[] = {gen::kSite_openchat_list_select_result_helper};
constexpr uint16_t kOpenChatGuardsNoEntry[] = {
    gen::kSite_openchat_list_section_fields, gen::kSite_openchat_list_item_fields,
    gen::kSite_openchat_list_select_thunk, gen::kSite_openchat_list_select_body,
    gen::kSite_openchat_list_select_result_helper,
};

const char *const kGroupNames[] = {"friends", "classic_friends", "update_profile", "chats", "openchat"};

// 25.11.3 (iOS 16): the chats tab is ChatsTableViewController (a table over the app's chat
// fetch), not the diffable list above, so kChatsGuards are this version's placeholders. Its list
// ad rows come from the view model's data source: the ad source inserts listAd rows, the clear
// source maps row == chat. One reviewed instruction choice makes the model's own "no list ads"
// test true (its edit-mode path), so it keeps the clear source; row count, cell kind and the tap
// lookup all go through that one source (guards), so a tapped row opens its own room. F03
// optional_sites: all placeholders on 26.x (nothing registered or logged there).
constexpr uint16_t kChatsTable[] = {
    gen::kSite_chats_table_clear_source_branch, gen::kSite_chats_table_update_data_source,
    gen::kSite_chats_table_row_count,           gen::kSite_chats_table_is_list_ad,
    gen::kSite_chats_table_chat_index_path,     gen::kSite_chats_table_select_thunk,
    gen::kSite_chats_table_select_body,
};

// Chosen once at launch while F03 is ON (like EX-AD9): the model picks its source as the list
// loads, so after F03 is turned OFF the list ads come back from the next launch.
ktcv2::InstallOutcome InstallChatsTable(bool on) {
    const char *why = nullptr;
    if (ktcv2::CheckVariant(kChatsTable, sizeof(kChatsTable) / sizeof(kChatsTable[0]), &why) !=
        ktcv2::VariantState::Ready)
        return {false, why ? why : "site"};
    if (!on) return {true, nullptr};  // verified, nothing chosen in this run
    return ktcv2::PatchInstruction(gen::kSite_chats_table_clear_source_branch);
}

// 25.11.3 (iOS 16): the top "bizboard" ad is the table's section 0 (one row, TalkAppBase.BizboardCell),
// not a list row. The controller answers the bizboard protocol's "in use" requirement with one
// witness; one reviewed instruction choice makes it return the app's own "no bizboard" value, so
// the protocol's visibility check is false and section 0's row, header and footer heights are 0
// (guards). Row counts are unchanged, so section 2's rows (and taps) are as before. F03
// optional_sites: all placeholders on 26.x (nothing registered or logged there).
constexpr uint16_t kChatsBizboard[] = {
    gen::kSite_chats_bizboard_enabled_result, gen::kSite_chats_bizboard_visible_check,
    gen::kSite_chats_bizboard_legacy_height,  gen::kSite_chats_bizboard_row_height,
    gen::kSite_chats_bizboard_section_height, gen::kSite_chats_bizboard_header_visible,
    gen::kSite_chats_bizboard_header_height,  gen::kSite_chats_bizboard_footer_height,
    gen::kSite_chats_bizboard_row_height_thunk,
};

// Chosen once at launch while F03 is ON, like the chats table above.
ktcv2::InstallOutcome InstallChatsBizboard(bool on) {
    const char *why = nullptr;
    if (ktcv2::CheckVariant(kChatsBizboard, sizeof(kChatsBizboard) / sizeof(kChatsBizboard[0]), &why) !=
        ktcv2::VariantState::Ready)
        return {false, why ? why : "site"};
    if (!on) return {true, nullptr};  // verified, nothing chosen in this run
    return ktcv2::PatchInstruction(gen::kSite_chats_bizboard_enabled_result);
}

// A group whose guards are all this version's placeholders (F03 optional_sites 25.11.3 lacks:
// the update-profile carousel and the Swift chat list) is not registered and logs
// reason=unavailable; a present group is registered (and verified) exactly as before.
template <size_t N>
bool Absent(const uint16_t (&guards)[N]) {
    return ktcv2::CheckVariant(guards, N, nullptr) == ktcv2::VariantState::Absent;
}
const ktcv2::InstallOutcome kAbsent = {false, "unavailable"};

// The chats group's guard set for this version: the direct-select set when its body row is
// present (26.9.2), else the 26.x set (Absent on 25.11.3). nullptr = absent; *bad = a
// partly present set (C2: the whole node stays off, ListGroupsBad).
struct Guards {
    const uint16_t *sites;
    size_t count;
};
Guards ChatsGuards(const char **bad) {
    *bad = nullptr;
    const char *why = nullptr;
    const ktcv2::VariantState direct = ktcv2::CheckVariant(kChatsDirect, 1, &why);
    if (direct == ktcv2::VariantState::Bad) { *bad = why ? why : "site"; return {nullptr, 0}; }
    if (direct == ktcv2::VariantState::Ready) {
        if (ktcv2::CheckVariant(kChatsDirectGuards, sizeof(kChatsDirectGuards) / sizeof(kChatsDirectGuards[0]), &why) ==
            ktcv2::VariantState::Ready)
            return {kChatsDirectGuards, sizeof(kChatsDirectGuards) / sizeof(kChatsDirectGuards[0])};
        *bad = why ? why : "site";
        return {nullptr, 0};
    }
    if (Absent(kChatsGuards)) return {nullptr, 0};
    if (ktcv2::CheckVariant(kChatsGuards, sizeof(kChatsGuards) / sizeof(kChatsGuards[0]), &why) == ktcv2::VariantState::Bad) {
        *bad = why ? why : "site";
        return {nullptr, 0};
    }
    return {kChatsGuards, sizeof(kChatsGuards) / sizeof(kChatsGuards[0])};
}

// The open chat group's guard set: both helpers (26.10.x), neither (25.11.3) or the result
// helper alone (26.9.2). Any other mix is bad.
Guards OpenChatGuards(const char **bad) {
    *bad = nullptr;
    if (Absent(kOpenChatHelpers)) return {kOpenChatGuardsDirect, sizeof(kOpenChatGuardsDirect) / sizeof(kOpenChatGuardsDirect[0])};
    const char *why = nullptr;
    if (Absent(kOpenChatEntry)) {
        if (ktcv2::CheckVariant(kOpenChatResult, 1, &why) == ktcv2::VariantState::Ready)
            return {kOpenChatGuardsNoEntry, sizeof(kOpenChatGuardsNoEntry) / sizeof(kOpenChatGuardsNoEntry[0])};
        *bad = why ? why : "site";
        return {nullptr, 0};
    }
    if (ktcv2::CheckVariant(kOpenChatHelpers, sizeof(kOpenChatHelpers) / sizeof(kOpenChatHelpers[0]), &why) ==
        ktcv2::VariantState::Bad) {
        *bad = why ? why : "site";
        return {nullptr, 0};
    }
    return {kOpenChatGuards, sizeof(kOpenChatGuards) / sizeof(kOpenChatGuards[0])};
}

ktcv2::InstallOutcome RegisterChats() {
    const char *bad = nullptr;
    const Guards g = ChatsGuards(&bad);
    if (bad) return {false, bad};
    if (!g.sites) return kAbsent;
    const bool isDirect = g.sites == kChatsDirectGuards;
    ktcv2::Log({{"f", "F03"}, {"ev", "chats_select"}, {"entry", isDirect ? "direct" : "preselect"}});
    return isDirect ? Register("F03", kChats, kChatsDirectGuards) : Register("F03", kChats, kChatsGuards);
}

ktcv2::InstallOutcome RegisterOpenChat() {
    const char *bad = nullptr;
    const Guards g = OpenChatGuards(&bad);
    if (bad) return {false, bad};
    if (g.sites == kOpenChatGuardsDirect) return Register("F03", kOpenChat, kOpenChatGuardsDirect);
    if (g.sites == kOpenChatGuardsNoEntry) return Register("F03", kOpenChat, kOpenChatGuardsNoEntry);
    return Register("F03", kOpenChat, kOpenChatGuards);
}
}  // namespace

// Review r3: a 26.x target (26.9.2: see ChatsGuards/OpenChatGuards) whose group is only partly present (26.10.0: chats.list.preselect
// reviewed unavailable) keeps F03 off as before (C2): any Bad group fails the whole node
// before a part installs. Absent groups (25.11.3) are skipped by the parts themselves.
extern "C" const char *KTCV2F03ListGroupsBad(void) {
    const char *why = nullptr;
    if (ktcv2::CheckVariant(kUpdateProfileGuards, sizeof(kUpdateProfileGuards) / sizeof(kUpdateProfileGuards[0]), &why) ==
            ktcv2::VariantState::Bad ||
        (ChatsGuards(&why), why) || (OpenChatGuards(&why), why) ||
        ktcv2::CheckVariant(kChatsTable, sizeof(kChatsTable) / sizeof(kChatsTable[0]), &why) == ktcv2::VariantState::Bad ||
        ktcv2::CheckVariant(kChatsBizboard, sizeof(kChatsBizboard) / sizeof(kChatsBizboard[0]), &why) ==
            ktcv2::VariantState::Bad)
        return why ? why : "site";
    return nullptr;
}

// Returns how many of the five groups (and 25.11.3's chats table) registered; logs each group (C13 via log).
extern "C" unsigned KTCV2F03InstallLists(const char **firstReason) {
    const ktcv2::InstallOutcome outcomes[] = {
        Register("F03", kFriends, kFriendsGuards),
        Register("F03", kClassic, kClassicGuards),
        Absent(kUpdateProfileGuards) ? kAbsent : Register("F03", kUpdateProfile, kUpdateProfileGuards),
        RegisterChats(),
        RegisterOpenChat(),
    };
    unsigned ok = 0;
    for (size_t i = 0; i < sizeof(outcomes) / sizeof(outcomes[0]); ++i) {
        ok += outcomes[i].ok ? 1 : 0;
        if (!outcomes[i].ok && firstReason && !*firstReason) *firstReason = outcomes[i].reason;
        ktcv2::Log({{"f", "F03"}, {"ev", "list_group"}, {"entry", kGroupNames[i]}, {"ok", outcomes[i].ok},
                    {"reason", outcomes[i].reason}});
    }
    if (!Absent(kChatsTable)) {  // 25.11.3 only
        const bool on = ktcv2::Pref(gen::kNodes[ktcv2::NodeIndex("F03")].prefKey);
        const ktcv2::InstallOutcome table = InstallChatsTable(on);
        ok += table.ok ? 1 : 0;
        if (!table.ok && firstReason && !*firstReason) *firstReason = table.reason;
        ktcv2::Log({{"f", "F03"}, {"ev", "list_group"}, {"entry", "chats_table"}, {"enabled", on}, {"ok", table.ok},
                    {"reason", table.reason}});
    }
    if (!Absent(kChatsBizboard)) {  // 25.11.3 only
        const bool on = ktcv2::Pref(gen::kNodes[ktcv2::NodeIndex("F03")].prefKey);
        const ktcv2::InstallOutcome bizboard = InstallChatsBizboard(on);
        ok += bizboard.ok ? 1 : 0;
        if (!bizboard.ok && firstReason && !*firstReason) *firstReason = bizboard.reason;
        ktcv2::Log({{"f", "F03"}, {"ev", "list_group"}, {"entry", "chats_bizboard"}, {"enabled", on},
                    {"ok", bizboard.ok}, {"reason", bizboard.reason}});
    }
    return ok;
}
