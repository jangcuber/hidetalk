// F12 EX-DEL12: live deleted media (see F12Live.h). Display only, main thread.
#import "F12Live.h"
#import "F12ProviderBridge.h"
#import "../room-render/RoomRender.h"
#import "../feed-cell/FeedCell.h"
#import "KTCV2Runtime.h"
#include "../../core/deleted_projection.hpp"
#include "../../runtime/links.hpp"
#include <algorithm>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <vector>

extern "C" int32_t KTCV2F12ModelRow(const void *object, int64_t *facts);  // F12Reflection.swift

void *KTCV2F12ProviderOriginal = nullptr;
KTCV2_F12_PROVIDER_BRIDGE(KTCV2F12ProviderBridge)

namespace ktcv2::f12live {
ReadScope scope;
}

namespace {
using namespace ktcv2;
namespace del = ktcv2::core::deleted;
using RetainFn = void *(*)(void *);
using ReleaseFn = void (*)(void *);
RetainFn retainUnknown = nullptr;
ReleaseFn releaseUnknown = nullptr;
SEL previousSel = nullptr;
IMP previousImp = nullptr;
Class tableClass = Nil;
bool live = false;  // main thread
bool textSwap = false;  // live text (EX-DEL12 25.11.3, EX-DEL13 26.x) (F12Live.h TextSwap); set once at Install

// A deleted model the room table holds, and the media model it shows instead.
// `old` is weak (Codex exdel12 #3): once the app drops its deleted model the entry is
// dead (pruned on the next look) and a reused address can never match.
struct Copy {
    int64_t chat = 0, log = 0;  // the deleted row this copy stands for (EX-MAN7 link)
    __weak id old = nil;
    id fresh = nil;
    __weak id controller = nil;
    __weak UITableView *table = nil;
};
std::vector<Copy> copies;           // main thread; at most kCopies
std::atomic<size_t> copyCount{0};   // read by the provider bridge before the main-thread check
constexpr size_t kCopies = 32;
__weak id drawing = nil;            // the room table controller F12 draws now
NSHashTable *attempted = nil;       // deleted models already tried (weak)
// EX-DEL15: deleted models whose re-read is still to come (weak). Live() draws nothing for
// them (no centred overlay flash); a final failure drops the model and redraws the table
// so the EX-DEL2 overlay shows as before.
NSHashTable *pending = nil;
constexpr int kTries = 8;           // first try after 60 ms, then every 60 ms (at most ~0.5 s)
constexpr int64_t kTryGapMs = 60;

void Publish() { copyCount.store(copies.size(), std::memory_order_release); }
// Drops dead entries: model gone, room table gone or off screen.
void Prune() {
    const size_t before = copies.size();
    copies.erase(std::remove_if(copies.begin(), copies.end(), [](const Copy &c) {
                     id o = c.old;
                     UITableView *t = c.table;
                     const bool dead = !o || !c.controller || !t || !t.window;
                     if (dead && o) [attempted removeObject:o];  // recheck 2 #5: may be rebuilt later
                     return dead;
                 }),
                 copies.end());
    if (copies.size() != before) Publish();
}
// svc.room_render: the height pass needs a scope only while a copy exists (hot path).
bool WantsHeight() { return copyCount.load(std::memory_order_acquire) != 0; }

// 1 PhotoMessage, 2 MovieMessage, 3 AudioMessage, 4 CollageMessage for a display type;
// 6 TextMessage only with the text swap (EX-DEL12/13).
int ClassFor(int64_t display) {
    switch (display) {
    case 1: return textSwap ? 6 : 0;
    case 2: return 1;
    case 3: return 2;
    case 5: return 3;
    case 27: return 4;
    default: return 0;
    }
}

void Reload(UITableView *view) {
    if (!view.window) return;
    const UIEdgeInsets insets = view.adjustedContentInset;
    const CGFloat bottomBefore = MAX(-insets.top, view.contentSize.height - view.bounds.size.height + insets.bottom);
    const bool follow = !view.dragging && !view.decelerating && fabs(view.contentOffset.y - bottomBefore) <= 64.0;
    [UIView performWithoutAnimation:^{
        [view reloadData];
        if (follow) {
            [view layoutIfNeeded];
            const UIEdgeInsets now = view.adjustedContentInset;
            const CGFloat bottom = MAX(-now.top, view.contentSize.height - view.bounds.size.height + now.bottom);
            [view setContentOffset:CGPointMake(view.contentOffset.x, bottom) animated:NO];
        }
    }];
}

// Codex recheck 1 #3: while any copy exists, look every 2 s whether its room is still on
// screen; leaving the room frees the fresh models even if no other room is drawn.
bool pruneScheduled = false;
void SchedulePrune() {
    if (pruneScheduled || copies.empty()) return;
    pruneScheduled = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        pruneScheduled = false;
        Prune();
        SchedulePrune();
    });
}

