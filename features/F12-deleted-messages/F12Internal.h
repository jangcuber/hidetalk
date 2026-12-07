// F12-owned query for other features (read thread, F34 EX-MAN7; Codex re-check 11).
#pragma once
#include <cstdint>

#include "../../runtime/links.hpp"
// F12DeletedMessages.mm registers its query in ktcv2::links from a constructor of its own
// translation unit. dyld runs this dylib's constructors in link order before KTCV2Boot
// (runtime/boot.mm is linked last), and no caller runs before boot installs the features,
// so an absent entry means "F12 not compiled in", never "not registered yet".

namespace ktcv2::f12 {
// True when F12 (installed) projected (chatId, serverLogId) this launch, in Message or
// OpenChatMessage: the row was shown live but is stored deleted. Codex re-check 15: still
// true after F12 is switched OFF (a projected row can stay on screen as live until it
// reloads). False when F12 is not installed or never projected that row, and (2026-12-02
// coordinator/read thread, deliberately replacing the 10911dc9 / re-check 16 I9 reading)
// false when F12 is not compiled in: nothing can project a row then, and EX-MAN7 must work
// in F12-less builds as legacy does. Registry only, no DB access; any thread.
inline bool Projected(int64_t chatId, int64_t serverLogId) {
    const auto fn = links::Get<int32_t (*)(int64_t, int64_t)>(links::kF12ProjectedShown);
    return fn && fn(chatId, serverLogId) != 0;
}
// EX-DEL12: whether the row (chat, log) is a media message deleted live while this room
// was open, now drawn from F12's copy of its original model (the cell's model no longer
// says deleted). For EX-MAN7: that row was seen live and then deleted. Main thread only
// (false elsewhere); false when F12 is not compiled in or made no copy.
inline bool LiveDeleted(int64_t chatId, int64_t serverLogId) {
    const auto fn = links::Get<int32_t (*)(int64_t, int64_t)>(links::kF12LiveDeleted);
    return fn && fn(chatId, serverLogId) != 0;
}
}  // namespace ktcv2::f12
