// F18 방을 보면 알림 배지 지우기 (SPEC F18, C9 F18 예외 2026-11-30, C6).
// Glue only. With F17 hiding reads the app's local read moves on while the server
// keeps the saved cursor, so after a relaunch the server's badge comes back. When the
// switch is ON and a room's local read already covers its last message
// (core::read::ClearVisitedBadge), the app's own Chat.updateUnreadCount: is called
// with 0 inside that object's context (the only model write v2 makes, C9 exception).
// OFF (default, EX-BADGE1, 2026-12-01 decision B): when F17 hid the room's read,
// the badge is kept as the legacy tweak does: a readonly recount of the messages after
// the server cursor (F15's proof route) is published through the same reviewed
// updateUnreadCount: on the object's own context, only when it is above the app's
// value (capped at 300 unless F15 is ON). No SQL write.
#import "KTCV2Runtime.h"
#import <CoreData/CoreData.h>
#import <objc/message.h>
#import "../F17-hide-read/F17Internal.h"
#import "F18Internal.h"
#import "../unread-count/UnreadCount.h"
#import "../F15-unread-limits/F15Internal.h"
#include "../../core/bounded_memory.hpp"
#include "../../core/unread_policy.hpp"
#include <map>
#include <mutex>
#include <string>
#include <atomic>
#include <climits>
#include <set>

namespace {
using namespace ktcv2;
using CountFn = int64_t (*)(id, SEL);
CountFn idImp = nullptr, readImp = nullptr, lastImp = nullptr;
uintptr_t chatUpdate = 0, openUpdate = 0;  // the two reviewed update sites (addresses)
using UpdateFn = void (*)(id, SEL, int64_t);
SEL idSel, readSel, lastSel, updateSel;
std::mutex lock;
std::set<std::pair<int64_t, int64_t>> inflight;  // (room, last) queued and not finished
// D09: a newer keep for a (room, last) whose block is still waiting is not dropped: the
// waiting block re-evaluates the object once more when it finishes.
// Re-check 3: the newest requester's object and context are kept, so the retry reads the
// object that asked last (another context's), not the waiting block's.
struct Rerun { NSManagedObjectID *objectId; __weak NSManagedObjectContext *context; };
std::map<std::pair<int64_t, int64_t>, Rerun> rerun;
constexpr size_t kMaxInflight = 64;
std::atomic<unsigned> logs{0};
bool clearMode = false;  // the switch at launch (C6)

// Everything the clear depends on, read again on the object's own context queue right
// before the update (a cursor or count may have changed while the block waited).
// The receiver's own update IMP when it is exactly one of the two reviewed sites.
UpdateFn ReviewedUpdate(id object) {
    const IMP imp = class_getMethodImplementation(object_getClass(object), updateSel);
    const uintptr_t at = reinterpret_cast<uintptr_t>(
        ptrauth_strip(reinterpret_cast<const void *>(imp), ptrauth_key_function_pointer));
    return at && (at == chatUpdate || at == openUpdate) ? reinterpret_cast<UpdateFn>(imp) : nullptr;
}

bool StillEligible(NSManagedObject *current, int64_t room, int64_t last) {
    if (!current || current.isDeleted || !f17::Active()) return false;
    if (!ReviewedUpdate(current)) return false;  // an unreviewed override
    if (idImp(current, idSel) != room || lastImp(current, lastSel) != last) return false;
    const unread_count::CountFn original = unread_count::Original();  // set once the observer is registered
    if (!original) return false;
    const int64_t native = original(current, sel_registerName("unreadCount"));
    const int64_t local = readImp(current, readSel);
    const int64_t server = core::read::UnreadCursor(f17::LoadFor(room, f17::KnownAccount(), local), local);  // EX-RD4
    return core::read::ClearVisitedBadge(true, true, local, server, last, native);
}

// Codes only (C7). At most 4 lines per reason code in any 10 s, so the launch's list
// getters (other rooms) never use up the codes a later room visit needs (device
// 11:51Z: launch-time no_account/queued filled a per-process cap).
void KeepLog(bool ok, const char *why, int64_t count = -1) {
    static std::mutex m;
    static std::map<std::string, std::pair<unsigned, CFAbsoluteTime>> seen;
    {
        std::lock_guard<std::mutex> g(m);
        auto &[count, since] = seen[why ? why : "-"];
        const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - since >= 10) { count = 0; since = now; }
        if (count++ >= 4) return;
    }
    // count: the value written (kept only; Codex round 4 m4 D14: QA ties the write to the
    // badge it observed on the visited room).
    if (count >= 0)
        Log({{"f", "F18"}, {"ev", "keep_badge"}, {"ok", ok}, {"reason", why}, {"count", int(count < 1000000 ? count : 1000000)}});
    else
        Log({{"f", "F18"}, {"ev", "keep_badge"}, {"ok", ok}, {"reason", why}});
}

