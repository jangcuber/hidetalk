// F05 short-form tab ad pages (SPEC F05). Pure decisions: which way the user
// was moving and which pages to try, in order, instead of a settled ad page.
#pragma once
#include <cmath>
#include <vector>

namespace ktcv2 { namespace core {

// +1 = towards higher items (swipe up), -1 = back. Velocity/translation are in
// points, negative y = finger moved up.
struct SwipeHint {
    double velocityY = 0;
    bool hasLast = false;
    int last = 1;            // direction remembered from the last drag
    bool hasNeighbour = false;
    long neighbourItem = 0;  // another visible item of the same section
};

inline int DragDirection(double translationY) { return translationY < 0 ? 1 : -1; }
inline bool DragIsMeaningful(double translationY) { return std::fabs(translationY) > 1; }

inline int SkipDirection(const SwipeHint &hint, long item) {
    if (std::fabs(hint.velocityY) > 20) return hint.velocityY < 0 ? 1 : -1;
    if (hint.hasLast) return hint.last < 0 ? -1 : 1;
    if (hint.hasNeighbour && hint.neighbourItem != item) return hint.neighbourItem < item ? 1 : -1;
    return 1;
}

// Pages to try: first onward in the swipe direction, then the other way. The
// glue stops at the first page that is not an ad; when none, it puts the
// offset back (content is never removed).
inline std::vector<long> SkipCandidates(long from, long count, int direction) {
    std::vector<long> out;
    if (count < 2 || from < 0 || from >= count) return out;
    const int dir = direction < 0 ? -1 : 1;
    for (int step : {dir, -dir})
        for (long item = from + step; item >= 0 && item < count; item += step) out.push_back(item);
    return out;
}

// 2026-12-03 ad-hide review Low: an ad on the last loaded page, reached by a forward swipe,
// has no page after it yet (the app is loading the next ones). Going back at once bounced
// every forward swipe off it until the load finished; wait for new pages a few times first
// (`tries` done so far), then fall back to the other direction as before.
inline constexpr int kWaitTries = 4;  // x 0.5 s
inline bool WaitForMore(long from, long count, int direction, int tries) {
    return direction > 0 && count > 0 && from == count - 1 && tries < kWaitTries;
}

}}  // namespace ktcv2::core
