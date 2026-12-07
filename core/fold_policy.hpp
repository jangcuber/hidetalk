// F11 OpenChat list folding decisions (SPEC F11, EX-AD6, EX-FOLD1, C3). Pure.
#pragma once
#include <cstdint>

namespace ktcv2 { namespace core {

// The footer's Swift.Bool isFolded read as one byte. Anything but 0/1 is unknown.
struct FoldState { bool known; bool folded; };
inline FoldState ReadFoldByte(uint8_t raw) {
    return raw > 1 ? FoldState{false, false} : FoldState{true, raw == 1};
}

enum class FooterPlan { Native, HideOnly, HideAndExpand };

// EX-AD6: decide from the real isFolded, never from the row count (a short
// expanded list after ad removal looks folded; the native action is a toggle).
// C3: unknown state keeps the native footer.
inline FooterPlan PlanFooter(bool on, FoldState state) {
    if (!on || !state.known) return FooterPlan::Native;
    return state.folded ? FooterPlan::HideAndExpand : FooterPlan::HideOnly;  // HideOnly = "already expanded"
}

// Review item 10 (2026-12-01): the footer's own setters and layout force it hidden
// only after a valid fold decision for THAT footer said hide (C3: an unknown state,
// or a footer never decided, keeps the app's requested values).
enum class FooterDecision : uint8_t { None, Native, Hide };
inline FooterDecision DecisionOf(FooterPlan plan) {
    return plan == FooterPlan::Native ? FooterDecision::Native : FooterDecision::Hide;
}
inline bool ForceFooterHidden(bool on, FooterDecision decision) { return on && decision == FooterDecision::Hide; }

// EX-AD6: right before the delayed toggle runs, everything is checked again.
inline bool ConfirmDelayedExpand(bool on, bool sameFooter, bool inWindow, bool sectionValid, FoldState now) {
    return on && sameFooter && inWindow && sectionValid && now.known && now.folded;
}

// Fold limit (maxFoldedChatCount). ON writes a large value once and remembers the
// original; OFF writes the remembered original back once.
inline constexpr int64_t kUnfoldedLimit = INT64_MAX / 4;
struct LimitPlan { bool write; int64_t value; bool remember; bool forget; };
inline LimitPlan PlanLimit(bool on, int64_t current, bool remembered, int64_t original) {
    if (on) {
        if (current == kUnfoldedLimit) return {false, current, false, false};
        return {true, kUnfoldedLimit, !remembered, false};
    }
    if (!remembered) return {false, current, false, false};
    return {true, original, false, true};
}

// EX-FOLD1: only the section whose footer was seen as the exact More footer gets
// the collapsed height. Guessing section 0 during a diffable update stacked rows.
inline bool CollapseFooterHeight(bool on, bool haveMoreSection, long moreSection, long section) {
    return on && haveMoreSection && moreSection == section;
}

}}  // namespace ktcv2::core
