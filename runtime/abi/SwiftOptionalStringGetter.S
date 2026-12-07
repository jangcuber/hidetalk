// runtime/abi: the verified Swift String? getter bridge (SPEC C10, F36).
// Contract, pinned per site in targets/<version>/abi.json ("functions",
// convention swift_optional_string_getter):
//   native getter = Swift method, self in x20 (guaranteed), no other arguments,
//   result Optional<String> in x0/x1 (owned, +1; nil = x0 0, x1 0).
// Entry adds one thing to the String bridge: it enters the Swift replacement only
// when the return address is the one pinned call site (abi.json caller); every
// other call branches straight to the original with all argument and callee-saved
// registers untouched (x16 and the flags are scratch at a call boundary).
// No register is read for its value except x30, nothing is kept, and no C
// signature ever carries the String? value.
.text
.p2align 2
.globl _KTCV2SwiftOptionalStringGetterEntry
_KTCV2SwiftOptionalStringGetterEntry:
    adrp x16, _KTCV2SwiftOptionalStringGetterCaller@PAGE
    ldr x16, [x16, _KTCV2SwiftOptionalStringGetterCaller@PAGEOFF]
    cmp x30, x16
    b.ne Loptional_original
    b _KTCV2SwiftOptionalStringGetterReplacement
.globl _KTCV2SwiftOptionalStringGetterOriginal
_KTCV2SwiftOptionalStringGetterOriginal:
Loptional_original:
    adrp x16, _KTCV2SwiftOptionalStringGetterOriginalPointer@PAGE
    ldr x16, [x16, _KTCV2SwiftOptionalStringGetterOriginalPointer@PAGEOFF]
#if __arm64e__
    xpaci x16
#endif
    br x16

.data
.p2align 3
.globl _KTCV2SwiftOptionalStringGetterOriginalPointer
_KTCV2SwiftOptionalStringGetterOriginalPointer:
    .quad 0
// The pinned call site's return address (slide applied); 0 = never the replacement.
.globl _KTCV2SwiftOptionalStringGetterCaller
_KTCV2SwiftOptionalStringGetterCaller:
    .quad 0
