// Hook engine: features ask "attach handler Y at site X"; the engine picks how.
//   objc_method          -> method_setImplementation / class_addMethod (all hosts)
//   function/instruction -> DEB: ElleKit MSHookFunction (EX-INS7)
//                           IPA/LC: register a branch pre-patched at build time
//   instruction          -> DEB: MSHookMemory of the reviewed replacement bytes
//                           IPA/LC: select the pre-built replacement tail of the island
// The static pre-patch layout (islands, dispatcher, resolver cache) is produced
// by the frozen legacy host tool tools/standalone_dispatch.py; see docs/IPA.md.
#import "KTCV2Runtime.h"
#import "KTCV2ObjCSwap.h"
#include <atomic>
#include <cstring>
#include <dlfcn.h>
#include <mach-o/loader.h>
#import <CommonCrypto/CommonDigest.h>

namespace ktcv2 {
namespace {
// SPEC C2b: state arrays sized for the largest target; counts come from the active one.
constexpr size_t kStaticCapacity = gen::kMaxStaticSites;
std::atomic<void *> targets[kStaticCapacity > 0 ? kStaticCapacity : 1];
size_t StaticCount() { return gen::kStaticSites.size(); }
std::atomic<bool> staticReady{false};
constexpr size_t kPatchCapacity = gen::kMaxInstructionPatches;
std::atomic<bool> debPatched[kPatchCapacity > 0 ? kPatchCapacity : 1];  // DEB in-place writes we own
// Round 2 B8: a rollback that could not put the original back leaves the row's memory
// unknown to us; no later request reports success for it (logged, refused).
std::atomic<bool> debUncertain[kPatchCapacity > 0 ? kPatchCapacity : 1];
size_t PatchCount() { return gen::kInstructionPatches.size(); }
using HookMemoryFn = void (*)(void *, const void *, size_t);

int PatchRow(uint16_t site) {
    for (size_t i = 0; i < PatchCount(); ++i)
        if (gen::kInstructionPatches[i].site == site) return static_cast<int>(i);
    return -1;
}

// Copies the original bytes of our own DEB instruction writes into `out`, only
// where memory still holds exactly the replacement we wrote (review M5: bytes
// someone else changed since are hashed as they are, so the check fails closed).
void UndoDebPatches(uintptr_t address, size_t length, unsigned char *out) {
    for (size_t i = 0; i < PatchCount(); ++i) {
        if (!debPatched[i].load(std::memory_order_acquire)) continue;
        const InstructionPatch &p = gen::kInstructionPatches[i];
        intptr_t slide = 0;
        if (!ImageSlide(p.image, &slide)) continue;
        const uintptr_t start = p.entry + slide, end = start + p.length;
        if (address >= end || address + length <= start) continue;
        if (std::memcmp(reinterpret_cast<const void *>(start), p.replacement, p.length)) continue;
        const uintptr_t low = address > start ? address : start;
        const uintptr_t high = address + length < end ? address + length : end;
        std::memcpy(out + (low - address), p.original + (low - start), high - low);
    }
}

bool OwnMethod(Class target, SEL sel, Method m) {
    Class super = class_getSuperclass(target);
    return !super || class_getInstanceMethod(super, sel) != m;
}

// The protected cave/cache sections our builder declares (__ktc_text in __TEXT,
// an 8-byte zero-fill __ktc_data in __DATA). Exact address/size only.
bool ProtectedSections(const mach_header_64 *h, const StaticImage &image) {
    const auto *cursor = reinterpret_cast<const uint8_t *>(h + 1);
    const auto *limit = cursor + h->sizeofcmds;
    bool text = false, data = false;
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        if (cursor + sizeof(load_command) > limit) return false;
        const auto *cmd = reinterpret_cast<const load_command *>(cursor);
        if (cmd->cmdsize < sizeof(load_command) || cursor + cmd->cmdsize > limit) return false;
        if (cmd->cmd == LC_SEGMENT_64) {
            const auto *seg = reinterpret_cast<const segment_command_64 *>(cmd);
            const auto *sect = reinterpret_cast<const section_64 *>(seg + 1);
            if (cmd->cmdsize < sizeof(*seg) + seg->nsects * sizeof(section_64)) return false;
            for (uint32_t j = 0; j < seg->nsects; ++j) {
                if (!std::strncmp(sect[j].sectname, "__ktc_text", 16))
                    text = !std::strncmp(sect[j].segname, "__TEXT", 16) && sect[j].addr == image.common &&
                           sect[j].size == image.limit - image.common && seg->initprot == 5 && seg->maxprot == 5;
                else if (!std::strncmp(sect[j].sectname, "__ktc_data", 16))
                    data = !std::strncmp(sect[j].segname, "__DATA", 16) && sect[j].addr == image.cache &&
                           sect[j].size == 8 && seg->initprot == 3 && seg->maxprot == 3;
            }
        }
        cursor += cmd->cmdsize;
    }
    return text && data;
}

bool DigestEquals(const void *p, size_t n, const char *expected) {
    unsigned char d[CC_SHA256_DIGEST_LENGTH];
    char hex[65];
    CC_SHA256(p, static_cast<CC_LONG>(n), d);
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) {
        hex[2 * i] = "0123456789abcdef"[d[i] >> 4];
        hex[2 * i + 1] = "0123456789abcdef"[d[i] & 15];
    }
    hex[64] = 0;
    return expected && !std::strcmp(hex, expected);
}

