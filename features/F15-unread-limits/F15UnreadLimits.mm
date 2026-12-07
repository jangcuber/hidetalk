// F15 읽지 않음 수 제한 해제 (SPEC F15, EX-UNR1..5, C2, C3, C6, C7, C9).
// Glue only. Six reviewed instruction choices remove the native caps (list, OpenChat
// group and live sums, the model setter; two formatters keep "300+" for exactly 300).
// Chat.unreadCount shows a value >= 300 only when a readonly SQL proof of the full
// interval (read, last] for exactly this state exists (core/unread_policy, EX-UNR1,
// 2026-11-30); otherwise 300 ("300+").
// The proof runs on the app's own connection, on the thread that is stepping one of
// the app's readonly statements on the connection that holds the message table
// (svc.sql_query step observer, owner queue), with the original C functions (EX-UNR4),
// oldest request first. Nothing is written (C9): the proved number is returned by the
// getter only; the room object is refreshed from its store so the list redraws it.
// The bottom tab badge keeps its own 999+ (no site there).
// Length (over the 600-line target): the proof queue, its waiters and the step observer
// share one set of locked state that the host glue tests drive by including this file
// alone; splitting it needs that shared state behind a new internal header first.
#import "KTCV2Runtime.h"
#import "../sql-text/SqlText.h"
#import "../unread-count/UnreadCount.h"
#import "../F17-hide-read/F17Internal.h"
#import "../../runtime/abi/KTCV2SwiftCall.h"
#include <atomic>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>
#include <map>
#include <set>
#include <tuple>
#import <CoreData/CoreData.h>
#include "../../core/unread_policy.hpp"

// F34 may be left out: reached through runtime/links.hpp (absent = nullptr, as before).
#include "../../runtime/links.hpp"
static inline int64_t (*F34KnownAccountFn())(void) { return ktcv2::links::Get<int64_t (*)(void)>(ktcv2::links::kF34KnownAccount); }
static inline int64_t (*F34TopRoomFn())(void) { return ktcv2::links::Get<int64_t (*)(void)>(ktcv2::links::kF34TopRoomMyUserID); }

namespace {
using namespace ktcv2;
namespace un = ktcv2::core::unread;
using CountFn = int64_t (*)(id, SEL);

// Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):

// ktcv2-hooks: unread_list_plus_branch, unread_group_cap_select, unread_live_cap_compare, unread_model_cap_select, unread_chat_format_plus_branch, unread_talk_chat_format_plus_branch
const uint16_t kPatches[] = {
    gen::kSite_unread_list_plus_branch,
    gen::kSite_unread_group_cap_select,
    gen::kSite_unread_live_cap_compare,
    gen::kSite_unread_model_cap_select,
    gen::kSite_unread_chat_format_plus_branch,
    gen::kSite_unread_talk_chat_format_plus_branch,
};
CountFn idImp = nullptr, readImp = nullptr, lastImp = nullptr;
SEL idSel = nullptr, readSel = nullptr, lastSel = nullptr;
Class openChatClass = Nil;
std::atomic<bool> active{false};
std::atomic<bool> uncapped{false};  // every cap patch succeeded (Codex round 3 #12)
std::atomic<int64_t> account{0};  // memory only (C7)

std::mutex lock;  // caches + pending
// Client 0: F15's uncap proof (floor 300). Client 1: F18 OFF keep-badge recount
// (EX-BADGE1, floor 1). Separate caches: one room may have both states at once.
un::ProofCache caches[2];
// bgOnly: hit the main-thread row cap, so only a background step may take it again;
// notBefore: an operational failure (busy, locked, cap) waits until then (Codex e #6:
// the request used to be dropped and was not retried without another getter).
struct Request { int client; un::State state; bool bgOnly = false; CFAbsoluteTime notBefore = 0; };
std::vector<Request> pending;
std::atomic<unsigned> pendingCount{0};
std::atomic<unsigned> proofLogs{0};
constexpr size_t kMaxPending = 8;  // rooms (full audit X1-01: legacy admits 8 rooms, not 8 requests)

// X1-01: the queue is bounded by rooms. F15 (display) and F18 (keep) requests for the same
// room count once, and a room already queued always takes its other client's request.
bool RoomQueued(bool open, int64_t room) {  // lock held
    for (const Request &p : pending)
        if (p.state.open == open && p.state.room == room) return true;
    return false;
}
bool QueueFull(bool open, int64_t room) {  // lock held
    if (RoomQueued(open, room)) return pending.size() >= 2 * kMaxPending;
    size_t rooms = 0;
    for (size_t i = 0; i < pending.size(); ++i) {
        bool seen = false;
        for (size_t j = 0; j < i && !seen; ++j)
            seen = pending[j].state.open == pending[i].state.open && pending[j].state.room == pending[i].state.room;
        rooms += !seen;
    }
    return rooms >= kMaxPending;
}

const char *kNormalSQL = "SELECT serverLogId,prevId,scope,status,type,userId FROM main.Message WHERE chatId=? AND "
                         "serverLogId>? AND serverLogId<=? ORDER BY serverLogId ASC LIMIT 200001";
const char *kOpenSQL = "SELECT serverLogId,prevId,scope,status,type,userId FROM main.OpenChatMessage WHERE chatId=? AND "
                       "serverLogId>? AND serverLogId<=? ORDER BY serverLogId ASC LIMIT 200001";

std::atomic<bool> profileCall{false};  // the account getter armed (SPEC C10, 2026-12-01)
std::atomic<uint16_t> profileSite{0};   // which one: set before profileCall

// The account getter (SPEC C10, EX-UNR2). KakaoTalk 26.10.x: MyProfileIDCache.userID
// (`optional_sites`). 26.9.2 has no MyProfileIDCache; the same cache is read by
// MyProfileDataService.cachedCurrentUserID (feature.json variant "data-service-cache",
// abi unread.call.my_profile_cached_user_id), same convention swift_call_static_optional_int64.
constexpr uint16_t kDataServiceCache[] = {
    gen::kSite_unread_profile_id_cached_user_id_getter, gen::kSite_unread_profile_id_cached_body,
    gen::kSite_unread_profile_id_cached_once, gen::kSite_unread_profile_id_cached_once_init,
    gen::kSite_unread_profile_id_cached_load_self, gen::kSite_unread_profile_id_cached_read,
    gen::kSite_unread_profile_id_cached_queue_sync, gen::kSite_unread_profile_id_cached_store_result,
    gen::kSite_unread_profile_id_cached_stub_sync, gen::kSite_unread_profile_id_cached_stub_once,
    gen::kSite_unread_profile_id_cached_stub_retain_x20, gen::kSite_unread_profile_id_cached_stub_release_x20};

// Arms the getter this table has; *dataService tells which. Neither (or a variant row that
// does not verify) leaves the room-table account path; the reason goes to the install log.
InstallOutcome ArmProfile(bool *dataService) {
    *dataService = false;
    const InstallOutcome cache = abi::ArmSwiftCall(gen::kSite_unread_profile_id_user_id_getter);
    if (cache.ok) {
        profileSite.store(gen::kSite_unread_profile_id_user_id_getter, std::memory_order_relaxed);
        return cache;
    }
    const char *why = nullptr;
    switch (CheckVariant(kDataServiceCache, sizeof(kDataServiceCache) / sizeof(kDataServiceCache[0]), &why)) {
    case VariantState::Absent: return cache;  // this table has neither getter
    case VariantState::Bad: return {false, why ? why : "profile_variant"};
    case VariantState::Ready: break;
    }
    const InstallOutcome data = abi::ArmSwiftCall(gen::kSite_unread_profile_id_cached_user_id_getter);
    if (data.ok) {
        profileSite.store(gen::kSite_unread_profile_id_cached_user_id_getter, std::memory_order_relaxed);
        *dataService = true;
    }
    return data;
}

// EX-UNR2 account. First the app's own account getter (MyProfileIDCache.userID, on 26.9.2
// MyProfileDataService.cachedCurrentUserID; verified static getter,
// C10 call bridge): known on a cold launch with only the chat list on screen, re-read at
// most every 30 s on the main thread so an account change replaces it. Then, as before,
// the account of any room screen that appeared (verified table getter, never hooked).
int64_t Account() {
    if (profileCall.load(std::memory_order_acquire) && NSThread.isMainThread) {
        static CFAbsoluteTime lastCall = 0;
        const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (account.load(std::memory_order_relaxed) <= 0 ? now - lastCall >= 1.0 : now - lastCall >= 30.0) {
            lastCall = now;
            int64_t v = 0;
            // A nil (or non-positive) answer from an armed getter invalidates the old
            // account: no identity rather than a stale one (Codex round 3 N4).
            const bool got = abi::SwiftCallStaticOptionalInt64(profileSite.load(std::memory_order_relaxed), &v) && v > 0;
            account.store(got ? v : 0, std::memory_order_relaxed);
        }
        if (const int64_t known = account.load(std::memory_order_relaxed); known > 0) return known;
    }
    // With the getter armed it is the only source (Codex round 4 D10): its nil means no
    // account, which no room-table observation (possibly older) may refill, and a
    // background caller never writes the account.
    if (profileCall.load(std::memory_order_acquire)) return account.load(std::memory_order_relaxed);
    // Every room screen that appears reports its account (F34 appear, B6): a later
    // account change replaces the old one; proofs are keyed by account in their state.
    // Getter not armed: the last room screen's account, which F34 clears when its own
    // observation fails (D10); read on the main thread only.
    if (const auto knownFn = F34KnownAccountFn(); knownFn && NSThread.isMainThread) account.store(knownFn(), std::memory_order_relaxed);
    const int64_t known = account.load(std::memory_order_relaxed);
    const auto top = F34TopRoomFn();
    if (known > 0 || !NSThread.isMainThread || !top) return known;
    static CFAbsoluteTime lastTry = 0;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastTry < 1.0) return 0;
    lastTry = now;
    const int64_t v = top();
    if (v > 0) account.store(v, std::memory_order_relaxed);
    return v > 0 ? v : 0;
}

