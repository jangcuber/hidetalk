// F13 presentation route (SPEC F13 v2 표시·실시간, C10 브리지 규칙, EX-HIS2..5).
// Rows come from the room read observer (F13EditHistory.mm, reopened room) and
// from an edit that arrives while the room is open (below); both only register.
//   1. ChatMessage updateMessage:/updateExtraInfo: (ObjC; the only way to reach
//      their Swift bodies) hands us the updated model. Its record (Mirror) gives the
//      row, the plain current body and modifyHistory; core PlanDisplay builds the
//      same display text the SQL route would (EX-HIS1 store included).
//   2. While the room table runs tableView:cellForRowAtIndexPath:,
//      tableView:heightForRowAtIndexPath: or tableView:willDisplayCell:forRowAtIndexPath:
//      (svc.feed_cell's hook, room_render DisplayPass; 26.10.3 binds own sent bubbles'
//      text there), the native body getter (Swift, String
//      result) goes through runtime/abi's verified bridge; for exactly that row and
//      exactly its current body it returns the display text (EX-HIS4 rechecks).
//      Outside those calls (copy, reply quote, edit window, DB writes) the getter is
//      native, so expanded text never reaches them (EX-HIS3, EX-HIS5).
//   3. 120 ms later (legacy timing) the row is reloaded only if the native
//      re-render did not already draw and measure it expanded, and only the one
//      visible cell whose model already is the app's updated model (EX-HIS7: never
//      redraw before the app applied its own update, never other rows).
//   4. Listeners (F36, F13EditEvents.h) hear every updated model afterwards.
//   5. After the app's cellForRow returned (svc.room_render post-cell callback), the
//      cell's own body label is read back: `ev=draw`/`ev=live ... state=1 ok=1` only
//      when it shows the display text (via=label) or, in the 25.11.3 caption variant,
//      when F13's own caption is in the cell (via=caption; there the label's readback is
//      not trusted, device r8 read the display text while the bubble drew the current one). 25.11.3 (iOS 16, device r7)
//      measures the expanded text (the row grows) but its bubble keeps the current text:
//      the cell binds a TalkTextContentViewModel whose Text config was built from the
//      getter outside the cell pass (init: history.view.text_config_init). There the
//      earlier versions go into a tweak-owned caption under the bubble, in the space the
//      measured height already holds (ChatTextView.text is never set or hooked, EX-HIS2).
//      Device r11: there the getter never returns the display text (an insert rebuilt
//      the model inside a pass and sized the bubble for it); the row's extra room comes
//      from svc.room_render's height callback (AdjustHeight) instead.
// Main thread only; every doubt returns the native String (C3).
#import "F13Internal.h"
#import "../../runtime/abi/KTCV2SwiftString.h"
#import <UIKit/UIKit.h>
#include <pthread.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>
#include "../../core/history_live.hpp"
#include "../../core/revision_merge.hpp"
#import "KTCV2Revisions.h"
#import "../feed-cell/FeedCell.h"
#import "F13EditEvents.h"
#import "../room-render/RoomRender.h"

extern "C" int32_t KTCV2F13LiveRecord(const void *model, int64_t *facts, void **message, void **extra);
extern "C" int32_t KTCV2F13LiveRecordHere(const void *model, int64_t *facts, void **message, void **extra);

