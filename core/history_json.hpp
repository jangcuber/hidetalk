// F13: bounded reader for extraInfo's "modifyHistory" (SPEC F13 구현 계약).
// Pure: bytes in, plain revisions out. Unknown JSON, size excess or any shape
// the native app never wrote yields "no history" so the caller returns the
// original column (fail-open, C3). No Foundation, no app types.
#pragma once
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <set>
#include <string>
#include <string_view>
#include <vector>

namespace ktcv2::core::history {

constexpr size_t kMaxExtraBytes = 65536;     // whole extraInfo column
constexpr size_t kMaxItems = 64;             // modifyHistory entries
constexpr size_t kMaxItemBytes = 16384;      // one revision message (stored form)
constexpr size_t kMaxTotalBytes = 65536;     // all stored messages together
constexpr unsigned kMaxDepth = 16;

// One modifyHistory item exactly as stored: ciphertext stays ciphertext.
struct Revision {
    int32_t revision = 0;
    std::string message;
    bool encrypted = false;
    bool operator==(const Revision &o) const {
        return revision == o.revision && message == o.message && encrypted == o.encrypted;
    }
};

enum class ParseStatus { Ok, NoHistory, Malformed, TooLarge };

namespace detail {
struct Reader {
    std::string_view s;
    size_t i = 0;
    bool fail = false;

