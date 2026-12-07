// svc.room_render: the single hook pair on the room table's cellForRow/heightForRow,
// keeping the render scope (controller, table, measuring, index path) that F13's live
// history and F12's live media read, and running consumers' post-cell callbacks in order.
// Before this service F13 owned both hooks (F13Live ScopeGuard); a selector can be hooked
// once only (tests/sites check_hook_installers).
#import "RoomRender.h"
#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>
#include <pthread.h>

namespace {
using CellFn = UITableViewCell *(*)(id, SEL, UITableView *, NSIndexPath *);
using HeightFn = double (*)(id, SEL, UITableView *, NSIndexPath *);
CellFn originalCell = nullptr;      // published by HookObjC before the hook is reachable
HeightFn originalHeight = nullptr;

struct Consumer {
    const char *feature = nullptr;
    int order = 0;
    ktcv2::room_render::AfterCell after = nullptr;
    ktcv2::room_render::WantsHeight wantsHeight = nullptr;
    ktcv2::room_render::AdjustHeight adjust = nullptr;
    bool display = false;   // wants the willDisplayCell scope (DisplayPass)
    bool disabled = false;  // main thread only
};
constexpr unsigned kMaxConsumers = 4;
Consumer consumers[kMaxConsumers];
std::atomic<unsigned> consumerCount{0};  // entries below it are complete (registration on main)
std::mutex registerLock;                 // registration only
bool serviceReady = false, hooked = false;

thread_local ktcv2::room_render::Scope *scope = nullptr;
__weak id lastController;
__weak UITableView *lastTable;
const void *lastControllerRaw = nullptr;

struct ScopeGuard {
    ktcv2::room_render::Scope s;
    ktcv2::room_render::Scope *previous;
    ScopeGuard(id c, UITableView *t, bool measuring, NSIndexPath *p)
        : s{c, t, measuring, p, false}, previous(scope) {
        scope = &s;
        Remember(c, t);
    }
    ~ScopeGuard() { scope = previous; }
    static void Remember(id c, UITableView *t) {
        // A new controller, or the remembered one is gone (a reopened room's controller can
        // reuse the freed address: the raw pointer matches while the weak one is nil;
        // 12/02 regression F13-O4 ev=live reason=window).
        if ((__bridge const void *)c != lastControllerRaw || !lastController || !lastTable) {
            lastControllerRaw = (__bridge const void *)c;
            lastController = c;
            lastTable = t;
        }
    }
};

bool AnyWantsDisplay() {
    const unsigned n = consumerCount.load(std::memory_order_acquire);
    for (unsigned i = 0; i < n; ++i)
        if (!consumers[i].disabled && consumers[i].display) return true;
    return false;
}

bool AnyWantsHeight() {
    const unsigned n = consumerCount.load(std::memory_order_acquire);
    for (unsigned i = 0; i < n; ++i)
        if (!consumers[i].disabled && consumers[i].wantsHeight && consumers[i].wantsHeight()) return true;
    return false;
}

UITableViewCell *Cell(id self, SEL sel, UITableView *table, NSIndexPath *path) {
    if (!pthread_main_np()) return originalCell(self, sel, table, path);
    ScopeGuard g(self, table, false, path);
    UITableViewCell *cell = originalCell(self, sel, table, path);
    const unsigned n = consumerCount.load(std::memory_order_acquire);
    for (unsigned i = 0; i < n; ++i) {
        Consumer &c = consumers[i];
        if (c.disabled || !c.after) continue;
        @try {
            c.after(self, table, path, cell);
        } @catch (__unused NSException *e) {
            c.disabled = true;  // fail closed for that consumer only
            ktcv2::Log({{"f", c.feature}, {"ev", "room_render"}, {"ok", false}, {"reason", "exception"}});
        }
    }
    return cell;
}

double Height(id self, SEL sel, UITableView *table, NSIndexPath *path) {
    if (!pthread_main_np() || !AnyWantsHeight()) return originalHeight(self, sel, table, path);
    ScopeGuard g(self, table, true, path);
    double height = originalHeight(self, sel, table, path);
    const unsigned n = consumerCount.load(std::memory_order_acquire);
    for (unsigned i = 0; i < n; ++i) {
        Consumer &c = consumers[i];
        if (c.disabled || !c.adjust) continue;
        @try {
            height = c.adjust(self, table, path, height);
        } @catch (__unused NSException *e) {
            c.disabled = true;  // fail closed for that consumer only
            ktcv2::Log({{"f", c.feature}, {"ev", "room_render"}, {"ok", false}, {"reason", "exception"}});
        }
    }
    return height;
}

const char *EnsureHooks() {
    if (!serviceReady) return "room_render";
    if (hooked) return nullptr;
    // Order as F13 had it: cellForRow, then heightForRow.
    ktcv2::InstallOutcome r = ktcv2::HookObjC(ktcv2::gen::kSite_history_view_cell_for_row,
                                              reinterpret_cast<IMP>(&Cell), reinterpret_cast<IMP *>(&originalCell));
    if (!r.ok) return r.reason ? r.reason : "hook";
    r = ktcv2::HookObjC(ktcv2::gen::kSite_history_view_height_for_row, reinterpret_cast<IMP>(&Height),
                        reinterpret_cast<IMP *>(&originalHeight));
    if (!r.ok) return r.reason ? r.reason : "hook";  // a placed cell hook passes through with no consumer
    hooked = true;
    return nullptr;
}
}  // namespace