namespace {
using namespace ktcv2;
namespace h = ktcv2::core::history;
using UpdateFn = id (*)(id, SEL, id);

UpdateFn originalUpdateMessage = nullptr, originalUpdateExtra = nullptr;
Class tableClass = Nil;
bool ready = false;  // every hook placed (set once on the main thread at install)

// The registry is filled from database threads (room reads) and the main thread.
std::mutex registryLock;
h::LiveRegistry registry;
// Main-thread state.
h::LiveBreaker breaker;
h::LivePending pending;
std::atomic<bool> anyEntry{false};
unsigned liveLogs = 0;
f13::EditListener listeners[2] = {};
unsigned listenerCount = 0;

// The render scope is svc.room_render's (2026-12-02: it owns the cellForRow /
// heightForRow hooks this file placed before; no behavior change).
bool deciding = false;    // our own Mirror reads never re-enter the decision
// 26.9.2 (abi.json return_callers): the bridge calls the client only from the text view
// model init (the bubble's text), never from the height-key callers, so the bubble's
// text and its measured height both come from that one place. That init is not always
// inside cellForRow/heightForRow, so the room table is then the last drawn one.
bool pinned = false;
// Post-cell readback (set once at install). readable: the StyledLabel field sites
// (feed_profile.fields.styled_label*) verified; captionMode: the 25.11.3 variant (above).
bool readable = false, captionMode = false;
// The cell pass in which Decide expanded a registered row (checked in AfterCell).
// No member initializers: constant-initialized, never re-run after boot (EX-DEL9).
struct Hit {
    const room_render::Scope *scope;
    bool first;  // the entry had not been drawn in a cell pass before
};
Hit hit = {nullptr, false};
// Caption variant (device r11): the getter never returns the display text there (on an
// insert the app sized the bubble itself for it); the height pass notes the edited row
// instead and AdjustHeight adds the caption's room to the app's own height.
struct HeightNote {
    const room_render::Scope *scope = nullptr;
    std::string display, current;
    h::RowKey key;
};
HeightNote note;
// 25.11.3 in-bubble route (2026-12-05): the one getter call inside
// KakaoTalk.TalkTextContentViewModel's init (site history.view.text_config_init, verified
// by the caption group) builds the Text config the app sizes the bubble and the row from.
// Only that call gets the display text, so the app itself makes the bubble (and the row,
// and the time label's place) as big as the full display text.
// Device r20: the body then draws the whole display text itself (ChatTextView takes it from
// that config), so nothing is drawn by the tweak; AfterCell only confirms it (via=bubble).
// The return address is the instruction after that blr (+0xa4c into the SHA-pinned body);
// 0 = the route is off (every other version, or the caption group absent).
constexpr uintptr_t kConfigCallReturn = 0xa4c;
uintptr_t configReturn = 0;
bool configCall = false;  // Gate saw that return address on this getter call (main thread)

void LiveLog(std::initializer_list<Field> fields) {
    if (liveLogs >= 64) return;  // counts only (C7), bounded per process
    ++liveLogs;
    Log(fields);
}

// svc.room_render scopes the height pass only while this returns true (as F13's own hook
// did: only with a registered entry).
bool WantsHeight() { return anyEntry.load(std::memory_order_relaxed); }

// ---- bridge client (runtime/abi) ----
// True when one of the few innermost frame records (arm64 keeps one per non-leaf frame;
// the bridge's Swift replacement, entered by a plain branch from the hooked getter,
// saves the app's return address in its own) returns to the pinned Text config call.
// Read only, bounded to this thread's stack; an exact address, so a miss only means native.
bool CalledFromConfig() {
    if (!configReturn) return false;
    pthread_t self = pthread_self();
    const uintptr_t hi = reinterpret_cast<uintptr_t>(pthread_get_stackaddr_np(self));
    const uintptr_t lo = hi - pthread_get_stacksize_np(self);
    uintptr_t fp = reinterpret_cast<uintptr_t>(__builtin_frame_address(0));
    for (unsigned i = 0; i < 8; ++i) {
        if (fp < lo || fp > hi - 16 || (fp & 7)) return false;
        const uintptr_t *record = reinterpret_cast<const uintptr_t *>(fp);
        uintptr_t lr = record[1];
#if __has_feature(ptrauth_calls)
        lr = reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<void *>(lr), ptrauth_key_return_address));
#endif
        if (lr == configReturn) return true;
        if (record[0] <= fp) return false;
        fp = record[0];
    }
    return false;
}

bool Gate(const void *) {
    if (!pthread_main_np() || deciding || !anyEntry.load(std::memory_order_relaxed)) return false;
    configCall = CalledFromConfig();
    return configCall || pinned || room_render::Current();
}

