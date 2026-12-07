// F13 guards around the SQL display route (SPEC F13, EX-HIS2..5, C9).
//   RoomReadKind     which statements may carry an expanded body (exact 41-column room read)
//   StatementCopies  SQLite lifetime of the bytes we return (valid until step/reset/finalize)
//   Provenance       every value we generated -> the raw stored value (EX-HIS3, EX-HIS5)
//   WriteTarget      KakaoTalk message-table writes whose bound value we must restore (EX-HIS5)
//   DecideSwap       EX-HIS4 recheck before handing the native submenu a raw model
// Pure C++: no SQLite, ObjC or app types; the glue passes plain values.
#pragma once
#include <cstdint>
#include <cstring>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace ktcv2::core::history {

// ---- room reads -------------------------------------------------------------
// The room message list read (Message/OpenChatMessage joined with its thread
// table, 41 columns in this exact order, a read-only statement). Single-row and
// 32-column reads are never expanded: the native previousMessage refetch must
// see the raw body (EX-HIS3).
inline constexpr const char *kRoomColumns[41] = {
    "id", "referer", "digitalItemPackId", "status", "contactName", "supplement", "prevId", "type2",
    "leaveMemberUserId", "thumbnailHeight", "sentAt", "emoticonReplacementText", "extraInfo", "updateAt",
    "serverLogId", "type", "clientMsgId", "readAt", "message", "thumbnailUrl", "bookmark", "chatId",
    "thumbnailWidth", "joinMembersUserId", "emoticonSoundName", "inviterUserId", "leaveMemberIds", "attachment",
    "feedType", "userId", "scope", "threadID", "id", "chatID", "threadID", "count", "hasMention",
    "isParticipant", "isNotificationEnabled", "lastMessageID", "lastReadMessageID"};
enum RoomColumn : int { kColExtra = 12, kColLog = 14, kColType = 15, kColMessage = 18, kColChat = 21, kColUser = 29 };

// The single C9 value projection (EX-HIS6, F12; M4 review round 2 B10): svc.sql_text
// hands the app a provider's int64 only for the room read's type column, only from
// F12, and only the exact mappings stored deleted type -> displayed type: text
// 16385->1, and (2026-12-01 decision B, EX-DEL5) photo 16386->2, video
// 16387->3, voice 16389->5, multi-photo 16411->27. Any other value a provider returns
// is dropped (the native value is returned).
constexpr const char *kC9ProjectionOwner = "F12";
inline bool C9ProjectionAllowed(int column, long long native, long long projected) {
    if (column != kColType) return false;
    return (native == 16385 && projected == 1) || (native == 16386 && projected == 2) ||
           (native == 16387 && projected == 3) || (native == 16389 && projected == 5) ||
           (native == 16411 && projected == 27);
}
inline constexpr const char *kRoomPrefixes[2] = {
    "SELECT \"Message\".*, \"ChatThread\".* FROM \"Message\" LEFT JOIN \"ChatThread\" ON \"ChatThread\".\"threadID\" "
    "= \"Message\".\"serverLogId\" WHERE Message.chatId = ",
    "SELECT \"OpenChatMessage\".*, \"OpenChatThread\".* FROM \"OpenChatMessage\" LEFT JOIN \"OpenChatThread\" ON "
    "\"OpenChatThread\".\"threadID\" = \"OpenChatMessage\".\"serverLogId\" WHERE OpenChatMessage.chatId = "};

// 0 = normal room (Message, body encrypted at rest), 1 = OpenChat, -1 = not ours.
inline int RoomReadKind(const char *sql, bool readOnly, int columns, const char *const *names) {
    if (!sql || !readOnly || columns != 41 || !names) return -1;
    int kind = -1;
    for (int k = 0; k < 2; ++k)
        if (!std::strncmp(sql, kRoomPrefixes[k], std::strlen(kRoomPrefixes[k]))) kind = k;
    if (kind < 0) return -1;
    for (int i = 0; i < 41; ++i)
        if (!names[i] || std::strcmp(names[i], kRoomColumns[i])) return -1;
    return kind;
}