// EX-BADGE5 (legacy KTCReadStatusBadgeProofs): each kept value, with the server cursor and
// last message it was proved for, in the tweak's own store (runtime/store, never the app's
// DB). Read only when the recount cannot run now (a cold launch with only the list on
// screen has no room-screen account), as a floor for the same server cursor.
const char *const kSavedKeepKeyC = "KTCV2F18KeepProofs";
struct Saved { core::unread::SavedKeep keep; int64_t account = 0; };
// Deep review L2 (12/04): the saved dictionary is read from the store once and kept in
// memory; SaveKeep (its only writer) updates both. The getter path no longer copies the
// NSUserDefaults dictionary per call.
std::mutex savedLock;
NSDictionary *savedAll = nil;
bool savedLoaded = false;
NSDictionary *SavedAllLocked() {
    if (!savedLoaded) {
        savedAll = [StoredDictionary(kSavedKeepKeyC) copy];
        savedLoaded = true;
    }
    return savedAll;
}
[[maybe_unused]] void ForgetSavedCache() {  // host tests that edit the store directly
    std::lock_guard<std::mutex> g(savedLock);
    savedAll = nil;
    savedLoaded = false;
}
Saved LoadSaved(int64_t room) {
    Saved out;
    core::unread::SavedKeep &k = out.keep;
    NSDictionary *entry = nil;
    {
        std::lock_guard<std::mutex> g(savedLock);
        entry = SavedAllLocked()[[NSString stringWithFormat:@"%lld", (long long)room]];
    }
    // Integers only (Codex exdb6-4: a plist Boolean is an NSNumber too).
    auto integer = [](id v) {
        return [v isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)v) == CFNumberGetTypeID() &&
               !CFNumberIsFloatType((__bridge CFNumberRef)v);
    };
    if (![entry isKindOfClass:NSDictionary.class]) return out;
    for (NSString *f in @[@"server", @"last", @"count"])
        if (!integer(entry[f])) return out;
    if (entry[@"account"] && !integer(entry[@"account"])) return out;
    k.server = [entry[@"server"] longLongValue];
    k.last = [entry[@"last"] longLongValue];
    k.count = [entry[@"count"] longLongValue];
    out.account = [entry[@"account"] longLongValue];
    return out;
}
[[maybe_unused]] core::unread::SavedKeep LoadSavedKeep(int64_t room) { return LoadSaved(room).keep; }  // host tests
// account: the account the kept value was proved for (0 for an open chat or unknown).
void SaveKeep(int64_t room, int64_t server, int64_t last, int64_t count, int64_t account = 0) {
    const core::unread::SavedKeep k{server, last, count};
    if (room <= 0 || !core::unread::SavedKeepValid(k)) return;
    std::lock_guard<std::mutex> g(savedLock);
    NSString *key = [NSString stringWithFormat:@"%lld", (long long)room];
    NSDictionary *entry = account > 0 ? @{@"server": @(server), @"last": @(last), @"count": @(count), @"account": @(account)}
                                      : @{@"server": @(server), @"last": @(last), @"count": @(count)};
    NSMutableDictionary *all = [SavedAllLocked() mutableCopy] ?: [NSMutableDictionary dictionary];
    if ([all[key] isEqual:entry]) return;
    if (all.count >= 256 && !all[key]) {
        // Bounded (256 rooms). Deep review L1 (12/04): one entry goes (the oldest message
        // cursor), not all of them: the other rooms keep their cold-launch floor.
        NSString *oldest = nil;
        long long least = LLONG_MAX;
        for (NSString *k in all) {
            id e = all[k];
            const long long last = [e isKindOfClass:NSDictionary.class] && [e[@"last"] isKindOfClass:NSNumber.class]
                                       ? [e[@"last"] longLongValue] : LLONG_MIN;  // malformed goes first
            if (!oldest || last < least) { oldest = k; least = last; }
        }
        if (oldest) [all removeObjectForKey:oldest];
    }
    all[key] = entry;
    SetStoredDictionary(kSavedKeepKeyC, all);
    savedAll = [all copy];
}

