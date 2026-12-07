// svc.unread_count API (F15, F18; merge of M4 into M0, 2026-12-01). Chat.unreadCount
// (unread.chat.unread_count_getter) is hooked once, by this service; features register
// instead of hooking the getter themselves (one installer per hooked place, review M2).
#pragma once
#import "KTCV2Runtime.h"
#include <cstdint>

namespace ktcv2 { namespace unread_count {
using CountFn = int64_t (*)(id, SEL);
// Observe only (F18): called with the app's own value on every getter call, any thread.
using Observer = void (*)(id self, int64_t native);
// The value the getter returns (F15, EX-UNR1): called after the observer, any thread.
using Display = int64_t (*)(id self, int64_t native);
// The value the getter returned (F18 EX-BADGE6: what the user saw), after the display
// function; observe only, any thread.
using Shown = void (*)(id self, int64_t shown);

// Each places the hook on the first registration (site verified at service install).
// One observer and one display function; a second registration of either is refused.
InstallOutcome RegisterObserver(const char *feature, Observer observer);
InstallOutcome RegisterDisplay(const char *feature, Display display);
InstallOutcome RegisterShown(const char *feature, Shown shown);
// The app's own getter; nullptr until the hook is placed.
CountFn Original();
}}  // namespace ktcv2::unread_count
