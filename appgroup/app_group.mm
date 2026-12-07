// SPEC EX-INS16 glue (decision: core/app_group.hpp). Plain Foundation method swaps, no
// app knowledge beyond the two Info.plist keys. C10 exception 5: exactly these three
// Foundation methods, each only for the app's own group names, and only when the
// signer's entitlements leave an own name ungranted and one usable group granted.
//   -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
//   -[NSUserDefaults initWithSuiteName:]
//   -[NSBundle objectForInfoDictionaryKey:] for the key APP_GROUPS_IDENTIFIER
// Every other call goes to the original with its own argument.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <unistd.h>
#include <cerrno>
#include <atomic>
#include <cstring>
#include "KTCAppGroup.h"
#include "../core/app_group.hpp"

namespace {
using namespace ktcv2::core::appgroup;

NSString *const kGroupKey = @"APP_GROUPS_IDENTIFIER";
NSString *const kSsoKey = @"APP_GROUPS_SSO";
constexpr const char kTypes[] = "@24@0:8@16";
// NSUserDefaults lives in CoreFoundation (seen on macOS 26; iOS has the same layering).
constexpr const char *kOwners[] = {"/Foundation.framework/Foundation", "/CoreFoundation.framework/CoreFoundation"};

// Written once before any swap and never changed afterwards (read by the hooks on any
// thread). Built on first use (EX-INS13: no namespace-scope dynamic initializer).
struct State {
    Context context;
    std::string target;
};
State &S() {
    static State *state = new State();
    return *state;
}
KTCAppGroupLog gLog = nullptr;
std::atomic<unsigned> gNoted{0};

enum Kind : unsigned { kContainer = 0, kSuite = 1, kInfo = 2 };
const char *const kKindName[] = {"container", "suite", "info"};

void Note(Kind kind, Decision d) {
    const unsigned bit = 1u << (kind * 4 + static_cast<unsigned>(d));
    if (gNoted.fetch_or(bit, std::memory_order_relaxed) & bit) return;
    if (gLog) gLog("app_group_use", d == Decision::Substitute, DecisionName(d), 0, kKindName[kind]);
}

NSString *Map(Kind kind, NSString *requested) {
    if (![requested isKindOfClass:NSString.class]) return requested;
    const char *utf8 = requested.UTF8String;
    if (!utf8) return requested;
    std::string out;
    const Decision d = Resolve(S().context, S().target, utf8, out);
    Note(kind, d);
    return d == Decision::Substitute ? @(out.c_str()) : requested;
}

IMP gContainer = nullptr, gSuite = nullptr, gInfo = nullptr;

id ContainerHook(id self, SEL cmd, NSString *group) {
    return reinterpret_cast<id (*)(id, SEL, NSString *)>(gContainer)(self, cmd, Map(kContainer, group));
}

// An init method consumes self and returns +1: pass both through untouched by ARC.
void *SuiteHook(void *self, SEL cmd, void *suite) {
    NSString *mapped = Map(kSuite, (__bridge NSString *)suite);
    return reinterpret_cast<void *(*)(void *, SEL, void *)>(gSuite)(self, cmd, (__bridge void *)mapped);
}

id InfoHook(id self, SEL cmd, NSString *key) {
    id value = reinterpret_cast<id (*)(id, SEL, NSString *)>(gInfo)(self, cmd, key);
    if ([key isKindOfClass:NSString.class] && [key isEqualToString:kGroupKey] && [value isKindOfClass:NSString.class])
        return Map(kInfo, value);
    return value;
}

bool EndsWith(const char *text, const char *suffix) {
    const size_t a = text ? std::strlen(text) : 0, b = std::strlen(suffix);
    return a >= b && !std::strcmp(text + a - b, suffix);
}

struct Slot {
    const char *cls, *sel;
    IMP replacement;
    IMP *original;
    Method method = nullptr;
};

bool SystemOwner(const char *image) {
    for (const char *suffix : kOwners)
        if (EndsWith(image, suffix)) return true;
    return false;
}

// The method must be the system's own (class, IMP and exact types; no earlier hook).
const char *Check(Slot &s) {
    Class cls = objc_lookUpClass(s.cls);
    if (!cls) return "class_missing";
    const char *owner = class_getImageName(cls);
    if (!SystemOwner(owner)) return "class_image";
    SEL sel = sel_registerName(s.sel);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return "method_missing";
    const char *types = method_getTypeEncoding(m);
    if (!types || std::strcmp(types, kTypes)) return "types";
    Class super = class_getSuperclass(cls);
    if (super && class_getInstanceMethod(super, sel) == m) return "inherited";
    // The IMP may sit in the other layer (iOS 26: NSUserDefaults initWithSuiteName: is not in
    // the class's image, device log imp_image 12/07); it must still be a system image.
    Dl_info info{};
    if (!dladdr(reinterpret_cast<const void *>(method_getImplementation(m)), &info) || !SystemOwner(info.dli_fname))
        return "imp_image";
    s.method = m;
    return nullptr;
}

NSArray<NSString *> *EntitledGroups(bool *answered) {
    *answered = false;
    auto create = reinterpret_cast<CFTypeRef (*)(CFAllocatorRef)>(dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf"));
    auto copy = reinterpret_cast<CFTypeRef (*)(CFTypeRef, CFStringRef, CFErrorRef *)>(
        dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement"));
    if (!create || !copy) return nil;
    CFTypeRef task = create(kCFAllocatorDefault);
    if (!task) return nil;
    *answered = true;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (CFTypeRef value = copy(task, CFSTR("com.apple.security.application-groups"), nullptr)) {
        id groups = (__bridge_transfer id)value;
        if ([groups isKindOfClass:NSArray.class])
            for (id g in (NSArray *)groups)
                if ([g isKindOfClass:NSString.class]) [out addObject:g];
    }
    CFRelease(task);
    return out;
}

NSString *InfoString(NSBundle *bundle, NSString *key) {
    id v = bundle.infoDictionary[key];  // the file's value (read before any swap)
    return [v isKindOfClass:NSString.class] ? v : nil;
}

// The owner marker in the target group: its bundle id (at most 255 bytes). errno-style
// result: 0 read (or ENOENT, value empty), else the open/read error.
constexpr const char kMarker[] = ".ktcv2-app-group-owner";

int ReadMarker(NSString *path, std::string &value) {
    value.clear();
    const int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return errno == ENOENT ? 0 : errno;
    char buffer[256];
    const ssize_t n = read(fd, buffer, sizeof(buffer));
    const int err = n < 0 ? errno : 0;
    close(fd);
    if (err) return err;
    if (n <= 0 || n >= static_cast<ssize_t>(sizeof(buffer))) return EINVAL;
    value.assign(buffer, static_cast<size_t>(n));
    return 0;
}

// Claims the group for `bundle` (exclusive create). 0 when written, EEXIST when another
// process was first, else the error.
int WriteMarker(NSString *path, const std::string &bundle) {
    const int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) return errno;
    const ssize_t n = write(fd, bundle.data(), bundle.size());
    const int err = n == static_cast<ssize_t>(bundle.size()) ? 0 : (n < 0 ? errno : EIO);
    close(fd);
    if (err) unlink(path.fileSystemRepresentation);
    return err;
}

// Owner check of the target group (core CheckOwner): nullptr when this install may use it.
const char *OwnTarget(const std::string &target, const std::string &bundle, bool extension) {
    NSURL *dir = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:@(target.c_str())];
    if (!dir.path.length) return "container";
    NSString *path = [dir.path stringByAppendingPathComponent:@(kMarker)];
    for (int attempt = 0; attempt < 2; ++attempt) {
        std::string marker;
        if (ReadMarker(path, marker)) return "marker_read";
        const Owner o = CheckOwner(extension, marker, bundle);
        if (o == Owner::Mine) return nullptr;
        if (o != Owner::Claim) return OwnerName(o);
        const int err = WriteMarker(path, bundle);
        if (!err) return nullptr;
        if (err != EEXIST) return "marker_write";
    }
    return "marker_race";
}

void Emit(const char *ev, int ok, const char *reason, unsigned count, const char *via) {
    if (gLog) gLog(ev, ok, reason, count, via);
}
}  // namespace

