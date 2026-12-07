// runtime/abi: the verified Swift call bridge (SPEC C10).
// A native Swift function may be called only when targets/<version>/abi.json
// lists its site under "functions" with one of the swift_call_* conventions
// (codegen kSwiftCall* tables) and the site and every guard site verify. One
// site per convention per process; the call functions name that site again so
// a caller can never reach a different function than the one it armed.
#pragma once
#import <Foundation/Foundation.h>
#include "../KTCV2Runtime.h"

namespace ktcv2::abi {
// Verifies and arms `site` for the convention its abi.json entry names.
InstallOutcome ArmSwiftCall(uint16_t site);
bool SwiftCallArmed(uint16_t site);
// swift_call_borrowed_object: receiver and object are borrowed for the call.
bool SwiftCallBorrowedObject(uint16_t site, id receiver, id object);
// swift_call_optional_int64: true and *value when armed and the result is non-nil.
bool SwiftCallOptionalInt64(uint16_t site, id receiver, int64_t *value);
// swift_call_static_optional_int64: a static getter's Optional<Int64>; false when nil or not armed.
bool SwiftCallStaticOptionalInt64(uint16_t site, int64_t *value);
// swift_call_owned_object: the native +1 result, released by ARC; nil when not armed.
id SwiftCallOwnedObject(uint16_t site, id receiver);
// swift_call_borrowed_pair: receiver, first (x0) and second (x1) are borrowed for the call.
bool SwiftCallBorrowedPair(uint16_t site, id receiver, id first, id second);
}  // namespace ktcv2::abi
