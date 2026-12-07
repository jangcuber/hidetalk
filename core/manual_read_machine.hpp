// manual_read_machine: F34 수동 읽음 상태 기계 (SPEC F34 상태·이유 코드, EX-MAN1, EX-MAN2).
// Pure, main-thread owner. Not wired yet: F34 needs a verified call/closure bridge
// (C10) before the glue can exist. Kept here so the rules have host tests first.
#pragma once
#include <algorithm>
#include <cstdint>

namespace ktcv2::core::manual {

enum class Phase : uint8_t { Idle, Preflight, Sending, AwaitingResponse, Succeeded, Failed };
// Logged as numbers; the values are the legacy log's (SPEC F34), never renumber.
enum class Reason : uint8_t {
    None = 0, Busy = 1, Unavailable = 2, NothingPending = 3, CursorOrder = 4, RoomChanged = 5,
    NoClient = 6, RequestRejected = 7, NotStarted = 8, Unverified = 9, ServerRejected = 10,
    Timeout = 11, AutomaticBounded = 12,
};

// EX-MAN1: a row can be the read target (and the screen high-water mark) only when
// it is a server-confirmed main-scope row outside a thread.
struct Row { int64_t logId; int status; int scope; bool thread; };
inline bool Eligible(const Row &r) { return r.logId > 0 && r.status == 1 && r.scope == 1 && !r.thread; }

// What a send would ask for: seen..read, or nothing new (reason 3/4).
struct Target { bool ok; int64_t seen, read; Reason why; };
inline Target Plan(int64_t seen, int64_t read, int64_t visible, int64_t savedSeen, int64_t savedRead, bool confirmed) {
    if (seen < 0 || read < 0 || visible < 0 || savedSeen < 0 || savedRead < 0) return {false, 0, 0, Reason::NothingPending};
    const int64_t target = std::max(read, visible);
    if (seen > target) return {false, 0, 0, Reason::CursorOrder};
    if ((!confirmed && (savedSeen > seen || savedRead > read)) || target <= std::max(savedSeen, savedRead))
        return {false, 0, 0, Reason::NothingPending};
    return {true, std::max(seen, visible), target, Reason::None};
}

// EX-MAN7 (option B, no C10 change, 2026-12-02): one of my own confirmed rows that this
// room screen showed, seen again as deleted (delete for everyone: from this device or,
// while the room is open, from my other device), asks for one automatic read. Per room
// visit; remembers the last kKeep own rows; each row triggers at most once.
class OwnDeleteWatch {
public:
    static constexpr unsigned kKeep = 64;
    void Reset() { count_ = 0; next_ = 0; }
    // logId: the row's server log ID; own: authored by this account; deleted: the row
    // now shows the deleted-for-everyone state. True exactly when the auto read is due.
    bool Observe(int64_t logId, bool own, bool deleted) {
        if (logId <= 0 || !own) return false;
        Slot *s = Find(logId);
        if (!deleted) {
            if (!s) { s = &slots_[next_]; next_ = (next_ + 1) % kKeep; if (count_ < kKeep) ++count_; *s = {logId, false}; }
            return false;
        }
        if (!s || s->fired) return false;  // never seen live in this visit, or already sent
        s->fired = true;
        return true;
    }

private:
    struct Slot { int64_t logId = 0; bool fired = false; };
    Slot *Find(int64_t logId) {
        for (unsigned i = 0; i < count_; ++i) if (slots_[i].logId == logId) return &slots_[i];
        return nullptr;
    }
    Slot slots_[kKeep]{};
    unsigned count_ = 0, next_ = 0;
};

class Machine {
public:
    static constexpr unsigned kMaxAttempts = 2;  // one retry, timeout only (EX-MAN2)
    // Earlier dispatched, unanswered operations that a late OK may still complete
    // (EX-MAN2; host-tests thread 12/01: with one slot, a late OK of the first of two
    // timed-out operations was ignored once a third began). Oldest dropped first.
    static constexpr unsigned kKeepPrevious = 8;
    Phase phase() const { return phase_; }
    Reason reason() const { return reason_; }
    bool Busy() const { return phase_ == Phase::Preflight || phase_ == Phase::Sending || phase_ == Phase::AwaitingResponse; }
    int64_t Room() const { return op_.room; }

