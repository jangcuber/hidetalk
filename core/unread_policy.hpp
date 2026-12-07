// unread_policy: F15 표시 상한 해제 뒤의 표시 값과 SQL 증명 (SPEC F15, EX-UNR1~3, EX-UNR5).
// Pure. Glue: features/F15-unread-limits.
#pragma once
#include <cstddef>
#include <cstdint>
#include <list>
#include <unordered_map>
#include <unordered_set>

namespace ktcv2::core::unread {

inline constexpr int64_t kStoredCap = 300;  // the app's saved cap ("300+")
inline constexpr int64_t kMaxRows = 200000;
inline constexpr size_t kCacheRooms = 256;  // EX-UNR5: wanted states (EX-UNR11: results kResultRooms)

// The value Chat.unreadCount shows once the native caps are gone. A native value at
// or above the old cap is "300 + what arrived since": not a proof of the complete
// unread interval (EX-UNR1), so it stays 300 (the formatter keeps exactly 300 as
// "300+") unless `proved` (> 300) was proved for exactly this state.
inline int64_t DisplayedUnread(int64_t native, int64_t proved) {
    if (native < kStoredCap) return native;
    return proved > kStoredCap ? proved : kStoredCap;
}

// The room state a proof belongs to. A proof answers only the identical state, so
// a late result for an older state can never replace a newer count (EX-UNR3).
struct State {
    bool open = false;
    int64_t room = 0, read = 0, last = 0, native = 0, account = 0;
    // The smallest count that is a result: F15's uncap proves >= 300; F18's kept badge
    // (EX-BADGE1) recounts any interval (>= 1).
    int64_t floor = kStoredCap;
    // F18 keep (Codex round 4 D02): the room's local read cursor and the F17 store
    // revision the request was made with. A proof answers only a getter that sees the
    // same two values, so a count is never published with a cursor or revision read
    // after the scan. F15's display proofs leave both 0.
    int64_t local = 0;
    uint64_t revision = 0;
    bool operator==(const State &o) const {
        return open == o.open && room == o.room && read == o.read && last == o.last && native == o.native &&
               account == o.account && floor == o.floor && local == o.local && revision == o.revision;
    }
};

// A row-capped scan (F18 keep on the main thread) stops only when a row beyond the cap
// arrives: an interval of exactly `cap` rows still reaches SQLITE_DONE (Codex round 4
// D08). Called for each further SQLITE_ROW with the rows already added.
inline bool RowCapStops(int64_t rowsBefore, int64_t cap) { return cap > 0 && rowsBefore >= cap; }

// How a finished scan that did not prove a count is settled (Codex e #1/#2, round 4
// D01/D07). count: Proof::Finish (-1) or -2 operational; code: Proof::Code.
//  - homeSet/isHome: whether a home store exists now (at completion) and this
//    connection is it. A non-home result is never cached once a home exists (D01: a
//    losing scan's late -1).
//  - Code 10 (a complete interval below the floor) is a definite answer of this store:
//    it is cached even before a home exists or on an open read snapshot (D07), so it
//    does not hold a retry slot forever.
//  - Codes 7 (broken prevId chain) and 9 (last row is not lastMessageID) mean "not all
//    rows are here yet" (a reconnect stores the newest message before the sync fills
//    the gap). They are never cached, with or without a home (DB fuzz 5a810f87 /
//    Codex 12/02 re-check 9 before a home; EX-UNR12 with one, 12/04 concurrent-receive
//    L1: a cached -1 kept the room at 300+ after the gap was filled, because filling it
//    does not change the room state). Retried (-2) at most kPreHomeTries times for the
//    same state, then dropped (-3: not cached, not requeued); the next getter after the
//    backoff asks again.
//  - Any other -1 before a home exists, or from a connection already in a read
//    transaction (txn 1), is retried (-2).
inline constexpr int kPreHomeTries = 3;
inline bool GapCode(int code) { return code == 7 || code == 9; }
inline int64_t SettleFailure(int64_t count, int code, bool homeSet, bool isHome, int txn, int gapTries = 0) {
    if (count != -1) return count;
    if (homeSet && !isHome) return -2;
    if (code == 10) return -1;
    if (GapCode(code)) return gapTries >= kPreHomeTries ? -3 : -2;
    if (!homeSet || txn == 1) return -2;
    return -1;
}

// Whether a state is worth proving: capped native value, a real interval of at
// least 300 log IDs, and for normal rooms a known own account (EX-UNR2).
inline bool NeedsProof(const State &s) {
    return s.native >= kStoredCap && s.room > 0 && s.read > 0 && s.last > s.read && s.last - s.read >= kStoredCap &&
           (s.open || s.account > 0);
}

// One readonly SELECT row: serverLogId, prevId, scope, status, type, userId over
// (read, last] of the room, ascending. Accumulated row by row (no row storage).
struct Row {
    int64_t log, prev, scope, status, type, user;
    bool allIntegers;
};

constexpr int64_t kDeletedTypeBase = 16384;  // stored type of a row deleted for everyone: type + 16384

class Proof {
public:
    explicit Proof(const State &s) : s_(s), previous_(s.read) { seen_.insert(s.read); }
    // Returns false once the interval can no longer be complete (stop reading).
    bool Add(const Row &r) {
        if (++rows_ > kMaxRows) return Fail(1);
        if (!r.allIntegers || r.scope < 1 || r.scope > 3 || (r.status != 1 && r.status != 5) || r.log <= previous_ ||
            seen_.count(r.log))
            return Fail(r.allIntegers ? (r.scope < 1 || r.scope > 3 ? 3 : (r.status != 1 && r.status != 5) ? 4 : 5) : 2);
        if (r.user <= 0) return Fail(6);
        // Every row links to an earlier row by prevId. A main-room row (scope 1, or
        // 3 = main + thread) whose prevId is not a row we have, or points past the
        // previous row, means the local DB lacks part of the interval (EX-UNR1).
        // Thread-only rows (scope 2) may hang off rows before the read cursor.
        if (r.scope & 1) {
            if (!seen_.count(r.prev) || r.prev > previous_) return Fail(7);
            // A row deleted for everyone (stored type + 16384) stays in the chain but is not
            // unread: the app does not count it (2026-12-02 regression NL1: v2 kept 2, legacy
            // and the app 1). Join/leave notice rows are counted (EX-UNR1 note).
            if (r.type >= kDeletedTypeBase) ++deletedMainRows_;
            else {
                ++mainRows_;
                if (!s_.open && s_.account > 0 && r.user == s_.account) ++ownMainRows_;  // EX-UNR2: normal rooms only
            }
        }
        if (r.type >= 0 && r.type < 62) types_ |= int64_t(1) << r.type;
        else if (r.type >= kDeletedTypeBase) types_ |= int64_t(1) << 62;
        seen_.insert(r.log);
        previous_ = r.log;
        return true;
    }
    // The interval itself was shown incomplete (not a database error).
    bool Failed() const { return failed_; }
    int64_t Rows() const { return rows_; }  // rows read (diagnosis)
    int64_t DeletedMainRows() const { return deletedMainRows_; }  // diagnosis: skipped deleted rows
    int64_t Types() const { return types_; }  // diagnosis: bit t for type t < 62, bit 62 any deleted type
    // Why the proof failed (diagnosis, a number only): 1 rows, 2 non-integer, 3 scope,
    // 4 status, 5 order/duplicate, 6 author, 7 broken prevId chain, 8 not finished,
    // 9 last row is not lastMessageID, 10 fewer than the state's floor (F15 300, F18 keep 1).
    int Code(bool done) const {
        if (failed_) return code_;
        if (!done) return 8;
        if (previous_ != s_.last) return 9;
        return mainRows_ - ownMainRows_ >= (s_.floor > 0 ? s_.floor : 1) ? 0 : 10;  // 10: below the state's floor
    }
    // done: the statement returned SQLITE_DONE. The exact unread count, or -1.
    int64_t Finish(bool done) const {
        if (failed_ || !done || previous_ != s_.last) return -1;
        const int64_t count = mainRows_ - ownMainRows_;
        // Fewer than the state's floor is no result (F15: below the capped value).
        return count >= s_.floor && count > 0 ? count : -1;
    }

private:
    bool Fail(int code) { failed_ = true; code_ = code; return false; }
    State s_;
    int64_t previous_;
    int64_t rows_ = 0, mainRows_ = 0, ownMainRows_ = 0, deletedMainRows_ = 0, types_ = 0;
    bool failed_ = false;
    int code_ = 0;
    std::unordered_set<int64_t> seen_;
};

// One proof per room (open, room). A result is published only for the state the getter
// asked for last, so a proof of an older state that finishes late never evicts the newer
// one (EX-UNR3). A failed proof is kept as -1 for its exact state: the same scan is not
// repeated until the room's state changes.
// EX-UNR11 (12/04 large-rooms M2): the wanted states (requests the queue accepted, at most
// kCacheRooms rooms) and the settled results (at most kResultRooms rooms) are two separate
// LRU lists, so asking about many rooms never evicts a proved result; a hit refreshes
// its room. Before, a refused request still evicted results and hits did not count, so
// with more than 256 rooms at 300+ almost no proved number was ever shown.
inline constexpr size_t kResultRooms = 1024;
class ProofCache {
public:
    // > 0 proved count, -1 proof failed, 0 nothing for this exact state. A hit makes the
    // room the most recently used result.
    int64_t Get(const State &s) {
        const uint64_t key = Key(s);
        auto it = map_.find(key);
        if (it == map_.end() || !(it->second.first == s)) return 0;
        Touch(results_, key);
        return it->second.second;
    }
    // A request for `s` was accepted (it becomes the room's current state). Call it only
    // for a request the queue took.
    void Want(const State &s) {
        const uint64_t key = Key(s);
        if (const uint64_t gone = Touch(wantOrder_, key, kCacheRooms); gone != kNone) wanted_.erase(gone);
        wanted_[key] = s;
    }
    // Returns false (and stores nothing) when `s` is no longer the wanted state.
    bool Put(const State &s, int64_t count) {
        const uint64_t key = Key(s);
        auto w = wanted_.find(key);
        if (w == wanted_.end() || !(w->second == s) || count == 0) return false;
        auto old = map_.find(key);
        if (count < 0 && old != map_.end() && old->second.first == s && old->second.second > 0)
            return false;  // a second scan of the same state that failed keeps the proved count
        if (const uint64_t gone = Touch(results_, key, kResultRooms); gone != kNone) map_.erase(gone);
        map_[key] = {s, count > 0 ? count : -1};
        return true;
    }
    size_t Size() const { return map_.size(); }
    size_t Wanted() const { return wanted_.size(); }

private:
    static constexpr uint64_t kNone = ~uint64_t(0);
    static uint64_t Key(const State &s) { return (uint64_t(s.room) << 1) ^ uint64_t(s.open); }
    // Moves `key` to the back of `order`; when it was new and `order` was full, drops and
    // returns the front key (kNone otherwise). cap 0: refresh only, never add.
    struct Order {
        std::list<uint64_t> list;
        std::unordered_map<uint64_t, std::list<uint64_t>::iterator> where;
    };
    static uint64_t Touch(Order &order, uint64_t key, size_t cap = 0) {
        if (auto it = order.where.find(key); it != order.where.end()) {
            order.list.splice(order.list.end(), order.list, it->second);
            return kNone;
        }
        if (cap == 0) return kNone;
        uint64_t gone = kNone;
        if (order.list.size() >= cap) {
            gone = order.list.front();
            order.where.erase(gone);
            order.list.pop_front();
        }
        order.where[key] = order.list.insert(order.list.end(), key);
        return gone;
    }
    std::unordered_map<uint64_t, std::pair<State, int64_t>> map_;
    std::unordered_map<uint64_t, State> wanted_;
    Order results_, wantOrder_;
};

// EX-UNR10 (12/04 large-rooms M1): pacing of one room's scans. Each new message changes the
// room state, so the whole interval is read again (an earlier count cannot be extended: the
// app rewrites rows already counted, e.g. a deletion for everyone sets type + 16384 in place,
// and another process can fill gaps, so only a full scan equals a full scan). A room whose
// last scan read kPaceRows rows or more waits ScanGapSeconds after that scan before a scan
// of a newer state starts, and such a room's later requests start background-only (they
// would hit the main-thread row cap again). Retries of the same state are not paced.
inline constexpr int64_t kPaceRows = 2000;  // the main-thread keep cap (F15 kMainKeepRows)
inline double ScanGapSeconds(int64_t rows) {
    if (rows < kPaceRows) return 0;
    const double gap = double(rows) / 20000.0;  // 200k rows: 10 s
    return gap < 1 ? 1 : gap > 10 ? 10 : gap;
}
class ScanPacer {
public:
    static constexpr size_t kRooms = 512;
    // A scan of the room ended at `now` after reading `rows` rows.
    void Note(bool open, int64_t room, double now, int64_t rows) {
        const uint64_t key = (uint64_t(room) << 1) ^ uint64_t(open);
        if (rows < kPaceRows) { rooms_.erase(key); return; }
        if (rooms_.size() >= kRooms && !rooms_.count(key)) {
            auto oldest = rooms_.begin();
            for (auto it = rooms_.begin(); it != rooms_.end(); ++it)
                if (it->second < oldest->second) oldest = it;
            rooms_.erase(oldest);
        }
        rooms_[key] = now + ScanGapSeconds(rows);
    }
    // When a scan of a new state of the room may start (0: no limit).
    double NotBefore(bool open, int64_t room) const {
        auto it = rooms_.find((uint64_t(room) << 1) ^ uint64_t(open));
        return it == rooms_.end() ? 0 : it->second;
    }
    // The room's last scan was long: new requests start off the main thread.
    bool Big(bool open, int64_t room) const { return rooms_.count((uint64_t(room) << 1) ^ uint64_t(open)) != 0; }
    void Clear() { rooms_.clear(); }
    size_t Size() const { return rooms_.size(); }

private:
    std::unordered_map<uint64_t, double> rooms_;  // key -> earliest start of the next new-state scan
};

// ---- F18 OFF keeps the badge (EX-BADGE1, 2026-12-01 decision B) ----
// F17 hid the room's read (the server cursor is behind the app's local read) and the
// room has messages after the server cursor: the app's own count (cleared by the
// local read) is replaced by a recount of (server, last].
inline bool KeepBadgeNeeded(bool hidden, bool clear, int64_t local, int64_t server, int64_t last) {
    return hidden && !clear && server > 0 && server < local && last > server;
}
// Full audit C-36/D-37/E-49: an acknowledged read (F34 manual read, F35 own send) clears a
// positive list badge to 0 only when it reaches the room's last message.
inline bool ClearAfterAcknowledged(int64_t native, int64_t read, int64_t last) {
    return native > 0 && last > 0 && read >= last;
}

// EX-BADGE5 (legacy KTCReadStatusBadgeProofs, BadgeProofCount): a count that a keep
// published earlier for this room is remembered with the server cursor and last message it
// was proved for. It is a floor for the same server cursor (no read accepted since) while
// the room's last message has not gone back: the recount needs the room-screen account,
// which a cold launch with only the list on screen does not have (12/02 regression
// F18-OFF: v2 0, legacy 3). 0 when the saved proof does not answer this state.
struct SavedKeep {
    int64_t server = 0, last = 0, count = 0;
};
inline bool SavedKeepValid(const SavedKeep &s) {
    return s.server > 0 && s.last > s.server && s.count > 0 && s.count <= s.last - s.server;
}
inline int64_t SavedKeepFloor(const SavedKeep &s, int64_t server, int64_t last) {
    if (!SavedKeepValid(s) || s.server != server || last < s.last) return 0;
    return s.count;
}

// The value to publish through the app's updateUnreadCount:, or 0 for none: only a
// recount above the app's value and inside the interval; capped at 300 unless F15 is on.
// EX-BADGE6 (coordinator 12/03, 12/02 NL1: v2 1 -> 2, legacy 1): `ceiling` is the badge the
// room had before this visit (the highest app value seen for this server cursor, or the
// saved EX-BADGE5 value); keep never raises the badge above it. -1: no ceiling (old callers).
inline int64_t KeepBadgeTarget(int64_t proved, int64_t native, int64_t server, int64_t last, bool uncap,
                               int64_t ceiling = -1) {
    if (proved <= 0 || native < 0 || proved <= native || proved > last - server) return 0;
    int64_t target = uncap ? proved : (proved < kStoredCap ? proved : kStoredCap);
    if (ceiling >= 0 && target > ceiling) target = ceiling;
    return target > native ? target : 0;
}

}  // namespace ktcv2::core::unread
