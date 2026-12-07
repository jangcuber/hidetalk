// Pure preference rules (C1, C11). Storage itself is runtime/store.
#pragma once
#include <cerrno>
#include <cstring>

namespace ktcv2 { namespace core {

// C11: a retired key reads OFF even when an ON value is stored; the stored
// value is never removed.
template <typename Retired>
bool EffectiveBool(const char *key, bool stored, bool present, const Retired &retired) {
    if (!key || !present) return false;  // C1: every switch defaults to OFF
    for (const char *r : retired)
        if (r && std::strcmp(r, key) == 0) return false;
    return stored;
}

// EX-FEED3: a switch with no stored value of its own reads the legacy opt-ins
// it replaced (`legacyPresent` = any of them stored, `legacyOn` = any stored
// ON). Its own stored value, even OFF, always wins. Returns the (present, value)
// to give EffectiveBool.
struct StoredBool { bool present; bool value; };
inline StoredBool WithLegacyFallback(StoredBool own, bool legacyPresent, bool legacyOn) {
    if (own.present) return own;
    return {legacyPresent, legacyPresent && legacyOn};
}

// F33 and every other privacy switch: what a hooked entry point does now.
enum class GateAction { CallOriginal, Suppress };
inline GateAction PrivacyGate(bool switchOn) {
    return switchOn ? GateAction::Suppress : GateAction::CallOriginal;
}

// C4: a privacy switch that is ON but whose feature is not installed must be
// shown to the user (once, in a ready foreground window).
inline bool NeedsPrivacyAlert(bool privacy, bool switchOn, bool installed) {
    return privacy && switchOn && !installed;
}

// The C4 privacy features (SPEC C4 row). A stored switch of one of these whose
// feature is not part of this build at all (no node, e.g. read hiding before its
// milestone) is "ON but not installed" too (review M10, 2026-12-01).
struct PrivacyFeature {
    const char *id;
    const char *title;
};
inline constexpr PrivacyFeature kC4PrivacyFeatures[] = {
    {"F17", "읽음 상태 숨김"}, {"F20", "입력 중 상태 숨김"}, {"F30", "사진 위치·촬영 정보 제거"}, {"F33", "Sentry 오류 보고 끄기"},
};

// Edge review O1 (2026-12-04): before the first unlock after a reboot (prewarm, VoIP push)
// the app's preference file is protected and NSUserDefaults reads every switch as
// missing = OFF. Read hiding (and what follows it) would then be off for the whole run.
// openErrno: errno of open(O_RDONLY) on the app's preferences plist (0 = opened).
// A missing file is a fresh install (nothing stored), not a locked one.
inline bool PrefsLocked(int openErrno) {
    return openErrno == EPERM || openErrno == EACCES;
}

}}  // namespace ktcv2::core