namespace ktcv2 { namespace room_render {
const Scope *Current() { return pthread_main_np() ? scope : nullptr; }

DisplayPass::DisplayPass(id controller, UITableView *table, NSIndexPath *path) {
    if (!pthread_main_np() || !hooked || !controller || ![table isKindOfClass:UITableView.class] ||
        ![path isKindOfClass:NSIndexPath.class] || !AnyWantsDisplay())
        return;
    s_ = Scope{controller, table, false, path, true};
    previous_ = scope;
    scope = &s_;
    pushed_ = true;
    ScopeGuard::Remember(controller, table);
}

DisplayPass::~DisplayPass() {
    if (pushed_) scope = previous_;
}
id LastController() { return lastController; }
UITableView *LastTable() { return lastTable; }

InstallOutcome Register(const char *feature, int order, AfterCell after, WantsHeight wantsHeight,
                        AdjustHeight adjust, bool display) {
    if (!feature || !pthread_main_np()) return {false, "argument"};
    std::lock_guard<std::mutex> g(registerLock);
    const unsigned n = consumerCount.load(std::memory_order_relaxed);
    for (unsigned i = 0; i < n; ++i)
        if (!std::strcmp(consumers[i].feature, feature)) return {false, "taken"};
    if (n == kMaxConsumers) return {false, "full"};
    if (const char *why = EnsureHooks()) return {false, why};
    // Insert in order (registration runs on the main thread, as the hooks do, so no pass
    // reads the array while it shifts).
    unsigned at = n;
    while (at > 0 && consumers[at - 1].order > order) {
        consumers[at] = consumers[at - 1];
        --at;
    }
    consumers[at] = Consumer{feature, order, after, wantsHeight, adjust, display, false};
    consumerCount.store(n + 1, std::memory_order_release);
    Log({{"f", feature}, {"ev", "room_render"}, {"ok", true}, {"count", static_cast<unsigned>(order)}});
    return {true, nullptr};
}
}}  // namespace ktcv2::room_render

extern "C" ktcv2::InstallOutcome KTCV2Install_RoomRender(void) {
    using namespace ktcv2;
    const char *why = nullptr;
    if (!VerifySite(gen::kSite_history_view_cell_for_row, &why)) return {false, why};  // C2
    if (!VerifySite(gen::kSite_history_view_height_for_row, &why)) return {false, why};
    serviceReady = true;
    return {true, nullptr};
}
