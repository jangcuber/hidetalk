// Rule runtime, apply stage (SPEC C2c). Built only with KTCV2_RULE_RUNTIME=1.
//
// Three modes, NSUserDefaults key KTCV2RuleRuntimeMode: 0 off, 1 record only (shadow,
// the default: kDefaultMode), 2 screen features on. Mode 2 acts only when all of these hold:
//   - DEB host (IPA/LC keep record only: their keychain static site, EX-INS2);
//   - the app version/build matches no target table (identity reason version|build);
//   - a shadow result for this main-image UUID exists (written by rule/rule_shadow.mm on an
//     earlier launch) and names a fingerprint version this build has a table for;
//   - the crash guard has not tripped for this UUID.
// It then builds a run-time copy of that version's tables with the addresses the rule found
// (images get the loaded UUIDs; each found site's SHA-256 is read from memory; a site the rule
// did not find gets an unmatchable hash) and identity passes. The install graph then lets only
// the nodes in kScreenNodes run, and only when every site of the node was found
// (NodeAllowed). Every other node is Off with reason rule_not_allowed. Features that write the
// DB or send to the server are not in kScreenNodes, so no mode can turn them on by rule.
// Crash guard: a marker exists from the start of an applying launch until it has run 30 s;
// two applying launches in a row that never got there drop the mode to 1 and say so once.
#import "KTCV2Runtime.h"
#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <atomic>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <vector>
#include "rule_apply.hpp"
#include "KTCV2RuleFingerprints.h"

namespace ktcv2::rule {
namespace {

constexpr int kDefaultMode = 1;            // record only until the first-release decision says otherwise
NSString *const kModeKey = @"KTCV2RuleRuntimeMode";
constexpr int kMaxUnstableLaunches = 2;
constexpr double kStableSeconds = 30.0;

// Screen-only features (group 1, docs/RULE_RUNTIME.md) and the UI services they need.
// Not here on purpose: DB/server features (F12-F15, F17-F21, F23-F25, F30, F34-F36), the DB
// and render services (svc.sql_text, svc.sql_query, svc.unread_count, svc.room_render,
// svc.feed_cell), the IPA keychain services, and F22 (calls native Swift functions through
// ABI bridges; a moved callee would not be caught by an address check).
const char *const kScreenNodes[] = {
    "svc.settings_entry", "svc.settings_shake", "svc.main_tabbar", "svc.tabbar_touch", "svc.snapshot",
    "svc.more_chips",
    "F01", "F02", "F03", "F04", "F05", "F06", "F07", "F08", "F09", "F10", "F11", "F16", "F26", "F27", "F28",
    "F29", "F31", "F32", "F33",
};

struct State {
    bool active = false;
    TargetTables tables{};
    std::vector<Image> images;
    std::vector<Site> sites;
    std::vector<InstructionPatch> patches;
    std::vector<std::string> hashes;
    std::vector<bool> found;
    NSString *version = nil, *uuid = nil, *from = nil;
    unsigned allowedNodes = 0;
};
State &S() {
    static State *s = new State();
    return *s;
}

NSString *Dir() {
    return [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"KTCV2Rule"];
}

bool ScreenNode(const char *id) {
    for (const char *n : kScreenNodes)
        if (!std::strcmp(n, id)) return true;
    return false;
}

// dyld index of the loaded image: main by the bundle's executable path, others by suffix.
int LoadedIndex(const char *rel, bool main) {
    if (main) {
        NSString *want = [NSBundle.mainBundle.executablePath stringByResolvingSymlinksInPath];
        for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
            const char *name = _dyld_get_image_name(i);
            if (name && [[[NSString stringWithUTF8String:name] stringByResolvingSymlinksInPath] isEqualToString:want]) return int(i);
        }
        return -1;
    }
    const std::string suffix = std::string("/") + rel;
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        size_t n = name ? std::strlen(name) : 0;
        if (n >= suffix.size() && !std::strcmp(name + n - suffix.size(), suffix.c_str())) return int(i);
    }
    return -1;
}

