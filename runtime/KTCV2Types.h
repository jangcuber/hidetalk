// Plain data shapes shared by generated tables (codegen) and the runtime.
// No addresses or app versions live here; they come from targets/ via codegen.
#pragma once
#include <cstddef>
#include <cstdint>

namespace ktcv2 {

struct InstallOutcome {
    bool ok;
    const char *reason;  // fixed reason code (C7), nullptr when ok
};

enum HostMask : uint8_t { kHostDeb = 1, kHostIpa = 2, kHostLiveContainer = 4 };

struct Image {
    const char *name;
    const char *path;  // relative to the app bundle
    uint8_t uuid[16];
};

enum class SiteKind : uint8_t { ObjCMethod, Function, Instruction, Data };

struct Site {
    const char *id;
    uint8_t image;
    SiteKind kind;
    uint64_t vm;
    uint32_t length;
    const char *sha256;
    const char *cls;       // objc_method only
    bool meta;             // class method: verify/install on the metaclass
    const char *selector;
    const char *types;
    const char *ivar;      // an instance variable the class must have, or nullptr
    const char *symbol;    // exported symbol expected at vm, or nullptr
    int16_t staticIndex;   // index into kStaticSites, -1 when none
};

struct StaticImage {
    uint8_t image;
    uint64_t common, limit, resolver, cache;
    const char *resolverSha256;
};

struct StaticSite {
    uint16_t site;
    uint8_t image;
    bool function;
    uint64_t entry;
    uint32_t patchedLength;
    const uint8_t *patched;
    const uint8_t *original;
    uint64_t originalCall;
    uint64_t body;
    uint32_t bodyLength;
    const char *bodySha256;
};

// An instruction site's in-place choice (static kind "memory"). DEB writes the
// replacement at run time; IPA/LC select it through the pre-patched island.
struct InstructionPatch {
    uint16_t site;
    uint8_t image;
    uint64_t entry;
    uint32_t length;
    const uint8_t *original;
    const uint8_t *replacement;
};

struct StaticBlock {
    uint8_t image;
    uint64_t vm;
    uint32_t length;
    const uint8_t *data;
};

// A function site whose native calling convention and ownership were verified
// by disassembly (targets/<version>/abi.json "functions", SPEC C10 bridge rule).
// guards: the outlined helpers and import stubs that the entry's evidence relies on.
// callers (abi.json return_callers, optional): when listed, only calls returning to
// one of these addresses (callerSites[i] + callerOffsets[i], at most 4) reach the
// replacement; every other call is the original. None listed = every call.
struct SwiftStringGetter {
    uint16_t site;
    const uint16_t *guards;
    uint8_t guardCount;
    const uint16_t *callerSites = nullptr;
    const uint32_t *callerOffsets = nullptr;
    uint8_t callerCount = 0;
};

// abi.json functions with convention swift_optional_string_getter (F36): the call
// site is pinned too (the return address is callerSite's address + callerOffset).
struct SwiftOptionalStringGetter {
    uint16_t site;
    const uint16_t *guards;
    uint8_t guardCount;
    uint16_t callerSite;
    uint32_t callerOffset;
};

// Same shape for the other verified conventions (abi.json "functions"); one
// table per convention, e.g. kSwiftBoolPolicies for "swift_bool_policy".
struct SwiftAbiFunction {
    uint16_t site;
    const uint16_t *guards;
    uint8_t guardCount;
};

struct Key {
    const char *constName;
    const char *key;
    const char *feature;
};

// keys.json "fallbacks": `key`, when it has no stored value, reads `legacy`.
struct KeyFallback {
    const char *key;
    const char *legacy;
};

using Installer = InstallOutcome (*)(void);

struct Node {
    const char *id;
    const char *prefKey;   // stored key string, nullptr for services
    const char *title;
    const char *detail;
    const char *section;
    bool service;
    bool required;         // service failure disables every feature
    bool privacy;          // C4: visible alert when ON but not installed
    bool restart;          // C6
    uint8_t hosts;         // HostMask bits
    const uint16_t *sites;
    uint8_t siteCount;
    Installer install;
};

struct Edge {
    uint8_t from, to;
    bool hard;             // needs (skip when dependency failed) vs after (order only)
};

// Multi-version DEB (2026-12-03, SPEC C2b): one build carries the tables of
// every supported target; identity (runtime/identity.mm) selects exactly one by app
// version + build + main image UUID before anything reads them. Unknown versions
// select nothing and the whole tweak stays off (C2).
template <typename T> struct TargetTable {
    const T *ptr;
    size_t count;
    constexpr size_t size() const { return count; }
    constexpr bool empty() const { return count == 0; }
    constexpr const T &operator[](size_t i) const { return ptr[i]; }
    constexpr const T *begin() const { return ptr; }
    constexpr const T *end() const { return ptr + count; }
};

struct Witness {
    uint64_t table;  // witness table vm (abi.json functions[].witness)
    uint32_t slot;   // byte offset of the getter slot in that table
};

struct TargetTables {
    const char *version;  // CFBundleShortVersionString
    const char *build;    // CFBundleVersion
    TargetTable<Image> images;  // same names/order in every target (ImageIndex)
    TargetTable<Site> sites;    // same ids/order in every target (SiteId)
    TargetTable<StaticImage> staticImages;
    TargetTable<StaticSite> staticSites;
    TargetTable<StaticBlock> staticBlocks;
    TargetTable<InstructionPatch> instructionPatches;
    TargetTable<SwiftStringGetter> swiftStringGetters;
    TargetTable<SwiftOptionalStringGetter> swiftOptionalStringGetters;
    TargetTable<SwiftAbiFunction> swiftBoolPolicies;
    TargetTable<SwiftAbiFunction> swiftCallBorrowedObject;
    TargetTable<SwiftAbiFunction> swiftCallOptionalInt64;
    TargetTable<SwiftAbiFunction> swiftCallOwnedObject;
    TargetTable<SwiftAbiFunction> swiftCallStaticOptionalInt64;
    TargetTable<SwiftAbiFunction> swiftCallBorrowedPair;
    TargetTable<Witness> witnesses;  // indexed by the generated WitnessId
};

namespace gen {
// The selected target: index set by runtime/identity.mm (gActiveTarget, defined with
// the tables in the generated header). Before identity selects one it is the first
// target; nothing reads site data before identity succeeds (VerifySite).
inline const TargetTables &ActiveTarget();
}  // namespace gen

// A table of the active target, read where the single-target build read a constexpr
// array (gen::kSites[i], .size(), range for).
template <typename T, TargetTable<T> TargetTables::*Member> struct ActiveTable {
    const TargetTable<T> &table() const { return gen::ActiveTarget().*Member; }
    size_t size() const { return table().size(); }
    bool empty() const { return table().empty(); }
    const T &operator[](size_t i) const { return table()[i]; }
    const T *begin() const { return table().begin(); }
    const T *end() const { return table().end(); }
};

}  // namespace ktcv2