// EX-BADGE1: the state a recount proved, carried to the object's own queue and
// compared there in full (Codex round 3 #5): the native count, both cursors, the last
// message, the account the proof counted own messages for, and the F17 store revision.
// Anything different (the app changed its count, a manual read moved the cursor) means
// the proof no longer answers this object, so nothing is written; the next getter
// starts again from its own state.
struct KeepProof {
    int64_t room, server, last, local, native, account, proved;
    uint64_t revision;
    int64_t savedAccount = 0;  // EX-BADGE5: the account of the saved value used as the floor (kept on resave)
    int64_t ceiling = -1;      // EX-BADGE6: the badge before this visit; keep never goes above it
};

// EX-BADGE6: per (account, room), the highest badge the user saw for the current server
// cursor (svc.unread_count Shown: F15's displayed value when F15 shows one, else the app's
// own). Memory only; restarts when the cursor moves. Codex badge6: keyed by account too.
std::mutex ceilingLock;
// (account, room) -> (cursor, highest shown). EX-BADGE7 (db-edge review large-rooms L1): past
// 1024 the least recently noted entry goes (it was the smallest room id, the oldest rooms),
// never the one being noted (Codex badge6-2: never all), and its room is recorded as lost.
core::bounded::LruMap<std::pair<int64_t, int64_t>, std::pair<int64_t, int64_t>> ceilings(1024);
core::bounded::LostKeys lostCeilings;  // rooms whose ceiling was dropped (any account)
void NoteNative(int64_t room, int64_t server, int64_t native, int64_t account = 0) {
    std::lock_guard<std::mutex> g(ceilingLock);
    auto &c = ceilings.Touch({account, room}, [](const std::pair<int64_t, int64_t> &dropped) {
        lostCeilings.Add(uint64_t(dropped.second), 0, 0);
    });
    if (server < c.first) return;  // a late observation of an older cursor (Codex badge6)
    if (c.first != server) c = {server, 0};
    if (native > c.second) c.second = native;
}
int64_t SeenCeiling(int64_t room, int64_t server, int64_t account = 0) {
    std::lock_guard<std::mutex> g(ceilingLock);
    const auto *c = ceilings.Find({account, room});
    return c && c->first == server ? c->second : 0;
}
// EX-BADGE7: the room may have had a ceiling this run that the bound dropped.
bool CeilingMayBeLost(int64_t room) {
    std::lock_guard<std::mutex> g(ceilingLock);
    return lostCeilings.MayContain(uint64_t(room), 0, 0);
}

// The value to write, or 0 with *why the first check that failed (C7 codes; device
// 2026-12-01 f18diag: 16 x "changed" at a cold launch, cause not visible).
int64_t StillKeep(NSManagedObject *current, const KeepProof &p, const char **why) {
    *why = "changed_object";
    if (!current || current.isDeleted || !f17::Active() || !ReviewedUpdate(current)) return 0;
    *why = "changed_room";
    if (idImp(current, idSel) != p.room) return 0;
    // Which way the last message moved, as a code only (device 2026-12-01 10:4x:
    // 12 x changed_last at a cold launch with no new message sent).
    const int64_t lastNow = lastImp(current, lastSel);
    *why = lastNow > p.last ? "changed_last_up" : lastNow <= 0 ? "changed_last_zero" : "changed_last_down";
    if (lastNow != p.last) return 0;
    const unread_count::CountFn original = unread_count::Original();
    *why = "changed_getter";
    if (!original) return 0;
    const int64_t native = original(current, sel_registerName("unreadCount"));
    const int64_t local = readImp(current, readSel);
    *why = "changed_native";
    if (native < 0 || native != p.native) return 0;
    *why = "changed_local";
    if (local != p.local) return 0;
    *why = "changed_revision";
    if (f17::Revision(p.room) != p.revision) return 0;  // D09: this room's revision only
    *why = "changed_account";
    if (f15::CurrentAccount(current) != p.account) return 0;
    *why = "changed_server";
    if (core::read::UnreadCursor(f17::LoadFor(p.room, f17::KnownAccount(), local), local) != p.server) return 0;  // EX-RD4
    *why = "changed_need";
    if (!core::unread::KeepBadgeNeeded(true, false, local, p.server, p.last)) return 0;
    // The cap again, from the install state now (all patches in place or not).
    // Codex badge6-2: the getter notes what it showed (Shown) after Observe chose the
    // ceiling, so the first call can queue a keep with the saved value as its ceiling while
    // the list shows less. Here, later, take the lower of the two.
    int64_t ceiling = p.ceiling;
    const int64_t seen = std::max(SeenCeiling(p.room, p.server, p.account),
                                  p.account != 0 ? SeenCeiling(p.room, p.server, 0) : 0);
    if (seen > 0) ceiling = ceiling >= 0 ? std::min(ceiling, seen) : seen;
    *why = "changed_target";
    return core::unread::KeepBadgeTarget(p.proved, native, p.server, p.last, f15::Uncapped(), ceiling);
}

