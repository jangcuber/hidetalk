// F12 삭제된 메시지 보기: deleted-type projection and its write-back restore
// (SPEC F12, EX-DB1, EX-DEL1, C9, and the documented EX-HIS6 exception). Pure.
//   DecideProjection  which room-read rows show their stored deleted text as a text row
//   DeletedRows       (kind, chat, log) and (kind, row id) -> stored deleted type of
//                     every row we projected
//   UpdateKind / PlanRestore   EX-DB1/EX-DB2: the strict whole-row save of a projected
//                     row (WHERE "id"=? names it) binds the stored deleted type back at
//                     its SET parameter; a "type" write that could still persist a
//                     projection but cannot be proven is refused (fail closed); every
//                     other write passes untouched (statement reading: sql_update.hpp)
// The glue reads SQLite values and calls these with plain values; nothing here
// knows SQLite or the app.
#pragma once
#include <cstdint>
#include <cstring>
#include <algorithm>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>
#include "history_guard.hpp"
#include "sql_update.hpp"

namespace ktcv2::core::deleted {

using history::RowKey;

// Room-read columns besides history::RoomColumn (same exact 41-column read).
enum : int { kColId = 0, kColStatus = 3, kColScope = 30, kColThread = 31 };

constexpr int64_t kDeletedText = 16385;  // stored type of a text deleted for everyone
constexpr int64_t kDeletedOffset = 16384;
constexpr size_t kMaxBodyBytes = 16384;  // decrypted body bound (legacy value)

// Stored deleted type -> the type the room shows (SPEC F12; media 2026-12-01
// decision B, EX-DEL5): text 16385->1, photo 16386->2, video 16387->3, voice 16389->5,
// multi-photo 16411->27. Anything else is not projected (0).
inline int64_t DisplayType(int64_t stored) {
    switch (stored) {
        case 16385: return 1;
        case 16386: return 2;
        case 16387: return 3;
        case 16389: return 5;
        case 16411: return 27;
        default: return 0;
    }
}
// Whether `type` is a value the projection can show (a write of it may be ours).
inline bool IsDisplayType(int64_t type) { return type == 1 || type == 2 || type == 3 || type == 5 || type == 27; }
inline bool IsDeletedMedia(int64_t stored) { return DisplayType(stored) > 1; }

// EX-DEL5: what a deleted media row's attachment JSON (column 27; normal rooms
// decrypted by the app with the author id) must show before its bubble is projected,
// as read by the glue. Legacy rule: an HTTPS URL with a host and no user info; voice
// also a positive integer duration "d"; a multi-photo 2..30 such "imageUrls".
struct AttachmentFacts {
    bool dict = false;            // the attachment parsed as a JSON object
    bool url = false;             // "url" is a valid HTTPS URL (host, no user/password, <= 8 KiB)
    bool duration = false;        // "d" is a positive integer (voice)
    int imageUrls = -1;           // count of "imageUrls" when it is an array, else -1
    bool imageUrlsValid = false;  // every imageUrls entry is a valid HTTPS URL
};
inline bool MediaAttachmentOk(int64_t stored, const AttachmentFacts &a) {
    if (!a.dict) return false;
    switch (stored) {
        case 16386: case 16387: return a.url;
        case 16389: return a.url && a.duration;
        case 16411: return a.imageUrls >= 2 && a.imageUrls <= 30 && a.imageUrlsValid;
        default: return false;
    }
}

// Strict UTF-8 (no overlong forms, surrogates or values past U+10FFFF), for the
// open-chat body that is stored as plain text ("bounded UTF-8" condition).
inline bool ValidUtf8(const unsigned char *p, size_t n) {
    for (size_t i = 0; i < n;) {
        const unsigned char c = p[i];
        if (c < 0x80) { ++i; continue; }
        size_t len = 0;
        uint32_t cp = 0, min = 0;
        if ((c & 0xE0) == 0xC0) { len = 2; cp = c & 0x1F; min = 0x80; }
        else if ((c & 0xF0) == 0xE0) { len = 3; cp = c & 0x0F; min = 0x800; }
        else if ((c & 0xF8) == 0xF0) { len = 4; cp = c & 0x07; min = 0x10000; }
        else return false;
        if (i + len > n) return false;
        for (size_t k = 1; k < len; ++k) {
            if ((p[i + k] & 0xC0) != 0x80) return false;
            cp = (cp << 6) | (p[i + k] & 0x3F);
        }
        if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
        i += len;
    }
    return true;
}

struct RowFacts {
    int kind = -1;            // history::RoomReadKind of the statement (exact 41-column room read)
    int64_t type = 0;         // stored type (column 15)
    int64_t status = 0;       // 1 = server-confirmed
    int64_t scope = 0;        // 1 = main room; 3 = open-chat reply shared to the room from a thread
    int64_t thread = 0;       // threadID column (31)
    int64_t chat = 0, log = 0;
    int64_t id = 0;           // row id (column 0, the primary key a whole-row save names)
    bool bodyReadable = false;  // the stored body is present and decrypts/reads as bounded UTF-8
    bool mediaReadable = false; // deleted media: the attachment passes MediaAttachmentOk (EX-DEL5)
};

enum class Projection { Keep, Project };

// Every condition, or the native type (C3: a row we are unsure about stays deleted).
inline Projection DecideProjection(const RowFacts &f, bool on, bool tripped) {
    if (!on || tripped || f.kind < 0 || !DisplayType(f.type)) return Projection::Keep;
    // Main-room rows (scope 1), and in an open chat the thread replies shared to the
    // room (scope 3 with a thread id; legacy joinedRoomReplyProjected). Same exact
    // 41-column read, same EX-DB1 restore key (kind, chat, log).
    const bool shared = f.kind == 1 && f.scope == 3 && f.thread > 0;
    if (f.status != 1 || (f.scope != 1 && !shared)) return Projection::Keep;
    if (!RowKey{f.kind, f.chat, f.log}.Valid()) return Projection::Keep;
    if (IsDeletedMedia(f.type) ? !f.mediaReadable : !f.bodyReadable) return Projection::Keep;
    return Projection::Project;
}

// ---- EX-DEL12: the room table's previousMessage lookup ------------------------
// (Codex exdel12 rechecks 1-2) The one statement whose row F12 projects inside its own
// previousMessage(chat, log+1) call, compared token by token over the whole statement:
//   SELECT * FROM <Message|OpenChatMessage> WHERE <cond> ORDER BY serverLogId DESC LIMIT <v>
//   <cond> = chatId = <v> AND serverLogId < <v>, the whole condition in one pair of
//            parentheses, or each comparison in its own pair (GRDB's forms)
//   <v>    = `?` or a non-negative decimal integer literal (the shipped builds put the
//            chat id and the log bound into the text and bind nothing)
// Keywords any case; table and columns bare or double-quoted identifiers only (a
// single-quoted string is a constant, never a column). 0 = Message, 1 = OpenChatMessage,
// -1 = any other statement.
inline int PreviousMessageReadKind(const char *sql) {
    namespace su = sqlupdate;
    if (!sql) return -1;
    const auto tokens = su::Tokenize(sql);
    if (!tokens) return -1;
    std::vector<su::Token> t(tokens->begin(), tokens->end());
    if (!t.empty() && su::IsPunct(t.back(), ';')) t.pop_back();
    size_t i = 0;
    auto word = [&](const char *w) { return i < t.size() && su::IsWord(t[i], w) ? (++i, true) : false; };
    auto punct = [&](char c) { return i < t.size() && su::IsPunct(t[i], c) ? (++i, true) : false; };
    // Bare or double-quoted only (recheck 3 #2: `[x]` and backtick names are Idents too).
    const std::string_view text(sql);
    auto name = [&](const char *n) {
        if (i >= t.size() || t[i].kind != su::Tok::Ident || su::Lower(t[i].text) != n) return false;
        const char first = t[i].at < text.size() ? text[t[i].at] : '\0';
        if (t[i].quoted ? first != '"' : (first == '[' || first == '`')) return false;
        ++i;
        return true;
    };
    auto value = [&]() {
        if (i >= t.size()) return false;
        const su::Token &k = t[i];
        const bool ok = (k.kind == su::Tok::Param && k.anonymous) ||
                        (k.kind == su::Tok::Number && !k.text.empty() &&
                         k.text.find_first_not_of("0123456789") == std::string::npos);
        if (ok) ++i;
        return ok;
    };
    if (!word("select") || !punct('*') || !word("from")) return -1;
    int kind = -1;
    if (name("message")) kind = 0;
    else if (name("openchatmessage")) kind = 1;
    else return -1;
    if (!word("where")) return -1;
    auto comparisons = [&](bool each) {
        if (each && !punct('(')) return false;
        if (!name("chatid") || !punct('=') || !value()) return false;
        if (each && !punct(')')) return false;
        if (!word("and")) return false;
        if (each && !punct('(')) return false;
        if (!name("serverlogid") || !punct('<') || !value()) return false;
        if (each && !punct(')')) return false;
        return true;
    };
    const size_t start = i;
    bool cond = comparisons(false);
    if (!cond) {
        i = start;
        cond = punct('(') && comparisons(false) && punct(')');
    }
    if (!cond) {
        i = start;
        cond = comparisons(true);
    }
    if (!cond || !word("order") || !word("by") || !name("serverlogid") || !word("desc") || !word("limit") || !value())
        return -1;
    return i == t.size() ? kind : -1;
}

// ---- EX-DEL2: a row deleted while the room is open (display only) ----------
// The app turns the open row into its in-memory DeletedMessage without the room
// read, so nothing is projected. Instead the cell shows a tweak-owned overlay with
// the body the model's record still holds (2026-12-01 decision (나)): no app
// model, read result or update call changes, so there is nothing for EX-DB1 to restore.
struct LiveFacts {
    bool deletedModel = false;  // the cell's model is exactly TalkAppBase.DeletedMessage
    bool roomTable = false;     // drawn by the room table controller (table.delegate == controller)
    RowFacts row;               // kind 0/1 from the record type; values from the in-memory record
};

// Same row rules as the projection (text only, status 1, scope 1 or a shared
// open-chat reply, readable bounded body), on the exact deleted model in the room table.
inline bool DecideOverlay(const LiveFacts &f, bool on, bool tripped) {
    // Text only: a live deleted media row has no tweak-drawable body (EX-DEL5 is the room read).
    return f.deletedModel && f.roomTable && f.row.type == kDeletedText &&
           DecideProjection(f.row, on, tripped) == Projection::Project;
}

// Whole lines of `lineHeight` that fit `available` points (0..maxLines).
inline int FittingLines(double available, double lineHeight, int maxLines) {
    if (!(available > 0) || !(lineHeight > 0) || maxLines <= 0) return 0;
    const double lines = available / lineHeight;
    return lines >= maxLines ? maxLines : int(lines);
}

// Rows projected in this process. Bounded; when full, new rows are not projected
// (fail closed: a row we could not remember must not be shown as text, because its
// write-back could then not be restored, EX-DB1).
class DeletedRows {
public:
    explicit DeletedRows(size_t capacity = 8192) : capacity_(capacity) {}
    // True when `key` is (now) remembered with `stored` under row `id` (EX-DB2: the
    // id is how a later save names its row). A key or id already bound differently
    // is refused (the caller must not project).
    bool Remember(const RowKey &key, int64_t stored, int64_t id) {
        if (!key.Valid() || !DisplayType(stored) || id <= 0) return false;
        auto it = rows_.find(key);
        auto byId = ids_.find({key.kind, id});
        // A known message read again: same stored type, and this id names it (its first
        // id, or one a rebound save moved it to: Alias).
        if (it != rows_.end()) return it->second.stored == stored && byId != ids_.end() && byId->second == key;
        if (byId != ids_.end()) return false;  // this row id already names another message
        if (rows_.size() >= capacity_) return false;
        rows_.emplace(key, Entry{stored, id});
        ids_.emplace(std::make_pair(key.kind, id), key);
        ++perKind_[key.kind & 1];
        ++logs_[{key.kind, key.log}];
        if (IsDeletedMedia(stored)) ++mediaChats_[{key.kind, key.chat}];
        return true;
    }
    int64_t Stored(const RowKey &key) const {
        auto it = rows_.find(key);
        return it == rows_.end() ? 0 : it->second.stored;
    }
    // Codex round 3 #1: a save we rebound wrote the projected message at row `id` (an
    // INSERT OR REPLACE may move it to a new row id). That id now names the message, so
    // the next save of it by id is restored too. Only for a message we projected.
    void Alias(const RowKey &key, int64_t id) {
        if (id <= 0 || !rows_.count(key)) return;
        auto it = ids_.find({key.kind, id});
        if (it == ids_.end() && ids_.size() >= 2 * capacity_) return;  // bounded; an unknown id is probed (D1)
        ids_[{key.kind, id}] = key;  // re-check D1: replaces a stale mapping of that id
    }
    // Re-check D1: the id no longer names `key` (a row proof found it elsewhere): forget
    // that mapping so the next save at that id is probed, not trusted.
    void Unalias(const RowKey &key, int64_t id) {
        auto it = ids_.find({key.kind, id});
        if (it != ids_.end() && it->second == key) ids_.erase(it);
    }
    // The projected row named by (kind, row id), or nullopt.
    std::optional<RowKey> ById(int kind, int64_t id) const {
        auto it = ids_.find({kind, id});
        if (it == ids_.end()) return std::nullopt;
        return it->second;
    }
    bool AnyOfKind(int kind) const { return (kind == 0 || kind == 1) && perKind_[kind] > 0; }
    // EX-DEL6: a projected deleted media row exists in this room (the viewer rewrite gate).
    bool AnyMediaInChat(int kind, int64_t chat) const { return mediaChats_.count({kind, chat}) != 0; }
    bool Contains(const RowKey &key) const { return rows_.count(key) != 0; }
    // EX-DB7: some projected message of this kind has this serverLogId (the app's real
    // unique key is serverLogId alone, so a write of that serverLogId may reach it).
    bool AnyWithLog(int kind, int64_t log) const { return logs_.count({kind, log}) != 0; }
    bool Empty() const { return rows_.empty(); }
    size_t Size() const { return rows_.size(); }
    // Deep review L4: Remember refused because the registry is at capacity (not an id clash).
    bool Full() const { return rows_.size() >= capacity_; }

private:
    struct Entry { int64_t stored; int64_t id; };
    size_t capacity_;
    std::map<RowKey, Entry> rows_;
    std::map<std::pair<int, int64_t>, RowKey> ids_;
    size_t perKind_[2] = {0, 0};
    std::map<std::pair<int, int64_t>, size_t> mediaChats_;
    std::map<std::pair<int, int64_t>, size_t> logs_;
};

// ---- EX-DB1 / EX-DB2: the app saving a projected row as a whole ---------------
// GRDB saves a record as `UPDATE "Message" SET "a"=?, ..., "type"=?, ... WHERE "id"=?`,
// and may insert/replace/upsert it as `INSERT [OR REPLACE] INTO "Message" (...) VALUES
// (?, ...) [ON CONFLICT ... DO UPDATE SET "a"=excluded."a", ...]`.
// 0 = Message, 1 = OpenChatMessage, 2 = an unparsed write naming both (ambiguous),
// -1 = anything else (read-only, other tables,
// other statements). Any UPDATE/INSERT/REPLACE form on the two tables counts (OR
// conflict clause, schema prefix, any quoting or case).
inline int UpdateKind(const char *sql, bool readOnly) {
    if (!sql || readOnly) return -1;
    // Codex re-check 12: SQLite accepts a leading UTF-8 BOM and empty statements (`;`)
    // before the write; both are skipped here, so such a write is judged (and, since the
    // planner cannot parse it, refused) instead of passing unseen.
    if (!std::strncmp(sql, "\xEF\xBB\xBF", 3)) sql += 3;
    const auto w = sqlupdate::ParseWrite(sql);
    if (w.table.empty()) {
        // Not readable as a write on a table. Decide from tokens (comments and literals
        // removed; Codex round 4 D5): only a statement whose first word is a write verb or
        // WITH, and that names a message table as an identifier, is ours to judge (a
        // "type" write on it is then refused below). Untokenizable text: the raw words.
        const auto toks = sqlupdate::Tokenize(sql);
        size_t lead = 0;
        while (toks && lead < toks->size() && sqlupdate::IsPunct((*toks)[lead], ';')) ++lead;
        if (toks && lead < toks->size()) {
            const sqlupdate::Token &first = (*toks)[lead];
            if (!sqlupdate::IsWord(first, "update") && !sqlupdate::IsWord(first, "insert") &&
                !sqlupdate::IsWord(first, "replace") && !sqlupdate::IsWord(first, "with"))
                return -1;
            bool normal = false, open = false;
            for (size_t j = 0; j < toks->size(); ++j) {
                const auto &k = (*toks)[j];
                // A string names a table only where a table goes (after UPDATE / INTO);
                // elsewhere it is a literal (re-check 2: `WHERE type='Message'`).
                // Re-check 15: also after `UPDATE OR <conflict>` / `INSERT OR <conflict>`.
                const bool afterConflict = j > 1 && sqlupdate::IsWord((*toks)[j - 2], "or") &&
                                           (sqlupdate::IsWord((*toks)[j - 1], "abort") || sqlupdate::IsWord((*toks)[j - 1], "fail") ||
                                            sqlupdate::IsWord((*toks)[j - 1], "ignore") || sqlupdate::IsWord((*toks)[j - 1], "replace") ||
                                            sqlupdate::IsWord((*toks)[j - 1], "rollback"));
                if (k.kind == sqlupdate::Tok::String &&
                    !(j > 0 && (sqlupdate::IsWord((*toks)[j - 1], "update") || sqlupdate::IsWord((*toks)[j - 1], "into") ||
                                sqlupdate::IsPunct((*toks)[j - 1], '.') || afterConflict)))  // re-check 3: main.'Message'
                    continue;
                if (!sqlupdate::detail::TableToken(k)) continue;
                const std::string name = sqlupdate::detail::NameOf(k);
                normal = normal || name == "message";
                open = open || name == "openchatmessage";
            }
            if (normal && open) return 2;  // both (re-check 4): the glue refuses while either table has projections
            return open ? 1 : normal ? 0 : -1;
        }
        // Untokenizable text: the raw words. Re-check 16: "message" outside "openchatmessage"
        // counts too, so text naming both is ambiguous (2), not OpenChatMessage.
        const std::string all = sqlupdate::Lower(sql);
        const bool open = all.find("openchatmessage") != std::string::npos;
        bool normal = false;
        for (size_t at = all.find("message"); at != std::string::npos && !normal; at = all.find("message", at + 1))
            normal = !(at >= 8 && all.compare(at - 8, 8, "openchat") == 0);
        if (open && normal) return 2;
        return open ? 1 : normal ? 0 : -1;
    }
    if (w.verb == sqlupdate::Verb::Other) return -1;
    if (w.table == "message") return 0;
    if (w.table == "openchatmessage") return 1;
    return -1;
}

// Whether this write may store a value in the "type" column: a written column named
// type (any quoting or case, row-value targets, an INSERT without a column list, an
// upsert DO UPDATE), or, when the statement could not be read, any token naming type.
// A column that only reads "type" in its expression is not a type write (review B5).
inline bool MaySetType(const sqlupdate::Write &w) {
    return w.parsed ? w.Sets("type") : w.mentionsType;
}

// What the step filter does with one write statement while anything is projected
// (EX-DB1, fail closed). Pass: step as the app asked. Rebind: bind `stored` at
// `index` (the type parameter of a strict save, SQLite numbering), then step.
// Refuse: return an error instead of stepping, because this write could store a
// projected display type and the restore cannot be proven.
// ProbeById (Codex round 4 D1): an id-only save at a row id we do not know; the glue
// reads that row on the statement's connection and ProbeCheck decides.
enum class RestoreAction { Pass, Rebind, Refuse, ProbeById, ProbeTombstones };
struct RestorePlan {
    RestoreAction action = RestoreAction::Pass;
    int index = 0;
    int64_t stored = 0;
    const char *reason = nullptr;  // Refuse: shape | expanded | value | identity | upsert
    int64_t written = 0;           // Rebind: the app's own value at `index` (bound back after the execution)
    RowKey key;                    // Rebind: the projected message this save writes
    int64_t aliasId = 0;           // Rebind: the row id the save names (DeletedRows::Alias once it is rebound)
    // Rebind is only a proposal: the glue reads the row on the same connection first
    // (RowCheck, Codex full N2/N3/N5) and refuses when it is not exactly this message
    // stored with `stored` (at row `verifyId` when that is non-zero).
    int64_t verifyId = 0;
    bool idOnly = false;           // the save names its row by id only (writes no chatId/serverLogId)
    bool mainSchema = false;       // the write names main.<table>: the proof reads main too (D4)
    // After the write succeeded, the glue reads the message's row id on the same
    // connection and records it (DeletedRows::Alias): an INSERT/REPLACE/upsert may give
    // the message a new id, explicit or SQLite-assigned (D1/R3). Never before success.
    bool reconcileId = false;
    // ProbeById for an INSERT/REPLACE with a partial identity (re-check D2): the row at
    // that id is replaced by a new one whose missing chat/log take their defaults, so if
    // that row is a projected message the save is refused; any other row passes.
    bool replaceProbe = false;
    // ProbeTombstones (Codex 12/02 re-check 9): a write whose key we never projected that
    // may still land on a stored tombstone: the rows at verifyId (when non-zero) and with
    // serverLogId = givenLog are read (EX-DB6, 2026-12-02: the app's real key is the
    // single-column `serverLogId integer UNIQUE`; a (chatId, serverLogId) key is a subset of
    // that read). uniqueCheck: the table's unique keys must all be known ones
    // ({serverLogId} or {chatId, serverLogId}); otherwise the write passes unrestored.
    bool uniqueCheck = false;
    // ProbeById for an UPDATE that also writes one identity component (re-check 2).
    bool hasChat = false, hasLog = false;
    int64_t givenChat = 0, givenLog = 0;
    // ProbeTombstones: the write names a row id (verifyId); absent, no row is read by id
    // (Codex exdb6 #3: an omitted id is not id 0).
    bool hasId = false;
    // Rebind of an INSERT/REPLACE that writes an explicit row id (any value): the glue checks
    // the row at destId is absent or this message (Codex exdb6-2: a REPLACE onto an id the
    // registry still maps to this message, or a non-positive id, may hold another row).
    bool hasDest = false;
    int64_t destId = 0;
    // ProbeTombstones: a plain INSERT (no REPLACE) with ON CONFLICT DO NOTHING and no DO
    // UPDATE never modifies an existing row (Codex exdb6-2 #2). The glue passes it only when
    // the table has a known unique key, so any row the probe finds is a conflict (skipped).
    bool keepsExisting = false;
    // ProbeTombstones from an UPDATE by message key (not an INSERT/REPLACE): a display value
    // onto a stored deleted row stays refused there (no batch-abort case; the row may be one
    // we projected that another connection moved).
    bool fromUpdate = false;
};

// A pass that the glue logs (reason, status 0): the app's own write goes through unrestored.
inline RestorePlan Passed(const char *reason) {
    RestorePlan p;
    p.reason = reason;
    return p;
}

inline RestorePlan Refused(const char *reason) {
    RestorePlan p;
    p.action = RestoreAction::Refuse;
    p.reason = reason;
    return p;
}

// What the glue found for the proposed message on the statement's own connection:
// `SELECT id, type FROM <table> WHERE chatId=? AND serverLogId=? LIMIT 2`.
struct FoundRow { int64_t id = 0; int64_t type = 0; bool integers = false; };
// The final decision on a proposed rebind:
//  Rebind  exactly one row holds the message with the stored deleted type, at the row
//          the save names (UPDATE / upsert by id).
//  Pass    an id-only save (SET type=? WHERE id=n) whose row n is not this message
//          (the id was reused, or this store never held it): the app's own row.
//  Refuse  anything else: the message absent from this store for an INSERT/REPLACE
//          (another database, a rolled-back move), more than one row, a row no longer
//          stored deleted, or a save that writes the message's identity into another row.
enum class Check { Rebind, Pass, Refuse };
// D1: what the glue found at the row id an id-only save names:
// `SELECT chatId, serverLogId, type FROM <table> WHERE id=?`. Rebind only when that row
// is a remembered message still stored with its deleted type and the save writes that
// type's display value; any other row (or none) is the app's own: Pass.
struct IdRow {
    int64_t chat = 0, log = 0, type = 0;
    bool integers = false;     // chatId, serverLogId and type are all integers
    bool typeInteger = false;  // type alone is an integer (re-check 8: a NULL key column must not hide a tombstone)
    int64_t id = 0;            // the row id (Codex exdb6-4: a projected row whose key changed is still ours by id)
    bool hasId = false;
};
inline RestorePlan ProbeCheck(const DeletedRows &rows, const RestorePlan &plan, const IdRow *found, size_t count) {
    RestorePlan pass;
    if (plan.action != RestoreAction::ProbeById) return pass;
    // Re-check 8 / DB fuzz: a row at that id whose type is a deleted type (whatever its key
    // columns hold) never receives a display value from a save we cannot prove is the exact
    // rebind of that remembered message (decided below for a fully readable row).
    for (size_t k = 0; k < count; ++k)
        if (found[k].typeInteger && DisplayType(found[k].type) != 0 && IsDisplayType(plan.written) &&
            (!found[k].integers || count != 1 || plan.replaceProbe))
            return Refused("verify");
    if (plan.replaceProbe) {
        for (size_t k = 0; k < count; ++k) {
            if (!found[k].integers) return Refused("verify");
            if (rows.Stored({plan.key.kind, found[k].chat, found[k].log})) return Refused("identity");
        }
        return pass;  // the row at that id is not a projected message
    }
    // Re-check 6: a full-identity save that writes a projected message's key with that
    // message's display value is checked against the destination first, whatever the
    // source row looks like: unless the row at that id is readably that same message, it
    // is refused (a NULL or missing source identity used to pass before this check).
    if (plan.hasChat && plan.hasLog) {
        const int64_t given = rows.Stored({plan.key.kind, plan.givenChat, plan.givenLog});
        if (given && plan.written == DisplayType(given) &&
            !(count == 1 && found[0].integers && found[0].chat == plan.givenChat && found[0].log == plan.givenLog))
            return Refused("identity");
    }
    if (count != 1 || !found[0].integers) return pass;
    const RowKey key{plan.key.kind, found[0].chat, found[0].log};
    const int64_t stored = rows.Stored(key);
    // DB fuzz (2026-12-02, harm:deleted_lost): the row at that id holds a deleted type
    // (any message, remembered or not: a resync, a rollback or a reused id put it there)
    // and the save writes a display value: only the exact rebind below may go ahead; a
    // pass would replace that tombstone with a display value for good.
    const bool tombstone = DisplayType(found[0].type) != 0;
    const bool identityChange = (plan.hasChat && plan.givenChat != found[0].chat) || (plan.hasLog && plan.givenLog != found[0].log);
    if (tombstone && IsDisplayType(plan.written) &&
        !(stored && stored == found[0].type && plan.written == DisplayType(stored) && !identityChange))
        return Refused(identityChange ? "identity" : "verify");
    // Re-check 3: the remembered message whose stored type changed since (e.g. another
    // deleted kind), saved with the old projection's display value: refused, so a stale
    // cached model never writes its display type over the newer stored type.
    if (stored && found[0].type != stored && found[0].type != plan.written && plan.written == DisplayType(stored))
        return Refused("verify");
    // A projected message at that id whose identity this save changes: refused (the row
    // would leave the projection with no proof of what it becomes).
    const bool moved = (plan.hasChat && plan.givenChat != found[0].chat) || (plan.hasLog && plan.givenLog != found[0].log);
    // A projected message's identity written, with its display value, into a row that is
    // not that message: refused (Codex round 3 #1 rule, kept under the always-probe path).
    if (moved && plan.hasChat && plan.hasLog) {
        const int64_t given = rows.Stored({plan.key.kind, plan.givenChat, plan.givenLog});
        if (given && plan.written == DisplayType(given)) return Refused("identity");
    }
    // Re-check 5: refused only while that row still holds its tombstone (a row that has
    // legitimately returned to an ordinary type keeps whatever the app writes).
    if (stored && moved && found[0].type == stored && plan.written == DisplayType(stored)) return Refused("identity");
    if (moved) return pass;  // another identity written over a row that is not (or no longer) projected: the app's own
    if (!stored || stored != found[0].type || plan.written != DisplayType(stored)) return pass;
    RestorePlan out = plan;
    out.action = RestoreAction::Rebind;
    out.stored = stored;
    out.key = key;
    out.aliasId = plan.verifyId;  // this id now names the message (recorded after success)
    return out;
}

// Codex exdb6-3 A1: an INSERT [OR REPLACE] ... ON CONFLICT [target] DO NOTHING (no DO
// UPDATE) is a no-op when the row holding its key already exists and the clause's target
// is that key or absent (any conflict): SQLite changes nothing. The key it writes (chat,
// log), for the glue to read; nullopt when the shape is not that.
struct NoopKey { int64_t chat = 0, log = 0; bool singleTarget = false, anyTarget = false, mainTable = false; };
inline std::optional<NoopKey> NoopConflictKey(std::string_view prepared, std::optional<std::string_view> expanded) {
    namespace su = sqlupdate;
    const su::Write w = su::ParseWrite(prepared);
    // Codex exdb6-4: a strict single-row write only (plain bound values; an expression such
    // as serverLogId=?+1 would conflict on another key than the one read).
    if (!w.parsed || !w.strict || w.verb == su::Verb::Update || !w.upsertNothing || w.upsertUpdate || !w.nothingSimple ||
        !expanded)
        return std::nullopt;
    const bool any = w.nothingTarget.empty();
    const bool single = w.nothingTarget == std::vector<std::string>{"serverlogid"};
    const bool pair = w.nothingTarget == std::vector<std::string>{"chatid", "serverlogid"} ||
                      w.nothingTarget == std::vector<std::string>{"serverlogid", "chatid"};
    if (!any && !single && !pair) return std::nullopt;
    const auto values = su::ExpandedValues(*expanded, prepared);
    if (!values || values->size() != w.targets.size()) return std::nullopt;
    const int c = w.ParamOf("chatid"), l = w.ParamOf("serverlogid");
    if (!c || !l || !(*values)[size_t(c - 1)].integer || !(*values)[size_t(l - 1)].integer) return std::nullopt;
    return NoopKey{(*values)[size_t(c - 1)].v, (*values)[size_t(l - 1)].v, single, any, w.schema.empty() || w.schema == "main"};
}

// What the glue found for ProbeTombstones: the rows at the written id (when one is written)
// and at the key the write can conflict on (EX-DB6: serverLogId alone when the table's
// key is the single-column one and the write may REPLACE; else (chatId, serverLogId)),
// and whether the table has a unique key that is not a known one. Pass only when no such row holds a deleted type or a remembered message.
// EX-DB6 (2026-12-02, independent review + coordinator): an unknown or unreadable unique
// key never aborts the app's write (the app's batch save stops at its first error and
// would lose incoming messages); it passes unrestored, reason "unique" (logged, no abort).
inline RestorePlan TombstoneCheck(const DeletedRows &rows, const RestorePlan &plan, const IdRow *found, size_t count,
                                  bool otherUnique) {
    RestorePlan pass;
    if (plan.action != RestoreAction::ProbeTombstones) return pass;
    if (plan.uniqueCheck && otherUnique) { pass.reason = "unique"; return pass; }
    // Codex re-check 10: the read is LIMIT 4; a full answer may hide a further row.
    if (count >= 4) return Refused("verify");
    for (size_t k = 0; k < count; ++k) {
        // A row we projected, by its key or (its key changed since, Codex exdb6-4) by its id.
        if (found[k].integers && rows.Stored({plan.key.kind, found[k].chat, found[k].log})) return Refused("identity");
        // Not by id (Codex exdb6-5/-6): a recorded id can be stale (a rolled-back rebind's id
        // reused by an ordinary or another deleted message) and refusing it aborts the
        // app's batch. Residual (morning list): a projected row whose key later changed
        // is not recognised here.
    }
    // A row whose type is not an integer is not one we projected (only integer types are):
    // the app's own (exdb6-4: never an abort for it).
    // Second independent review (12/03) / coordinator: a display value onto a stored deleted
    // row we never projected is the app's own write (legacy passes it): never aborted (the
    // app's batch runs in one transaction; an abort loses every other message). Passed and
    // logged, reason "tombstone".
    for (size_t k = 0; k < count; ++k)
        if (found[k].typeInteger && DisplayType(found[k].type) != 0 && IsDisplayType(plan.written)) {
            if (plan.fromUpdate) return Refused("verify");
            pass.reason = "tombstone";
            return pass;
        }
    return pass;
}

// EX-DB7 (2026-12-04 deep review M1): outside the app's transaction (autocommit) no row
// proof is taken. A checked write that names no projected message (its key, its
// serverLogId and its row id are all unknown to the registry) is the app's own save of a
// message F12 never showed: it passes unrestored (logged, reason "autocommit") instead of
// aborting the app's write. A save by row id (ProbeById) is passable only after the glue's
// row read passes it (no deleted row there); an UPDATE by key never is. A rebind (a projected message itself), an id-only save and
// anything naming a projected key, serverLogId or id keep the refusal.
inline bool AutocommitPassable(const DeletedRows &rows, const RestorePlan &plan) {
    const int kind = plan.key.kind;
    if (plan.action == RestoreAction::ProbeById) {
        if (!plan.hasChat || !plan.hasLog || plan.idOnly || plan.replaceProbe) return false;
        if (rows.Contains({kind, plan.givenChat, plan.givenLog}) || rows.AnyWithLog(kind, plan.givenLog)) return false;
        return !rows.ById(kind, plan.verifyId);
    }
    if (plan.action == RestoreAction::ProbeTombstones) {
        // Codex review-fixes r2 #1: an UPDATE by message key is refused over a deleted row
        // inside a transaction (TombstoneCheck fromUpdate); without the read it keeps the refusal.
        if (plan.fromUpdate) return false;
        if (plan.hasLog && rows.AnyWithLog(kind, plan.givenLog)) return false;
        if (plan.hasChat && plan.hasLog && rows.Contains({kind, plan.givenChat, plan.givenLog})) return false;
        if (!plan.hasLog && !plan.hasId) return false;  // nothing names the row: keep the refusal
        return !(plan.hasId && rows.ById(kind, plan.verifyId));
    }
    return false;
}

// EX-DB7 / deep review M2: inside the app's transaction, an INSERT/REPLACE of a message F12
// never projected (no row id written, its key and serverLogId unknown to the registry) can
// only reach rows that TombstoneCheck passes (no row holding that serverLogId is projected),
// so the glue passes it without reading the table (on a table with no declared REPLACE
// conflict policy). An UPDATE (ProbeById / fromUpdate) still reads its row.
inline bool TombstoneProbeNeedless(const DeletedRows &rows, const RestorePlan &plan) {
    return plan.action == RestoreAction::ProbeTombstones && !plan.hasId && !plan.fromUpdate && plan.hasLog &&
           AutocommitPassable(rows, plan);
}

inline Check RowCheck(const RestorePlan &plan, const FoundRow *rows, size_t count) {
    if (plan.action != RestoreAction::Rebind) return Check::Pass;
    for (size_t k = 0; k < count; ++k)
        if (!rows[k].integers) return Check::Refuse;
    if (count == 1 && rows[0].type == plan.stored && (plan.verifyId == 0 || rows[0].id == plan.verifyId))
        return Check::Rebind;
    if (plan.idOnly && plan.verifyId != 0 && count <= 1 && (count == 0 || rows[0].id != plan.verifyId))
        return Check::Pass;
    return Check::Refuse;
}


// `prepared` is sqlite3_sql; `expanded` is sqlite3_expanded_sql when it was read
// completely, nullopt when unavailable or longer than the inspection bound.
// EX-DB2 (review B1/B5, 2026-12-01):
//  - A write that does not write "type", or any write while no row of that table
//    was projected, passes (nothing it does can persist a projection).
//  - Only a strict single-row save is rebound (sql_update ParseWrite). The message
//    is named by the (chatId, serverLogId) the save writes when it writes both, else
//    by its row id (Codex round 3 #1, 2026-12-01):
//    UPDATE ... WHERE "id"=n: the written message must be the one recorded at n; a
//      projected message written at an id we never saw is refused.
//    INSERT / REPLACE (EX-DB3): the VALUES row itself; an id it names must not record
//      another projected message. Its id becomes an alias of the message (Alias).
//    INSERT ... ON CONFLICT (target) DO UPDATE SET type=...: SQLite updates the row the
//      target names (Codex round 3 #2), so only target "id" or (chatId, serverLogId),
//      with id and message naming the same projected row, is rebound.
//    A strict save of a row we did not project, or one writing a type other than
//    the projected display type, passes.
//  - Any other "type" write on a table with projected rows (multi-row WHERE,
//    multi-row VALUES, INSERT ... SELECT, numbered/named parameters, expressions,
//    upsert assignments other than excluded.<same column>, unreadable text) is refused.
// DB fuzz U4 (2026-12-02): `UPDATE <t> SET ... WHERE "chatId"=? AND "serverLogId"=?` (plain
// parameters only, in either order, nothing after): the 1-based parameter indexes of the
// two key values, else {0, 0}.
inline std::pair<int, int> UpdateByKeyParams(std::string_view prepared) {
    namespace su = sqlupdate;
    const auto toks = su::Tokenize(prepared);
    if (!toks || toks->empty() || !su::IsWord(toks->front(), "update")) return {0, 0};
    const auto &t = *toks;
    size_t where = 0;
    int params = 0, depth = 0;
    for (size_t i = 0; i < t.size(); ++i) {
        if (su::IsPunct(t[i], '(')) ++depth;
        if (su::IsPunct(t[i], ')')) --depth;
        if (t[i].kind == su::Tok::Param) {
            if (!t[i].anonymous) return {0, 0};
            ++params;
        }
        if (depth == 0 && su::IsWord(t[i], "where")) { where = i; break; }
    }
    if (!where) return {0, 0};
    size_t i = where + 1;
    int chatParam = 0, logParam = 0;
    for (int part = 0; part < 2; ++part) {
        if (part == 1) {
            if (i >= t.size() || !su::IsWord(t[i], "and")) return {0, 0};
            ++i;
        }
        if (i + 2 >= t.size() || t[i].kind != su::Tok::Ident || !su::IsPunct(t[i + 1], '=') ||
            t[i + 2].kind != su::Tok::Param || !t[i + 2].anonymous)
            return {0, 0};
        const std::string col = su::Lower(t[i].text);
        ++params;
        if (col == "chatid" && !chatParam) chatParam = params;
        else if (col == "serverlogid" && !logParam) logParam = params;
        else return {0, 0};
        i += 3;
    }
    if (i < t.size() && !(su::IsPunct(t[i], ';') && i + 1 == t.size())) return {0, 0};
    return {chatParam, logParam};
}

// INSERT OR REPLACE / REPLACE (the write deletes conflicting rows on any unique index).
inline bool IsReplace(std::string_view prepared) {
    namespace su = sqlupdate;
    const auto toks = su::Tokenize(prepared);
    if (!toks) return true;  // unreadable: treat as the stricter case
    // Codex re-check 14: no token cap (a long WITH prefix hid a REPLACE). The conflict
    // keyword is read at the top level only, up to INTO (insert) or SET (update).
    int depth = 0;
    for (const auto &t : *toks) {
        if (su::IsPunct(t, '(')) ++depth;
        else if (su::IsPunct(t, ')')) --depth;
        else if (depth == 0 && su::IsWord(t, "replace")) return true;
        else if (depth == 0 && (su::IsWord(t, "into") || su::IsWord(t, "set"))) return false;
    }
    return false;
}

// The integer an UPDATE-by-key writes into "type" (SET "type"=? as a plain parameter), or
// -1 when it cannot be read (then the write is refused).
inline int64_t WrittenTypeForKeyUpdate(const std::vector<sqlupdate::Value> &values, std::string_view prepared) {
    namespace su = sqlupdate;
    const auto toks = su::Tokenize(prepared);
    if (!toks) return -1;
    int params = 0, assignments = 0;
    int64_t result = -1;
    for (size_t i = 0; i + 1 < toks->size(); ++i) {
        const auto &t = *toks;
        if (t[i].kind == su::Tok::Param) ++params;
        if (su::IsWord(t[i], "where")) break;
        // Codex re-check 12: a parenthesized assignment (`(type)=?`, `(type, body)=(?, ?)`)
        // is not readable here.
        if (su::IsPunct(t[i], '(')) return -1;
        if (!((t[i].kind == su::Tok::Ident || t[i].kind == su::Tok::String) && su::Lower(t[i].text) == "type" &&
              su::IsPunct(t[i + 1], '=')))
            continue;
        // Codex re-check 11: SQLite applies the last of repeated assignments; only a single
        // `type` assignment is readable.
        if (++assignments > 1) return -1;
        // Codex re-check 10: only `type = ?` on its own (followed by ',' or WHERE); an
        // expression such as `?+1` is not readable here and refuses.
        const bool alone = i + 3 < t.size() && (su::IsPunct(t[i + 3], ',') || su::IsWord(t[i + 3], "where"));
        if (i + 2 < t.size() && t[i + 2].kind == su::Tok::Param && alone) {
            const int k = params + 1;
            if (size_t(k) > values.size() || !values[size_t(k - 1)].integer) return -1;
            result = values[size_t(k - 1)].v;
        }
    }
    return assignments == 1 ? result : -1;
}

// Codex re-check 13: a REPLACE (INSERT OR REPLACE, REPLACE, UPDATE OR REPLACE) deletes
// rows conflicting on any unique constraint, and one that does not name `type` recreates
// the row with the column default. Such a write may replace a tombstone even without a
// type it can be seen writing.
inline bool MayWriteType(const sqlupdate::Write &w, std::string_view prepared) {
    return MaySetType(w) || IsReplace(prepared);
}

inline RestorePlan PlanRestore(const DeletedRows &rows, int kind, std::string_view prepared,
                               std::optional<std::string_view> expanded) {
    namespace su = sqlupdate;
    RestorePlan plan;
    if (kind < 0) return plan;
    const auto w = su::ParseWrite(prepared);
    if (!MayWriteType(w, prepared) || !rows.AnyOfKind(kind)) return plan;
    // Re-check 13: a REPLACE that does not visibly write `type` (positional, omitted, or
    // unparsed), any UPDATE OR REPLACE, and an INSERT OR REPLACE ... ON CONFLICT upsert
    // (the other conflicts take REPLACE) are refused while the table has projections.
    // GRDB's whole-record saves name every column and use plain upserts.
    if (IsReplace(prepared) &&
        (!w.parsed || w.allColumns || !w.Sets("type") || w.verb == su::Verb::Update || w.upsertUpdate))
        return Refused("shape");
    // Rows are remembered from the main store's room read; another schema is not proven.
    if (!w.schema.empty() && w.schema != "main") return Refused("schema");
    const int typeParam = w.strict ? w.ParamOf("type") : 0;
    if (!typeParam && w.verb == su::Verb::Update) {
        // DB fuzz U4: an UPDATE by message key whose key is not a remembered message cannot
        // write a projected row's display value (its row holds that key, which we never
        // projected): it passes. A remembered key keeps the fail-closed refusal.
        const auto [chatParam, logParam] = UpdateByKeyParams(prepared);
        if (chatParam && logParam && expanded) {
            const auto values = su::ExpandedValues(*expanded, prepared);
            if (values && size_t(std::max(chatParam, logParam)) <= values->size()) {
                const su::Value &c = (*values)[size_t(chatParam - 1)], &l = (*values)[size_t(logParam - 1)];
                if (c.integer && l.integer && !rows.Contains({kind, c.v, l.v})) {
                    // Re-check 9: the key may now name a projected row whose serverLogId a
                    // sync changed: the rows holding that key are read first.
                    RestorePlan probe;
                    probe.action = RestoreAction::ProbeTombstones;
                    probe.written = WrittenTypeForKeyUpdate(*values, prepared);
                    probe.key.kind = kind;
                    probe.givenChat = c.v;
                    probe.givenLog = l.v;
                    probe.hasChat = probe.hasLog = true;
                    probe.mainSchema = w.schema == "main";
                    probe.fromUpdate = true;
                    if (probe.written < 0) return Refused("shape");
                    // Re-check 11: UPDATE OR REPLACE can delete a conflicting tombstone.
                    if (IsDisplayType(probe.written) && IsReplace(prepared)) return Refused("shape");
                    return probe;
                }
            }
        }
    }
    // Codex exdb6-4/-6: a plain INSERT ... ON CONFLICT DO NOTHING (no REPLACE, no DO UPDATE)
    // never modifies an existing row, whatever it binds (NULL type, RETURNING ?): the app's own.
    if (w.parsed && w.verb != su::Verb::Update && w.upsertNothing && !w.upsertUpdate && !IsReplace(prepared)) return plan;
    if (!typeParam) return Refused("shape");
    // Coordinator 12/03 (fail-open pass): values that cannot be read (statement text over
    // the inspection bound) never abort the app's write; it passes unrestored, logged.
    if (!expanded) return Passed("expanded");
    const auto values = su::ExpandedValues(*expanded, prepared);
    const size_t params = w.targets.size() + (w.verb == su::Verb::Update ? 1 : 0);
    if (!values || values->size() != params) return Passed("expanded");
    auto at = [&](int param) -> const su::Value & { return (*values)[size_t(param - 1)]; };
    const su::Value &written = at(typeParam);
    // A type bound as something other than an integer (NULL, text) passes unrestored, logged
    // (coordinator 12/03 fail-open; it was refused as "value"). Codex exdb6-8: a text such
    // as '2' takes INTEGER affinity and can still land as 2 on a projected row: accepted
    // within this logged pass.
    if (!written.integer) return Passed("value");
    if (!IsDisplayType(written.v)) return plan;  // never a projected value
    // Codex exdb6-4: a plain INSERT ... ON CONFLICT DO NOTHING (no REPLACE, no DO UPDATE)
    // never modifies an existing row: the app's own write.
    if (w.verb != su::Verb::Update && w.upsertNothing && !w.upsertUpdate && !IsReplace(prepared)) return plan;
    // The SET/VALUES column `name` as an integer: nullopt when absent, refuse when unreadable.
    bool unreadable = false, nullKey = false, nullLog = false;
    auto column = [&](const char *name) -> std::optional<int64_t> {
        if (!w.Sets(name)) return std::nullopt;
        const int k = w.ParamOf(name);
        // A bound NULL id on an INSERT lets SQLite pick the row id: no id given (N3).
        if (k && at(k).null && w.verb != su::Verb::Update && !std::strcmp(name, "id")) return std::nullopt;
        // Full audit B-18 / coordinator 12/03: a bound NULL chatId or serverLogId on an
        // INSERT/REPLACE (a pending outgoing message) is a key that conflicts with nothing.
        if (k && at(k).null && w.verb != su::Verb::Update && (!std::strcmp(name, "chatid") || !std::strcmp(name, "serverlogid"))) {
            nullKey = true;
            nullLog = nullLog || !std::strcmp(name, "serverlogid");
            return std::nullopt;
        }
        if (!k || !at(k).integer) { unreadable = true; return std::nullopt; }
        return at(k).v;
    };
    const auto chat = column("chatid"), log = column("serverlogid");
    // Codex exdb6-6: an omitted serverLogId takes the column default (NULL in the app's DDL).
    if (w.verb != su::Verb::Update && !w.Sets("serverlogid")) nullLog = true;
    // Re-check 9: SQLite also takes rowid/oid/_rowid_ for the integer primary key.
    // Re-check 11: an explicit-target upsert writing an alias in VALUES lands on the row the
    // alias names, which no probe reads; no branch accepts a written alias.
    if (w.Sets("rowid") || w.Sets("oid") || w.Sets("_rowid_")) return Refused("shape");
    // Re-check 11: UPDATE OR REPLACE deletes rows conflicting on any unique index.
    if (w.verb == su::Verb::Update && IsReplace(prepared)) return Refused("shape");
    auto TombstoneProbe = [&](int64_t rowId, bool hasRowId, bool uniqueCheck) {
        RestorePlan probe;
        probe.action = RestoreAction::ProbeTombstones;
        probe.index = typeParam;
        probe.written = written.v;
        probe.verifyId = rowId;
        probe.hasId = hasRowId;
        probe.keepsExisting = w.upsertNothing && !w.upsertUpdate && !IsReplace(prepared);
        probe.key.kind = kind;
        probe.hasChat = chat.has_value();
        probe.hasLog = log.has_value();
        probe.givenChat = chat.value_or(0);
        probe.givenLog = log.value_or(0);
        probe.uniqueCheck = uniqueCheck;
        probe.mainSchema = w.schema == "main";
        return probe;
    };
    std::optional<RowKey> key;
    int64_t aliasId = 0, verifyId = 0, destId = 0;
    bool hasDest = false;
    bool reconcile = false;
    // Codex round 3 #1: the message a save writes is named first by the (chatId,
    // serverLogId) it writes (GRDB's whole-row save writes both), then by its row id. A
    // projected message at a row id we do not know (moved by a REPLACE), or a known id
    // now holding a projected message other than the one recorded there, is refused; a
    // message we never projected is its own row (an id reused by an ordinary message).
    auto byMessage = [&](int64_t id, bool hasId) -> std::optional<RestorePlan> {
        const RowKey message{kind, *chat, *log};
        if (!rows.Contains(message)) {
            // G3 (media thread round 3): an UPDATE that writes a key we never projected may
            // still target a projected row (the model saved with a changed chatId or
            // serverLogId). The row at WHERE id is read: a projected message there whose
            // display value is written under a new identity is refused; otherwise the
            // message is its own row.
            if (w.verb == su::Verb::Update && hasId && rows.AnyOfKind(kind)) {
                RestorePlan probe;
                probe.action = RestoreAction::ProbeById;
                probe.index = typeParam;
                probe.written = written.v;
                probe.verifyId = id;
                probe.idOnly = false;
                probe.key.kind = kind;
                probe.mainSchema = w.schema == "main";
                probe.hasChat = probe.hasLog = true;
                probe.givenChat = *chat;
                probe.givenLog = *log;
                return probe;
            }
            return RestorePlan{};  // another message: its own type
        }
        const std::optional<RowKey> named = hasId ? rows.ById(kind, id) : std::nullopt;
        // Re-check D1: a recorded id may be stale (a move that rolled back after DONE, or
        // the id reused since). It does not refuse: the save is proposed at that id
        // (verifyId) and the row proof decides; the id is recorded again after success.
        // An INSERT/REPLACE naming another projected message's id still refuses (it would
        // overwrite that row; no row proof covers it).
        if (named && !(*named == message) && w.verb != su::Verb::Update) return Refused("identity");
        key = message;
        if (hasId && !(named && *named == message)) aliasId = id;
        return std::nullopt;
    };
    if (w.verb == su::Verb::Update) {
        const su::Value &id = at(w.idParam);
        if (!id.integer || id.v <= 0 || unreadable) return Refused("identity");
        verifyId = id.v;  // the row this UPDATE writes must hold the message
        if (chat && log) {
            // Re-check 5 (G3): the row at WHERE id is always read first, whichever key the
            // save writes (a destination key that was also projected used to skip it): the
            // row there decides, and ProbeCheck compares the written key with it.
            if (!rows.AnyOfKind(kind)) return plan;
            RestorePlan probe;
            probe.action = RestoreAction::ProbeById;
            probe.index = typeParam;
            probe.written = written.v;
            probe.verifyId = id.v;
            probe.key.kind = kind;
            probe.mainSchema = w.schema == "main";
            probe.hasChat = probe.hasLog = true;
            probe.givenChat = *chat;
            probe.givenLog = *log;
            return probe;
        } else {
            // D1 (re-check 2): an UPDATE without the full (chatId, serverLogId) names its row
            // by id only. A recorded id can be stale (a move rolled back after DONE, an id
            // reused), so the registry is never trusted here: the glue reads the row at that
            // id and ProbeCheck decides, comparing any supplied identity component with it.
            if (!rows.AnyOfKind(kind)) return plan;
            RestorePlan probe;
            probe.action = RestoreAction::ProbeById;
            probe.index = typeParam;
            probe.written = written.v;
            probe.verifyId = id.v;
            probe.idOnly = true;
            probe.key.kind = kind;
            probe.mainSchema = w.schema == "main";
            probe.hasChat = chat.has_value();
            probe.hasLog = log.has_value();
            probe.givenChat = chat.value_or(0);
            probe.givenLog = log.value_or(0);
            return probe;
        }
    } else {
        const auto id = column("id");
        if (unreadable) return Refused("partial");  // a key column that is not a plain integer (counted, coordinator 12/03)
        // DB fuzz U3: a DO UPDATE that does not write type cannot store a display value on
        // the conflict path; only the VALUES row (the insert path) is judged, below.
        const bool doUpdateSetsType = std::find(w.upsertTargets.begin(), w.upsertTargets.end(), "type") != w.upsertTargets.end();
        if (w.upsertUpdate && doUpdateSetsType) {
            // Codex round 3 #2: ON CONFLICT DO UPDATE writes the row its conflict target
            // names, which may not be the VALUES row. Only a target of exactly "id" or
            // exactly (chatId, serverLogId), with both identities given and naming the same
            // projected message, is rebound; both naming no projected row passes; anything
            // else (no target, another unique index, a mixed pair) is refused.
            std::vector<std::string> target = w.conflictTarget;
            std::sort(target.begin(), target.end());
            const bool byIdTarget = target == std::vector<std::string>{"id"};
            const bool byKeyTarget = target == std::vector<std::string>{"chatid", "serverlogid"};
            if (!chat || !log) return Refused("upsert");
            const RowKey message{kind, *chat, *log};
            const bool messageOurs = rows.Contains(message);
            if (!(byIdTarget || byKeyTarget)) {
                // DB fuzz U1/U2 (GRDB upsert(): no conflict target): a VALUES key we never
                // projected conflicts only with a row holding that key (not projected) or
                // with the row at the given id, which is read first (a projected message or a
                // tombstone there refuses); without an id it is the app's own message.
                if (messageOurs) return Refused("upsert");
                return TombstoneProbe(id ? *id : 0, id.has_value(), true);
            }
            if (!id) {
                // R7: no id (or a bound NULL): the key target names the row; an id target
                // cannot conflict, so it is a plain insert of this message. Re-check 10: an
                // unremembered key still reads the row holding it (a tombstone refuses).
                if (!messageOurs) return TombstoneProbe(0, false, false);
                key = message;
                reconcile = true;  // verified by key; its id is read after success
            } else {
                const std::optional<RowKey> named = rows.ById(kind, *id);
                if (!messageOurs && !named) return TombstoneProbe(*id, true, false);  // re-check 10
                if (!(messageOurs && named && *named == message)) return Refused("upsert");
                key = message;
                verifyId = *id;  // the conflicting row the DO UPDATE writes
            }
        } else if (chat && log) {
            // INSERT / REPLACE: the row written is the VALUES row itself; it may land at a
            // new id (explicit or SQLite-assigned), read back after success (D1/R3).
            // Re-check 9: a key we never projected may still replace a stored tombstone at
            // its id or key (or through another unique index): those rows are read first.
            if (!rows.Contains({kind, *chat, *log})) {
                // Re-check 10: only a REPLACE can land on a row through another UNIQUE index
                // (a plain INSERT conflicting there fails), so only it needs that check.
                return TombstoneProbe(id ? *id : 0, id.has_value(), IsReplace(prepared));
            }
            if (auto done = byMessage(id ? *id : 0, id.has_value())) return *done;
            reconcile = true;
            if (id) { hasDest = true; destId = *id; }
        } else if (id) {
            // D2 / Codex re-check 11 / fuzz s597: an INSERT/REPLACE with a partial identity
            // makes a new row whose missing chat/log take the column default, and a REPLACE
            // also deletes rows conflicting on any unique index. No probe proves where it
            // lands, and a GRDB save writes the whole record: a display value is refused.
            // Codex exdb6-4 suggested passing these; kept refused: relaxing them produced
            // theory-shape data:display_stored in f12_twin (s597 and schema mode 2), and the app
            // is not known to write Message rows without a full key (morning list). Its own
            // reason code so a device run can count it (coordinator 12/03).
            return Refused("partial");
        } else if (nullLog && !w.upsertUpdate) {
            // B-18: no id and serverLogId bound NULL (a pending outgoing message). Every
            // known unique key ({serverLogId}, {chatId, serverLogId}) contains serverLogId,
            // and a NULL never conflicts: a new row, not a row we projected: the app's own
            // write. A NULL chatId with a real serverLogId still meets the single-column key
            // (review 12/03): it stays refused (partial).
            return plan;
        } else {
            return Refused("partial");  // no row identity in this write
        }
    }
    const int64_t stored = rows.Stored(*key);
    if (!stored) return Refused("identity");
    // Codex re-check 13: another display value (a photo type over a deleted text) would
    // replace the remembered tombstone with no row proof: refused. A non-display value
    // was already passed above.
    if (written.v != DisplayType(stored)) return Refused("verify");
    RestorePlan out;
    out.action = RestoreAction::Rebind;
    out.index = typeParam;
    out.stored = stored;
    out.written = written.v;
    out.key = *key;
    out.aliasId = aliasId;
    out.verifyId = verifyId;
    out.idOnly = !(chat && log);
    out.mainSchema = w.schema == "main";
    out.reconcileId = reconcile;
    out.hasDest = hasDest;
    out.destId = destId;
    // Re-check 15: a REPLACE also deletes rows conflicting on another UNIQUE index (another
    // message, possibly a tombstone); the glue refuses the rebind when one exists.
    out.uniqueCheck = w.verb != su::Verb::Update && IsReplace(prepared);
    return out;
}

}  // namespace ktcv2::core::deleted
