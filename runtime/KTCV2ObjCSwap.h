// The ObjC method swap behind HookObjC (runtime/engine), split out so the host can
// test its contract (tests/runtime/test_objc_swap.mm) without app sites.
//   - The original is written into the caller's slot BEFORE the replacement is
//     reachable (review H3, 2026-12-01): callers pass the slot their replacement reads.
//   - A class that only inherits the selector gets its own override (class_addMethod);
//     the superclass is never changed.
//   - A method whose IMP already is `replacement` returns the recorded original and
//     changes nothing (review H4: a retry never saves our replacement as the original);
//     without a record it refuses.
//   - A second, different replacement for a placed site is refused (one installer per
//     method, review M2).
//   - On failure the slot is left as it was (a live slot is never cleared).
//   - Review round 2 B13: this project's swaps are serialized (one lock), and an IMP
//     that changed between the live check and the exchange (another installer) is a
//     conflict: the intervening IMP is put back, our slot keeps the reviewed original
//     (any thread already inside our replacement still calls reviewed code), and the
//     swap fails with "conflict". An unreviewed IMP is never adopted as the original.
#pragma once
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <atomic>

namespace ktcv2 {
struct PlacedHook {
    std::atomic<void *> replacement{nullptr};
    std::atomic<void *> original{nullptr};
};
// nullptr on success, else a reason code. `expected` (pointer-auth stripped), when
// not 0, is the reviewed IMP address: the live IMP must still be exactly it right
// before the swap (review M3: a cached site check never covers a later change).
const char *SwapObjCMethod(Class target, SEL sel, const char *types, IMP replacement, IMP *original,
                           PlacedHook *placed, uintptr_t expected = 0);
namespace detail {
// Host tests only: called between the live check and the exchange (null in the tweak).
extern void (*swapBeforeExchange)(Method method);
extern void (*swapBeforeRollback)(Method method);  // test hook: a third installer at the rollback boundary
}
}  // namespace ktcv2