void Observe(id self, int64_t native);

// EX-BADGE6: the value the getter returned (what the list shows), noted per account, room
// and server cursor as the ceiling for a later keep.
void Shown(id self, int64_t shown) {
    if (shown <= 0 || clearMode || !f17::Active() || ![self isKindOfClass:NSManagedObject.class]) return;
    const int64_t room = idImp(self, idSel), local = readImp(self, readSel);
    const int64_t server = core::read::UnreadCursor(f17::LoadFor(room, f17::KnownAccount(), local), local);  // EX-RD4
    NoteNative(room, server, shown, f15::CurrentAccount(self));
}

void Keep(NSManagedObject *chat, const KeepProof &given) {
    // A copy the block owns: a block captures a C++ reference by reference, so the
    // caller's temporary was read after it was gone (device 2026-12-01 11:26Z: every
    // keep refused as changed_room / changed_last).
    const KeepProof proof = given;
    NSManagedObjectContext *context = chat.managedObjectContext;
    NSManagedObjectID *objectId = chat.objectID;
    if (!context || !objectId || objectId.isTemporaryID) return;
    const std::pair<int64_t, int64_t> key{proof.room, -proof.last};  // a keep request, apart from clears
    {
        std::lock_guard<std::mutex> g(lock);
        // D16: a refused admission is a code, not silence.
        if (inflight.count(key)) {  // re-check 3: a duplicate is recorded even at capacity
            if (rerun.size() < kMaxInflight || rerun.count(key)) rerun[key] = Rerun{objectId, context};
            KeepLog(false, "inflight");
            return;
        }
        if (inflight.size() >= kMaxInflight) { KeepLog(false, "inflight_full"); return; }
        inflight.insert(key);
    }
    [context performBlock:^{
        NSManagedObject *current = [context existingObjectWithID:objectId error:nil];
        const char *why = "changed";
        const int64_t target = StillKeep(current, proof, &why);  // includes revision == proof.revision
        UpdateFn update = target > 0 ? ReviewedUpdate(current) : nullptr;
        // Codex round 4 D03 (read thread confirm): the app's setter never runs under
        // F17's cursor mutex. The revision was checked just above (StillKeep, which
        // takes and releases F17's lock); the setter runs with no lock of ours held,
        // and the revision is checked again after it. A cursor saved in between
        // (an accepted read) is reported as raced; the app's own read path then sets
        // its own count after that save.
        bool raced = false;
        if (update) {
            update(current, updateSel, target);
            raced = f17::Revision(proof.room) != proof.revision;
        }
        bool again = false;
        Rerun next{nil, nil};
        {
            std::lock_guard<std::mutex> g(lock);
            inflight.erase(key);
            if (auto r = rerun.find(key); r != rerun.end()) { next = r->second; rerun.erase(r); again = true; }
        }
        KeepLog(update != nullptr && !raced, raced ? "raced" : update ? "kept" : why, update && !raced ? target : -1);
        if (update && !raced)  // EX-BADGE5; the floor's account travels with the proof (Codex exdb6-7: no reread race)
            SaveKeep(proof.room, proof.server, proof.last, target, proof.account > 0 ? proof.account : proof.savedAccount);
        // D09: a newer request arrived while this block waited and the write did not land:
        // decide again from the object's current state (same queue, app's own count).
        NSManagedObjectContext *nextContext = next.context;
        if (again && !(update && !raced) && next.objectId && nextContext) {
            NSManagedObjectID *nextId = next.objectId;
            [nextContext performBlock:^{
                NSManagedObject *object = [nextContext existingObjectWithID:nextId error:nil];
                if (!object || object.isDeleted) return;
                const unread_count::CountFn original = unread_count::Original();
                if (original) Observe(object, original(object, sel_registerName("unreadCount")));
            }];
        }
    }];
}

