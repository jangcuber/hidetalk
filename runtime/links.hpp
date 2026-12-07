// Cross-feature links (2026-12-02, single-feature builds): a feature that may be left out
// of a build is reached through this registry, never through a weak or plain undefined
// symbol (a weak reference with no definition fails to link a single-feature dylib).
// The providing feature registers its function from a constructor (it exists only when
// that feature is compiled in); a caller gets nullptr when it is absent and gives the same
// answer as before for "feature absent". Header-only: the slots are a function-local POD
// array (constant-initialized, so no dynamic-initializer order issue, EX-DEL9).
#pragma once
#include <atomic>
#include <cstring>

namespace ktcv2::links {
struct Slot {
    std::atomic<const char *> name{nullptr};
    std::atomic<void *> fn{nullptr};
};
inline Slot *Slots() {
    static Slot slots[32];
    return slots;
}
inline std::atomic<unsigned> &Count() {
    static std::atomic<unsigned> count{0};
    return count;
}
// Called from a constructor of the providing feature (before any caller runs).
inline bool Provide(const char *name, void *fn) {
    const unsigned i = Count().fetch_add(1, std::memory_order_acq_rel);
    if (i >= 32 || !name || !fn) return false;
    Slots()[i].fn.store(fn, std::memory_order_release);
    Slots()[i].name.store(name, std::memory_order_release);
    return true;
}
inline void *Find(const char *name) {
    const unsigned n = Count().load(std::memory_order_acquire);
    for (unsigned i = 0; i < n && i < 32; ++i) {
        const char *s = Slots()[i].name.load(std::memory_order_acquire);
        if (s && !std::strcmp(s, name)) return Slots()[i].fn.load(std::memory_order_acquire);
    }
    return nullptr;
}
template <typename Fn> inline Fn Get(const char *name) { return reinterpret_cast<Fn>(Find(name)); }

// The names in use (one place).
inline constexpr const char *kF12ProjectedShown = "f12.projected_shown";        // int32_t(int64_t chat, int64_t log)
inline constexpr const char *kF12ProjectedKind = "f12.projected_kind";          // int32_t(int32_t kind, int64_t, int64_t)
inline constexpr const char *kF12LiveDeleted = "f12.live_deleted";              // int32_t(int64_t chat, int64_t log), main thread
inline constexpr const char *kF18ClearAfterAck = "f18.clear_after_ack";         // void(id, int64_t room, int64_t read)
inline constexpr const char *kF18ClearInstalled = "f18.clear_installed";       // bool(void): installed in clear mode
inline constexpr const char *kF34KnownAccount = "f34.known_account";            // int64_t(void)
inline constexpr const char *kF34TopRoomMyUserID = "f34.top_room_my_user_id";   // int64_t(void)
}  // namespace ktcv2::links
