// svc.snapshot: the shared diffable-snapshot filter, the single allowed exception
// to C10 (SPEC C10 row, F03/F04/F07/F26/F27). Glue only: decisions are in
// core/snapshot_filter.hpp, identifier facts come from SnapshotReflection.swift.
//
// On when: UIKit's __UIDiffableDataSourceSnapshot has the six methods with the
// exact type encodings, the class and every current IMP are the system owner's own (CollectionViewCore on iOS 26, UIKitCore before), the
// two read helpers exist (service install), AND a feature registered rules whose
// app guard sites all verified (first Register installs the hooks). Calls whose
// identifiers match no rule of a switched-on feature go to UIKit unchanged (C3).
#import "SnapshotService.h"
#import <UIKit/UIKit.h>
#include <cstring>
#include <atomic>
#include <mutex>
#include <string>
#include <vector>

extern "C" bool KTCV2DescribeSnapshotValue(const void *object, void *context, bool (*gate)(void *, const char *),
                                           void (*sink)(void *, const char *));

namespace {
using namespace ktcv2;
using core::SnapshotRole;
using ArrayFn = void (*)(id, SEL, NSArray *);
using ArrayIdFn = void (*)(id, SEL, NSArray *, id);

constexpr size_t kMaxRules = 64, kMaxOwners = 8;
core::SnapshotRule rules[kMaxRules];
std::atomic<size_t> ruleCount{0};
struct Owner {
    const char *feature = nullptr;
    const char *key = nullptr;
    std::atomic<unsigned> removed{0};
};
Owner owners[kMaxOwners];
std::atomic<unsigned> ownerCount{0};
std::atomic<uint32_t> removedMask{0};
bool uikitVerified = false, hooksOn = false, hooksBroken = false;

ArrayFn originalAppendSections = nullptr, originalReconfigure = nullptr, originalReload = nullptr;
ArrayIdFn originalAppendItems = nullptr, originalInsertBefore = nullptr, originalInsertAfter = nullptr;

uint32_t EnabledMask() {
    uint32_t mask = 0;
    const unsigned n = ownerCount.load(std::memory_order_acquire);
    for (unsigned i = 0; i < n; ++i)
        if (Pref(owners[i].key)) mask |= 1u << i;
    return mask;
}

struct Describe {
    uint32_t mask;
    std::string record;
};

bool Gate(void *context, const char *type) {
    auto *d = static_cast<Describe *>(context);
    return core::TypeRelevant(rules, ruleCount.load(std::memory_order_acquire), d->mask, type);
}

void Sink(void *context, const char *record) { static_cast<Describe *>(context)->record = record ? record : ""; }

// Parses the Swift record (7 fields separated by U+0001) into plain facts.
bool Parse(const std::string &record, core::ValueFacts *facts) {
    std::string_view parts[7];
    size_t start = 0, n = 0;
    for (size_t i = 0; i <= record.size() && n < 7; ++i) {
        if (i == record.size() || record[i] == '\x01') {
            parts[n++] = std::string_view(record).substr(start, i - start);
            start = i + 1;
        }
    }
    if (n != 7) return false;
    if (parts[0] == "E") facts->shape = core::ValueShape::Enum;
    else if (parts[0] == "S") facts->shape = core::ValueShape::Struct;
    else return false;
    facts->type = parts[1];
    facts->caseLabel = parts[2];
    facts->hasPayload = parts[3] == "1";
    facts->payloadType = parts[4];
    facts->payloadCase = parts[5];
    facts->fields = parts[6];
    return true;
}

// Rule index of a positively identified identifier, or -1 (keep).
int Classify(id identifier, SnapshotRole role, uint32_t mask) {
    if (!identifier || !mask) return -1;
    Describe d{mask, {}};
    if (!KTCV2DescribeSnapshotValue((__bridge const void *)identifier, &d, &Gate, &Sink)) return -1;
    core::ValueFacts facts;
    if (!Parse(d.record, &facts)) return -1;
    return core::MatchRule(rules, ruleCount.load(std::memory_order_acquire), mask, facts, role);
}

void Note(int rule, const char *entry) {
    const unsigned owner = rules[rule].owner;
    owners[owner].removed.fetch_add(1, std::memory_order_relaxed);
    removedMask.fetch_or(1u << owner, std::memory_order_relaxed);
    CountRun(owners[owner].feature);
    const std::string once = std::string("snapshot.") + owners[owner].feature + "." + entry;
    LogOnce(once.c_str(), {{"f", owners[owner].feature}, {"ev", "snapshot_remove"}, {"entry", entry}});
}

// removed[i] for each identifier; returns the kept count.
size_t Mark(NSArray *ids, SnapshotRole role, uint32_t mask, const char *entry, std::vector<bool> *removed) {
    removed->assign(ids.count, false);
    size_t kept = 0, i = 0;
    for (id identifier in ids) {
        const int rule = Classify(identifier, role, mask);
        if (rule >= 0) {
            (*removed)[i] = true;
            Note(rule, entry);
        } else {
            ++kept;
        }
        ++i;
    }
    return kept;
}

NSArray *KeepOnly(NSArray *ids, const std::vector<bool> &removed) {
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:ids.count];
    NSUInteger i = 0;
    for (id identifier in ids)
        if (!removed[i++]) [kept addObject:identifier];
    return kept;
}

