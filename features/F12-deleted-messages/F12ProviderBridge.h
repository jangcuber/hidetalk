// F12 EX-DEL12 result bridge for the room table's message provider lookup (site
// history.live.provider_lookup, SPEC C10 2026-12-02). The native entry
// is a Swift function: argument in x0, self in x20, result an owned object (or nil)
// in x0. No C signature stands in for it: the bridge calls the original with every
// argument register as the caller set it (x0-x8, x20-x22, q0-q7; it never moves sp
// before the call except for its own frame, and the native takes no stack
// arguments), then saves every other result register (x1-x8, q0-q7), asks a C
// function for the result to return (it gets only x0), restores the saved registers
// and returns to the caller. x19-x28 are callee-saved in both the native and C ABIs.
// tests/abi/test_provider_bridge links this exact text against an assembly original.
//
// KTCV2F12ProviderObserved(result) -> result to return (the same pointer, or a
// replacement whose ownership it has already balanced). KTCV2F12ProviderOriginal
// holds the original entry (written by HookFunction before the hook goes live).
#pragma once
#include <cstdint>

extern "C" void *KTCV2F12ProviderOriginal;
extern "C" const void *KTCV2F12ProviderObserved(const void *result);

#if defined(__arm64e__)
#define KTCV2_F12_STRIP "xpaci x16\n"
#else
#define KTCV2_F12_STRIP ""
#endif

#define KTCV2_F12_PROVIDER_BRIDGE(name)                                                \
    extern "C" __attribute__((naked, used)) void name(void) {                          \
        asm volatile("stp x29, x30, [sp, #-0xd0]!\n"                                   \
                     "mov x29, sp\n"                                                   \
                     "adrp x16, _KTCV2F12ProviderOriginal@PAGE\n"                      \
                     "ldr x16, [x16, _KTCV2F12ProviderOriginal@PAGEOFF]\n"             \
                     KTCV2_F12_STRIP                                                   \
                     "blr x16\n"                                                       \
                     "stp x1, x2, [sp, #0x10]\n"                                       \
                     "stp x3, x4, [sp, #0x20]\n"                                       \
                     "stp x5, x6, [sp, #0x30]\n"                                       \
                     "stp x7, x8, [sp, #0x40]\n"                                       \
                     "stp q0, q1, [sp, #0x50]\n"                                       \
                     "stp q2, q3, [sp, #0x70]\n"                                       \
                     "stp q4, q5, [sp, #0x90]\n"                                       \
                     "stp q6, q7, [sp, #0xb0]\n"                                       \
                     "bl _KTCV2F12ProviderObserved\n"                                  \
                     "ldp q6, q7, [sp, #0xb0]\n"                                       \
                     "ldp q4, q5, [sp, #0x90]\n"                                       \
                     "ldp q2, q3, [sp, #0x70]\n"                                       \
                     "ldp q0, q1, [sp, #0x50]\n"                                       \
                     "ldp x7, x8, [sp, #0x40]\n"                                       \
                     "ldp x5, x6, [sp, #0x30]\n"                                       \
                     "ldp x3, x4, [sp, #0x20]\n"                                       \
                     "ldp x1, x2, [sp, #0x10]\n"                                       \
                     "ldp x29, x30, [sp], #0xd0\n"                                     \
                     "ret\n");                                                         \
    }
