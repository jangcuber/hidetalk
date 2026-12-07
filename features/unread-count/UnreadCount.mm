// svc.unread_count: the single hook on Chat.unreadCount, dispatching to F18's observer
// (native value, observe only) and F15's display function (the value shown). Before
// this service F15 owned the hook and F18 either borrowed it through an F15 export or
// hooked the same getter itself (two installers of one method; tests/sites
// check_hook_installers).
#import "UnreadCount.h"
#include <atomic>
#include <mutex>

namespace {
using ktcv2::unread_count::CountFn;
CountFn originalCount = nullptr;  // published by HookObjC before the hook is reachable
std::atomic<ktcv2::unread_count::Observer> observer{nullptr};
std::atomic<ktcv2::unread_count::Display> display{nullptr};
std::atomic<ktcv2::unread_count::Shown> shown{nullptr};
std::mutex lock;  // registration only
bool ready = false, hooked = false;

int64_t UnreadCount(id self, SEL cmd) {
    const int64_t native = originalCount(self, cmd);
    if (auto o = observer.load(std::memory_order_acquire)) o(self, native);
    const auto d = display.load(std::memory_order_acquire);
    const int64_t value = d ? d(self, native) : native;
    if (auto s = shown.load(std::memory_order_acquire)) s(self, value);
    return value;
}

const char *EnsureHook() {
    if (!ready) return "unread_count";
    if (hooked) return nullptr;
    const ktcv2::InstallOutcome r = ktcv2::HookObjC(ktcv2::gen::kSite_unread_chat_unread_count_getter,
                                                    reinterpret_cast<IMP>(&UnreadCount),
                                                    reinterpret_cast<IMP *>(&originalCount));
    if (!r.ok) return r.reason ? r.reason : "hook";
    hooked = true;
    return nullptr;
}

template <typename Fn>
ktcv2::InstallOutcome Register(const char *feature, Fn fn, std::atomic<Fn> &slot, const char *ev) {
    if (!fn) return {false, "argument"};
    std::lock_guard<std::mutex> g(lock);
    if (slot.load(std::memory_order_acquire)) return {false, "taken"};
    if (const char *why = EnsureHook()) return {false, why};
    slot.store(fn, std::memory_order_release);
    ktcv2::Log({{"f", feature}, {"ev", ev}, {"ok", true}});
    return {true, nullptr};
}
}  // namespace

namespace ktcv2 { namespace unread_count {
InstallOutcome RegisterObserver(const char *feature, Observer fn) { return Register(feature, fn, observer, "unread_observer"); }
InstallOutcome RegisterDisplay(const char *feature, Display fn) { return Register(feature, fn, display, "unread_display"); }
InstallOutcome RegisterShown(const char *feature, Shown fn) { return Register(feature, fn, shown, "unread_shown"); }
CountFn Original() {
    std::lock_guard<std::mutex> g(lock);
    return hooked ? originalCount : nullptr;
}
}}  // namespace ktcv2::unread_count

extern "C" ktcv2::InstallOutcome KTCV2Install_UnreadCount(void) {
    using namespace ktcv2;
    const char *why = nullptr;
    if (!VerifySite(gen::kSite_unread_chat_unread_count_getter, &why)) return {false, why};  // C2
    if (!objc_lookUpClass(gen::kSites[gen::kSite_unread_chat_unread_count_getter].cls)) return {false, "classes"};
    ready = true;
    return {true, nullptr};
}