// One scan per room at a time; an operational failure (prepare, bind, step error)
// is not a proof result: it is retried after kRetrySeconds, never cached (B5).
using ScanKey = std::tuple<int, bool, int64_t>;  // client, open, room
std::set<ScanKey> scanning;
std::map<ScanKey, CFAbsoluteTime> backoff;  // key -> no new insertion before this time
constexpr CFAbsoluteTime kRetrySeconds = 10;
constexpr CFAbsoluteTime kGapRetrySeconds = 30;  // EX-UNR12: a dropped gap failure (codes 7/9)
bool BackedOff(const ScanKey &key, CFAbsoluteTime now) {  // lock held
    auto b = backoff.find(key);
    return b != backoff.end() && now < b->second;
}

// A newer state asked for while its room is being scanned waits here and is queued
// when that scan ends (Codex round 3 N6: it was dropped until another getter call).
std::map<ScanKey, Request> successors;
// DB fuzz blocked scenario: defined pre-home failures per room and state (lock).
struct PreHomeTry { un::State state; int count = 0; };
std::map<ScanKey, PreHomeTry> preHomeTries;  // EX-UNR12: gap failures (7/9) with or without a home

// EX-UNR10 (12/04 large-rooms M1): per-room pacing of new-state scans. A paced request waits
// here, outside the queue (it holds no room slot), and a later step moves it in once due.
un::ScanPacer pacer;
std::map<ScanKey, Request> deferred;
constexpr size_t kMaxDeferred = 32;
void CountPending() {  // lock held
    pendingCount.store(unsigned(pending.size() + deferred.size()), std::memory_order_release);
}
// lock held: the client's request for this room is queued or paced (a newer request).
bool HasRequest(int client, bool open, int64_t room) {
    for (const Request &p : pending)
        if (p.client == client && p.state.open == open && p.state.room == room) return true;
    return deferred.count({client, open, room}) != 0;
}
// lock held: a scan of the room will still land for that client (a request, a successor
// and, with `scan`, a running scan).
bool Waits(int client, bool open, int64_t room, bool scan) {
    const ScanKey key{client, open, room};
    return HasRequest(client, open, room) || successors.count(key) || (scan && scanning.count(key));
}
// lock held: places a request whose scan ended (a successor): paced, queued, or not at all.
bool Place(const ScanKey &key, Request r, CFAbsoluteTime now) {
    const double due = pacer.NotBefore(r.state.open, r.state.room);
    r.bgOnly = r.bgOnly || pacer.Big(r.state.open, r.state.room);
    if (due > now && deferred.size() < kMaxDeferred) {
        r.notBefore = due;
        deferred[key] = r;
    } else if (!QueueFull(r.state.open, r.state.room)) {
        pending.push_back(r);
    } else {
        return false;
    }
    CountPending();
    return true;
}
void Promote(CFAbsoluteTime now) {  // lock held
    for (auto it = deferred.begin(); it != deferred.end();) {
        if (it->second.notBefore > now || QueueFull(it->second.state.open, it->second.state.room)) { ++it; continue; }
        pending.push_back(it->second);
        it = deferred.erase(it);
    }
    CountPending();
}

