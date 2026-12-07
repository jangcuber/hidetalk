// F16 메시지 읽은 사람 보기: roster decisions (SPEC F16, EX-RR1, EX-RR2, C3). Pure.
// The glue reads the message identity, the room's activeMemberIDs/readMarks and the
// member profiles through verified ObjC getters and Mirror (no layout), then asks
// here who read the message. Names stay in the caller's strings; nothing is logged.
#pragma once
#include <cstdint>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace ktcv2 { namespace core { namespace receipts {

// The message as the cell shows it *now* (EX-RR1: read again on every tap).
struct Message {
    int64_t chat = 0;        // record.chatID
    int64_t log = 0;         // record.serverLogID; a failed/pending send has none (EX-RR2)
    int64_t sender = 0;      // record.userID
};

// Room facts at tap time.
struct Room {
    int64_t id = 0;          // Chat.id
    bool openChat = false;
    int64_t tableMyUserID = 0;  // ChattingTableViewController.myUserID (0 = unknown)
};

enum class Refusal {
    None,
    Identity,     // message not sent/confirmed (no serverLogID, no author) - EX-RR2
    OtherRoom,    // the cell's message belongs to another room than the open one
    Marks,        // activeMemberIDs/readMarks missing, unequal, invalid or contradictory
};

// EX-RR2: a row gets the tap only with a server-confirmed identity in this room.
inline Refusal CheckIdentity(const Message &m, const Room &room) {
    if (m.log <= 0 || m.sender <= 0 || m.chat <= 0) return Refusal::Identity;
    if (room.id <= 0 || room.id != m.chat) return Refusal::OtherRoom;
    return Refusal::None;
}

struct Profile {
    int64_t id = 0;
    std::string name;   // empty when the app has none
    bool isMe = false;  // OpenLinkUser.isMe (open chats only)
};

enum class Detail { None, Me, Sender };
struct Row {
    int64_t member = 0;
    std::string name;   // profile name, or the fallback for its detail
    Detail detail = Detail::None;
    bool read = false;
};

struct Roster {
    Refusal refusal = Refusal::None;
    std::vector<Row> rows;  // unsorted; the glue sorts by localized name
    unsigned ReadCount() const { unsigned n = 0; for (const Row &r : rows) n += r.read; return n; }
    unsigned UnreadCount() const { return unsigned(rows.size()) - ReadCount(); }
};

inline const char *Fallback(Detail d) { return d == Detail::Me ? "나" : d == Detail::Sender ? "보낸 사람" : "사용자"; }

// members/marks: Chat.activeMemberIDs and readMarks, index-aligned. The bubble's
// native unread number counts the same way (member neither sender nor me, mark <
// log), so the unread list length equals that number when both see the same room.
inline Roster Build(const Message &m, const Room &room, const std::vector<int64_t> &members,
                    const std::vector<int64_t> &marks, const std::vector<Profile> &profiles) {
    Roster out;
    if ((out.refusal = CheckIdentity(m, room)) != Refusal::None) return out;
    if (members.empty() || members.size() != marks.size()) { out.refusal = Refusal::Marks; return out; }
    // A duplicate is harmless only if its cursor agrees; never a partly counted list.
    std::unordered_map<int64_t, int64_t> markOf;
    for (size_t i = 0; i < members.size(); ++i) {
        if (members[i] <= 0 || marks[i] < 0) { out.refusal = Refusal::Marks; return out; }
        const auto in = markOf.emplace(members[i], marks[i]);
        if (!in.second && in.first->second != marks[i]) { out.refusal = Refusal::Marks; return out; }
    }
    std::unordered_map<int64_t, const Profile *> byID;
    int64_t openMe = 0;
    bool ambiguousMe = false;
    for (const Profile &p : profiles) {
        if (p.id <= 0) continue;
        byID[p.id] = &p;
        if (room.openChat && p.isMe) {
            if (openMe && openMe != p.id) ambiguousMe = true;
            openMe = p.id;
        }
    }
    // Open chats: the one isMe profile, else the table's account id; two isMe rows = unknown.
    int64_t me = room.tableMyUserID > 0 ? room.tableMyUserID : 0;
    if (room.openChat) me = ambiguousMe ? 0 : (openMe ? openMe : me);
    auto add = [&](int64_t id, bool read, Detail detail) {
        Row r;
        r.member = id;
        r.read = read;
        r.detail = detail;
        const auto p = byID.find(id);
        r.name = p != byID.end() && !p->second->name.empty() ? p->second->name : Fallback(detail);
        out.rows.push_back(std::move(r));
    };
    std::unordered_set<int64_t> seen;
    for (size_t i = 0; i < members.size(); ++i) {
        const int64_t id = members[i];
        if (!seen.insert(id).second) continue;
        const bool sender = id == m.sender, isMe = me > 0 && id == me;
        add(id, sender || isMe || marks[i] >= m.log, isMe ? Detail::Me : sender ? Detail::Sender : Detail::None);
    }
    // Normal rooms may leave the account out of activeMemberIDs; it has read what it shows.
    if (!room.openChat && me > 0 && seen.insert(me).second) add(me, true, Detail::Me);
    // The sender may have left the room: still listed, as having read its own message.
    if (seen.insert(m.sender).second) add(m.sender, true, Detail::Sender);
    return out;
}

// F15 EX-UNR9 (2026-12-02, full audit round 3 C-05): the app's bubble calculator
// stops at 99; the exact unread-reader count of a group bubble is the unread length of
// the same roster the F16 list shows (Build: per room type own account, i.e. the open
// chat's isMe profile, else the table account; sender and me read), so the bubble and
// the list never disagree (Codex re-check 20). -1 when the roster is refused.
inline int64_t BubbleUnread(const Message &m, const Room &room, const std::vector<int64_t> &members,
                            const std::vector<int64_t> &marks, const std::vector<Profile> &profiles = {}) {
    const Roster r = Build(m, room, members, marks, profiles);  // same fallbacks as the list
    return r.refusal == Refusal::None ? int64_t(r.UnreadCount()) : -1;
}

// What to put in the bubble's unread label. `shown` is the label's number now, `written`
// the number this tweak last wrote into that label (0 none). Only the app's cap "99" or
// our own earlier number (which may be stale after a read-mark change, re-check 20) is
// replaced: by the exact count when it is above 99, or by the now exact smaller count
// where we wrote before (the app's own value would be that count); 0 = everyone read:
// clear the text, as legacy (re-check 20b). -1: leave the text.
inline int64_t BubbleExactText(int64_t shown, int64_t written, int64_t exact) {
    const bool ours = written > 0 && shown == written;
    if (exact < 0 || !(shown == 99 || ours)) return -1;
    if (exact > 99) return exact == shown ? -1 : exact;
    if (!ours || exact == shown) return -1;
    return exact;  // ours: the smaller exact count, or 0 (clear)
}

}}}  // namespace ktcv2::core::receipts
