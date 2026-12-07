// runtime/abi: the one verified Swift String bridge (SPEC C10, EX-HIS2).
// Contract, pinned per site in targets/<version>/abi.json ("functions"):
//   native getter = Swift instance method, self in x20 (guaranteed: the callee
//   never releases it), no other arguments, result String in x0/x1 (owned, +1).
// The replacement and the call to the original are both compiled by Swift
// (SwiftStringGetter.swift), so every retain/release of the two String words is
// the compiler's. This file only forwards control: no register is read, kept or
// interpreted here, and no C signature ever carries the String value.
//
// Entry (used only when abi.json lists return_callers, e.g. 26.9.2 F13): the
// replacement runs only for calls whose return address (x30) is one of the pinned
// call sites; every other call branches straight to the original with all argument
// and callee-saved registers untouched (x16/x17 and the flags are scratch at a call
// boundary). Unused slots are 0, which no return address equals. Without pinned
// callers the hook targets the replacement directly and Entry is never used.
.text
.p2align 2
.globl _KTCV2SwiftStringGetterEntry
_KTCV2SwiftStringGetterEntry:
    adrp x17, _KTCV2SwiftStringGetterCallers@PAGE
    add x17, x17, _KTCV2SwiftStringGetterCallers@PAGEOFF
    ldr x16, [x17]
    cmp x30, x16
    b.eq Lstring_replacement
    ldr x16, [x17, #8]
    cmp x30, x16
    b.eq Lstring_replacement
    ldr x16, [x17, #16]
    cmp x30, x16
    b.eq Lstring_replacement
    ldr x16, [x17, #24]
    cmp x30, x16
    b.ne _KTCV2SwiftStringGetterOriginal
Lstring_replacement:
    b _KTCV2SwiftStringGetterReplacement

.globl _KTCV2SwiftStringGetterOriginal
_KTCV2SwiftStringGetterOriginal:
    adrp x16, _KTCV2SwiftStringGetterOriginalPointer@PAGE
    ldr x16, [x16, _KTCV2SwiftStringGetterOriginalPointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.data
.p2align 3
.globl _KTCV2SwiftStringGetterOriginalPointer
_KTCV2SwiftStringGetterOriginalPointer:
    .quad 0
// The pinned call sites' return addresses (slide applied), set before the hook is
// placed; 0 = unused slot (never matches).
.globl _KTCV2SwiftStringGetterCallers
_KTCV2SwiftStringGetterCallers:
    .quad 0, 0, 0, 0
