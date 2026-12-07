// runtime/abi: install side of the Swift Bool policy bridge (SPEC C10).
// Stores the client callback, verifies the abi.json entry's guard sites and
// places the function hook whose entry is SwiftBoolPolicy.S (caller in x1) and
// whose body is the Swift-compiled replacement in SwiftBoolPolicy.swift.
#import "KTCV2SwiftBoolPolicy.h"
#include <atomic>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

extern "C" void *KTCV2SwiftBoolPolicyOriginalPointer;  // SwiftBoolPolicy.S
extern "C" void KTCV2SwiftBoolPolicyEntry(void);       // never called from C

namespace {
std::atomic<bool> claimed{false};
std::atomic<bool> live{false};
ktcv2::abi::BoolPolicyClient client{};
}  // namespace

extern "C" void KTCV2SwiftBoolPolicySetClient(int32_t (*)(const void *, int32_t, uintptr_t));

namespace {
int32_t Decide(const void *object, int32_t flag, uintptr_t caller) {
    if (!live.load(std::memory_order_acquire) || !object) return flag;
#if __has_feature(ptrauth_calls)
    caller = reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<void *>(caller), ptrauth_key_return_address));
#endif
    return client.decide(object, flag != 0, caller) ? 1 : 0;
}
}  // namespace

namespace ktcv2::abi {
InstallOutcome HookSwiftBoolPolicy(uint16_t site, BoolPolicyClient c) {
    if (!c.decide) return {false, "argument"};
    const SwiftAbiFunction *entry = nullptr;
    for (const SwiftAbiFunction &g : gen::kSwiftBoolPolicies)
        if (g.site == site) entry = &g;
    if (!entry) return {false, "abi_unlisted"};
    const char *why = nullptr;
    if (!VerifySite(site, &why)) return {false, why};
    for (uint16_t i = 0; i < entry->guardCount; ++i)
        if (!VerifySite(entry->guards[i], &why)) return {false, why};
    bool expected = false;
    if (!claimed.compare_exchange_strong(expected, true)) return {false, "abi_taken"};
    client = c;
    KTCV2SwiftBoolPolicySetClient(&Decide);
    const InstallOutcome r = HookFunction(site, reinterpret_cast<void *>(&KTCV2SwiftBoolPolicyEntry),
                                          &KTCV2SwiftBoolPolicyOriginalPointer);
    if (!r.ok) return r;
    live.store(true, std::memory_order_release);
    return r;
}
}  // namespace ktcv2::abi
