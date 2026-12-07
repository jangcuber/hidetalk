// KTCNotiBadgeGuard.dylib: SPEC EX-INS15 (notification service extension badge guard).
//
// A re-signed IPA whose signer does not grant the app group (Feather enterprise profile,
// 2026-12-07) leaves the KakaoTalk notification service extension (NSE) unable to read the
// shared unread count. It then writes badge 0 into every push, and iOS clears the badge
// and every delivered KakaoTalk notification. tools/build_ipa.py adds one LC_LOAD_DYLIB for
// this image to the NSE executable only (not the app, not the tweak dylib).
//
// Only when the NSE's own app group container is unreachable: -[UNMutableNotificationContent
// setBadge:] stores nil (badge unchanged) whatever it is given, and
// -[UNUserNotificationCenter setBadgeCount:withCompletionHandler:] with 0 is skipped and its
// completion is called without an error. A normally signed or App Store install keeps the
// original behaviour. Links only Foundation, UserNotifications and libobjc (libSystem implied).
// Log lines carry no badge value, identifier or path.
#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "KTCNotiBadgeGuard.h"

static NSString *const kServicePoint = @"com.apple.usernotifications.service";
// The key the NSE's Info.plist names its group with (the coexist clone step rewrites it).
static NSString *const kGroupKey = @"APP_GROUPS_IDENTIFIER";

typedef void (*KTCSetBadgeIMP)(id, SEL, NSNumber *);
typedef void (*KTCSetCountIMP)(id, SEL, NSInteger, void (^)(NSError *));
static KTCSetBadgeIMP gSetBadge;
static KTCSetCountIMP gSetCount;

static void KTCLog(const char *line) {
    os_log(OS_LOG_DEFAULT, "%{public}s", line);
}

NSArray<NSString *> *KTCNotiBadgeGuardGroups(NSDictionary *info) {
    id named = info[kGroupKey];
    if ([named isKindOfClass:[NSString class]] && [(NSString *)named length] > 0)
        return @[ named ];
    // No key: the standard and coexist groups (KakaoTalk / KakaoTalk2).
    return @[ @"group.com.iwilab.KakaoTalk", @"group.com.iwilab.KakaoTalk2" ];
}

KTCNotiBadgeGuardReason KTCNotiBadgeGuardDecide(NSDictionary *info, BOOL (^reachable)(NSString *group)) {
    id extension = info[@"NSExtension"];
    id point = [extension isKindOfClass:[NSDictionary class]] ? extension[@"NSExtensionPointIdentifier"] : nil;
    if (![point isKindOfClass:[NSString class]] || ![point isEqualToString:kServicePoint])
        return KTCNotiBadgeGuardNotService;
    for (NSString *group in KTCNotiBadgeGuardGroups(info))
        if (reachable(group))
            return KTCNotiBadgeGuardAppGroup;
    return KTCNotiBadgeGuardNoAppGroup;
}

static void KTCGuardSetBadge(id self, SEL _cmd, NSNumber *badge) {
    if (badge != nil)
        KTCLog("[KTC] f=NSE ev=badge_skip via=content");
    gSetBadge(self, _cmd, nil);
}

static void KTCGuardSetCount(id self, SEL _cmd, NSInteger count, void (^done)(NSError *)) {
    if (count != 0) {
        gSetCount(self, _cmd, count, done);
        return;
    }
    KTCLog("[KTC] f=NSE ev=badge_skip via=center");
    if (done) {
        void (^copied)(NSError *) = [done copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ copied(nil); });
    }
}

// The class's own implementation is replaced (added when inherited); the previous one is kept.
static IMP KTCSwap(Class cls, SEL sel, IMP replacement) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method)
        return NULL;
    IMP inherited = method_getImplementation(method);
    IMP previous = class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(method));
    return previous ? previous : inherited;
}

BOOL KTCNotiBadgeGuardInstall(void) {
    static dispatch_once_t once;
    static BOOL installed;
    dispatch_once(&once, ^{
        IMP badge = KTCSwap([UNMutableNotificationContent class], @selector(setBadge:), (IMP)KTCGuardSetBadge);
        if (!badge)
            return;
        gSetBadge = (KTCSetBadgeIMP)badge;
        SEL count = @selector(setBadgeCount:withCompletionHandler:);
        IMP center = KTCSwap([UNUserNotificationCenter class], count, (IMP)KTCGuardSetCount);
        if (center)
            gSetCount = (KTCSetCountIMP)center;
        installed = YES;
    });
    return installed;
}

#ifndef KTC_NOTI_BADGE_GUARD_NO_CONSTRUCTOR
__attribute__((constructor)) static void KTCNotiBadgeGuardStart(void) {
    @autoreleasepool {
        NSFileManager *files = [NSFileManager defaultManager];
        KTCNotiBadgeGuardReason reason = KTCNotiBadgeGuardDecide(NSBundle.mainBundle.infoDictionary, ^BOOL(NSString *group) {
            return [files containerURLForSecurityApplicationGroupIdentifier:group] != nil;
        });
        if (reason == KTCNotiBadgeGuardNotService) {
            KTCLog("[KTC] f=NSE ev=badge_guard on=0 reason=not_service");
        } else if (reason == KTCNotiBadgeGuardAppGroup) {
            KTCLog("[KTC] f=NSE ev=badge_guard on=0 reason=app_group");
        } else if (!KTCNotiBadgeGuardInstall()) {
            KTCLog("[KTC] f=NSE ev=badge_guard on=0 reason=no_method");
        } else {
            KTCLog("[KTC] f=NSE ev=badge_guard on=1 reason=no_app_group");
        }
    }
}
#endif
