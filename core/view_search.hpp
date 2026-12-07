// Bounded search for one view in a view tree (F14 EX-QUO4/EX-QUO7). Pure: the caller
// supplies how to read a node, so the host test runs it on plain structs.
//
// EX-QUO7 (2026-12-01, F23 retest on a test device, build-f56d: reason=incomplete_search via=none):
// the round-2 B14 change counted a branch deeper than the depth bound as an incomplete
// search. The send bar's own subtree is deeper than that, so the very first ancestor
// was "incomplete" and the search stopped before reaching the preview one level up.
// Now:
//  - the depth bound and skipped subtrees (scroll views: the message list, text views)
//    define WHERE a preview may be; nodes outside that domain are not "unvisited";
//  - only running out of the node budget leaves part of the domain unvisited
//    (exhausted); a hit in an exhausted search is not known to be unique;
//  - a match is not descended into (its subviews cannot be another preview).
#pragma once
#include <cstddef>

namespace ktcv2::core::viewsearch {

struct Result {
    const void *found = nullptr;  // the single match, when unique
    bool multiple = false;         // two different matches
    bool exhausted = false;        // the node budget ran out inside the domain
};

// Node: an opaque pointer. Kids(node, fn) calls fn(child) for each child in order.
// Visible(node), Match(node), Skip(node) -> bool.
template <typename Kids, typename Visible, typename Match, typename Skip>
void Search(const void *node, unsigned depth, unsigned maxDepth, unsigned *budget, const Kids &kids,
            const Visible &visible, const Match &match, const Skip &skip, Result *r) {
    if (!node || r->multiple || !visible(node)) return;
    if (depth > maxDepth) return;  // outside the domain, not unvisited
    if (*budget == 0) { r->exhausted = true; return; }
    --*budget;
    if (match(node)) {
        if (r->found && r->found != node) r->multiple = true;
        else r->found = node;
        return;
    }
    if (depth > 0 && skip(node)) return;  // outside the domain (the root itself is searched)
    kids(node, [&](const void *child) {
        Search(child, depth + 1, maxDepth, budget, kids, visible, match, skip, r);
    });
}

// What the lookup concludes for one root: a usable unique hit, or why not.
enum class Outcome { Found, None, Multiple, Incomplete };
inline Outcome Conclude(const Result &r) {
    if (r.multiple) return Outcome::Multiple;
    if (r.found) return r.exhausted ? Outcome::Incomplete : Outcome::Found;
    return r.exhausted ? Outcome::Incomplete : Outcome::None;
}

}  // namespace ktcv2::core::viewsearch
