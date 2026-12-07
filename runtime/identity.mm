// Exact app identity (C2) and profile image lookup (EX-INS1).
#import "KTCV2Runtime.h"
#include <atomic>
#include <cstring>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include "../core/bundle_identity.hpp"
#include "../core/target_select.hpp"
#if KTCV2_RULE_RUNTIME
#include "../rule/rule_apply.hpp"
#endif

namespace ktcv2 {
namespace {
struct ImageEntry {
    bool looked = false;
    bool found = false;
    intptr_t slide = 0;
    const mach_header_64 *header = nullptr;
};
ImageEntry images[gen::kImageCount];
std::atomic<bool> verified{false};


bool HeaderUUID(const mach_header_64 *h, const uint8_t expected[16]) {
    if (!h || h->magic != MH_MAGIC_64) return false;
    const auto *cursor = reinterpret_cast<const uint8_t *>(h + 1);
    const auto *limit = cursor + h->sizeofcmds;
    bool match = false, seen = false;
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        if (cursor + sizeof(load_command) > limit) return false;
        const auto *cmd = reinterpret_cast<const load_command *>(cursor);
        if (cmd->cmdsize < sizeof(load_command) || cursor + cmd->cmdsize > limit) return false;
        if (cmd->cmd == LC_UUID) {
            if (seen || cmd->cmdsize != sizeof(uuid_command)) return false;
            seen = true;
            match = !std::memcmp(reinterpret_cast<const uuid_command *>(cmd)->uuid, expected, 16);
        }
        cursor += cmd->cmdsize;
    }
    return seen && match;
}

bool BundleMatches(NSString *bundleId) {
    if (!bundleId) return false;
    const Host host = CurrentHost();
    const bool standalone = host == Host::Ipa || host == Host::LiveContainer;  // full audit #1
    return core::bundle::Allowed(std::string(bundleId.UTF8String ?: ""), gen::kBundleBase, standalone);
}

// The main image is never assumed to be dyld image 0 (EX-INS1). LiveContainer
// loads the guest executable as MH_DYLIB; accept that only in a guest process.
bool FindByPath(NSString *path, bool mainImage, ImageEntry &entry) {
    const char *want = path.fileSystemRepresentation;
    const bool guest = IsLiveContainerGuest();
    bool found = false;
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        if (!name || std::strcmp(name, want) != 0) continue;
        const auto *h = reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(i));
        if (!h || h->magic != MH_MAGIC_64) return false;
        if (mainImage && !(h->filetype == MH_EXECUTE || (guest && h->filetype == MH_DYLIB))) continue;
        if (found) return false;  // ambiguous
        entry.header = h;
        entry.slide = _dyld_get_image_vmaddr_slide(i);
        found = true;
    }
    return found;
}

bool LookImage(uint8_t index) {
    ImageEntry &entry = images[index];
    if (entry.looked) return entry.found;
    entry.looked = true;
    const Image &image = gen::kImages[index];
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *path = index == gen::kImage_main ? bundle.executablePath
        : [bundle.bundlePath stringByAppendingPathComponent:@(image.path)];
    entry.found = path && FindByPath(path, index == gen::kImage_main, entry) &&
                  HeaderUUID(entry.header, image.uuid);
    return entry.found;
}
}  // namespace

bool VerifyIdentity(const char **reason) {
    static const char *result = [] () -> const char * {
        NSBundle *bundle = NSBundle.mainBundle;
        if (!BundleMatches(bundle.bundleIdentifier)) return "bundle";
        if (![[bundle objectForInfoDictionaryKey:@"CFBundleExecutable"] isEqualToString:@"KakaoTalk"]) return "executable";
        // SPEC C2b (multi-version DEB): pick the one target with this exact version and
        // build; its main image UUID must then match too. No target, no tables: the
        // whole tweak stays off (C2), whatever the other targets would say.
        NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        if (![version isKindOfClass:NSString.class] || ![build isKindOfClass:NSString.class]) return "version";
        core::target::Candidate candidates[gen::kTargetCount];
        for (size_t i = 0; i < gen::kTargetCount; ++i) candidates[i] = {gen::kTargets[i].version, gen::kTargets[i].build};
        NSData *versionBytes = [version dataUsingEncoding:NSUTF8StringEncoding];
        NSData *buildBytes = [build dataUsingEncoding:NSUTF8StringEncoding];
        if (!versionBytes || !buildBytes) return "version";
        const core::target::Choice choice = core::target::Select(
            std::string(static_cast<const char *>(versionBytes.bytes), versionBytes.length),
            std::string(static_cast<const char *>(buildBytes.bytes), buildBytes.length), candidates, gen::kTargetCount);
#if KTCV2_RULE_RUNTIME
        // SPEC C2c: an unknown version may run on a table the rule built (mode 2, DEB only)
        if (choice.reason && rule::TryApply(choice.reason)) return LookImage(gen::kImage_main) ? nullptr : "main_image";
#endif
        if (choice.reason) return choice.reason;
        gen::gActiveTarget.store(choice.index, std::memory_order_release);
        if (!LookImage(gen::kImage_main)) return "main_image";
        return nullptr;
    }();
    if (reason) *reason = result;
    verified.store(result == nullptr, std::memory_order_release);
    return result == nullptr;
}

bool IdentityVerified() { return verified.load(std::memory_order_acquire); }

bool ImageSlide(uint8_t image, intptr_t *slide) {
    if (image >= gen::kImageCount || !IdentityVerified() || !LookImage(image)) return false;
    if (slide) *slide = images[image].slide;
    return true;
}

const mach_header_64 *ImageHeader(uint8_t image) {
    intptr_t slide = 0;
    return ImageSlide(image, &slide) ? images[image].header : nullptr;
}

}  // namespace ktcv2
