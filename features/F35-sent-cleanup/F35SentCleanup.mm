// F35 직접 전송 후 읽음 버튼 정리 (SPEC F35, F17 ON only).
// Glue only. After ChattingTableViewController's sent transition (the app's own
// "my message is now sent" step, ObjC thunk) we look at that message: a confirmed
// main-room row of the open room (EX-MAN1 target rules) authored by this account
// (the table's myUserID, verified getter). Sending it is the native read acknowledgement, so the
// baseline moves to it and the button is refreshed; no syncBadge request is made.
// A local row that is not yet confirmed has no serverLogID and is ignored.
// KakaoTalk 25.11.3 (iOS 16) has no sent transition (no
// markScrollToBottomForSentTransitionIfNeeded:, no pending sent-transition queue): both rows
// are optional sites (kTransition). There F35 is the F34 poll path alone (EnableOwnSentRows:
// the room's own confirmed bottom row that appeared during the visit moves the baseline).
#import "KTCV2Runtime.h"
#import "../F34-manual-read/F34Internal.h"
#import "../F18-clear-badges/F18Internal.h"
#import <objc/message.h>
#include <atomic>

namespace {
using namespace ktcv2;
using TransitionFn = void (*)(id, SEL, id);
TransitionFn original = nullptr;
// Optional sites: the ObjC thunk and its Swift body. 26.x: both verify (Ready). 25.11.3: both
// placeholders (Absent). Any other mix stops F35 before any hook (Bad).
const uint16_t kTransition[] = {gen::kSite_read_table_sent_transition, gen::kSite_read_table_sent_transition_body};
Class userMessageClass = Nil;

// Lab diagnosis: why a sent transition did not move the baseline (codes only, C7).
void Why(const char *stage) {
    static std::atomic<unsigned> n{0};
    if (n.fetch_add(1, std::memory_order_relaxed) < 12) Log({{"f", "F35"}, {"ev", "skip"}, {"reason", stage}});
}

void Transition(id self, SEL cmd, id message) {
    original(self, cmd, message);
    if (!NSThread.isMainThread || !f34::Ready()) return Why("thread");
    if (![message isKindOfClass:userMessageClass]) return Why("class");
    UIViewController *room = f34::TopRoom();
    if (!room || f34::TableOf(room) != self) return Why("table");
    const int64_t roomId = f34::RoomId(f34::ChatOf(room));
    const int64_t me = f34::MyUserID(self);  // verified getter only
    const int64_t target = KTCV2F34MessageTarget((__bridge const void *)message, roomId);
    if (roomId <= 0) return Why("room");
    if (me <= 0) return Why("me");
    if (target <= 0) return Why("target");
    if (KTCV2F34MessageAuthor((__bridge const void *)message) != me) return Why("author");
    if (f34::SaveBaseline(roomId, target, target, me)) {  // EX-RD4: for this account
        Log({{"f", "F35"}, {"ev", "own_sent"}, {"ok", true}});
        f18::ClearAfterAcknowledged(f34::ChatOf(room), roomId, target);  // C-36/D-37/E-49
        f34::Refresh(room);
    } else {
        Why("baseline");
    }
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F35(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F35")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    const char *variantWhy = nullptr;
    const VariantState transition = CheckVariant(kTransition, 2, &variantWhy);
    if (transition == VariantState::Bad) return {false, variantWhy};
    userMessageClass = objc_lookUpClass("_TtC11TalkAppBase11UserMessage");
    if (!userMessageClass) return {false, "classes"};
    if (!f34::Ready()) return {true, nullptr};  // F17 OFF: nothing to clean up
    if (transition == VariantState::Ready) {
        const InstallOutcome r = HookObjC(gen::kSite_read_table_sent_transition, reinterpret_cast<IMP>(&Transition),
                                          reinterpret_cast<IMP *>(&original));  // published before the swap
        if (!r.ok) return r;
    } else {
        Log({{"f", "F35"}, {"ev", "install"}, {"state", 0}});  // 25.11.3: the F34 poll path only
    }
    f34::EnableOwnSentRows();  // only once F35 is installed (B4): the direct Swift send path skips the transition
    CountRun("F35");
    return {true, nullptr};
}