void Clear(NSManagedObject *chat, int64_t room, int64_t last) {
    NSManagedObjectContext *context = chat.managedObjectContext;
    NSManagedObjectID *objectId = chat.objectID;
    if (!context || !objectId || objectId.isTemporaryID) return;
    const std::pair<int64_t, int64_t> key{room, last};
    {
        std::lock_guard<std::mutex> g(lock);
        if (inflight.size() >= kMaxInflight || !inflight.insert(key).second) return;
    }
    [context performBlock:^{
        NSManagedObject *current = [context existingObjectWithID:objectId error:nil];
        const bool clear = StillEligible(current, room, last);
        // Call the reviewed IMP itself, checked again right here (B7: no second lookup).
        UpdateFn update = clear ? ReviewedUpdate(current) : nullptr;
        if (update) update(current, updateSel, 0);
        {
            std::lock_guard<std::mutex> g(lock);
            inflight.erase(key);  // every path: a later getter may schedule again
        }
        if (update && logs.fetch_add(1, std::memory_order_relaxed) < 16) Log({{"f", "F18"}, {"ev", "clear"}, {"ok", true}});
    }];
}

// The native count of a room object (svc.unread_count observer, observe only).
void Observe(id self, int64_t native) {
    if (native < 0 || !f17::Active() || ![self isKindOfClass:NSManagedObject.class]) return;
    const int64_t room = idImp(self, idSel);
    // Before the cursor is read (#5); per room (Codex round 4 D09: another room's save no
    // longer cancels this room's keep).
    const uint64_t revision = f17::Revision(room);
    const int64_t local = readImp(self, readSel), last = lastImp(self, lastSel);
    const int64_t server = core::read::UnreadCursor(f17::LoadFor(room, f17::KnownAccount(), local), local);  // EX-RD4
    if (clearMode) {
        if (native > 0 && core::read::ClearVisitedBadge(true, true, local, server, last, native)) Clear(self, room, last);
        return;
    }
    // EX-BADGE1: OFF keeps the badge F17 would otherwise lose.
    if (!core::unread::KeepBadgeNeeded(true, false, local, server, last)) {
        // Why not, as a code: no hidden read for this room (server cursor not behind),
        // or nothing after it.
        KeepLog(false, server <= 0 ? "need_no_cursor" : server >= local ? "need_not_hidden" : "need_no_new");
        return;
    }
    // EX-BADGE6: what the room showed before this visit, for this server cursor: the app's
    // own values seen so far, and (cold launch) the value saved by the last keep.
    const int64_t viewer = f15::CurrentAccount(self);
    // Values noted while the account was not known yet (a list before any room screen) count
    // for the account seen now.
    int64_t ceiling = std::max(SeenCeiling(room, server, viewer), viewer != 0 ? SeenCeiling(room, server, 0) : 0);
    // Codex badge6: the saved value only stands in when this launch has not seen the room
    // with a badge yet (a cold launch); with neither, there is no ceiling (the room was first
    // seen after the app cleared it: restore as legacy does).
    if (ceiling <= 0) {
        const Saved prior = LoadSaved(room);
        const bool otherAccount = prior.account > 0 && viewer > 0 && prior.account != viewer;
        const int64_t saved = otherAccount ? 0 : core::unread::SavedKeepFloor(prior.keep, server, last);
        ceiling = saved > 0 ? saved : -1;
        // EX-BADGE7: "no ceiling" restores from 0 only for a room never seen with a badge;
        // a room whose ceiling the bound dropped keeps the app's value instead.
        if (ceiling < 0 && CeilingMayBeLost(room)) { KeepLog(false, "ceiling_lost"); return; }
    }
    int64_t account = 0;
    int64_t proved = f15::KeepRecount(self, room, server, last, native, local, revision, &account);
    int64_t savedAccount = 0;
    if (proved == 0) {  // queued (the object is refreshed when it lands), or no proof route/account
        // EX-BADGE5: a value kept earlier for this same server cursor is a floor meanwhile
        // (12/02 F18-OFF: a cold launch had no account, the badge fell to 0; legacy kept 3).
        const Saved saved = LoadSaved(room);
        const int64_t now = f15::CurrentAccount(self);
        // Codex exdb6-4: a value saved for another account is never used (when both are known).
        const bool otherAccount = saved.account > 0 && now > 0 && saved.account != now;
        const int64_t floor = otherAccount ? 0 : core::unread::SavedKeepFloor(saved.keep, server, last);
        if (floor <= 0) {
            KeepLog(false, f15::KeepRouteState(self));
            return;
        }
        KeepLog(true, "saved", floor);
        proved = floor;
        account = now;  // the same value StillKeep reads back
        savedAccount = saved.account;
    }
    if (proved < 0) { KeepLog(false, "recount"); return; }
    if (core::unread::KeepBadgeTarget(proved, native, server, last, f15::Uncapped(), ceiling) <= 0) {
        // not above the app's value, or (EX-BADGE6) the badge before this visit is not higher
        KeepLog(false, core::unread::KeepBadgeTarget(proved, native, server, last, f15::Uncapped()) > 0 ? "ceiling" : "target_none");
        return;
    }
    // Diagnosis: whether this getter ran on the object's own context queue (main
    // context: main thread). Codes only, once each (C7).
    // D16: a private-queue context's ownership of this thread is not knowable here, so
    // it is reported as unknown (state 3), never as a match.
    NSManagedObjectContext *ctx = [(NSManagedObject *)self managedObjectContext];
    const bool mainCtx = ctx.concurrencyType == NSMainQueueConcurrencyType;
    if (mainCtx)
        LogOnce(NSThread.isMainThread ? "F18.keep.queue_same" : "F18.keep.queue_other",
                {{"f", "F18"}, {"ev", "keep_queue"}, {"ok", (bool)NSThread.isMainThread}, {"state", 1}});
    else
        LogOnce("F18.keep.queue_unknown", {{"f", "F18"}, {"ev", "keep_queue"}, {"state", 3}, {"reason", "unknown"}});
    Keep(self, {room, server, last, local, native, account, proved, revision, savedAccount, ceiling});
}

