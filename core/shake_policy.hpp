// F01 shake entry rule (SPEC F01, C5, EX-SET3). Pure; settings/ applies it.
#pragma once

namespace ktcv2 { namespace core {

// EX-SET3: the F01 switch only takes effect while the header long press entry
// is installed; otherwise the shake stays the way back into the tweak settings.
// F01 needs svc.settings_entry, so "disableInstalled" is false when the entry failed.
inline bool ShakeOpensSettings(bool isShake, bool disableSwitchOn, bool disableInstalled) {
    return isShake && !(disableSwitchOn && disableInstalled);
}

}}  // namespace ktcv2::core