bool LoadedUUID(const mach_header_64 *h, uint8_t out[16]) {
    if (!h || h->magic != MH_MAGIC_64) return false;
    const auto *p = reinterpret_cast<const uint8_t *>(h + 1);
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        const auto *lc = reinterpret_cast<const load_command *>(p);
        if (lc->cmd == LC_UUID) { std::memcpy(out, reinterpret_cast<const uuid_command *>(lc)->uuid, 16); return true; }
        p += lc->cmdsize;
    }
    return false;
}

// [address, address+length) lies in one readable segment of loaded image `index` (review R1 M1)
bool ReadableInLoaded(int index, uintptr_t address, size_t length) {
    if (index < 0 || address + length < address) return false;
    const auto *h = reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(uint32_t(index)));
    if (!h || h->magic != MH_MAGIC_64) return false;
    const intptr_t slide = _dyld_get_image_vmaddr_slide(uint32_t(index));
    const auto *p = reinterpret_cast<const uint8_t *>(h + 1);
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        const auto *lc = reinterpret_cast<const load_command *>(p);
        if (lc->cmd == LC_SEGMENT_64) {
            const auto *seg = reinterpret_cast<const segment_command_64 *>(lc);
            const uintptr_t lo = uintptr_t(seg->vmaddr + slide);
            if (seg->vmsize && (seg->initprot & VM_PROT_READ) && std::strncmp(seg->segname, "__PAGEZERO", 16) &&
                lo <= address && address + length <= lo + seg->vmsize)
                return true;
        }
        p += lc->cmdsize;
    }
    return false;
}

NSString *Hex(const uint8_t *u, size_t n) {
    NSMutableString *s = [NSMutableString string];
    for (size_t i = 0; i < n; ++i) [s appendFormat:@"%02X", u[i]];
    return s;
}

std::string Sha256Hex(const void *p, size_t n) {
    unsigned char d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(p, static_cast<CC_LONG>(n), d);
    static const char hex[] = "0123456789abcdef";
    std::string out;
    for (unsigned char c : d) { out.push_back(hex[c >> 4]); out.push_back(hex[c & 15]); }
    return out;
}

void Notice(NSString *text) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindow *window = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows)
                if (w.isKeyWindow) window = w;
        }
        UIViewController *top = window.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        if (!top) return;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"hidetalk" message:text
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:a animated:YES completion:nil];
    });
}

// Crash guard. Returns false (and drops the mode to record only) after kMaxUnstableLaunches
// applying launches in a row that ended within kStableSeconds.
bool CrashGuardAllows(NSString *uuid) {
    NSString *path = [Dir() stringByAppendingPathComponent:[NSString stringWithFormat:@"apply-%@.json", uuid]];
    NSMutableDictionary *st = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy] ?: [NSMutableDictionary dictionary];
    int unstable = [st[@"unstable"] intValue];
    if ([st[@"running"] boolValue]) unstable += 1;   // the last applying launch never reached kStableSeconds
    if (unstable >= kMaxUnstableLaunches) {
        [NSUserDefaults.standardUserDefaults setInteger:1 forKey:kModeKey];
        st[@"running"] = @NO; st[@"unstable"] = @0; st[@"dropped"] = @YES;
        [st writeToFile:path atomically:YES];
        Log({{"ev", "rule_apply"}, {"ok", false}, {"reason", "crash_guard"}});
        Notice(@"확인되지 않은 카카오톡 버전에서 규칙으로 켠 화면 기능이 실행 직후 연달아 멈춰서, 규칙 적용을 끄고 기록만 하도록 바꿨습니다. "
               @"트윅 기능은 꺼져 있습니다. 트윅 업데이트를 기다려 주세요.");
        return false;
    }
    st[@"unstable"] = @(unstable);
    st[@"running"] = @YES;
    [[NSFileManager defaultManager] createDirectoryAtPath:Dir() withIntermediateDirectories:YES attributes:nil error:nil];
    [st writeToFile:path atomically:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(kStableSeconds * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *ok = @{@"running": @NO, @"unstable": @0};
        [ok writeToFile:path atomically:YES];
    });
    return true;
}
}  // namespace