struct RowKey {
    int kind = -1;
    int64_t chat = 0, log = 0;
    bool Valid() const { return (kind == 0 || kind == 1) && chat > 0 && log > 0 && log < INT64_MAX; }
    bool operator<(const RowKey &o) const {
        return kind != o.kind ? kind < o.kind : chat != o.chat ? chat < o.chat : log < o.log;
    }
    bool operator==(const RowKey &o) const { return kind == o.kind && chat == o.chat && log == o.log; }
};

// ---- SQLite lifetime of returned bytes (EX-HIS2 for the SQL route) ------------
// sqlite3_column_text's pointer stays valid until the statement steps, resets or
// is finalized. A copy lives exactly that long and its address never changes
// while it lives (repeated text/bytes calls return the same buffer). When full,
// new copies are refused (the native value is returned) instead of evicting a
// buffer another thread may still be reading.
class StatementCopies {
public:
    explicit StatementCopies(size_t capacity = 256) : capacity_(capacity) {}
    const std::string *Get(uintptr_t stmt, int column) const {
        auto it = copies_.find(Key(stmt, column));
        return it == copies_.end() ? nullptr : &it->second;
    }
    const std::string *Put(uintptr_t stmt, int column, std::string value) {
        const uint64_t key = Key(stmt, column);
        if (auto it = copies_.find(key); it != copies_.end()) return &it->second;  // first value wins until Drop
        if (copies_.size() >= capacity_) return nullptr;
        return &copies_.emplace(key, std::move(value)).first->second;
    }
    void Drop(uintptr_t stmt) {
        for (auto it = copies_.begin(); it != copies_.end();)
            it = (it->first >> 8) == (uint64_t(stmt) & 0x00FFFFFFFFFFFFFFull) ? copies_.erase(it) : std::next(it);
    }
    size_t Size() const { return copies_.size(); }

private:
    static uint64_t Key(uintptr_t stmt, int column) {
        return ((uint64_t(stmt) & 0x00FFFFFFFFFFFFFFull) << 8) | uint64_t(column & 0xFF);
    }
    size_t capacity_;
    std::map<uint64_t, std::string> copies_;
};

// ---- provenance (EX-HIS3, EX-HIS5) ---------------------------------------------
// Only an exact value this process generated for a row proves an expansion; a
// separator inside an unknown body proves nothing. Entries are never evicted
// (a forgotten value could later be written back into KakaoTalk's DB); when the
// table is full the caller stops expanding new rows.
struct Generated {
    RowKey key;
    std::string raw;  // the stored column value we replaced (ciphertext for kind 0)
};

class Provenance {
public:
    Provenance(size_t maxEntries = 2048, size_t maxBytes = 16u << 20, size_t perRow = 4)
        : maxEntries_(maxEntries), maxBytes_(maxBytes), perRow_(perRow) {}

    // false: refused (full, or this row already has perRow generated values).
    bool Register(const RowKey &key, const std::string &generated, const std::string &raw) {
        if (!key.Valid() || generated.empty() || raw.empty() || generated == raw) return false;
        if (auto it = byValue_.find(generated); it != byValue_.end()) return it->second.key == key && it->second.raw == raw;
        unsigned &rows = perRowCount_[key];
        const size_t cost = generated.size() + raw.size();
        if (rows >= perRow_ || byValue_.size() >= maxEntries_ || bytes_ + cost > maxBytes_) return false;
        ++rows;
        bytes_ += cost;
        lengths_[generated.size()]++;
        byValue_.emplace(generated, Generated{key, raw});
        return true;
    }
    // Cheap pre-filter for hot paths (bind): no allocation for impossible lengths.
    bool MayContain(size_t length) const { return lengths_.count(length) != 0; }
    const Generated *Find(std::string_view value) const {
        if (!MayContain(value.size())) return nullptr;
        auto it = byValue_.find(std::string(value));
        return it == byValue_.end() ? nullptr : &it->second;
    }
    size_t Size() const { return byValue_.size(); }

private:
    size_t maxEntries_, maxBytes_, perRow_, bytes_ = 0;
    std::unordered_map<std::string, Generated> byValue_;
    std::map<RowKey, unsigned> perRowCount_;
    std::map<size_t, unsigned> lengths_;
};