    // -> Preflight; 0 when another read is in flight (reason 1 for the caller to log).
    uint32_t Begin(bool automatic) {
        if (Busy()) return 0;
        if (op_.id && op_.dispatched && !op_.succeeded) {  // still answerable late
            std::copy_backward(previous_, previous_ + kKeepPrevious - 1, previous_ + kKeepPrevious);
            previous_[0] = op_;
        }
        op_ = {};
        op_.id = ++ids_;
        op_.automatic = automatic;
        phase_ = Phase::Preflight;
        reason_ = Reason::None;
        return op_.id;
    }
    // `account` (EX-RD4): the room screen's account when the target was planned (0 unknown);
    // the accepted read is saved for it, also when the answer comes after the screen is gone.
    bool SetTarget(uint32_t id, int64_t room, int64_t seen, int64_t read, int64_t account = 0) {
        if (phase_ != Phase::Preflight || id != op_.id || room <= 0 || seen < 0 || read <= 0 || seen > read) return false;
        op_.room = room; op_.seen = seen; op_.read = read; op_.account = account > 0 ? account : 0;
        return true;
    }
    // Preflight -> Sending, or AwaitingResponse -> Sending for the single retry.
    uint32_t Send(uint32_t id) {
        if (id != op_.id || op_.room <= 0 || op_.count >= kMaxAttempts) return 0;
        if (phase_ != Phase::Preflight && !(phase_ == Phase::AwaitingResponse && op_.count == 1)) return 0;
        const uint32_t g = ++generations_;
        op_.attempts[op_.count++] = g;
        phase_ = Phase::Sending;
        return g;
    }
    // The relay saw (matched) the request and native returned its ID.
    Reason Dispatched(uint32_t g, bool matched, uint32_t requestId) {
        if (phase_ != Phase::Sending || g != Latest()) return Reason::None;
        if (matched && requestId) { op_.dispatched = true; phase_ = Phase::AwaitingResponse; return Reason::None; }
        Reason why = !matched ? (requestId ? Reason::Unverified : Reason::RequestRejected) : Reason::NotStarted;
        if (op_.count > 1) why = Reason::Timeout;  // the first attempt may still answer
        Fail(op_.id, why);
        return why;
    }
    bool Fail(uint32_t id, Reason why) {
        if (id != op_.id || !Busy() || why == Reason::None) return false;
        phase_ = Phase::Failed; reason_ = why;
        return true;
    }
    enum class Response { Ignore, Succeeded, LateSucceeded, Failed };
    // EX-MAN2: an OK for any dispatched attempt of this or the previous (timed-out)
    // operation is a success, also after Failed(timeout); a rejection fails only the
    // latest pending attempt.
    // Which operation an attempt belongs to (for the glue's baseline write).
    bool Lookup(uint32_t g, int64_t *room, int64_t *seen, int64_t *read, bool *automatic) const {
        const Op *o = Owns(op_, g) ? &op_ : Previous(g);
        if (!o) return false;
        *room = o->room; *seen = o->seen; *read = o->read; *automatic = o->automatic;
        return true;
    }
    // The account the attempt's operation was planned for (EX-RD4), 0 unknown or no such attempt.
    int64_t Account(uint32_t g) const {
        const Op *o = Owns(op_, g) ? &op_ : Previous(g);
        return o ? o->account : 0;
    }
    Response OnResponse(uint32_t g, bool accepted) {
        if (!g) return Response::Ignore;
        if (Owns(op_, g)) {
            if (op_.succeeded) return Response::Ignore;
            if (accepted) {
                const bool late = phase_ == Phase::Failed;
                op_.succeeded = true; phase_ = Phase::Succeeded; reason_ = Reason::None;
                return late ? Response::LateSucceeded : Response::Succeeded;
            }
            if (phase_ == Phase::AwaitingResponse && g == Latest()) {
                phase_ = Phase::Failed; reason_ = Reason::ServerRejected;
                return Response::Failed;
            }
            return Response::Ignore;
        }
        if (Op *o = Previous(g); o && !o->succeeded && accepted) {
            o->succeeded = true;
            return Response::LateSucceeded;
        }
        return Response::Ignore;
    }
    enum class OnTimeout { Ignore, Retry, Failed };
    // Only a user-pressed read retries, once, with the same absolute cursor (EX-MAN2).
    OnTimeout Timeout(uint32_t g, bool retryAllowed) {
        if (phase_ != Phase::AwaitingResponse || g != Latest()) return OnTimeout::Ignore;
        if (retryAllowed && !op_.automatic && op_.count < kMaxAttempts) return OnTimeout::Retry;
        phase_ = Phase::Failed; reason_ = Reason::Timeout;
        return OnTimeout::Failed;
    }

private:
    struct Op {
        uint32_t id = 0, attempts[kMaxAttempts] = {0, 0};
        unsigned count = 0;
        int64_t room = 0, seen = 0, read = 0, account = 0;
        bool automatic = false, dispatched = false, succeeded = false;
    };
    static bool Owns(const Op &o, uint32_t g) {
        for (unsigned i = 0; i < o.count; ++i) if (o.attempts[i] == g) return true;
        return false;
    }
    const Op *Previous(uint32_t g) const {
        for (const Op &o : previous_) if (o.id && Owns(o, g)) return &o;
        return nullptr;
    }
    Op *Previous(uint32_t g) { return const_cast<Op *>(static_cast<const Machine *>(this)->Previous(g)); }
    uint32_t Latest() const { return op_.count ? op_.attempts[op_.count - 1] : 0; }
    Phase phase_ = Phase::Idle;
    Reason reason_ = Reason::None;
    Op op_{}, previous_[kKeepPrevious]{};
    uint32_t ids_ = 0, generations_ = 0;
};

}  // namespace ktcv2::core::manual
