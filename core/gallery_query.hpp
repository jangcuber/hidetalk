// F12 EX-DEL6 (2026-12-01 decision B, SPEC C10 exception 4): the media viewer
// page SELECT. Pure: tokens in, replacement text out.
//
// The app's viewer (DrawerItemFetcher chat-media page) prepares exactly
//   SELECT * FROM <Message|OpenChatMessage> WHERE chatId = <n> AND serverLogId <op> <n>
//     AND status == 1 AND scope IN (1, 3) AND type IN (2, 3, 28, 27)
//     ORDER BY serverLogId <ASC|DESC> LIMIT <20|40>
// with `<` paired with DESC and `>=` with ASC (legacy KTCDeletedGallery grammar,
// observed on 26.10). Any other text (another table, a parameter, a comment that
// changes tokens, another order or limit, a second statement) is not ours: the app's
// own SQL is prepared unchanged (fail closed).
//
// The replacement keeps the same table, bound, order and limit, and adds only rows
// that are deleted photos/videos/multi-photos (16386, 16387, 16411), server-confirmed
// (status 1), main-room (scope 1), and that F12 projected in this launch, decided per
// row by the process-local SQL function kFunction(kind, chatId, serverLogId, type)
// (registered DIRECTONLY on that connection; no table is written).
#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>
#include "history_guard.hpp"
#include "sql_update.hpp"

namespace ktcv2::core::gallery {

inline constexpr const char *kFunction = "ktcv2_f12_deleted_media";

struct Page {
    int kind = -1;        // 0 Message, 1 OpenChatMessage
    int64_t chat = 0, origin = 0;
    bool ascending = false;
    int64_t limit = 0;
};

// The viewer page this text is, or nullopt.
inline std::optional<Page> Parse(std::string_view sql) {
    namespace su = sqlupdate;
    if (sql.empty() || sql.size() > 1024) return std::nullopt;
    bool unclosed = false;
    const auto toks = su::Tokenize(sql, &unclosed);
    if (unclosed) return std::nullopt;  // text appended by the rewrite would sit inside the comment
    if (!toks) return std::nullopt;
    const std::vector<su::Token> &t = *toks;
    size_t i = 0;
    auto word = [&](std::string_view w) {
        if (i < t.size() && su::IsWord(t[i], w)) { ++i; return true; }
        return false;
    };
    auto punct = [&](char c) {
        if (i < t.size() && su::IsPunct(t[i], c)) { ++i; return true; }
        return false;
    };
    auto number = [&]() -> std::optional<int64_t> {
        if (i >= t.size() || t[i].kind != su::Tok::Number) return std::nullopt;
        const auto v = su::Integer(t[i].text, false);
        if (v) ++i;
        return v;
    };
    // A two-character operator: both characters adjacent in the text (SQLite rejects
    // `= =` and `> =`; Codex round 3 #7: they must not match `==` / `>=`).
    auto op2 = [&](char a, char b) {
        if (i + 1 < t.size() && su::IsPunct(t[i], a) && su::IsPunct(t[i + 1], b) && t[i + 1].at == t[i].at + 1) {
            i += 2;
            return true;
        }
        return false;
    };
    auto literal = [&](std::string_view digits) {
        if (i < t.size() && t[i].kind == su::Tok::Number && t[i].text == digits) { ++i; return true; }
        return false;
    };
    Page p;
    if (!word("select") || !punct('*') || !word("from")) return std::nullopt;
    if (i < t.size() && t[i].kind == su::Tok::Ident) {
        const std::string table = su::Lower(t[i].text);
        if (table == "message") p.kind = 0;
        else if (table == "openchatmessage") p.kind = 1;
        else return std::nullopt;
        ++i;
    } else {
        return std::nullopt;
    }
    if (!word("where") || !word("chatid") || !punct('=') || (i < t.size() && su::IsPunct(t[i], '=')))
        return std::nullopt;  // `chatId = = n` is a syntax error natively
    const auto chat = number();
    if (!chat || *chat <= 0 || !word("and") || !word("serverlogid")) return std::nullopt;
    p.chat = *chat;
    if (op2('>', '=')) p.ascending = true;
    else if (i + 1 < t.size() && su::IsPunct(t[i], '<') && !(su::IsPunct(t[i + 1], '=') || su::IsPunct(t[i + 1], '>') ||
                                                            su::IsPunct(t[i + 1], '<')) && punct('<'))
        p.ascending = false;
    else return std::nullopt;
    const auto origin = number();
    if (!origin || *origin <= 0) return std::nullopt;
    p.origin = *origin;
    if (!word("and") || !word("status") || !op2('=', '=') || !literal("1") || !word("and") ||
        !word("scope") || !word("in") || !punct('(') || !literal("1") || !punct(',') || !literal("3") || !punct(')') ||
        !word("and") || !word("type") || !word("in") || !punct('(') || !literal("2") || !punct(',') || !literal("3") ||
        !punct(',') || !literal("28") || !punct(',') || !literal("27") || !punct(')') || !word("order") ||
        !word("by") || !word("serverlogid") || !word(p.ascending ? "asc" : "desc") || !word("limit"))
        return std::nullopt;
    const auto limit = number();
    if (!limit || (*limit != 20 && *limit != 40)) return std::nullopt;
    p.limit = *limit;
    if (i != t.size()) return std::nullopt;
    return p;
}

// The replacement statement's result columns are the message table's own 32 columns
// in the reviewed order (the first 32 of the room read, history::kRoomColumns): the
// type projection reads positions 14 (serverLogId), 15 (type) and 21 (chatId), so a
// reordered or shadowing table must not pass on the count alone (Codex round 3 #10).
inline bool ColumnsOk(int count, const char *const *names) {
    if (count != 32 || !names) return false;
    for (int k = 0; k < 32; ++k)
        if (!names[k] || std::string_view(names[k]) != history::kRoomColumns[k]) return false;
    return true;
}

// The read-only replacement for `p` (same table, bound, order, limit).
inline std::string Replacement(const Page &p) {
    // Codex re-check 17: main-qualified, so a TEMP table of the same name never answers.
    const std::string table = p.kind ? "main.OpenChatMessage" : "main.Message";
    return "SELECT * FROM " + table + " WHERE chatId = " + std::to_string(p.chat) + " AND serverLogId " +
           (p.ascending ? ">= " : "< ") + std::to_string(p.origin) +
           " AND scope IN (1, 3) AND ((status == 1 AND type IN (2, 3, 28, 27)) OR (status == 1 AND scope == 1 AND "
           "type IN (16386, 16387, 16411) AND " + kFunction + "(" + std::to_string(p.kind) +
           ", chatId, serverLogId, type))) ORDER BY serverLogId " + (p.ascending ? "ASC" : "DESC") + " LIMIT " +
           std::to_string(p.limit);
}

}  // namespace ktcv2::core::gallery
