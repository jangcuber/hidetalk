// F17 읽음 상태 숨김 (SPEC F17 four paths, server cursor, EX-RD1, EX-RD2, C2, C6, C7, C9, C10).
// Glue only. Decisions: core/read_cursor_policy. Nothing in the chat DB is written:
// the three instruction choices and two range bridges only change what the app
// asks the server for; the saved cursors live in the tweak's own store key (runtime/store).
//   1. read.ack.noti_read: MSG ACK notiRead is serialized as false.
//   2. read.room.upseen_fired: the ~10 s read refresh does not run while hiding.
//   3. read.room_sync.seen_cursor + read.sync_messages.entry: room entry sync uses the
//      saved cursor as cur and never asks past it (EX-RD1: cursor 0 untouched).
//   4. read.badge_sync.seen_cursor + read.sync_badge.entry: launch badge sync is an
//      empty range at the saved cursor (EX-RD1 likewise).
// Chat.lastSeenMessageID returns the saved cursor only when the caller is one of the
// three network routes (read.seen_route.*, by return address); UI and models get
// the native value. Decided at launch (C6): OFF clears the store and changes nothing.
// EX-RD4: records carry the account that wrote them; another account's record is never
// repeated, and an account-unknown confirmed read never goes ahead of the app's own cursor.
#import "KTCV2Runtime.h"
#import "F17Internal.h"
#import "F17Bridge.h"
#include <atomic>
#include <cmath>
#include <mutex>
#include <ptrauth.h>
#include "../../runtime/links.hpp"

void *KTCV2F17SyncOriginal[2] = {nullptr, nullptr};