const char *VerifyStatic() {
    for (const auto &image : gen::kStaticImages) {
        intptr_t slide = 0;
        const mach_header_64 *h = ImageHeader(image.image);
        if (!h || !ImageSlide(image.image, &slide)) return "static_image";
        if (!ProtectedSections(h, image)) return "static_sections";
        if (!ImageRangeReadable(image.image, image.resolver + slide, 12)) return "static_range";
        if (!DigestEquals(reinterpret_cast<const void *>(image.resolver + slide), 12, image.resolverSha256))
            return "static_resolver";
    }
    for (const auto &block : gen::kStaticBlocks) {
        intptr_t slide = 0;
        if (!ImageSlide(block.image, &slide) || !ImageRangeReadable(block.image, block.vm + slide, block.length) ||
            std::memcmp(reinterpret_cast<const void *>(block.vm + slide), block.data, block.length))
            return "static_block";
    }
    for (const auto &site : gen::kStaticSites) {
        intptr_t slide = 0;
        if (!ImageSlide(site.image, &slide) || !ImageRangeReadable(site.image, site.entry + slide, site.patchedLength) ||
            !ImageRangeReadable(site.image, site.body + slide, site.bodyLength) ||
            std::memcmp(reinterpret_cast<const void *>(site.entry + slide), site.patched, site.patchedLength))
            return "static_branch";
    }
    staticReady.store(true, std::memory_order_release);  // OriginalDigest now undoes patches
    for (const auto &site : gen::kStaticSites) {
        intptr_t slide = 0;
        ImageSlide(site.image, &slide);
        if (!OriginalDigestMatches(site.body + slide, site.bodyLength, site.bodySha256)) {
            staticReady.store(false, std::memory_order_release);
            return "static_body";
        }
    }
    return nullptr;
}
}  // namespace

bool StaticPatchedCopy(uintptr_t address, size_t length, unsigned char *out) {
    UndoDebPatches(address, length, out);
    if (!staticReady.load(std::memory_order_acquire)) return true;  // no static branches to undo yet
    for (const auto &site : gen::kStaticSites) {
        intptr_t slide = 0;
        if (!ImageSlide(site.image, &slide)) continue;
        const uintptr_t start = site.entry + slide, end = start + site.patchedLength;
        if (address >= end || address + length <= start) continue;
        if (std::memcmp(reinterpret_cast<const void *>(start), site.patched, site.patchedLength)) return false;
        const uintptr_t low = address > start ? address : start;
        const uintptr_t high = address + length < end ? address + length : end;
        std::memcpy(out + (low - address), site.original + (low - start), high - low);
    }
    return true;
}

InstallOutcome InitializeStaticEngine() {
    if (staticReady.load(std::memory_order_acquire)) return {true, nullptr};
    const char *why = VerifyStatic();
    return {why == nullptr, why};
}

bool StaticEngineReady() { return staticReady.load(std::memory_order_acquire); }

