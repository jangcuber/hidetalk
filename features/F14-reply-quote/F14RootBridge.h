// F14 root Quick comment result bridge (SPEC C10 exception 2b, 2026-12-03):
// the reply-context value's source getter witness (site quote.root.context_source_getter).
// The native entry is a Swift witness: metadata x0, witness table x1, the value storage
// x20 (swift_context), result an owned (+1) class reference or nil in x0. Same shape as
// F12ProviderBridge.h: the bridge calls the original with every argument register as the
// caller set it (x0-x8, x20-x22, q0-q7; the native takes no stack arguments), saves every
// other result register (x1-x8, q0-q7), asks a C function for the result to return, then
// restores the saved registers and returns to the caller. The C function gets the
// original's x0 and, in x1, the caller's return address (x30 at the bridge entry, saved in
// the bridge frame), so it can check the one pinned call site, and in x2 the witness table
// the caller passed in x1 (saved before the original runs; Codex f14root: the table is
// compared with the pinned one). x19-x28 are callee-saved in both ABIs. tests/abi/test_root_bridge links this exact text against an assembly original.
//
// KTCV2F14RootSource(result, caller, table) -> result to return (the same pointer, or a +1
// replacement only when result is nil). KTCV2F14RootOriginal holds the original entry
// (written by HookFunction before the hook goes live).
#pragma once
#include <cstdint>

extern "C" void *KTCV2F14RootOriginal;
extern "C" const void *KTCV2F14RootSource(const void *result, uintptr_t caller, uintptr_t table);

#if defined(__arm64e__)
#define KTCV2_F14_STRIP "xpaci x16\n"
#else
#define KTCV2_F14_STRIP ""
#endif

#define KTCV2_F14_ROOT_BRIDGE(name)                                                    \
    extern "C" __attribute__((naked, used)) void name(void) {                          \
        asm volatile("stp x29, x30, [sp, #-0xe0]!\n"                                   \
                     "mov x29, sp\n"                                                   \
                     "str x1, [sp, #0xd0]\n"                                           \
                     "adrp x16, _KTCV2F14RootOriginal@PAGE\n"                          \
                     "ldr x16, [x16, _KTCV2F14RootOriginal@PAGEOFF]\n"                 \
                     KTCV2_F14_STRIP                                                   \
                     "blr x16\n"                                                       \
                     "stp x1, x2, [sp, #0x10]\n"                                       \
                     "stp x3, x4, [sp, #0x20]\n"                                       \
                     "stp x5, x6, [sp, #0x30]\n"                                       \
                     "stp x7, x8, [sp, #0x40]\n"                                       \
                     "stp q0, q1, [sp, #0x50]\n"                                       \
                     "stp q2, q3, [sp, #0x70]\n"                                       \
                     "stp q4, q5, [sp, #0x90]\n"                                       \
                     "stp q6, q7, [sp, #0xb0]\n"                                       \
                     "ldr x1, [sp, #0x8]\n"                                            \
                     "ldr x2, [sp, #0xd0]\n"                                           \
                     "bl _KTCV2F14RootSource\n"                                        \
                     "ldp q6, q7, [sp, #0xb0]\n"                                       \
                     "ldp q4, q5, [sp, #0x90]\n"                                       \
                     "ldp q2, q3, [sp, #0x70]\n"                                       \
                     "ldp q0, q1, [sp, #0x50]\n"                                       \
                     "ldp x7, x8, [sp, #0x40]\n"                                       \
                     "ldp x5, x6, [sp, #0x30]\n"                                       \
                     "ldp x3, x4, [sp, #0x20]\n"                                       \
                     "ldp x1, x2, [sp, #0x10]\n"                                       \
                     "ldp x29, x30, [sp], #0xe0\n"                                     \
                     "ret\n");                                                         \
    }
