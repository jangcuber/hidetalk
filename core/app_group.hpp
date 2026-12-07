// app_group: which application group a signed IPA's own group lookups use (SPEC EX-INS16).
// Pure. Glue: appgroup/app_group.mm (main app on the IPA host and every KakaoTalk app
// extension through Frameworks/KTCAppGroup.dylib).
//
// KakaoTalk names its group two ways: the Info.plist value APP_GROUPS_IDENTIFIER (shared
// preferences, e.g. the login data the Share extension checks) and "group." + the app's
// bundle identifier (account files). A signer that renames the bundle and grants one
// group of its own (group.<new id> or any other name) matches at most one of the two,
// so the extension finds no login. When exactly one usable group is entitled, both own
// names go to it. Nothing else changes: foreign names (SDK, Pay, other apps) and names
// that are entitled pass through, and with no usable group nothing is installed.
// A group that is not tied to this bundle can be granted to several apps (one profile
// for all apps): the first KakaoTalk install that uses it writes its bundle id into the
// group (owner marker) and any other install leaves it alone, so two accounts never mix.
#pragma once
#include <string>
#include <vector>

namespace ktcv2::core::appgroup {

struct Context {
    std::vector<std::string> entitled;  // com.apple.security.application-groups of this process
    std::vector<std::string> own;       // APP_GROUPS_IDENTIFIER values (own and containing app's Info.plist)
    std::string appBundleId;            // the containing app's bundle id (the app itself in the main process)
    std::string ssoGroup;               // the app's APP_GROUPS_SSO value (may be empty)
};

// SSO groups are never a target: the app's APP_GROUPS_SSO value, and any group whose
// last component is "sso" (group.com.kakao.sdk.sso, the coexist build's group.<id>.sso).
inline bool IsSsoGroup(const std::string &g, const std::string &ssoGroup) {
    if (!ssoGroup.empty() && g == ssoGroup) return true;
    const std::string tail = ".sso";
    return g.size() > tail.size() && g.compare(g.size() - tail.size(), tail.size(), tail) == 0;
}

inline bool Usable(const std::string &g, const std::string &ssoGroup) {
    return g.size() > 6 && g.compare(0, 6, "group.") == 0 && !IsSsoGroup(g, ssoGroup);
}

inline bool Contains(const std::vector<std::string> &list, const std::string &v) {
    for (const auto &x : list)
        if (x == v) return true;
    return false;
}

inline std::string BundleGroup(const Context &c) {
    return c.appBundleId.empty() ? std::string() : "group." + c.appBundleId;
}

struct Target {
    std::string group;   // empty: install nothing
    const char *reason;  // log code: single, bundle_group, no_group, ambiguous, original_group
    unsigned usable;     // usable entitled groups
};

// One usable group -> it (not the original app's group). Several -> "group." + bundle id
// when it is one of them (the account files are already there), else none (ambiguous).
inline Target ChooseTarget(const Context &c) {
    std::vector<std::string> usable;
    for (const auto &g : c.entitled)
        if (Usable(g, c.ssoGroup) && !Contains(usable, g)) usable.push_back(g);
    const unsigned n = static_cast<unsigned>(usable.size());
    if (n == 0) return {"", "no_group", 0};
    const std::string bundle = BundleGroup(c);
    if (n > 1) {
        if (!bundle.empty() && Contains(usable, bundle)) return {bundle, "bundle_group", n};
        return {"", "ambiguous", n};
    }
    // The unchanged Info.plist group under another bundle id is the original app's group
    // (only its publisher can grant it; a lab or jailbreak signer copying it would mix
    // this install's account files into the App Store app's): leave everything as is.
    if (Contains(c.own, usable[0]) && usable[0] != bundle) return {"", "original_group", 1};
    return {usable[0], "single", 1};
}

// Whether a requested group name is one of the app's own names.
inline bool IsOwnName(const Context &c, const std::string &requested) {
    if (requested.empty()) return false;
    if (Contains(c.own, requested)) return true;
    const std::string bundle = BundleGroup(c);
    return !bundle.empty() && requested == bundle;
}

enum class Decision { Substitute, Entitled, Foreign, NoTarget };

inline const char *DecisionName(Decision d) {
    switch (d) {
        case Decision::Substitute: return "sub";
        case Decision::Entitled: return "entitled";
        case Decision::Foreign: return "foreign";
        default: return "no_target";
    }
}

// The group to use for `requested`: `target` for an own name that is not entitled,
// else `requested` unchanged.
inline Decision Resolve(const Context &c, const std::string &target, const std::string &requested, std::string &out) {
    out = requested;
    if (!IsOwnName(c, requested)) return Decision::Foreign;
    if (Contains(c.entitled, requested)) return Decision::Entitled;
    if (target.empty()) return Decision::NoTarget;
    out = target;
    return Decision::Substitute;
}

// Owner marker of the target group (its bundle id, empty when absent). The main app
// claims an unowned group; an extension only follows its own app's claim.
enum class Owner { Claim, Mine, Other, Unclaimed };

inline const char *OwnerName(Owner o) {
    switch (o) {
        case Owner::Claim: return "claim";
        case Owner::Mine: return "mine";
        case Owner::Other: return "shared_group";
        default: return "unclaimed";
    }
}

inline Owner CheckOwner(bool extension, const std::string &marker, const std::string &appBundleId) {
    if (marker.empty()) return extension ? Owner::Unclaimed : Owner::Claim;
    return marker == appBundleId ? Owner::Mine : Owner::Other;
}

}  // namespace ktcv2::core::appgroup
