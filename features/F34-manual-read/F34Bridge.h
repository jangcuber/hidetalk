// F34 register-preserving bridge for the LOCO send relay thunk (site read.relay.send,
// SPEC C10 call/closure rule). Every LOCO request passes here: x0 request, x1/x2
// completion fn/context, x20 self, LR the caller. The bridge saves x0-x9 and q0-q7
// and asks KTCV2F34RelayDecide(request, &x1, &x2) whether this is our own syncBadge
// request (it may then rewrite the saved x1/x2 to our completion and context).
//   0: restore every saved register (x1/x2 possibly rewritten) and branch to the
//      original with x19-x30 and sp untouched;
//   1: our request failed validation: restore and return 0 (no request ID) to the
//      caller without sending (legacy "manual request rejected").
// tests/abi/test_relay_bridge links this text against an assembly original.
#pragma once
#include <cstdint>

extern "C" void *KTCV2F34RelayOriginal;
extern "C" int32_t KTCV2F34RelayDecide(void *request, void **fn, void **ctx);

#if defined(__arm64e__)
#define KTCV2_F34_STRIP "xpaci x16\n"
#else
#define KTCV2_F34_STRIP ""
#endif

#define KTCV2_F34_RESTORE                 \
    "ldp q6, q7, [sp, #0xc0]\n"           \
    "ldp q4, q5, [sp, #0xa0]\n"           \
    "ldp q2, q3, [sp, #0x80]\n"           \
    "ldp q0, q1, [sp, #0x60]\n"           \
    "ldp x8, x9, [sp, #0x50]\n"           \
    "ldp x6, x7, [sp, #0x40]\n"           \
    "ldp x4, x5, [sp, #0x30]\n"           \
    "ldp x2, x3, [sp, #0x20]\n"           \
    "ldp x0, x1, [sp, #0x10]\n"           \
    "ldp x29, x30, [sp], #0xe0\n"

#define KTCV2_F34_BRIDGE(name)                                              \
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
                     "add x1, sp, #0x18\n"                                  \
                     "add x2, sp, #0x20\n"                                  \
                     "bl _KTCV2F34RelayDecide\n"                            \
                     "cbnz w0, 1f\n"                                        \
                     KTCV2_F34_RESTORE                                      \
                     "adrp x16, _KTCV2F34RelayOriginal@PAGE\n"              \
                     "ldr x16, [x16, _KTCV2F34RelayOriginal@PAGEOFF]\n"     \
                     KTCV2_F34_STRIP                                        \
                     "br x16\n"                                             \
                     "1:\n"                                                 \
                     KTCV2_F34_RESTORE                                      \
                     "mov x0, #0\n"                                         \
                     "ret\n");                                              \
    }

// Native calls (C10 allow-list, abi.json read.call.*). Clang's swift_context is
// the Swift self register x20 (tests/abi checks the registers of each call).
typedef uint32_t (*KTCV2F34SyncBadge)(int64_t room, int64_t cur, int64_t max, int32_t count, void *fn, void *ctx,
                                      void *self __attribute__((swift_context))) __attribute__((swiftcall));
typedef void **(*KTCV2F34SharedAddress)(void) __attribute__((swiftcall));
typedef void (*KTCV2F34Completion)(void *response, void *error, void *context __attribute__((swift_context)))
    __attribute__((swiftcall));
// Our completion: response? x0, error? x1 (both borrowed), our context in x20.
extern "C" __attribute__((swiftcall)) void KTCV2F34Response(void *response, void *error,
                                                           void *context __attribute__((swift_context)));
