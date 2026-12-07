// Site verification: every check that makes an address usable (C2, fail-closed).
#import "KTCV2Runtime.h"
#import <CommonCrypto/CommonDigest.h>
#include <cstring>
#include <dlfcn.h>
#include <ptrauth.h>
#include <mach-o/loader.h>
#include <vector>
#include "../core/memory_range.hpp"

namespace ktcv2 {
namespace {
enum : uint8_t { kUnchecked, kGood, kBad };
uint8_t checked[gen::kSiteCount > 0 ? gen::kSiteCount : 1];
const char *reasons[gen::kSiteCount > 0 ? gen::kSiteCount : 1];

uintptr_t Strip(const void *p) {
    return reinterpret_cast<uintptr_t>(ptrauth_strip(p, ptrauth_key_function_pointer));
}

bool HexEquals(const unsigned char *digest, const char *expected) {
    static const char hex[] = "0123456789abcdef";
    if (!expected || std::strlen(expected) != 64) return false;
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i)
        if (expected[2 * i] != hex[digest[i] >> 4] || expected[2 * i + 1] != hex[digest[i] & 15]) return false;
    return true;
}

const char *CheckObjC(const Site &s, uintptr_t address) {
    Class cls = objc_lookUpClass(s.cls);
    if (!cls) return "class_missing";
    Class target = s.meta ? object_getClass(cls) : cls;
    SEL sel = sel_registerName(s.selector);
    Method m = class_getInstanceMethod(target, sel);
    if (!m) return "method_missing";
    const char *types = method_getTypeEncoding(m);
    if (!types || std::strcmp(types, s.types) != 0) return "types";
    if (Strip(reinterpret_cast<const void *>(method_getImplementation(m))) != address) return "imp";
    if (s.ivar && !class_getInstanceVariable(cls, s.ivar)) return "ivar";
    return nullptr;
}

const char *Check(uint16_t index) {
    const Site &s = gen::kSites[index];
    if (!s.sha256 || !*s.sha256 || s.length == 0) return "unavailable";  // m4 D13 placeholder (codegen)
    intptr_t slide = 0;
    if (!ImageSlide(s.image, &slide)) return "image";
    const uintptr_t address = static_cast<uintptr_t>(s.vm) + slide;
    // M4: the whole range lies in one readable segment of this image before any read.
    if (!ImageRangeReadable(s.image, address, s.length)) return "range";
    if (s.kind == SiteKind::ObjCMethod) {
        if (const char *why = CheckObjC(s, address)) return why;
    }
    if (s.symbol) {
        // The export of the image that holds this site, not the first one in the process
        // (Codex round 4 D11: the system libsqlite3 exports the same sqlite3_* names).
        Dl_info info{};
        void *handle = dladdr(reinterpret_cast<const void *>(address), &info) && info.dli_fname
                           ? dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LAZY) : nullptr;
        void *found = handle ? dlsym(handle, s.symbol) : nullptr;
        if (handle) dlclose(handle);  // RTLD_NOLOAD took a reference
        if (!found || Strip(found) != address) return "symbol";
    }
    if (!OriginalDigestMatches(address, s.length, s.sha256)) return "guard_mismatch";
    return nullptr;
}
}  // namespace

bool ImageRangeReadable(uint8_t image, uintptr_t address, size_t length) {
    const mach_header_64 *h = ImageHeader(image);
    intptr_t slide = 0;
    if (!h || !ImageSlide(image, &slide) || h->magic != MH_MAGIC_64) return false;
    std::vector<core::Segment> segments;
    const auto *cursor = reinterpret_cast<const uint8_t *>(h + 1);
    const auto *limit = cursor + h->sizeofcmds;
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        if (cursor + sizeof(load_command) > limit) return false;
        const auto *cmd = reinterpret_cast<const load_command *>(cursor);
        if (cmd->cmdsize < sizeof(load_command) || cursor + cmd->cmdsize > limit) return false;
        if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(segment_command_64)) {
            const auto *seg = reinterpret_cast<const segment_command_64 *>(cmd);
            if (seg->vmsize && std::strncmp(seg->segname, "__PAGEZERO", 16))
                segments.push_back({static_cast<uintptr_t>(seg->vmaddr + slide), seg->vmsize, seg->initprot});
        }
        cursor += cmd->cmdsize;
    }
    return core::RangeInSegments(segments.data(), segments.size(), address, length);
}

bool OriginalDigestMatches(uintptr_t address, size_t length, const char *expected) {
    if (address + length < address) return false;
    std::vector<unsigned char> copy(length);
    std::memcpy(copy.data(), reinterpret_cast<const void *>(address), length);
    if (!StaticPatchedCopy(address, length, copy.data())) return false;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(copy.data(), static_cast<CC_LONG>(length), digest);
    return HexEquals(digest, expected);
}

bool VerifySite(uint16_t site, const char **reason) {
    if (site >= gen::kSiteCount) { if (reason) *reason = "site_unknown"; return false; }
    if (checked[site] == kUnchecked) {
        reasons[site] = Check(site);
        checked[site] = reasons[site] ? kBad : kGood;
        if (reasons[site])
            Log({{"ev", "site"}, {"ok", false}, {"site", gen::kSites[site].id}, {"reason", reasons[site]}});
    }
    if (reason) *reason = reasons[site];
    return checked[site] == kGood;
}

VariantState CheckVariant(const uint16_t *sites, size_t count, const char **reason) {
    if (reason) *reason = nullptr;
    size_t placeholders = 0;
    for (size_t i = 0; i < count; ++i)
        if (sites[i] < gen::kSiteCount && (!gen::kSites[sites[i]].sha256 || !*gen::kSites[sites[i]].sha256 ||
                                           gen::kSites[sites[i]].length == 0))
            ++placeholders;  // the same test as Check's "unavailable" (codegen placeholder)
    if (count && placeholders == count) return VariantState::Absent;
    for (size_t i = 0; i < count; ++i)
        if (!VerifySite(sites[i], reason)) return VariantState::Bad;
    return count ? VariantState::Ready : VariantState::Bad;
}

uintptr_t SiteAddress(uint16_t site) {
    intptr_t slide = 0;
    if (site >= gen::kSiteCount || !ImageSlide(gen::kSites[site].image, &slide)) return 0;
    return static_cast<uintptr_t>(gen::kSites[site].vm) + slide;
}

void *SiteFunction(uint16_t site) {
    if (!VerifySite(site, nullptr) || gen::kSites[site].kind != SiteKind::Function) return nullptr;
    void *raw = reinterpret_cast<void *>(SiteAddress(site));
    return raw ? ptrauth_sign_unauthenticated(raw, ptrauth_key_function_pointer, 0) : nullptr;
}

}  // namespace ktcv2
