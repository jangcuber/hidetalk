// svc.static_engine and svc.portable_keychain (IPA/LC only, EX-INS2).
// Probes create, read back and remove only our own random, empty item. App
// secrets are never queried, updated or deleted.
#import "KTCV2Runtime.h"
#import <Security/Security.h>
#include <dlfcn.h>
#include "../core/keychain_policy.hpp"

extern "C" void KTCV2SetPortableAccessGroup(const char *group);  // Swift, write-once
extern "C" void KTCV2PortableAccessGroup(void);  // Swift String getter; address only, never called from C

namespace ktcv2 {
// EX-KEY1 / EX-INS2b (runtime/key_recovery.mm): the group this launch installed and the
// signed entitlement list, read by the key recovery after svc.portable_keychain installed.
std::string portableGroup;
core::Entitlements ReadEntitlements();
const std::string &PortableKeychainGroup() { return portableGroup; }
core::Entitlements SignedEntitlements() { return ReadEntitlements(); }
namespace {
NSString *const kProbeService = @"io.github.kakaotalkcustomizer.v2.signing-probe";

}  // namespace
core::Entitlements ReadEntitlements() {
    core::Entitlements e;
    auto create = reinterpret_cast<CFTypeRef (*)(CFAllocatorRef)>(dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf"));
    auto copy = reinterpret_cast<CFTypeRef (*)(CFTypeRef, CFStringRef, CFErrorRef *)>(
        dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement"));
    if (!create || !copy) return e;
    CFTypeRef task = create(kCFAllocatorDefault);
    if (!task) return e;
    e.present = true;
    if (CFTypeRef app = copy(task, CFSTR("application-identifier"), nullptr)) {
        id value = (__bridge id)app;
        if ([value isKindOfClass:NSString.class]) e.applicationId = [value UTF8String];
        CFRelease(app);
    }
    if (CFTypeRef groups = copy(task, CFSTR("keychain-access-groups"), nullptr)) {
        id value = (__bridge id)groups;
        if ([value isKindOfClass:NSArray.class])
            for (id g in (NSArray *)value)
                if ([g isKindOfClass:NSString.class]) e.groups.push_back([g UTF8String]);
        CFRelease(groups);
    }
    CFRelease(task);
    return e;
}

namespace {
core::ProbeResult Probe(const std::string &explicitGroup) {
    core::ProbeResult result{errSecParam, {}};
    NSString *account = NSUUID.UUID.UUIDString;
    NSMutableDictionary *add = [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kProbeService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        (__bridge id)kSecValueData: [NSData data],
        (__bridge id)kSecReturnAttributes: @YES,
    } mutableCopy];
    NSString *group = explicitGroup.empty() ? nil : @(explicitGroup.c_str());
    if (group) add[(__bridge id)kSecAttrAccessGroup] = group;
    CFTypeRef attributes = nullptr;
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)add, &attributes);
    if (status != errSecSuccess) { result.status = status; return result; }
    NSDictionary *values = attributes ? (__bridge_transfer NSDictionary *)attributes : nil;
    NSString *assigned = [values[(__bridge id)kSecAttrAccessGroup] isKindOfClass:NSString.class]
        ? values[(__bridge id)kSecAttrAccessGroup] : nil;
    // The native getter will query with this group explicitly: prove that exact query.
    CFTypeRef found = nullptr;
    OSStatus read = assigned ? SecItemCopyMatching((__bridge CFDictionaryRef)@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kProbeService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecAttrAccessGroup: assigned,
        (__bridge id)kSecReturnAttributes: @YES,
    }, &found) : errSecParam;
    NSDictionary *readBack = found ? (__bridge_transfer NSDictionary *)found : nil;
    NSMutableDictionary *remove = [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kProbeService,
        (__bridge id)kSecAttrAccount: account,
    } mutableCopy];
    if (assigned) remove[(__bridge id)kSecAttrAccessGroup] = assigned;
    OSStatus removed = SecItemDelete((__bridge CFDictionaryRef)remove);
    if (read != errSecSuccess || ![readBack[(__bridge id)kSecAttrAccessGroup] isEqual:assigned]) {
        // Only an ADD entitlement error may permit a default fallback upstream.
        result.status = read == errSecMissingEntitlement ? errSecInternalComponent : (read ?: errSecParam);
        return result;
    }
    if (removed != errSecSuccess && removed != errSecItemNotFound) {
        result.status = removed == errSecMissingEntitlement ? errSecInternalComponent : removed;
        return result;
    }
    if (group && ![assigned isEqualToString:group]) return result;
    result.status = errSecSuccess;
    result.group = assigned.UTF8String;
    return result;
}
}  // namespace
}  // namespace ktcv2

extern "C" ktcv2::InstallOutcome KTCV2Install_StaticEngine(void) {
    return ktcv2::InitializeStaticEngine();
}

extern "C" ktcv2::InstallOutcome KTCV2Install_PortableKeychain(void) {
    using namespace ktcv2;
    const core::Entitlements e = ReadEntitlements();
    const bool guest = IsLiveContainerGuest();
    const std::string bundle = NSBundle.mainBundle.bundleIdentifier.UTF8String ?: "";
    const core::GroupChoice choice = guest ? core::ChooseGuestGroup(e, Probe)
                                           : core::ChooseSignedGroup(bundle, e, Probe);
    if (choice.group.empty()) {
        Log({{"ev", "keychain"}, {"ok", false}, {"explicit", choice.explicitGroup}, {"status", choice.status},
             {"guest", guest}, {"reason", "keychain_group"}});
        return {false, "keychain_group"};
    }
    void *original = nullptr;
    KTCV2SetPortableAccessGroup(choice.group.c_str());
    InstallOutcome hooked = HookFunction(gen::kSite_host_keychain_access_group_getter,
                                         reinterpret_cast<void *>(&KTCV2PortableAccessGroup), &original);
    if (hooked.ok) portableGroup = choice.group;  // EX-KEY1: the group recovery moves items into
    // Full audit E-35: success is reported only once the hook is in place.
    Log({{"ev", "keychain"}, {"ok", hooked.ok}, {"explicit", choice.explicitGroup}, {"status", choice.status},
         {"guest", guest}, {"reason", hooked.ok ? nullptr : hooked.reason}});
    return hooked.ok ? InstallOutcome{true, nullptr} : hooked;
}