bool Usable(NSArray *ids) { return [ids isKindOfClass:NSArray.class] && ids.count > 0; }

void AppendSections(id self, SEL selector, NSArray *ids) {
    const uint32_t mask = EnabledMask();
    if (!mask || !Usable(ids)) return originalAppendSections(self, selector, ids);
    std::vector<bool> removed;
    const size_t kept = Mark(ids, SnapshotRole::Section, mask, "section", &removed);
    originalAppendSections(self, selector, kept == ids.count ? ids : KeepOnly(ids, removed));
}

// Review B4: children dropped with an omitted section (any thread: snapshots may be
// built off the main thread). Codex full H5/B4/N6: kept by identifier equality (not
// by hash), on the snapshot that omitted them for that snapshot's whole lifetime (an
// associated set, never evicted), plus a bounded process-wide equality set for copies
// of that snapshot. Only identifiers absent from the snapshot are looked up, and
// UIKit rejects an update or anchor of an absent identifier anyway.
std::mutex omittedLock;
char kOmittedKey;
NSMutableOrderedSet *RecentOmitted() {  // omittedLock
    static NSMutableOrderedSet *recent = [NSMutableOrderedSet orderedSet];
    return recent;
}
void RememberChildren(id snapshot, NSArray *ids) {
    if (![ids isKindOfClass:NSArray.class] || !ids.count) return;
    std::lock_guard<std::mutex> guard(omittedLock);
    NSMutableSet *own = objc_getAssociatedObject(snapshot, &kOmittedKey);
    if (!own) {
        own = [NSMutableSet set];
        objc_setAssociatedObject(snapshot, &kOmittedKey, own, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSMutableOrderedSet *recent = RecentOmitted();
    for (id identifier in ids) {
        [own addObject:identifier];
        [recent removeObject:identifier];
        [recent addObject:identifier];
    }
    while (recent.count > 4096) [recent removeObjectAtIndex:0];
}
bool OmittedChild(id snapshot, id identifier) {
    if (!identifier) return false;
    std::lock_guard<std::mutex> guard(omittedLock);
    NSSet *own = objc_getAssociatedObject(snapshot, &kOmittedKey);
    return [own containsObject:identifier] || [RecentOmitted() containsObject:identifier];
}

bool SectionPresent(id snapshot, id section) {
    return section && [[snapshot sectionIdentifiers] containsObject:section];
}

// Review H5 (2026-12-01): what THIS snapshot omitted is read from the snapshot
// itself (absent + positively identified by a rule of an owner that is enabled or
// removed something earlier), so a switch turned off between an omitted section or
// anchor and a later append/insert still never sends UIKit an absent section/anchor.
void AppendItems(id self, SEL selector, NSArray *ids, id section) {
    const uint32_t mask = EnabledMask(), inspect = mask | removedMask.load(std::memory_order_relaxed);
    if (!inspect) return originalAppendItems(self, selector, ids, section);
    const int sectionRule = Classify(section, SnapshotRole::Section, inspect);
    const bool omitted = core::SectionOmitted(sectionRule >= 0, sectionRule >= 0 && SectionPresent(self, section));
    std::vector<bool> removed;
    if (mask && !omitted && Usable(ids)) Mark(ids, SnapshotRole::Item, mask, "item", &removed);
    switch (core::PlanAppendItems(omitted, removed)) {
        case core::AppendPlan::DropAll:
            Note(sectionRule, "section_items");  // the section never entered this snapshot (EX-AD5)
            RememberChildren(self, ids);         // B4: later updates/anchors on them are ours
            return;
        case core::AppendPlan::Filtered:
            return originalAppendItems(self, selector, KeepOnly(ids, removed), section);
        case core::AppendPlan::Original:
            return originalAppendItems(self, selector, ids, section);
    }
}

bool ItemPresent(id snapshot, id identifier) {
    return identifier && [snapshot indexOfItemIdentifier:identifier] != NSNotFound;
}

void Insert(id self, SEL selector, NSArray *ids, id anchor, ArrayIdFn original) {
    const uint32_t mask = EnabledMask(), inspect = mask | removedMask.load(std::memory_order_relaxed);
    if (!inspect || !Usable(ids)) return original(self, selector, ids, anchor);
    std::vector<bool> removed(ids.count, false);
    core::InsertFacts facts;
    facts.count = ids.count;
    facts.kept = mask ? Mark(ids, SnapshotRole::Item, mask, "insert", &removed) : ids.count;
    facts.anchorPresent = ItemPresent(self, anchor);
    facts.anchorRemovable = !facts.anchorPresent &&
                            core::OursAbsent(false, Classify(anchor, SnapshotRole::Item, inspect) >= 0, OmittedChild(self, anchor));
    switch (core::PlanInsert(facts)) {
        case core::InsertPlan::Skip:
            return;
        case core::InsertPlan::AppendToLastSection: {
            id last = [[self sectionIdentifiers] lastObject];
            if (last) originalAppendItems(self, sel_registerName("appendItemsWithIdentifiers:intoSectionWithIdentifier:"),
                                          KeepOnly(ids, removed), last);
            LogOnce("snapshot.insert_anchor", {{"ev", "snapshot_anchor"}, {"ok", last != nil}});
            return;
        }
        case core::InsertPlan::Filtered:
            return original(self, selector, KeepOnly(ids, removed), anchor);
        case core::InsertPlan::Original:
            return original(self, selector, ids, anchor);
    }
}
void InsertBefore(id self, SEL selector, NSArray *ids, id anchor) { Insert(self, selector, ids, anchor, originalInsertBefore); }
void InsertAfter(id self, SEL selector, NSArray *ids, id anchor) { Insert(self, selector, ids, anchor, originalInsertAfter); }

// EX-AD5: never reconfigure/reload an identifier we kept out of this snapshot.
NSArray *PresentOrUnknown(id self, NSArray *ids) {
    const uint32_t mask = EnabledMask() | removedMask.load(std::memory_order_relaxed);
    if (!core::ShouldInspect(mask, false) || !Usable(ids)) return ids;
    std::vector<bool> drop(ids.count, false);
    size_t dropped = 0, i = 0;
    for (id identifier in ids) {
        const bool present = ItemPresent(self, identifier);
        const bool ours = !present && core::OursAbsent(false, Classify(identifier, SnapshotRole::Item, mask) >= 0,
                                                       OmittedChild(self, identifier));
        if (!core::KeepUpdate(present, ours)) {
            drop[i] = true;
            ++dropped;
        }
        ++i;
    }
    if (!dropped) return ids;
    LogOnce("snapshot.update_absent", {{"ev", "snapshot_update_absent"}, {"count", static_cast<unsigned>(dropped)}});
    return KeepOnly(ids, drop);
}
void Reconfigure(id self, SEL selector, NSArray *ids) { originalReconfigure(self, selector, PresentOrUnknown(self, ids)); }
void Reload(id self, SEL selector, NSArray *ids) { originalReload(self, selector, PresentOrUnknown(self, ids)); }

struct HookSpec {
    const char *selector;
    const char *types;
    IMP replacement;
    IMP *original;
};
const HookSpec kHooks[] = {
    {"appendSectionsWithIdentifiers:", "v24@0:8@16", (IMP)&AppendSections, (IMP *)&originalAppendSections},
    {"appendItemsWithIdentifiers:intoSectionWithIdentifier:", "v32@0:8@16@24", (IMP)&AppendItems, (IMP *)&originalAppendItems},
    {"insertItemsWithIdentifiers:beforeItemWithIdentifier:", "v32@0:8@16@24", (IMP)&InsertBefore, (IMP *)&originalInsertBefore},
    {"insertItemsWithIdentifiers:afterItemWithIdentifier:", "v32@0:8@16@24", (IMP)&InsertAfter, (IMP *)&originalInsertAfter},
    {"reconfigureItemsWithIdentifiers:", "v24@0:8@16", (IMP)&Reconfigure, (IMP *)&originalReconfigure},
    {"reloadItemsWithIdentifiers:", "v24@0:8@16", (IMP)&Reload, (IMP *)&originalReload},
};

InstallOutcome TurnOn() {
    if (hooksOn) return {true, nullptr};
    // C2/C10: UIKit verified and this is the first group whose app guards verified.
    if (!core::ServiceActive(uikitVerified, ownerCount.load(std::memory_order_acquire) + 1)) return {false, "snapshot_unavailable"};
    if (hooksBroken) return {false, "snapshot_hook"};
    for (const HookSpec &h : kHooks) {
        const InstallOutcome o = HookDiffableSnapshot(h.selector, h.types, h.replacement, h.original);
        if (!o.ok) {
            hooksBroken = true;  // hooks already in place pass through: no owner is published
            Log({{"ev", "snapshot_hooks"}, {"ok", false}, {"reason", o.reason}});
            return o;
        }
    }
    hooksOn = true;
    Log({{"ev", "snapshot_hooks"}, {"ok", true}, {"count", static_cast<unsigned>(sizeof(kHooks) / sizeof(kHooks[0]))}});
    return {true, nullptr};
}

int OwnerSlot(const char *feature, bool create) {
    const unsigned n = ownerCount.load(std::memory_order_acquire);
    for (unsigned i = 0; i < n; ++i)
        if (!std::strcmp(owners[i].feature, feature)) return static_cast<int>(i);
    if (!create || n >= kMaxOwners) return -1;
    const int node = NodeIndex(feature);
    if (node < 0 || !gen::kNodes[node].prefKey) return -1;
    owners[n].feature = gen::kNodes[node].id;
    owners[n].key = gen::kNodes[node].prefKey;
    return static_cast<int>(n);
}
}  // namespace

namespace ktcv2 { namespace snapshot {

InstallOutcome Register(const char *feature, const core::SnapshotRule *given, size_t count, const uint16_t *guards,
                        size_t guardCount) {
    if (!feature || !given || !count) return {false, "argument"};
    // C2: every app guard of this group verifies, or the group adds nothing.
    for (size_t i = 0; i < guardCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(guards[i], &why)) return {false, why};
    }
    if (!uikitVerified) return {false, "snapshot_unavailable"};
    const size_t base = ruleCount.load(std::memory_order_acquire);
    if (base + count > kMaxRules) return {false, "snapshot_rules"};
    const int slot = OwnerSlot(feature, true);
    if (slot < 0) return {false, "snapshot_owner"};
    const InstallOutcome on = TurnOn();
    if (!on.ok) return on;
    for (size_t i = 0; i < count; ++i) {
        rules[base + i] = given[i];
        rules[base + i].owner = static_cast<uint8_t>(slot);
    }
    ruleCount.store(base + count, std::memory_order_release);
    if (static_cast<unsigned>(slot) == ownerCount.load(std::memory_order_acquire))
        ownerCount.store(slot + 1, std::memory_order_release);
    return {true, nullptr};
}

unsigned RemovedCount(const char *feature) {
    const int slot = feature ? OwnerSlot(feature, false) : -1;
    return slot < 0 ? 0 : owners[slot].removed.load(std::memory_order_relaxed);
}

}}  // namespace ktcv2::snapshot

// Service install: UIKit side only. No hook until a feature registers (C2).
extern "C" ktcv2::InstallOutcome KTCV2Install_Snapshot(void) {
    for (const HookSpec &h : kHooks) {
        const char *why = nullptr;
        if (!ktcv2::VerifyDiffableSnapshotMethod(h.selector, h.types, &why)) return {false, why};
    }
    // Read helpers the hooks call: NSInteger index lookup and the section list.
    if (!ktcv2::DiffableSnapshotResponds("indexOfItemIdentifier:", 'q', 3) ||
        !ktcv2::DiffableSnapshotResponds("sectionIdentifiers", '@', 2))
        return {false, "snapshot_helpers"};
    uikitVerified = true;
    return {true, nullptr};
}
