// F15's proof route as used by F18 OFF (EX-BADGE1). Implemented in F15UnreadLimits.mm.
#pragma once
#import <Foundation/Foundation.h>
#include <cstdint>

namespace ktcv2 { namespace f15 {
// Readonly recount of (server, last] for this room state: > 0 counted, -1 failed for
// this exact state, 0 not yet (a request is queued; on the main thread the room object
// is refreshed when it lands) or the route is absent. *account is the account the
// proof counted own messages for (normal rooms), for F18's final check. local and
// revision are the getter's own local read cursor and F17 store revision (Codex round
// 4 D02): a count is returned only to a getter that sees those same two values.
int64_t KeepRecount(id chat, int64_t room, int64_t server, int64_t last, int64_t native, int64_t local,
                    uint64_t revision, int64_t *account);
// Why KeepRecount gave 0 for this object right now, as a code: "no_route" (the proof
// route is not installed), "no_account" (normal room, no room screen seen yet),
// "queued" (a recount is pending), "wait_no_id"/"wait_full" (no landed waiter could be
// registered: Codex round 4 D16), and the other queue states.
const char *KeepRouteState(id chat);
// F18's completion (EX-BADGE1, N2): called on the main thread with the room object
// when its keep recount lands, so F18 re-reads the object and writes without waiting
// for another getter call. Registered once by F18.
void SetKeepLanded(void (*landed)(id chat));
// The account a new proof would use now (0 unknown; open chats do not use one).
int64_t CurrentAccount(id chat);
// All six cap patches are in place (F15 ON and installed completely): a kept badge
// is not capped at 300.
bool Uncapped();
}}  // namespace ktcv2::f15
