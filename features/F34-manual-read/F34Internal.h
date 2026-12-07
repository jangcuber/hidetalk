// F34 internals used by F35 (and F19): the room screen helpers and the button.
#pragma once
#import <UIKit/UIKit.h>
#include <cstdint>

extern "C" void *KTCV2F34StoredObject(const void *object, const char *name);
extern "C" int64_t KTCV2F34MessageTarget(const void *message, int64_t room);
extern "C" int64_t KTCV2F34MessageAuthor(const void *message);

namespace ktcv2::f34 {
bool Ready();
// F35: treat the room's own confirmed bottom row as the native read acknowledgement.
void EnableOwnSentRows();
// The visible room screen (BaseChattingViewController) on the main thread, or nil.
UIViewController *TopRoom();
id ChatOf(UIViewController *room);
id TableOf(UIViewController *room);
int64_t RoomId(id chat);
// The room table's myUserID through the verified getter only (the object's class must
// resolve it to exactly the reviewed IMP, like F16), else 0. Main thread.
int64_t MyUserID(id table);
// Record an accepted read baseline for `account` (the room screen's myUserID, 0 unknown),
// merged with an earlier confirmed one of the same account only (EX-RD2, EX-RD4).
bool SaveBaseline(int64_t room, int64_t seen, int64_t read, int64_t account);
void Refresh(UIViewController *room);
// F19: is that confirmed row of the room visible; send an automatic read up to it
// (returns the reason code, 0 when the request is awaiting its response).
bool VisibleRow(UIViewController *room, int64_t roomId, int64_t target);
int SendAutomatic(UIViewController *room, int64_t roomId, int64_t ceiling);
}  // namespace ktcv2::f34

// F15 (weak-linked): the visible room table's account ID, 0 when unknown.
extern "C" int64_t KTCV2F34TopRoomMyUserID(void);
// The account of the last room screen that appeared (verified getter), 0 when none yet.
extern "C" int64_t KTCV2F34KnownAccount(void);
