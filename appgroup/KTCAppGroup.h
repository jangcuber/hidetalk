// SPEC EX-INS16: the signed IPA's own application group names follow the one group the
// signer granted. Shared by the main app (runtime/boot.mm, IPA host only) and the app
// extensions (Frameworks/KTCAppGroup.dylib, appgroup/appex.mm, built by tools/build_ipa.py).
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// One log line: codes and counts only (C7). ev is "app_group" (install) or
// "app_group_use" (first lookup of a kind with a given decision); via names the kind.
typedef void (*KTCAppGroupLog)(const char *ev, int ok, const char *reason, unsigned count, const char *via);

// Reads this process's entitled groups and Info.plist names, and installs the three
// Foundation lookups (container URL, suite defaults, Info.plist APP_GROUPS_IDENTIFIER)
// only when an own name is not entitled and one usable group is. Once per process.
// Returns 1 when installed.
int KTCAppGroupInstall(KTCAppGroupLog log);

#ifdef __cplusplus
}
#endif