// The in-bubble route (above): the display text for the Text config of an edited row's
// current model, in or out of a render pass (r7: a live edit builds it outside one).
NSString *ConfigText(const void *object, NSString *native) {
    deciding = true;
    struct Reset { ~Reset() { deciding = false; } } reset;
    if (!f13::On()) return nil;
    NSData *bytes = [native dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!bytes.length) return nil;
    const std::string_view text(static_cast<const char *>(bytes.bytes), bytes.length);
    {
        std::lock_guard<std::mutex> guard(registryLock);
        if (!registry.MayMatch(bytes.length)) return nil;
    }
    const std::optional<f13::Identity> who = f13::IdentityOf((__bridge id)object);
    if (!who) return nil;
    std::lock_guard<std::mutex> guard(registryLock);
    h::LiveEntry *entry = registry.Find(who->key, text);
    if (!entry) return nil;
    if (breaker.Tripped() || breaker.Observe(CACurrentMediaTime())) {
        LogOnce("F13.config.overheat", {{"f", "F13"}, {"ev", "config"}, {"ok", false}, {"reason", "overheat"}});
        return nil;
    }
    entry->inBubble = true;
    CountRun("F13");
    LogOnce("F13.config", {{"f", "F13"}, {"ev", "config"}, {"ok", true}, {"count", entry->revisions}});
    return [[NSString alloc] initWithBytes:entry->display.data() length:entry->display.size()
                                  encoding:NSUTF8StringEncoding];
}

NSString *Decide(const void *object, NSString *native) {
    if (configCall) {
        configCall = false;
        return pthread_main_np() && !deciding ? ConfigText(object, native) : nil;
    }
    const room_render::Scope *scope = room_render::Current();
    if (!pthread_main_np() || (!scope && !pinned) || deciding) return nil;
    deciding = true;
    struct Reset { ~Reset() { deciding = false; } } reset;
    NSData *bytes = [native dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!bytes.length) return nil;
    const std::string_view text(static_cast<const char *>(bytes.bytes), bytes.length);
    h::ExpandFacts f;
    f.featureOn = f13::On();
    f.mainThread = true;
    f.renderScope = true;
    id controller = scope ? scope->controller : room_render::LastController();
    UITableView *table = scope ? scope->table : room_render::LastTable();
    // Outside a draw/measure scope (26.9.2 pinned model init) the last room must still be on
    // screen: a room covered by another screen keeps its weak refs (EX-HIS11 keeps this check).
    f.roomTable = controller && [controller isKindOfClass:tableClass] && table.delegate == controller &&
                  (scope || table.window != nil);
    f.tripped = breaker.Tripped();
    {
        std::lock_guard<std::mutex> guard(registryLock);
        if (!registry.MayMatch(bytes.length)) return nil;  // cheap: no Mirror for most rows
    }
    // Mirror outside the lock (database threads register rows meanwhile).
    const std::optional<f13::Identity> who =
        f.featureOn && f.roomTable ? f13::IdentityOf((__bridge id)object) : std::nullopt;
    std::lock_guard<std::mutex> guard(registryLock);
    h::LiveEntry *entry = who ? registry.Find(who->key, text) : nullptr;
    f.identity = who && registry.Get(who->key) != nullptr;
    f.current = entry != nullptr;
    if (const char *reason = h::DecideExpand(f)) {
        if (f.identity)
            LogOnce(("F13.live." + std::string(reason)).c_str(), {{"f", "F13"}, {"ev", "live"}, {"ok", false}, {"reason", reason}});
        return nil;
    }
    if (breaker.Observe(CACurrentMediaTime())) {
        Log({{"f", "F13"}, {"ev", "live"}, {"ok", false}, {"reason", "overheat"}});
        return nil;
    }
    if (pinned) {
        // state 3 pinned model init outside the render passes (26.9.2), 4 inside one
        const int state = scope ? 4 : 3;
        const bool seenBefore = entry->cell && entry->height;
        if (!seenBefore && entry->live)
            LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", true}, {"state", state}, {"count", entry->revisions}});
        if (!seenBefore && !entry->live)  // reopened rows: one line per pass kind (C7, bounded)
            LogOnce(state == 3 ? "F13.draw.model" : "F13.draw.model_scope",
                    {{"f", "F13"}, {"ev", "draw"}, {"ok", true}, {"state", state}, {"count", entry->revisions}});
        // The pinned model holds the text the cell draws and measures: both passes are covered.
        entry->height = entry->cell = true;
        if (scope && !scope->measuring) { entry->section = int(scope->path.section); entry->row = int(scope->path.row); }
    } else {
        bool &seen = scope->measuring ? entry->height : entry->cell;
        if (scope->measuring && !seen && entry->live)
            LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", true}, {"state", 2}, {"count", entry->revisions}});
        if (scope->measuring && !seen && !entry->live)  // reopened rows: one line (C7, bounded)
            LogOnce("F13.draw.height", {{"f", "F13"}, {"ev", "draw"}, {"ok", true}, {"state", 2}, {"count", entry->revisions}});
        // Cell pass: the line comes from AfterCell once the cell shows it (honest draw log).
        if (!scope->measuring) hit = {scope, !seen};
        // The caption variant marks the cell drawn only when AfterCell saw it shown.
        if (scope->measuring || !captionMode) seen = true;
        if (!scope->measuring) { entry->section = int(scope->path.section); entry->row = int(scope->path.row); }
    }
    CountRun("F13");
    if (captionMode && scope) {  // never the display text into the app's own model (device r11; never pinned)
        if (scope->measuring) note = HeightNote{scope, entry->display, entry->current, entry->key};
        return nil;
    }
    NSString *display = [[NSString alloc] initWithBytes:entry->display.data() length:entry->display.size()
                                               encoding:NSUTF8StringEncoding];
    return display;
}

