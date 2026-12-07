// F11 오픈채팅 목록 모두 표시 (SPEC F11, EX-AD6, EX-FOLD1, C3).
// Glue only; decisions are core/fold_policy. ABI: maxFoldedChatCount (Swift.Int)
// and isFolded (Swift.Bool) are pinned by the field descriptor sites and
// targets/abi.json; their ObjC ivar offsets are read after class realization.
// 25.11.3 (iOS 16) names the classes NowOpenChats*, the limit foldedChatCount (same
// let Swift.Int, 3) and the footer action buttonAction: the names come from the sites
// (the controller row's ivar, the toggle row's selector), and the two field
// descriptors are one of two optional variants (kFields26 / kFields25113).
// C2: every site and ABI check passes, or nothing is hooked.
#import "KTCV2Runtime.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#include <cstring>
#include "../../core/fold_policy.hpp"

namespace {
using namespace ktcv2;
using VoidFn = void (*)(id, SEL);
using BoolFn = void (*)(id, SEL, BOOL);
using FooterFn = void (*)(id, SEL, UITableView *, UIView *, NSInteger);
using HeightFn = CGFloat (*)(id, SEL, UITableView *, NSInteger);
// Init-family IMPs consume self and return +1; ARC must see both (review M11/9).
typedef id (*InitFn)(__attribute__((ns_consumed)) id, SEL, id) __attribute__((ns_returns_retained));
using AlphaFn = void (*)(id, SEL, CGFloat);

VoidFn originalDidLoad = nullptr, originalFooterLayout = nullptr;
BoolFn originalWillAppear = nullptr, originalSetHidden = nullptr, originalSetInteraction = nullptr;
FooterFn originalWillDisplayFooter = nullptr;
HeightFn originalFooterHeight = nullptr;
InitFn originalInitReuse = nullptr, originalInitCoder = nullptr;
AlphaFn originalSetAlpha = nullptr;
Class footerClass = Nil;
Ivar limitIvar = nullptr, foldedIvar = nullptr;
SEL toggleSelector = nullptr;  // the footer's own More action (toggle site)
// The field descriptors: 26.x (pinned in abi.json) or the 25.11.3 added rows
// (NowOpenChatsTableViewController.foldedChatCount, NowOpenChatsChatListMoreFooterView
// .isFolded; other type names than abi.json pins). Exactly one variant verifies.
const uint16_t kFields26[] = {gen::kSite_openchat_fold_controller_fields, gen::kSite_openchat_fold_footer_fields};
const uint16_t kFields25113[] = {gen::kSite_openchat_fold_now_controller_fields,
                                 gen::kSite_openchat_fold_now_footer_fields};
char kOriginalLimitKey, kMoreSectionKey, kPendingKey, kHiddenByUsKey, kDecisionKey;
char kWantHiddenKey, kWantAlphaKey, kWantInteractionKey;  // what the app last asked for

bool active = false;  // set only when every hook is in place (C2: a partial install acts OFF)

bool On() {
    static const char *key = gen::kNodes[NodeIndex("F11")].prefKey;
    return active && Pref(key);
}

core::FoldState FooterState(id footer) {
    if (!footer || ![footer isKindOfClass:footerClass]) return {false, false};
    const ptrdiff_t offset = ivar_getOffset(foldedIvar);
    uint8_t raw = 0;
    std::memcpy(&raw, reinterpret_cast<const uint8_t *>((__bridge const void *)footer) + offset, 1);
    return core::ReadFoldByte(raw);
}

void UpdateLimit(id controller) {
    int64_t *value = reinterpret_cast<int64_t *>(reinterpret_cast<uint8_t *>((__bridge void *)controller) +
                                                 ivar_getOffset(limitIvar));
    NSNumber *original = objc_getAssociatedObject(controller, &kOriginalLimitKey);
    const core::LimitPlan plan = core::PlanLimit(On(), *value, original != nil, original.longLongValue);
    if (plan.remember)
        objc_setAssociatedObject(controller, &kOriginalLimitKey, @(*value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (plan.forget) objc_setAssociatedObject(controller, &kOriginalLimitKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (plan.write) {
        const int64_t previous = *value;
        *value = plan.value;
        // The app's own limit, a number only (C7): 2026-12-01 the current target's limit is 3
        // joined rooms (legacy log); the device check needs it to build the fold condition.
        Log({{"f", "F11"}, {"ev", "fold_limit"}, {"enabled", plan.value == core::kUnfoldedLimit},
             {"count", static_cast<unsigned>(previous < 0 ? 0 : previous > 100000 ? 100000 : previous)}});
    }
}

core::FooterDecision DecisionFor(id footer) {
    NSNumber *d = objc_getAssociatedObject(footer, &kDecisionKey);
    return d ? static_cast<core::FooterDecision>(d.intValue) : core::FooterDecision::None;
}
void Decide(id footer, core::FooterDecision decision) {
    objc_setAssociatedObject(footer, &kDecisionKey, @(static_cast<int>(decision)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
bool Forced(id footer) { return core::ForceFooterHidden(On(), DecisionFor(footer)); }

// Hides the exact More footer while ON; undoes only what we hid, back to the values
// the app last asked for (its own defaults when it never asked).
void ApplyFooter(UIView *footer, bool hide) {
    if (![footer isKindOfClass:footerClass]) return;
    if (hide) {
        if (!objc_getAssociatedObject(footer, &kHiddenByUsKey)) {
            // Remember the app's values from before our first change.
            if (!objc_getAssociatedObject(footer, &kWantHiddenKey))
                objc_setAssociatedObject(footer, &kWantHiddenKey, @(footer.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!objc_getAssociatedObject(footer, &kWantAlphaKey))
                objc_setAssociatedObject(footer, &kWantAlphaKey, @(footer.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!objc_getAssociatedObject(footer, &kWantInteractionKey))
                objc_setAssociatedObject(footer, &kWantInteractionKey, @(footer.userInteractionEnabled),
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        objc_setAssociatedObject(footer, &kHiddenByUsKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        originalSetHidden(footer, @selector(setHidden:), YES);
        originalSetAlpha(footer, @selector(setAlpha:), 0.0);
        originalSetInteraction(footer, @selector(setUserInteractionEnabled:), NO);
    } else if (objc_getAssociatedObject(footer, &kHiddenByUsKey)) {
        objc_setAssociatedObject(footer, &kHiddenByUsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSNumber *hidden = objc_getAssociatedObject(footer, &kWantHiddenKey);
        NSNumber *alpha = objc_getAssociatedObject(footer, &kWantAlphaKey);
        NSNumber *interaction = objc_getAssociatedObject(footer, &kWantInteractionKey);
        originalSetHidden(footer, @selector(setHidden:), hidden ? hidden.boolValue : NO);
        originalSetAlpha(footer, @selector(setAlpha:), alpha ? alpha.doubleValue : 1.0);
        originalSetInteraction(footer, @selector(setUserInteractionEnabled:), interaction ? interaction.boolValue : YES);
    }
}

void DidLoad(id self, SEL sel) { UpdateLimit(self); originalDidLoad(self, sel); UpdateLimit(self); }
void WillAppear(id self, SEL sel, BOOL animated) {
    UpdateLimit(self);
    originalWillAppear(self, sel, animated);
    UpdateLimit(self);
}

// EX-AD6: the native action is a toggle; run it later only if the same footer
// still reads folded and is still on screen.
void ScheduleExpand(id controller, UITableView *table, UIView *footer, NSInteger section) {
    if (objc_getAssociatedObject(controller, &kPendingKey)) return;
    objc_setAssociatedObject(controller, &kPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak id weakController = controller;
    __weak UITableView *weakTable = table;
    __weak UIView *weakFooter = footer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        id c = weakController;
        UITableView *t = weakTable;
        UIView *f = weakFooter;
        if (c) objc_setAssociatedObject(c, &kPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        const bool valid = t && section >= 0 && section < t.numberOfSections;
        const bool same = valid && f && [t footerViewForSection:section] == f;
        if (!core::ConfirmDelayedExpand(On(), same, t.window != nil, valid, FooterState(f))) {
            LogOnce("F11.skip", {{"f", "F11"}, {"ev", "expand"}, {"ok", false}, {"reason", "recheck"}});
            return;
        }
        if (!toggleSelector) return;  // set only by Install (toggle site); never message a null selector
        reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(f, toggleSelector);
        CountRun("F11");
        Log({{"f", "F11"}, {"ev", "expand"}, {"ok", true}});
    });
}

void WillDisplayFooter(id self, SEL sel, UITableView *table, UIView *footer, NSInteger section) {
    originalWillDisplayFooter(self, sel, table, footer, section);
    if (![footer isKindOfClass:footerClass]) return;
    const core::FooterPlan plan = core::PlanFooter(On(), FooterState(footer));
    Decide(footer, core::DecisionOf(plan));
    if (plan == core::FooterPlan::Native) {  // OFF, or unknown state (C3)
        ApplyFooter(footer, false);
        objc_setAssociatedObject(self, &kMoreSectionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    UpdateLimit(self);
    objc_setAssociatedObject(self, &kMoreSectionKey, @(section), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ApplyFooter(footer, true);
    if (plan == core::FooterPlan::HideOnly) {
        LogOnce("F11.expanded", {{"f", "F11"}, {"ev", "already_expanded"}});
        return;
    }
    ScheduleExpand(self, table, footer, section);
}

CGFloat FooterHeight(id self, SEL sel, UITableView *table, NSInteger section) {
    NSNumber *more = objc_getAssociatedObject(self, &kMoreSectionKey);
    if (core::CollapseFooterHeight(On(), more != nil, more.longValue, section)) return 0.01;  // EX-FOLD1
    return originalFooterHeight(self, sel, table, section);
}

// A new footer is hidden at once only when its fold state is already known (no flash
// before willDisplay); an unknown state stays native (review item 10, C3).
void DecideNew(id footer) {
    if (![footer isKindOfClass:footerClass]) return;
    const core::FooterPlan plan = core::PlanFooter(On(), FooterState(footer));
    if (plan == core::FooterPlan::Native) return;  // no decision yet: willDisplay decides
    Decide(footer, core::DecisionOf(plan));
    ApplyFooter(footer, true);
}
__attribute__((ns_returns_retained)) id InitReuse(__attribute__((ns_consumed)) id self, SEL sel, id reuse) {
    id result = originalInitReuse(self, sel, reuse);
    DecideNew(result);
    return result;
}
__attribute__((ns_returns_retained)) id InitCoder(__attribute__((ns_consumed)) id self, SEL sel, id coder) {
    id result = originalInitCoder(self, sel, coder);
    DecideNew(result);
    return result;
}
void FooterLayout(id self, SEL sel) { originalFooterLayout(self, sel); ApplyFooter(self, Forced(self)); }
// The app's own requests are remembered for restoring, and pass through unless this
// footer was decided hidden while ON.
void SetHidden(id self, SEL sel, BOOL hidden) {
    objc_setAssociatedObject(self, &kWantHiddenKey, @(hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    originalSetHidden(self, sel, Forced(self) ? YES : hidden);
}
void SetAlpha(id self, SEL sel, CGFloat alpha) {
    objc_setAssociatedObject(self, &kWantAlphaKey, @(alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    originalSetAlpha(self, sel, Forced(self) ? 0.0 : alpha);
}
void SetInteraction(id self, SEL sel, BOOL on) {
    objc_setAssociatedObject(self, &kWantInteractionKey, @(on), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    originalSetInteraction(self, sel, Forced(self) ? NO : on);
}

// UIKit methods the footer inherits unchanged: add ours to the footer class only.
template <typename Fn>
bool Extend(SEL sel, const char *types, IMP replacement, Fn *original) {
    Method own = class_getInstanceMethod(footerClass, sel);
    if (!own || own != class_getInstanceMethod(UITableViewHeaderFooterView.class, sel) ||
        std::strcmp(method_getTypeEncoding(own), types))
        return false;
    *original = reinterpret_cast<Fn>(method_getImplementation(own));
    return class_addMethod(footerClass, sel, replacement, types);
}

// ABI checks next to the descriptor sites (abi.json): exact class kinds, ivar
// encodings and bounds after realization.
const char *CheckAbi(Class controller) {
    footerClass = objc_lookUpClass(gen::kSites[gen::kSite_openchat_fold_footer_init_reuse].cls);
    if (![controller isSubclassOfClass:UITableViewController.class] ||
        ![footerClass isSubclassOfClass:UITableViewHeaderFooterView.class])
        return "classes";
    const char *limitName = gen::kSites[gen::kSite_openchat_fold_controller_view_did_load].ivar;
    limitIvar = limitName ? class_getInstanceVariable(controller, limitName) : nullptr;
    foldedIvar = class_getInstanceVariable(footerClass, "isFolded");
    const char *lt = limitIvar ? ivar_getTypeEncoding(limitIvar) : nullptr;
    const char *ft = foldedIvar ? ivar_getTypeEncoding(foldedIvar) : nullptr;
    const ptrdiff_t lo = limitIvar ? ivar_getOffset(limitIvar) : -1;
    const ptrdiff_t fo = foldedIvar ? ivar_getOffset(foldedIvar) : -1;
    if (!lt || *lt || lo < 0 || lo % 8 || size_t(lo) + 8 > class_getInstanceSize(controller)) return "abi_limit";
    if (!ft || (*ft && std::strcmp(ft, "B")) || fo < 0 || size_t(fo) + 1 > class_getInstanceSize(footerClass))
        return "abi_folded";
    return nullptr;
}

template <typename Fn>
const char *Hook(uint16_t site, IMP replacement, Fn *original) {
    // The live slot: the engine publishes the original before the hook is reachable (review H3).
    const InstallOutcome r = HookObjC(site, replacement, reinterpret_cast<IMP *>(original));
    return r.ok ? nullptr : r.reason;
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F11(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F11")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    const char *variantWhy = nullptr;
    const VariantState fields26 = CheckVariant(kFields26, 2, &variantWhy);
    if (fields26 == VariantState::Bad) return {false, variantWhy};
    const VariantState fields25113 = CheckVariant(kFields25113, 2, &variantWhy);
    if (fields25113 == VariantState::Bad) return {false, variantWhy};
    if ((fields26 == VariantState::Ready) == (fields25113 == VariantState::Ready)) return {false, "fields_variant"};
    toggleSelector = sel_registerName(gen::kSites[gen::kSite_openchat_fold_footer_toggle_action].selector);
    Class controller = objc_lookUpClass(gen::kSites[gen::kSite_openchat_fold_controller_view_did_load].cls);
    if (const char *why = CheckAbi(controller)) return {false, why};
    if (!Extend(@selector(layoutSubviews), "v16@0:8", reinterpret_cast<IMP>(&FooterLayout), &originalFooterLayout) ||
        !Extend(@selector(setHidden:), "v20@0:8B16", reinterpret_cast<IMP>(&SetHidden), &originalSetHidden) ||
        !Extend(@selector(setAlpha:), "v24@0:8d16", reinterpret_cast<IMP>(&SetAlpha), &originalSetAlpha) ||
        !Extend(@selector(setUserInteractionEnabled:), "v20@0:8B16", reinterpret_cast<IMP>(&SetInteraction),
                &originalSetInteraction))
        return {false, "footer_inherited"};
    const char *why = Hook(gen::kSite_openchat_fold_controller_view_did_load, reinterpret_cast<IMP>(&DidLoad), &originalDidLoad);
    if (!why) why = Hook(gen::kSite_openchat_fold_controller_view_will_appear, reinterpret_cast<IMP>(&WillAppear), &originalWillAppear);
    if (!why) why = Hook(gen::kSite_openchat_fold_controller_will_display_footer, reinterpret_cast<IMP>(&WillDisplayFooter), &originalWillDisplayFooter);
    if (!why) why = Hook(gen::kSite_openchat_fold_controller_footer_height, reinterpret_cast<IMP>(&FooterHeight), &originalFooterHeight);
    if (!why) why = Hook(gen::kSite_openchat_fold_footer_init_reuse, reinterpret_cast<IMP>(&InitReuse), &originalInitReuse);
    if (!why) why = Hook(gen::kSite_openchat_fold_footer_init_coder, reinterpret_cast<IMP>(&InitCoder), &originalInitCoder);
    active = why == nullptr;
    return {active, why};
}
