// read_cursor_policy: F17 서버 커서 규칙과 자동 동기화 상한 (SPEC F17, EX-RD1, EX-RD2, EX-RD4).
// Pure: no app objects, no addresses. Glue: features/F17-hide-read.
#pragma once
#include <mutex>
#include <unordered_map>
#include <algorithm>
#include <cstdint>

namespace ktcv2::core::read {

// One room's saved network cursor. `confirmed` is set only by an accepted manual
// read (F34); an automatic capture never sets it. `account` (EX-RD4): the account that
// wrote it, 0 when unknown (older records, or no account observed at the time).
// `held` is never stored: EffectiveEntry sets it on a confirmed record it does not trust
// ahead of the app's own cursor (repeated only up to the observed value, never recaptured).
struct CursorEntry {
    bool present = false;
    int64_t seen = 0;
    int64_t read = 0;
    bool confirmed = false;
    int64_t account = 0;
    bool held = false;
};

// EX-RD4 (2026-12-04 db-edge review, resign-version.md #1/#2, verify-account.md): the store
// is keyed by room id only and survives an account change on the same install. Who is
// using the app now, as far as the caller can tell: `live` when `account` was observed for
// this process (a room screen's verified myUserID, or F15's verified profile getter);
// otherwise an estimate (the persistent owner written at the last room screen).
struct Viewer {
    int64_t account = 0;
    bool live = false;
};

enum class Ownership { Same, Unknown, Other };

// Same only when both accounts are known, equal and the viewer is live. Other when both are
// known and differ (also against an estimate: the most recent room screen was another
// account's). Everything else is Unknown.
inline Ownership OwnerOf(const CursorEntry &e, Viewer v) {
    if (!e.present || e.account <= 0 || v.account <= 0) return Ownership::Unknown;
    if (e.account != v.account) return Ownership::Other;
    return v.live ? Ownership::Same : Ownership::Unknown;
}

// The record as `v` may use it. `bound`: the highest cursor the app itself holds for the
// room as this account (its lastReadMessageID; the network getter also counts its observed
// lastSeenMessageID), < 0 unknown.
//   Other   -> absent: another account's cursor is never repeated (the getter captures over it).
//   Same    -> unchanged (EX-RD2: an accepted read is repeated ahead of the lagging mirror).
//   Unknown -> a confirmed read ahead of `bound` is not trusted: it becomes `held`
//              (unconfirmed, answered with min(seen, observed), never recaptured).
inline CursorEntry EffectiveEntry(const CursorEntry &e, Viewer v, int64_t bound) {
    switch (OwnerOf(e, v)) {
    case Ownership::Other: return CursorEntry{};
    case Ownership::Same: return e;
    case Ownership::Unknown: break;
    }
    if (!e.confirmed || (bound >= 0 && e.read <= bound)) return e;
    CursorEntry held = e;
    held.confirmed = false;
    held.held = true;
    return held;
}

// One stored number of a cursor record: `exact` only when it is an integer (the glue
// compares the NSNumber with its integer conversion, legacy rule); `value` is its
// integer part (longLongValue), -1 when there is no usable number (missing, not a
// number, NaN).
struct StoredNumber { bool exact = false; int64_t value = -1; };

// The room record as stored (legacy schema {seen, read, manualConfirmed}). A negative
// seen is absent. An inexact (fractional) seen counts as its integer part, never
// confirmed: legacy reads it with longLongValue, and treating it as absent would let the
// next network getter capture a later cursor (full audit round 3 C-30: seen 100.5 gave
// v2 150, legacy 100). An inexact read is unknown (-1) and can never be confirmed, so a
// fractional value never becomes an integer ACK. `account` (EX-RD4, optional field): only
// an exact positive integer names an account; anything else is unknown (0).
inline CursorEntry FromStored(StoredNumber seen, StoredNumber read, bool confirmed, StoredNumber account = {}) {
    CursorEntry e;
    if (seen.value < 0) return e;
    e.present = true;
    e.seen = seen.value;
    e.read = read.exact && read.value >= 0 ? read.value : -1;
    e.confirmed = seen.exact && confirmed && e.read >= 0 && e.seen <= e.read;  // seen ahead of read is malformed
    e.account = account.exact && account.value > 0 ? account.value : 0;
    return e;
}

// Only a complete accepted-ACK record may repeat a watermark ahead of the local
// mirror (EX-RD2). Anything malformed counts as unconfirmed.
inline bool ConfirmedRead(const CursorEntry &e, int64_t *read) {
    if (!e.present || !e.confirmed || e.seen < 0 || e.read <= 0 || e.seen > e.read) return false;
    if (read) *read = e.read;
    return true;
}

// The value a validated network caller of lastSeenMessageID gets, and whether the
// observed value is captured as the room's first baseline.
struct NetworkSeen {
    int64_t value;
    bool capture;  // store {seen: observed, read: localRead}
};

// True when NetworkSeenCursor would capture, i.e. the caller must read the local
// read cursor first (the glue reads it only then, like the legacy tweak).
inline bool NeedsLocalRead(const CursorEntry &e, int64_t observed) {
    return observed >= 0 && !(e.present && e.seen >= 0 && (e.seen <= observed || e.confirmed || e.held));
}

// The same before EffectiveEntry (EX-RD4): another account's record is captured over (needs
// the local read); an account-unknown confirmed read ahead of the observed value needs the
// local read to decide whether it is trusted.
inline bool NeedsLocalRead(const CursorEntry &e, int64_t observed, Viewer v) {
    if (observed < 0) return false;
    const Ownership o = OwnerOf(e, v);
    if (o == Ownership::Other) return true;
    if (o == Ownership::Unknown && e.present && e.confirmed && e.read > observed) return true;
    return NeedsLocalRead(e, observed);
}

// observed: the native getter's value. localRead: lastReadMessageID (< 0 unknown).
inline NetworkSeen NetworkSeenCursor(const CursorEntry &e, int64_t observed, int64_t localRead) {
    if (observed < 0) return {observed, false};
    // A held record (EX-RD4) answers like a baseline: min(seen, observed), no capture
    // (verify-account 3.1: recapturing would overwrite the confirmed record).
    if (e.present && e.seen >= 0 && (e.seen <= observed || e.confirmed || e.held)) {
        int64_t acknowledged = 0;
        if (ConfirmedRead(e, &acknowledged)) return {acknowledged, false};
        return {std::min(e.seen, observed), false};
    }
    // No usable baseline (or an unconfirmed one ahead of the server's mirror):
    // the first value the network path sees becomes the baseline.
    if (localRead < 0) return {observed, false};
    return {observed, true};
}

// The network seen-cursor getter without holding the store lock across the app
// (Codex re-check 12/01: the app's read getter may re-enter the store on the same
// thread; with a plain mutex held across it that deadlocks).
//   load(&revision) -> CursorEntry : the room's entry and room revision, taken under the lock
//   readLocal() -> int64_t         : the app's lastReadMessageID, called with no lock held
//   commit(revision, seen, read)   : under the lock, saves the baseline only while the room's
//                                    revision is still `revision`; false when it changed
// A lost race re-evaluates against the newer entry (at most 3 tries); after that no
// capture happens this time and the native value is returned, like an unknown local read.
// `viewer` (EX-RD4): the record is used as EffectiveEntry gives it to that viewer; the
// caller's commit stores the viewer's account with a capture only when it is live.
template <class Load, class ReadLocal, class Commit>
NetworkSeen NetworkSeenUnlocked(int64_t observed, Viewer viewer, Load load, ReadLocal readLocal, Commit commit) {
    for (int attempt = 0; attempt < 3; ++attempt) {
        uint64_t revision = 0;
        const CursorEntry stored = load(&revision);
        const int64_t localRead = NeedsLocalRead(stored, observed, viewer) ? readLocal() : -1;
        const CursorEntry entry = EffectiveEntry(stored, viewer, std::max(observed, localRead));
        const NetworkSeen out = NetworkSeenCursor(entry, observed, localRead);
        if (!out.capture || commit(revision, observed, localRead)) return out;
    }
    return {observed, false};
}

// Automatic syncMessages: never ask past the saved cursor while hiding. cur is
// already the saved cursor (read.room_sync.seen_cursor). A zero cursor is a room
// without a server baseline (new room cur=max=0 closes the session, EX-RD1).
inline int64_t SyncMessagesMax(bool automatic, bool active, int64_t cur, int64_t max) {
    return automatic && active && cur > 0 && max > cur ? cur : max;
}

// Automatic syncBadge: an empty range at the saved cursor, except cursor 0 (EX-RD1).
inline int64_t SyncBadgeMax(bool automatic, bool active, int64_t cur, int64_t max) {
    return automatic && active && cur != 0 ? cur : max;
}

// The read cursor the unread count (F15/F18) should use while hiding: the saved
// read, never ahead of the local one unless a manual read confirmed it.
inline int64_t UnreadCursor(const CursorEntry &e, int64_t local) {
    if (!e.present || local < 0) return local;
    int64_t cursor = e.read;
    if (!e.confirmed && e.seen >= 0) cursor = std::min(e.seen, e.read);
    if (cursor < 0) return local;
    return e.confirmed ? cursor : std::min(cursor, local);
}

// F15's uncapped count while F17 hides reads (full audit 12/02 item 4, legacy
// KTC26100UnreadBadge.inc:63): with F18 ON (clear) the user's own local read is the
// start when it is ahead of the hidden server cursor; otherwise the server cursor.
// Example: server 100, local 400, last 750 -> 350 with F18 ON, 650 with F18 OFF.
inline int64_t UncapCursor(const CursorEntry &e, int64_t local, bool clearOn) {
    const int64_t server = UnreadCursor(e, local);
    return clearOn && local >= 0 && server < local ? local : server;
}

// F18 ON: a room whose local read already covers its last message, while the server
// still holds an older (hidden) cursor, gets its badge cleared. A room without a
// saved cursor, or one the server already caught up with, is left to the app.
inline bool ClearVisitedBadge(bool hidden, bool clear, int64_t local, int64_t server, int64_t last, int64_t native) {
    return hidden && clear && server > 0 && server < local && last > 0 && local >= last && native > 0;
}

// Persisting the cursor store outside its lock (Codex re-check 3): a synchronous
// observer of the defaults write may re-enter the store (Revision/Load, or even a save)
// on the same thread. Saves change the in-memory store under the lock and call
// Changed(); Flush (lock NOT held) writes the latest snapshot with no lock held. One
// flusher at a time; a change made during a write (re-entrant or another thread) is
// written by the same flusher's next pass, so the last persisted snapshot is the newest.
class WriteBehind {
public:
    void Changed() { ++dirty_; }  // store lock held
    template <class Mutex, class Snapshot, class Write>
    void Flush(Mutex &m, Snapshot snapshot, Write write) {
        for (;;) {
            uint64_t seq = 0;
            decltype(snapshot()) snap{};
            {
                std::lock_guard<Mutex> g(m);
                if (busy_ || persisted_ == dirty_) return;
                busy_ = true; seq = dirty_; snap = snapshot();
            }
            write(snap);
            std::lock_guard<Mutex> g(m);
            persisted_ = seq; busy_ = false;
        }
    }

private:
    uint64_t dirty_ = 0, persisted_ = 0;
    bool busy_ = false;
};

// Per-room revision of the cursor store (Codex round 4 D09): a save of one room changes
// only that room's revision; clearing the whole store changes every room's (epoch).
// Value = epoch << 32 | that room's save count (both wrap only after 2^32 changes).
class RoomRevisions {
public:
    uint64_t Get(int64_t room) const {
        auto it = counts_.find(room);
        return (uint64_t(epoch_) << 32) | (it == counts_.end() ? 0u : it->second);
    }
    void Saved(int64_t room) { ++counts_[room]; }
    void Cleared() { ++epoch_; counts_.clear(); }

private:
    uint32_t epoch_ = 0;
    std::unordered_map<int64_t, uint32_t> counts_;
};

}  // namespace ktcv2::core::read
