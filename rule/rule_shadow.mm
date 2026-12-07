// Rule runtime, shadow mode only (v2/docs/RULE_RUNTIME.md). Built only with KTCV2_RULE_RUNTIME=1.
//
// On a KakaoTalk version no target table knows, find the sites from the fingerprints
// embedded at build time (codegen --rule-fingerprints) and RECORD the result. Nothing is
// hooked, patched or registered here: the identity path (runtime/identity.mm, SPEC C2b)
// still turns the tweak off for that version exactly as in the default build.
//
// - Runs once per main-image UUID, on a background queue a few seconds after launch.
// - Result: Library/Caches/KTCV2Rule/result-<UUID>.json and one log line (counts only, C7).
// - Crash guard: a marker file exists while the search runs. If a launch finds the marker,
//   the previous search did not finish (crash or kill): this UUID is skipped from then on.
// - A binary that is encrypted on disk (App Store install): its encryption range is read from
//   the image dyld loaded (same UUID, inside that image's __TEXT); the rest from the file.
#import "KTCV2Runtime.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <sstream>
#include <sys/resource.h>
#include <time.h>
#include "../rule/rule_core.hpp"
#include "KTCV2RuleFingerprints.h"
#include "rule_apply.hpp"

namespace ktcv2 {
namespace {
#ifndef KTCV2_RULE_QOS
#define KTCV2_RULE_QOS QOS_CLASS_UTILITY   // measurement builds may pass another class (14단계)
#endif
#ifdef KTCV2_RULE_FORCE_MEMORY
constexpr bool kForceMemory = true;
#else
constexpr bool kForceMemory = false;
#endif

double Ms(uint64_t start) {
    static mach_timebase_info_data_t base;
    if (base.denom == 0) mach_timebase_info(&base);
    return double(mach_absolute_time() - start) * base.numer / base.denom / 1e6;
}

double ThreadCpuMs() { return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) / 1e6; }
struct Faults { long major = 0, minor = 0; };
Faults ReadFaults() { rusage u{}; getrusage(RUSAGE_SELF, &u); return {u.ru_majflt, u.ru_minflt}; }

struct Footprint { uint64_t now = 0, peak = 0; };
Footprint ReadFootprint() {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    Footprint f;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) == KERN_SUCCESS) {
        f.now = info.phys_footprint;
        if (count >= TASK_VM_INFO_REV2_COUNT) f.peak = info.ledger_phys_footprint_peak;
    }
    return f;
}

// dyld index of the main executable. Not always 0: on a jailbreak, injected images can
// come first (12/04 N: image 0 was not KakaoTalk).
int MainImageIndex() {
    NSString *want = [NSBundle.mainBundle.executablePath stringByResolvingSymlinksInPath];
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        if (name && want && [[[NSString stringWithUTF8String:name] stringByResolvingSymlinksInPath] isEqualToString:want])
            return int(i);
    }
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        const char *suffix = "/KakaoTalk.app/KakaoTalk";
        size_t n = name ? strlen(name) : 0, m = strlen(suffix);
        if (n >= m && !strcmp(name + n - m, suffix)) return int(i);
    }
    return -1;
}

NSString *MainUUID() {
    const int index = MainImageIndex();
    if (index < 0) return nil;
    const mach_header_64 *h = reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(uint32_t(index)));
    if (!h || h->magic != MH_MAGIC_64) return nil;
    const uint8_t *p = reinterpret_cast<const uint8_t *>(h + 1);
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        const load_command *lc = reinterpret_cast<const load_command *>(p);
        if (lc->cmd == LC_UUID) {
            const uint8_t *u = reinterpret_cast<const uuid_command *>(lc)->uuid;
            NSMutableString *s = [NSMutableString string];
            for (int k = 0; k < 16; ++k) [s appendFormat:@"%02X", u[k]];
            return s;
        }
        p += lc->cmdsize;
    }
    return nil;
}

