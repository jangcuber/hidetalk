// bundle_identity: which bundle identifiers the tweak runs under (C2, full audit #1).
// Pure. Glue: runtime/identity.mm.
#pragma once
#include <cstring>
#include <string>

namespace ktcv2::core::bundle {

// A syntactically valid bundle identifier: dot-separated components of [A-Za-z0-9-],
// at least two components, at most 255 bytes (the legacy tweak's KTCBundleIdentity rule).
inline bool ValidIdentifier(const std::string &v) {
    if (v.empty() || v.size() > 255) return false;
    bool component = false, dot = false;
    for (unsigned char c : v) {
        if (c == '.') {
            if (!component) return false;
            component = false;
            dot = true;
        } else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-') {
            component = true;
        } else {
            return false;
        }
    }
    return component && dot;
}

// Injected into the installed app (DEB): the app's own identifier or the known
// coexistence/re-signed forms. Embedded in a signed IPA (standalone: IPA, LiveContainer):
// any valid identifier, as the legacy tweak accepts (a signer may rename the bundle
// entirely); the main executable's exact UUID, version, build and code hashes still
// decide whether anything runs (VerifyIdentity, C2).
inline bool Allowed(const std::string &id, const std::string &base, bool standalone) {
    if (standalone) return ValidIdentifier(id);
    if (id == base) return true;
    if (!ValidIdentifier(id)) return false;  // Codex 12/02: e.g. "com.iwilab.KakaoTalk..x"
    if (id.compare(0, base.size(), base) != 0) return false;
    const std::string rest = id.substr(base.size());
    return rest == "2" || (rest.size() > 1 && rest[0] == '.') || (rest.size() > 2 && rest.compare(0, 2, "2.") == 0);
}

}  // namespace ktcv2::core::bundle