void Restore(UITableViewCell *cell, UITableView *table, id controller, id model, int kind, int64_t chat, int64_t log,
             int64_t type, int attempt);

// EX-DEL15: the swap did not happen. The model leaves the pending set and the table is
// redrawn so Live() puts the EX-DEL2 overlay on it (the old fallback).
void GiveUp(UITableView *table, id controller, id model, const char *reason) {
    const bool wasPending = [pending containsObject:model];
    [pending removeObject:model];
    static unsigned gaveUp = 0;
    if (gaveUp++ < 16) Log({{"f", "F12"}, {"ev", "live_media"}, {"ok", false}, {"reason", reason}});
    if (wasPending && table.window && drawing == controller) Reload(table);
}

// Another try in kTryGapMs (weak references, as the first one).
void Again(UITableViewCell *cell, UITableView *table, id controller, id model, int kind, int64_t chat, int64_t log,
           int64_t type, int attempt) {
    __weak UITableViewCell *weakCell = cell;
    __weak UITableView *weakTable = table;
    __weak id weakController = controller, weakModel = model;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kTryGapMs * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        UITableViewCell *c = weakCell;
        UITableView *t = weakTable;
        id ctl = weakController, m = weakModel;
        if (c && t && ctl && m) Restore(c, t, ctl, m, kind, chat, log, type, attempt);
        else if (m) [pending removeObject:m];
    });
}

// The re-read and the copy. EX-DEL15: tried from 60 ms after the deleted cell was shown and
// again every 60 ms while the table is busy or the app's deletion write is not readable yet
// (the legacy single try was at 250 ms; until it the overlay sat in the centred notice cell).
void Restore(UITableViewCell *cell, UITableView *table, id controller, id model, int kind, int64_t chat, int64_t log,
             int64_t type, int attempt) {
    if (!live || drawing != controller || table.delegate != controller || !table.window ||
        feed_cell::BubbleMessage(cell) != model) {
        [attempted removeObject:model];
        GiveUp(table, controller, model, "moved");
        return;
    }
    if (!cell.window || table.dragging || table.decelerating || table.hasUncommittedUpdates || ![table indexPathForCell:cell]) {
        if (attempt + 1 < kTries) {
            Again(cell, table, controller, model, kind, chat, log, type, attempt + 1);
            return;
        }
        [attempted removeObject:model];
        GiveUp(table, controller, model, "busy");
        return;
    }
    // Codex exdel12 #5: the implementation this call reaches is the verified base one.
    if (class_getMethodImplementation(object_getClass(controller), previousSel) != previousImp) {
        GiveUp(table, controller, model, "override");
        return;
    }
    // Recheck 3 #4: the scope ends on every exit (an RAII guard, also for a non-NSException unwind).
    struct ScopeGuard {
        int hits = 0;
        ScopeGuard(int kind, int64_t chat, int64_t log, int64_t type) {
            f12live::scope = {};
            f12live::scope.active = true;
            f12live::scope.kind = kind;
            f12live::scope.chat = chat;
            f12live::scope.log = log;
            f12live::scope.type = type;
        }
        ~ScopeGuard() { f12live::scope = {}; }
    };
    id fresh = nil;
    int hits = 0;
    {
        ScopeGuard guard(kind, chat, log, type);
        @try {
            fresh = reinterpret_cast<id (*)(id, SEL, int64_t, int64_t)>(objc_msgSend)(controller, previousSel, chat, log + 1);
        } @catch (__unused NSException *e) {
            fresh = nil;
        }
        hits = f12live::scope.hits;
    }
    int64_t facts[5] = {};
    const int want = ClassFor(del::DisplayType(type));
    const bool ok = fresh && hits > 0 && fresh != model && KTCV2F12ModelRow((__bridge const void *)fresh, facts) == 1 &&
                    facts[0] == kind && facts[1] == chat && facts[2] == log && facts[3] == del::DisplayType(type) &&
                    facts[4] == want && want != 0;
    if (!ok) {
        // The deletion write may not be readable yet on an early try: only "not projected" waits.
        if (fresh && hits == 0 && attempt + 1 < kTries) {
            Again(cell, table, controller, model, kind, chat, log, type, attempt + 1);
            return;
        }
        Log({{"f", "F12"}, {"ev", "live_media"}, {"ok", false},
             {"reason", !fresh ? "nil" : hits == 0 ? "not_projected" : "model"}, {"state", int(facts[4])}, {"count", attempt + 1}});
        GiveUp(table, controller, model, "failed");
        return;
    }
    if (copies.size() >= kCopies) {  // Codex recheck 1 #4: an evicted model may be rebuilt later
        id evicted = copies.front().old;
        if (evicted) [attempted removeObject:evicted];
        copies.erase(copies.begin());
    }
    Copy c;
    c.chat = chat;
    c.log = log;
    c.old = model;
    c.fresh = fresh;
    c.controller = controller;
    c.table = table;
    copies.push_back(c);
    Publish();
    SchedulePrune();
    [pending removeObject:model];
    Log({{"f", "F12"}, {"ev", "live_media"}, {"ok", true}, {"state", want}, {"count", attempt + 1}});
    __weak UITableView *weakTable = table;
    dispatch_async(dispatch_get_main_queue(), ^{
        UITableView *t = weakTable;
        if (t && drawing == controller) Reload(t);
    });
}
}  // namespace