// The last drawn room table when it can still be redrawn (in a window, delegate = room controller).
UITableView *RoomTable() {
    UITableView *table = room_render::LastTable();
    id controller = room_render::LastController();
    return table && controller && table.window && table.delegate == controller && [controller isKindOfClass:tableClass]
               ? table : nil;
}

// ---- post-cell readback and the 25.11.3 caption (step 5; views: F13Caption.mm) ----
NSString *Utf8(const std::string &bytes) {
    return [[NSString alloc] initWithBytes:bytes.data() length:bytes.size() encoding:NSUTF8StringEncoding];
}

// The caption's report after the cell's layout pass (caption variant, main thread).
void CaptionPlaced(const h::RowKey &key, const std::string &stored, bool live, unsigned count, bool first, bool placed) {
    if (!placed) {  // no room under the bubble: this row was not measured with the display text
        LogOnce("F13.draw.fail.space", {{"f", "F13"}, {"ev", "draw"}, {"ok", false}, {"state", 1}, {"reason", "space"}});
        return;
    }
    {
        std::lock_guard<std::mutex> guard(registryLock);
        h::LiveEntry *e = registry.Get(key);
        if (!e || e->stored != stored) return;  // replaced meanwhile: its own pass reports
        e->cell = true;
    }
    if (first && live)
        LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", true}, {"state", 1}, {"count", count}, {"via", "caption"}});
    if (first && !live)
        LogOnce("F13.draw.cell.caption", {{"f", "F13"}, {"ev", "draw"}, {"ok", true}, {"state", 1}, {"count", count}, {"via", "caption"}});
}