namespace {
using namespace ktcv2;
namespace rd = ktcv2::core::read;
using CursorFn = int64_t (*)(id, SEL);
using UpseenFn = void (*)(id, SEL, id);

// Legacy 26.10.x store key (kept so a switch between builds keeps the baselines).
const char *const kStoreKey = "KTCReadStatusServerCursors26100V1";  // legacy key and schema (C1)
// EX-RD4: the account of the last room screen ({"account": n}), only to estimate who uses the
// app before this process saw a room screen. A new v2-only key (C1: no existing key changes).
const char *const kOwnerKey = "KTCV2F17Owner";
std::atomic<int64_t> ownerAccount{0};

std::atomic<bool> active{false};
std::atomic<uintptr_t> syncReturn[2] = {{0}, {0}};
// Optional sites (feature.json optional_sites): KakaoTalk 25.11.3 calls syncMessages from two
// native places (the forced path inlines the call; the other is its own function), and both
// returns count as automatic. 26.x has one native caller and no such rows; codegen gives them
// placeholders there. CheckVariant: all placeholders = this version has no second caller; any
// real row that does not verify stops F17 (fail-closed, never half the native callers).
const uint16_t kSecondSync[] = {
    gen::kSite_read_sync_messages_auto_caller_2,
    gen::kSite_read_sync_messages_auto_call_2,
};
std::atomic<uintptr_t> secondSyncReturn{0};
// Optional sites: in 25.11.3 syncBadge's completion and its async closure repeat the badge range
// inline (three lastSeenMessageID reads, each with its own cursor csel) before calling the badge
// caller again; 26.x calls the range function (read.badge_sync.seen_cursor) there instead. The
// three reads are server cursor routes like read.seen_route.badge and each csel gets the same
// choice (cur = the saved cursor). All placeholders on 26.x; any real row that does not verify
// stops F17 (CheckVariant), so no re-issue ever goes out with the app's own cursor.
const uint16_t kReissue[] = {
    gen::kSite_read_seen_route_badge_reissue_a,
    gen::kSite_read_seen_route_badge_reissue_b,
    gen::kSite_read_seen_route_badge_reissue_c,
    gen::kSite_read_badge_sync_seen_cursor_reissue_a,
    gen::kSite_read_badge_sync_seen_cursor_reissue_b,
    gen::kSite_read_badge_sync_seen_cursor_reissue_c,
};
// EX-RD5 (one fix for every KakaoTalk version): the syncMessages completion asks for the
// next page by calling the forced sync again; with hiding its range stays at the saved
// cursor, so in a room with more than a page unread the same request repeated endlessly
// (25.11.3 phone 40-55/s, 26.10.3 test VM 65-75/s, also after leaving the room). Each row is
// one way into that re-request, sent to the path the app takes when no page is left (the
// caller's completion runs as usual): a/b/c in the async body (b.eq, b.eq, log count),
// d/e in the completion-handler closure (b.eq, log count). A version's table has a row for
// every way it has and a placeholder for one it does not have (all versions so far have
// all five, 25.11.3 included). Each row on its own: Ready is placed, Absent skipped, Bad stops F17 (never
// hide with a known way into the endless re-request left open).
const uint16_t kResyncGuard[] = {
    gen::kSite_read_sync_messages_resync_guard_a,
    gen::kSite_read_sync_messages_resync_guard_b,
    gen::kSite_read_sync_messages_resync_guard_c,
    gen::kSite_read_sync_messages_resync_guard_d,
    gen::kSite_read_sync_messages_resync_guard_e,
};
constexpr size_t kResyncGuardCount = sizeof(kResyncGuard) / sizeof(kResyncGuard[0]);
bool resyncGuardPlaced[kResyncGuardCount] = {};
// EX-RD6 (one fix for every KakaoTalk version): the syncBadge completion re-issues the badge
// request when the page came back full or the request's cursor box still holds the base
// value; with hiding the range stays at the saved cursor, so the same request repeated
// endlessly (25.11.3 phone r18 about a thousand writes; a 26.10.3 test VM and a 26.9.2 iOS 17
// phone in a test open chat with 300+ unread: syncBadge 1800 times in 30 s, 60-70 writes/s).
// Each row is one compare that decides the re-issue, made "not equal" (cmp x29,#0: the frame
// pointer is never 0) so the app takes its own no-re-issue path (the caller's completion
// runs). 26.x: a (full page) and b (cursor box) in the one decision function all three
// completion paths call; 25.11.3: a..e inline in its two closures. Each row on its own like
// kResyncGuard: Ready placed, Absent skipped, Bad stops F17.
const uint16_t kReissueGuard[] = {
    gen::kSite_read_sync_badge_reissue_guard_a,
    gen::kSite_read_sync_badge_reissue_guard_b,
    gen::kSite_read_sync_badge_reissue_guard_c,
    gen::kSite_read_sync_badge_reissue_guard_d,
    gen::kSite_read_sync_badge_reissue_guard_e,
};
constexpr size_t kReissueGuardCount = sizeof(kReissueGuard) / sizeof(kReissueGuard[0]);
bool reissueGuardPlaced[kReissueGuardCount] = {};
std::atomic<unsigned> syncCallLogs{0};
bool reissueReady = false;
uintptr_t seenReturns[6] = {0, 0, 0, 0, 0, 0};  // 3..5: 25.11.3 badge re-issues (kReissue)
CursorFn originalSeen = nullptr, idImp = nullptr, readImp = nullptr;
UpseenFn originalUpseen = nullptr;
Class chatClass = Nil;
SEL idSel = nullptr, readSel = nullptr, seenSel = nullptr;
std::mutex storeLock;
std::atomic<unsigned> captureLogs{0};
std::atomic<unsigned> routeSeen{0}, syncSeen{0};
f17::UpseenObserver upseenObserver = nullptr;

const char *PrefKey() { return gen::kNodes[NodeIndex("F17")].prefKey; }

uintptr_t StripReturn(const void *lr) {
    return reinterpret_cast<uintptr_t>(ptrauth_strip(lr, ptrauth_key_return_address));
}

NSString *RoomKey(int64_t room) { return [NSString stringWithFormat:@"%lld", room]; }

// Exact integers only (legacy rule): 1.5 is not 1 (core::read::FromStored).
rd::StoredNumber Exact(id n) {
    if (![n isKindOfClass:NSNumber.class] || std::isnan([n doubleValue])) return {};  // value -1: none
    const long long v = [n longLongValue];
    return {[n compare:@(v)] == NSOrderedSame, v};
}

bool IsBool(id n) { return CFGetTypeID((__bridge CFTypeRef)n) == CFBooleanGetTypeID(); }

rd::CursorEntry Parse(id value) {
    if (![value isKindOfClass:NSDictionary.class]) return {};
    id confirmed = value[@"manualConfirmed"];
    id account = value[@"account"];  // EX-RD4; a boolean is not an account
    return rd::FromStored(Exact(value[@"seen"]), Exact(value[@"read"]),
                          [confirmed isKindOfClass:NSNumber.class] && [confirmed isEqual:@YES],
                          [account isKindOfClass:NSNumber.class] && !IsBool(account) ? Exact(account) : rd::StoredNumber{});
}

// The store in memory (storeLock held). Loaded once from the defaults; saves change it
// under the lock and the defaults are written after the lock is released (Codex
// re-check 3: a synchronous defaults observer may re-enter Revision/Load on this thread).
NSMutableDictionary *cache = nil;
rd::WriteBehind writer;

NSMutableDictionary *CacheLocked() {
    if (!cache) cache = [StoredDictionary(kStoreKey) mutableCopy] ?: [NSMutableDictionary new];
    return cache;
}

rd::CursorEntry LoadLocked(int64_t room) { return Parse(CacheLocked()[RoomKey(room)]); }

// storeLock NOT held. Synchronized write: a kill right after entry must not lose it.
void Persist() {
    writer.Flush(storeLock, [] { return cache.count ? [cache copy] : (NSDictionary *)nil; },
                 [](NSDictionary *snapshot) { @autoreleasepool { SetStoredDictionary(kStoreKey, snapshot); } });
}

std::atomic<uint64_t> storeRevision{0};
rd::RoomRevisions roomRevisions;  // storeLock held

void SaveLocked(int64_t room, int64_t seen, int64_t read, bool confirmed, int64_t account) {
    storeRevision.fetch_add(1, std::memory_order_acq_rel);  // before the new value is visible
    roomRevisions.Saved(room);
    // Baselines are safety state, not a cache: no limit, no eviction (legacy 0.9.1).
    // EX-RD4: the writer's account as an extra field (legacy ignores unknown fields, C1).
    NSMutableDictionary *entry = [@{@"seen": @(seen), @"read": @(read)} mutableCopy];
    if (confirmed) entry[@"manualConfirmed"] = @YES;
    if (account > 0) entry[@"account"] = @(account);
    CacheLocked()[RoomKey(room)] = entry;
    writer.Changed();  // the caller persists after releasing storeLock
}

int Route(uintptr_t lr) {
    for (int i = 0; i < 6; ++i)
        if (seenReturns[i] && lr == seenReturns[i]) return i;
    return -1;
}

// EX-RD4: the account using the app as this (any) thread can tell: the last room screen's
// verified myUserID (F34, atomic), else the persistent owner as an estimate.
rd::Viewer CurrentViewer() {
    if (const auto known = links::Get<int64_t (*)(void)>(links::kF34KnownAccount))
        if (const int64_t account = known(); account > 0) return {account, true};
    return {ownerAccount.load(std::memory_order_relaxed), false};
}

int64_t LastSeen(id self, SEL cmd) {
    const int64_t observed = originalSeen(self, cmd);
    if (!active.load(std::memory_order_acquire)) return observed;
    const int route = Route(StripReturn(__builtin_return_address(0)));
    if (route < 0) return observed;  // UI and models: native value
    if (!(routeSeen.fetch_or(1u << route) & (1u << route)))
        Log({{"f", "F17"}, {"ev", "route"}, {"state", route}});
    const int64_t room = idImp(self, idSel);
    if (room <= 0) return observed;
    // The store lock is never held across readImp: the app's getter may re-enter Load on
    // this thread (Codex re-check 12/01, deadlock with the plain mutex). A save of this
    // room in between makes the capture re-evaluate (core::read::NetworkSeenUnlocked).
    const rd::Viewer viewer = CurrentViewer();
    @autoreleasepool {
        const rd::NetworkSeen out = rd::NetworkSeenUnlocked(
            observed, viewer,
            [&](uint64_t *revision) {
                std::lock_guard<std::mutex> lock(storeLock);
                *revision = roomRevisions.Get(room);
                return LoadLocked(room);
            },
            [&] { return readImp(self, readSel); },
            [&](uint64_t revision, int64_t seen, int64_t read) {
                std::lock_guard<std::mutex> lock(storeLock);
                if (roomRevisions.Get(room) != revision) return false;
                SaveLocked(room, seen, read, false, viewer.live ? viewer.account : 0);
                return true;
            });
        if (out.capture) Persist();
        if (out.capture && captureLogs.fetch_add(1) < 16) Log({{"f", "F17"}, {"ev", "capture"}, {"ok", true}});
        return out.value;
    }
}

void Upseen(id self, SEL cmd, id note) {
    if (active.load(std::memory_order_acquire)) {
        if (upseenObserver) upseenObserver(self);
        return;  // path 2: the app's delayed read refresh is not sent
    }
    originalUpseen(self, cmd, note);
}

// Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):

// ktcv2-hooks: read_ack_noti_read, read_room_sync_seen_cursor, read_badge_sync_seen_cursor
// ktcv2-hooks: read_badge_sync_seen_cursor_reissue_a, read_badge_sync_seen_cursor_reissue_b, read_badge_sync_seen_cursor_reissue_c
// ktcv2-hooks: read_sync_messages_resync_guard_a, read_sync_messages_resync_guard_b, read_sync_messages_resync_guard_c
// ktcv2-hooks: read_sync_messages_resync_guard_d, read_sync_messages_resync_guard_e
// ktcv2-hooks: read_sync_badge_reissue_guard_a, read_sync_badge_reissue_guard_b, read_sync_badge_reissue_guard_c, read_sync_badge_reissue_guard_d, read_sync_badge_reissue_guard_e
const uint16_t kPatches[] = {
    gen::kSite_read_ack_noti_read,
    gen::kSite_read_room_sync_seen_cursor,
    gen::kSite_read_badge_sync_seen_cursor,
};

bool ResolveChat() {
    const Site &s = gen::kSites[gen::kSite_read_chat_last_seen_getter];
    chatClass = objc_lookUpClass(s.cls);
    if (!chatClass) return false;
    idSel = sel_registerName(gen::kSites[gen::kSite_receipts_chat_id].selector);
    readSel = sel_registerName(gen::kSites[gen::kSite_read_chat_last_read_getter].selector);
    seenSel = sel_registerName(s.selector);
    Method idm = class_getInstanceMethod(chatClass, idSel), rm = class_getInstanceMethod(chatClass, readSel);
    if (!idm || !rm) return false;
    idImp = reinterpret_cast<CursorFn>(method_getImplementation(idm));
    readImp = reinterpret_cast<CursorFn>(method_getImplementation(rm));
    return true;
}

void ClearStore() {
    {
        std::lock_guard<std::mutex> lock(storeLock);
        storeRevision.fetch_add(1, std::memory_order_acq_rel);
        roomRevisions.Cleared();
        cache = [NSMutableDictionary new];
        writer.Changed();
    }
    Persist();  // empty -> the key is removed
    ownerAccount.store(0, std::memory_order_relaxed);
    SetStoredDictionary(kOwnerKey, nil);  // removed only when present
}

bool RevertPatches() {  // false: a patch could not be undone (round 2 B8)
    bool undone = true;
    for (uint16_t site : kPatches) undone = RevertInstruction(site) && undone;
    if (reissueReady)
        for (size_t i = 3; i < 6; ++i) undone = RevertInstruction(kReissue[i]) && undone;
    for (size_t i = 0; i < kResyncGuardCount; ++i)
        if (resyncGuardPlaced[i]) undone = RevertInstruction(kResyncGuard[i]) && undone;
    for (size_t i = 0; i < kReissueGuardCount; ++i)
        if (reissueGuardPlaced[i]) undone = RevertInstruction(kReissueGuard[i]) && undone;
    return undone;
}
}  // namespace