extern "C" int KTCAppGroupInstall(KTCAppGroupLog log) {
    static std::atomic<bool> once{false};
    if (once.exchange(true)) return 0;
    gLog = log;
    @autoreleasepool {
        NSBundle *own = NSBundle.mainBundle;
        NSBundle *app = own;
        NSString *path = own.bundlePath;
        const bool extension = [path.pathExtension isEqualToString:@"appex"];
        if (extension) {
            // <app>.app/PlugIns/<name>.appex
            NSString *appPath = path.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            app = [appPath.pathExtension isEqualToString:@"app"] ? [NSBundle bundleWithPath:appPath] : nil;
            if (!app) { Emit("app_group", 0, "containing_app", 0, "extension"); return 0; }
        }
        bool answered = false;
        NSArray<NSString *> *entitled = EntitledGroups(&answered);
        if (!answered) { Emit("app_group", 0, "entitlements", 0, extension ? "extension" : "app"); return 0; }
        Context c;
        for (NSString *g in entitled) c.entitled.push_back(g.UTF8String ?: "");
        for (NSString *g in @[InfoString(own, kGroupKey) ?: @"", InfoString(app, kGroupKey) ?: @""])
            if (g.length) c.own.push_back(g.UTF8String);
        c.appBundleId = app.bundleIdentifier.UTF8String ?: "";
        if (c.appBundleId.empty()) { Emit("app_group", 0, "bundle_id", 0, extension ? "extension" : "app"); return 0; }
        c.ssoGroup = InfoString(app, kSsoKey).UTF8String ?: "";
        const Target t = ChooseTarget(c);
        const char *via = extension ? "extension" : "app";
        if (t.group.empty()) { Emit("app_group", 0, t.reason, t.usable, via); return 0; }
        bool needed = false;
        std::string ignored;
        for (const std::string &name : c.own) needed |= Resolve(c, t.group, name, ignored) == Decision::Substitute;
        needed |= Resolve(c, t.group, BundleGroup(c), ignored) == Decision::Substitute;
        if (!needed) { Emit("app_group", 0, "all_entitled", t.usable, via); return 0; }
        // A group several apps may hold is used by one KakaoTalk install only (owner marker).
        if (const char *why = OwnTarget(t.group, c.appBundleId, extension)) { Emit("app_group", 0, why, t.usable, via); return 0; }
        S().context = c;
        S().target = t.group;
        Slot slots[] = {
            {"NSFileManager", "containerURLForSecurityApplicationGroupIdentifier:", reinterpret_cast<IMP>(&ContainerHook), &gContainer},
            {"NSUserDefaults", "initWithSuiteName:", reinterpret_cast<IMP>(&SuiteHook), &gSuite},
            {"NSBundle", "objectForInfoDictionaryKey:", reinterpret_cast<IMP>(&InfoHook), &gInfo},
        };
        // All three or none: a half-moved group is the failure this fixes.
        for (Slot &s : slots)
            if (const char *why = Check(s)) { Emit("app_group", 0, why, t.usable, s.sel); return 0; }
        for (Slot &s : slots) {
            IMP current = method_getImplementation(s.method);
            *s.original = current;  // published before the replacement is reachable
            std::atomic_thread_fence(std::memory_order_seq_cst);
            IMP previous = method_setImplementation(s.method, s.replacement);
            if (previous != current) *s.original = previous;
        }
        Emit("app_group", 1, t.reason, t.usable, via);
    }
    return 1;
}
