// F32 링크를 기본 브라우저로 열기 (SPEC F32, EX-BRW1~3).
// Glue only: four verified routes -> handlers. Which URL may leave the app is
// core::OpensExternally (EX-BRW1). URLs and hosts are never logged (C7).
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "KTCV2Runtime.h"
#include "../../core/privacy_media.hpp"
#include <cstring>
#include <ptrauth.h>

namespace {
using MoveFn = void (*)(id, SEL, id);
// An init-family IMP: consumes self, returns +1 (ARC must see both).
typedef id (*InitFn)(__attribute__((ns_consumed)) id, SEL, id, BOOL) __attribute__((ns_returns_retained));
using AppearFn = void (*)(UIViewController *, SEL, BOOL);
using LoadFn = void (*)(UIViewController *, SEL, id);
MoveFn originalMove = nullptr;
InitFn originalInit = nullptr;
AppearFn originalAppear = nullptr;
LoadFn originalLoad = nullptr;
bool installed = false;
char kExternalURLKey, kHandledKey, kNativeSessionKey, kPendingKey;

const char *Key() {
    static const char *key = ktcv2::gen::kNodes[ktcv2::NodeIndex("F32")].prefKey;
    return key;
}
bool Enabled() { return installed && ktcv2::Pref(Key()); }

NSURL *HttpURL(id value) {
    NSURL *url = [value isKindOfClass:NSURL.class] ? value
               : [value isKindOfClass:NSString.class] ? [NSURL URLWithString:value] : nil;
    ktcv2::core::LinkFacts facts{url.scheme.UTF8String ?: "", url.host.UTF8String ?: "", false};
    return ktcv2::core::IsHttpLink(facts) ? url : nil;
}

bool External(NSURL *url) {
    if (!url) return false;
    ktcv2::core::LinkFacts facts{url.scheme.UTF8String ?: "", url.host.UTF8String ?: "",
                                 url.user != nil || url.password != nil};
    return ktcv2::core::OpensExternally(facts);
}

void OnMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

void Route(const char *entry, const char *state) {
    ktcv2::Log({{"f", "F32"}, {"ev", "route"}, {"entry", entry}, {"state", state}});
}

// ① AppNavigator: open outside; on failure fall back to the app's own route (EX-BRW2).
void Move(id self, SEL selector, id value) {
    NSURL *url = HttpURL(value);
    if (Enabled() && External(url) && [UIApplication.sharedApplication canOpenURL:url]) {
        ktcv2::CountRun("F32");
        Route("navigator", "external");
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL success) {
            ktcv2::Log({{"f", "F32"}, {"ev", "opened"}, {"entry", "navigator"}, {"ok", static_cast<bool>(success)}});
            if (!success && originalMove) OnMain(^{ originalMove(self, selector, value); });
        }];
        return;
    }
    if (originalMove) originalMove(self, selector, value);
}

// ② KAOInAppWebViewController built without the navigator (custom scheme route).
__attribute__((ns_returns_retained)) id Init(__attribute__((ns_consumed)) id self, SEL selector, id value, BOOL auth) {
    id controller = originalInit ? originalInit(self, selector, value, auth) : self;
    if (!controller) return controller;
    NSURL *url = HttpURL(value);
    const auto record = ktcv2::core::RecordKaoInit(auth, url != nil, External(url));
    objc_setAssociatedObject(controller, &kNativeSessionKey,
                             record == ktcv2::core::KaoRecord::NativeSession ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(controller, &kExternalURLKey,
                             record == ktcv2::core::KaoRecord::ExternalCandidate ? url : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return controller;
}

UIView *FirstWebView(UIView *view, unsigned depth) {
    static Class web = objc_lookUpClass("WKWebView");
    if (!view || depth > 24) return nil;
    if (web && [view isKindOfClass:web]) return view;
    for (UIView *child in view.subviews)
        if (UIView *found = FirstWebView(child, depth + 1)) return found;
    return nil;
}

NSURL *VisibleURL(UIViewController *controller) {
    UIView *web = FirstWebView(controller.viewIfLoaded, 0);
    SEL getter = sel_registerName("URL");
    if (![web respondsToSelector:getter]) return nil;
    id value = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(web, getter);
    return [value isKindOfClass:NSURL.class] ? value : nil;
}

void Close(UIViewController *controller) {
    UINavigationController *nav = controller.navigationController;
    if (nav && nav.viewControllers.lastObject != controller) return;
    if (nav.viewControllers.count >= 2) { [nav popViewControllerAnimated:NO]; return; }
    UIViewController *shown = nav ?: controller;
    if (shown.presentingViewController.presentedViewController == shown)
        [shown dismissViewControllerAnimated:NO completion:nil];
}

void Appear(UIViewController *self, SEL selector, BOOL animated) {
    if (originalAppear) originalAppear(self, selector, animated);
    if (!Enabled()) return;
    const bool handled = [objc_getAssociatedObject(self, &kHandledKey) boolValue];
    const bool native = [objc_getAssociatedObject(self, &kNativeSessionKey) boolValue];
    NSURL *initial = objc_getAssociatedObject(self, &kExternalURLKey);
    NSURL *visible = (handled || native) ? nil : VisibleURL(self);
    NSURL *url = initial ?: visible;  // EX-BRW3: strong local before the association is cleared
    const bool opens = ktcv2::core::KaoAppearOpens(true, handled, native, External(url), initial != nil, visible != nil,
                                                   initial && visible && [visible isEqual:initial]);
    if (handled || native || !External(url)) return;
    objc_setAssociatedObject(self, &kExternalURLKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, &kHandledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!opens) { Route("kao", "redirected"); return; }
    if (![UIApplication.sharedApplication canOpenURL:url]) { Route("kao", "unavailable"); return; }
    ktcv2::CountRun("F32");
    Route("kao", "external");
    // Full audit X4-05: like legacy, the pending callback keeps the browser alive until
    // iOS answers (its deallocator can end the current user activity), then releases it.
    UIViewController *browser = self;
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL success) {
        ktcv2::Log({{"f", "F32"}, {"ev", "opened"}, {"entry", "kao"}, {"ok", static_cast<bool>(success)}});
        if (success) OnMain(^{ Close(browser); });
    }];
}

