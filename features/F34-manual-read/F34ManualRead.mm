// F34 수동 읽음 보내기 (SPEC F34, EX-MAN1..6, EX-RD2, C2, C7, C10 call/closure rule).
// Glue only. Rules: core/manual_read_machine (states, reason codes, plan).
//   Button: "읽음 보내기" in the room's navigation bar, beside the native items
//   (never an overlay, EX-MAN6), shown while this room has a read newer than its saved
//   baseline. Tap -> confirmation -> one native LocoClient.syncBadge(room, cur=max=the
//   visible confirmed row, count 0, nil completion) through the shared addressor.
//   Its request passes the relay thunk on the same thread; the relay bridge checks the
//   exact request and swaps in our completion and Swift context. An OK response saves
//   the confirmed baseline (F17 store, EX-RD2) and clears the button. Timeout 20 s:
//   one retry with the same cursor for a user read; a late OK still succeeds (EX-MAN2).
// Main thread only, except the relay decision (caller thread) and the response hop.
#import "KTCV2Runtime.h"
#import "F34Internal.h"
#import "F34Bridge.h"
#import "../F17-hide-read/F17Internal.h"
#import "../F18-clear-badges/F18Internal.h"
#import "../F12-deleted-messages/F12Internal.h"
#import <objc/message.h>
#include <atomic>
#include <cstring>
#include "../../core/manual_read_machine.hpp"

void *KTCV2F34RelayOriginal = nullptr;
extern "C" int32_t KTCV2F34RequestMatches(const void *, int64_t, int64_t, int64_t);
extern "C" int32_t KTCV2F34RequestIsRoomSyncBadge(const void *, int64_t);
extern "C" int64_t KTCV2F34RequestSyncBadgeRoom(const void *);
extern "C" int32_t KTCV2F34ResponseAccepted(const void *);
extern "C" void *KTCV2F34ContextCreate(uint32_t);
extern "C" int32_t KTCV2F34DiagCell(const void *, int64_t, char *, long);
extern "C" int32_t KTCV2F34RowDeleteState(const void *, int64_t, int64_t *);
extern "C" int32_t KTCV2F34OutboxRow(const void *);
extern "C" void KTCV2F34ContextRelease(const void *);
extern "C" uint32_t KTCV2F34ContextGeneration(const void *);

KTCV2_F34_BRIDGE(KTCV2F34RelayBridge)

namespace {
using namespace ktcv2;
namespace mr = ktcv2::core::manual;
using AppearFn = void (*)(id, SEL, BOOL);

bool ready = false;
const uint16_t kOutlined[] = {gen::kSite_read_loco_client_once_check, gen::kSite_read_sync_badge_relay_thunk,
                              gen::kSite_read_sync_badge_completion_box, gen::kSite_read_room_manager_shared_body,
                              gen::kSite_read_room_current_chat_room_id_body};
KTCV2F34SyncBadge syncBadge = nullptr;
KTCV2F34SharedAddress sharedAddress = nullptr;
AppearFn originalAppear = nullptr;
SEL lastSel = nullptr;  // Chat.lastMessageID (unread.chat.last_message_getter)
Class baseClass = Nil, managerClass = Nil, tableClass = Nil, contentClass = Nil, surfaceClass = Nil, chatClass = Nil;
mr::Machine machine;
const void *kItemKey = &kItemKey, *kPollKey = &kPollKey, *kAlertKey = &kAlertKey, *kFloorKey = &kFloorKey,
           *kAlertReadKey = &kAlertReadKey, *kSeenTargetKey = &kSeenTargetKey;
unsigned pollGeneration = 0;
__weak UIViewController *confirmingRoom = nil;  // inside the confirmation handler only
int64_t confirmingTarget = 0;                    // the row visible when the button was tapped (EX-MAN4)
__weak UIViewController *sendingRoom = nil;
// Deep review L6 (12/04): the room's Chat object of the request in flight, so a late OK
// still reaches F18's badge clear after the room screen is gone (weak: never kept alive).
__weak id sendingChat = nil;
int64_t sendingChatRoom = 0;  // main thread
uint32_t sendingChatGeneration = 0;  // Codex review-lows r1 #3: the request this Chat belongs to
bool ownSentRows = false;
std::atomic<int64_t> knownAccount{0};  // F35 installed: own confirmed bottom rows move the baseline

// Set on the main thread around our own syncBadge call; read by the relay decision
// on the same thread (the request passes the relay synchronously).
struct Creating { bool on = false, seen = false, matched = false; int64_t room = 0, cur = 0; void *ctx = nullptr; };
thread_local Creating creating;

id Send0(id o, const char *sel) { return o ? reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(o, sel_registerName(sel)) : nil; }
BOOL SendB(id o, const char *sel) { return o && reinterpret_cast<BOOL (*)(id, SEL)>(objc_msgSend)(o, sel_registerName(sel)); }

id Stored(id o, const char *name) {
    void *p = o ? KTCV2F34StoredObject((__bridge const void *)o, name) : nullptr;
    return p ? (__bridge_transfer id)p : nil;
}

// EX-MAN9: the room's newest message through the verified Chat.lastMessageID getter
// only (the object's class must resolve it to exactly the reviewed IMP), else 0.
int64_t LatestRow(id chat) {
    if (!chat || !lastSel) return 0;
    Method m = class_getInstanceMethod(object_getClass(chat), lastSel);
    if (!m || reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<const void *>(method_getImplementation(m)),
                                                         ptrauth_key_function_pointer)) !=
                  SiteAddress(gen::kSite_unread_chat_last_message_getter))
        return 0;
    return reinterpret_cast<int64_t (*)(id, SEL)>(objc_msgSend)(chat, lastSel);
}

