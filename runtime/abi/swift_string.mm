// runtime/abi: install side of the Swift String getter bridge (SPEC C10).
// The C++ here never sees a Swift String: it only stores the client callbacks,
// verifies the abi.json entry's guard sites and places the function hook whose
// replacement is the Swift-compiled body in SwiftStringGetter.swift.
#import "KTCV2SwiftString.h"
#include <atomic>

extern "C" void *KTCV2SwiftStringGetterOriginalPointer;  // SwiftStringGetter.S
extern "C" void KTCV2SwiftStringGetterReplacement(void); // Swift method, never called from C
extern "C" void KTCV2SwiftStringGetterEntry(void);       // asm caller check, never called from C
extern "C" uintptr_t KTCV2SwiftStringGetterCallers[4];   // SwiftStringGetter.S

namespace {
std::atomic<bool> claimed{false};
std::atomic<bool> live{false};
ktcv2::abi::StringGetterClient client{};
}  // namespace

extern "C" void KTCV2SwiftStringGetterSetClient(int32_t (*)(const void *), void *(*)(const void *, const void *));
extern "C" void *KTCV2SwiftOptionalStringGetterOriginalPointer;  // SwiftOptionalStringGetter.S
extern "C" uintptr_t KTCV2SwiftOptionalStringGetterCaller;       // SwiftOptionalStringGetter.S
extern "C" void KTCV2SwiftOptionalStringGetterEntry(void);       // asm entry, never called from C
extern "C" void KTCV2SwiftOptionalStringGetterSetClient(int32_t (*)(const void *), void *(*)(const void *, const void *));

namespace {
int32_t Gate(const void *object) {
    if (!live.load(std::memory_order_acquire) || !object) return 0;
    return client.gate(object) ? 1 : 0;
}

void *Decide(const void *object, const void *native) {
    if (!live.load(std::memory_order_acquire) || !object || !native) return nullptr;
    @autoreleasepool {
        NSString *result = client.decide(object, (__bridge NSString *)native);
        if (![result isKindOfClass:NSString.class]) return nullptr;
        return (__bridge_retained void *)result;  // +1, taken once by the Swift side
    }
}
std::atomic<bool> optionalClaimed{false};
std::atomic<bool> optionalLive{false};
ktcv2::abi::StringGetterClient optionalClient{};

int32_t OptionalGate(const void *object) {
    if (!optionalLive.load(std::memory_order_acquire) || !object) return 0;
    return optionalClient.gate(object) ? 1 : 0;
}

void *OptionalDecide(const void *object, const void *native) {
    if (!optionalLive.load(std::memory_order_acquire) || !object || !native) return nullptr;
    @autoreleasepool {
        NSString *result = optionalClient.decide(object, (__bridge NSString *)native);
        if (![result isKindOfClass:NSString.class]) return nullptr;
        return (__bridge_retained void *)result;  // +1, taken once by the Swift side
    }
}
}  // namespace

namespace ktcv2::abi {
InstallOutcome HookSwiftOptionalStringGetter(uint16_t site, StringGetterClient c) {
    if (!c.gate || !c.decide) return {false, "argument"};
    const SwiftOptionalStringGetter *entry = nullptr;
    for (const SwiftOptionalStringGetter &g : gen::kSwiftOptionalStringGetters)
        if (g.site == site) entry = &g;
    if (!entry) return {false, "abi_unlisted"};
    const char *why = nullptr;
    if (!VerifySite(site, &why) || !VerifySite(entry->callerSite, &why)) return {false, why};
    for (uint16_t i = 0; i < entry->guardCount; ++i)
        if (!VerifySite(entry->guards[i], &why)) return {false, why};
    const uintptr_t caller = SiteAddress(entry->callerSite);
    if (!caller || entry->callerOffset >= gen::kSites[entry->callerSite].length) return {false, "abi_caller"};
    bool expected = false;
    if (!optionalClaimed.compare_exchange_strong(expected, true)) return {false, "abi_taken"};
    optionalClient = c;
    KTCV2SwiftOptionalStringGetterSetClient(&OptionalGate, &OptionalDecide);
    KTCV2SwiftOptionalStringGetterCaller = caller + entry->callerOffset;  // before the hook is placed
    const InstallOutcome r = HookFunction(site, reinterpret_cast<void *>(&KTCV2SwiftOptionalStringGetterEntry),
                                          &KTCV2SwiftOptionalStringGetterOriginalPointer);
    if (!r.ok) return r;
    optionalLive.store(true, std::memory_order_release);
    return r;
}

InstallOutcome HookSwiftStringGetter(uint16_t site, StringGetterClient c) {
    if (!c.gate || !c.decide) return {false, "argument"};
    const SwiftStringGetter *entry = nullptr;
    for (const SwiftStringGetter &g : gen::kSwiftStringGetters)
        if (g.site == site) entry = &g;
    if (!entry) return {false, "abi_unlisted"};  // no verified convention for this site
    const char *why = nullptr;
    if (!VerifySite(site, &why)) return {false, why};
    for (uint16_t i = 0; i < entry->guardCount; ++i)
        if (!VerifySite(entry->guards[i], &why)) return {false, why};
    // Pinned callers (abi.json return_callers): every caller site verifies and its
    // return offset lies inside it, else nothing is placed.
    uintptr_t callers[4] = {};
    if (entry->callerCount > 4 || (entry->callerCount && (!entry->callerSites || !entry->callerOffsets)))
        return {false, "abi_caller"};
    for (uint8_t i = 0; i < entry->callerCount; ++i) {
        if (!VerifySite(entry->callerSites[i], &why)) return {false, why};
        const uintptr_t at = SiteAddress(entry->callerSites[i]);
        if (!at || entry->callerOffsets[i] >= gen::kSites[entry->callerSites[i]].length) return {false, "abi_caller"};
        callers[i] = at + entry->callerOffsets[i];
    }
    bool expected = false;
    if (!claimed.compare_exchange_strong(expected, true)) return {false, "abi_taken"};
    client = c;  // before the hook: the replacement may run as soon as it is placed
    KTCV2SwiftStringGetterSetClient(&Gate, &Decide);
    for (int i = 0; i < 4; ++i) KTCV2SwiftStringGetterCallers[i] = callers[i];  // before the hook too
    // The hook writes the original straight into the trampoline's pointer, so no
    // call can see the replacement without a usable original (engine contract).
    void *target = entry->callerCount ? reinterpret_cast<void *>(&KTCV2SwiftStringGetterEntry)
                                      : reinterpret_cast<void *>(&KTCV2SwiftStringGetterReplacement);
    const InstallOutcome r = HookFunction(site, target, &KTCV2SwiftStringGetterOriginalPointer);
    if (!r.ok) return r;  // hook absent: the client is never called
    live.store(true, std::memory_order_release);
    return r;
}

bool SwiftStringGetterPinned(uint16_t site) {
    for (const SwiftStringGetter &g : gen::kSwiftStringGetters)
        if (g.site == site) return g.callerCount > 0;
    return false;
}
}  // namespace ktcv2::abi
