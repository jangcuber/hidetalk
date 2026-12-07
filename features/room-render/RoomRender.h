// svc.room_render API (2026-12-02, EX-DEL11 prerequisite). The room table's
// tableView:cellForRowAtIndexPath: and tableView:heightForRowAtIndexPath: (sites
// history.view.cell_for_row / history.view.height_for_row) are hooked once, by this
// service. Features register instead of hooking them (one installer per hooked place).
// Main thread only: off the main thread the app's own methods run with no scope.
#pragma once
#import <UIKit/UIKit.h>
#import "KTCV2Runtime.h"
#include <cstdint>

namespace ktcv2 { namespace room_render {

// The innermost room table pass on the main thread (thread-local; nested passes stack).
struct Scope {
    __unsafe_unretained id controller;      // the table's data source the app called
    __unsafe_unretained UITableView *table;
    bool measuring;                         // true in heightForRow, false in cellForRow/willDisplay
    __unsafe_unretained NSIndexPath *path;  // the index path of this pass
    bool display;                           // the app's willDisplayCell (DisplayPass below)
};
// nullptr outside a pass (and always off the main thread). Read-only; valid until the
// app's method returns.
const Scope *Current();
// The controller and table of the latest pass (weak), for consumers that act after the pass.
id LastController();
UITableView *LastTable();

// Called after the app's cellForRow returned `cell`, inside the pass (Current() is set),
// main thread, in ascending `order` (F13 0, F12 live media 10). An Objective-C exception
// in a callback disables that consumer for the rest of the process (fail closed per
// consumer); the others still run and the app's cell is always returned.
using AfterCell = void (*)(id controller, UITableView *table, NSIndexPath *path, UITableViewCell *cell);
// Whether this consumer needs the heightForRow scope now (the height pass is scoped only
// while some consumer says so; it is the hot path).
using WantsHeight = bool (*)();

// Called after the app's heightForRow returned `height`, inside the scoped height pass
// (Current() is set, measuring), main thread, in `order`; returns the height to use.
// An Objective-C exception disables that consumer (the height passes through unchanged).
using AdjustHeight = double (*)(id controller, UITableView *table, NSIndexPath *path, double height);

// Places both hooks on the first registration (sites verified at service install). Up to
// 4 consumers, one per feature; `after`, `wantsHeight` and `adjust` may be null. `display`: this
// consumer also wants the scope around the app's willDisplayCell (DisplayPass).
InstallOutcome Register(const char *feature, int order, AfterCell after, WantsHeight wantsHeight,
                        AdjustHeight adjust = nullptr, bool display = false);

// The room table's tableView:willDisplayCell:forRowAtIndexPath: also binds a bubble's text
// (26.10.3, 2026-12-05: own sent text bubbles get their body there, outside cellForRow).
// svc.feed_cell owns that hook and wraps the app's original call in a DisplayPass: a scope
// (measuring false, display true) for that row while some consumer registered `display`,
// nothing otherwise. Main thread only.
struct DisplayPass {
    DisplayPass(id controller, UITableView *table, NSIndexPath *path);
    ~DisplayPass();
    DisplayPass(const DisplayPass &) = delete;
    DisplayPass &operator=(const DisplayPass &) = delete;
    // Internal state (RoomRender.mm).
    Scope s_{};
    Scope *previous_ = nullptr;
    bool pushed_ = false;
};
}}  // namespace ktcv2::room_render