// Why a room shows no button: one log line per stage per run (C7: codes only).
void Stage(const char *why) {
    static std::atomic<unsigned> logged{0};
    if (logged.fetch_add(1, std::memory_order_relaxed) < 40)
        Log({{"f", "F34"}, {"ev", "pending"}, {"ok", false}, {"reason", why}});
}

NSString *FailureText(mr::Reason r) {
    switch (r) {
        case mr::Reason::Busy: return @"이미 읽음 상태를 보내는 중입니다.";
        case mr::Reason::Unavailable: return @"이 버전에서는 수동 읽음을 쓸 수 없습니다.";
        case mr::Reason::NothingPending: return @"보낼 새 읽음이 없습니다.";
        case mr::Reason::CursorOrder: return @"읽음 위치를 확인하지 못했습니다. 방을 다시 열어 주세요.";
        case mr::Reason::RoomChanged: return @"열린 방이 바뀌었습니다. 다시 시도해 주세요.";
        case mr::Reason::NoClient: return @"서버 연결이 준비되지 않았습니다. 잠시 후 다시 시도해 주세요.";
        case mr::Reason::RequestRejected: return @"요청 형식을 확인하지 못해 보내지 않았습니다.";
        case mr::Reason::NotStarted: return @"요청이 시작되지 않았습니다. 다시 시도해 주세요.";
        case mr::Reason::Unverified: return @"요청이 전송됐을 수 있지만 결과를 확인하지 못했습니다.";
        case mr::Reason::ServerRejected: return @"서버가 읽음 요청을 거절했습니다.";
        case mr::Reason::Timeout: return @"서버 응답이 없습니다. 연결을 확인한 뒤 다시 시도해 주세요.";
        default: return @"전송 성공을 확인하지 못했습니다.";
    }
}