// X1-01 (re-check 15): F15 (floor 300, no cursor) and F18 (floor 1, its local cursor and
// F17 revision) ask about the same interval with different states. One scan answers both
// when the interval and account match and the scan's floor is not above the companion's
// (a count below the scan's floor is not counted further).
bool SharesScan(const un::State &scan, const un::State &other) {
    return scan.open == other.open && scan.room == other.room && scan.read == other.read && scan.last == other.last &&
           scan.native == other.native && scan.account == other.account && scan.floor <= other.floor;
}

// true: a scan of `s` will run (queued, or the successor of a running scan).
bool Enqueue(int client, const un::State &s) {  // lock held
    const ScanKey key{client, s.open, s.room};
    if (scanning.count(key)) {
        if (successors.size() < 32 || successors.count(key)) { successors[key] = Request{client, s}; return true; }
        return false;
    }
    // A queued request always takes the newest state, backoff or not (Codex round 4 D06);
    // backoff only delays a new insertion.
    for (Request &p : pending)
        if (p.client == client && p.state.open == s.open && p.state.room == s.room) { p.state = s; return true; }  // newest state
    if (auto d = deferred.find(key); d != deferred.end()) { d->second.state = s; return true; }
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (BackedOff(key, now)) return false;
    // EX-UNR10: a room whose last scan was long waits out its gap (deferred) and runs off the main thread.
    if (const double due = pacer.NotBefore(s.open, s.room); due > now) {
        if (deferred.size() >= kMaxDeferred) return false;
        deferred[key] = Request{client, s, true, due};
        CountPending();
        return true;
    }
    if (QueueFull(s.open, s.room)) return false;
    pending.push_back(Request{client, s, pacer.Big(s.open, s.room)});
    CountPending();
    return true;
}
std::atomic<bool> observing{false};  // the proof observer is registered (F15 installed)

// The room objects whose capped count is waiting for a proof (main thread only): when a
// proof lands the object is refreshed from its store (no write, C9) so the list draws
// the proved number right away instead of at some later redraw.
NSMapTable<NSNumber *, NSManagedObject *> *Waiting() {
    static NSMapTable *t = [NSMapTable strongToWeakObjectsMapTable];
    return t;
}

// F18 OFF (EX-BADGE1, Codex M4 round 3 N2): the room object whose keep recount is
// pending (main thread only, weak), and F18's completion. A landed recount is handed
// to F18 with that object; refreshing it alone does not redraw an unchanged list
// (device 2026-12-01: the badge stayed 0 after the visit, no getter ran again).
// Codex e #7: the waiter is the object's permanent ID and its own context (weak),
// registered from any queue; the landed object is fetched on that context's queue.
std::mutex keepWaitLock;
NSMutableDictionary<NSNumber *, NSManagedObjectID *> *KeepWaitingIDs() {  // keepWaitLock
    static NSMutableDictionary *d = [NSMutableDictionary dictionary];
    return d;
}
NSMapTable<NSNumber *, NSManagedObjectContext *> *KeepWaitingContexts() {  // keepWaitLock
    static NSMapTable *t = [NSMapTable strongToWeakObjectsMapTable];
    return t;
}
// Codex round 4 D04: when each waiter was registered (keepWaitLock). A waiter is
// registered before its request is accepted (so a completion can never beat it), is
// removed on every terminal path, and expires after kWaitSeconds; replacing the
// waiter of a room already waiting is always allowed.
std::map<int64_t, CFAbsoluteTime> keepWaitSince;
// Re-check D04: the request state each waiter was registered for (keepWaitLock); a
// terminal outcome of another (older) state never removes it.
std::map<int64_t, un::State> keepWaitState;
constexpr CFAbsoluteTime kWaitSeconds = 120;
void KeepWaitLog(const char *why) {  // codes only (C7, D16)
    static std::atomic<unsigned> n{0};
    if (n.fetch_add(1, std::memory_order_relaxed) < 16) Log({{"f", "F18"}, {"ev", "keep_wait"}, {"ok", false}, {"reason", why}});
}
// nullptr when registered, else the reason code.
const char *KeepWait(id chat, const un::State &state) {
    const bool open = state.open;
    const int64_t room = state.room;
    NSManagedObject *object = [chat isKindOfClass:NSManagedObject.class] ? chat : nil;
    NSManagedObjectID *objectId = object.objectID;
    NSManagedObjectContext *context = object.managedObjectContext;
    if (!objectId || objectId.isTemporaryID || !context) return "wait_no_id";
    std::lock_guard<std::mutex> g(keepWaitLock);
    const int64_t k = open ? -room : room;
    NSNumber *key = @(k);
    if (!KeepWaitingIDs()[key] && KeepWaitingIDs().count >= 64) {
        const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        for (auto it = keepWaitSince.begin(); it != keepWaitSince.end();) {
            NSNumber *old = @(it->first);
            if (now - it->second >= kWaitSeconds || ![KeepWaitingContexts() objectForKey:old]) {  // expired, or context gone
                [KeepWaitingIDs() removeObjectForKey:old];
                [KeepWaitingContexts() removeObjectForKey:old];
                keepWaitState.erase(it->first);
                it = keepWaitSince.erase(it);
            } else {
                ++it;
            }
        }
        if (KeepWaitingIDs().count >= 64) return "wait_full";
    }
    KeepWaitingIDs()[key] = objectId;
    [KeepWaitingContexts() setObject:context forKey:key];
    keepWaitSince[k] = CFAbsoluteTimeGetCurrent();
    keepWaitState[k] = state;
    return nullptr;
}
// Removes the room's waiter only when it was registered for exactly `state`.
void KeepUnwait(const un::State &state) {
    std::lock_guard<std::mutex> g(keepWaitLock);
    const int64_t k = state.open ? -state.room : state.room;
    auto w = keepWaitState.find(k);
    if (w == keepWaitState.end() || !(w->second == state)) return;  // a newer request's waiter
    [KeepWaitingIDs() removeObjectForKey:@(k)];
    [KeepWaitingContexts() removeObjectForKey:@(k)];
    keepWaitSince.erase(k);
    keepWaitState.erase(w);
}
std::atomic<void (*)(id)> keepLanded{nullptr};
std::map<int64_t, const char *> waitRefusals;  // keepWaitLock; D16: the last KeepWait refusal per room