// A keep recount landed (F15, main thread): re-read this object on its own context
// queue with the app's own count and decide again (all final checks still apply).
void Landed(id chat) {
    NSManagedObject *object = [chat isKindOfClass:NSManagedObject.class] ? chat : nil;
    NSManagedObjectContext *context = object.managedObjectContext;
    if (!context) return;
    [context performBlock:^{
        const unread_count::CountFn original = unread_count::Original();
        if (!original || object.isDeleted || object.managedObjectContext != context) return;
        KeepLog(true, "landed");
        Observe(object, original(object, sel_registerName("unreadCount")));
    }];
}

CountFn Imp(Class c, SEL s) { return reinterpret_cast<CountFn>(method_getImplementation(class_getInstanceMethod(c, s))); }
std::atomic<bool> installed{false};  // F18's getters and reviewed update sites are resolved
std::atomic<unsigned> ackLogs{0};
void AckLog(bool ok, const char *why) {
    if (ackLogs.fetch_add(1, std::memory_order_relaxed) < 16)
        Log({{"f", "F18"}, {"ev", "clear_ack"}, {"ok", ok}, {"reason", why}});
}
}  // namespace

namespace ktcv2::f18 {
void ClearAfterAcknowledgedImpl(id chat, int64_t room, int64_t read) {
    if (!installed.load(std::memory_order_acquire)) return AckLog(false, "not_installed");
    NSManagedObject *object = [chat isKindOfClass:NSManagedObject.class] ? chat : nil;
    NSManagedObjectContext *context = object.managedObjectContext;
    NSManagedObjectID *objectId = object.objectID;
    if (!context || !objectId || objectId.isTemporaryID || room <= 0) return AckLog(false, "object");
    [context performBlock:^{
        NSManagedObject *current = [context existingObjectWithID:objectId error:nil];
        if (!current || current.isDeleted) return AckLog(false, "object");
        UpdateFn update = ReviewedUpdate(current);
        const unread_count::CountFn original = unread_count::Original();
        if (!update || !original) return AckLog(false, "update");
        if (idImp(current, idSel) != room) return AckLog(false, "room");
        const int64_t native = original(current, sel_registerName("unreadCount"));
        const int64_t last = lastImp(current, lastSel);
        if (!core::unread::ClearAfterAcknowledged(native, read, last)) return AckLog(false, native > 0 ? "not_last" : "zero");
        // The room's F17 revision before and after the setter; the setter runs with no
        // lock of ours or F17's held (storeLock rule).
        const uint64_t before = f17::Active() ? f17::Revision(room) : 0;
        update(current, updateSel, 0);
        const bool raced = f17::Active() && f17::Revision(room) != before;
        AckLog(!raced, raced ? "raced" : "cleared");
    }];
}
}  // namespace ktcv2::f18

