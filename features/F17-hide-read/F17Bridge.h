// F17 register-preserving bridge for LocoClient.syncMessages / syncBadge (SPEC F17
// paths 3-4, C10, sites read.sync_*.entry). The native entry is a Swift method:
// arguments in x0-x7 (x0 room, x1 cur, x2 max, x3 count, x4/x5 completion), self in
// x20, possibly x8/x21/x22 and vector registers. No C signature ever stands in for
// it: the bridge saves x0-x9 and q0-q7, asks a C function for the new x2 (it gets
// only the Int64 registers and the caller's return address), restores every saved
// register except x2, leaves x19-x29, x30 and sp exactly as the caller set them,
// and branches (not calls) to the original through x16. tests/abi/test_read_bridge
// links this exact text against an assembly original that checks every register.
//
// KTCV2F17SyncDecide(which, lr, cur, max) -> new max. KTCV2F17SyncOriginal[which]
// holds the original entry (written by HookFunction before the hook goes live).
#pragma once
#include <cstdint>

extern "C" void *KTCV2F17SyncOriginal[2];
extern "C" int64_t KTCV2F17SyncDecide(int32_t which, uintptr_t lr, int64_t cur, int64_t max);

#if defined(__arm64e__)
#define KTCV2_F17_STRIP "xpaci x16\n"
#else
#define KTCV2_F17_STRIP ""
#endif

#define KTCV2_F17_BRIDGE(name, which)                                                  \
    extern "C" __attribute__((naked, used)) void name(void) {                          \
        asm volatile("stp x29, x30, [sp, #-0xe0]!\n"                                   \
                     "mov x29, sp\n"                                                   \
                     "stp x0, x1, [sp, #0x10]\n"                                       \
                     "stp x2, x3, [sp, #0x20]\n"                                       \
                     "stp x4, x5, [sp, #0x30]\n"                                       \
                     "stp x6, x7, [sp, #0x40]\n"                                       \
                     "stp x8, x9, [sp, #0x50]\n"                                       \
                     "stp q0, q1, [sp, #0x60]\n"                                       \
                     "stp q2, q3, [sp, #0x80]\n"                                       \
                     "stp q4, q5, [sp, #0xa0]\n"                                       \
                     "stp q6, q7, [sp, #0xc0]\n"                                       \
                     "mov w0, #" #which "\n"                                           \
                     "mov x1, x30\n"                                                   \
                     "ldr x2, [sp, #0x18]\n"                                           \
                     "ldr x3, [sp, #0x20]\n"                                           \
                     "bl _KTCV2F17SyncDecide\n"                                        \
                     "str x0, [sp, #0x20]\n"                                           \
                     "ldp q6, q7, [sp, #0xc0]\n"                                       \
                     "ldp q4, q5, [sp, #0xa0]\n"                                       \
                     "ldp q2, q3, [sp, #0x80]\n"                                       \
                     "ldp q0, q1, [sp, #0x60]\n"                                       \
                     "ldp x8, x9, [sp, #0x50]\n"                                       \
                     "ldp x6, x7, [sp, #0x40]\n"                                       \
                     "ldp x4, x5, [sp, #0x30]\n"                                       \
                     "ldp x2, x3, [sp, #0x20]\n"                                       \
                     "ldp x0, x1, [sp, #0x10]\n"                                       \
                     "ldp x29, x30, [sp], #0xe0\n"                                     \
                     "adrp x16, _KTCV2F17SyncOriginal@PAGE\n"                          \
                     "add x16, x16, _KTCV2F17SyncOriginal@PAGEOFF\n"                   \
                     "ldr x16, [x16, #(" #which " * 8)]\n" KTCV2_F17_STRIP "br x16\n"); \
    }