// Device tests: Documents/KTCv2Lab/rule-prefs.json {"KTCV2RuleRuntimeMode": 0-2,
// "KTCV2RuleTestCrash": bool} is copied into the defaults once, then renamed *.applied.json.
void ApplyTestPrefs() {
#if !KTCV2_LAB
    return;   // lab builds only (review R1 M2): a file must not be able to switch a release build to mode 2
#endif
    static bool done = false;
    if (done) return;
    done = true;
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/KTCv2Lab"];
    NSString *path = [dir stringByAppendingPathComponent:@"rule-prefs.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([json isKindOfClass:NSDictionary.class]) {
        id m = json[kModeKey], c = json[@"KTCV2RuleTestCrash"];
        if ([m isKindOfClass:NSNumber.class]) [d setInteger:[m integerValue] forKey:kModeKey];
        if ([c isKindOfClass:NSNumber.class]) [d setBool:[c boolValue] forKey:@"KTCV2RuleTestCrash"];
        if ([json[@"KTCV2UnsupportedNoticeReset"] boolValue]) [d removeObjectForKey:@"KTCV2UnsupportedNotice"];   // show the C2b notice again
    }
    NSString *applied = [dir stringByAppendingPathComponent:@"rule-prefs.applied.json"];
    [NSFileManager.defaultManager removeItemAtPath:applied error:nil];
    [NSFileManager.defaultManager moveItemAtPath:path toPath:applied error:nil];
    Log({{"ev", "rule_prefs"}, {"ok", true}});
}

int Mode() {
    ApplyTestPrefs();
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![d objectForKey:kModeKey]) return kDefaultMode;
    const NSInteger m = [d integerForKey:kModeKey];
    return m >= 0 && m <= 2 ? int(m) : kDefaultMode;
}

bool Active() { return S().active; }

bool NodeAllowed(size_t node) {
    State &s = S();
    if (!s.active) return true;
    const Node &n = gen::kNodes[node];
    if (!ScreenNode(n.id)) return false;
    for (uint8_t i = 0; i < n.siteCount; ++i)
        if (n.sites[i] >= s.found.size() || !s.found[n.sites[i]]) return false;
    return true;
}

void NodeDecided(bool allowed) {
    if (allowed) S().allowedNodes += 1;
}

