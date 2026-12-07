// F33 Sentry 오류 보고 비활성화 (SPEC F33, EX-SEN1~3).
// Glue only: verified sites -> handlers. The decision is core::PrivacyGate.
#import "KTCV2Runtime.h"
#include <atomic>
#include "../../core/prefs.hpp"

namespace {
using StartFn = void (*)(id, SEL, id);

struct Entry {
    uint16_t site;
    const char *name;  // log value for entry= (fixed strings, C7)
    StartFn original;
};

// Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):

// ktcv2-hooks: sentry_public_start_with_options, sentry_public_start_with_configure_options, sentry_internal_start_with_options, sentry_internal_start_with_configure_options
Entry entries[] = {
    {ktcv2::gen::kSite_sentry_public_start_with_options, "public-options", nullptr},
    {ktcv2::gen::kSite_sentry_public_start_with_configure_options, "public-configure", nullptr},
    {ktcv2::gen::kSite_sentry_internal_start_with_options, "internal-options", nullptr},
    {ktcv2::gen::kSite_sentry_internal_start_with_configure_options, "internal-configure", nullptr},
};

// The stored key string comes from the feature registry (features/keys.json, C1).
const char *Key() {
    static const char *key = ktcv2::gen::kNodes[ktcv2::NodeIndex("F33")].prefKey;
    return key;
}

// The Swift wrapper pair (feature.json variant "swift-wrapper"): Sentry 9 (KakaoTalk
// 26.x) puts the public SentrySDK in Swift over SentrySDKInternal; KakaoTalk 25.11.3
// (iOS 16) ships the older ObjC SentrySDK only, whose two start methods are the internal
// pair's rows in that table. There the wrapper rows are unavailable, never "bad".
constexpr uint16_t kWrapper[] = {ktcv2::gen::kSite_sentry_public_start_with_options,
                                 ktcv2::gen::kSite_sentry_public_start_with_configure_options};

// Published after all hooks of this version (EX-SEN1, review item 12): a partial install
// suppresses nothing (the node reads Failed and C4 warns), never only some paths.
std::atomic<bool> active{false};

// EX-SEN3: the switch is read when Sentry is started, not at install time.
template <size_t N>
void Start(id self, SEL selector, id argument) {
    Entry &entry = entries[N];
    if (active.load(std::memory_order_acquire) && ktcv2::core::PrivacyGate(ktcv2::Pref(Key())) == ktcv2::core::GateAction::Suppress) {
        ktcv2::CountRun("F33");
        ktcv2::LogOnce(entry.name, {{"f", "F33"}, {"ev", "suppress"}, {"entry", entry.name}});
        return;
    }
    if (entry.original) entry.original(self, selector, argument);
}

IMP Handler(size_t i) {
    switch (i) {
        case 0: return reinterpret_cast<IMP>(&Start<0>);
        case 1: return reinterpret_cast<IMP>(&Start<1>);
        case 2: return reinterpret_cast<IMP>(&Start<2>);
        default: return reinterpret_cast<IMP>(&Start<3>);
    }
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F33(void) {
    // EX-SEN1/C2: every entry point this version has verifies, or none is hooked.
    const char *why = nullptr;
    const ktcv2::VariantState wrapper = ktcv2::CheckVariant(kWrapper, 2, &why);
    if (wrapper == ktcv2::VariantState::Bad) return {false, why};
    const bool all = wrapper == ktcv2::VariantState::Ready;
    for (const auto &entry : entries) {
        const bool inWrapper = entry.site == kWrapper[0] || entry.site == kWrapper[1];
        if (inWrapper && !all) continue;
        if (!ktcv2::VerifySite(entry.site, &why)) return {false, why};
    }
    for (size_t i = 0; i < sizeof(entries) / sizeof(entries[0]); ++i) {
        if (!all && (entries[i].site == kWrapper[0] || entries[i].site == kWrapper[1])) continue;
        // The live slot (SDK start may run on any thread, review H3).
        const ktcv2::InstallOutcome outcome =
            ktcv2::HookObjC(entries[i].site, Handler(i), reinterpret_cast<IMP *>(&entries[i].original));
        if (!outcome.ok) return outcome;  // verified above; a failure here is a runtime error
    }
    active.store(true, std::memory_order_release);
    return {true, nullptr};
}