void KeepLanded(const un::State &state) {
    const bool open = state.open;
    const int64_t room = state.room;
    NSManagedObjectID *objectId = nil;
    NSManagedObjectContext *context = nil;
    {
        std::lock_guard<std::mutex> g(keepWaitLock);
        // Re-check 2 (D04): only the waiter registered for this request's state; a newer
        // request's waiter stays for its own result.
        auto w = keepWaitState.find(open ? -room : room);
        if (w == keepWaitState.end() || !(w->second == state)) return;
        NSNumber *key = @(open ? -room : room);
        objectId = KeepWaitingIDs()[key];
        context = [KeepWaitingContexts() objectForKey:key];
        [KeepWaitingIDs() removeObjectForKey:key];
        [KeepWaitingContexts() removeObjectForKey:key];
        keepWaitSince.erase(open ? -room : room);
        keepWaitState.erase(open ? -room : room);
    }
    void (*landed)(id) = keepLanded.load(std::memory_order_acquire);
    if (!objectId || !context || !landed) return;
    [context performBlock:^{
        NSManagedObject *object = [context existingObjectWithID:objectId error:nil];
        if (object && !object.isDeleted) landed(object);
    }];
}

void RefreshRoom(bool open, int64_t room) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSNumber *key = @(open ? -room : room);
        NSManagedObject *chat = [Waiting() objectForKey:key];
        [Waiting() removeObjectForKey:key];
        NSManagedObjectContext *context = chat.managedObjectContext;
        if (!chat || !context || chat.isDeleted) return;
        [context performBlock:^{
            if (!chat.isDeleted && chat.managedObjectContext == context) [context refreshObject:chat mergeChanges:YES];
        }];
    });
}

// Full audit item 4 with 12/04 toggles-combos 3 (EX-UNR13): F15 counts from the local read
// only when F18 actually installed in its clear mode (not when its switch is merely ON).
// F18 installs after F15, so its state is read at getter time.
bool ClearInstalled() {
    static const auto fn = links::Get<bool (*)(void)>(links::kF18ClearInstalled);
    return fn && fn();
}

// The value Chat.unreadCount returns (svc.unread_count display function).
int64_t UnreadCount(id self, int64_t native) {
    if (!active.load(std::memory_order_acquire) || native < un::kStoredCap) return native;
    un::State s;
    s.native = native;
    s.open = openChatClass && [self isKindOfClass:openChatClass];
    s.room = idImp(self, idSel);
    const int64_t local = readImp(self, readSel);
    // While F17 hides reads the server still counts from the saved cursor; with F18 ON the
    // local read is the start when it is ahead (legacy parity, full audit item 4).
    s.read = f17::Active() ? core::read::UncapCursor(f17::LoadFor(s.room, f17::KnownAccount(), local), local, ClearInstalled()) : local;  // EX-RD4, EX-UNR13
    s.last = lastImp(self, lastSel);
    s.account = s.open ? 0 : Account();  // EX-UNR2: open chats keep own rows
    int64_t proved = 0;
    bool ask = false;
    {
        std::lock_guard<std::mutex> g(lock);
        proved = caches[0].Get(s);  // > 0 proved, -1 failed for this exact state (not rescanned)
        // EX-UNR11: only a request the queue took becomes the wanted state.
        if (!proved && un::NeedsProof(s) && Enqueue(0, s)) {
            caches[0].Want(s);
            ask = true;
        }
    }
    if (ask && NSThread.isMainThread && [self isKindOfClass:NSManagedObject.class] && Waiting().count < 64)
        [Waiting() setObject:self forKey:@(s.open ? -s.room : s.room)];
    return un::DisplayedUnread(native, proved > 0 ? proved : 0);
}

// rowCap: a main-thread keep recount stops after this many rows and is retried later
// off the main thread (-2, operational, never cached); 0 = no cap.
int64_t Prove(const sqltext::Query &q, void *db, const un::State &s, int *code, int64_t *rows, int64_t rowCap = 0) {
    void *st = nullptr;
    if (q.prepare(db, s.open ? kOpenSQL : kNormalSQL, -1, &st, nullptr) != 0 || !st) {
        if (st) q.finalize(st);
        return -2;
    }
    int64_t out = -2;  // bind failure: operational
    if (q.readOnly(st) && q.bindInt64(st, 1, s.room) == 0 && q.bindInt64(st, 2, s.read) == 0 &&
        q.bindInt64(st, 3, s.last) == 0) {
        un::Proof proof(s);
        int rc = 0;
        out = -2;
        while ((rc = q.step(st)) == 100 /* SQLITE_ROW */) {
            // D08: stop only on a row beyond the cap (exactly rowCap rows still reach DONE).
            if (un::RowCapStops(proof.Rows(), rowCap)) { rc = -11; break; }  // too long for the main thread
            bool ints = true;
            for (int c = 0; c < 6; ++c) ints = ints && q.type(st, c) == 1 /* SQLITE_INTEGER */;
            if (!proof.Add({q.int64(st, 0), q.int64(st, 1), q.int64(st, 2), q.int64(st, 3), q.int64(st, 4),
                            q.int64(st, 5), ints})) break;
        }
        // A stop because the interval is incomplete is a proof result (-1); a database
        // error before the end, or the main-thread row cap, is operational (-2, retried).
        if (rc != -11 && (proof.Failed() || rc == 101 /* SQLITE_DONE */)) out = proof.Finish(rc == 101 || proof.Failed());
        *code = rc == -11 ? 11 : proof.Code(rc == 101 || proof.Failed());
        *rows = proof.Rows();
        // Diagnosis (numbers only, C7): rows deleted for everyone that the count skipped and
        // the row types seen (bit t = type t, bit 62 = any deleted type).
        static std::atomic<unsigned> typeLogs{0};
        if (proof.DeletedMainRows() > 0 && typeLogs.fetch_add(1, std::memory_order_relaxed) < 8) {
            char types[24];
            snprintf(types, sizeof types, "%llx", (unsigned long long)proof.Types());
            Log({{"f", "F15"}, {"ev", "proof_deleted"}, {"count", int(proof.DeletedMainRows())}, {"reason", types}});
        }
    }
    q.finalize(st);
    return out;
}