// Reads what `cell` shows for its row. first: log a success line (once per entry);
// retry: when the label is not settled yet, look once more on the next main-queue turn.
void Inspect(UITableViewCell *cell, bool first, bool retry) {
    const std::optional<f13::Identity> who = f13::IdentityOf(feed_cell::BubbleMessage(cell));
    std::string current, display;
    unsigned count = 0;
    bool live = false, drawn = false, inBubble = false;
    {
        std::lock_guard<std::mutex> guard(registryLock);
        const h::LiveEntry *e = who ? registry.Get(who->key) : nullptr;
        if (e && e->stored == who->stored) {
            current = e->current, display = e->display, count = e->revisions, live = e->live, drawn = e->cell;
            inBubble = e->inBubble;
        }
    }
    if (display.empty()) return f13::HideCaption(cell);
    NSString *shown = nil;
    const char *reason = f13::BodyText(cell, readable, &shown);
    NSString *full = Utf8(display), *now = Utf8(current);
    const char *via = nullptr;
    // 25.11.3 (device r8): the StyledLabel field reads back the expanded display text while
    // the bubble still draws only the current text, so in the caption variant a match on
    // either text means "place the caption"; only the other variants trust via=label.
    // In-bubble route (device r20): once the app's Text config got the display text, the
    // body itself draws it (readback = display text, AX too), so no caption at all.
    if (!reason && !captionMode && [shown isEqualToString:full]) {
        f13::HideCaption(cell);
        via = "label";
    } else if (!reason && captionMode && inBubble && [shown isEqualToString:full]) {
        f13::HideCaption(cell);
        via = "bubble";
    } else if (!reason && captionMode && ([shown isEqualToString:now] || [shown isEqualToString:full])) {
        NSString *rest = [full substringFromIndex:now.length];
        rest = [rest stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
        const h::RowKey key = who->key;
        const std::string stored = who->stored;
        const bool once = !drawn;
        if (f13::ShowCaption(cell, rest, ^(bool placed) { CaptionPlaced(key, stored, live, count, once, placed); }))
            return;  // logged and marked drawn once the cell's layout placed it
        reason = "views";
    } else if (!reason) {
        reason = "text";  // neither: not settled yet, another row's text, or a markup form
    }
    if (!via && retry && reason && !std::strcmp(reason, "text")) {  // the label may settle a turn later
        __weak UITableViewCell *weakCell = cell;
        const h::RowKey key = who->key;
        dispatch_async(dispatch_get_main_queue(), ^{
            UITableViewCell *again = weakCell;
            const std::optional<f13::Identity> still = again ? f13::IdentityOf(feed_cell::BubbleMessage(again)) : std::nullopt;
            if (still && still->key == key) Inspect(again, first, false);
        });
        return;
    }
    if (!via) {
        if (captionMode) f13::HideCaption(cell);
        LogOnce(("F13.draw.fail." + std::string(reason)).c_str(),
                {{"f", "F13"}, {"ev", "draw"}, {"ok", false}, {"state", 1}, {"reason", reason}});
        return;
    }
    if (captionMode) {  // the caption variant marks the cell drawn here (Decide does not)
        std::lock_guard<std::mutex> guard(registryLock);
        if (h::LiveEntry *e = registry.Get(who->key)) e->cell = true;
        first = !drawn;
    }
    if (first && live)
        LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", true}, {"state", 1}, {"count", count}, {"via", via}});
    if (first && !live)  // reopened rows: one line per way shown (C7, bounded)
        LogOnce("F13.draw.cell.label", {{"f", "F13"}, {"ev", "draw"}, {"ok", true}, {"state", 1}, {"count", count}, {"via", via}});
}

// svc.room_render post-cell callback (inside the cell pass, main thread).
void AfterCell(id, UITableView *, NSIndexPath *, UITableViewCell *cell) {
    const Hit pass = hit;
    hit = {nullptr, false};
    if (!cell) return;
    if (!ready || deciding) {  // a reused cell must not keep another row's caption or report
        if (captionMode) f13::HideCaption(cell);
        return;
    }
    const bool expanded = pass.scope && pass.scope == room_render::Current();
    if (!f13::On() || !anyEntry.load(std::memory_order_relaxed) || !(expanded || captionMode)) {
        if (captionMode) f13::HideCaption(cell);
        return;
    }
    deciding = true;  // the Mirror reads below never expand through the bridge
    struct Reset { ~Reset() { deciding = false; } } reset;
    Inspect(cell, expanded && pass.first, true);
}

// svc.room_render height callback (caption variant): the app measured the row with its
// current text; add the room the caption needs when this pass's getter call was an
// edited row (Decide noted it in this very scope).
double AdjustHeight(id, UITableView *table, NSIndexPath *, double height) {
    if (!captionMode || !note.scope) return height;
    const bool mine = note.scope == room_render::Current();
    const HeightNote taken = std::move(note);
    note = HeightNote{};
    if (!mine || !f13::On() || taken.display.size() <= taken.current.size()) return height;
    {  // in-bubble route: the app measured the row from the display-text Text config itself
        std::lock_guard<std::mutex> guard(registryLock);
        const h::LiveEntry *e = registry.Get(taken.key);
        if (e && e->inBubble) return height;
    }
    NSString *full = Utf8(taken.display), *now = Utf8(taken.current);
    if (!full || !now || ![full hasPrefix:now]) return height;
    NSString *rest = [[full substringFromIndex:now.length]
        stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    return height + f13::CaptionExtraHeight(rest, table);
}

// ---- 120 ms fallback (legacy ApplyLiveEdit timing, EX-HIS7) ----
struct Seen {
    bool registered = false, cell = false, height = false;
    unsigned revisions = 0;
    std::string stored;  // the stored message of the edited model
};
Seen SeenOf(const h::RowKey &key) {
    std::lock_guard<std::mutex> guard(registryLock);
    const h::LiveEntry *e = registry.Get(key);
    return e ? Seen{true, e->cell, e->height, e->revisions, e->stored} : Seen{};
}

// The visible cell of `table` that shows row `key` (legacy: the cell's own model,
// not a remembered index path). current: its model already is the edited one.
UITableViewCell *RowCell(UITableView *table, const h::RowKey &key, const std::string &stored, bool *current) {
    *current = false;
    NSArray<UITableViewCell *> *cells = table.visibleCells;
    if (cells.count > 128) return nil;
    for (UITableViewCell *cell in cells) {
        const std::optional<f13::Identity> who = f13::IdentityOf(feed_cell::BubbleMessage(cell));
        if (!who || !(who->key == key)) continue;
        *current = !stored.empty() && who->stored == stored;
        return cell;
    }
    return nil;
}

void Apply(h::RowKey key, bool mayRetry) {
    Seen e = SeenOf(key);
    UITableView *table = RoomTable();
    h::ReloadFacts f;
    f.featureOn = f13::On();
    f.registered = e.registered;
    f.roomVisible = table != nil;
    f.busy = table.dragging || table.decelerating || table.hasUncommittedUpdates || room_render::Current();
    f.mayRetry = mayRetry;
    f.seenCell = e.cell;
    f.seenHeight = e.height;
    UITableViewCell *cell = nil;
    NSIndexPath *path = nil;
    if (f.registered && f.roomVisible && !(e.cell && e.height)) {
        cell = RowCell(table, key, e.stored, &f.rowCurrent);
        path = cell ? [table indexPathForCell:cell] : nil;
        f.rowCell = path && [table cellForRowAtIndexPath:path] == cell;
    }
    const h::ReloadDecision d = h::DecideReload(f);
    if (d.action == h::Reload::Retry) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(h::kLiveRetryDelayMs) * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{ Apply(key, false); });
        return;
    }
    pending.Remove(key);
    if (d.action == h::Reload::Skip) {
        // via: which part of "window" failed (table gone, controller gone, off screen, other delegate).
        const char *via = f.roomVisible ? "-"
                          : !room_render::LastTable()      ? "table"
                          : !room_render::LastController() ? "controller"
                          : !room_render::LastTable().window ? "offscreen"
                                                             : "delegate";
        LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", false}, {"reason", d.reason}, {"via", via}});
        return;
    }
    if (d.action == h::Reload::Row) {
        @try {
            [UIView performWithoutAnimation:^{
                [table reloadRowsAtIndexPaths:@[ path ] withRowAnimation:UITableViewRowAnimationNone];
            }];
        } @catch (__unused NSException *ex) {
            LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", false}, {"reason", "reload"}});
            return;
        }
        e = SeenOf(key);
    }
    const int state = d.action == h::Reload::Done ? 0 : 3;
    const bool shown = e.cell && e.height;
    if (!shown && captionMode && d.action == h::Reload::Row) {
        // The caption variant marks the cell drawn only after a later layout pass placed the
        // caption (F13Caption.mm retries for ~360 ms): judge once that window has passed.
        const std::string stored = e.stored;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            const Seen later = SeenOf(key);
            if (later.stored != stored) return;      // a newer revision: its own Apply reports
            if (later.cell && later.height) return;  // CaptionPlaced logged ev=live via=caption
            LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", false}, {"state", 3}, {"count", later.revisions},
                     {"reason", "not_drawn"}});
        });
        return;
    }
    LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", shown}, {"state", state}, {"count", e.revisions},
             {"reason", shown ? nullptr : "not_drawn"}});
}