    void Ws() { while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')) ++i; }
    bool Eat(char c) { Ws(); if (i < s.size() && s[i] == c) { ++i; return true; } return false; }
    char Peek() { Ws(); return i < s.size() ? s[i] : '\0'; }

    static void Utf8(uint32_t cp, std::string *out) {
        if (cp < 0x80) { out->push_back(char(cp)); return; }
        if (cp < 0x800) { out->push_back(char(0xC0 | (cp >> 6))); }
        else if (cp < 0x10000) { out->push_back(char(0xE0 | (cp >> 12))); out->push_back(char(0x80 | ((cp >> 6) & 0x3F))); }
        else {
            out->push_back(char(0xF0 | (cp >> 18)));
            out->push_back(char(0x80 | ((cp >> 12) & 0x3F)));
            out->push_back(char(0x80 | ((cp >> 6) & 0x3F)));
        }
        out->push_back(char(0x80 | (cp & 0x3F)));
    }
    bool Hex4(uint32_t *v) {
        if (i + 4 > s.size()) return false;
        uint32_t r = 0;
        for (int k = 0; k < 4; ++k) {
            const char c = s[i++];
            r <<= 4;
            if (c >= '0' && c <= '9') r |= uint32_t(c - '0');
            else if (c >= 'a' && c <= 'f') r |= uint32_t(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') r |= uint32_t(c - 'A' + 10);
            else return false;
        }
        *v = r;
        return true;
    }
    // A JSON string; `out` may be null to skip. Lone surrogates and control
    // characters are malformed (the native writer never emits them).
    bool String(std::string *out, size_t limit) {
        if (!Eat('"')) return false;
        while (i < s.size()) {
            const unsigned char c = static_cast<unsigned char>(s[i++]);
            if (c == '"') return true;
            if (c < 0x20) return false;
            if (c != '\\') { if (out) out->push_back(char(c)); }
            else {
                if (i >= s.size()) return false;
                const char e = s[i++];
                uint32_t cp = 0;
                switch (e) {
                case '"': cp = '"'; break;
                case '\\': cp = '\\'; break;
                case '/': cp = '/'; break;
                case 'b': cp = '\b'; break;
                case 'f': cp = '\f'; break;
                case 'n': cp = '\n'; break;
                case 'r': cp = '\r'; break;
                case 't': cp = '\t'; break;
                case 'u': {
                    if (!Hex4(&cp)) return false;
                    if (cp >= 0xDC00 && cp <= 0xDFFF) return false;
                    if (cp >= 0xD800 && cp <= 0xDBFF) {
                        uint32_t low = 0;
                        if (i + 2 > s.size() || s[i] != '\\' || s[i + 1] != 'u') return false;
                        i += 2;
                        if (!Hex4(&low) || low < 0xDC00 || low > 0xDFFF) return false;
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
                    }
                    if (cp == 0) return false;  // NUL would truncate the C column
                    break;
                }
                default: return false;
                }
                if (out) Utf8(cp, out);
            }
            if (out && out->size() > limit) return false;
        }
        return false;
    }
    // Number token -> value; integral tells whether it has no fraction/exponent effect.
    // RFC 8259 grammar first (review L4, 2026-12-01): strtod also takes "01" and "1.",
    // which are not JSON and must not drive history or quote display.
    bool Digits() {
        const size_t from = i;
        while (i < s.size() && s[i] >= '0' && s[i] <= '9') ++i;
        return i > from;
    }
    bool Number(double *value) {
        Ws();
        const size_t start = i;
        if (i < s.size() && s[i] == '-') ++i;
        if (i >= s.size() || s[i] < '0' || s[i] > '9') return false;
        if (s[i] == '0') ++i;  // a leading zero stands alone
        else Digits();
        if (i < s.size() && s[i] == '.') {
            ++i;
            if (!Digits()) return false;
        }
        if (i < s.size() && (s[i] == 'e' || s[i] == 'E')) {
            ++i;
            if (i < s.size() && (s[i] == '+' || s[i] == '-')) ++i;
            if (!Digits()) return false;
        }
        if (i < s.size() && ((s[i] >= '0' && s[i] <= '9') || s[i] == '.')) return false;  // "01", "1.2.3"
        const std::string token(s.substr(start, i - start));
        char *end = nullptr;
        *value = std::strtod(token.c_str(), &end);
        return end && *end == '\0' && std::isfinite(*value);
    }
    bool Literal(const char *word) {
        Ws();
        const std::string_view w(word);
        if (s.substr(i, w.size()) != w) return false;
        i += w.size();
        return true;
    }
    bool Skip(unsigned depth) {
        if (depth > kMaxDepth) return false;
        const char c = Peek();
        if (c == '"') return String(nullptr, kMaxExtraBytes);
        if (c == '{') {
            ++i;
            if (Eat('}')) return true;
            do {
                if (!String(nullptr, kMaxExtraBytes) || !Eat(':') || !Skip(depth + 1)) return false;
            } while (Eat(','));
            return Eat('}');
        }
        if (c == '[') {
            ++i;
            if (Eat(']')) return true;
            do { if (!Skip(depth + 1)) return false; } while (Eat(','));
            return Eat(']');
        }
        if (c == 't') return Literal("true");
        if (c == 'f') return Literal("false");
        if (c == 'n') return Literal("null");
        double ignored = 0;
        return Number(&ignored);
    }
};

// Native items carry revision as an integral non-negative number (never a Bool)
// and encrypted as absent, true/false or 0/1 (legacy NSNumber rules).
inline bool Item(Reader &r, Revision *out, bool *hasRevision, bool *hasMessage) {
    if (!r.Eat('{')) return false;
    if (r.Eat('}')) return true;
    do {
        std::string key;
        if (!r.String(&key, 64) || !r.Eat(':')) return false;
        if (key == "revision") {
            double v = 0;
            if (*hasRevision || !r.Number(&v) || v < 0 || v > 2147483647.0 || std::floor(v) != v) return false;
            out->revision = int32_t(v);
            *hasRevision = true;
        } else if (key == "message") {
            if (*hasMessage || r.Peek() != '"' || !r.String(&out->message, kMaxItemBytes)) return false;
            *hasMessage = true;
        } else if (key == "encrypted") {
            const char c = r.Peek();
            if (c == 't') { if (!r.Literal("true")) return false; out->encrypted = true; }
            else if (c == 'f') { if (!r.Literal("false")) return false; out->encrypted = false; }
            else {
                double v = 0;
                if (!r.Number(&v) || (v != 0 && v != 1)) return false;
                out->encrypted = v == 1;
            }
        } else if (!r.Skip(2)) {
            return false;
        }
    } while (r.Eat(','));
    return r.Eat('}');
}
}  // namespace detail

// Reads the top-level "modifyHistory" array of an extraInfo object.
inline ParseStatus ParseModifyHistoryRaw(std::string_view extra, std::vector<Revision> *out) {
    out->clear();
    if (extra.empty() || extra.size() > kMaxExtraBytes) return ParseStatus::TooLarge;
    if (extra.find("\"modifyHistory\"") == std::string_view::npos) return ParseStatus::NoHistory;
    detail::Reader r{extra};
    if (!r.Eat('{')) return ParseStatus::Malformed;
    bool found = false;
    size_t total = 0;
    std::set<int32_t> seen;
    if (!r.Eat('}')) {
        do {
            std::string key;
            if (!r.String(&key, 256) || !r.Eat(':')) return ParseStatus::Malformed;
            if (key != "modifyHistory") {
                if (!r.Skip(1)) return ParseStatus::Malformed;
                continue;
            }
            if (found || !r.Eat('[')) return ParseStatus::Malformed;
            found = true;
            if (r.Eat(']')) continue;
            do {
                Revision item;
                bool hasRevision = false, hasMessage = false;
                if (out->size() >= kMaxItems) return ParseStatus::TooLarge;
                if (!detail::Item(r, &item, &hasRevision, &hasMessage) || !hasRevision || !hasMessage)
                    return ParseStatus::Malformed;
                if (!seen.insert(item.revision).second) return ParseStatus::Malformed;  // duplicate revision
                total += item.message.size();
                if (total > kMaxTotalBytes) return ParseStatus::TooLarge;
                out->push_back(std::move(item));
            } while (r.Eat(','));
            if (!r.Eat(']')) return ParseStatus::Malformed;
        } while (r.Eat(','));
        if (!r.Eat('}')) return ParseStatus::Malformed;
    }
    r.Ws();
    if (r.i != extra.size()) return ParseStatus::Malformed;
    if (!found || out->empty()) { out->clear(); return ParseStatus::NoHistory; }
    return ParseStatus::Ok;
}

// Same, but `out` is empty unless the whole value parsed.
inline ParseStatus ParseModifyHistory(std::string_view extra, std::vector<Revision> *out) {
    const ParseStatus status = ParseModifyHistoryRaw(extra, out);
    if (status != ParseStatus::Ok) out->clear();
    return status;
}

}  // namespace ktcv2::core::history