void ShowFailure(UIViewController *vc, mr::Reason why, int64_t read = 0) {
    if (!vc.isViewLoaded || !vc.view.window || vc.presentedViewController) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"읽음 상태를 보내지 못했습니다"
        message:[FailureText(why) stringByAppendingString:@" 읽음 상태 숨김은 유지됩니다."]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:nil]];
    objc_setAssociatedObject(vc, kAlertKey, a, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(vc, kAlertReadKey, @(read), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [vc presentViewController:a animated:YES completion:nil];
}

// Only the alert of that same operation (same room screen, same approved read).
void DismissFailure(UIViewController *vc, int64_t read) {
    if ([objc_getAssociatedObject(vc, kAlertReadKey) longLongValue] != read) return;
    UIAlertController *a = objc_getAssociatedObject(vc, kAlertKey);
    objc_setAssociatedObject(vc, kAlertKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (a && vc.presentedViewController == a && !a.isBeingDismissed) [vc dismissViewControllerAnimated:YES completion:nil];
}

// EX-MAN3: the native current room ID proves the active room; right after a fast
// re-entry the previous screen may have cleared it (nil): then only the room screen
// UIKit shows on top of its navigation stack counts.
bool ActiveRoom(UIViewController *vc, int64_t room, bool confirming) {
    id current = Send0(Send0(managerClass, "shared"), "currentChatRoomID");
    if ([current isKindOfClass:NSNumber.class]) return [current longLongValue] == room;
    if (current) return false;
    UINavigationController *nav = vc.navigationController;
    return vc.isViewLoaded && vc.view.window && !vc.isMovingFromParentViewController && !vc.isBeingDismissed && nav &&
           nav.topViewController == vc && (confirming || f34::TopRoom() == vc) && f34::RoomId(f34::ChatOf(vc)) == room;
}

// The newest confirmed row (EX-MAN1) among the rows the table view really shows,
// below `below` when given. A failed/unsent own row at the bottom is skipped, so the
// confirmed row above it is the target (EX-MAN5). Only rows inside the visible area
// (bounds minus the content insets, i.e. not under the input bar) count.
int64_t NewestVisibleRow(id table, int64_t room, bool *mine) {
    UITableView *list = Stored(table, "$__lazy_storage_$_chattingTableView");
    if (![list isKindOfClass:UITableView.class] || !list.window) { Stage("list"); return 0; }
    if (list.hasUncommittedUpdates) { Stage("updating"); return 0; }
    const CGRect visible = UIEdgeInsetsInsetRect(list.bounds, list.adjustedContentInset);
    NSArray *paths = [[list indexPathsForVisibleRows] sortedArrayUsingSelector:@selector(compare:)];
    bool passedOutbox = false;
    for (NSIndexPath *path in paths.reverseObjectEnumerator) {
        UITableViewCell *cell = [list cellForRowAtIndexPath:path];
        if (!cell || !cell.window || cell.hidden || cell.alpha <= 0.01) continue;  // detached: legacy skips
        const CGRect frame = [cell convertRect:cell.bounds toView:list];
        if (!CGRectIntersectsRect(visible, frame)) continue;
        id message = Stored(Stored(Stored(cell, "coordinator"), "chatSubmenuHandler"), "message");
        const int64_t t = message ? KTCV2F34MessageTarget((__bridge const void *)message, room) : 0;
        if (t > 0) {
            if (mine) {
                const int64_t me = f34::MyUserID(table);
                *mine = me > 0 && KTCV2F34MessageAuthor((__bridge const void *)message) == me;
            }
            return t;
        }
        static std::atomic<unsigned> diag{0};
        if (diag.fetch_add(1, std::memory_order_relaxed) < 12) {
            char name[96] = {0};
            const int code = KTCV2F34DiagCell((__bridge const void *)cell, room, name, sizeof(name));
            Log({{"f", "F34"}, {"ev", "row"}, {"status", code}, {"reason", name}});
        }
        // Legacy (lastShowingMessage, full audit round 4 D-34): the bottom message is the
        // target, or a failed/unsent own row (EX-MAN5) whose nearest confirmed row above
        // is. Any other non-target message at the bottom (a shared thread reply in an
        // open chat, a feed/system message) means no target; above an outbox row
        // ineligible rows are passed (legacy BeforeOutbox). A cell with no message (date
        // line) is not a message.
        if (message && !passedOutbox) {
            if (!KTCV2F34OutboxRow((__bridge const void *)message)) { Stage("ineligible"); return 0; }
            passedOutbox = true;
        }
    }
    Stage("scan");
    return 0;
}

// The confirmed row actually visible at the bottom of the active room (EX-MAN1).
// EX-MAN9: scrolled up (not at the bottom), the newest row this visit already showed at
// the bottom is returned and `held` is set; Plan then extends a held row to the room's
// newest message (12/06: a message that arrives while scrolled up shows the
// button at once). WatchOwnDeletes (EX-MAN7) keeps the held row only.
int64_t VisibleTarget(UIViewController *vc, int64_t room, bool confirming, bool *mine = nullptr,
                      bool *held = nullptr) {
    if (room <= 0 || !vc.isViewLoaded || !vc.view.window) { Stage("window"); return 0; }
    if (!confirming && vc.presentedViewController) { Stage("presented"); return 0; }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { Stage("inactive"); return 0; }
    if (!ActiveRoom(vc, room, confirming)) { Stage("room"); return 0; }
    id table = f34::TableOf(vc);
    if (!table) { Stage("table"); return 0; }
    // The user is at the bottom when the app says so: its own isScrollOnBottom (verified
    // site; remaining distance within 20% of the table height), as legacy decides
    // (full audit round 3 D-35; v2's earlier 12-point geometry is only logged now).
    UITableView *list = Stored(table, "$__lazy_storage_$_chattingTableView");
    if (![list isKindOfClass:UITableView.class]) { Stage("list"); return 0; }
    const UIEdgeInsets inset = list.adjustedContentInset;
    const CGFloat end = list.contentOffset.y + list.bounds.size.height - inset.bottom;
    const bool geometric = end >= list.contentSize.height - 12.0;
    const bool appFlag = SendB(table, "isScrollOnBottom");
    const bool atBottom = appFlag;
    static std::atomic<unsigned> bottomLogs{0};
    if (geometric != appFlag && bottomLogs.fetch_add(1, std::memory_order_relaxed) < 6)
        Log({{"f", "F34"}, {"ev", "bottom"}, {"state", (geometric ? 1 : 0) | (appFlag ? 2 : 0)}});
    if (!atBottom) {
        static std::atomic<unsigned> geometryLogs{0};  // lab diagnosis: geometry numbers only (C7)
        if (geometryLogs.fetch_add(1, std::memory_order_relaxed) < 6) {
            const CGAffineTransform t = list.transform;
            char g[160];
            snprintf(g, sizeof g, "y=%.0f h=%.0f ch=%.0f it=%.0f ib=%.0f td=%.0f win=%d app=%d rows=%ld",
                     list.contentOffset.y, list.bounds.size.height, list.contentSize.height, inset.top, inset.bottom,
                     t.d, list.window ? 1 : 0, appFlag ? 1 : 0,
                     list.numberOfSections ? (long)[list numberOfRowsInSection:list.numberOfSections - 1] : -1L);
            Log({{"f", "F34"}, {"ev", "geometry"}, {"reason", g}});
        }
        Stage("bottom");
        const int64_t seen = [objc_getAssociatedObject(vc, kSeenTargetKey) longLongValue];
        if (seen > 0 && held) *held = true;
        return seen > 0 ? seen : 0;
    }
    const int64_t visible = NewestVisibleRow(table, room, mine);
    // EX-MAN7: the highest row this visit showed at the bottom (legacy
    // RememberObservedManualReadTarget), the ceiling of a later own-delete read.
    if (visible > [objc_getAssociatedObject(vc, kSeenTargetKey) longLongValue])
        objc_setAssociatedObject(vc, kSeenTargetKey, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return visible;
}

struct Pending { bool ok = false; int64_t room = 0, seen = 0, read = 0, visible = 0, account = 0; };

// `ceiling`: the row the user approved (EX-MAN4); a row that arrived during the
// confirmation is never acknowledged by it.
Pending Plan(UIViewController *vc, bool confirming, int64_t actionTarget = 0, int64_t ceiling = 0) {
    Pending p;
    if (!f17::Active()) return p;
    id chat = f34::ChatOf(vc);
    int64_t room = 0, seen = -1, read = -1;
    if (!f17::ChatCursors(chat, &room, &seen, &read) || room <= 0 || seen < 0 || read < 0) { Stage("chat"); return p; }
    // EX-RD4: this screen's account; another account's saved cursor is not this room's baseline.
    const int64_t me = std::max<int64_t>(f34::MyUserID(f34::TableOf(vc)), 0);
    // An action (reaction) supplies its own proved row; otherwise the visible bottom row.
    bool mine = false, held = false;
    int64_t visible = actionTarget > 0 ? (ActiveRoom(vc, room, true) ? actionTarget : 0)
                                       : VisibleTarget(vc, room, confirming, &mine, &held);
    if (held) visible = std::max(visible, LatestRow(chat));  // EX-MAN9: up to the newest message
    // F35: the newest confirmed row at the bottom is my own sent message. Sending it was
    // the native read acknowledgement (the app's send path does not always pass the ObjC
    // sent transition: the direct Swift caller, sites.json), so it is the new baseline; no request.
    // Only a row that appeared during this visit counts (B2): the first bottom row seen
    // on this screen is the floor, so an old own message never becomes a confirmed cursor.
    if (!confirming && actionTarget <= 0 && visible > 0 && !held) {  // EX-MAN9: a held row is no new bottom row
        NSNumber *floor = objc_getAssociatedObject(vc, kFloorKey);
        if (!floor) {
            objc_setAssociatedObject(vc, kFloorKey, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else if (mine && ownSentRows && visible > floor.longLongValue && f17::LoadFor(room, me, read).present) {
            if (f34::SaveBaseline(room, visible, visible, me)) {
                Log({{"f", "F35"}, {"ev", "own_sent"}, {"ok", true}, {"state", 1}});
                f18::ClearAfterAcknowledged(chat, room, visible);  // C-36/D-37/E-49
            }
            Stage("own_sent");
            return p;
        } else if (!mine && visible > floor.longLongValue) {
            // The floor follows the newest bottom row that is not ours, so an own row only
            // counts when it lands right after what this visit already saw (B2).
            objc_setAssociatedObject(vc, kFloorKey, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    if (!visible && confirming && confirmingTarget > 0 && ActiveRoom(vc, room, true)) visible = confirmingTarget;  // EX-MAN4
    if (ceiling > 0 && visible > ceiling) visible = ceiling;
    const core::read::CursorEntry e = f17::LoadFor(room, me, read);  // EX-RD4 (local read, before the clamp below)
    if (visible <= 0) { Stage("visible"); return p; }
    if (!e.present || e.read < 0) { Stage("baseline"); return p; }
    seen = std::min(seen, visible);
    read = std::min(read, visible);
    // An unconfirmed capture may already hold the advanced local read; the observed
    // server seen cursor is then the baseline (legacy 26.10.x rule).
    const int64_t baseRead = !e.confirmed && e.seen >= 0 && e.read > e.seen && visible > e.seen ? e.seen : e.read;
    const mr::Target t = mr::Plan(seen, read, visible, e.seen, baseRead, e.confirmed);
    if (!t.ok) { Stage("plan"); return p; }
    p.read = std::min(t.read, visible);
    p.seen = std::min(t.seen, p.read);
    if (p.read <= std::max(e.seen, baseRead)) { Stage("bounded"); return p; }
    p.ok = true; p.room = room; p.visible = visible; p.account = me;
    return p;
}

void Dispatched(UIViewController *vc, uint32_t id);

void Timeout(__weak UIViewController *weakVc, uint32_t id, uint32_t g) {
    UIViewController *vc = weakVc;
    int64_t room = 0, seen = 0, read = 0; bool automatic = false;
    if (!machine.Lookup(g, &room, &seen, &read, &automatic)) return;
    if (vc && f34::RoomId(f34::ChatOf(vc)) != room) vc = nil;
    void **client = sharedAddress ? sharedAddress() : nullptr;
    bool retry = !automatic && f17::Active() && client && *client && vc;
    if (retry) {  // the user still sees what was approved (EX-MAN9: or is scrolled up in that room)
        bool held = false;
        int64_t shown = VisibleTarget(vc, room, false, nullptr, &held);
        if (held) shown = std::max(shown, LatestRow(f34::ChatOf(vc)));
        retry = shown >= read;
    }
    const mr::Machine::OnTimeout action = machine.Timeout(g, retry);
    if (action == mr::Machine::OnTimeout::Ignore) return;
    Log({{"f", "F34"}, {"ev", "timeout"}, {"state", action == mr::Machine::OnTimeout::Retry ? 1 : 0}});
    if (action == mr::Machine::OnTimeout::Retry) {
        Dispatched(vc, id);
        // full audit D-41: the retry may fail to start (native request ID 0, no client):
        // the operation is then Failed(timeout) and the user gets the same alert.
        if (machine.phase() != mr::Phase::Failed || machine.Room() != room) return;
    }
    Log({{"f", "F34"}, {"ev", "result"}, {"ok", false}, {"reason", unsigned(machine.reason())}});
    if (vc) { f34::Refresh(vc); if (!automatic) ShowFailure(vc, machine.reason(), read); }
}

// One native attempt for the current operation (first send or the single retry).
void Dispatched(UIViewController *vc, uint32_t id) {
    const uint32_t g = machine.Send(id);
    int64_t room = 0, seen = 0, read = 0; bool automatic = false;
    void **client = sharedAddress ? sharedAddress() : nullptr;
    if (!g || !machine.Lookup(g, &room, &seen, &read, &automatic) || !client || !*client) {
        if (g) machine.Dispatched(g, false, 0);
        return;
    }
    sendingChat = vc ? f34::ChatOf(vc) : nil;  // L6
    sendingChatRoom = sendingChat ? room : 0;
    sendingChatGeneration = sendingChat ? g : 0;
    void *ctx = KTCV2F34ContextCreate(g);
    creating = {true, false, false, room, std::max(seen, read), ctx};
    const uint32_t requestId = syncBadge(room, creating.cur, creating.cur, 0, nullptr, nullptr, *client);
    const bool matched = creating.matched;
    creating = {};
    KTCV2F34ContextRelease(ctx);  // the native send holds its own reference
    const mr::Reason why = machine.Dispatched(g, matched, requestId);
    Log({{"f", "F34"}, {"ev", "request"}, {"ok", why == mr::Reason::None}, {"state", matched ? 1 : 0},
         {"reason", unsigned(why)}});
    if (why != mr::Reason::None) return;
    __weak UIViewController *weakVc = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ Timeout(weakVc, id, g); });
}

mr::Reason SendRead(UIViewController *vc, int64_t approvedRoom, int64_t approvedRow) {
    if (!ready || !syncBadge || !sharedAddress) return mr::Reason::Unavailable;
    const uint32_t id = machine.Begin(false);
    if (!id) return mr::Reason::Busy;
    auto reject = [&](mr::Reason why) {
        machine.Fail(id, why);
        Log({{"f", "F34"}, {"ev", "preflight"}, {"ok", false}, {"reason", unsigned(why)}});
        return why;
    };
    const Pending p = Plan(vc, true, 0, approvedRow);
    if (!p.ok) return reject(mr::Reason::NothingPending);
    if (approvedRoom > 0 && p.room != approvedRoom) return reject(mr::Reason::RoomChanged);
    if (!ActiveRoom(vc, p.room, true)) return reject(mr::Reason::RoomChanged);
    void **client = sharedAddress();
    if (!client || !*client) return reject(mr::Reason::NoClient);
    if (!machine.SetTarget(id, p.room, p.seen, p.read, p.account)) return reject(mr::Reason::CursorOrder);
    sendingRoom = vc;
    Dispatched(vc, id);
    return machine.phase() == mr::Phase::Failed ? machine.reason() : mr::Reason::None;
}

// L6: the Chat the acknowledgement of request `g` clears through: the open room screen's,
// else the one captured for this very request (Codex review-lows r1 #3: never one a later
// request, e.g. another account with the same room id, left in the slot).
id AckChat(UIViewController *vc, int64_t room, uint32_t g) {
    if (vc) return f34::ChatOf(vc);
    return sendingChatRoom == room && sendingChatGeneration == g ? (id)sendingChat : nil;
}

void Finish(uint32_t g, bool accepted) {
    int64_t room = 0, seen = 0, read = 0; bool automatic = false;
    const bool known = machine.Lookup(g, &room, &seen, &read, &automatic);
    const int64_t account = machine.Account(g);  // EX-RD4: the account the read was planned for
    const mr::Machine::Response r = machine.OnResponse(g, accepted);
    UIViewController *vc = sendingRoom;
    if (r == mr::Machine::Response::Ignore || !known) return;
    if (vc && f34::RoomId(f34::ChatOf(vc)) != room) vc = nil;  // a later operation's room: leave its UI alone
    if (r == mr::Machine::Response::Failed) {
        Log({{"f", "F34"}, {"ev", "result"}, {"ok", false}, {"reason", unsigned(machine.reason())}});
        if (vc) { f34::Refresh(vc); if (!automatic) ShowFailure(vc, machine.reason(), read); }
        return;
    }
    f34::SaveBaseline(room, seen, read, account);
    // Full audit C-36/D-37/E-49: the list badge goes to 0 now, as legacy (F18 decides;
    // a no-op unless F18 is installed and `read` reaches the room's last message).
    // Deep review L6: without the screen, the request's own Chat object (same room); F18
    // re-checks the room id and that `read` reaches the last message before clearing.
    id chat = AckChat(vc, room, g);
    if (chat) f18::ClearAfterAcknowledged(chat, room, read);
    else Log({{"f", "F34"}, {"ev", "clear_ack"}, {"ok", false}, {"reason", "no_chat"}});
    const bool late = r == mr::Machine::Response::LateSucceeded;
    Log({{"f", "F34"}, {"ev", "result"}, {"ok", true}, {"state", late ? 1 : 0}});
    if (vc) { if (late) DismissFailure(vc, read); f34::Refresh(vc); }
}

void Tapped(UIViewController *vc) {
    const Pending p = Plan(vc, false);
    if (!vc || machine.Busy() || !p.ok) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"읽음 상태 보내기"
        message:@"이 방에서 현재까지 읽은 메시지를 상대방에게 읽음으로 표시합니다." preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIViewController *weakVc = vc;
    const int64_t room = p.room, target = p.visible;
    [a addAction:[UIAlertAction actionWithTitle:@"읽음 보내기" style:UIAlertActionStyleDefault handler:^(UIAlertAction *) {
        UIViewController *room_ = weakVc;
        if (!room_) return;
        confirmingRoom = room_; confirmingTarget = target;
        const mr::Reason why = SendRead(room_, room, target);
        confirmingRoom = nil; confirmingTarget = 0;
        if (why != mr::Reason::None) ShowFailure(room_, why);
        f34::Refresh(room_);
    }]];
    [vc presentViewController:a animated:YES completion:nil];
}

bool NavigationUsable(UIViewController *vc) {
    UINavigationController *nav = vc.navigationController;
    return nav && !nav.navigationBarHidden && nav.topViewController == vc && nav.navigationBar.window &&
           nav.navigationBar.topItem == vc.navigationItem;
}

UIBarButtonItem *Item(UIViewController *vc) {
    UIBarButtonItem *item = objc_getAssociatedObject(vc, kItemKey);
    if (item) return item;
    __weak UIViewController *weakVc = vc;
    UIButtonConfiguration *c = [UIButtonConfiguration tintedButtonConfiguration];
    c.title = @"읽음 보내기";
    c.contentInsets = NSDirectionalEdgeInsetsMake(0, 12, 0, 12);
    c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:[UIAction actionWithHandler:^(UIAction *) { Tapped(weakVc); }]];
    b.accessibilityLabel = @"읽음 상태 보내기";
    b.accessibilityIdentifier = @"KTCManualReadButton";
    [b sizeToFit];
    item = [[UIBarButtonItem alloc] initWithCustomView:b];
    objc_setAssociatedObject(vc, kItemKey, item, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return item;
}

// EX-MAN7 (option B, no C10 change): one of my own confirmed rows this screen showed live
// turns deleted (delete for everyone, from this device or my other one while the room is
// open): one automatic read up to the newest row this screen shows, no retry, no alert.
mr::OwnDeleteWatch ownDeletes;
__weak UIViewController *ownDeletesVc = nil;
// Recheck 11 (2): F12 ON can show an own row that is stored deleted as a live row; a
// reload with its stored type would look like a new deletion. A row F12 projected
// (f12::Projected, 4c6334e9) is never "seen live".

void WatchOwnDeletes(UIViewController *vc) {
    if (vc != ownDeletesVc) { ownDeletes.Reset(); ownDeletesVc = vc; }
    if (!f17::Active() || !vc.isViewLoaded || !vc.view.window) return;
    id table = f34::TableOf(vc);
    const int64_t room = f34::RoomId(f34::ChatOf(vc)), me = f34::MyUserID(table);
    UITableView *list = Stored(table, "$__lazy_storage_$_chattingTableView");
    if (room <= 0 || me <= 0 || ![list isKindOfClass:UITableView.class] || !list.window) return;
    bool due = false;
    for (UITableViewCell *cell in list.visibleCells) {
        if (!cell.window || cell.hidden) continue;
        id message = Stored(Stored(Stored(cell, "coordinator"), "chatSubmenuHandler"), "message");
        int64_t logId = 0;
        int32_t state = message ? KTCV2F34RowDeleteState((__bridge const void *)message, room, &logId) : -1;
        if (state < 0) continue;
        // F12 ON: ~250 ms after my delete, F12's EX-DEL12 live copy replaces the cell model
        // with a display-type row (state 0) and also registers it as projected; a live
        // deletion wins (independent review; Codex exdb6-3 B). Any other projected row is
        // stored deleted but shown live: skipped, never "seen live". A row deleted or
        // live-copied before this visit saw it live still cannot fire (OwnDeleteWatch).
        if (f12::LiveDeleted(room, logId)) state = 1;
        else if (f12::Projected(room, logId)) continue;
        const bool own = KTCV2F34MessageAuthor((__bridge const void *)message) == me;
        due = ownDeletes.Observe(logId, own, state == 1) || due;
    }
    if (!due) return;
    // Legacy ceiling: max(the highest row this visit showed, the row shown now). With
    // neither (never at the bottom this visit) nothing is sent, as in legacy.
    const int64_t now = VisibleTarget(vc, room, false);
    const int64_t ceiling = std::max<int64_t>(now, [objc_getAssociatedObject(vc, kSeenTargetKey) longLongValue]);
    const int why = ceiling > 0 ? f34::SendAutomatic(vc, room, ceiling) : int(mr::Reason::NothingPending);
    Log({{"f", "F34"}, {"ev", "own_delete"}, {"ok", why == 0}, {"reason", unsigned(why)}});
}

void Poll(__weak UIViewController *weakVc, unsigned generation) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        UIViewController *vc = weakVc;
        if (!vc || [objc_getAssociatedObject(vc, kPollKey) unsignedIntValue] != generation) return;
        if (!vc.isViewLoaded || !vc.view.window) {
            objc_setAssociatedObject(vc, kPollKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        f34::Refresh(vc);
        WatchOwnDeletes(vc);
        Poll(weakVc, generation);
    });
}

void Appear(id self, SEL cmd, BOOL animated) {
    originalAppear(self, cmd, animated);
    if (!ready || ![self isKindOfClass:baseClass]) return;
    UIViewController *vc = self;
    LogOnce("F34.appear", {{"f", "F34"}, {"ev", "appear"}, {"ok", true}});
    // The account behind this room screen (verified getter), refreshed on every room
    // appearance so a changed account replaces the old one (F15 EX-UNR2, B6).
    // A failed observation clears it: no account rather than a stale one (Codex round 4 D10).
    const int64_t account = std::max<int64_t>(f34::MyUserID(f34::TableOf(vc)), 0);
    knownAccount.store(account, std::memory_order_relaxed);
    f17::NoteAccount(account);  // EX-RD4 owner estimate (0 is ignored)
    // A new visit (or a restored/reused screen) starts a new floor: only an own row that
    // appears after this appearance's first bottom row counts as a send (Codex round 3 B2).
    objc_setAssociatedObject(vc, kFloorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ownDeletes.Reset(); ownDeletesVc = vc;  // EX-MAN7: a new visit
    objc_setAssociatedObject(vc, kSeenTargetKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    f34::Refresh(vc);
    if (!objc_getAssociatedObject(vc, kPollKey)) {
        const unsigned g = ++pollGeneration;
        objc_setAssociatedObject(vc, kPollKey, @(g), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Poll(vc, g);
    }
}

void OnUpseen(id) {
    dispatch_async(dispatch_get_main_queue(), ^{ if (UIViewController *vc = f34::TopRoom()) f34::Refresh(vc); });
}

const char *Resolve() {
    baseClass = objc_lookUpClass(gen::kSites[gen::kSite_read_room_view_did_appear].cls);
    managerClass = objc_lookUpClass(gen::kSites[gen::kSite_read_room_manager_shared].cls);
    tableClass = objc_lookUpClass(gen::kSites[gen::kSite_read_table_is_scroll_on_bottom].cls);
    contentClass = objc_lookUpClass("_TtC9KakaoTalk32ChattingMessageContentController");
    surfaceClass = objc_lookUpClass("_TtC9KakaoTalk20ChattingTableSurface");
    chatClass = objc_lookUpClass("Chat");
    lastSel = sel_registerName(gen::kSites[gen::kSite_unread_chat_last_message_getter].selector);
    // 25.11.3 (iOS 16) has neither the content controller nor the surface: the room keeps
    // its table controller directly (TableOf). One without the other is an unknown layout.
    if (!baseClass || !managerClass || !tableClass || !chatClass || (contentClass == Nil) != (surfaceClass == Nil))
        return "classes";
    syncBadge = reinterpret_cast<KTCV2F34SyncBadge>(SiteFunction(gen::kSite_read_sync_badge_entry));
    sharedAddress = reinterpret_cast<KTCV2F34SharedAddress>(SiteFunction(gen::kSite_read_loco_client_shared_address));
    return syncBadge && sharedAddress ? nullptr : "functions";
}
}  // namespace

// Relay decision (caller thread). 0: forward (fn/ctx possibly ours), 1: refuse ours.
// Identity is the call and syncBadge's own completion fn, not the payload (EX-MAN8):
// the native syncBadge we call sends exactly one request through this relay on this
// thread before it returns, with read.sync_badge.completion_thunk as its completion. It goes out only when its payload is
// exactly the approved request (our room, cur = max = the approved row, count 0);
// anything unreadable or different is refused, never sent. Entries outside our call,
// and any later entry inside it, pass unchanged.
extern "C" int32_t KTCV2F34RelayDecide(void *request, void **fn, void **ctx) {
    if (!creating.on || creating.seen) return 0;
    // Identity first (Codex round 3 A2/B1): syncBadge's request reaches the relay with its
    // own completion fn (read.sync_badge.completion_thunk, passed through by the relay
    // thunk). Any other entry, even inside our call, passes untouched and keeps the slot.
    const uintptr_t fnAt = reinterpret_cast<uintptr_t>(
        ptrauth_strip(reinterpret_cast<const void *>(*fn), ptrauth_key_function_pointer));
    if (!fnAt || fnAt != SiteAddress(gen::kSite_read_sync_badge_completion_thunk)) return 0;
    // A syncBadge request for another room (a nested native call on this thread) is not
    // ours either and passes untouched (Codex round 4 A2/B1). A request whose room cannot
    // be read at all is still taken as ours and refused below (never sent unverified).
    const int64_t room = KTCV2F34RequestSyncBadgeRoom(request);
    if (room > 0 && room != creating.room) return 0;
    creating.seen = true;
    if (KTCV2F34RequestMatches(request, creating.room, creating.cur, creating.cur) != 1) {
        Log({{"f", "F34"}, {"ev", "relay"}, {"ok", false},
             {"reason", KTCV2F34RequestIsRoomSyncBadge(request, creating.room) == 1 ? "request_shape" : "request_model"}});
        return 1;
    }
    creating.matched = true;
    // syncBadge was given a nil completion; its own completion thunk only calls that
    // optional (read.sync_badge.completion_thunk), so replacing it changes nothing else.
    *fn = reinterpret_cast<void *>(&KTCV2F34Response);
    *ctx = creating.ctx;
    return 0;
}

extern "C" __attribute__((swiftcall)) void KTCV2F34Response(void *response, void *error,
                                                           void *context __attribute__((swift_context))) {
    @autoreleasepool {  // a native network thread
        const uint32_t g = KTCV2F34ContextGeneration(context);
        const bool accepted = !error && KTCV2F34ResponseAccepted(response) == 1;
        dispatch_async(dispatch_get_main_queue(), ^{ Finish(g, accepted); });
    }
}

namespace ktcv2::f34 {
bool Ready() { return ready; }
void EnableOwnSentRows() { ownSentRows = true; }

UIViewController *TopRoom() {
    if (!NSThread.isMainThread || !baseClass) return nil;
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (w.isKeyWindow && !w.hidden) window = w;
    }
    UIViewController *c = window.rootViewController;
    for (unsigned depth = 0; c && depth < 30; ++depth) {
        UIViewController *presented = c.presentedViewController;
        if (presented && !presented.isBeingDismissed && ![presented isKindOfClass:UIAlertController.class]) { c = presented; continue; }
        if ([c isKindOfClass:baseClass] && c.isViewLoaded && c.view.window == window) return c;
        UIViewController *next = nil;
        if ([c isKindOfClass:UINavigationController.class]) next = ((UINavigationController *)c).visibleViewController;
        else if ([c isKindOfClass:UITabBarController.class]) next = ((UITabBarController *)c).selectedViewController;
        else for (UIViewController *child in c.childViewControllers) {
            if (!child.isViewLoaded || child.view.window != window || child.view.hidden || child.view.alpha <= 0.01) continue;
            if (next) return nil;
            next = child;
        }
        c = next;
    }
    return nil;
}

id ChatOf(UIViewController *room) {
    id chat = Stored(room, "chat");
    return [chat isKindOfClass:chatClass] ? chat : nil;
}

id TableOf(UIViewController *room) {
    id table = nil;
    if (contentClass) {
        id content = Stored(room, "messageContentController");
        if (object_getClass(content) != contentClass) return nil;
        id surface = Stored(content, "surface");
        if (object_getClass(surface) != surfaceClass) return nil;
        table = Stored(surface, "table");
    } else {
        table = Stored(room, "chattingTableViewController");  // 25.11.3 BaseChattingViewController field
    }
    return object_getClass(table) == tableClass ? table : nil;
}

int64_t MyUserID(id table) {
    if (!table || !NSThread.isMainThread) return 0;
    const SEL sel = sel_registerName(gen::kSites[gen::kSite_receipts_table_my_user_id].selector);
    Method m = class_getInstanceMethod(object_getClass(table), sel);
    if (!m || reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<const void *>(method_getImplementation(m)),
                                                         ptrauth_key_function_pointer)) !=
                  SiteAddress(gen::kSite_receipts_table_my_user_id))
        return 0;
    return reinterpret_cast<int64_t (*)(id, SEL)>(objc_msgSend)(table, sel);
}

int64_t RoomId(id chat) {
    int64_t room = 0;
    return f17::ChatCursors(chat, &room, nullptr, nullptr) ? room : 0;
}

// EX-REA1: the reacted row must be a confirmed row of this room visible on screen
// (a cancelled send at the bottom hides the usual target).
bool VisibleRow(UIViewController *vc, int64_t room, int64_t target) {
    if (room <= 0 || target <= 0 || !vc.isViewLoaded || !vc.view.window) return false;
    id table = TableOf(vc);
    UITableView *list = Stored(table, "$__lazy_storage_$_chattingTableView");
    if (![list isKindOfClass:UITableView.class] || list.window != vc.view.window) return false;
    for (UITableViewCell *cell in list.visibleCells) {
        if (cell.hidden || ![list indexPathForCell:cell] ||
            !CGRectIntersectsRect(list.bounds, [cell convertRect:cell.bounds toView:list])) continue;
        id message = Stored(Stored(Stored(cell, "coordinator"), "chatSubmenuHandler"), "message");
        if (message && KTCV2F34MessageTarget((__bridge const void *)message, room) == target) return true;
    }
    return false;
}

// An automatic read up to `ceiling` (F19 reaction): no retry, no alert (SPEC F19).
int SendAutomatic(UIViewController *vc, int64_t room, int64_t ceiling) {
    if (!ready) return int(mr::Reason::Unavailable);
    const uint32_t id = machine.Begin(true);
    if (!id) return int(mr::Reason::Busy);
    const Pending p = Plan(vc, true, ceiling);
    void **client = sharedAddress();
    mr::Reason why = mr::Reason::None;
    if (!p.ok || p.room != room) why = mr::Reason::AutomaticBounded;
    else if (!client || !*client) why = mr::Reason::NoClient;
    else if (!machine.SetTarget(id, p.room, p.seen, p.read, p.account)) why = mr::Reason::CursorOrder;
    if (why != mr::Reason::None) { machine.Fail(id, why); return int(why); }
    sendingRoom = vc;
    Dispatched(vc, id);
    return machine.phase() == mr::Phase::Failed ? int(machine.reason()) : 0;
}

bool SaveBaseline(int64_t room, int64_t seen, int64_t read, int64_t account) {
    if (room <= 0 || seen < 0 || read <= 0 || seen > read) return false;
    account = std::max<int64_t>(account, 0);
    const core::read::CursorEntry prior = f17::Load(room);
    // EX-RD4: only an earlier accepted read of the same known account is merged (another
    // account's, or one of unknown account, never lifts this account's record).
    const bool same = prior.present && prior.confirmed && account > 0 && prior.account == account;
    if (same && prior.seen >= 0 && prior.read >= prior.seen) {
        seen = std::max(seen, prior.seen);  // a late response never rolls back a newer accepted read
        read = std::max(read, prior.read);
    }
    if (prior.present && prior.confirmed && prior.account == account && prior.seen == seen && prior.read == read) return false;
    f17::SaveConfirmed(room, seen, read, account);
    return true;
}

void Refresh(UIViewController *vc) {
    if (!ready || !vc || !vc.isViewLoaded) return;
    const bool pending = Plan(vc, false).ok;
    UIBarButtonItem *item = Item(vc);
    UINavigationItem *nav = vc.navigationItem;
    NSArray *current = nav.rightBarButtonItems ?: (nav.rightBarButtonItem ? @[nav.rightBarButtonItem] : @[]);
    const bool present = [current indexOfObjectIdenticalTo:item] != NSNotFound;
    const bool visible = pending && NavigationUsable(vc);
    if (pending && !visible) Stage("navigation");
    if (present != visible) {
        NSMutableArray *items = [current mutableCopy];  // keep every native item (EX-MAN6)
        if (visible) [items addObject:item]; else [items removeObjectIdenticalTo:item];
        [nav setRightBarButtonItems:items.count ? items : nil animated:NO];
    }
    const bool busy = machine.Busy();
    UIButton *b = (UIButton *)item.customView;
    item.enabled = pending && !busy;
    UIButtonConfiguration *c = b.configuration;
    NSString *title = busy && sendingRoom == vc ? @"전송 중…" : @"읽음 보내기";
    if (![c.title isEqualToString:title]) { c.title = title; c.showsActivityIndicator = busy; b.configuration = c; }
}
}  // namespace ktcv2::f34

extern "C" int64_t KTCV2F34KnownAccount(void) { return knownAccount.load(std::memory_order_relaxed); }
extern "C" int64_t KTCV2F34TopRoomMyUserID(void);
__attribute__((constructor)) static void KTCV2F34Links(void) {  // runtime/links.hpp (F15 reads these)
    ktcv2::links::Provide(ktcv2::links::kF34KnownAccount, reinterpret_cast<void *>(&KTCV2F34KnownAccount));
    ktcv2::links::Provide(ktcv2::links::kF34TopRoomMyUserID, reinterpret_cast<void *>(&KTCV2F34TopRoomMyUserID));
}

extern "C" int64_t KTCV2F34TopRoomMyUserID(void) {
    UIViewController *room = ktcv2::f34::TopRoom();
    return room ? ktcv2::f34::MyUserID(ktcv2::f34::TableOf(room)) : 0;
}

extern "C" ktcv2::InstallOutcome KTCV2Install_F34(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F34")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    // 26.x outlined helpers and Swift bodies that 25.11.3 (iOS 16) inlines: all verify
    // (Ready) or are all placeholders (Absent); a half set stops F34 before any hook. On
    // 25.11.3 that code lies inside the verified ranges of read.sync_badge.entry,
    // read.loco_client.shared_address and the two ChatRoomController thunks.
    const char *variantWhy = nullptr;
    if (CheckVariant(kOutlined, sizeof(kOutlined) / sizeof(kOutlined[0]), &variantWhy) == VariantState::Bad)
        return {false, variantWhy};
    if (const char *why = Resolve()) return {false, why};
    if (!f17::Active()) {
        Log({{"f", "F34"}, {"ev", "install"}, {"enabled", false}});
        return {true, nullptr};  // F34 exists only while F17 hides reads (C6)
    }
    InstallOutcome r = HookFunction(gen::kSite_read_relay_send, reinterpret_cast<void *>(&KTCV2F34RelayBridge),
                                    &KTCV2F34RelayOriginal);
    if (!r.ok) return r;
    r = HookObjC(gen::kSite_read_room_view_did_appear, reinterpret_cast<IMP>(&Appear),
                 reinterpret_cast<IMP *>(&originalAppear));  // published before the swap
    if (!r.ok) return r;  // the relay bridge stays a pass-through (creating is never set)
    f17::SetUpseenObserver(&OnUpseen);
    ready = true;
    CountRun("F34");
    Log({{"f", "F34"}, {"ev", "install"}, {"enabled", true}, {"ok", true}});
    return {true, nullptr};
}