bool TryApply(const char *identityReason) {
    State &s = S();
    if (CurrentHost() != Host::Deb) return false;            // IPA/LC: record only (EX-INS2)
    if (Mode() != 2) return false;
    if (!identityReason || (std::strcmp(identityReason, "version") && std::strcmp(identityReason, "build"))) return false;
    const int mainIndex = LoadedIndex(nullptr, true);
    if (mainIndex < 0) return false;
    uint8_t mainUUID[16];
    if (!LoadedUUID(reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(uint32_t(mainIndex))), mainUUID)) return false;
    NSString *uuid = Hex(mainUUID, 16);
    NSString *resultPath = [Dir() stringByAppendingPathComponent:[NSString stringWithFormat:@"result-%@.json", uuid]];
    NSData *data = [NSData dataWithContentsOfFile:resultPath];
    NSDictionary *doc = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![doc isKindOfClass:NSDictionary.class] || ![doc[@"uuid"] isEqual:uuid] || ![doc[@"sites"] isKindOfClass:NSDictionary.class] ||
        doc[@"error"] || doc[@"skipped"]) {
        Log({{"ev", "rule_apply"}, {"ok", false}, {"reason", "no_result_yet"}});
        return false;
    }
    NSString *from = doc[@"fingerprints_from"];
    size_t base = gen::kTargetCount;
    for (size_t i = 0; i < gen::kTargetCount; ++i)
        if ([from isKindOfClass:NSString.class] && !std::strcmp(gen::kTargets[i].version, from.UTF8String)) base = i;
    if (base == gen::kTargetCount) {
        Log({{"ev", "rule_apply"}, {"ok", false}, {"reason", "fingerprint_version"}});
        return false;
    }
    // the result must come from this build's own fingerprints (review R1 H1): a result an older
    // tweak build wrote could pair its addresses with this build's site definitions
    size_t fpIndex = gen_rule::kRuleFingerprintCount;
    for (size_t i = 0; i < gen_rule::kRuleFingerprintCount; ++i)
        if (!std::strcmp(gen_rule::kRuleFingerprints[i].version, from.UTF8String)) fpIndex = i;
    if (fpIndex == gen_rule::kRuleFingerprintCount || ![doc[@"fingerprints_hash"] isEqual:FingerprintHash(fpIndex)]) {
        Log({{"ev", "rule_apply"}, {"ok", false}, {"reason", "other_build_result"}});
        return false;
    }
    if (!CrashGuardAllows(uuid)) return false;
    const TargetTables &t = gen::kTargets[base];
    // images: the loaded UUIDs, so identity's main-image check and ImageSlide accept them
    s.images.assign(t.images.begin(), t.images.end());
    std::vector<intptr_t> slides(s.images.size(), 0);
    std::vector<bool> loaded(s.images.size(), false);
    std::vector<int> loadedIndex(s.images.size(), -1);
    for (size_t i = 0; i < s.images.size(); ++i) {
        const int idx = LoadedIndex(s.images[i].path, i == gen::kImage_main);
        uint8_t u[16];
        if (idx >= 0 && LoadedUUID(reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(uint32_t(idx))), u)) {
            std::memcpy(s.images[i].uuid, u, 16);
            slides[i] = _dyld_get_image_vmaddr_slide(uint32_t(idx));
            loaded[i] = true;
            loadedIndex[i] = idx;
        } else {
            std::memset(s.images[i].uuid, 0xFF, 16);   // never matches
        }
    }
    // sites: found address and the SHA-256 of what is there now (no hook is installed yet)
    NSDictionary *found = doc[@"sites"];
    s.sites.assign(t.sites.begin(), t.sites.end());
    s.hashes.assign(s.sites.size(), std::string());
    s.found.assign(s.sites.size(), false);
    unsigned foundCount = 0;
    for (size_t i = 0; i < s.sites.size(); ++i) {
        Site &site = s.sites[i];
        NSArray *r = found[@(site.id)];
        const char *vm = [r isKindOfClass:NSArray.class] && r.count >= 1 && [r[0] isKindOfClass:NSString.class] ? [r[0] UTF8String] : "-";
        const uint64_t addr = std::strcmp(vm, "-") ? strtoull(vm, nullptr, 16) : 0;
        if (addr && site.image < loaded.size() && loaded[site.image] && site.length &&
            ReadableInLoaded(loadedIndex[site.image], uintptr_t(addr) + slides[site.image], site.length)) {
            site.vm = addr;
            s.hashes[i] = Sha256Hex(reinterpret_cast<const void *>(uintptr_t(addr) + slides[site.image]), site.length);
            s.found[i] = true;
            foundCount += 1;
        } else {
            s.hashes[i] = "rule-not-found";   // never equals a SHA-256: VerifySite fails
        }
    }
    for (size_t i = 0; i < s.sites.size(); ++i) s.sites[i].sha256 = s.hashes[i].c_str();
    // instruction patches move with their site (DEB writes them with MSHookMemory after an
    // original-bytes check, which still guards the relocated entry)
    s.patches.assign(t.instructionPatches.begin(), t.instructionPatches.end());
    for (auto &p : s.patches)
        if (p.site < s.sites.size() && s.found[p.site]) p.entry = s.sites[p.site].vm + (p.entry - t.sites[p.site].vm);
    s.tables = t;
    s.tables.images = {s.images.data(), s.images.size()};
    s.tables.sites = {s.sites.data(), s.sites.size()};
    s.tables.instructionPatches = {s.patches.data(), s.patches.size()};
    s.version = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] copy];
    s.uuid = uuid;
    s.from = from;
    s.active = true;
    gen::gRuleTarget.store(&s.tables, std::memory_order_release);
    Log({{"ev", "rule_apply"}, {"ok", true}, {"count", foundCount}, {"profile", t.version}, {"reason", "applied"}});
    return true;
}

