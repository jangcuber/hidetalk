// svc.feed_cell: guard sites of the system feed cell reflection and the room
// table display hooks shared by F22, F23 and F12 (the only hooks on these two
// selectors; tests/sites fails when another hook site names them).
#import "FeedCell.h"
#import "../room-render/RoomRender.h"
#include <atomic>
#include <cstring>
#include <string>

extern "C" void *KTCV2FeedCellLabelSnapshot(const void *view);  // FeedCellReflection.swift
extern "C" int32_t KTCV2FeedCellLastStage(void);
extern "C" void *KTCV2BubbleCellMessage(const void *cell);       // FeedCellReflection.swift

namespace {
using namespace ktcv2;
using DisplayFn = void (*)(id, SEL, id, id, id);

std::atomic<bool> ready{false};
// The system cell group (optional sites, OpenLinkJoinMessage's field descriptor): on 26.x
// feed_profile.ranges.12 (TalkAppBase, innerMembers Set<HashableOpenLinkJoinMember>?) is
// Ready; on 25.11.3 (iOS 16) the added row feed_cell.fields.join_message_users (KakaoTalk,
// innerMembers Set<HashableTalkOpenLinkUser>?) is. Exactly one must be Ready; with neither,
// binders that bind system cells are refused; display-only binders (F12) are not.
bool systemCells = false;  // written once by the installer, before Ready()
feed_cell::Binder binders[4];
unsigned binderCount = 0;  // main thread only
bool hooked = false, willOn = false, didOn = false;  // main thread only
DisplayFn originalWillDisplay = nullptr, originalDidEnd = nullptr;

void ClearAll(id cell) {
    if (![cell isKindOfClass:UIView.class]) return;
    for (unsigned i = 0; i < binderCount; ++i)
        if (binders[i].clear) binders[i].clear(cell);
}

void WillDisplay(id self, SEL cmd, id table, id cell, id path) {
    const bool main = NSThread.isMainThread;
    if (main) ClearAll(cell);
    {
        // svc.room_render's scope around the app's own binding (F13 own sent bubbles,
        // 26.10.3): a no-op unless a room_render consumer asked for it.
        room_render::DisplayPass pass(self, main ? table : nil, path);
        originalWillDisplay(self, cmd, table, cell, path);
    }
    if (!main) return;
    {
        int withDisplay = 0;
        for (unsigned i = 0; i < binderCount; ++i) withDisplay += binders[i].display ? 1 : 0;
        const int state = ([cell isKindOfClass:UITableViewCell.class] ? 1 : 0) | ([table isKindOfClass:UITableView.class] ? 2 : 0);
        const std::string key = "feed_cell.will_display." + std::to_string(state) + "." + std::to_string(withDisplay);
        LogOnce(key.c_str(), {{"f", "svc.feed_cell"}, {"ev", "display"}, {"ok", true}, {"count", binderCount},
                              {"state", state}, {"via", withDisplay}});
    }
    if ([cell isKindOfClass:UITableViewCell.class] && [table isKindOfClass:UITableView.class])
        for (unsigned i = 0; i < binderCount; ++i)
            if (binders[i].display) binders[i].display(self, table, cell);
    if (!feed_cell::IsSystemCell(cell)) return;
    for (unsigned i = 0; i < binderCount; ++i)
        if (binders[i].bind) binders[i].bind(cell);
}

void DidEnd(id self, SEL cmd, id table, id cell, id path) {
    if (NSThread.isMainThread) ClearAll(cell);
    originalDidEnd(self, cmd, table, cell, path);
}

// Places willDisplay + didEndDisplaying once (main thread, service ready).
const char *EnsureHooks() {
    if (hooked) return nullptr;
    // Both or neither: a placed willDisplay hook without didEnd would leave
    // gestures on recycled cells, so the first one is kept as a pass-through
    // (no binder is added). Each hook is placed once: a retry after a partial
    // failure only tries the missing one (review H4: hooking willDisplay again
    // would save WillDisplay itself as its original and recurse).
    if (!willOn) {
        const InstallOutcome r = HookObjC(gen::kSite_feed_cell_will_display, reinterpret_cast<IMP>(&WillDisplay),
                                          reinterpret_cast<IMP *>(&originalWillDisplay));
        if (!r.ok) return r.reason ? r.reason : "hook";
        willOn = true;
    }
    if (!didOn) {
        const InstallOutcome r = HookObjC(gen::kSite_feed_cell_did_end_display, reinterpret_cast<IMP>(&DidEnd),
                                          reinterpret_cast<IMP *>(&originalDidEnd));
        if (!r.ok) return r.reason ? r.reason : "hook";
        didOn = true;
    }
    hooked = true;
    return nullptr;
}
}  // namespace

