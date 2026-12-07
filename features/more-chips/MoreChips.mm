// svc.more_chips: More reselection for F26/F27 (SPEC F26~F29, EX-MORE1, EX-MORE2).
// A handler of svc.tabbar_touch (the one hook on tabbar.main.touch_up_inside,
// shared with F02/F06; review M2). Decision: core::PlanMoreReselect.
// The chip list itself is filtered by svc.snapshot; this only picks the next
// remaining chip the app's own way (its collection delegate's didSelect).
#import "KTCV2Runtime.h"  // MoreChips.h (F26/F27 guards) names feature sites: not needed here
#import <UIKit/UIKit.h>
#import "../tabbar/TabBarTouch.h"
#include "../../core/snapshot_filter.hpp"
#include "../snapshot/SnapshotService.h"

namespace {
Class chipViewClass = Nil;

bool Effective(const char *feature) {
    const int node = ktcv2::NodeIndex(feature);
    return node >= 0 && ktcv2::StatusOf(node).state == ktcv2::NodeState::Installed &&
           ktcv2::Pref(ktcv2::gen::kNodes[node].prefKey);
}

UITabBarController *TabsFor(UIControl *button) {
    if (UITabBarController *tabs = ktcv2::tabbar::DelegateTabs(button)) return tabs;  // 25.11.3 entry
    for (UIResponder *r = button; r; r = r.nextResponder)
        if ([r isKindOfClass:UITabBarController.class]) return (UITabBarController *)r;
    NSMutableArray<UIViewController *> *queue = [NSMutableArray array];
    if (UIViewController *root = button.window.rootViewController) [queue addObject:root];
    for (unsigned seen = 0; queue.count && seen < 64; ++seen) {
        UIViewController *c = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([c isKindOfClass:UITabBarController.class] && c.isViewLoaded && [button isDescendantOfView:c.view])
            return (UITabBarController *)c;
        [queue addObjectsFromArray:c.childViewControllers];
    }
    return nil;
}

// The chip collection whose delegate is exactly the verified MoreTabChipTabView.
UICollectionView *Chips(UIView *view, unsigned depth) {
    if (!view || depth == 0) return nil;
    if ([view isKindOfClass:UICollectionView.class]) {
        id delegate = [(UICollectionView *)view delegate];
        if (delegate && object_getClass(delegate) == chipViewClass) return (UICollectionView *)view;
    }
    for (UIView *child in view.subviews)
        if (UICollectionView *match = Chips(child, depth - 1)) return match;
    return nil;
}

// The chip collection found last time under this controller (weak), reused while it is still
// in that controller's view with the same delegate; otherwise one tree search (2026-12-03
// ad-hide review: every More tap searched the selected screen 24 levels deep).
char chipsKey;
UICollectionView *ChipsIn(UIViewController *controller) {
    UIView *root = controller.viewIfLoaded;
    if (!root) return nil;
    NSPointerArray *box = objc_getAssociatedObject(controller, &chipsKey);
    UICollectionView *cached = box.count ? (__bridge UICollectionView *)[box pointerAtIndex:0] : nil;
    if (cached && object_getClass(cached.delegate) == chipViewClass && [cached isDescendantOfView:root]) return cached;
    UICollectionView *found = Chips(root, 24);
    NSPointerArray *next = nil;
    if (found) {
        next = [NSPointerArray weakObjectsPointerArray];
        [next addPointer:(__bridge void *)found];
    }
    objc_setAssociatedObject(controller, &chipsKey, next, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return found;
}

void Feedback() {
    // Swallowing the touch-up also drops the app's selection feedback; give it back once.
    UISelectionFeedbackGenerator *feedback = [UISelectionFeedbackGenerator new];
    [feedback selectionChanged];
}

// true when the touch was handled here (not passed to the app).
bool Reselect(UIControl *button) {
    if (![ktcv2::tabbar::IdentifierOf(button) isEqualToString:@"com.kakao.tabbaritem.more"]) return false;
    ktcv2::core::MoreReselectFacts f;
    f.hideActive = Effective("F26") || Effective("F27");
    if (!f.hideActive) return false;
    f.chipsFiltered = ktcv2::snapshot::RemovedCount("F26") + ktcv2::snapshot::RemovedCount("F27") > 0;
    UIViewController *selected = TabsFor(button).selectedViewController;
    UICollectionView *chips = ChipsIn(selected);
    f.moreShown = chips.window != nil && chips.numberOfSections == 1;
    NSIndexPath *next = nil;
    if (f.moreShown) {
        f.count = [chips numberOfItemsInSection:0];
        NSArray<NSIndexPath *> *picked = chips.indexPathsForSelectedItems;
        if (picked.count == 1 && picked.firstObject.section == 0) f.selected = picked.firstObject.item;
        if (f.count >= 2 && f.selected >= 0 && f.selected < f.count) {
            next = [NSIndexPath indexPathForItem:(f.selected + 1) % f.count inSection:0];
            UICollectionViewCell *cell = [chips cellForItemAtIndexPath:next];
            f.nextVisible = cell && !cell.hidden;
        }
    }
    long index = -1;
    switch (ktcv2::core::PlanMoreReselect(f, &index)) {
        case ktcv2::core::MoreReselect::Original:
            return false;
        case ktcv2::core::MoreReselect::Keep:
            Feedback();
            ktcv2::LogOnce("more_chips.keep", {{"ev", "more_reselect"}, {"entry", "keep"}, {"count", int(f.count)}});
            return true;
        case ktcv2::core::MoreReselect::SelectNext: {
            next = [NSIndexPath indexPathForItem:index inSection:0];
            Feedback();
            [chips selectItemAtIndexPath:next animated:NO scrollPosition:UICollectionViewScrollPositionNone];
            id<UICollectionViewDelegate> delegate = chips.delegate;
            if ([delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)])
                [delegate collectionView:chips didSelectItemAtIndexPath:next];
            ktcv2::LogOnce("more_chips.next", {{"ev", "more_reselect"}, {"entry", "next"}, {"count", int(f.count)}});
            return true;
        }
    }
    return false;
}

}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_MoreChips(void) {
    // C2: the tab entry of this version (26.x touch-up row, or the 25.11.3 delegate rows).
    if (const ktcv2::InstallOutcome entry = ktcv2::tabbar::VerifyTouchEntry(); !entry.ok) return entry;
    {
        const char *why = nullptr;
        if (!ktcv2::VerifySite(ktcv2::gen::kSite_more_chips_select_thunk, &why)) return {false, why};  // C2
    }
    chipViewClass = objc_lookUpClass(ktcv2::gen::kSites[ktcv2::gen::kSite_more_chips_select_thunk].cls);
    if (!chipViewClass) return {false, "class_missing"};
    return ktcv2::tabbar::RegisterTouchHandler(&Reselect);  // svc.tabbar_touch owns the hook
}