void AfterInstall() {
    State &s = S();
    if (!s.active) return;
    Log({{"ev", "rule_apply"}, {"ok", true}, {"nodes", s.allowedNodes}, {"reason", "installed"}});
    // Device test of the crash guard only: KTCV2RuleTestCrash=1 makes every applying launch
    // abort 3 s in; after two such launches the guard drops the mode to record only.
    if (KTCV2_LAB && [NSUserDefaults.standardUserDefaults boolForKey:@"KTCV2RuleTestCrash"])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ abort(); });
    NSString *key = [NSString stringWithFormat:@"KTCV2RuleNotice-%@", s.uuid];
    if ([NSUserDefaults.standardUserDefaults boolForKey:key]) return;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:key];
    Notice([NSString stringWithFormat:@"규칙 적용 중(확인 안 된 버전): 카카오톡 %@에 맞는 표가 아직 없어, %@ 지문으로 찾은 화면 기능만 켰습니다. "
                                      @"읽음·메시지 같은 기능은 꺼져 있습니다. 이상하면 트윅 설정을 끄고 업데이트를 기다려 주세요.",
                                      s.version ?: @"?", s.from ?: @"?"]);
}

void SetMode(int mode) {
    if (mode < 0 || mode > 2) return;
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:kModeKey];
    Log({{"ev", "rule_mode"}, {"state", mode}});
}

NSString *ModeTitle(int mode) {
    switch (mode) {
        case 0: return @"끔";
        case 1: return @"기록만";
        default: return @"화면 기능 켜기";
    }
}

NSString *Summary() {
    State &s = S();
    const int mainIndex = LoadedIndex(nullptr, true);
    uint8_t u[16];
    if (mainIndex < 0 || !LoadedUUID(reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(uint32_t(mainIndex))), u))
        return @"찾기 결과 없음";
    NSString *path = [Dir() stringByAppendingPathComponent:[NSString stringWithFormat:@"result-%@.json", Hex(u, 16)]];
    NSData *data = [NSData dataWithContentsOfFile:path];
    NSDictionary *doc = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![doc isKindOfClass:NSDictionary.class]) return @"이 카카오톡에서는 아직 찾지 않았습니다(표에 있는 버전이거나 첫 실행).";
    if (doc[@"skipped"]) return @"지난 찾기가 끝나지 않아 이 카카오톡에서는 더 찾지 않습니다.";
    NSMutableArray<NSString *> *off = [NSMutableArray array];
    NSDictionary *features = [doc[@"features"] isKindOfClass:NSDictionary.class] ? doc[@"features"] : @{};
    unsigned screenOn = 0;
    for (NSString *fid in [features.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *f = features[fid];
        if (![f isKindOfClass:NSDictionary.class]) continue;
        const bool screen = [f[@"group"] intValue] == 1 || [f[@"group"] intValue] == 3;
        if (!screen) continue;
        if ([f[@"could_enable"] boolValue] && ScreenNode(fid.UTF8String)) { ++screenOn; continue; }
        NSString *title = nil;   // feature nodes only (C-host/C5 site groups are not settings features)
        for (const auto &n : gen::kNodes)
            if (!n.service && !std::strcmp(n.id, fid.UTF8String) && n.title) title = @(n.title);
        if (title) [off addObject:title];
    }
    NSMutableString *out = [NSMutableString stringWithFormat:@"찾은 곳 %@/%@ (%@ 지문) · 켤 수 있는 화면 기능 %u개",
                            doc[@"found"] ?: @"?", doc[@"total"] ?: @"?", doc[@"fingerprints_from"] ?: @"?", screenOn];
    if (off.count) [out appendFormat:@" · 꺼지는 화면 기능: %@", [off componentsJoinedByString:@", "]];
    if (s.active) [out appendFormat:@" · 지금 규칙으로 켠 항목 %u개", s.allowedNodes];
    return out;
}

}  // namespace ktcv2::rule
