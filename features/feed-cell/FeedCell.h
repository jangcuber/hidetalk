// svc.feed_cell API (F22, F23, F12): the open chat join/leave system cell.
// The service owns the room table's willDisplay/didEndDisplaying hooks (one
// each) and calls every registered feature's clear/bind/display callbacks, so
// features never stack their own hooks on those selectors. It also offers the stored
// text of a cell's text views. The Swift snapshot of the cell itself
// (FeedCellReflection.swift) is called from each feature's own Swift.
#pragma once
#include <type_traits>
#import <UIKit/UIKit.h>
#import "KTCV2Runtime.h"

namespace ktcv2 { namespace feed_cell {
// The exact runtime class of the system message cell in a chat room table.
inline constexpr const char kSystemCellClass[] =
    "_TtGC10ChatBubble14FeedBubbleCellC9KakaoTalk29TalkSystemBubbleCellViewModelCS1_31TalkSystemBubbleCellCoordinator_";
bool Ready();
bool IsSystemCell(id view);  // exact class name, no reflection

// Main thread. clear: before the table's original willDisplay and
// didEndDisplaying, for every cell (remove only what the feature attached).
// bind: after the original willDisplay, for system cells only.
// display (optional): after the original willDisplay, for every cell of any
// class, with the table controller (the hooked method's self) and the table;
// for features that decorate ordinary bubbles (F12). A binder sets bind or
// display or both; clear is optional when display undoes its own work.
struct Binder {
    void (*clear)(UIView *cell);
    void (*bind)(UIView *cell);
    // No default member initializer (EX-DEL9): it made Binder's default constructor
    // non-trivial, so the namespace-scope `binders` array in FeedCell.mm was
    // dynamically initialized after the boot constructor had registered F12, which
    // reset `display` to null (EX-INS13 ordering). An aggregate stays zero-initialized
    // statically; `{clear, bind}` still leaves display null.
    void (*display)(id controller, UITableView *table, UITableViewCell *cell);
};
// The boot constructor registers binders before this image's other initializers run:
// any non-trivial initialization of `binders` would erase them (EX-DEL9).
static_assert(std::is_trivially_default_constructible<Binder>::value, "Binder must stay an aggregate without initializers");
// Places the two hooks on the first registration (C2: their sites verified at
// service install). At most four binders. The table controller class is the
// feed_cell.will_display site's class. A binder with bind is refused
// ("feed_cell_system") where neither system cell group (optional_sites: 26.x ranges.12,
// 25.11.3 fields.join_message_users) verifies.
InstallOutcome RegisterBinder(Binder binder);
// Places the two hooks without a binder (svc.room_render's willDisplay scope for F13,
// RoomRender.h DisplayPass). Main thread; idempotent.
InstallOutcome EnsureDisplayHooks();

// The text a UILabel shows, or the stored text of a StyledLabel (or the feed
// cell's StyledLabel subclass); nil otherwise. Never calls a Swift getter.
NSString *ShownText(UIView *view);
// {text, frame?, yOffset?} of a StyledLabel, else nil.
NSDictionary *StyledLabelSnapshot(UIView *view);
// The guard the last cell snapshot stopped at (0 = complete; a number only,
// logged as a reason code by features, C7). Main thread.
int LastStage();
// One "ev=bind" line per (feature, outcome) for the device comparison.
void LogBind(const char *feature, bool ok, const char *reason, int stage);
// The chat message model (ChatMessage subclass) a bubble cell shows now, by Mirror
// (cell.coordinator.chatSubmenuHandler.message), or nil. Independent of the
// service's hooks: a caller lists receipts.fields.chat_bubble_cell,
// .bubble_coordinator and .submenu_handler in its own sites (C2). Main thread.
id BubbleMessage(UIView *cell);
inline bool Visible(UIView *view) { return view && !view.hidden && view.alpha > 0.01; }
}}  // namespace ktcv2::feed_cell