// Which message tables a connection holds (1 yes, 0 no, absent unknown), learned once per
// connection by preparing (never stepping) a readonly probe. A proof may start from any
// readonly app statement on the connection's own thread (the owner queue), not only from
// one that reads a message table: the chat list alone never reads messages, so a closed
// room would otherwise wait for an unrelated room to be opened (device 2026-12-01).
// Codex round 3 #13: only a definite answer is kept (prepared: present; SQLITE_ERROR,
// i.e. no such table: absent). A busy/locked/other failure is asked again later. The
// probe runs outside the proof lock so a blocked prepare never stalls a getter.
// Residual: a closed connection's address reused by a new one inherits its answer
// until the map is cleared (32 entries); the proof itself still reads that connection.
std::mutex tablesLock;
std::map<std::pair<void *, bool>, bool> tables;  // (db, open) -> present; tablesLock
// The connection that proved a room of that kind (Codex round 3 N3): once known, only it
// serves that kind, so another store with the same schema can neither answer nor
// cache a failure. Before that, an interval with no rows at all is not a result.
std::atomic<void *> home[2] = {nullptr, nullptr};
// The database file of each home connection (tablesLock): another connection to the
// same file serves that kind too (device 2026-12-01: after a room visit the app read
// only on another connection to the same store, so F18's keep recount never ran).
std::string homeFile[2];
std::string FileOf(const sqltext::Query &q, void *db) {
    const char *f = q.filename ? q.filename(db, "main") : nullptr;
    return f && *f ? std::string(f) : std::string();  // empty: in-memory or temporary, never matched
}
// Codex e #1/#8: the home is identified by its database file when it has one (a
// recycled connection address or a store swapped under the same pointer is not the
// home); by the connection itself only when the file is unknown (in-memory/temporary).
// The proof SQL names main.Message / main.OpenChatMessage, so a temp table or an
// attached database cannot shadow the store on a same-file connection.
bool HomeOk(const sqltext::Query &q, void *db, int k) {
    void *h = home[k].load(std::memory_order_acquire);
    if (!h) return true;
    const std::string mine = FileOf(q, db);
    std::lock_guard<std::mutex> g(tablesLock);
    if (!homeFile[k].empty()) return mine == homeFile[k];
    return h == db;
}

bool HasTable(const sqltext::Query &q, void *db, bool open) {
    const auto key = std::make_pair(db, open);
    {
        std::lock_guard<std::mutex> g(tablesLock);
        if (auto it = tables.find(key); it != tables.end()) return it->second;
    }
    void *st = nullptr;
    const int rc = q.prepare(db, open ? "SELECT 1 FROM main.OpenChatMessage LIMIT 0" : "SELECT 1 FROM main.Message LIMIT 0", -1,
                             &st, nullptr);
    const bool ok = rc == 0 && st && q.readOnly(st);
    if (st) q.finalize(st);
    if (rc != 0 && rc != 1 /* SQLITE_ERROR: no such table */) return false;  // not cached
    std::lock_guard<std::mutex> g(tablesLock);
    if (tables.size() > 32) tables.clear();
    tables[key] = ok;
    return ok;
}

constexpr int kProofsPerStep = 4;  // a few scans per app step, oldest request first

// F18's keep recount may also run on a main-thread readonly step, one per step and only
// for a short interval (device 2026-12-01: after a room visit the app read on the main
// thread only, so the keep recount stayed queued and the badge was never kept; legacy
// recounts on its own queue). F15's display proofs stay off the main thread.
constexpr int64_t kMainKeepRows = 2000;  // rows a main-thread keep recount may read (a few ms)
bool MainOk(const Request &r) { return r.client == 1 && !r.bgOnly; }
// Diagnosis (codes only): what a pending F18 keep request met at an app step.
void KeepStepLog(bool onMain, const char *what) {
    static std::atomic<unsigned> n{0};
    if (n.fetch_add(1, std::memory_order_relaxed) < 24)
        Log({{"f", "F18"}, {"ev", "keep_step"}, {"state", onMain ? 1 : 2}, {"reason", what}});
}

