// F06 Now tab chips (SPEC F06, EX-NOW1, C3). Pure decisions; the glue maps
// header views to ChipState and applies the plan.
#pragma once
#include <cstddef>
#include <vector>

namespace ktcv2 { namespace core {

enum class ChipKind { OpenChat, ShortForm, Brand, Other };

struct ChipState {
    ChipKind kind = ChipKind::Other;
    bool hidden = false;          // current UIView.hidden
    bool remembered = false;      // we hid it and remember its original value
    bool rememberedHidden = false;
};

struct HeaderState {
    bool enabled = false;           // switch ON and feature installed
    bool openChatFound = false;     // exactly the verified renderable in a stack
    bool openChatSelected = false;  // its accessibility Selected trait
    bool inWindow = false;
    bool activationPending = false;
};

struct NowPlan {
    bool activateOpenChat = false;   // ask the app to select Open Chat (native transition)
    std::vector<size_t> hide;        // chips to hide (remember original "visible")
    std::vector<size_t> restore;     // chips to put back to their remembered value
};

// Enabled: first make Open Chat the selected chip (only while in a window and
// not already asked), and hide short-form/brand chips once Open Chat is selected.
// Disabled: restore only what we hid. Unknown header shape: do nothing (C3).
inline NowPlan PlanNowHeader(const HeaderState &h, const std::vector<ChipState> &chips) {
    NowPlan plan;
    if (!h.openChatFound) return plan;
    if (h.enabled && !h.openChatSelected) {
        plan.activateOpenChat = h.inWindow && !h.activationPending;
        return plan;
    }
    for (size_t i = 0; i < chips.size(); ++i) {
        const ChipState &c = chips[i];
        if (c.kind != ChipKind::ShortForm && c.kind != ChipKind::Brand) continue;
        if (h.enabled && !c.hidden) plan.hide.push_back(i);
        else if (!h.enabled && c.remembered) plan.restore.push_back(i);
    }
    return plan;
}

// EX-NOW2 (2026-12-01), also used for the short-form chip (EX-NOW3, 2026-12-03): the brand chip is an AdFit ad slot; when an ad arrives
// after the header was handled the app sets the chip visible again. A hidden value the
// app sets on a brand chip in the verified header (its stack holds the verified, selected
// Open Chat renderable), while F06 is effective, stays hidden; the app's own value is
// remembered so switching F06 off restores what the app last asked for. Outside that
// (switch off, unknown header, Open Chat not selected) the app's value goes through (C3).
struct BrandSet {
    bool value = false;          // the hidden value to set
    bool remember = false;       // record `rememberValue` as the app's own value
    bool rememberValue = false;
    bool rehide = false;         // the app asked to show it and we kept it hidden (log)
    bool forget = false;         // Codex round 4 R15: a native request passed through; any
                                 // remembered value is stale and must be dropped
};
inline BrandSet PlanBrandSetHidden(bool enabled, bool inVerifiedHeader, bool openChatSelected, bool requestHidden) {
    BrandSet b;
    b.value = requestHidden;
    if (!enabled || !inVerifiedHeader || !openChatSelected) { b.forget = true; return b; }
    b.value = true;
    b.remember = true;
    b.rememberValue = requestHidden;
    b.rehide = !requestHidden;
    return b;
}

// EX-NOW1: tapping the Now button while the Now screen is already shown makes
// the app cycle to the next chip. With F06 effective, keep Open Chat instead.
// C3 (2026-12-03 ad-hide review): only when the shown screen's header is the verified one
// (its Open Chat chip found); an unrecognised header keeps the app's own reselection.
enum class NowTouch { Native, KeepOpenChat };
inline NowTouch DecideNowTouch(bool enabled, bool nowButton, bool nowScreenShown, bool headerKnown) {
    return enabled && nowButton && nowScreenShown && headerKnown ? NowTouch::KeepOpenChat : NowTouch::Native;
}

}}  // namespace ktcv2::core
