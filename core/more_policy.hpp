// Pure decisions for the More tab (F26~F29) and its ads (F03 EX-AD3, EX-AD7, EX-AD9).
// No app objects or addresses: the glue passes plain facts in.
#pragma once
#include <cstddef>

namespace ktcv2 { namespace core {

// F28/F29 and the F03 More layout select an existing native instruction once,
// at install (the legacy tweak's launch-time behaviour). A switch change applies
// at the next launch. Nothing is selected unless every site of the set verified.
inline bool ApplyLaunchChoice(bool switchOn, bool allVerified) { return switchOn && allVerified; }

// EX-AD3: a More ad delivery ends through the provider's own failure delegate only
// when every fact about that delegate is verified; otherwise the original runs.
enum class AdDelivery { CallOriginal, DeliverFailure };
struct AdCallbackFacts {
    bool switchOn;       // read when the ad arrives, not at install
    bool exactProvider;  // object class is the verified provider class
    bool loaderBound;    // stored loader read by reflection and of the verified SDK class
    bool failureKnown;   // failure delegate IMP verified (site + protocol types)
    // EX-AD9 (2026-12-03 ad-hide review M1): the five layout choices were made at launch
    // in this process. They stay until the next launch, so a later switch OFF must keep
    // cancelling: an uncancelled ad would land in the zero-height, zero-padding frame.
    bool layoutSqueezed = false;
};
inline AdDelivery DecideAdDelivery(const AdCallbackFacts &f) {
    if (!(f.switchOn || f.layoutSqueezed) || !f.exactProvider) return AdDelivery::CallOriginal;
    return f.loaderBound && f.failureKnown ? AdDelivery::DeliverFailure : AdDelivery::CallOriginal;
}

// EX-AD7/EX-AD9: the five layout choices go together, only behind installed ad
// callbacks (a cancelled ad keeps no frame; an uncancelled ad is never squeezed).
enum class LayoutPlan { Keep, ApplyAll };
inline LayoutPlan PlanMoreAdLayout(bool switchOn, bool callbacksInstalled, size_t verified, size_t total) {
    return switchOn && callbacksInstalled && total > 0 && verified == total ? LayoutPlan::ApplyAll : LayoutPlan::Keep;
}

}}  // namespace ktcv2::core
