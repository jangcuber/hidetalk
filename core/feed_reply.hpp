// F23 pure rules: the swipe gesture on a join/leave notice and the notice
// sentence the outgoing quote may carry. No UIKit; host-tested (tests/core).
#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <optional>
#include <map>
#include <string>
#include <vector>

namespace ktcv2 { namespace core { namespace feed_reply {

// A left swipe: horizontal component dominates (1.2x). Native scrolling and
// navigation thresholds are not touched; the feature only refuses to begin.
inline bool LeftSwipe(double x, double y) {
    return std::isfinite(x) && std::isfinite(y) && x < 0 && -x > std::fabs(y) * 1.2;
}
// EX-FEED2: the recognizer can ask to begin with a velocity of exactly zero
// (seen on a 26.9.2 test VM after a left drag); the translation so far decides.
inline bool ShouldBegin(double vx, double vy, double tx, double ty) {
    if (vx == 0 && vy == 0) return LeftSwipe(tx, ty);
    return LeftSwipe(vx, vy);
}
// Row offset for a drag of x points: follows the finger to -80, then resists.
inline double Offset(double x) {
    if (!std::isfinite(x) || x >= 0) return 0;
    return x >= -80 ? x : -80 - 16 * (1 - std::exp((x + 80) / 80));
}
// A drag that ends at or beyond 56 points left selects the reply.
inline bool Selects(double x) { return std::isfinite(x) && x <= -56; }

inline bool EndsWith(const std::string &s, const std::string &suffix) {
    return s.size() >= suffix.size() && s.compare(s.size() - suffix.size(), suffix.size(), suffix) == 0;
}

// The app's single join/leave sentence (UTF-8), Korean or English UI. The
// English forms need a non-blank name before the ending.
inline bool IsJoinOrLeaveCaption(const std::string &text) {
    if (text.empty() || text.size() > 768) return false;
    for (const char *ko : {"님이 들어왔습니다.", "님이 나갔습니다."})
        if (EndsWith(text, ko)) return true;
    for (const char *en : {" joined this chatroom.", " left this chatroom."}) {
        const std::string suffix(en);
        if (!EndsWith(text, suffix) || text.size() == suffix.size()) continue;
        const std::string name = text.substr(0, text.size() - suffix.size());
        if (name.find_first_not_of(" \t") != std::string::npos) return true;
    }
    return false;
}

// EX-FEED4 (2026-12-01, iOS 26 VM): the notice row's label holds the
// sentence on its own line followed by the app's guide lines (a 279-character,
// multi-line text ending in "...요."), so the whole text never ends with the
// sentence. The caption is the one line (trimmed of spaces and CR) that is a
// join/leave sentence; two such lines (even identical ones: M5 Codex round 3, fail
// closed), or none, give no caption.
inline std::optional<std::string> JoinOrLeaveSentence(const std::string &text) {
    if (text.empty() || text.size() > 4096) return std::nullopt;
    std::optional<std::string> found;
    size_t start = 0;
    while (start <= text.size()) {
        size_t end = text.find('\n', start);
        if (end == std::string::npos) end = text.size();
        std::string line = text.substr(start, end - start);
        while (!line.empty() && (line.back() == ' ' || line.back() == '\r' || line.back() == '\t')) line.pop_back();
        size_t lead = 0;
        while (lead < line.size() && (line[lead] == ' ' || line[lead] == '\t')) ++lead;
        line.erase(0, lead);
        if (IsJoinOrLeaveCaption(line)) {
            if (found) return std::nullopt;  // a second sentence line, identical or not: ambiguous
            found = line;
        }
        start = end + 1;
    }
    return found;
}

// Codex round 4 R11: a search over a row's views distinguishes no sentence, exactly
// one, more than one (even identical ones in two labels) and an incomplete search
// (depth/budget ran out). Only One gives a caption; Many and Incomplete clear it.
struct CaptionSearch {
    enum Kind { None, One, Many, Incomplete } kind = None;
    std::string text;
    static CaptionSearch Of(const std::string &shown) {
        CaptionSearch r;
        if (shown.empty() || shown.size() > 4096) return r;
        size_t start = 0, hits = 0;
        while (start <= shown.size()) {
            size_t end = shown.find('\n', start);
            if (end == std::string::npos) end = shown.size();
            std::string line = shown.substr(start, end - start);
            while (!line.empty() && (line.back() == ' ' || line.back() == '\r' || line.back() == '\t')) line.pop_back();
            size_t lead = 0;
            while (lead < line.size() && (line[lead] == ' ' || line[lead] == '\t')) ++lead;
            line.erase(0, lead);
            if (IsJoinOrLeaveCaption(line)) { ++hits; r.text = line; }
            start = end + 1;
        }
        r.kind = hits == 0 ? None : hits == 1 ? One : Many;
        if (r.kind != One) r.text.clear();
        return r;
    }
    // Folds a further subtree's result into this one.
    void Add(const CaptionSearch &o) {
        if (kind == Incomplete || o.kind == None) return;
        if (o.kind == Incomplete) { kind = Incomplete; text.clear(); return; }
        if (kind == None) { *this = o; return; }
        kind = Many;  // One + One (identical or not), or anything + Many
        text.clear();
    }
};

// The remembered caption of each notice row (room/link/source key), at most
// `capacity`, oldest dropped first. A re-read of a row that finds no single sentence
// (ambiguous or failed) clears what was remembered for it, so an outgoing quote never
// carries an older sentence (M5 Codex round 3, fail closed).
class CaptionCache {
public:
    explicit CaptionCache(size_t capacity = 128) : capacity_(capacity) {}
    // Returns true when `caption` was stored, false when the key now has none.
    bool Update(const std::string &key, const std::optional<std::string> &caption) {
        auto at = std::find(order_.begin(), order_.end(), key);
        if (!caption) {
            if (at != order_.end()) {
                order_.erase(at);
                values_.erase(key);
            }
            return false;
        }
        if (at == order_.end()) order_.push_back(key);
        values_[key] = *caption;
        while (order_.size() > capacity_) {
            values_.erase(order_.front());
            order_.erase(order_.begin());
        }
        return true;
    }
    const std::string *Get(const std::string &key) const {
        auto it = values_.find(key);
        return it == values_.end() ? nullptr : &it->second;
    }
    const std::vector<std::string> &Keys() const { return order_; }  // oldest first
    size_t Size() const { return order_.size(); }

private:
    size_t capacity_;
    std::vector<std::string> order_;
    std::map<std::string, std::string> values_;
};

// Quote caption lookup diagnosis (SPEC F23 인용 문구 계약): how a query key
// (room, link, source) relates to one remembered key.
enum class CaptionKey { Exact, SameRoom, Other };
inline CaptionKey MatchCaptionKey(int64_t room, int64_t link, int64_t source, int64_t keyRoom, int64_t keyLink,
                                  int64_t keySource) {
    if (room != keyRoom) return CaptionKey::Other;
    return link == keyLink && source == keySource ? CaptionKey::Exact : CaptionKey::SameRoom;
}
// The reason code for a query over all remembered keys: "hit", "key_mismatch"
// (an entry for the same room but another link or source), or "no_entry".
template <typename Keys>
inline const char *CaptionLookupReason(const Keys &keys, int64_t room, int64_t link, int64_t source) {
    bool sameRoom = false;
    for (const auto &k : keys) {
        const CaptionKey m = MatchCaptionKey(room, link, source, k[0], k[1], k[2]);
        if (m == CaptionKey::Exact) return "hit";
        sameRoom = sameRoom || m == CaptionKey::SameRoom;
    }
    return sameRoom ? "key_mismatch" : "no_entry";
}

}}}  // namespace ktcv2::core::feed_reply
