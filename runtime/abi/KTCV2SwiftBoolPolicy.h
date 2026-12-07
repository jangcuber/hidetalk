// runtime/abi: the verified Swift Bool policy bridge (SPEC C10).
// One policy slot per process. A site is accepted only when targets/<version>/
// abi.json lists it under "functions" with convention "swift_bool_policy"
// (codegen kSwiftBoolPolicies) and every guard site of that entry verifies.
#pragma once
#import <Foundation/Foundation.h>
#include "../KTCV2Runtime.h"

namespace ktcv2::abi {
struct BoolPolicyClient {
    // Called on whatever thread the app calls the policy. object: the borrowed
    // self; flag: the native argument; caller: the native return address
    // (unsigned). Returns the argument to pass to the original, which runs once.
    bool (*decide)(const void *object, bool flag, uintptr_t caller);
};
InstallOutcome HookSwiftBoolPolicy(uint16_t site, BoolPolicyClient client);
}  // namespace ktcv2::abi
