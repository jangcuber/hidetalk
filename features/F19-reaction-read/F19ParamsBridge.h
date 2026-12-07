// F19 observe-only bridge for KakaoTalk 25.11.3 (SPEC F19, EX-REA2, C10; site
// reaction.request.params_encoder). 25.11.3 has no KDIChatReactionAPI: a reaction goes
// out as the HTTP request chats/{chatID}/bubble/reactions, and its parameters come from
// one encoder that all three reaction senders call (the send, the async send and the
// toggle; addresses in the site row why). The encoder is a plain Swift function: x20 points at the request value
// (borrowed, read only), result in x0. Value: +0 chatID Int64, +8 logID Int64, byte
// +0x28 = case (bits 5-7) | reaction type (bits 0-4). The bridge saves x0-x9 and
// q0-q7, hands KTCV2F19ObserveParams(chat, log, packed) only those three values (read
// from the value, nothing retained), restores every register, and branches to the
// original with sp, x19-x30 untouched (x20 is callee-saved in the C call).
#pragma once
#include <cstdint>

extern "C" void *KTCV2F19ParamsOriginal;
extern "C" void KTCV2F19ObserveParams(int64_t chat, int64_t log, uint32_t packed);

#if defined(__arm64e__)
#define KTCV2_F19_PARAMS_STRIP "xpaci x16\n"
#else
#define KTCV2_F19_PARAMS_STRIP ""
#endif

#define KTCV2_F19_PARAMS_BRIDGE(name)                                       \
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
                     "ldr x0, [x20]\n"                                      \
                     "ldr x1, [x20, #0x8]\n"                                \
                     "ldrb w2, [x20, #0x28]\n"                              \
                     "bl _KTCV2F19ObserveParams\n"                          \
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
                     "adrp x16, _KTCV2F19ParamsOriginal@PAGE\n"             \
                     "ldr x16, [x16, _KTCV2F19ParamsOriginal@PAGEOFF]\n"    \
                     KTCV2_F19_PARAMS_STRIP                                 \
                     "br x16\n");                                           \
    }