KTCV2_F17_BRIDGE(KTCV2F17SyncMessagesBridge, 0)
KTCV2_F17_BRIDGE(KTCV2F17SyncBadgeBridge, 1)

// Called by the bridges on whatever thread the app syncs from: atomics only.
extern "C" int64_t KTCV2F17SyncDecide(int32_t which, uintptr_t lr, int64_t cur, int64_t max) {
    if (which < 0 || which > 1) return max;
    const uintptr_t expected = syncReturn[which].load(std::memory_order_acquire);
    const uintptr_t second = which == 0 ? secondSyncReturn.load(std::memory_order_acquire) : 0;
    const uintptr_t from = StripReturn(reinterpret_cast<const void *>(lr));
    const bool automatic = (expected && from == expected) || (second && from == second);
    const bool on = active.load(std::memory_order_acquire);
    const int64_t out = which == 0 ? rd::SyncMessagesMax(automatic, on, cur, max) : rd::SyncBadgeMax(automatic, on, cur, max);
    if (automatic && on && !(syncSeen.fetch_or(1u << which) & (1u << which)))
        Log({{"f", "F17"}, {"ev", which == 0 ? "sync_messages" : "sync_badge"}, {"state", out != max ? 1 : 0}});
    // The first few automatic message syncs of a run, so a repeat of the same request shows in
    // the log (r17). Only which caller and whether the range was cut, never the cursors.
    if (which == 0 && automatic && on && syncCallLogs.fetch_add(1, std::memory_order_relaxed) < 12)
        Log({{"f", "F17"}, {"ev", "sync_call"}, {"state", (from == expected ? 1 : 2) + (out != max ? 10 : 0)}});
    return out;
}