namespace {
// Hooks we placed, per site (ObjC methods and DEB inline functions). A repeated
// request with the same replacement gets the recorded original back and hooks
// nothing (re-hooking would save our own replacement as the original, review H4).
PlacedHook placedHooks[gen::kSiteCount > 0 ? gen::kSiteCount : 1];
}  // namespace

// Every hook API below writes the original into the caller's slot BEFORE the
// replacement becomes reachable (review H3, 2026-12-01): callers pass the very slot
// their replacement reads, so a call racing the install never sees a null
// original. On failure the slot is left as it was (a live slot is never cleared).
InstallOutcome HookObjC(uint16_t site, IMP replacement, IMP *original) {
    const char *why = nullptr;
    if (!replacement || !original) return {false, "argument"};
    if (!VerifySite(site, &why)) return {false, why};
    const Site &s = gen::kSites[site];
    Class cls = objc_lookUpClass(s.cls);
    Class target = s.meta ? object_getClass(cls) : cls;
    if (!target) return {false, "class_missing"};
    why = SwapObjCMethod(target, sel_registerName(s.selector), s.types, replacement, original, &placedHooks[site],
                         SiteAddress(site));
    return {why == nullptr, why};
}

InstallOutcome HookObjCInherited(uint16_t anchor, const char *selector, const char *types, IMP replacement,
                                 IMP *original) {
    const char *why = nullptr;
    if (!selector || !types || !replacement || !original) return {false, "argument"};
    if (!VerifySite(anchor, &why)) return {false, why};
    const Site &s = gen::kSites[anchor];
    if (s.kind != SiteKind::ObjCMethod) return {false, "kind"};
    Class cls = objc_lookUpClass(s.cls);
    Class target = s.meta ? object_getClass(cls) : cls;
    SEL sel = sel_registerName(selector);
    Method m = class_getInstanceMethod(target, sel);
    if (!m) return {false, "method_missing"};
    const char *found = method_getTypeEncoding(m);
    if (!found || std::strcmp(found, types) != 0) return {false, "types"};
    // The app class must not implement it itself (that would need its own site).
    if (OwnMethod(target, sel, m)) return {false, method_getImplementation(m) == replacement ? "already_hooked" : "own_method"};
    IMP inherited = method_getImplementation(m);
    if (!inherited) return {false, "original"};
    *original = inherited;
    std::atomic_thread_fence(std::memory_order_seq_cst);
    if (!class_addMethod(target, sel, replacement, types)) return {false, "add_method"};
    return {true, nullptr};
}

// ---- SPEC C10 second exception: one system ObjC method (F30 PhotoKit only) ----
InstallOutcome HookSystemObjC(const char *clsName, const char *selector, const char *types, const char *imageSuffix,
                              IMP replacement, IMP *original) {
    if (!clsName || !selector || !types || !imageSuffix || !replacement || !original) return {false, "argument"};
    Class cls = objc_lookUpClass(clsName);
    if (!cls) return {false, "class_missing"};
    const char *owner = class_getImageName(cls);
    const size_t a = owner ? std::strlen(owner) : 0, b = std::strlen(imageSuffix);
    if (a < b || std::strcmp(owner + a - b, imageSuffix) != 0) return {false, "class_image"};
    SEL sel = sel_registerName(selector);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return {false, "method_missing"};
    if (!method_getTypeEncoding(m) || std::strcmp(method_getTypeEncoding(m), types) != 0) return {false, "types"};
    if (!OwnMethod(cls, sel, m)) return {false, "inherited"};
    IMP current = method_getImplementation(m);
    Dl_info info{};
    if (!dladdr(reinterpret_cast<const void *>(current), &info) || !info.dli_fname || std::strcmp(info.dli_fname, owner))
        return {false, "imp_image"};
    // The app requests image data on any queue: publish the original before the swap.
    *original = current;
    std::atomic_thread_fence(std::memory_order_seq_cst);
    IMP previous = method_setImplementation(m, replacement);
    if (previous != current) *original = previous;
    return {true, nullptr};
}

