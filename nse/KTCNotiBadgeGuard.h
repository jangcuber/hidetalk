// SPEC EX-INS15. Decision and install entry points of KTCNotiBadgeGuard.dylib, declared
// for the host test (tests/nse/test_badge_guard.m). The dylib exports nothing.
#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, KTCNotiBadgeGuardReason) {
    KTCNotiBadgeGuardNotService = 0,  // not a com.apple.usernotifications.service extension
    KTCNotiBadgeGuardAppGroup = 1,    // its app group container is reachable: change nothing
    KTCNotiBadgeGuardNoAppGroup = 2,  // no container: keep the badge unchanged
};

// Info.plist APP_GROUPS_IDENTIFIER when present, else the standard and coexist groups.
NSArray<NSString *> *KTCNotiBadgeGuardGroups(NSDictionary *info);
// NoAppGroup only for a notification service extension none of whose groups is reachable.
KTCNotiBadgeGuardReason KTCNotiBadgeGuardDecide(NSDictionary *info, BOOL (^reachable)(NSString *group));
// Replaces the two badge setters once; NO when UNMutableNotificationContent has no setBadge:.
BOOL KTCNotiBadgeGuardInstall(void);
