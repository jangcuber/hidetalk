// F21 본문에서 내 댓글 수정 (SPEC F21, EX-CMT1, EX-CMT2, C2, C3, C10).
// Glue only. The native edit-policy function (a Swift ChatMessage method taking
// Bool inThread) is hooked through the reviewed C10 Bool policy bridge
// (runtime/abi, abi.json direct_comment.policy). Its argument is lifted to true
// only while a room-body submenu handler is building its menu on the main thread
// (depth 1), the call comes from one of the two pinned call sites, the switch is
// ON and the Swift reflection check (F21Selection.swift) matches. The original
// runs exactly once and its result is returned unchanged: the app's own author,
// time and message-type rules still decide (never a forced true).
// Optional sites, one variant per version: 26.x pins the handler's field
// descriptor with actionPerformer (ranges.03) and the policy's outlined epilogue;
// 25.11.3 (iOS 16) has neither (its handler passes actions through stored blocks
// and the policy restores its registers itself), so its handler descriptor is the
// added row handler_fields_direct and the room-body check relies on isThread and
// the two pinned callers alone (the old tweak's 25.11.3 rule).
#import "KTCV2Runtime.h"
#import "../../runtime/abi/KTCV2SwiftBoolPolicy.h"

extern "C" int32_t KTCV2F21Selected(const void *handler, const void *message, int32_t performer, int64_t *chat,
                                    int64_t *log);
// F12 may be left out of a build; then nothing is recovered (full audit D-05).
#include "../../runtime/links.hpp"  // F12 may be left out: absent = nullptr (as the old weak symbol)

namespace {
using namespace ktcv2;
using InvokeFn = void (*)(id, SEL, id);
using TargetInvokeFn = void (*)(id, SEL, id, id);

InvokeFn originalInvoke = nullptr;
TargetInvokeFn originalTargetInvoke = nullptr;
uintptr_t callerA = 0, callerB = 0;
bool active = false;
bool performer = true;  // 26.x: the handler's actionPerformer is read (kPerformer Ready)
// Main thread only (the menu is built there); other threads never set these.
__unsafe_unretained id menuHandler = nil;
unsigned menuDepth = 0;
unsigned lifted = 0;

const char *Key() { return gen::kNodes[NodeIndex("F21")].prefKey; }

struct MenuScope {
    id previous;
    bool tracked;
    explicit MenuScope(id handler) : previous(menuHandler), tracked([NSThread isMainThread]) {
        if (tracked) { menuHandler = handler; ++menuDepth; }
    }
    ~MenuScope() {
        if (tracked) { --menuDepth; menuHandler = previous; }
    }
};

void Invoke(id self, SEL cmd, id action) {
    MenuScope scope(self);
    originalInvoke(self, cmd, action);
}

void TargetInvoke(id self, SEL cmd, id action, id view) {
    MenuScope scope(self);
    originalTargetInvoke(self, cmd, action, view);
}

bool Decide(const void *message, bool inThread, uintptr_t caller) {
    if (inThread) return true;  // the app's own argument, unchanged
    if (!active || ![NSThread isMainThread] || menuDepth != 1 || !menuHandler) return false;
    if (caller != callerA && caller != callerB) return false;
    if (!Pref(Key())) return false;
    int64_t chat = 0, log = 0;
    if (KTCV2F21Selected((__bridge const void *)menuHandler, message, performer ? 1 : 0, &chat, &log) != 1) return false;
    // Full audit D-05 (legacy KTCOpenChatDirectEdit; SPEC F21 note on F12): a comment that
    // F12 shows again after it was deleted never gets the edit item from us.
    const auto projected = ktcv2::links::Get<int32_t (*)(int32_t, int64_t, int64_t)>(ktcv2::links::kF12ProjectedKind);
    if (projected && projected(1, chat, log) != 0) {
        LogOnce("F21.recovered", {{"f", "F21"}, {"ev", "lift"}, {"ok", false}, {"reason", "recovered"}});
        return false;
    }
    if (lifted == 0) CountRun("F21");
    if (lifted++ < 8) Log({{"f", "F21"}, {"ev", "lift"}, {"ok", true}, {"state", caller == callerA ? 1 : 2}});
    return true;
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F21(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F21")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    // Exactly one variant: 26.x (handler descriptor with actionPerformer, outlined
    // policy epilogue) or 25.11.3 (handler descriptor without it). Half-verified stops F21.
    const uint16_t kPerformer[] = {gen::kSite_direct_comment_direct_comment_edit_ranges_03,
                                   gen::kSite_direct_comment_policy_epilogue};
    const uint16_t kDirect[] = {gen::kSite_direct_comment_handler_fields_direct};
    const char *variantWhy = nullptr;
    const VariantState withPerformer = CheckVariant(kPerformer, 2, &variantWhy);
    if (withPerformer == VariantState::Bad) return {false, variantWhy};
    const VariantState direct = CheckVariant(kDirect, 1, &variantWhy);
    if (direct == VariantState::Bad) return {false, variantWhy};
    if ((withPerformer == VariantState::Ready) == (direct == VariantState::Ready)) return {false, "handler_variant"};
    performer = withPerformer == VariantState::Ready;
    // The bl's return address is the only caller the argument may be lifted for.
    callerA = SiteAddress(gen::kSite_direct_comment_policy_call_a) + 4;
    callerB = SiteAddress(gen::kSite_direct_comment_policy_call_b) + 4;
    if (callerA == 4 || callerB == 4) return {false, "caller"};
    InstallOutcome r = HookObjC(gen::kSite_direct_comment_direct_comment_edit_ranges_04,
                                reinterpret_cast<IMP>(&Invoke), reinterpret_cast<IMP *>(&originalInvoke));
    if (!r.ok) return r;
    r = HookObjC(gen::kSite_direct_comment_direct_comment_edit_ranges_05, reinterpret_cast<IMP>(&TargetInvoke),
                 reinterpret_cast<IMP *>(&originalTargetInvoke));
    if (!r.ok) return r;  // the first scope hook stays a pass-through (no policy hook yet)
    r = abi::HookSwiftBoolPolicy(gen::kSite_direct_comment_direct_comment_edit_ranges_00, {&Decide});
    if (!r.ok) return r;
    active = true;
    if (!performer) Log({{"f", "F21"}, {"ev", "variant"}, {"ok", true}, {"reason", "handler_direct"}});  // 25.11.3
    Log({{"f", "F21"}, {"ev", "install"}, {"ok", true}});
    return r;
}