// ---- SPEC C10 exception: UIKit diffable snapshot (svc.snapshot only) ----
namespace {
constexpr const char kSnapshotClass[] = "__UIDiffableDataSourceSnapshot";
// iOS 26 ships the class in CollectionViewCore (seen on a 26.x test VM, EX-SNAP1);
// earlier releases in UIKitCore. Anything else is someone else's class.
constexpr const char *kSnapshotOwners[] = {"/CollectionViewCore.framework/CollectionViewCore",
                                           "/UIKitCore.framework/UIKitCore"};

bool EndsWith(const char *text, const char *suffix) {
    const size_t a = text ? std::strlen(text) : 0, b = std::strlen(suffix);
    return a >= b && !std::strcmp(text + a - b, suffix);
}

bool SystemOwner(const char *image) {
    for (const char *suffix : kSnapshotOwners)
        if (EndsWith(image, suffix)) return true;
    return false;
}

Class SnapshotClass(const char **reason) {
    Class cls = objc_lookUpClass(kSnapshotClass);
    if (!cls) { *reason = "class_missing"; return Nil; }
    if (!SystemOwner(class_getImageName(cls))) { *reason = "class_image"; return Nil; }
    return cls;
}
}  // namespace

bool VerifyDiffableSnapshotMethod(const char *selector, const char *types, const char **reason) {
    const char *why = nullptr;
    if (reason) *reason = nullptr;
    Class cls = selector && types ? SnapshotClass(&why) : Nil;
    Method m = cls ? class_getInstanceMethod(cls, sel_registerName(selector)) : nullptr;
    if (cls && !m) why = "method_missing";
    if (m && (!method_getTypeEncoding(m) || std::strcmp(method_getTypeEncoding(m), types))) why = "types";
    if (m && !why) {
        // The IMP we would chain to must still live in the class's own system image (no earlier hook).
        Dl_info info{};
        const char *owner = class_getImageName(cls);
        if (!dladdr(reinterpret_cast<const void *>(method_getImplementation(m)), &info) ||
            !info.dli_fname || !owner || std::strcmp(info.dli_fname, owner))
            why = "imp_image";
    }
    if (!selector || !types) why = "argument";
    if (reason) *reason = why;
    return why == nullptr;
}

bool DiffableSnapshotResponds(const char *selector, char returnType, unsigned arguments) {
    const char *why = nullptr;
    Class cls = SnapshotClass(&why);
    Method m = cls && selector ? class_getInstanceMethod(cls, sel_registerName(selector)) : nullptr;
    if (!m || method_getNumberOfArguments(m) != arguments) return false;
    char type[8] = {0};
    method_getReturnType(m, type, sizeof(type));
    return type[0] == returnType && type[1] == 0;
}

InstallOutcome HookDiffableSnapshot(const char *selector, const char *types, IMP replacement, IMP *original) {
    const char *why = nullptr;
    if (!replacement || !original) return {false, "argument"};
    if (!VerifyDiffableSnapshotMethod(selector, types, &why)) return {false, why};
    Class cls = SnapshotClass(&why);
    SEL sel = sel_registerName(selector);
    Method m = class_getInstanceMethod(cls, sel);
    // Snapshots are built on any thread: publish the original before the swap so
    // a call racing the install never sees a null original.
    IMP current = method_getImplementation(m);
    *original = current;
    std::atomic_thread_fence(std::memory_order_seq_cst);
    if (OwnMethod(cls, sel, m)) {
        IMP previous = method_setImplementation(m, replacement);
        if (previous != current) *original = previous;
    } else if (!class_addMethod(cls, sel, replacement, types)) {
        *original = nullptr;
        return {false, "add_method"};
    }
    return {*original != nullptr, *original ? nullptr : "original"};
}

// ---- SPEC C10 exception 2: Foundation JSON serialization (F14 only) ----
InstallOutcome HookFoundationJSON(IMP replacement, IMP *original) {
    static std::atomic<bool> taken{false};
    if (!replacement || !original) return {false, "argument"};
    Class cls = objc_lookUpClass("NSJSONSerialization");
    if (!cls) return {false, "class_missing"};
    const char *owner = class_getImageName(cls);
    if (!EndsWith(owner, "/Foundation.framework/Foundation")) return {false, "class_image"};
    Class meta = object_getClass(cls);
    SEL sel = sel_registerName("dataWithJSONObject:options:error:");
    Method m = class_getInstanceMethod(meta, sel);
    if (!m) return {false, "method_missing"};
    if (!method_getTypeEncoding(m) || std::strcmp(method_getTypeEncoding(m), "@40@0:8@16Q24^@32")) return {false, "types"};
    if (!OwnMethod(meta, sel, m)) return {false, "inherited"};
    IMP current = method_getImplementation(m);
    Dl_info info{};
    if (!dladdr(reinterpret_cast<const void *>(current), &info) || !info.dli_fname || std::strcmp(info.dli_fname, owner))
        return {false, "imp_image"};
    if (taken.exchange(true)) return {false, "taken"};
    // Any thread serializes JSON: publish the original before the swap.
    *original = current;
    std::atomic_thread_fence(std::memory_order_seq_cst);
    IMP previous = method_setImplementation(m, replacement);
    if (previous != current) *original = previous;
    return {*original != nullptr, *original ? nullptr : "original"};
}