// ---- write-back guard (EX-HIS5, C9) ---------------------------------------------
// A model built from an expanded row may be saved as a whole row by the app
// (GRDB UPDATE/INSERT of every column). Its "message" bind would then persist
// our display text into KakaoTalk's DB. Only writes to the two message tables
// are considered, and only an exact generated value is swapped back.
inline int WriteTableKind(const char *sql, bool readOnly) {
    if (!sql || readOnly) return -1;
    std::string_view s(sql);
    auto token = [&]() {
        while (!s.empty() && (s.front() == ' ' || s.front() == '\n' || s.front() == '\t')) s.remove_prefix(1);
        size_t n = 0;
        while (n < s.size() && s[n] != ' ' && s[n] != '\n' && s[n] != '\t' && s[n] != '(') ++n;
        std::string word(s.substr(0, n));
        s.remove_prefix(n);
        for (char &c : word) if (c >= 'a' && c <= 'z') c = char(c - 'a' + 'A');
        return word;
    };
    auto policy = [](const std::string &w) {
        return w == "ROLLBACK" || w == "ABORT" || w == "REPLACE" || w == "FAIL" || w == "IGNORE";
    };
    std::string w = token();
    if (w == "UPDATE" || w == "INSERT") {
        const bool insert = w == "INSERT";
        w = token();
        if (w == "OR") {
            if (!policy(token())) return -1;
            w = token();
        }
        if (insert) {
            if (w != "INTO") return -1;
            w = token();
        }
    } else if (w == "REPLACE") {
        if (token() != "INTO") return -1;
        w = token();
    } else {
        return -1;
    }
    if (w == "\"MESSAGE\"" || w == "MESSAGE") return 0;
    if (w == "\"OPENCHATMESSAGE\"" || w == "OPENCHATMESSAGE") return 1;
    return -1;
}

// The raw value to bind instead, or nullopt to keep the app's value.
inline std::optional<std::string> WritebackReplacement(const Provenance &p, int tableKind, std::string_view bound) {
    if (tableKind < 0) return std::nullopt;
    const Generated *g = p.Find(bound);
    if (!g || g->key.kind != tableKind) return std::nullopt;
    return g->raw;
}

// ---- EX-HIS4: recheck before the submenu works on a raw model --------------------
// Facts the glue gathered on the main thread right before the swap.
struct SwapFacts {
    bool featureOn = false;
    bool mainThread = false;
    bool generated = false;        // the handler's model carries a value we generated (provenance)
    bool roomTable = false;        // the target view lives in this room's verified chat table
    bool windowed = false;         // table and target view are in the same window
    bool uniqueVisibleCell = false;  // exactly one visible cell contains the target view
    bool layoutPass = false;       // called while drawing/measuring (never swap then)
    bool handlerUnchanged = false; // handler still holds the same model after the refetch
    bool freshIdentity = false;    // refetched model is the same (kind, chat, log)
    bool freshRaw = false;         // refetched model's stored body is the raw stored value
};

enum class Swap { NotNeeded, Apply, Refuse };
struct SwapDecision {
    Swap action;
    const char *reason;  // fixed reason code (C7)
};

inline SwapDecision DecideSwap(const SwapFacts &f) {
    if (!f.featureOn && !f.generated) return {Swap::NotNeeded, "off"};
    if (!f.generated) return {Swap::NotNeeded, "raw"};
    // From here the native menu would receive an expanded body: anything that is
    // not exactly the same row in the same visible room is refused and logged.
    if (!f.mainThread) return {Swap::Refuse, "thread"};
    if (f.layoutPass) return {Swap::Refuse, "layout"};
    if (!f.roomTable) return {Swap::Refuse, "table"};
    if (!f.windowed) return {Swap::Refuse, "window"};
    if (!f.uniqueVisibleCell) return {Swap::Refuse, "cell"};
    if (!f.handlerUnchanged) return {Swap::Refuse, "reused"};
    if (!f.freshIdentity) return {Swap::Refuse, "fresh_row"};
    if (!f.freshRaw) return {Swap::Refuse, "fresh_not_raw"};
    return {Swap::Apply, nullptr};
}

}  // namespace ktcv2::core::history
