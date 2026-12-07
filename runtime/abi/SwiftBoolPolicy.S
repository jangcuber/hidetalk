// runtime/abi: the verified Swift Bool policy bridge (SPEC C10, F21 EX-CMT1).
// Contract, pinned per site in targets/<version>/abi.json ("functions",
// convention "swift_bool_policy"): native = Swift instance method, self in x20
// (guaranteed), one Bool argument in w0, Bool result in w0, x19-x28 preserved.
// The replacement and the call to the original are Swift-compiled
// (SwiftBoolPolicy.swift). This file only forwards control. The entry copies the
// caller's return address (x30, untouched by the hook) into x1, the replacement's
// second argument, so the client can require an exact native caller (EX-CMT1).
.text
.p2align 2
.globl _KTCV2SwiftBoolPolicyEntry
_KTCV2SwiftBoolPolicyEntry:
    mov x1, x30
    b _KTCV2SwiftBoolPolicyReplacement

.p2align 2
.globl _KTCV2SwiftBoolPolicyOriginal
_KTCV2SwiftBoolPolicyOriginal:
    adrp x16, _KTCV2SwiftBoolPolicyOriginalPointer@PAGE
    ldr x16, [x16, _KTCV2SwiftBoolPolicyOriginalPointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.data
.p2align 3
.globl _KTCV2SwiftBoolPolicyOriginalPointer
_KTCV2SwiftBoolPolicyOriginalPointer:
    .quad 0
