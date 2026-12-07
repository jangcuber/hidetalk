// runtime/abi: the verified Swift String bridge (SPEC C10 bridge rule, EX-HIS2).
// One getter slot per process. A site is accepted only when targets/<version>/
// abi.json lists it under "functions" with convention "swift_string_getter"
// (codegen kSwiftStringGetters) and every guard site of that entry verifies.
#pragma once
#import <Foundation/Foundation.h>
#include "../KTCV2Runtime.h"

namespace ktcv2::abi {
// Main-thread-only decisions are the client's business; the bridge calls these
// on whatever thread the app calls the getter.
struct StringGetterClient {
    // Cheap: no allocation. false keeps the native String untouched.
    bool (*gate)(const void *object);
    // native: the original result bridged to NSString (borrowed for this call).
    // Return a +1 NSString to replace it, or nil to keep the native String.
    NSString *(*decide)(const void *object, NSString *native);
};
InstallOutcome HookSwiftStringGetter(uint16_t site, StringGetterClient client);
// True when this target's abi.json entry pins return_callers for the site: the client
// is then called only from those call sites (e.g. 26.9.2 F13: the text view model init).
bool SwiftStringGetterPinned(uint16_t site);
// The String? getter bridge (convention swift_optional_string_getter, F36): same
// client shape; the replacement runs only for calls returning to the abi.json
// entry's pinned call site (caller site + offset), every other call is the original.
// nil results are never offered to the client.
InstallOutcome HookSwiftOptionalStringGetter(uint16_t site, StringGetterClient client);
}  // namespace ktcv2::abi