void Observe(void *stmt) {
    if (pendingCount.load(std::memory_order_acquire) == 0) return;
    const bool onMain = [NSThread isMainThread];
    {
        std::lock_guard<std::mutex> g(lock);
        if (!deferred.empty()) Promote(CFAbsoluteTimeGetCurrent());  // EX-UNR10: paced requests now due
        bool any = !onMain && !pending.empty();
        for (const Request &p : pending) any = any || MainOk(p);
        if (!any) return;
    }
    const sqltext::Query *q = sqltext::QueryApi();
    if (!q || !stmt || !q->readOnly(stmt)) return;
    void *db = q->db(stmt);
    if (!db) return;
    // Codex round 3 #6: inside a write transaction our SELECT would see rows that may
    // still roll back; prove only from committed state (SQLITE_TXN_WRITE = 2).
    if (!q->txnState) return;  // optional site unverified: no proof can be judged committed (D10)
    const int txn = q->txnState(db, nullptr);
    if (txn == 2) return;
    // Which message tables this connection holds, asked outside the proof lock (#13).
    bool want[2] = {false, false};
    {
        std::lock_guard<std::mutex> g(lock);
        for (const Request &p : pending) want[p.state.open ? 1 : 0] = true;
    }
    const auto homeOk = [q, db](int k) { return HomeOk(*q, db, k); };
    const bool has[2] = {want[0] && homeOk(0) && HasTable(*q, db, false), want[1] && homeOk(1) && HasTable(*q, db, true)};
    {
        bool keepNormal = false;
        {
            std::lock_guard<std::mutex> g(lock);
            for (const Request &p : pending) keepNormal = keepNormal || (p.client == 1 && !p.state.open);
        }
        if (keepNormal && !has[0]) KeepStepLog(onMain, !homeOk(0) ? "home" : "table");
    }
    if (!has[0] && !has[1]) return;
    for (int n = 0; n < (onMain ? 1 : kProofsPerStep); ++n) {
        Request r, companion;
        bool hasCompanion = false;
        {
            std::lock_guard<std::mutex> g(lock);
            auto it = pending.begin();  // request order: the rooms the list asked for first
            const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            // X1-01: a room the other client is scanning waits for that scan (one scan per room).
            auto roomScanning = [](const Request &p) {
                return scanning.count({0, p.state.open, p.state.room}) || scanning.count({1, p.state.open, p.state.room});
            };
            while (it != pending.end() && (!has[it->state.open ? 1 : 0] || (onMain && !MainOk(*it)) || it->notBefore > now ||
                                           roomScanning(*it)))
                ++it;
            if (it == pending.end()) return;
            r = *it;
            pending.erase(it);
            // X1-01: the other client's request for the same room and state shares this scan.
            hasCompanion = false;
            for (auto c = pending.begin(); c != pending.end(); ++c) {
                if (c->client == r.client || c->notBefore > now) continue;
                // The lower floor scans (F18's floor 1 also answers F15's 300), if it may run here.
                const bool swap = SharesScan(c->state, r.state) && c->state.floor < r.state.floor && !(onMain && !MainOk(*c));
                if (swap || (SharesScan(r.state, c->state) && !(onMain && !MainOk(*c)))) {
                    companion = *c;
                    if (swap) std::swap(r, companion);
                    hasCompanion = true;
                    pending.erase(c);
                    break;
                }
            }
            CountPending();
            scanning.insert({r.client, r.state.open, r.state.room});
            if (hasCompanion) scanning.insert({companion.client, r.state.open, r.state.room});
        }
        const un::State &s = r.state;
        int code = 0;
        int64_t rows = 0;
        if (r.client == 1) KeepStepLog(onMain, "run");
        int64_t count = Prove(*q, db, s, &code, &rows, onMain ? kMainKeepRows : 0);
        const int kind = s.open ? 1 : 0;
        bool dropPreHome = false;
        if (count > 0) {
            void *expected = nullptr;
            if (home[kind].compare_exchange_strong(expected, db, std::memory_order_acq_rel)) {
                const std::string file = FileOf(*q, db);
                std::lock_guard<std::mutex> g(tablesLock);
                homeFile[kind] = file;
            } else if (!HomeOk(*q, db, kind)) {
                count = -2;  // e #1: another connection became home first and this is not its store
            }
        } else if (count == -1) {
            // D01: judged against the home as it is at completion (a losing scan's late -1
            // is not cached); e #1/#2 retries, except D07's definite code 10.
            const bool homeSet = home[kind].load(std::memory_order_acquire) != nullptr;
            int tries = 0;
            if (un::GapCode(code)) {  // EX-UNR12: with or without a home
                std::lock_guard<std::mutex> g(lock);
                PreHomeTry &t = preHomeTries[{r.client, s.open, s.room}];
                if (!(t.state == s)) t = PreHomeTry{s, 0};
                tries = ++t.count;
                if (preHomeTries.size() > 256) preHomeTries.clear();
            }
            count = un::SettleFailure(count, code, homeSet, homeSet && HomeOk(*q, db, kind), txn, tries);  // tries includes this scan
            if (count == -3) { dropPreHome = true; count = -2; }  // not cached; not requeued below
        }
        const ScanKey key{r.client, s.open, s.room};
        bool stored = false, dropped = false, hasDroppedSuccessor = false, companionStored = false, companionDropped = false;
        un::State droppedSuccessor;
        if (dropPreHome) dropped = r.client == 1;
        {
            std::lock_guard<std::mutex> g(lock);
            const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            pacer.Note(s.open, s.room, now, rows);  // EX-UNR10: before the successor is placed
            scanning.erase(key);
            if (auto next = successors.find(key); next != successors.end()) {  // N6
                Request again = next->second;
                // the scan's retry knowledge carries over (D06): a capped main-thread scan
                // stays background-only for the successor too
                again.bgOnly = again.bgOnly || (count == -2 && code == 11) || r.bgOnly;
                successors.erase(next);
                if (!Place(key, again, now) && again.client == 1) {
                    dropped = true;  // D04: no scan will land for that waiter
                    droppedSuccessor = again.state;  // fuzz r2 DBF-5: its waiter is the successor's
                    hasDroppedSuccessor = true;
                }
            }
            if (count == -2) {
                backoff[key] = now + (dropPreHome ? kGapRetrySeconds : kRetrySeconds);
                // e #6: keep the request (unless a newer state already replaced it): a capped
                // main-thread scan goes to a background step, a busy/locked one retries soon
                // (a gap retry, EX-UNR12, not sooner than the room's pacing gap).
                const bool newer = HasRequest(r.client, s.open, s.room);
                if (!newer && !QueueFull(s.open, s.room) && !dropPreHome) {
                    Request again = r;
                    again.bgOnly = again.bgOnly || code == 11;
                    again.notBefore = std::max(now + (code == 11 ? 0 : 2), un::GapCode(code) ? pacer.NotBefore(s.open, s.room) : 0.0);
                    pending.push_back(again);
                    CountPending();
                } else if (!newer && r.client == 1 && !successors.count(key)) {
                    dropped = true;
                }
            }
            else { backoff.erase(key); stored = caches[r.client].Put(s, count > 0 ? count : -1); }  // only the wanted state (EX-UNR3)
            if (backoff.size() > 256) backoff.clear();
            if (hasCompanion) {
                // X1-01: a settled result serves the companion too; otherwise it goes back to
                // the queue as it was (its own retry, backoff and waiter rules then apply).
                const ScanKey companionKey{companion.client, s.open, s.room};
                scanning.erase(companionKey);
                if (auto next = successors.find(companionKey); next != successors.end()) {  // N6 for the companion
                    Request again = next->second;
                    successors.erase(next);
                    Place(companionKey, again, now);
                }
                const un::State &cs = companion.state;
                const bool newer = HasRequest(companion.client, cs.open, cs.room);  // a newer request of the companion's client
                if (count != -2) {
                    // Its own value: below its floor is not a result (as the scan's -1).
                    companionStored = caches[companion.client].Put(cs, count >= cs.floor ? count : -1);
                } else if (!newer && !dropPreHome && !QueueFull(cs.open, cs.room)) {
                    // Re-check 15: requeued with the same rules as the scan's own request
                    // (re-check 16: only while the room bound allows it).
                    Request again = companion;
                    again.bgOnly = again.bgOnly || code == 11;
                    again.notBefore = now + (code == 11 ? 0 : 2);
                    pending.insert(pending.begin(), again);
                    CountPending();
                } else if (!newer && companion.client == 1) {
                    companionDropped = true;  // pre-home drop or full queue: no scan will land for its waiter
                }
            }
        }
        if (hasCompanion && (companionStored || companionDropped)) {
            const un::State &cs = companion.state;
            if (companionStored && count >= cs.floor) {
                if (companion.client == 1) KeepLanded(cs);
                else RefreshRoom(cs.open, cs.room);
            } else if (companion.client == 1) {
                bool waiting = false;
                {
                    std::lock_guard<std::mutex> g(lock);
                    // Re-check 15: a successor another worker already moved to scanning still waits.
                    waiting = Waits(1, cs.open, cs.room, true);
                }
                if (!waiting) KeepUnwait(cs);
            }
        }
        // Both clients: the waiting room object is refreshed so its getter runs again
        // (F15 draws the number; F18 OFF re-checks and keeps the badge, Codex round 3 #11).
        if (stored && count > 0) {
            if (r.client == 1) KeepLanded(s);  // F18: write now (N2)
            else RefreshRoom(s.open, s.room);
        } else if (r.client == 1 && (dropped || (stored && count < 0))) {
            // D04: a terminal outcome for this request (settled failure, or no retry
            // possible): its waiter goes, so it cannot hold one of the 64 slots.
            bool waiting = false;
            {
                std::lock_guard<std::mutex> g(lock);
                waiting = Waits(1, s.open, s.room, true);  // re-check 15
            }
            if (!waiting) KeepUnwait(s);
            if (hasDroppedSuccessor) KeepUnwait(droppedSuccessor);  // DBF-5: the newer request's waiter
            if (dropped) KeepWaitLog("dropped");
        }
        // Codes and counts only (C7; Codex round 3 #17): state 0/1 room kind, status the
        // Proof::Code (-2 operational), count the rows read.
        if (proofLogs.fetch_add(1, std::memory_order_relaxed) < 24)
            Log({{"f", r.client ? "F18" : "F15"}, {"ev", "proof"}, {"ok", count > 0}, {"state", s.open ? 1 : 0},
                 {"status", count == -2 && code != 11 ? -2 : code}, {"count", int(rows < 1000000 ? rows : 1000000)}});
        if (pendingCount.load(std::memory_order_acquire) == 0) return;
    }
}

}  // namespace

