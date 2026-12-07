// F19 observe-only bridge for the reaction async API entry (SPEC F19, EX-REA2, C10
// call/closure rule, site reaction.request.entry). The entry is a Swift async
// function: x0 indirect result, x1 chatID, x2 logID, x3..x7 further arguments (x6
// add?, x7 follow?: optional arrays, one nullable reference each), more arguments on
// the caller's stack (the entry pops them), x22 the async context. The bridge saves
// x0-x9 and q0-q7, hands KTCV2F19Observe(chat, log, add, follow) only those four
// values (no array is read or retained), restores every register, and branches to
// the original with sp, x19-x30 untouched, so the native callee sees exactly what
// its caller set. tests/abi/test_reaction_bridge links this text.
#pragma once
#include <cstdint>

extern "C" void *KTCV2F19ReactionOriginal;
extern "C" void KTCV2F19Observe(int64_t chat, int64_t log, const void *add, const void *follow);

#if defined(__arm64e__)
#define KTCV2_F19_STRIP "xpaci x16\n"
#else
#define KTCV2_F19_STRIP ""
#endif

#define KTCV2_F19_BRIDGE(name)                                              \
    extern "C" __attribute__((naked, used)) void name(void) {               \
        asm volatile("stp x29, x30, [sp, #-0xe0]!\n"                        \
                     "mov x29, sp\n"                                        \
                     "stp x0, x1, [sp, #0x10]\n"                            \
                     "stp x2, x3, [sp, #0x20]\n"                            \
                     "stp x4, x5, [sp, #0x30]\n"                            \
                     "stp x6, x7, [sp, #0x40]\n"                            \
                     "stp x8, x9, [sp, #0x50]\n"                            \
                     "stp q0, q1, [sp, #0x60]\n"                            \
                     "stp q2, q3, [sp, #0x80]\n"                            \
                     "stp q4, q5, [sp, #0xa0]\n"                            \
                     "stp q6, q7, [sp, #0xc0]\n"                            \
                     "ldr x0, [sp, #0x18]\n"                                \
                     "ldr x1, [sp, #0x20]\n"                                \
                     "ldr x2, [sp, #0x40]\n"                                \
                     "ldr x3, [sp, #0x48]\n"                                \
                     "bl _KTCV2F19Observe\n"                                \
                     "ldp q6, q7, [sp, #0xc0]\n"                            \
                     "ldp q4, q5, [sp, #0xa0]\n"                            \
                     "ldp q2, q3, [sp, #0x80]\n"                            \
                     "ldp q0, q1, [sp, #0x60]\n"                            \
                     "ldp x8, x9, [sp, #0x50]\n"                            \
                     "ldp x6, x7, [sp, #0x40]\n"                            \
                     "ldp x4, x5, [sp, #0x30]\n"                            \
                     "ldp x2, x3, [sp, #0x20]\n"                            \
                     "ldp x0, x1, [sp, #0x10]\n"                            \
                     "ldp x29, x30, [sp], #0xe0\n"                          \
                     "adrp x16, _KTCV2F19ReactionOriginal@PAGE\n"           \
                     "ldr x16, [x16, _KTCV2F19ReactionOriginal@PAGEOFF]\n"  \
                     KTCV2_F19_STRIP                                        \
                     "br x16\n");                                           \
    }
