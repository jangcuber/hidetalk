#include "install_graph.hpp"

namespace ktcv2 { namespace core {

bool InstallOrder(size_t count, const std::vector<GraphEdge> &edges, std::vector<uint8_t> &order) {
    std::vector<int> indegree(count, 0);
    for (const auto &e : edges) {
        if (e.from >= count || e.to >= count || e.from == e.to) return false;
        ++indegree[e.to];
    }
    order.clear();
    std::vector<bool> done(count, false);
    for (size_t step = 0; step < count; ++step) {
        size_t pick = count;
        for (size_t i = 0; i < count; ++i)
            if (!done[i] && indegree[i] == 0) { pick = i; break; }
        if (pick == count) return false;  // cycle
        done[pick] = true;
        order.push_back(static_cast<uint8_t>(pick));
        for (const auto &e : edges)
            if (e.from == pick) --indegree[e.to];
    }
    return true;
}

static bool Satisfied(NodeState s) {
    return s == NodeState::Installed || s == NodeState::NotApplicable;
}

bool DependenciesSatisfied(uint8_t node, const std::vector<GraphEdge> &edges,
                           const std::vector<NodeState> &states) {
    return DependencyReason(node, edges, states) == nullptr;
}

const char *DependencyReason(uint8_t node, const std::vector<GraphEdge> &edges,
                             const std::vector<NodeState> &states) {
    for (const auto &e : edges) {
        if (e.to != node || !e.hard || e.from >= states.size()) continue;
        if (!Satisfied(states[e.from])) return "dependency";
    }
    return nullptr;
}

}}  // namespace ktcv2::core
