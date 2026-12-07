// SQLite UPDATE statement reading for EX-DB1 (SPEC F12, EX-DB2). Pure.
//   Tokenize      SQLite's lexical rules (tokenize.c): comments, '..' strings, x'..'
//                 blobs, "..", [..] and `..` identifiers, numbers, and parameters
//                 numbered as sqlite3_bind_* counts them (? = previous max + 1, ?NNN,
//                 :name/@name/$name reuse their first index)
//   ParseWrite    UPDATE / INSERT / REPLACE on one table: the columns it can write,
//                 and whether it is a strict single-row save whose parameters map
//                 one-to-one to columns:
//                   UPDATE [OR x] t SET "c"=?, ... WHERE "id"=?
//                   INSERT [OR x] | REPLACE INTO t ("c", ...) VALUES (?, ...)
//                     [ON CONFLICT [...] DO NOTHING | DO UPDATE SET "c"=excluded."c", ...]
//                     [RETURNING ...]
//   ExpandedValues the bound values, read from sqlite3_expanded_sql by matching its
//                 tokens against the prepared statement's (a parameter becomes a literal)
// Review B1/B5 (2026-12-01): parameter positions and assignment targets come from
// tokens, never from substring search, so a comment, literal or quoted identifier
// cannot move an index, and a column that only reads "type" is not a "type" write.
#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <algorithm>
#include <vector>

