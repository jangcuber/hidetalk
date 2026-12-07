// Runtime API used by features/ and settings/. Features name sites only by
// generated SiteId; addresses, versions and hashes stay in targets/ (AGENTS.md).
#pragma once
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <cstdint>
#include <initializer_list>
#include <mach-o/loader.h>
#include <string>
#include "KTCV2Types.h"
#include "KTCV2Generated.h"
#include "../core/install_graph.hpp"

namespace ktcv2 {

// ---- host (runtime/host) ----
enum class Host : uint8_t { Unknown, Deb, Ipa, LiveContainer };
Host CurrentHost();
uint8_t CurrentHostMask();
const char *HostName(Host host);
bool IsLiveContainerGuest();

// ---- identity (runtime/identity) ----
bool VerifyIdentity(const char **reason);
bool IdentityVerified();
// Slide of a profile image; false when the image is absent or its UUID differs.
bool ImageSlide(uint8_t image, intptr_t *slide);
const mach_header_64 *ImageHeader(uint8_t image);

// ---- sites (runtime/sites) ----
// Verifies image UUID, exact objc IMP/type/ivar, exported symbol and the
// original-code SHA-256 of the site range. Result is cached (C2 fail-closed).
bool VerifySite(uint16_t site, const char **reason);
uintptr_t SiteAddress(uint16_t site);
// A feature.json variant (codegen check_variants): Ready when every site verifies, Absent
// when every site is this version's placeholder (another variant serves it), Bad otherwise
// (reason from the first failing site). Absent sites are not logged as failures.
enum class VariantState { Ready, Absent, Bad };
VariantState CheckVariant(const uint16_t *sites, size_t count, const char **reason);
// A verified function site as a callable pointer (signed for arm64e), or nullptr.
// For calling plain C functions we do not hook (C API getters); never for Swift.
void *SiteFunction(uint16_t site);
// SHA-256 of original bytes, undoing our own static pre-patches in the range.
bool OriginalDigestMatches(uintptr_t address, size_t length, const char *expected);
// The whole range lies inside one readable LC_SEGMENT_64 of the image (review M4):
// asked before any verification read, so a bad address fails instead of faulting.
bool ImageRangeReadable(uint8_t image, uintptr_t address, size_t length);

// ---- engine (runtime/engine) ----
InstallOutcome HookObjC(uint16_t site, IMP replacement, IMP *original);
// Adds an override of a selector the anchor site's class inherits from a system
// superclass (no app IMP to verify). The anchor objc_method site pins the class.
// Refuses when the class implements the selector itself or the types differ.
InstallOutcome HookObjCInherited(uint16_t anchor, const char *selector, const char *types, IMP replacement,
                                 IMP *original);
InstallOutcome HookFunction(uint16_t site, void *replacement, void **original);
// SPEC C10 second exception (F30 only): one instance method of a system class that the
// app calls with its own objects. Refuses unless the class comes from a system image
// whose path ends with `imageSuffix`, the class implements the selector itself with
// exactly `types`, and the current IMP still lives in that image (nobody hooked it).
InstallOutcome HookSystemObjC(const char *cls, const char *selector, const char *types, const char *imageSuffix,
                              IMP replacement, IMP *original);
// The single C10 exception (SPEC C10, svc.snapshot only): UIKit's diffable snapshot
// class. Verify checks the exact type encoding and that the class and the current
// IMP both come from UIKitCore (nobody hooked it before us). Hook adds an override
// on that class only (or replaces its own IMP), once per selector.
bool VerifyDiffableSnapshotMethod(const char *selector, const char *types, const char **reason);
bool DiffableSnapshotResponds(const char *selector, char returnType, unsigned arguments);
InstallOutcome HookDiffableSnapshot(const char *selector, const char *types, IMP replacement, IMP *original);
// The second C10 exception (SPEC C10, F14 only, 2026-11-30 decision):
// Foundation's +[NSJSONSerialization dataWithJSONObject:options:error:]. Verifies the
// exact type encoding and that the class and its current IMP both live in
// Foundation (nobody hooked it before us). Once per process; a second call refuses.
InstallOutcome HookFoundationJSON(IMP replacement, IMP *original);
// Instruction sites: select the reviewed replacement now (DEB in place, IPA/LC via the
// pre-built island). Revert undoes our own choice only.
InstallOutcome PatchInstruction(uint16_t site);
bool RevertInstruction(uint16_t site);  // false: a DEB write could not be undone (logged)
InstallOutcome InitializeStaticEngine();
bool StaticEngineReady();
bool StaticPatchedCopy(uintptr_t address, size_t length, unsigned char *out);

// ---- store (runtime/store) ----
bool Pref(const char *key);
void SetPref(const char *key, bool value);
bool PrefStored(const char *key, bool *value);
#ifdef __OBJC__
// A tweak-owned property-list value under its exact (legacy) key (C1), e.g. F17's
// server cursors. nil when absent or not a dictionary.
NSDictionary *StoredDictionary(const char *key);
void SetStoredDictionary(const char *key, NSDictionary *value);  // nil removes; synchronized
#endif

// ---- observe (runtime/observe) ----
struct Field {
    const char *name;
    std::string value;
    Field(const char *n, const char *v) : name(n), value(v ? v : "-") {}
    Field(const char *n, bool v) : name(n), value(v ? "1" : "0") {}
    Field(const char *n, int v) : name(n), value(std::to_string(v)) {}
    Field(const char *n, unsigned v) : name(n), value(std::to_string(v)) {}
    Field(const char *n, double v);
};
// One "[KTC] k=v ..." line. Field names outside the allow list (C7) are dropped.
void Log(std::initializer_list<Field> fields);
void LogOnce(const char *onceKey, std::initializer_list<Field> fields);

using NodeState = core::NodeState;
struct NodeStatus {
    NodeState state = NodeState::Pending;
    const char *reason = nullptr;
    double ms = 0;
    unsigned runs = 0;  // feature-defined execution counter
};
NodeStatus StatusOf(size_t node);
void SetStatus(size_t node, NodeState state, const char *reason, double ms);
void CountRun(const char *nodeId);
int NodeIndex(const char *nodeId);
const char *StateName(NodeState state);
// Human text for settings/diagnostics. nil when the feature is usable.
NSString *UnavailableReason(size_t node);
NSArray<NSString *> *RecentEvents();
void BootFinished(double ms);
bool BootCompleted();
double BootMilliseconds();

// ---- install graph (runtime/boot) ----
size_t RunInstallGraph();  // failed nodes

}  // namespace ktcv2
