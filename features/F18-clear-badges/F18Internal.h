// F18 entry points for the features that confirm a read (F34 manual read, F35 own send).
#pragma once
#import <Foundation/Foundation.h>
#include <cstdint>
#include "../../runtime/links.hpp"

namespace ktcv2::f18 {
// Full audit C-36/D-37/E-49 (read thread request, 2026-12-02): after an acknowledged read
// of `room` up to `read` (F34 after SaveBaseline, F35 after a confirmed own send), clear
// that room's positive list badge to 0 as the legacy tweak does. 0 only (inside the C9
// F18 clear exception), through the same pinned updateUnreadCount: on the object's own
// context, no app call under any lock, the room's F17 revision checked before and after
// (reason=raced). No-op unless F18 is installed, the badge is positive and `read` reaches
// the room's last message. Any thread; returns at once (the work runs on the context).
// Reached through runtime/links.hpp so a build without F18 still links (absent: no-op,
// as "F18 not installed").
inline void ClearAfterAcknowledged(id chat, int64_t room, int64_t read) {
    if (const auto fn = links::Get<void (*)(id, int64_t, int64_t)>(links::kF18ClearAfterAck)) fn(chat, room, read);
}
}  // namespace ktcv2::f18
