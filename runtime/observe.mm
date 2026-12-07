// Structured log lines and per-node status (ARCHITECTURE "관측과 lab 채널").
// Allowed field names only (C7): no URLs, bodies, names, ids, cursors, paths.
#import "KTCV2Runtime.h"
#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <os/log.h>
#include <set>
#include <string>
#include <vector>

namespace ktcv2 {
namespace {
const char *const kAllowed[] = {
    "f", "ev", "ok", "reason", "site", "entry", "ms", "host", "profile", "count", "explicit",
    "status", "guest", "state", "enabled", "build", "control", "main", "shopper", "friends", "budget",
    "window", "keys", "lab", "nodes", "via",
};
// EX-INS13: the boot constructor sits ahead of this file's static initializers in
// __mod_init_func, so namespace-scope containers here would be built (and wipe what
// boot recorded) only after boot. Constructed on first use instead, never destroyed.
struct State {
    std::mutex lock;
    std::vector<NodeStatus> statuses = std::vector<NodeStatus>(gen::kNodes.size());
    std::vector<std::string> recent;
    std::set<std::string> onceKeys;
};
State &S() {
    static State *state = new State();
    return *state;
}
std::atomic<bool> booted{false};
double bootMs = 0;

bool Allowed(const char *name) {
    for (const char *a : kAllowed)
        if (!std::strcmp(a, name)) return true;
    return false;
}

std::string Render(std::initializer_list<Field> fields) {
    std::string line = "[KTC]";
    for (const auto &f : fields) {
        if (!f.name || !Allowed(f.name)) continue;  // C7: drop, never print
        line += ' ';
        line += f.name;
        line += '=';
        for (char c : f.value) line += (c == ' ' || c == '\n') ? '_' : c;
    }
    return line;
}
}  // namespace

Field::Field(const char *n, double v) : name(n) {
    char buffer[32];
    snprintf(buffer, sizeof(buffer), "%.1f", v);
    value = buffer;
}

void Log(std::initializer_list<Field> fields) {
    const std::string line = Render(fields);
    os_log(OS_LOG_DEFAULT, "%{public}s", line.c_str());
    std::lock_guard<std::mutex> guard(S().lock);
    S().recent.push_back(line);
    if (S().recent.size() > 64) S().recent.erase(S().recent.begin());
}

void LogOnce(const char *onceKey, std::initializer_list<Field> fields) {
    {
        std::lock_guard<std::mutex> guard(S().lock);
        if (!S().onceKeys.insert(onceKey ? onceKey : "").second) return;
    }
    Log(fields);
}

NodeStatus StatusOf(size_t node) {
    std::lock_guard<std::mutex> guard(S().lock);
    return node < S().statuses.size() ? S().statuses[node] : NodeStatus{};
}

void SetStatus(size_t node, NodeState state, const char *reason, double ms) {
    std::lock_guard<std::mutex> guard(S().lock);
    if (node >= S().statuses.size()) return;
    S().statuses[node].state = state;
    S().statuses[node].reason = reason;
    S().statuses[node].ms = ms;
}

int NodeIndex(const char *nodeId) {
    for (size_t i = 0; i < gen::kNodes.size(); ++i)
        if (!std::strcmp(gen::kNodes[i].id, nodeId)) return static_cast<int>(i);
    return -1;
}

void CountRun(const char *nodeId) {
    const int i = NodeIndex(nodeId);
    std::lock_guard<std::mutex> guard(S().lock);
    if (i >= 0) ++S().statuses[i].runs;
}

const char *StateName(NodeState state) {
    switch (state) {
        case NodeState::Pending: return "pending";
        case NodeState::NotApplicable: return "not_applicable";
        case NodeState::Installed: return "installed";
        case NodeState::Failed: return "failed";
        case NodeState::SkippedDependency: return "skipped";
        case NodeState::Off: return "off";
    }
    return "unknown";
}

NSString *UnavailableReason(size_t node) {
    const NodeStatus s = StatusOf(node);
    switch (s.state) {
        case NodeState::Installed: return nil;
        case NodeState::NotApplicable: return @"이 설치 방식에는 해당 없음";
        case NodeState::SkippedDependency: return @"이 설치본의 호환성 확인 실패";
        case NodeState::Off: return @"이 카카오톡 판은 지원하지 않음";
        case NodeState::Pending: return @"설치 전";
        case NodeState::Failed:
            return [NSString stringWithFormat:@"이 빌드의 확인 실패 (%s)", s.reason ? s.reason : "unknown"];
    }
    return nil;
}

NSArray<NSString *> *RecentEvents() {
    std::lock_guard<std::mutex> guard(S().lock);
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:S().recent.size()];
    for (const auto &line : S().recent) [out addObject:@(line.c_str())];
    return out;
}

void BootFinished(double ms) {
    bootMs = ms;
    booted.store(true, std::memory_order_release);
}
bool BootCompleted() { return booted.load(std::memory_order_acquire); }
double BootMilliseconds() { return bootMs; }

}  // namespace ktcv2