InstallOutcome HookFunction(uint16_t site, void *replacement, void **original) {
    const char *why = nullptr;
    if (!replacement || !original) return {false, "argument"};
    if (!VerifySite(site, &why)) return {false, why};
    const Site &s = gen::kSites[site];
    if (s.kind != SiteKind::Function) return {false, "kind"};
    const Host host = CurrentHost();
    if (host == Host::Ipa || host == Host::LiveContainer) {
        if (!StaticEngineReady() || s.staticIndex < 0 || static_cast<size_t>(s.staticIndex) >= StaticCount())
            return {false, "static_unavailable"};
        const StaticSite &st = gen::kStaticSites[s.staticIndex];
        intptr_t slide = 0;
        if (st.site != site || !st.function || !ImageSlide(st.image, &slide)) return {false, "static_table"};
        // The original is published before the dispatcher can reach the
        // replacement: a racing call must never find a null original.
        *original = reinterpret_cast<void *>(st.originalCall + slide);
        std::atomic_thread_fence(std::memory_order_seq_cst);
        void *expected = nullptr;
        // Same replacement again: idempotent (the original is the same fixed address).
        if (!targets[s.staticIndex].compare_exchange_strong(expected, replacement) && expected != replacement)
            return {false, "static_taken"};
        return {true, nullptr};
    }
    if (host == Host::Deb) {
        using HookFn = void (*)(void *, void *, void **);
        auto hook = reinterpret_cast<HookFn>(dlsym(RTLD_DEFAULT, "MSHookFunction"));
        if (!hook) return {false, "substrate"};
        PlacedHook &placed = placedHooks[site];
        void *expected = nullptr;
        if (!placed.replacement.compare_exchange_strong(expected, replacement)) {
            void *recorded = placed.original.load(std::memory_order_acquire);
            if (expected != replacement || !recorded) return {false, "site_taken"};
            *original = recorded;  // already placed by this replacement: never hook twice
            return {true, nullptr};
        }
        // ElleKit/Substrate write the trampoline into `original` themselves; the
        // caller passes the slot its replacement reads (the engine cannot order
        // that write against the patch, so we never pass a temporary).
        hook(reinterpret_cast<void *>(SiteAddress(site)), replacement, original);
        placed.original.store(*original, std::memory_order_release);
        return {*original != nullptr, *original ? nullptr : "inline_hook"};
    }
    return {false, "host"};
}

