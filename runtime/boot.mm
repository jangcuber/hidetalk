// Constructor: identity -> install graph (services, then features; the settings
// entries are services, so nothing is hooked when identity fails) -> C4 alert.
// Install order comes from feature.json/services.json declarations (EX-INS10),
// never from call order here. Each installer is timed (EX-INS11).
#import "KTCV2Runtime.h"
#import "KTCV2Hooks.h"
#include <fcntl.h>
#include <mach/mach_time.h>
#include <unistd.h>
#include <atomic>
#include <vector>
#if KTCV2_RULE_RUNTIME
#include "../rule/rule_apply.hpp"
#endif
#include "../core/prefs.hpp"
#include "../appgroup/KTCAppGroup.h"

namespace ktcv2 {
namespace {
constexpr double kInstallerBudgetMs = 20.0;

double Since(uint64_t start) {
    static mach_timebase_info_data_t base;
    if (base.denom == 0) mach_timebase_info(&base);
    return double(mach_absolute_time() - start) * base.numer / base.denom / 1e6;
}

std::vector<core::GraphEdge> Edges() {
    std::vector<core::GraphEdge> edges;
    for (const auto &e : gen::kEdges) edges.push_back({e.from, e.to, e.hard});
    return edges;
}

void MarkAll(NodeState state, const char *reason) {
    for (size_t i = 0; i < gen::kNodes.size(); ++i) SetStatus(i, state, reason, 0);
}
}  // namespace

size_t RunInstallGraph() {
    const auto edges = Edges();
    std::vector<uint8_t> order;
    if (!core::InstallOrder(gen::kNodes.size(), edges, order)) {
        MarkAll(NodeState::Failed, "graph");
        Log({{"ev", "graph"}, {"ok", false}, {"reason", "cycle"}});
        return gen::kNodes.size();
    }
    std::vector<NodeState> states(gen::kNodes.size(), NodeState::Pending);
    const uint8_t host = CurrentHostMask();
    for (uint8_t index : order) {
        const Node &node = gen::kNodes[index];
        if (!(node.hosts & host)) {
            states[index] = NodeState::NotApplicable;
            SetStatus(index, states[index], nullptr, 0);
            continue;
        }
#if KTCV2_RULE_RUNTIME
        if (rule::Active()) {   // SPEC C2c (after the host check: nodes of other hosts stay NotApplicable): on a rule-built table only screen-only nodes with every site found
            const bool allowed = rule::NodeAllowed(index);
            rule::NodeDecided(allowed);
            if (!allowed) {
                states[index] = NodeState::Off;
                SetStatus(index, states[index], "rule_not_allowed", 0);
                Log({{"f", node.id}, {"ev", "install"}, {"ok", false}, {"reason", "rule_not_allowed"}});
                continue;
            }
        }
#endif
        if (const char *why = core::DependencyReason(index, edges, states)) {
            states[index] = NodeState::SkippedDependency;
            SetStatus(index, states[index], why, 0);
            Log({{"f", node.id}, {"ev", "install"}, {"ok", false}, {"reason", why}});
            continue;
        }
        const uint64_t start = mach_absolute_time();
        InstallOutcome outcome = node.install ? node.install() : InstallOutcome{false, "installer"};
        const double ms = Since(start);
        states[index] = outcome.ok ? NodeState::Installed : NodeState::Failed;
        SetStatus(index, states[index], outcome.reason, ms);
        Log({{"f", node.id}, {"ev", "install"}, {"ok", outcome.ok}, {"reason", outcome.reason}, {"ms", ms}});
        if (ms > kInstallerBudgetMs)
            Log({{"f", node.id}, {"ev", "slow"}, {"ms", ms}, {"budget", kInstallerBudgetMs}});
    }
    size_t failed = 0;
    for (NodeState st : states) failed += st == NodeState::Failed ? 1 : 0;
    return failed;
}

}  // namespace ktcv2