// ---- registration ----
// Deep review L5: the model's facts, read on the thread that received the model from the
// app's update call; only these copies cross to the main thread.
struct Captured {
    int64_t facts[5] = {};
    NSString *message = nil, *extra = nil;
};
bool Capture(id model, bool here, Captured *out) {
    void *messageRef = nullptr, *extraRef = nullptr;
    const int32_t ok = here ? KTCV2F13LiveRecordHere((__bridge const void *)model, out->facts, &messageRef, &extraRef)
                            : KTCV2F13LiveRecord((__bridge const void *)model, out->facts, &messageRef, &extraRef);
    out->message = (__bridge_transfer NSString *)messageRef;
    out->extra = (__bridge_transfer NSString *)extraRef;
    return ok && out->message && out->extra;
}
void RegisterCaptured(const Captured &c);
void Register(id model) {
    if (!ready || !f13::On() || !model) return;
    Captured c;
    if (Capture(model, false, &c)) RegisterCaptured(c);
}
void RegisterCaptured(const Captured &c) {
    if (!ready || !f13::On()) return;
    const int64_t *facts = c.facts;
    NSString *message = c.message;
    NSString *extra = c.extra;
    struct Notify {  // listeners after F13's own handling (any return below)
        f13::EditEvent event;
        ~Notify() {
            for (unsigned i = 0; i < listenerCount; ++i) listeners[i](event);
        }
    } notify{{int(facts[0]), facts[1], facts[2], facts[3], facts[4], message, extra, RoomTable()}};
    if (facts[4] != 1 || ![extra containsString:@"\"modifyHistory\""]) return;  // plain text with history only
    NSData *rawBytes = [message dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    NSData *extraBytes = [extra dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!rawBytes.length || !extraBytes.length || extraBytes.length > h::kMaxExtraBytes) return;
    const std::string raw(static_cast<const char *>(rawBytes.bytes), rawBytes.length);
    const std::string extraText(static_cast<const char *>(extraBytes.bytes), extraBytes.length);
    const h::RowKey key{int(facts[0]), facts[1], facts[2]};
    const int64_t user = facts[3];
    std::vector<h::Revision> stored;
    const bool haveStore = revisions::Load(key, &stored);
    const h::TextCipher decrypt = [&](const std::string &s) { return f13::Decrypt(user, s); };
    h::ParseStatus status;
    std::optional<h::LivePlan> plan = h::PlanDisplay({key.kind, 1, user, extraText, raw}, haveStore ? &stored : nullptr,
                                                     decrypt, &status);
    if (!plan) {
        LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", false}, {"reason", "plan"}, {"status", int(status)}});
        return;
    }
    if (plan->merge.forgetStored) revisions::Forget(key);
    if (!plan->merge.toRecord.empty()) revisions::Record(key, plan->merge.toRecord);  // EX-HIS1, as the SQL route
    const unsigned count = unsigned(plan->merge.entries.size());
    f13::RegisterDisplay(key, std::move(plan->current), std::move(plan->display), count, raw, true);
    LiveLog({{"f", "F13"}, {"ev", "live"}, {"ok", true}, {"state", 0}, {"count", count}});
    if (!pending.Add(key)) return;  // a check for this row is already queued (or too many)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(h::kLiveFirstDelayMs) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ Apply(key, true); });
}

id Observe(UpdateFn original, id self, SEL sel, id value) {
    id result = original(self, sel, value);
    if (!ready || !result) return result;
    if (pthread_main_np()) {
        Register(result);
    } else if (f13::On()) {
        Captured c;  // read here, where the app just returned the model (deep review L5)
        if (Capture(result, true, &c)) dispatch_async(dispatch_get_main_queue(), ^{ RegisterCaptured(c); });
    }
    return result;
}
id UpdateMessage(id self, SEL sel, id value) { return Observe(originalUpdateMessage, self, sel, value); }
id UpdateExtra(id self, SEL sel, id value) { return Observe(originalUpdateExtra, self, sel, value); }

template <typename Fn>
const char *Hook(uint16_t site, IMP replacement, Fn *original) {
    // The live slot: the engine publishes the original before the hook is reachable (review H3).
    const InstallOutcome r = HookObjC(site, replacement, reinterpret_cast<IMP *>(original));
    return r.ok ? nullptr : (r.reason ? r.reason : "hook");
}
}  // namespace

