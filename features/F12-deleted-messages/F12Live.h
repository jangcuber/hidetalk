// F12 EX-DEL12 (2026-12-02): a media row deleted while its room is open
// shows its own bubble at once, as in the legacy tweak. Display only: the room table's
// own previousMessage(chat, log+1) re-reads that one row under a scoped projection
// (F12DeletedMessages.mm, the same row rules, memory and EX-DB1~3 restore as EX-DEL5),
// and the provider lookup bridge (F12ProviderBridge.h) returns that model in place of
// the cell's deleted model only while svc.room_render draws that room table. Nothing
// is written. Main thread only unless noted.
#pragma once
#import <UIKit/UIKit.h>
#include <cstdint>
#include "KTCV2Runtime.h"

namespace ktcv2::f12live {
// The one re-read F12 makes itself (main thread, inside the previousMessage call).
struct ReadScope {
    bool active = false;
    int kind = -1;
    int64_t chat = 0, log = 0, type = 0;
    int hits = 0;              // rows projected under this scope (at most 1)
    void *stmt = nullptr;      // the statement and row that was projected
    int64_t rowId = 0;
};
extern ReadScope scope;  // main thread only

// From F12's display callback: the cell's model is the app's DeletedMessage (facts as
// KTCV2F12CellRow: kind, chat, log, deleted, type, status, scope, thread, user).
void DeletedCell(UITableViewCell *cell, UITableView *table, id controller, const int64_t *facts, id model);
// The room table F12 draws now (from the same callback); another table clears the copies.
void Drawing(id controller);
// F12 switched OFF or its breaker tripped: no copies are kept.
void Clear();
// F12 is ON and its breaker has not tripped (F12DeletedMessages.mm; rechecked at every swap).
bool Allowed();
// A text row deleted while its room is open gets the same re-read and provider swap as
// media (16385 -> 1, the version's TextMessage). The app's DeletedMessage is drawn as a
// centred system cell (25.11.3, and 26.9.2-26.10.3 per EX-DEL13), so EX-DEL2's overlay
// lands in the centre. Ready from the per-version row history.live.text_message_type
// (CheckVariant); a version without the row keeps EX-DEL2's overlay.
bool TextSwap();
// After the rest of F12 installed: the provider hook and the previousMessage call.
// Fails closed alone (EX-DEL2's text overlay and EX-DEL5 stay).
InstallOutcome Install();
// EX-DEL15: this deleted model's re-read is still to come (draw nothing for it yet).
bool Pending(id model);
bool LiveDeletedRow(int64_t chat, int64_t log);  // links::kF12LiveDeleted, main thread
}  // namespace ktcv2::f12live