namespace ktcv2 { namespace feed_cell {
bool Ready() { return ready.load(std::memory_order_acquire); }

bool IsSystemCell(id view) {
    return view && std::strcmp(object_getClassName(view), kSystemCellClass) == 0;
}

InstallOutcome EnsureDisplayHooks() {
    if (!NSThread.isMainThread) return {false, "argument"};
    if (!Ready()) return {false, "feed_cell"};
    if (const char *why = EnsureHooks()) return {false, why};
    LogOnce("feed_cell.display_hooks", {{"f", "svc.feed_cell"}, {"ev", "register"}, {"ok", true}, {"count", binderCount},
                                        {"state", 0}, {"via", 0}});
    return {true, nullptr};
}

InstallOutcome RegisterBinder(Binder binder) {
    if (!NSThread.isMainThread || (!binder.bind && !binder.display) || (binder.bind && !binder.clear))
        return {false, "argument"};
    if (!Ready()) return {false, "feed_cell"};
    if (binder.bind && !systemCells) return {false, "feed_cell_system"};
    if (binderCount == sizeof binders / sizeof binders[0]) return {false, "full"};
    if (const char *why = EnsureHooks()) return {false, why};
    binders[binderCount++] = binder;  // callbacks run only from here on
    Log({{"f", "svc.feed_cell"}, {"ev", "register"}, {"ok", true}, {"count", binderCount},
         {"state", (binder.clear ? 1 : 0) | (binder.bind ? 2 : 0) | (binder.display ? 4 : 0)},
         {"via", binders[binderCount - 1].display ? 1 : 0}});
    return {true, nullptr};
}

int LastStage() { return KTCV2FeedCellLastStage(); }

void LogBind(const char *feature, bool ok, const char *reason, int stage) {
    const std::string key = std::string(feature) + ".bind." + (reason ? reason : "-") + "." + std::to_string(stage);
    LogOnce(key.c_str(), {{"f", feature}, {"ev", "bind"}, {"ok", ok}, {"reason", reason}, {"state", stage}});
}

NSDictionary *StyledLabelSnapshot(UIView *view) {
    if (!view) return nil;
    return (__bridge_transfer NSDictionary *)KTCV2FeedCellLabelSnapshot((__bridge const void *)view);
}

id BubbleMessage(UIView *cell) {
    if (!cell || !NSThread.isMainThread) return nil;
    return (__bridge_transfer id)KTCV2BubbleCellMessage((__bridge const void *)cell);
}

NSString *ShownText(UIView *view) {
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        return label.attributedText.length ? label.attributedText.string : label.text;
    }
    return StyledLabelSnapshot(view)[@"text"];
}
}}  // namespace ktcv2::feed_cell

extern "C" ktcv2::InstallOutcome KTCV2Install_FeedCell(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("svc.feed_cell")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};  // C2
    }
    const uint16_t system[] = {gen::kSite_feed_profile_ranges_12};
    const uint16_t systemUsers[] = {gen::kSite_feed_cell_fields_join_message_users};  // 25.11.3
    const char *why = nullptr;
    const VariantState state = CheckVariant(system, 1, &why);
    if (state == VariantState::Bad) return {false, why};
    const VariantState users = CheckVariant(systemUsers, 1, &why);
    if (users == VariantState::Bad) return {false, why};
    if (state == VariantState::Ready && users == VariantState::Ready) return {false, "system_variant"};
    systemCells = state == VariantState::Ready || users == VariantState::Ready;
    ready.store(true, std::memory_order_release);
    return {true, nullptr};
}