namespace ktcv2::f17 {
bool Active() { return active.load(std::memory_order_acquire); }
uint64_t StoreRevision() { return storeRevision.load(std::memory_order_acquire); }
uint64_t Revision(int64_t room) {
    std::lock_guard<std::mutex> lock(storeLock);
    return roomRevisions.Get(room);
}
core::read::CursorEntry Load(int64_t room) {
    std::lock_guard<std::mutex> lock(storeLock);
    @autoreleasepool { return LoadLocked(room); }
}
void SaveConfirmed(int64_t room, int64_t seen, int64_t read, int64_t account) {
    if (room <= 0 || seen < 0 || read <= 0 || seen > read) return;
    {
        std::lock_guard<std::mutex> lock(storeLock);
        @autoreleasepool { SaveLocked(room, seen, read, true, account); }
    }
    Persist();
}
void NoteAccount(int64_t account) {
    if (!active.load(std::memory_order_acquire) || account <= 0 ||
        ownerAccount.exchange(account, std::memory_order_relaxed) == account) return;
    @autoreleasepool { SetStoredDictionary(kOwnerKey, @{@"account": @(account)}); }
}
bool ChatCursors(id chat, int64_t *room, int64_t *localSeen, int64_t *localRead) {
    if (!chatClass || !idImp || ![chat isKindOfClass:chatClass]) return false;
    if (room) *room = idImp(chat, idSel);
    if (localSeen) *localSeen = originalSeen ? originalSeen(chat, seenSel) : -1;
    if (localRead) *localRead = readImp(chat, readSel);
    return true;
}
void SetUpseenObserver(UpseenObserver observer) { upseenObserver = observer; }
}  // namespace ktcv2::f17

