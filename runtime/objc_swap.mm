// See KTCV2ObjCSwap.h. No app or site knowledge here.
#import "KTCV2ObjCSwap.h"
#include <mutex>
#include <ptrauth.h>

namespace ktcv2 {
namespace detail {
void (*swapBeforeExchange)(Method method) = nullptr;
void (*swapBeforeRollback)(Method method) = nullptr;
}

const char *SwapObjCMethod(Class target, SEL sel, const char *types, IMP replacement, IMP *original,
                           PlacedHook *placed, uintptr_t expected) {
    if (!target || !sel || !types || !replacement || !original || !placed) return "argument";
    static std::mutex swapLock;  // round 2 B13: our installers never race each other
    std::lock_guard<std::mutex> guard(swapLock);
    Method m = class_getInstanceMethod(target, sel);
    if (!m) return "method_missing";
    IMP current = method_getImplementation(m);
    if (!current) return "original";
    // One installer per site (review M2): another replacement on a placed site is refused.
    void *mine = placed->replacement.load(std::memory_order_acquire);
    if (mine && mine != reinterpret_cast<void *>(replacement)) return "site_taken";
    if (current == replacement) {
        void *recorded = placed->replacement.load(std::memory_order_acquire) == reinterpret_cast<void *>(replacement)
                             ? placed->original.load(std::memory_order_acquire) : nullptr;
        if (!recorded) return "already_hooked";
        *original = reinterpret_cast<IMP>(recorded);
        return nullptr;
    }
    if (expected &&
        reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<const void *>(current), ptrauth_key_function_pointer)) !=
            expected)
        return "imp_changed";
    Class super = class_getSuperclass(target);
    const bool own = !super || class_getInstanceMethod(super, sel) != m;
    *original = current;
    std::atomic_thread_fence(std::memory_order_seq_cst);
    if (detail::swapBeforeExchange) detail::swapBeforeExchange(m);
    if (own) {
        IMP previous = method_setImplementation(m, replacement);
        if (previous != current) {
            // Another installer changed the method after our check: put its IMP back and
            // fail. *original stays the reviewed `current` (B13). Codex full N7: only while
            // the method still holds our replacement; a newer installer's IMP is never
            // overwritten (ours then stays reachable only through its original, and
            // forwards to the reviewed `current`). The objc API has no compare-and-swap,
            // so the window is the two calls below.
            if (detail::swapBeforeRollback) detail::swapBeforeRollback(m);
            if (method_getImplementation(m) == replacement) method_setImplementation(m, previous);
            return "conflict";
        }
    } else if (!class_addMethod(target, sel, replacement, types)) {
        return "add_method";
    }
    placed->original.store(reinterpret_cast<void *>(*original), std::memory_order_release);
    placed->replacement.store(reinterpret_cast<void *>(replacement), std::memory_order_release);
    return nullptr;
}
}  // namespace ktcv2