namespace ktcv2 { namespace f15 {
// F18 OFF keep-badge recount (EX-BADGE1): the readonly count of (server, last] for
// this room state, through the same proof route. > 0 counted, -1 failed for this
// exact state, 0 not yet (a request is queued). 0 when the proof route is absent.
// F18's own account source (Codex M4 round 3 N5): the account of the room screens the
// user opened (F34, a verified table getter, never hooked), never the MyProfileIDCache
// call, whose C10 approval covers F15's first-list proof only (EX-UNR2). F18 links F34,
// so this source is in every build that has F18. 0 until a room screen was seen.
int64_t RoomAccount() {
    if (const auto knownFn = F34KnownAccountFn())
        if (const int64_t seen = knownFn(); seen > 0) return seen;
    if (const auto topFn = F34TopRoomFn(); NSThread.isMainThread && topFn)
        if (const int64_t top = topFn(); top > 0) return top;
    return 0;
}
void SetKeepLanded(void (*landed)(id chat)) { keepLanded.store(landed, std::memory_order_release); }
const char *KeepRouteState(id chat) {
    if (!observing.load(std::memory_order_acquire)) return "no_route";
    const bool open = openChatClass && [chat isKindOfClass:openChatClass];
    if (!open && RoomAccount() <= 0) return "no_account";
    const int64_t roomNow = idImp(chat, idSel);
    {
        std::lock_guard<std::mutex> g(keepWaitLock);  // D16: this room's own refusal only
        auto r = waitRefusals.find(open ? -roomNow : roomNow);
        if (r != waitRefusals.end()) {
            const char *why = r->second;
            waitRefusals.erase(r);
            return why;
        }
    }
    const ScanKey key{1, open, roomNow};
    std::lock_guard<std::mutex> g(lock);  // e #12: the actual queue outcome
    if (scanning.count(key)) return "scanning";
    for (const Request &p : pending)
        if (p.client == 1 && p.state.open == open && p.state.room == std::get<2>(key))
            return p.bgOnly ? "queued_bg" : p.notBefore > CFAbsoluteTimeGetCurrent() ? "retry_wait" : "queued";
    if (deferred.count(key)) return "paced";  // EX-UNR10
    if (BackedOff(key, CFAbsoluteTimeGetCurrent())) return "backoff";
    return QueueFull(open, std::get<2>(key)) ? "queue_full" : "not_queued";
}
int64_t CurrentAccount(id chat) {
    return openChatClass && [chat isKindOfClass:openChatClass] ? 0 : RoomAccount();
}
int64_t KeepRecount(id chat, int64_t room, int64_t server, int64_t last, int64_t native, int64_t local,
                    uint64_t revision, int64_t *accountOut) {
    if (!observing.load(std::memory_order_acquire) || room <= 0 || server <= 0 || last <= server) return 0;
    un::State s;
    s.open = openChatClass && [chat isKindOfClass:openChatClass];
    s.room = room;
    s.read = server;
    s.last = last;
    s.native = native;
    s.account = s.open ? 0 : RoomAccount();  // N5: not the profile call
    s.floor = 1;
    s.local = local;        // D02: the request's own origin
    s.revision = revision;
    if (!s.open && s.account <= 0) return 0;  // EX-UNR2: own rows must be known in normal rooms
    *accountOut = s.account;
    int64_t got = 0;
    {
        std::lock_guard<std::mutex> g(lock);
        got = caches[1].Get(s);
    }
    if (got) return got;
    // D04: the waiter (refresh/write when the recount lands, #11, e #7) is registered
    // before the request is accepted, so a completion can never find no waiter.
    if (const char *why = KeepWait(chat, s)) {
        {
            std::lock_guard<std::mutex> g(keepWaitLock);
            if (waitRefusals.size() > 64) waitRefusals.clear();
            waitRefusals[s.open ? -s.room : s.room] = why;  // re-check D16: per room
        }
        KeepWaitLog(why);
        return 0;  // nothing queued: no write could follow without a waiter
    }
    bool accepted = false;
    {
        std::lock_guard<std::mutex> g(lock);
        got = caches[1].Get(s);  // landed meanwhile
        if (!got && (accepted = Enqueue(1, s))) caches[1].Want(s);  // EX-UNR11: accepted requests only
    }
    if (got || !accepted) {
        bool waiting = false;
        {
            std::lock_guard<std::mutex> g(lock);
            waiting = Waits(1, s.open, s.room, false);
        }
        if (!waiting) KeepUnwait(s);
    }
    return got;
}
bool Uncapped() { return uncapped.load(std::memory_order_acquire); }
}}  // namespace ktcv2::f15