extern "C" ktcv2::InstallOutcome KTCV2Install_F17(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F17")];
    // OFF at launch: the saved cursors go first, whatever the site checks say (full audit
    // E-30, legacy clears before its own checks): a later repaired launch must not reuse
    // an old hidden cursor. Only the tweak's own defaults are touched.
    const bool on = Pref(PrefKey());
    if (!on) ClearStore();
    // C2: every range, call site and method verifies before anything is placed.
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    // The second caller's rows all verify (Ready) or are all placeholders here (Absent).
    const char *variantWhy = nullptr;
    const VariantState secondSync = CheckVariant(kSecondSync, 2, &variantWhy);
    if (secondSync == VariantState::Bad) return {false, variantWhy};
    const VariantState reissue = CheckVariant(kReissue, 6, &variantWhy);
    if (reissue == VariantState::Bad) return {false, variantWhy};
    // EX-RD6: every badge re-issue guard row verifies or is this version's placeholder.
    VariantState reissueGuards[kReissueGuardCount];
    for (size_t i = 0; i < kReissueGuardCount; ++i) {
        reissueGuards[i] = CheckVariant(&kReissueGuard[i], 1, &variantWhy);
        if (reissueGuards[i] == VariantState::Bad) return {false, variantWhy ? variantWhy : "reissue_guard"};
    }
    // EX-RD5: every resync guard row verifies or is this version's placeholder, before anything is placed.
    VariantState guards[kResyncGuardCount];
    for (size_t i = 0; i < kResyncGuardCount; ++i) {
        guards[i] = CheckVariant(&kResyncGuard[i], 1, &variantWhy);
        if (guards[i] == VariantState::Bad) return {false, variantWhy ? variantWhy : "resync_guard"};
    }
    if (!ResolveChat()) return {false, "classes"};
    if (!on) {
        Log({{"f", "F17"}, {"ev", "install"}, {"enabled", false}});
        return {true, nullptr};  // verified; applies after a relaunch with the switch ON (C6)
    }
    syncReturn[0].store(SiteAddress(gen::kSite_read_sync_messages_auto_call) + 4, std::memory_order_release);
    syncReturn[1].store(SiteAddress(gen::kSite_read_sync_badge_auto_call) + 4, std::memory_order_release);
    if (secondSync == VariantState::Ready)
        secondSyncReturn.store(SiteAddress(gen::kSite_read_sync_messages_auto_call_2) + 4, std::memory_order_release);
    seenReturns[0] = SiteAddress(gen::kSite_read_seen_route_by_force) + 4;
    seenReturns[1] = SiteAddress(gen::kSite_read_seen_route_room) + 4;
    seenReturns[2] = SiteAddress(gen::kSite_read_seen_route_badge) + 4;
    reissueReady = reissue == VariantState::Ready;
    if (reissueReady)
        for (int i = 0; i < 3; ++i) seenReturns[3 + i] = SiteAddress(kReissue[i]) + 4;
    // Hooks first, all pass-through while `active` is false; then the instruction
    // choices; only when all of it is in place does hiding switch on together.
    // The runtime publishes each original into its live slot before the swap, so a
    // concurrent first call never sees a null original (same rule as e26bb372).
    InstallOutcome r = HookObjC(gen::kSite_read_room_upseen_fired, reinterpret_cast<IMP>(&Upseen),
                                reinterpret_cast<IMP *>(&originalUpseen));
    if (!r.ok) return r;
    r = HookObjC(gen::kSite_read_chat_last_seen_getter, reinterpret_cast<IMP>(&LastSeen),
                 reinterpret_cast<IMP *>(&originalSeen));
    if (!r.ok) return r;
    r = HookFunction(gen::kSite_read_sync_messages_entry, reinterpret_cast<void *>(&KTCV2F17SyncMessagesBridge),
                     &KTCV2F17SyncOriginal[0]);
    if (!r.ok) return r;
    r = HookFunction(gen::kSite_read_sync_badge_entry, reinterpret_cast<void *>(&KTCV2F17SyncBadgeBridge),
                     &KTCV2F17SyncOriginal[1]);
    if (!r.ok) return r;
    for (size_t i = 0; i < 3 + (reissueReady ? 3 : 0); ++i) {
        r = PatchInstruction(i < 3 ? kPatches[i] : kReissue[i]);  // kReissue[3..5]: the cursor choices
        if (!r.ok) {
            if (!RevertPatches()) return {false, "rollback_incomplete"};  // round 2 B8
            return r;
        }
    }
    for (size_t i = 0; i < kResyncGuardCount; ++i) {
        if (guards[i] != VariantState::Ready) continue;
        resyncGuardPlaced[i] = true;  // RevertPatches undoes it, placed or not
        r = PatchInstruction(kResyncGuard[i]);
        if (!r.ok) {
            if (!RevertPatches()) return {false, "rollback_incomplete"};
            return r;
        }
    }
    for (size_t i = 0; i < kReissueGuardCount; ++i) {
        if (reissueGuards[i] != VariantState::Ready) continue;
        reissueGuardPlaced[i] = true;  // RevertPatches undoes it, placed or not
        r = PatchInstruction(kReissueGuard[i]);
        if (!r.ok) {
            if (!RevertPatches()) return {false, "rollback_incomplete"};
            return r;
        }
    }
    {  // EX-RD4 owner estimate (exact positive integer only)
        id saved = StoredDictionary(kOwnerKey)[@"account"];
        const rd::StoredNumber n = [saved isKindOfClass:NSNumber.class] && !IsBool(saved) ? Exact(saved) : rd::StoredNumber{};
        ownerAccount.store(n.exact && n.value > 0 ? n.value : 0, std::memory_order_relaxed);
    }
    active.store(true, std::memory_order_release);
    CountRun("F17");
    Log({{"f", "F17"}, {"ev", "install"}, {"enabled", true}, {"ok", true}});
    return {true, nullptr};
}