namespace {
// errno of opening the app's preferences plist; 0 when it opened or does not exist.
int PrefsOpenErrno() {
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
    if (!bundle.length) return 0;
    NSString *path = [NSHomeDirectory() stringByAppendingFormat:@"/Library/Preferences/%@.plist", bundle];
    const int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd >= 0) { close(fd); return 0; }
    return errno == ENOENT ? 0 : errno;
}

void BootNow(uint64_t start, bool deferred) {
    using namespace ktcv2;
    LabApplyPendingPrefs();
    const char *reason = nullptr;
    const bool identity = VerifyIdentity(&reason);
    size_t failed = 0;
    if (identity) {
        failed = RunInstallGraph();
    } else {
        for (size_t i = 0; i < gen::kNodes.size(); ++i) SetStatus(i, NodeState::Off, reason, 0);
        ScheduleUnsupportedNotice(reason);  // C2b: tells the user why nothing is on
    }
    SchedulePrivacyAlert();
#if KTCV2_RULE_RUNTIME
    rule::AfterInstall();
#endif
    const double ms = Since(start);
    BootFinished(ms);
    // Smoke line (EX-INS9 equivalent): profile accepted + host kind + total time.
    // Full audit E-35: the boot line is ok only when the identity matched and no node
    // failed to install; count = failed nodes (their own install lines say why).
    Log({{"ev", "boot"}, {"ok", identity && failed == 0}, {"profile", identity ? gen::ActiveTarget().version : "none"}, {"host", HostName(CurrentHost())},
         {"reason", identity ? (failed ? "nodes" : (deferred ? "deferred" : nullptr)) : reason}, {"count", (unsigned)failed}, {"ms", ms}});
    LabWriteStatus();
}

// Edge review O1: switches cannot be read yet (protected data before the first unlock).
// Nothing is installed until they can: on the main queue (the first runloop turn; a
// prewarmed process resumes there after the user unlocks and opens the app) or when
// protected data or the app becomes available. Exactly once.
void DeferBoot(int err) {
    using namespace ktcv2;
    Log({{"ev", "boot_deferred"}, {"ok", false}, {"reason", "prefs_locked"}, {"count", (unsigned)err}});
    static std::atomic<bool> done{false};
    void (^attempt)(void) = ^{
        if (done.load()) return;
        // The system's own answer wins over the file probe (review of O1, M-2): if UIKit
        // says protected data is available, install even when the open still fails.
        id app = [NSClassFromString(@"UIApplication") valueForKey:@"sharedApplication"];
        const bool available = app && [[app valueForKey:@"protectedDataAvailable"] boolValue];
        if (!available && core::PrefsLocked(PrefsOpenErrno())) return;
        if (done.exchange(true)) return;
        // A process that read its defaults while locked can keep an empty view (M-4).
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
        @autoreleasepool { BootNow(mach_absolute_time(), true); }
    };
    for (NSString *name in @[@"UIApplicationProtectedDataDidBecomeAvailable", @"UIApplicationDidFinishLaunchingNotification",
                             @"UIApplicationDidBecomeActiveNotification", @"UIApplicationWillEnterForegroundNotification"])
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *) { attempt(); }];
    dispatch_async(dispatch_get_main_queue(), attempt);
}
}  // namespace

namespace {
void AppGroupLog(const char *ev, int ok, const char *reason, unsigned count, const char *via) {
    ktcv2::Log({{"ev", ev}, {"ok", ok != 0}, {"reason", reason}, {"count", count}, {"via", via}});
}
}  // namespace

__attribute__((constructor)) static void KTCV2Boot(void) {
    @autoreleasepool {
        using namespace ktcv2;
        const uint64_t start = mach_absolute_time();
        Log({{"ev", "constructor"}, {"host", HostName(CurrentHost())}});
        // SPEC EX-INS16: the signed app's own group names follow the granted group before
        // the app reads them, whatever the identity check or the prefs lock decide below.
        // The DEB keeps the original signature; LiveContainer maps groups itself.
        if (CurrentHost() == Host::Ipa) KTCAppGroupInstall(&AppGroupLog);
        const int err = PrefsOpenErrno();
        if (core::PrefsLocked(err)) { DeferBoot(err); return; }
        BootNow(start, false);
    }
}