// slide of the loaded image at this bundle-relative path (the main executable is image 0)
// dyld index of the loaded image at this bundle-relative path (main: MainImageIndex), or -1
int LoadedIndex(const std::string &rel, bool isMain) {
    if (isMain) return MainImageIndex();
    const std::string suffix = "/" + rel;
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        size_t n = name ? strlen(name) : 0;
        if (n >= suffix.size() && !strcmp(name + n - suffix.size(), suffix.c_str())) return int(i);
    }
    return -1;
}

// vmsize of __TEXT in a loaded mach header (the only range of that image the memory path reads)
uint64_t LoadedTextVmsize(const mach_header_64 *h) {
    if (!h || h->magic != MH_MAGIC_64) return 0;
    const uint8_t *p = reinterpret_cast<const uint8_t *>(h + 1);
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        const load_command *lc = reinterpret_cast<const load_command *>(p);
        if (lc->cmd == LC_SEGMENT_64 && !strncmp(reinterpret_cast<const segment_command_64 *>(lc)->segname, "__TEXT", 16))
            return reinterpret_cast<const segment_command_64 *>(lc)->vmsize;
        p += lc->cmdsize;
    }
    return 0;
}

// The extra records of the embedded fingerprint file (fpfile.py): I image paths,
// F site features, G feature groups.
struct Extra {
    std::map<std::string, std::string> paths;
    std::map<size_t, std::vector<std::string>> features;
    std::map<std::string, int> groups;
};
Extra ReadExtra(const char *text) {
    Extra e;
    std::istringstream in(text);
    std::string line;
    while (std::getline(in, line)) {
        auto f = ktcv2rule::Split(line);
        if (f.size() >= 4 && f[0] == "I") e.paths[f[2]] = f[3];
        else if (f.size() >= 3 && f[0] == "F") {
            std::istringstream l(f[2]); std::string x;
            while (std::getline(l, x, ',')) e.features[std::stoul(f[1])].push_back(x);
        } else if (f.size() >= 3 && f[0] == "G") e.groups[f[1]] = std::stoi(f[2]);
    }
    return e;
}

// version a.b.c -> comparable number (unknown parts 0)
uint64_t VersionKey(const char *v) {
    uint64_t k = 0; int parts = 0;
    for (const char *p = v; *p && parts < 4;) {
        k = k * 10000 + strtoull(p, const_cast<char **>(&p), 10);
        ++parts;
        if (*p == '.') ++p; else break;
    }
    while (parts++ < 4) k *= 10000;
    return k;
}

}  // namespace

// FNV-1a 64 of an embedded fingerprint text: ties a result to the tweak build that made it
NSString *FingerprintHash(size_t index) {
    uint64_t h = 0xCBF29CE484222325ULL;
    for (const char *p = gen_rule::kRuleFingerprints[index].text; *p; ++p) h = (h ^ uint8_t(*p)) * 0x100000001B3ULL;
    return [NSString stringWithFormat:@"%016llx", (unsigned long long)h];
}

namespace {
void WriteJSON(NSString *path, NSDictionary *doc) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    [data writeToFile:path atomically:YES];
}

