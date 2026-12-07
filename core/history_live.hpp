// F13 presentation route (SPEC F13 v2 표시): the app's data stays native; only the
// body getter's result changes while the room table draws or measures a row.
// Pure C++; the glue passes plain facts.
//   LiveRegistry  rows seen with modifyHistory (room read or live edit) -> (plain current, display)
//   LiveBreaker   legacy rate circuit (a render loop driven by our text stops it)
//   DecideExpand  EX-HIS4 recheck for one native getter call
//   DecideReload  the 120 ms fallback reload (legacy refresh policy, EX-HIS7)
#pragma once
#include <cmath>
#include <cstdint>
#include <deque>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include "history_guard.hpp"

namespace ktcv2::core::history {

constexpr size_t kLiveEntries = 512;    // rows remembered per process (oldest dropped)
constexpr size_t kLiveBytes = 8u << 20; // and at most this many bytes of text
constexpr size_t kLivePending = 16;     // reload checks in flight (legacy pendingEdits26100)
constexpr unsigned kLiveFirstDelayMs = 120, kLiveRetryDelayMs = 180;  // legacy ApplyLiveEdit timing

// The native getter returns `current` for this row; inside a room render scope the
// getter may return `display` instead. Entries hold display text only (never a
// stored form): nothing here is ever written anywhere (EX-HIS5 by construction).
struct LiveEntry {
    RowKey key;
    std::string current, display;
    std::string stored;       // the stored message value it was planned from (repeat reads skip planning)
    uint64_t history = 0;     // HistorySignature of the extraInfo it was planned from (review 13)
    unsigned revisions = 0;   // priors shown
    bool live = false;        // registered from an edit in an open room (gets the reload check)
    bool cell = false, height = false;  // expanded in a cell / height pass since Put
    bool inBubble = false;  // 25.11.3: the app's Text config got the display text since Put
    int section = -1, row = -1;         // where the cell pass saw it
};

// FNV-1a of the history input (extraInfo bytes): a repeat read skips planning only
// when both the stored body and the history are the same (review item 13,
// 2026-12-01: corrected or added history for an unchanged body was skipped).
inline uint64_t HistorySignature(std::string_view extra) {
    uint64_t h = 1469598103934665603ull;
    for (unsigned char c : extra) h = (h ^ c) * 1099511628211ull;
    return h;
}

class LiveRegistry {
public:
    // Replaces the row's previous entry (a second edit, a newer read), drops the
    // oldest entries while over the count or byte budget.
    void Put(const RowKey &key, std::string current, std::string display, unsigned revisions, std::string stored = {},
             bool live = false, uint64_t history = 0) {
        if (!key.Valid() || current.empty() || display.size() <= current.size() ||
            display.compare(0, current.size(), current) != 0)
            return;  // display always starts with the current body (ComposeDisplay)
        Erase(key);
        LiveEntry e{key, std::move(current), std::move(display), std::move(stored), history, revisions, live};
        const size_t cost = Cost(e);
        if (cost > kLiveBytes) return;
        while (!entries_.empty() && (entries_.size() >= kLiveEntries || bytes_ + cost > kLiveBytes)) {
            bytes_ -= Cost(entries_.front());
            entries_.pop_front();
        }
        bytes_ += cost;
        entries_.push_back(std::move(e));
    }
    // An entry already planned from exactly this stored value and history (no work to redo).
    bool Planned(const RowKey &key, std::string_view stored, uint64_t history = 0) const {
        for (const LiveEntry &e : entries_)
            if (e.key == key) return !e.stored.empty() && e.stored == stored && e.history == history;
        return false;
    }
    void Erase(const RowKey &key) {
        for (auto it = entries_.begin(); it != entries_.end(); ++it)
            if (it->key == key) { bytes_ -= Cost(*it); entries_.erase(it); return; }
    }
    // Review round 2 B5: a newer room read of this row no longer supports its
    // SQL-derived plan (history absent, oversized or malformed): drop it. Plans from a
    // live edit event stay (they came from the app's own newer in-memory update).
    bool Withdraw(const RowKey &key) {
        for (auto it = entries_.begin(); it != entries_.end(); ++it)
            if (it->key == key) {
                if (it->live) return false;
                bytes_ -= Cost(*it);
                entries_.erase(it);
                return true;
            }
        return false;
    }
    bool Empty() const { return entries_.empty(); }
    // Cheap pre-filter: some entry's current body has this many bytes.
    bool MayMatch(size_t currentBytes) const {
        for (const LiveEntry &e : entries_)
            if (e.current.size() == currentBytes) return true;
        return false;
    }
    // Exact row and exact native current body, or nullptr.
    LiveEntry *Find(const RowKey &key, std::string_view native) {
        for (LiveEntry &e : entries_)
            if (e.key == key && e.current == native) return &e;
        return nullptr;
    }
    LiveEntry *Get(const RowKey &key) {
        for (LiveEntry &e : entries_)
            if (e.key == key) return &e;
        return nullptr;
    }
    size_t Size() const { return entries_.size(); }
    size_t Bytes() const { return bytes_; }

private:
    static size_t Cost(const LiveEntry &e) { return e.current.size() + e.display.size() + e.stored.size(); }
    std::deque<LiveEntry> entries_;
    size_t bytes_ = 0;
};

// Legacy LiveHistoryRatePolicy copy breaker, reduced to what the getter route can
// cause: expansions counted in 1 s windows; >= 512 expansions at >= 400/s for three
// windows in a row trips the route off for the rest of the run.
class LiveBreaker {
public:
    bool Tripped() const { return tripped_; }
    // now: monotonic seconds. Returns true when this call tripped the breaker.
    bool Observe(double now) {
        if (tripped_ || !std::isfinite(now)) return false;
        if (!started_ || now < began_) { started_ = true; began_ = now; calls_ = 0; }
        ++calls_;
        if (now - began_ < 1.0) return false;
        const double rate = calls_ / (now - began_);
        hot_ = (calls_ >= 512 && rate >= 400.0) ? hot_ + 1 : 0;
        started_ = false;
        if (hot_ >= 3) tripped_ = true;
        return tripped_;
    }

private:
    bool started_ = false, tripped_ = false;
    double began_ = 0;
    uint64_t calls_ = 0;
    unsigned hot_ = 0;
};

// EX-HIS4 for one getter call. Everything must hold; the first failing fact names
// the reason (fixed codes, C7). Facts the glue reads on the calling thread.
struct ExpandFacts {
    bool featureOn = false;
    bool mainThread = false;
    bool renderScope = false;   // inside the verified room table's cellForRow/heightForRow
    bool roomTable = false;     // that call's receiver is the room table controller and its table is the argument
    // No window fact (2026-12-06 EX-HIS11): the app binds a reopened room's bubble text
    // before the table is in a window and measures it after, so a window check made the two
    // passes disagree (tall blank bubbles). DecideReload still needs a visible room.
    bool tripped = false;       // LiveBreaker
    bool identity = false;      // the model's record names a registered (kind, chat, log)
    bool current = false;       // the native getter result is exactly that row's current body
};

inline const char *DecideExpand(const ExpandFacts &f) {
    if (!f.featureOn) return "off";
    if (!f.mainThread) return "thread";
    if (!f.renderScope) return "scope";
    if (!f.roomTable) return "table";
    if (f.tripped) return "overheat";
    if (!f.identity) return "row";
    if (!f.current) return "current";
    return nullptr;
}

// The fallback reload after an edit (legacy ApplyLiveEdit26100): only when the
// native re-render did not already show the row expanded in both passes, and only
// the one visible row whose cell already holds the app's *updated* model. v2 never
// redraws before the app has applied its own update (a reload with the old model
// could race the app's update of that row; 2026-11-30 open-room miss, SPEC F13
// EX-HIS7) and never reloads other rows (legacy reloaded only the matched row).
enum class Reload { Done, Row, Retry, Skip };
struct ReloadFacts {
    bool featureOn = false;
    bool registered = false;     // the entry still exists (not replaced/dropped)
    bool roomVisible = false;    // last room table: in a window, delegate is the room controller
    bool busy = false;           // dragging, decelerating, uncommitted updates or inside a render pass
    bool mayRetry = false;
    bool seenCell = false, seenHeight = false;
    bool rowCell = false;        // a visible cell of that table shows this row (kind, chat, log)
    bool rowCurrent = false;     // and its model's stored message is the registered (edited) one
};
struct ReloadDecision {
    Reload action;
    const char *reason;
};

inline ReloadDecision DecideReload(const ReloadFacts &f) {
    if (!f.featureOn) return {Reload::Skip, "off"};
    if (!f.registered) return {Reload::Skip, "row"};
    if (f.seenCell && f.seenHeight) return {Reload::Done, nullptr};
    if (!f.roomVisible) return {Reload::Skip, "window"};
    if (f.busy) return f.mayRetry ? ReloadDecision{Reload::Retry, nullptr} : ReloadDecision{Reload::Skip, "busy"};
    if (!f.rowCell) return {Reload::Skip, "not_visible"};  // drawn expanded when it scrolls in
    if (!f.rowCurrent)  // the app has not applied its own update yet: wait, never race it
        return f.mayRetry ? ReloadDecision{Reload::Retry, nullptr} : ReloadDecision{Reload::Skip, "stale"};
    return {Reload::Row, nullptr};
}

// In-flight reload checks: one per row, at most kLivePending.
class LivePending {
public:
    bool Add(const RowKey &key) {
        if (keys_.size() >= kLivePending) return false;
        return keys_.insert(key).second;
    }
    void Remove(const RowKey &key) { keys_.erase(key); }
    size_t Size() const { return keys_.size(); }

private:
    std::set<RowKey> keys_;
};

}  // namespace ktcv2::core::history
