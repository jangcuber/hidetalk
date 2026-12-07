// F19 공감하면 읽음 보내기 (SPEC F19, EX-REA1, EX-REA2, C6, C10).
// Glue only. The reaction async API entry is observed by a register/stack-preserving
// bridge (F19Bridge.h); only chatID, logID and whether add/follow are non-nil leave
// it. Adding a reaction (add or follow present) in the open room whose row is a
// visible confirmed row (EX-REA1) sends one automatic read up to that row through
// F34 (no retry, no alert). Opening/cancelling the menu or removing never enters.
// KakaoTalk 25.11.3 has no such API: the reaction request's parameter encoder is
// observed instead (F19ParamsBridge.h); only chatID, logID and the packed case/type
// byte leave it, and only an added reaction (case 0, type 1...6) enters.
#import "KTCV2Runtime.h"
#import "F19Bridge.h"
#import "F19ParamsBridge.h"
#import "../F17-hide-read/F17Internal.h"
#import "../F34-manual-read/F34Internal.h"
#include <atomic>

void *KTCV2F19ReactionOriginal = nullptr;
KTCV2_F19_BRIDGE(KTCV2F19ReactionBridge)
void *KTCV2F19ParamsOriginal = nullptr;
KTCV2_F19_PARAMS_BRIDGE(KTCV2F19ParamsBridge)

namespace {
std::atomic<bool> active{false};
// Optional sites (feature.json optional_sites), one group per KakaoTalk shape. 26.x: the
// KDIChatReactionAPI async entry and its first continuation. 25.11.3 (added rows only that
// version has): the reaction request's parameter encoder (hook) and the toggle sender that
// packs case 0 with type 0 = cancel, 7 = none (guard). Exactly one group verifies in a
// target; a half-verified group stops F19 (CheckVariant).
const uint16_t kAsyncApi[] = {ktcv2::gen::kSite_reaction_request_entry, ktcv2::gen::kSite_reaction_request_resume};
const uint16_t kParams[] = {ktcv2::gen::kSite_reaction_request_params_encoder,
                            ktcv2::gen::kSite_reaction_request_toggle};

// One added reaction in `chat` on the row `log` (both versions' observers end here).
void Added(int64_t chat, int64_t log) {
    using namespace ktcv2;
    if (!active.load(std::memory_order_acquire) || chat <= 0 || log <= 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!f17::Active() || !f34::Ready() || UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
            return;
        UIViewController *room = f34::TopRoom();
        if (!room || f34::RoomId(f34::ChatOf(room)) != chat) return;
        const bool visible = f34::VisibleRow(room, chat, log);
        const int why = visible ? f34::SendAutomatic(room, chat, log) : 12;
        Log({{"f", "F19"}, {"ev", "reaction"}, {"ok", why == 0}, {"reason", unsigned(why)}});
        f34::Refresh(room);
    });
}
}  // namespace

extern "C" void KTCV2F19Observe(int64_t chat, int64_t log, const void *add, const void *follow) {
    if (!add && !follow) return;
    Added(chat, log);
}

extern "C" void KTCV2F19ObserveParams(int64_t chat, int64_t log, uint32_t packed) {
    // The encoder reads one byte. Case bits other than 0 are the list/meta queries;
    // type 0 cancels and 7 is "none" (toggle sender), so only 1...6 add a reaction.
    packed &= 0xffU;
    const uint32_t type = packed & 31U;
    if ((packed >> 5) != 0 || type < 1 || type > 6) return;
    Added(chat, log);
}

extern "C" ktcv2::InstallOutcome KTCV2Install_F19(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F19")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    const char *variantWhy = nullptr;
    const VariantState api = CheckVariant(kAsyncApi, 2, &variantWhy);
    if (api == VariantState::Bad) return {false, variantWhy};
    const VariantState params = CheckVariant(kParams, 2, &variantWhy);
    if (params == VariantState::Bad) return {false, variantWhy};
    if ((api == VariantState::Ready) == (params == VariantState::Ready)) return {false, "reaction_variant"};
    if (!Pref(node.prefKey) || !f34::Ready()) {
        Log({{"f", "F19"}, {"ev", "install"}, {"enabled", false}});
        return {true, nullptr};  // needs F17 ON and F34 (C6: next launch)
    }
    const InstallOutcome r =
        api == VariantState::Ready
            ? HookFunction(gen::kSite_reaction_request_entry, reinterpret_cast<void *>(&KTCV2F19ReactionBridge),
                           &KTCV2F19ReactionOriginal)
            : HookFunction(gen::kSite_reaction_request_params_encoder, reinterpret_cast<void *>(&KTCV2F19ParamsBridge),
                           &KTCV2F19ParamsOriginal);
    if (!r.ok) return r;
    active.store(true, std::memory_order_release);
    CountRun("F19");
    if (api == VariantState::Ready)
        Log({{"f", "F19"}, {"ev", "install"}, {"enabled", true}, {"ok", true}});
    else
        Log({{"f", "F19"}, {"ev", "install"}, {"enabled", true}, {"ok", true}, {"via", "params"}});
    return {true, nullptr};
}