void Search(NSString *dir, NSString *uuid, NSString *version, NSString *build, size_t fpIndex) {
    NSString *marker = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"running-%@", uuid]];
    NSString *resultPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"result-%@.json", uuid]];
    [[NSData data] writeToFile:marker atomically:YES];
    const auto &fps = gen_rule::kRuleFingerprints[fpIndex];
    const uint64_t start = mach_absolute_time();
    const Footprint before = ReadFootprint();
    const double cpu0 = ThreadCpuMs();
    const Faults faults0 = ReadFaults();
    ktcv2rule::gProf = {};
    double parseMs = 0, findMs = 0;
    NSMutableDictionary *doc = [@{@"app_version": version, @"app_build": build, @"uuid": uuid,
                                  @"fingerprints_from": @(fps.version), @"fingerprints_hash": FingerprintHash(fpIndex),
                                  @"mode": @"shadow (nothing hooked)"} mutableCopy];
    NSString *reason = nil;
    try {
        std::istringstream in(fps.text);
        std::vector<std::string> imageNames;
        std::vector<ktcv2rule::Site> sites;
        ktcv2rule::ParseFingerprints(in, imageNames, sites);
        const Extra extra = ReadExtra(fps.text);
        parseMs = Ms(start);
        std::map<int, ktcv2rule::Image *> images;
        std::map<int, intptr_t> slides;
        NSBundle *bundle = NSBundle.mainBundle;
        NSMutableDictionary *imageState = [NSMutableDictionary dictionary];
        for (size_t i = 0; i < imageNames.size(); ++i) {
            auto rel = extra.paths.find(imageNames[i]);
            if (rel == extra.paths.end()) continue;
            const bool isMain = imageNames[i] == "main";
            NSString *path = isMain ? bundle.executablePath : [bundle.bundlePath stringByAppendingPathComponent:@(rel->second.c_str())];
            const int index = LoadedIndex(rel->second, isMain);
            if (index < 0) { imageState[@(imageNames[i].c_str())] = @"not loaded"; continue; }
            const intptr_t slide = _dyld_get_image_vmaddr_slide(uint32_t(index));
            const auto *loaded = reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(uint32_t(index)));
            auto *img = new ktcv2rule::Image(path.fileSystemRepresentation);
            NSString *state = @"read from disk";
            // App Store install: the FairPlay range is read from the decrypted image in memory
            // (rule_core View overlay). KTCV2_RULE_FORCE_MEMORY (device test on a decrypted
            // install): all of __TEXT after the load commands from memory.
            if (img->encrypted || kForceMemory) {
                std::string why;
                if (!img->OverlayFromMemory(reinterpret_cast<const uint8_t *>(loaded), LoadedTextVmsize(loaded), kForceMemory, why)) {
                    imageState[@(imageNames[i].c_str())] = [NSString stringWithFormat:@"memory path refused: %s", why.c_str()];
                    delete img; continue;
                }
                state = kForceMemory ? @"__TEXT from memory (forced)" : @"encryption range from memory";
            }
            img->Prepare(ktcv2rule::WantedSizes(sites, int(i)), ktcv2rule::WantHeads(sites, int(i)));
            images[int(i)] = img;
            slides[int(i)] = slide;
            imageState[@(imageNames[i].c_str())] = state;
        }
        doc[@"images"] = imageState;
        // ObjC runtime lookup: instance method, else class method, with the same type encoding;
        // the IMP must lie in that image (then vm = IMP - slide). Realizes the class, no +initialize.
        std::map<std::string, int> objcWhy;           // why a runtime lookup gave no address (counts)
        std::map<std::string, std::string> objcExample;
        auto note = [&](const char *why, const std::vector<std::string> &key, const std::string &extra) {
            objcWhy[why] += 1;
            if (!objcExample.count(why)) objcExample[why] = key[0] + " " + key[1] + " want=" + key[2] + extra;
            return false;
        };
        ktcv2rule::ObjcLookup lookup = [&](int image, const std::vector<std::string> &key, uint64_t &vm) -> bool {
            if (!slides.count(image) || key.size() != 3) return false;
            Class cls = objc_getClass(key[0].c_str());
            if (!cls) return note("no class", key, "");
            SEL sel = sel_registerName(key[1].c_str());
            Method found = nullptr; int hits = 0; std::string seen;
            for (Method m : {class_getInstanceMethod(cls, sel), class_getClassMethod(cls, sel)}) {
                if (!m) continue;
                const char *types = method_getTypeEncoding(m);
                seen += std::string(" have=") + (types ? types : "(null)");
                if (types && key[2] == types) { found = m; ++hits; }
            }
            if (hits == 0) return note(seen.empty() ? "no method" : "types differ", key, seen);
            if (hits != 1) return note("instance and class method", key, "");
            uint64_t imp = uint64_t(reinterpret_cast<uintptr_t>(method_getImplementation(found)));
            uint64_t candidate = imp - uint64_t(slides[image]);
            uint32_t size = 0;
            if (!images[image]->FuncSize(candidate, size)) {   // not a function start of that image
                Dl_info info{};
                const char *owner = dladdr(reinterpret_cast<void *>(imp), &info) && info.dli_fname ? strrchr(info.dli_fname, '/') : nullptr;
                char b[96]; snprintf(b, sizeof b, " imp-slide=0x%llx owner=%s", (unsigned long long)candidate, owner ? owner + 1 : "?");
                return note("IMP not a function start of the image", key, b);
            }
            objcWhy["ok"] += 1;
            vm = candidate;
            return true;
        };
        const uint64_t findStart = mach_absolute_time();
        auto results = ktcv2rule::FindAll(sites, images, lookup);
        findMs = Ms(findStart);
        // features: on only when every site of the feature was found (RULE_RUNTIME.md)
        NSMutableDictionary *perSite = [NSMutableDictionary dictionary];
        std::map<std::string, std::pair<int, int>> feat;   // feature -> (found, total)
        size_t foundCount = 0;
        for (size_t i = 0; i < sites.size(); ++i) {
            if (sites[i].id.find('#') != std::string::npos) continue;   // referrer pseudo site of a constant
            bool ok = results[i].first != "-";
            foundCount += ok;
            perSite[@(sites[i].id.c_str())] = @[@(results[i].first.c_str()), @(results[i].second.c_str())];
            auto fs = extra.features.find(i);
            if (fs == extra.features.end()) continue;
            for (const auto &f : fs->second) {
                auto &v = feat[f];
                v.second += 1; v.first += ok;
            }
        }
        NSMutableDictionary *features = [NSMutableDictionary dictionary];
        int groupOn[4] = {0, 0, 0, 0}, groupAll[4] = {0, 0, 0, 0};
        for (const auto &kv : feat) {
            auto gi = extra.groups.find(kv.first);
            int g = gi == extra.groups.end() ? 0 : gi->second;
            bool on = kv.second.first == kv.second.second;
            features[@(kv.first.c_str())] = @{@"group": @(g), @"found": @(kv.second.first), @"sites": @(kv.second.second), @"could_enable": @(on)};
            if (g >= 1 && g <= 3) { groupAll[g]++; groupOn[g] += on; }
        }
        doc[@"sites"] = perSite;
        NSMutableDictionary *ow = [NSMutableDictionary dictionary];
        for (const auto &kv : objcWhy)
            ow[@(kv.first.c_str())] = @{@"count": @(kv.second), @"example": objcExample.count(kv.first) ? @(objcExample[kv.first].c_str()) : @""};
        doc[@"objc_lookup"] = ow;
        doc[@"features"] = features;
        doc[@"found"] = @(foundCount);
        size_t real = 0;
        for (auto &st : sites) real += st.id.find('#') == std::string::npos;
        doc[@"total"] = @(real);
        doc[@"group_could_enable"] = @{@"1_screen": [NSString stringWithFormat:@"%d/%d", groupOn[1], groupAll[1]],
                                       @"2_db_server": [NSString stringWithFormat:@"%d/%d", groupOn[2], groupAll[2]],
                                       @"3_objc_name": [NSString stringWithFormat:@"%d/%d", groupOn[3], groupAll[3]]};
        for (auto &kv : images) delete kv.second;
    } catch (const std::exception &e) {
        reason = [NSString stringWithFormat:@"exception: %s", e.what()];
    }
    const double ms = Ms(start);
    const Footprint after = ReadFootprint();
    doc[@"ms"] = @(ms);
    // where the time goes (14단계): thread CPU vs wall, page faults, phases of rule_core
    const Faults faults1 = ReadFaults();
    const auto &pf = ktcv2rule::gProf;
    doc[@"timing"] = @{@"cpu_ms": @(ThreadCpuMs() - cpu0), @"major_faults": @(faults1.major - faults0.major),
                       @"minor_faults": @(faults1.minor - faults0.minor), @"parse_ms": @(parseMs), @"find_ms": @(findMs),
                       @"open_ms": @(pf.open), @"prepare_ms": @(pf.prepare), @"text_ms": @(pf.text), @"head_ms": @(pf.head), @"shape_ms": @(pf.shape),
                       @"kn1_ms": @(pf.kn1), @"stub_ms": @(pf.stub), @"const_ms": @(pf.constant), @"swift_ms": @(pf.swift)};
    doc[@"footprint_before_mb"] = @(before.now / 1048576.0);
    doc[@"footprint_after_mb"] = @(after.now / 1048576.0);
    doc[@"footprint_peak_mb"] = @(after.peak / 1048576.0);
    if (reason) doc[@"error"] = reason;
    WriteJSON(resultPath, doc);
    [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
    Log({{"ev", "rule_shadow"}, {"ok", reason == nil}, {"count", (unsigned)[doc[@"found"] unsignedIntValue]},
         {"ms", ms}, {"profile", fps.version}, {"reason", reason ? "exception" : "recorded"}});
    os_log(OS_LOG_DEFAULT, "[KTC-rule] shadow found=%u total=%u ms=%.0f footprint_peak_mb=%.0f screen=%{public}@ db_server=%{public}@ objc_name=%{public}@",
           [doc[@"found"] unsignedIntValue], [doc[@"total"] unsignedIntValue], ms, after.peak / 1048576.0,
           doc[@"group_could_enable"][@"1_screen"], doc[@"group_could_enable"][@"2_db_server"], doc[@"group_could_enable"][@"3_objc_name"]);
}

}  // namespace
}  // namespace ktcv2