namespace ktcv2::f13 {
void RegisterDisplay(const h::RowKey &key, std::string current, std::string display, unsigned revisions,
                     std::string stored, bool live, uint64_t history) {
    std::lock_guard<std::mutex> guard(registryLock);
    registry.Put(key, std::move(current), std::move(display), revisions, std::move(stored), live, history);
    anyEntry.store(!registry.Empty(), std::memory_order_relaxed);
}

bool Planned(const h::RowKey &key, std::string_view stored, uint64_t history) {
    std::lock_guard<std::mutex> guard(registryLock);
    return registry.Planned(key, stored, history);
}

void Withdraw(const h::RowKey &key) {
    if (!anyEntry.load(std::memory_order_relaxed)) return;  // nothing registered: the common case
    std::lock_guard<std::mutex> guard(registryLock);
    registry.Withdraw(key);
    anyEntry.store(!registry.Empty(), std::memory_order_relaxed);
}

InstallOutcome AddEditListener(EditListener listener) {
    if (!pthread_main_np() || !listener) return {false, "argument"};
    if (!ready) return {false, "F13"};
    if (listenerCount == sizeof listeners / sizeof listeners[0]) return {false, "full"};
    listeners[listenerCount++] = listener;
    return {true, nullptr};
}

InstallOutcome InstallLive(bool labelReadable, bool captionVariant) {
    tableClass = RoomTableClass();
    if (!tableClass || !pthread_main_np()) return {false, "classes"};
    // Order: the render scope first (svc.room_render; no expansion without an entry), then
    // the getter bridge (gate is closed until an entry exists), then the observers.
    readable = labelReadable;
    captionMode = captionVariant && labelReadable;
    if (captionMode) {  // in-bubble route: the caption group (text_config_init) verified this body
        const uint16_t site = gen::kSite_history_view_text_config_init;
        const uintptr_t base = SiteAddress(site);
        if (base && kConfigCallReturn + 4 <= gen::kSites[site].length) configReturn = base + kConfigCallReturn;
    }
    // 26.10.3 (2026-12-05): own sent text bubbles get their body in the app's willDisplayCell,
    // after cellForRow; without that scope the height grows but the bubble keeps the current
    // text (tall blank bubble). svc.feed_cell owns that hook and opens the scope for us.
    // 25.11.3 caption variant: Decide returns nil in every scope, so the display pass changes nothing there.
    if (const InstallOutcome hooks = feed_cell::EnsureDisplayHooks(); !hooks.ok) return hooks;
    if (const InstallOutcome scoped =
            room_render::Register("F13", 0, &AfterCell, &WantsHeight, &AdjustHeight, true);
        !scoped.ok)
        return scoped;
    const char *why = nullptr;
    const InstallOutcome bridge =
        abi::HookSwiftStringGetter(gen::kSite_history_view_decryptable_message_getter, {&Gate, &Decide});
    if (!bridge.ok) return bridge;
    pinned = abi::SwiftStringGetterPinned(gen::kSite_history_view_decryptable_message_getter);
    why = Hook(gen::kSite_history_live_update_message, reinterpret_cast<IMP>(&UpdateMessage), &originalUpdateMessage);
    if (!why) why = Hook(gen::kSite_history_live_update_extra_info, reinterpret_cast<IMP>(&UpdateExtra),
                         &originalUpdateExtra);
    if (why) return {false, why};  // placed hooks pass through: no entry is ever registered
    ready = true;
    return {true, nullptr};
}
}  // namespace ktcv2::f13