// ③ The ordinary Talk browser (inherited loadUrl:, overridden on this subclass only).
void Load(UIViewController *self, SEL selector, id value) {
    objc_setAssociatedObject(self, &kPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // EX-BRW3
    NSURL *url = HttpURL(value);
    if (Enabled() && External(url) && [UIApplication.sharedApplication canOpenURL:url]) {
        NSObject *request = [NSObject new];
        objc_setAssociatedObject(self, &kPendingKey, request, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ktcv2::CountRun("F32");
        Route("talk", "external");
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL success) {
            ktcv2::Log({{"f", "F32"}, {"ev", "opened"}, {"entry", "talk"}, {"ok", static_cast<bool>(success)}});
            OnMain(^{
                if (objc_getAssociatedObject(self, &kPendingKey) != request) return;  // superseded
                objc_setAssociatedObject(self, &kPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (success) Close(self);
                else if (originalLoad) originalLoad(self, selector, value);  // EX-BRW2
            });
        }];
        return;
    }
    if (originalLoad) originalLoad(self, selector, value);
}

uintptr_t Strip(IMP imp) {
    return reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<void *>(imp), ptrauth_key_function_pointer));
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F32(void) {
    using namespace ktcv2;
    const uint16_t all[] = {gen::kSite_browser_route_app_navigator_move, gen::kSite_browser_route_kao_init,
                            gen::kSite_browser_route_kao_appear, gen::kSite_browser_route_talk_base_load,
                            gen::kSite_browser_route_talk_browser_view_did_load};
    const char *why = nullptr;
    for (uint16_t site : all)
        if (!VerifySite(site, &why)) return {false, why};
    // ③: the subclass must still inherit exactly the verified base loadUrl: (C2).
    const Site &anchor = gen::kSites[gen::kSite_browser_route_talk_browser_view_did_load];
    const Site &base = gen::kSites[gen::kSite_browser_route_talk_base_load];
    Class talk = objc_lookUpClass(anchor.cls);
    Method load = talk ? class_getInstanceMethod(talk, sel_registerName(base.selector)) : nullptr;
    if (!load || Strip(method_getImplementation(load)) != SiteAddress(gen::kSite_browser_route_talk_base_load))
        return {false, "inherited_load"};
    // The engine publishes each original before the swap can be reached.
    InstallOutcome r = HookObjC(gen::kSite_browser_route_app_navigator_move, reinterpret_cast<IMP>(&Move),
                                reinterpret_cast<IMP *>(&originalMove));
    if (r.ok) r = HookObjC(gen::kSite_browser_route_kao_init, reinterpret_cast<IMP>(&Init), reinterpret_cast<IMP *>(&originalInit));
    if (r.ok) r = HookObjC(gen::kSite_browser_route_kao_appear, reinterpret_cast<IMP>(&Appear),
                           reinterpret_cast<IMP *>(&originalAppear));
    if (r.ok) r = HookObjCInherited(gen::kSite_browser_route_talk_browser_view_did_load, base.selector, base.types,
                                    reinterpret_cast<IMP>(&Load), reinterpret_cast<IMP *>(&originalLoad));
    // Hooks that went in stay pass-through (every handler checks `installed`).
    installed = r.ok;
    Log({{"f", "F32"}, {"ev", "install"}, {"ok", r.ok}, {"reason", r.reason}});
    return r;
}
