// target_select: which built target a running app is (SPEC C2b, multi-version DEB).
// Pure. Glue: runtime/identity.mm (the main image UUID of the chosen target is checked
// after this, so a version+build match alone never enables anything).
#pragma once
#include <cstddef>
#include <cstring>
#include <string>

namespace ktcv2::core::target {

struct Candidate {
    const char *version;  // CFBundleShortVersionString of a built target
    const char *build;    // CFBundleVersion of that target
};

struct Choice {
    size_t index;        // valid only when reason == nullptr
    const char *reason;  // "version": no target has this app version; "build": the
                         // version is built but not this build; nullptr: index chosen
};

// Exact string equality only (no prefix, no "newest wins"): a version or build that is
// not listed selects nothing and the whole tweak stays off (C2 fail-closed). Two
// targets with the same version and build are refused by codegen, so the first exact
// match is the only one.
// The app's strings are taken with their full byte length (Codex multiversion H1: a plist
// string may hold an embedded NUL, and "<version>\0x" must not match "<version>").
inline Choice Select(const std::string &version, const std::string &build, const Candidate *targets, size_t count) {
    if (version.empty() || build.empty()) return {count, "version"};
    bool versionKnown = false;
    for (size_t i = 0; i < count; ++i) {
        if (!targets[i].version || version != std::string(targets[i].version)) continue;
        versionKnown = true;
        if (targets[i].build && build == std::string(targets[i].build)) return {i, nullptr};
    }
    return {count, versionKnown ? "build" : "version"};
}

}  // namespace ktcv2::core::target
