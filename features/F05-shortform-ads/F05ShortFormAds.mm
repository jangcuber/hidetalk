// F05 숏폼 탭 광고 숨김 (SPEC F05, EX-SF1, C3).
// The short-form tab is a full-page paged collection. An ad page is not
// removed (that leaves a zero-sized black page); once it has settled in the
// middle, the collection moves to the nearest content page in the swipe
// direction. Decisions: core/shortform_skip. Glue: UIKit collection calls.
#import "KTCV2Runtime.h"
#include <atomic>
#import <UIKit/UIKit.h>
#include "../../core/shortform_skip.hpp"

namespace {
using DisplayFn = void (*)(id, SEL, id, id, id);
using ScrollFn = void (*)(id, SEL, id);
using DragFn = void (*)(id, SEL, id, BOOL);
DisplayFn originalDisplay = nullptr;
ScrollFn originalDecelerate = nullptr;
DragFn originalDrag = nullptr;
Class adCellClass = Nil;
char pendingKey, directionKey;

constexpr uint16_t kSites[] = {
    ktcv2::gen::kSite_shortform_ad_cell_fields,
    ktcv2::gen::kSite_shortform_container_scroll_dispatch,
    ktcv2::gen::kSite_shortform_container_end_decelerating_body,
    ktcv2::gen::kSite_shortform_container_will_display,
    ktcv2::gen::kSite_shortform_container_end_decelerating,
    ktcv2::gen::kSite_shortform_container_end_dragging,
};
// 25.11.3 inlines the willDisplay Swift body into its @objc thunk (the thunk's whole range is
// verified): Ready on 26.x, Absent there, a stale row stops F05.
constexpr uint16_t kBody[] = {ktcv2::gen::kSite_shortform_container_will_display_body};
// The ad page cell pinned by shortform.ad_cell.fields: module ShortFormTabPresentation on 26.x,
// ShortFormTab on 25.11.3 (one of them exists in a build).
const char *const kAdCellNames[] = {"_TtC24ShortFormTabPresentation25ShortFormTabContentADCell",
                                    "_TtC12ShortFormTab25ShortFormTabContentADCell"};

// Published after the last hook (review item 12): a partial install acts OFF and
// every placed replacement only forwards.
std::atomic<bool> active{false};

bool Enabled() {
    static const char *key = ktcv2::gen::kNodes[ktcv2::NodeIndex("F05")].prefKey;
    return active.load(std::memory_order_acquire) && ktcv2::Pref(key);
}

NSIndexPath *CenteredPage(UICollectionView *collection) {
    const CGRect area = collection.bounds;
    return [collection indexPathForItemAtPoint:CGPointMake(CGRectGetMidX(area), CGRectGetMidY(area))];
}

int Direction(UICollectionView *collection, NSIndexPath *path) {
    ktcv2::core::SwipeHint hint;
    hint.velocityY = [collection.panGestureRecognizer velocityInView:collection].y;
    if (NSNumber *last = objc_getAssociatedObject(collection, &directionKey)) {
        hint.hasLast = true;
        hint.last = last.intValue;
    }
    for (NSIndexPath *visible in collection.indexPathsForVisibleItems) {
        if (visible.section != path.section || visible.item == path.item) continue;
        hint.hasNeighbour = true;
        hint.neighbourItem = visible.item;
        break;
    }
    return ktcv2::core::SkipDirection(hint, path.item);
}

// Scroll to each candidate until a page that is not an ad shows up. Stops if
// the data changes under us; restores the offset when nothing qualifies.
NSIndexPath *SkipFrom(UICollectionView *collection, NSIndexPath *from, int direction) {
    if (from.section >= collection.numberOfSections) return nil;
    const NSInteger count = [collection numberOfItemsInSection:from.section];
    const CGPoint origin = collection.contentOffset;
    for (long item : ktcv2::core::SkipCandidates(from.item, count, direction)) {
        if (from.section >= collection.numberOfSections || count != [collection numberOfItemsInSection:from.section]) {
            // The data changed under us: put the page back where it was (review Low: it could stay
            // on an in-between offset).
            [collection setContentOffset:origin animated:NO];
            return nil;
        }
        NSIndexPath *target = [NSIndexPath indexPathForItem:item inSection:from.section];
        [collection scrollToItemAtIndexPath:target atScrollPosition:UICollectionViewScrollPositionCenteredVertically
                                   animated:NO];
        [collection layoutIfNeeded];
        if (object_getClass([collection cellForItemAtIndexPath:target]) != adCellClass) return target;
    }
    [collection setContentOffset:origin animated:NO];
    return nil;
}

// One settle check; `tries` counts the waits for new pages after a last-page ad (WaitForMore).
// The page is judged by the class of the cell now at `path`, not by the cell object seen first:
// a reload during the wait for more pages puts a new cell on the same ad item, and its own
// willDisplay was ignored while this check was pending (post-0.9.15 review).
void Check(UICollectionView *collection, __weak id weakOwner, NSIndexPath *path, int direction, int tries) {
    if (collection.window && collection.delegate == weakOwner && !collection.dragging && Enabled() &&
        [CenteredPage(collection) isEqual:path] &&
        object_getClass([collection cellForItemAtIndexPath:path]) == adCellClass) {
        const long count = path.section < collection.numberOfSections ? [collection numberOfItemsInSection:path.section] : 0;
        if (ktcv2::core::WaitForMore(path.item, count, direction, tries)) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                Check(collection, weakOwner, path, direction, tries + 1);
            });
            return;  // still pending
        }
        if (NSIndexPath *target = SkipFrom(collection, path, direction)) {
            ktcv2::CountRun("F05");
            ktcv2::Log({{"f", "F05"}, {"ev", "skip"}, {"state", target.item > path.item ? "forward" : "backward"},
                        {"count", static_cast<int>(labs(target.item - path.item))}});
        }
    }
    objc_setAssociatedObject(collection, &pendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void MaybeSkip(id owner, UICollectionView *collection, UICollectionViewCell *cell, NSIndexPath *path) {
    if (!path || object_getClass(cell) != adCellClass) return;  // C3: only the verified ad page class
    ktcv2::LogOnce("F05.ad_page", {{"f", "F05"}, {"ev", "ad_page"}});
    if (!Enabled() || objc_getAssociatedObject(collection, &pendingKey)) return;
    const int direction = Direction(collection, path);
    objc_setAssociatedObject(collection, &pendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak id weakOwner = owner;
    dispatch_async(dispatch_get_main_queue(), ^{ Check(collection, weakOwner, path, direction, 0); });
}

void Settled(id owner, id scrollView) {
    if (![scrollView isKindOfClass:UICollectionView.class]) return;
    UICollectionView *collection = scrollView;
    NSIndexPath *path = CenteredPage(collection);
    if (path) MaybeSkip(owner, collection, [collection cellForItemAtIndexPath:path], path);
}

void WillDisplay(id self, SEL selector, id collection, id cell, id path) {
    originalDisplay(self, selector, collection, cell, path);
    if ([collection isKindOfClass:UICollectionView.class]) MaybeSkip(self, collection, cell, path);
}

void EndDecelerating(id self, SEL selector, id scrollView) {
    originalDecelerate(self, selector, scrollView);
    Settled(self, scrollView);
}

void EndDragging(id self, SEL selector, id scrollView, BOOL decelerate) {
    if ([scrollView isKindOfClass:UIScrollView.class]) {
        UIScrollView *view = scrollView;
        const double y = [view.panGestureRecognizer translationInView:view].y;
        if (ktcv2::core::DragIsMeaningful(y))
            objc_setAssociatedObject(view, &directionKey, @(ktcv2::core::DragDirection(y)),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    originalDrag(self, selector, scrollView, decelerate);
    if (!decelerate) Settled(self, scrollView);
}

template <typename Fn>
bool Hook(uint16_t site, Fn replacement, Fn *original, ktcv2::InstallOutcome *outcome) {
    // The live slot: the engine publishes the original before the hook is reachable (review H3).
    *outcome = ktcv2::HookObjC(site, reinterpret_cast<IMP>(replacement), reinterpret_cast<IMP *>(original));
    return outcome->ok;
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F05(void) {
    for (uint16_t site : kSites) {  // C2: all or nothing
        const char *why = nullptr;
        if (!ktcv2::VerifySite(site, &why)) return {false, why};
    }
    const char *variantWhy = nullptr;
    if (ktcv2::CheckVariant(kBody, 1, &variantWhy) == ktcv2::VariantState::Bad) return {false, variantWhy};
    Class container = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_shortform_container_will_display].cls);
    // The class whose field layout shortform.ad_cell.fields pins.
    for (const char *name : kAdCellNames)
        if (!adCellClass) adCellClass = objc_lookUpClass(name);
    if (![container isSubclassOfClass:UIViewController.class] || ![adCellClass isSubclassOfClass:UICollectionViewCell.class])
        return {false, "class_shape"};
    ktcv2::InstallOutcome outcome{true, nullptr};
    if (!Hook(ktcv2::gen::kSite_shortform_container_will_display, &WillDisplay, &originalDisplay, &outcome) ||
        !Hook(ktcv2::gen::kSite_shortform_container_end_decelerating, &EndDecelerating, &originalDecelerate, &outcome) ||
        !Hook(ktcv2::gen::kSite_shortform_container_end_dragging, &EndDragging, &originalDrag, &outcome))
        return outcome;
    active.store(true, std::memory_order_release);
    return {true, nullptr};
}
