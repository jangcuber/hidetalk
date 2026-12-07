// runtime/abi: the verified Swift call bridge (SPEC C10 call paragraph, F22).
// The conventions, pinned per site in targets/<version>/abi.json ("functions"):
//   swift_call_borrowed_object  self x20 guaranteed, x0 borrowed class ref, no result
//   swift_call_optional_int64   self x20 guaranteed, Optional<Int64>: payload x0, nil tag w1
//   swift_call_owned_object     self x20 guaranteed, owned (+1) class ref in x0
//   swift_call_static_optional_int64  no instance self (static getter), Optional<Int64>:
//                               payload x0, nil tag w1 (F15 MyProfileIDCache.userID)
//   swift_call_borrowed_pair    self x20 guaranteed, x0 and x1 borrowed class refs, no result
//                               (F23 25.11.3 room screen reply witness)
// The callers are Swift-compiled methods declared with these symbols in an
// NSObject extension (SwiftCall.swift), so self goes in x20 and every argument,
// result and retain/release is the compiler's. These trampolines only branch:
// no register is read or kept, and the pointer is set (swift_call.mm) only after
// the site and all of its guard sites verified (C2). Before that it is 0 and the
// C++ side never reaches the Swift caller.
.text
.p2align 2
.globl _KTCV2SwiftCallBorrowedObjectNative
_KTCV2SwiftCallBorrowedObjectNative:
    adrp x16, _KTCV2SwiftCallBorrowedObjectPointer@PAGE
    ldr x16, [x16, _KTCV2SwiftCallBorrowedObjectPointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.p2align 2
.globl _KTCV2SwiftCallOptionalInt64Native
_KTCV2SwiftCallOptionalInt64Native:
    adrp x16, _KTCV2SwiftCallOptionalInt64Pointer@PAGE
    ldr x16, [x16, _KTCV2SwiftCallOptionalInt64Pointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.p2align 2
.globl _KTCV2SwiftCallOwnedObjectNative
_KTCV2SwiftCallOwnedObjectNative:
    adrp x16, _KTCV2SwiftCallOwnedObjectPointer@PAGE
    ldr x16, [x16, _KTCV2SwiftCallOwnedObjectPointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.p2align 2
.globl _KTCV2SwiftCallStaticOptionalInt64Native
_KTCV2SwiftCallStaticOptionalInt64Native:
    adrp x16, _KTCV2SwiftCallStaticOptionalInt64Pointer@PAGE
    ldr x16, [x16, _KTCV2SwiftCallStaticOptionalInt64Pointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.p2align 2
.globl _KTCV2SwiftCallBorrowedPairNative
_KTCV2SwiftCallBorrowedPairNative:
    adrp x16, _KTCV2SwiftCallBorrowedPairPointer@PAGE
    ldr x16, [x16, _KTCV2SwiftCallBorrowedPairPointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.data
.p2align 3
.globl _KTCV2SwiftCallBorrowedObjectPointer
_KTCV2SwiftCallBorrowedObjectPointer:
    .quad 0
.globl _KTCV2SwiftCallOptionalInt64Pointer
_KTCV2SwiftCallOptionalInt64Pointer:
    .quad 0
.globl _KTCV2SwiftCallOwnedObjectPointer
_KTCV2SwiftCallOwnedObjectPointer:
    .quad 0
.globl _KTCV2SwiftCallStaticOptionalInt64Pointer
_KTCV2SwiftCallStaticOptionalInt64Pointer:
    .quad 0
.globl _KTCV2SwiftCallBorrowedPairPointer
_KTCV2SwiftCallBorrowedPairPointer:
    .quad 0
