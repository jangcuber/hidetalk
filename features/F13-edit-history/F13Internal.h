// F13 internal seam between the SQL route (F13EditHistory.mm) and the live route
// (F13Live.mm). Not a public API; both files belong to the same feature.
#pragma once
#import <Foundation/Foundation.h>
#include <optional>
#include <string>
#include "KTCV2Runtime.h"
#include "../../core/history_guard.hpp"

@class UITableView, UITableViewCell;

namespace ktcv2::f13 {
bool On();  // installed and the switch is ON (read each call)
// KAODatabaseCrypto with the author id (normal rooms); nullopt on any doubt.
std::optional<std::string> Decrypt(int64_t user, const std::string &source);
struct Identity {
    core::history::RowKey key;
    std::string stored;  // record.message as stored (ciphertext for normal rooms)
};
std::optional<Identity> IdentityOf(id model);  // Mirror only, main thread
Class RoomTableClass();
// The presentation route (F13Live.mm). Called by KTCV2Install_F13 before the room read observer.
// labelReadable: the StyledLabel field sites verified (post-cell readback, honest draw log);
// captionVariant: the 25.11.3 group (history.view.text_config_init) verified (caption under
// the bubble when the cell shows only the current body).
InstallOutcome InstallLive(bool labelReadable, bool captionVariant);
// The cell's own body views (F13Caption.mm, main thread, by the app's class names). BodyText:
// nullptr and the text the body StyledLabel shows (svc.feed_cell ShownText, only when
// `readable`), or a reason code (classes, views, unread). ShowCaption: F13's caption with
// `history` under the bubble; false when the body is not found. Its frame is set in the
// cell's next layout pass, which then calls `report` once (placed: inside the row height).
const char *BodyText(UITableViewCell *cell, bool readable, NSString **shown);
bool ShowCaption(UITableViewCell *cell, NSString *history, void (^report)(bool placed));
void HideCaption(UITableViewCell *cell);
// The height the caption for `history` needs under the bubble in `table` (13 pt lines,
// at most 8, plus margins); 0 when there is nothing to show.
double CaptionExtraHeight(NSString *history, UITableView *table);
// Display registry shared by the room read observer (any thread) and the live
// edit observer (main thread). `stored` is the stored message the plan came from.
void RegisterDisplay(const core::history::RowKey &key, std::string current, std::string display, unsigned revisions,
                     std::string stored, bool live, uint64_t history = 0);
bool Planned(const core::history::RowKey &key, std::string_view stored, uint64_t history);
// Drops the SQL-derived plan of `key` (review round 2 B5); a live plan stays.
void Withdraw(const core::history::RowKey &key);
}  // namespace ktcv2::f13
