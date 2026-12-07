// F17 internals shared with the features that build on it (F18, F34, F35, F19).
#pragma once
#import <Foundation/Foundation.h>
#include <cstdint>
#include "../../core/read_cursor_policy.hpp"
#include "../../runtime/links.hpp"

namespace ktcv2::f17 {
// Hiding is installed and active for this launch (C6: decided at launch).
bool Active();
// The room's saved network cursor (tweak-owned NSUserDefaults store).
core::read::CursorEntry Load(int64_t room);
// Increases on every save to the cursor store (any room). F18's kept badge compares it
// before and after its write (EX-BADGE1, Codex round 3 #5).
uint64_t StoreRevision();
// That room's cursor-store revision (Codex round 4 D09): changes when that room's cursors
// are saved or the whole store is cleared, never for another room's save.
uint64_t Revision(int64_t room);
// An accepted manual read replaces the room's baseline (F34, EX-RD2), for `account`
// (EX-RD4: the room screen's verified myUserID; 0 unknown is stored without an account).
void SaveConfirmed(int64_t room, int64_t seen, int64_t read, int64_t account);
// EX-RD4: a room screen of `account` appeared (F34, main thread); kept as the persistent
// owner estimate for the network getter before this process sees a room screen.
void NoteAccount(int64_t account);
// The last room screen's verified account (F34, atomic, any thread), 0 unknown or F34 absent.
inline int64_t KnownAccount() {
    const auto known = links::Get<int64_t (*)(void)>(links::kF34KnownAccount);
    return known ? std::max<int64_t>(known(), 0) : 0;
}
// EX-RD4: the room's record as `account` (0 unknown) may use it with local read `local`:
// another account's record is absent; an account-unknown confirmed read ahead of `local` is
// not trusted (core::read::EffectiveEntry). Main-thread consumers (F15, F18, F34) use this.
inline core::read::CursorEntry LoadFor(int64_t room, int64_t account, int64_t local) {
    return core::read::EffectiveEntry(Load(room), {account, account > 0}, local);
}
// Room ID and local cursors of a Chat object through the verified getters
// (original IMPs). Returns false when the object is not a Chat.
bool ChatCursors(id chat, int64_t *room, int64_t *localSeen, int64_t *localRead);
// Called on the main thread when the app's ~10 s read refresh was skipped (F34 hook point).
using UpseenObserver = void (*)(id controller);
void SetUpseenObserver(UpseenObserver observer);
}  // namespace ktcv2::f17