namespace ktcv2::core::sqlupdate {

enum class Tok { Ident, String, Blob, Number, Param, Punct, Bad };

struct Token {
    Tok kind = Tok::Bad;
    std::string text;    // Ident: unquoted name (doubled quotes collapsed); Punct: the char; Number/String: raw
    bool quoted = false; // Ident only
    bool anonymous = false;  // Param: a plain `?`
    int param = 0;       // Param: SQLite parameter index
    size_t at = 0;       // byte offset of the token's first character (Codex round 3 #7: `= =` is not `==`)
};

inline bool IdentStart(unsigned char c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c >= 0x80; }
inline bool IdentChar(unsigned char c) { return IdentStart(c) || (c >= '0' && c <= '9') || c == '$'; }

inline std::string Lower(std::string_view s) {
    std::string out(s);
    for (char &c : out)
        if (c >= 'A' && c <= 'Z') c = char(c - 'A' + 'a');
    return out;
}

// The tokens of `sql`, or nullopt for text SQLite would not tokenize the same way we
// do (unterminated quote or comment, an unknown parameter form).
// `unclosedComment` (optional): set when the text ends inside a block comment (SQLite ends
// it there; a caller that appends text after the statement must refuse such text).
inline std::optional<std::vector<Token>> Tokenize(std::string_view sql, bool *unclosedComment = nullptr) {
    if (unclosedComment) *unclosedComment = false;
    std::vector<Token> out;
    std::vector<std::string> names;  // named parameters in first-seen order
    std::vector<int> nameIndex;
    int maxParam = 0;
    size_t i = 0;
    const size_t n = sql.size();
    auto quotedRun = [&](char close, std::string *text) -> bool {  // at the opening quote
        for (++i; i < n; ++i) {
            if (sql[i] != close) { text->push_back(sql[i]); continue; }
            if (close != ']' && i + 1 < n && sql[i + 1] == close) { text->push_back(close); ++i; continue; }
            ++i;
            return true;
        }
        return false;
    };
    while (i < n) {
        const unsigned char c = (unsigned char)sql[i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f') { ++i; continue; }
        // Codex re-check 13: SQLite accepts a UTF-8 BOM between tokens (after whitespace or
        // a comment too) and keeps it in sqlite3_sql; it starts no token here either.
        if (c == 0xEF && i + 2 < n && (unsigned char)sql[i + 1] == 0xBB && (unsigned char)sql[i + 2] == 0xBF) {
            i += 3;
            continue;
        }
        if (c == '-' && i + 1 < n && sql[i + 1] == '-') {
            while (i < n && sql[i] != '\n') ++i;
            continue;
        }
        if (c == '/' && i + 1 < n && sql[i + 1] == '*') {
            const size_t end = sql.find("*/", i + 2);
            // Codex re-check 16: SQLite ends an unterminated block comment at the end of the
            // text (and keeps it in sqlite3_sql); so does this tokenizer.
            if (end == std::string_view::npos) {
                if (unclosedComment) *unclosedComment = true;
                i = n;
                continue;
            }
            i = end + 2;
            continue;
        }
        Token t;
        t.at = i;
        if ((c == 'x' || c == 'X') && i + 1 < n && sql[i + 1] == '\'') {
            ++i;
            t.kind = Tok::Blob;
            if (!quotedRun('\'', &t.text)) return std::nullopt;
        } else if (c == '\'') {
            t.kind = Tok::String;
            if (!quotedRun('\'', &t.text)) return std::nullopt;
        } else if (c == '"' || c == '`' || c == '[') {
            t.kind = Tok::Ident;
            t.quoted = true;
            if (!quotedRun(c == '[' ? ']' : char(c), &t.text)) return std::nullopt;
        } else if (IdentStart(c)) {
            t.kind = Tok::Ident;
            while (i < n && IdentChar((unsigned char)sql[i])) t.text.push_back(sql[i++]);
        } else if ((c >= '0' && c <= '9') || (c == '.' && i + 1 < n && sql[i + 1] >= '0' && sql[i + 1] <= '9')) {
            t.kind = Tok::Number;
            while (i < n) {
                const char d = sql[i];
                const bool exp = (d == '+' || d == '-') && !t.text.empty() && (t.text.back() == 'e' || t.text.back() == 'E') &&
                                 t.text.rfind("0x", 0) != 0 && t.text.rfind("0X", 0) != 0;
                if (!IdentChar((unsigned char)d) && d != '.' && !exp) break;
                t.text.push_back(d);
                ++i;
            }
        } else if (c == '?') {
            t.kind = Tok::Param;
            ++i;
            if (i < n && sql[i] >= '0' && sql[i] <= '9') {
                long v = 0;
                while (i < n && sql[i] >= '0' && sql[i] <= '9' && v < 1000000) v = v * 10 + (sql[i++] - '0');
                if (v <= 0 || v >= 1000000) return std::nullopt;
                t.param = int(v);
                if (t.param > maxParam) maxParam = t.param;
            } else {
                t.anonymous = true;
                t.param = ++maxParam;
            }
        } else if (c == ':' || c == '@' || c == '$' || c == '#') {  // re-check 17: SQLite also takes #name
            t.kind = Tok::Param;
            std::string name(1, char(c));
            ++i;
            while (i < n && IdentChar((unsigned char)sql[i])) name.push_back(sql[i++]);
            if (name.size() == 1) return std::nullopt;  // `::` or a Tcl-style form we do not count
            // Re-check 18: SQLite's Tcl-style `$name(...)` suffix belongs to the parameter
            // (its text, even `--`, is not a comment).
            if (i < n && sql[i] == '(') {  // re-check 19: any named form takes the suffix (:p(..), @p(..), #p(..))
                const size_t close = sql.find(')', i);
                if (close == std::string_view::npos) return std::nullopt;
                name.append(sql.substr(i, close + 1 - i));
                i = close + 1;
            }
            int index = 0;
            for (size_t k = 0; k < names.size(); ++k)
                if (names[k] == name) index = nameIndex[k];
            if (!index) {
                index = ++maxParam;
                names.push_back(name);
                nameIndex.push_back(index);
            }
            t.param = index;
        } else {
            t.kind = Tok::Punct;
            t.text.push_back(char(c));
            ++i;
        }
        out.push_back(std::move(t));
    }
    return out;
}

inline bool IsWord(const Token &t, std::string_view word) {  // an unquoted keyword
    return t.kind == Tok::Ident && !t.quoted && Lower(t.text) == word;
}
inline bool IsPunct(const Token &t, char c) { return t.kind == Tok::Punct && t.text.size() == 1 && t.text[0] == c; }

enum class Verb { Other, Update, Insert };

struct Write {
    Verb verb = Verb::Other;
    bool parsed = false;               // the written columns are known
    std::string table;                 // lower-case table name
    std::string schema;                // lower-case schema qualifier when given (Codex full N5), else empty
    std::vector<std::string> targets;  // lower-case columns written from parameters/values, in order
    std::vector<std::string> upsertTargets;  // columns an upsert DO UPDATE writes besides
    bool allColumns = false;           // INSERT without a column list: every column
    bool mentionsType = false;         // a token names the type column anywhere (any form)
    // Strict single-row save: parameter k (1-based) is targets[k-1]; for UPDATE the
    // WHERE "id" parameter follows (idParam). Only plain `?` parameters, in order.
    bool strict = false;
    int idParam = 0;
    // INSERT ... ON CONFLICT [(target)] DO UPDATE (Codex round 3 #2): the row SQLite
    // updates is the one the conflict target names, not necessarily the VALUES row.
    // conflictTarget: lower-case columns of the single DO UPDATE clause's target (empty:
    // no target given, or more than one DO UPDATE clause).
    bool upsertUpdate = false;
    // An ON CONFLICT ... DO NOTHING clause (no DO UPDATE): a conflicting row is left as is.
    bool upsertNothing = false;
    // That clause's target (lower-case plain columns; empty: no target = any conflict);
    // nothingSimple false when it is not plain columns or there is more than one clause.
    std::vector<std::string> nothingTarget;
    bool nothingSimple = false;
    std::vector<std::string> conflictTarget;
    bool Sets(std::string_view column) const {
        if (allColumns) return true;
        for (const std::string &t : targets)
            if (t == column) return true;
        for (const std::string &t : upsertTargets)
            if (t == column) return true;
        return false;
    }
    int ParamOf(std::string_view column) const {  // strict only: 1-based, 0 when absent or repeated
        int found = 0;
        for (size_t k = 0; k < targets.size(); ++k)
            if (targets[k] == column) {
                if (found) return 0;
                found = int(k) + 1;
            }
        return found;
    }
};
using Update = Write;  // earlier name

// Clause words that end an assignment list at depth 0.
inline bool EndsSet(const Token &t) {
    return IsWord(t, "from") || IsWord(t, "where") || IsWord(t, "returning") || IsWord(t, "order") ||
           IsWord(t, "limit") || IsWord(t, "on") || IsPunct(t, ';');
}

namespace detail {
// `[schema.]table` at i; returns false when absent.
// Codex round 4 re-check: SQLite also takes a single-quoted string as a table name
// (`UPDATE 'Message' ...`), so a String token names a table here too.
inline std::string NameOf(const Token &k) { return Lower(k.text); }  // the tokenizer already decoded quotes
inline bool TableToken(const Token &k) { return k.kind == Tok::Ident || k.kind == Tok::String; }
inline bool Table(const std::vector<Token> &t, size_t &i, std::string *table, std::string *schema = nullptr) {
    if (i >= t.size() || !TableToken(t[i])) return false;
    *table = NameOf(t[i++]);
    if (i + 1 < t.size() && IsPunct(t[i], '.') && TableToken(t[i + 1])) {
        if (schema) *schema = *table;
        *table = NameOf(t[i + 1]);
        i += 2;
    }
    return true;
}

// SQLite also accepts a single-quoted name where it expects a column (an assignment
// target, a column list): `SET 'type'=?` writes the type column (Codex full N4).
inline bool ColumnName(const Token &t) { return t.kind == Tok::Ident || t.kind == Tok::String; }

// An assignment list `col = expr, (col, col) = expr, ...` at i. Appends the targets;
// *plain is cleared unless every value is a single plain `?` (collected in *params).
// *excludedOnly is cleared unless every value is `excluded.<same column>`.
inline bool Assignments(const std::vector<Token> &t, size_t &i, std::vector<std::string> *targets,
                        std::vector<int> *params, bool *plain, bool *excludedOnly) {
    for (;;) {
        if (i >= t.size()) return false;
        std::string single;
        if (IsPunct(t[i], '(')) {
            *plain = false;
            *excludedOnly = false;
            for (++i; i < t.size() && !IsPunct(t[i], ')'); ++i) {
                if (IsPunct(t[i], ',')) continue;
                if (!ColumnName(t[i])) return false;
                targets->push_back(Lower(t[i].text));
            }
            if (i >= t.size()) return false;
            ++i;
        } else if (ColumnName(t[i])) {
            single = Lower(t[i++].text);
            targets->push_back(single);
        } else {
            return false;
        }
        if (i >= t.size() || !IsPunct(t[i], '=')) return false;
        ++i;
        const size_t start = i;
        int depth = 0;
        for (; i < t.size(); ++i) {
            if (IsPunct(t[i], '(')) ++depth;
            else if (IsPunct(t[i], ')')) { if (--depth < 0) return false; }
            // Codex re-check 13: `x IS [NOT] DISTINCT FROM y` is an expression, not a FROM clause.
            else if (depth == 0 && (IsPunct(t[i], ',') || (EndsSet(t[i]) && !(IsWord(t[i], "from") && i > start && IsWord(t[i - 1], "distinct")))))
                break;
        }
        if (depth != 0 || i == start) return false;
        const size_t len = i - start;
        if (len == 1 && t[start].kind == Tok::Param && t[start].anonymous) params->push_back(t[start].param);
        else *plain = false;
        if (!(len == 3 && !single.empty() && t[start].kind == Tok::Ident && Lower(t[start].text) == "excluded" && IsPunct(t[start + 1], '.') &&
              t[start + 2].kind == Tok::Ident && Lower(t[start + 2].text) == single))
            *excludedOnly = false;
        if (i < t.size() && IsPunct(t[i], ',')) { ++i; continue; }
        return true;
    }
}

// Skips a balanced parenthesized group at i (i at '(').
inline bool SkipGroup(const std::vector<Token> &t, size_t &i) {
    int depth = 0;
    for (; i < t.size(); ++i) {
        if (IsPunct(t[i], '(')) ++depth;
        else if (IsPunct(t[i], ')') && --depth == 0) { ++i; return true; }
    }
    return false;
}

inline bool ParamsIn(const std::vector<Token> &t, size_t from) {
    for (size_t k = from; k < t.size(); ++k)
        if (t[k].kind == Tok::Param) return true;
    return false;
}

inline void ParseUpdateTail(const std::vector<Token> &t, size_t i, Write *w) {
    std::vector<int> params;
    bool plain = true, excludedOnly = true;
    if (!Assignments(t, i, &w->targets, &params, &plain, &excludedOnly)) return;
    w->parsed = true;
    // strict tail: WHERE "id" = ? [;] and nothing else
    if (!(i + 3 < t.size() && IsWord(t[i], "where") && t[i + 1].kind == Tok::Ident && Lower(t[i + 1].text) == "id" &&
          IsPunct(t[i + 2], '=') && t[i + 3].kind == Tok::Param && t[i + 3].anonymous))
        return;
    size_t end = i + 4;
    if (end < t.size() && IsPunct(t[end], ';')) ++end;
    if (!plain || end != t.size()) return;
    for (size_t k = 0; k < params.size(); ++k)
        if (params[k] != int(k) + 1) return;
    if (t[i + 3].param != int(params.size()) + 1) return;
    w->strict = true;
    w->idParam = t[i + 3].param;
}

inline void ParseInsertTail(const std::vector<Token> &t, size_t i, Write *w) {
    if (i < t.size() && IsWord(t[i], "as")) i += 2;  // alias
    if (i < t.size() && IsWord(t[i], "default")) { w->parsed = true; return; }  // DEFAULT VALUES: no column given
    bool strict = true;
    if (i < t.size() && IsPunct(t[i], '(')) {
        for (++i; i < t.size() && !IsPunct(t[i], ')'); ++i) {
            if (IsPunct(t[i], ',')) continue;
            if (!ColumnName(t[i])) return;
            w->targets.push_back(Lower(t[i].text));
        }
        if (i >= t.size()) return;
        ++i;
    } else {
        w->allColumns = true;  // every column, positions unknown here
        strict = false;
    }
    if (i < t.size() && IsWord(t[i], "values")) {
        ++i;
        unsigned rows = 0;
        int expect = 1;
        while (i < t.size() && IsPunct(t[i], '(')) {
            ++rows;
            ++i;
            size_t cells = 0;
            for (;;) {  // one row: plain `?` cells in order, else not strict
                if (i >= t.size()) return;
                const size_t start = i;
                int depth = 0;
                for (; i < t.size(); ++i) {
                    if (IsPunct(t[i], '(')) ++depth;
                    else if (IsPunct(t[i], ')')) { if (depth-- == 0) break; }
                    else if (depth == 0 && IsPunct(t[i], ',')) break;
                }
                if (i >= t.size() || i == start) return;
                ++cells;
                if (!(i - start == 1 && t[start].kind == Tok::Param && t[start].anonymous && t[start].param == expect++))
                    strict = false;
                if (IsPunct(t[i], ',')) { ++i; continue; }
                ++i;  // ')'
                break;
            }
            if (!w->allColumns && cells != w->targets.size()) strict = false;
            if (i < t.size() && IsPunct(t[i], ',')) { ++i; continue; }
            break;
        }
        if (rows != 1) strict = false;
    } else {
        strict = false;  // INSERT ... SELECT: values unknown here
        int depth = 0;   // skip to a top-level ON CONFLICT / RETURNING
        for (; i < t.size(); ++i) {
            if (IsPunct(t[i], '(')) ++depth;
            else if (IsPunct(t[i], ')')) --depth;
            else if (depth == 0 && (IsWord(t[i], "returning") || (IsWord(t[i], "on") && i + 1 < t.size() &&
                                                                    IsWord(t[i + 1], "conflict"))))
                break;
        }
    }
    // upsert clauses
    int doUpdates = 0;
    while (i + 1 < t.size() && IsWord(t[i], "on") && IsWord(t[i + 1], "conflict")) {
        i += 2;
        std::vector<std::string> target;
        bool simpleTarget = true;  // plain column names only (no COLLATE, expressions)
        if (i < t.size() && IsPunct(t[i], '(')) {
            const size_t open = i;
            if (!SkipGroup(t, i)) return;
            for (size_t k = open + 1; k + 1 < i; ++k) {
                if (IsPunct(t[k], ',')) continue;
                if (t[k].kind != Tok::Ident || IsWord(t[k], "collate") || IsWord(t[k], "asc") || IsWord(t[k], "desc")) {
                    simpleTarget = false;
                    continue;
                }
                target.push_back(Lower(t[k].text));
            }
        }
        if (i < t.size() && IsWord(t[i], "where")) {  // conflict target filter
            strict = false;
            while (i < t.size() && !IsWord(t[i], "do")) ++i;
        }
        if (i >= t.size() || !IsWord(t[i], "do")) return;
        ++i;
        if (i < t.size() && IsWord(t[i], "nothing")) {
            ++i;
            w->nothingSimple = !w->upsertNothing && simpleTarget;  // a second clause: not simple
            w->nothingTarget = target;
            w->upsertNothing = true;
            continue;
        }
        if (!(i + 1 < t.size() && IsWord(t[i], "update") && IsWord(t[i + 1], "set"))) return;
        i += 2;
        w->upsertUpdate = true;
        if (++doUpdates == 1 && simpleTarget) w->conflictTarget = target;
        else w->conflictTarget.clear();
        std::vector<std::string> extra;
        std::vector<int> ignored;
        bool plain = true, excludedOnly = true;
        if (!Assignments(t, i, &extra, &ignored, &plain, &excludedOnly)) return;
        // DO UPDATE writes these columns too (Sets sees them; ParamOf stays on VALUES).
        for (const std::string &c : extra) w->upsertTargets.push_back(c);
        if (!excludedOnly) strict = false;  // the stored value could differ from VALUES
        for (const std::string &c : extra)
            if (std::find(w->targets.begin(), w->targets.end(), c) == w->targets.end()) strict = false;
        if (i < t.size() && IsWord(t[i], "where")) {  // DO UPDATE ... WHERE
            strict = false;
            int depth = 0;
            for (; i < t.size(); ++i) {
                if (IsPunct(t[i], '(')) ++depth;
                else if (IsPunct(t[i], ')')) --depth;
                else if (depth == 0 && (IsWord(t[i], "on") || IsWord(t[i], "returning") || IsPunct(t[i], ';'))) break;
            }
        }
    }
    if (i < t.size() && IsWord(t[i], "returning")) {
        if (ParamsIn(t, i)) strict = false;
        i = t.size();
    }
    if (i < t.size() && IsPunct(t[i], ';')) ++i;
    if (i != t.size()) return;  // something we do not read
    w->parsed = true;
    w->strict = strict;
}
}  // namespace detail

// The offset of the statement after a leading common table expression
// (WITH [RECURSIVE] name [(cols)] AS [[NOT] MATERIALIZED] (...) [, ...] <statement>),
// read from tokens (comments and literals cannot fool it). 0 when there is no WITH,
// npos when the CTE cannot be read (Codex round 4 D5).
inline size_t AfterWith(const std::vector<Token> &t) {
    if (t.empty() || !IsWord(t[0], "with")) return 0;
    size_t i = 1;
    if (i < t.size() && IsWord(t[i], "recursive")) ++i;
    for (;;) {
        if (i >= t.size() || (t[i].kind != Tok::Ident && t[i].kind != Tok::String)) return std::string_view::npos;
        ++i;
        if (i < t.size() && IsPunct(t[i], '(') && !detail::SkipGroup(t, i)) return std::string_view::npos;
        if (i >= t.size() || !IsWord(t[i], "as")) return std::string_view::npos;
        ++i;
        if (i < t.size() && IsWord(t[i], "not")) ++i;
        if (i < t.size() && IsWord(t[i], "materialized")) ++i;
        if (i >= t.size() || !IsPunct(t[i], '(') || !detail::SkipGroup(t, i)) return std::string_view::npos;
        if (i < t.size() && IsPunct(t[i], ',')) { ++i; continue; }
        return i < t.size() ? t[i].at : std::string_view::npos;
    }
}

inline Write ParseWrite(std::string_view sql) {
    Write w;
    const auto toks = Tokenize(sql);
    if (!toks) { w.mentionsType = true; return w; }  // unreadable text: unknown (caller treats as a type write)
    const std::vector<Token> &t = *toks;
    for (const Token &k : t)
        if ((k.kind == Tok::Ident || k.kind == Tok::String) && Lower(k.text) == "type") w.mentionsType = true;
    size_t i = 0;
    if (t.empty()) return w;
    // Codex re-check 15: SQLite keeps empty statements (`;`) before the write in sqlite3_sql;
    // the write after them is parsed like any other.
    if (IsPunct(t[0], ';')) {
        Write inner = ParseWrite(sql.substr(t[0].at + 1));
        inner.mentionsType = inner.mentionsType || w.mentionsType;
        return inner;
    }
    if (IsWord(t[0], "with")) {
        // D5: the outer statement after the CTE is judged like any other write (its own
        // verb, table and written columns); an unreadable CTE stays unknown.
        const size_t at = AfterWith(t);
        if (at == std::string_view::npos || at == 0) return w;
        Write inner = ParseWrite(sql.substr(at));
        inner.mentionsType = inner.mentionsType || w.mentionsType;
        inner.strict = false;  // CTE parameters are not the write's own parameters in order
        return inner;
    }
    if (IsWord(t[0], "update")) {
        w.verb = Verb::Update;
        ++i;
        if (i < t.size() && IsWord(t[i], "or")) i += 2;  // OR ROLLBACK|ABORT|REPLACE|FAIL|IGNORE
        if (!detail::Table(t, i, &w.table, &w.schema)) return w;
        // [AS] alias, INDEXED BY name, NOT INDEXED (Codex full H2/B5: an alias used to
        // leave the statement unread, so a SET that only reads "type" was refused).
        if (i + 1 < t.size() && IsWord(t[i], "as") && t[i + 1].kind == Tok::Ident) i += 2;
        else if (i < t.size() && t[i].kind == Tok::Ident && !IsWord(t[i], "set") && !IsWord(t[i], "indexed") &&
                 !IsWord(t[i], "not"))
            ++i;
        if (i + 2 < t.size() && IsWord(t[i], "indexed") && IsWord(t[i + 1], "by") && t[i + 2].kind == Tok::Ident) i += 3;
        else if (i + 1 < t.size() && IsWord(t[i], "not") && IsWord(t[i + 1], "indexed")) i += 2;
        if (i >= t.size() || !IsWord(t[i], "set")) return w;  // anything else: not read
        detail::ParseUpdateTail(t, i + 1, &w);
        return w;
    }
    if (IsWord(t[0], "insert") || IsWord(t[0], "replace")) {
        w.verb = Verb::Insert;
        ++i;
        if (IsWord(t[0], "insert") && i < t.size() && IsWord(t[i], "or")) i += 2;
        if (i >= t.size() || !IsWord(t[i], "into")) return w;
        ++i;
        if (!detail::Table(t, i, &w.table, &w.schema)) return w;
        detail::ParseInsertTail(t, i, &w);
        return w;
    }
    return w;  // WITH ... and other statements: not read (verb Other)
}
inline Write ParseUpdate(std::string_view sql) { return ParseWrite(sql); }

// One bound value of an expanded statement: an integer, or present but not an integer.
struct Value {
    bool integer = false;
    int64_t v = 0;
    bool null = false;  // bound NULL (e.g. a new row's INTEGER PRIMARY KEY, Codex full N3)
};

// Parses an integer literal token (decimal digits only).
inline std::optional<int64_t> Integer(const std::string &text, bool negative) {
    if (text.empty() || text.size() > 19) return std::nullopt;
    uint64_t v = 0;
    for (char c : text) {
        if (c < '0' || c > '9') return std::nullopt;
        v = v * 10 + uint64_t(c - '0');
    }
    if (v > uint64_t(INT64_MAX)) return std::nullopt;
    return negative ? -int64_t(v) : int64_t(v);
}

// The bound values of `prepared` (plain `?` parameters only, numbered 1..n in order),
// read from its sqlite3_expanded_sql: the two token streams must be identical except
// that each parameter became one literal (NULL, [-]number, string or blob). nullopt
// when they differ anywhere (cut off, another statement, unreadable).
inline std::optional<std::vector<Value>> ExpandedValues(std::string_view expanded, std::string_view prepared) {
    const auto a = Tokenize(prepared), b = Tokenize(expanded);
    if (!a || !b) return std::nullopt;
    std::vector<Value> values;
    size_t j = 0;
    for (const Token &p : *a) {
        if (j >= b->size()) return std::nullopt;
        if (p.kind == Tok::Param) {
            if (!p.anonymous || p.param != int(values.size()) + 1) return std::nullopt;
            Value v;
            bool negative = false;
            if (IsPunct((*b)[j], '-') && j + 1 < b->size() && (*b)[j + 1].kind == Tok::Number) { negative = true; ++j; }
            const Token &k = (*b)[j];
            if (k.kind == Tok::Number) {
                if (const auto n = Integer(k.text, negative)) { v.integer = true; v.v = *n; }
            } else if (IsWord(k, "null") && !negative) {
                v.null = true;
            } else if (!(k.kind == Tok::String || k.kind == Tok::Blob)) {
                return std::nullopt;
            }
            ++j;
            values.push_back(v);
            continue;
        }
        const Token &k = (*b)[j++];
        if (k.kind != p.kind || k.quoted != p.quoted) return std::nullopt;
        if (p.kind == Tok::Ident ? Lower(k.text) != Lower(p.text) : k.text != p.text) return std::nullopt;
    }
    if (j != b->size()) return std::nullopt;
    return values;
}

}  // namespace ktcv2::core::sqlupdate