// Selects the reviewed replacement of one instruction site. The caller verifies
// every site it needs first (VerifySite caches), then patches, then reverts all
// on any failure, so a body shared by two sites is hashed before either write.
InstallOutcome PatchInstruction(uint16_t site) {
    const char *why = nullptr;
    if (!VerifySite(site, &why)) return {false, why};
    const Site &s = gen::kSites[site];
    const int row = PatchRow(site);
    if (s.kind != SiteKind::Instruction || row < 0) return {false, "kind"};
    const InstructionPatch &p = gen::kInstructionPatches[row];
    intptr_t slide = 0;
    if (!ImageSlide(p.image, &slide)) return {false, "image"};
    const Host host = CurrentHost();
    if (host == Host::Ipa || host == Host::LiveContainer) {
        if (!StaticEngineReady() || s.staticIndex < 0 || static_cast<size_t>(s.staticIndex) >= StaticCount())
            return {false, "static_unavailable"};
        const StaticSite &st = gen::kStaticSites[s.staticIndex];
        if (st.site != site || st.function || st.entry != p.entry) return {false, "static_table"};
        // Any non-null value makes the dispatcher run the island's replacement tail.
        void *mark = const_cast<InstructionPatch *>(&p), *expected = nullptr;
        if (!targets[s.staticIndex].compare_exchange_strong(expected, mark) && expected != mark)
            return {false, "static_taken"};
        return {true, nullptr};
    }
    if (host == Host::Deb) {
        void *entry = reinterpret_cast<void *>(p.entry + slide);
        if (debUncertain[row].load(std::memory_order_acquire)) return {false, "patch_uncertain"};
        if (debPatched[row].load(std::memory_order_acquire)) {
            // Round 2 B8: idempotent success only while memory still holds our replacement.
            if (!std::memcmp(entry, p.replacement, p.length)) return {true, nullptr};
            debUncertain[row].store(true, std::memory_order_release);
            return {false, "patch_state"};
        }
        auto hook = reinterpret_cast<HookMemoryFn>(dlsym(RTLD_DEFAULT, "MSHookMemory"));
        if (!hook) return {false, "substrate"};
        if (std::memcmp(entry, p.original, p.length)) return {false, "patch_original"};
        hook(entry, p.replacement, p.length);
        if (std::memcmp(entry, p.replacement, p.length)) {
            hook(entry, p.original, p.length);
            // Read back (review M5): bytes that are neither original nor ours are reported.
            return {false, std::memcmp(entry, p.original, p.length) ? "patch_write_stuck" : "patch_write"};
        }
        debPatched[row].store(true, std::memory_order_release);
        return {true, nullptr};
    }
    return {false, "host"};
}

// Undoes our own choice only. DEB (review M5): the original bytes go back only
// where memory still holds our replacement, are read back, and the recorded state
// follows memory: false (state kept as patched) when the write could not be done
// or did not stick, so a failed install never reports its patch as gone.
bool RevertInstruction(uint16_t site) {
    const int row = PatchRow(site);
    if (row < 0 || site >= gen::kSiteCount) return false;
    const Site &s = gen::kSites[site];
    const InstructionPatch &p = gen::kInstructionPatches[row];
    if (s.staticIndex >= 0 && static_cast<size_t>(s.staticIndex) < StaticCount()) {
        void *mark = const_cast<InstructionPatch *>(&p);
        targets[s.staticIndex].compare_exchange_strong(mark, nullptr);
    }
    if (!debPatched[row].load(std::memory_order_acquire)) return true;
    intptr_t slide = 0;
    if (!ImageSlide(p.image, &slide)) return false;
    void *entry = reinterpret_cast<void *>(p.entry + slide);
    if (!std::memcmp(entry, p.original, p.length)) {  // already original (not ours any more)
        debPatched[row].store(false, std::memory_order_release);
        return true;
    }
    if (std::memcmp(entry, p.replacement, p.length)) {
        Log({{"ev", "revert"}, {"ok", false}, {"site", s.id}, {"reason", "not_ours"}});
        debUncertain[row].store(true, std::memory_order_release);  // B8: memory is not known to be ours or original
        return false;
    }
    auto hook = reinterpret_cast<HookMemoryFn>(dlsym(RTLD_DEFAULT, "MSHookMemory"));
    if (!hook) {
        Log({{"ev", "revert"}, {"ok", false}, {"site", s.id}, {"reason", "substrate"}});
        debUncertain[row].store(true, std::memory_order_release);  // B8: memory is not known to be ours or original
        return false;
    }
    hook(entry, p.original, p.length);
    if (std::memcmp(entry, p.original, p.length)) {
        Log({{"ev", "revert"}, {"ok", false}, {"site", s.id}, {"reason", "write"}});
        debUncertain[row].store(true, std::memory_order_release);  // B8: memory is not known to be ours or original
        return false;
    }
    debPatched[row].store(false, std::memory_order_release);
    return true;
}

}  // namespace ktcv2

// Contract with the pre-patched dispatcher: it resolves this exported C symbol
// once per image (dlsym through the image's own stub) and calls it with the
// static site index. nullptr means "run the original instructions".
extern "C" __attribute__((visibility("default"), noinline)) void *KTCStandaloneResolveSite(unsigned id) {
    if (!ktcv2::StaticEngineReady() || id >= ktcv2::StaticCount()) return nullptr;
    return ktcv2::targets[id].load(std::memory_order_acquire);
}
