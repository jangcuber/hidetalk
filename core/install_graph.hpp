// Pure install ordering (ARCHITECTURE install graph). No app, UIKit or ObjC.
#pragma once
#include <cstddef>
#include <cstdint>
#include <vector>

namespace ktcv2 { namespace core {

enum class NodeState : uint8_t { Pending, NotApplicable, Installed, Failed, SkippedDependency, Off };

struct GraphEdge { uint8_t from, to; bool hard; };

// Kahn order, ties broken by declaration index. Returns false on a cycle.
bool InstallOrder(size_t count, const std::vector<GraphEdge> &edges, std::vector<uint8_t> &order);

// True when every hard dependency of `node` ended Installed or NotApplicable.
bool DependenciesSatisfied(uint8_t node, const std::vector<GraphEdge> &edges,
                           const std::vector<NodeState> &states);

// A dependency that failed in a way that must disable the dependent.
const char *DependencyReason(uint8_t node, const std::vector<GraphEdge> &edges,
                             const std::vector<NodeState> &states);

}}  // namespace ktcv2::core