namespace {
// EX-UNR13: F18 finished installing in its clear mode (F15 starts its count at the local
// read only then; the saved switch alone is not enough when F18 failed).
std::atomic<bool> clearInstalled{false};
bool ClearInstalled() { return clearInstalled.load(std::memory_order_acquire); }
}  // namespace

__attribute__((constructor)) static void KTCV2F18Links(void) {  // runtime/links.hpp
    ktcv2::links::Provide(ktcv2::links::kF18ClearAfterAck, reinterpret_cast<void *>(&ktcv2::f18::ClearAfterAcknowledgedImpl));
    ktcv2::links::Provide(ktcv2::links::kF18ClearInstalled, reinterpret_cast<void *>(&ClearInstalled));
}

extern "C" ktcv2::InstallOutcome KTCV2Install_F18(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F18")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    Class chat = objc_lookUpClass("Chat"), open = objc_lookUpClass("OpenChat");
    idSel = sel_registerName(gen::kSites[gen::kSite_receipts_chat_id].selector);
    readSel = sel_registerName(gen::kSites[gen::kSite_read_chat_last_read_getter].selector);
    lastSel = sel_registerName(gen::kSites[gen::kSite_unread_chat_last_message_getter].selector);
    updateSel = sel_registerName(gen::kSites[gen::kSite_badge_chat_update_unread_count].selector);
    if (!chat || !open) return {false, "classes"};
    // Every concrete room class answers the update through one of the two verified IMPs.
    for (const char *name : {"GroupChat", "SingleChat"})
        if (class_getMethodImplementation(objc_lookUpClass(name), updateSel) != class_getMethodImplementation(chat, updateSel))
            return {false, "classes"};
    idImp = Imp(chat, idSel); readImp = Imp(chat, readSel); lastImp = Imp(chat, lastSel);
    chatUpdate = SiteAddress(gen::kSite_badge_chat_update_unread_count);
    openUpdate = SiteAddress(gen::kSite_badge_openchat_update_unread_count);
    installed.store(chatUpdate && openUpdate, std::memory_order_release);  // ClearAfterAcknowledged (EX-BADGE4)
    if (!f17::Active()) {
        Log({{"f", "F18"}, {"ev", "install"}, {"enabled", false}});
        return {true, nullptr};  // no hiding: the app's own badges (C6: next launch)
    }
    clearMode = Pref(node.prefKey);  // ON clears (C9 F18), OFF keeps (EX-BADGE1)

    // One owner of Chat.unreadCount (svc.unread_count): we only observe the native value.
    if (const InstallOutcome r = unread_count::RegisterObserver("F18", &Observe); !r.ok) return r;
    if (const InstallOutcome r = unread_count::RegisterShown("F18", &Shown); !r.ok) return r;
    if (!clearMode) f15::SetKeepLanded(&Landed);  // OFF: a landed recount writes now (N2)
    clearInstalled.store(clearMode, std::memory_order_release);  // EX-UNR13
    CountRun("F18");
    Log({{"f", "F18"}, {"ev", "install"}, {"enabled", clearMode}, {"ok", true}, {"state", clearMode ? 1 : 2}});
    return {true, nullptr};
}