namespace {
using namespace ktcv2;
// The getters are hooked/called on Chat; every concrete room class must inherit
// exactly those methods (C2).
bool SubclassesInherit(Class chat, std::initializer_list<SEL> sels) {
    for (SEL sel : sels) {
        Method base = class_getInstanceMethod(chat, sel);
        if (!base) return false;
        for (const char *name : {"OpenChat", "GroupChat", "SingleChat"}) {
            Class c = objc_lookUpClass(name);
            if (!c || class_getSuperclass(c) != chat || class_getInstanceMethod(c, sel) != base) return false;
        }
    }
    return true;
}

CountFn Imp(Class c, SEL sel) { return reinterpret_cast<CountFn>(method_getImplementation(class_getInstanceMethod(c, sel))); }
const char *PrefKey() { return gen::kNodes[NodeIndex("F15")].prefKey; }
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F15(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F15")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        // The account getter group is `optional_sites` (codegen node_sites): ArmSwiftCall
        // verifies it, so a mismatch disables that call only and F15 keeps its room-table
        // fallback (Codex round 3 N4 / full-review N11).
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    const Site &getter = gen::kSites[gen::kSite_unread_chat_unread_count_getter];
    Class chat = objc_lookUpClass(getter.cls);
    idSel = sel_registerName(gen::kSites[gen::kSite_receipts_chat_id].selector);
    readSel = sel_registerName(gen::kSites[gen::kSite_read_chat_last_read_getter].selector);
    lastSel = sel_registerName(gen::kSites[gen::kSite_unread_chat_last_message_getter].selector);
    openChatClass = objc_lookUpClass("OpenChat");
    if (!chat || !openChatClass ||
        !SubclassesInherit(chat, {sel_registerName(getter.selector), idSel, readSel, lastSel}))
        return {false, "classes"};
    idImp = Imp(chat, idSel);
    readImp = Imp(chat, readSel);
    lastImp = Imp(chat, lastSel);
    // The proof route also serves F18's kept badge (EX-BADGE1), so it goes on whenever
    // F15 is installed; the caps and the display stay behind the switch.
    InstallOutcome route = sqltext::RegisterStepObserver("F15", &Observe);
    // Re-check: without the (optional) transaction-state site no proof can run (Observe
    // returns first), so the route is reported absent rather than accepting requests.
    if (route.ok && !(sqltext::QueryApi() && sqltext::QueryApi()->txnState)) route = {false, "txn_state"};
    observing.store(route.ok, std::memory_order_release);
    if (!Pref(PrefKey())) {
        Log({{"f", "F15"}, {"ev", "install"}, {"enabled", false}, {"state", route.ok ? 2 : 0}});
        return {true, nullptr};  // applies after a relaunch with the switch ON
    }
    InstallOutcome r = unread_count::RegisterDisplay("F15", &UnreadCount);
    if (!r.ok) return r;
    active.store(true, std::memory_order_release);  // clamp before the caps go
    for (uint16_t site : kPatches) {
        r = PatchInstruction(site);
        if (!r.ok) {
            bool undone = true;
            for (uint16_t s : kPatches) undone = RevertInstruction(s) && undone;
            if (!undone) return {false, "rollback_incomplete"};  // round 2 B8: never hidden behind the first reason
            // full audit C-13: with every cap back the display goes too (a failed node
            // changes nothing); the clamp stays only while a patch could not be undone.
            active.store(false, std::memory_order_release);
            return r;
        }
    }
    uncapped.store(true, std::memory_order_release);  // only after all six (#12)
    // F15's first-list proof account (EX-UNR2): the reviewed MyProfileIDCache.userID call
    // (SPEC C10, 2026-12-01; 26.9.2 MyProfileDataService.cachedCurrentUserID,
    // 2026-12-05), armed only with F15 ON. F18 never uses it (N5).
    bool dataService = false;  // 26.9.2 variant data-service-cache (state bit 8)
    const InstallOutcome profile = route.ok ? ArmProfile(&dataService) : InstallOutcome{false, route.reason};
    profileCall.store(profile.ok, std::memory_order_release);
    // The proof is an addition: without it every capped room keeps 300+ (C3).
    const bool accountPath = profile.ok || F34TopRoomFn() != nullptr;
    const InstallOutcome &proof = route;
    CountRun("F15");
    Log({{"f", "F15"}, {"ev", "install"}, {"enabled", true}, {"ok", true}, {"count", 6},
         {"state", (accountPath ? 1 : 0) | (proof.ok ? 2 : 0) | (profile.ok ? 4 : 0) | (dataService ? 8 : 0)},
         {"reason", proof.ok ? profile.reason : proof.reason}});
    return {true, nullptr};
}
