// F13's live edit observation, offered to F36 (SPEC F36 v2 즉시 갱신).
// F13 owns the only hooks on ChatMessage updateMessage:/updateExtraInfo:
// (history.live.update_message, .update_extra_info); another feature never hooks
// them again, it registers a listener here. Main thread only.
#pragma once
#import <UIKit/UIKit.h>
#include <cstdint>
#include "KTCV2Runtime.h"

namespace ktcv2::f13 {
struct EditEvent {
    int kind;              // 0 MessageRecord, 1 OpenChatMessageRecord
    int64_t chat, log, user, type;
    NSString *stored;      // record.message as stored (normal rooms: ciphertext)
    NSString *extra;       // record.extraInfo
    UITableView *table;    // the room table last drawn, when it is in a window and its delegate is the room controller; else nil
};
using EditListener = void (*)(const EditEvent &event);
// Called after F13 handled the updated model, for every model the app returns from
// updateMessage:/updateExtraInfo: whose record reads as pinned, while F13 is ON.
// Fails when F13's live route is not installed (the caller then has no live part).
// At most two listeners.
InstallOutcome AddEditListener(EditListener listener);
}  // namespace ktcv2::f13