__attribute__((constructor)) static void KTCV2RuleShadowStart(void) {
    @autoreleasepool {
        using namespace ktcv2;
        NSBundle *bundle = NSBundle.mainBundle;
        if (![[bundle objectForInfoDictionaryKey:@"CFBundleExecutable"] isEqualToString:@"KakaoTalk"]) return;
        NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        if (![version isKindOfClass:NSString.class] || ![build isKindOfClass:NSString.class]) return;
        for (const auto &t : gen::kTargets)   // a known version: the tables decide, the rule never runs
            if (!strcmp(t.version, version.UTF8String) && !strcmp(t.build, build.UTF8String)) return;
        if (gen_rule::kRuleFingerprintCount == 0) return;
        if (rule::Mode() == 0) return;   // SPEC C2c mode 0: no search at all
        // fingerprints of the closest known version
        size_t best = 0;
        const uint64_t want = VersionKey(version.UTF8String);
        for (size_t i = 1; i < gen_rule::kRuleFingerprintCount; ++i) {
            uint64_t a = VersionKey(gen_rule::kRuleFingerprints[i].version), b = VersionKey(gen_rule::kRuleFingerprints[best].version);
            uint64_t da = a > want ? a - want : want - a, db = b > want ? b - want : want - b;
            if (da < db) best = i;
        }
        NSString *uuid = MainUUID() ?: @"unknown";
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                            stringByAppendingPathComponent:@"KTCV2Rule"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *resultPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"result-%@.json", uuid]];
        NSString *marker = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"running-%@", uuid]];
        NSString *fpHash = FingerprintHash(best);
        if ([[NSFileManager defaultManager] fileExistsAtPath:resultPath]) {
            NSData *old = [NSData dataWithContentsOfFile:resultPath];
            NSDictionary *prev = old ? [NSJSONSerialization JSONObjectWithData:old options:0 error:nil] : nil;
            if ([prev isKindOfClass:NSDictionary.class] && [prev[@"fingerprints_hash"] isEqual:fpHash]) {
                Log({{"ev", "rule_shadow"}, {"ok", true}, {"reason", "cached"}});
                return;
            }
            // made by another tweak build (other fingerprints): never reused, search again (review R1 H1)
            [[NSFileManager defaultManager] removeItemAtPath:resultPath error:nil];
            [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
            Log({{"ev", "rule_shadow"}, {"ok", true}, {"reason", "stale_result"}});
        }
        if ([[NSFileManager defaultManager] fileExistsAtPath:marker]) {   // last search never finished
            WriteJSON(resultPath, @{@"uuid": uuid, @"fingerprints_hash": fpHash, @"skipped": @"previous search did not finish (crash or kill)"});
            Log({{"ev", "rule_shadow"}, {"ok", false}, {"reason", "previous_unfinished"}});
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(3 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(KTCV2_RULE_QOS, 0), ^{
            @autoreleasepool { Search(dir, uuid, version, build, best); }
        });
    }
}