extern "C" const void *KTCV2F12ProviderObserved(const void *result) {
    if (!result || copyCount.load(std::memory_order_acquire) == 0 || !pthread_main_np()) return result;
    const room_render::Scope *render = room_render::Current();
    // The willDisplay scope (room_render DisplayPass, F13) is not one of F12's passes.
    if (!render || render->display || !render->controller || !render->table) return result;
    // Codex exdel12 #3: eligibility is rechecked here, not only at willDisplay.
    if (!f12live::Allowed()) {
        f12live::Clear();
        return result;
    }
    for (const Copy &c : copies) {
        id old = c.old;
        if (!old || (__bridge const void *)old != result || c.controller != render->controller ||
            c.table != render->table || !render->table.window)
            continue;
        void *fresh = retainUnknown((__bridge void *)c.fresh);  // the caller owns the result: +1 for it
        releaseUnknown(const_cast<void *>(result));             // and drops the native one
        static unsigned swaps = 0;
        if (swaps++ < 8) Log({{"f", "F12"}, {"ev", "live_media"}, {"ok", true}, {"reason", "swap"}, {"state", render->measuring ? 1 : 0}});
        return fresh;
    }
    return result;
}

namespace ktcv2::f12live {
void DeletedCell(UITableViewCell *cell, UITableView *table, id controller, const int64_t *facts, id model) {
    if (!live || !model || !cell.window || drawing != controller) return;
    const int kind = int(facts[0]);
    const int64_t chat = facts[1], log = facts[2], type = facts[4];
    // The projection's row rules (status 1, main room or a shared open-chat reply).
    const bool shared = kind == 1 && facts[6] == 3 && facts[7] > 0;
    if (!(del::IsDeletedMedia(type) || (textSwap && type == del::kDeletedText)) || facts[5] != 1 ||
        (facts[6] != 1 && !shared) || chat <= 0 || log <= 0 || log == INT64_MAX)
        return;
    Prune();
    for (const Copy &c : copies)
        if (c.old == model) return;  // already shown as media
    if (!attempted) attempted = [NSHashTable weakObjectsHashTable];
    if ([attempted containsObject:model]) return;
    if (attempted.count >= 64) [attempted removeAllObjects];
    [attempted addObject:model];
    if (!pending) pending = [NSHashTable weakObjectsHashTable];
    [pending addObject:model];
    Again(cell, table, controller, model, kind, chat, log, type, 0);
}

bool Pending(id model) { return model && [pending containsObject:model]; }

void Drawing(id controller) {
    Prune();
    if (drawing == controller) return;
    drawing = controller;
    Clear();
}

void Clear() {
    [pending removeAllObjects];
    if (copies.empty()) return;
    copies.clear();
    Publish();
    [attempted removeAllObjects];
}

InstallOutcome Install() {
    const Site &previous = gen::kSites[gen::kSite_history_table_previous_message];
    const char *why = nullptr;
    // 26.x previousMessage thunk helper that 25.11.3 (iOS 16) does not have: verified
    // (Ready) or a placeholder (Absent); a bad row stops EX-DEL12 only.
    const uint16_t prologue[] = {gen::kSite_history_table_previous_message_prologue};
    if (CheckVariant(prologue, 1, &why) == VariantState::Bad) return {false, why};
    // Per-version row (the TextMessage descriptor, EX-DEL13): Ready turns on the live text
    // swap, Absent keeps EX-DEL2's overlay, Bad stops EX-DEL12.
    const uint16_t text[] = {gen::kSite_history_live_text_message_type};
    const VariantState textState = CheckVariant(text, 1, &why);
    if (textState == VariantState::Bad) return {false, why};
    for (uint16_t site : {gen::kSite_history_table_previous_message, gen::kSite_history_table_previous_message_body,
                          gen::kSite_history_live_provider_lookup,
                          gen::kSite_history_types_photo_message, gen::kSite_history_types_movie_message,
                          gen::kSite_history_types_audio_message, gen::kSite_history_types_collage_message,
                          gen::kSite_history_live_deleted_path_a, gen::kSite_history_live_deleted_path_b,
                          gen::kSite_history_fields_photo_message, gen::kSite_history_fields_movie_message,
                          gen::kSite_history_fields_audio_message, gen::kSite_history_fields_collage_message})
        if (!VerifySite(site, &why)) return {false, why};
    tableClass = objc_lookUpClass(previous.cls);
    previousSel = sel_registerName(previous.selector);
    Method m = tableClass ? class_getInstanceMethod(tableClass, previousSel) : nullptr;
    if (!m || std::strcmp(method_getTypeEncoding(m), "@32@0:8q16q24") != 0) return {false, "previous_message"};
    previousImp = method_getImplementation(m);
    retainUnknown = reinterpret_cast<RetainFn>(dlsym(RTLD_DEFAULT, "swift_unknownObjectRetain"));
    releaseUnknown = reinterpret_cast<ReleaseFn>(dlsym(RTLD_DEFAULT, "swift_unknownObjectRelease"));
    if (!retainUnknown || !releaseUnknown) return {false, "ownership"};
    if (const InstallOutcome rr = room_render::Register("F12", 10, nullptr, &WantsHeight); !rr.ok) return rr;
    const InstallOutcome r = HookFunction(gen::kSite_history_live_provider_lookup,
                                          reinterpret_cast<void *>(&KTCV2F12ProviderBridge), &KTCV2F12ProviderOriginal);
    if (!r.ok) return r;
    live = true;
    textSwap = textState == VariantState::Ready;
    if (textSwap) Log({{"f", "F12"}, {"ev", "live_text"}, {"ok", true}});
    return r;
}
bool TextSwap() { return textSwap; }
bool LiveDeletedRow(int64_t chat, int64_t log) {
    for (const Copy &c : copies)
        if (c.chat == chat && c.log == log && c.old) return true;
    return false;
}
}  // namespace ktcv2::f12live

// links::kF12LiveDeleted (F12Internal.h LiveDeleted): a live copy exists for (chat, log).
// Main thread only: the copies list is main-thread state.
extern "C" __attribute__((visibility("default"))) int32_t KTCV2F12LiveDeleted(int64_t chat, int64_t log) {
    if (!NSThread.isMainThread || chat <= 0 || log <= 0) return 0;
    return ktcv2::f12live::LiveDeletedRow(chat, log) ? 1 : 0;
}
__attribute__((constructor)) static void KTCV2F12LiveLinks(void) {
    ktcv2::links::Provide(ktcv2::links::kF12LiveDeleted, reinterpret_cast<void *>(&KTCV2F12LiveDeleted));
}
