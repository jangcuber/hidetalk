// Pure decisions of svc.snapshot, the shared diffable-snapshot filter (SPEC C10
// exception, F03/F04/F07/F26/F27, C3, EX-AD5). No UIKit or app objects: the glue
// describes each identifier with Swift reflection (type name, enum case, one level
// of payload, struct field names) and asks these functions what to keep.
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <deque>
#include <unordered_set>
#include <string_view>
#include <vector>

namespace ktcv2 { namespace core {

enum class SnapshotRole : uint8_t { Section, Item };
enum class ValueShape : uint8_t { Other, Enum, Struct };

// What Mirror said about one identifier. Strings are empty when absent.
struct ValueFacts {
    ValueShape shape = ValueShape::Other;
    std::string_view type;         // String(reflecting: type(of:))
    std::string_view caseLabel;    // enum: case name (payload case = Mirror child label)
    bool hasPayload = false;       // enum case carries a payload
    std::string_view payloadType;  // enum payload / first struct field: its type name
    std::string_view payloadCase;  // ... and its enum case when it is an enum
    std::string_view fields;       // struct: field labels joined by ','
};

// Payload condition of a rule.
enum class PayloadRule : uint8_t {
    Any,     // case name alone identifies it (payload contents never read)
    None,    // the case must be payload-free
    Typed,   // payload (or first struct field) has this type and enum case
};

// A positively identified item or section. Registered by a feature; `owner` is
// the feature's slot in the service (bit in the enabled mask).
struct SnapshotRule {
    uint8_t owner;
    SnapshotRole role;
    ValueShape shape;
    const char *type;
    const char *caseLabel;    // enum rules; nullptr for struct rules
    PayloadRule payload;
    const char *payloadType;  // Typed only
    const char *payloadCase;  // Typed only
    const char *fields;       // struct rules: exact field labels
};

namespace rule {
// Rule builders for feature tables (owner is filled in when registered).
constexpr SnapshotRule Enum(SnapshotRole role, const char *type, const char *caseLabel,
                            PayloadRule payload = PayloadRule::Any, const char *payloadType = nullptr,
                            const char *payloadCase = nullptr) {
    return {0, role, ValueShape::Enum, type, caseLabel, payload, payloadType, payloadCase, nullptr};
}
constexpr SnapshotRule Struct(SnapshotRole role, const char *type, const char *fields, const char *firstFieldType,
                              const char *firstFieldCase) {
    return {0, role, ValueShape::Struct, type, nullptr, PayloadRule::Typed, firstFieldType, firstFieldCase, fields};
}
constexpr auto kSection = SnapshotRole::Section;
constexpr auto kItem = SnapshotRole::Item;
constexpr auto kPayloadFree = PayloadRule::None;
constexpr auto kTyped = PayloadRule::Typed;
}  // namespace rule

inline bool Same(std::string_view a, const char *b) { return b && a == std::string_view(b); }

inline bool RuleMatches(const SnapshotRule &r, const ValueFacts &v, SnapshotRole role) {
    if (r.role != role || r.shape != v.shape || v.shape == ValueShape::Other || !Same(v.type, r.type)) return false;
    if (r.shape == ValueShape::Struct) {
        // C3: an unexpected field set is unknown, never a guess.
        if (!Same(v.fields, r.fields) || r.payload != PayloadRule::Typed) return false;
    } else {
        if (!Same(v.caseLabel, r.caseLabel)) return false;
        if (r.payload == PayloadRule::None && v.hasPayload) return false;
        if (r.payload == PayloadRule::Typed && !v.hasPayload) return false;
    }
    if (r.payload == PayloadRule::Typed)
        return Same(v.payloadType, r.payloadType) && Same(v.payloadCase, r.payloadCase);
    return true;
}

// Index of the first rule of an enabled owner that matches, or -1 (keep, C3).
inline int MatchRule(const SnapshotRule *rules, size_t count, uint32_t enabled, const ValueFacts &v,
                     SnapshotRole role) {
    for (size_t i = 0; i < count; ++i)
        if ((enabled >> rules[i].owner & 1u) && RuleMatches(rules[i], v, role)) return static_cast<int>(i);
    return -1;
}

// Cheap gate before any case reflection: only types some enabled rule names.
inline bool TypeRelevant(const SnapshotRule *rules, size_t count, uint32_t enabled, const char *type) {
    if (!type) return false;
    for (size_t i = 0; i < count; ++i)
        if ((enabled >> rules[i].owner & 1u) && !std::strcmp(rules[i].type, type)) return true;
    return false;
}

// ---- per-call plans; `removed[i]` = identifier i matched an enabled rule ----

// The section an append targets was kept out of THIS snapshot: positively
// identified (a rule of an owner that is enabled or removed something earlier in
// this process) and absent from the snapshot. A present section was appended (for
// example while the switch was off) and is never treated as omitted.
inline bool SectionOmitted(bool identified, bool present) { return identified && !present; }

// appendItemsWithIdentifiers:intoSectionWithIdentifier:
enum class AppendPlan : uint8_t { Original, Filtered, DropAll };
inline AppendPlan PlanAppendItems(bool sectionRemoved, const std::vector<bool> &removed) {
    if (sectionRemoved) return AppendPlan::DropAll;  // the section never entered the snapshot (EX-AD5)
    for (bool r : removed)
        if (r) return AppendPlan::Filtered;
    return AppendPlan::Original;
}

// insertItemsWithIdentifiers:{before,after}ItemWithIdentifier:
enum class InsertPlan : uint8_t { Original, Filtered, Skip, AppendToLastSection };
struct InsertFacts {
    size_t count = 0;            // identifiers given
    size_t kept = 0;             // identifiers left after removal
    bool anchorPresent = true;   // anchor is in the snapshot
    bool anchorRemovable = false;  // anchor matches an enabled rule (we removed it earlier)
};
inline InsertPlan PlanInsert(const InsertFacts &f) {
    if (f.count && !f.kept) return InsertPlan::Skip;  // only removed items were inserted
    // UIKit throws on an absent anchor. Only an anchor we removed is redirected;
    // an anchor absent for any other reason goes to the native call unchanged.
    if (!f.anchorPresent && f.anchorRemovable) return InsertPlan::AppendToLastSection;
    return f.kept == f.count ? InsertPlan::Original : InsertPlan::Filtered;
}

// reconfigure/reloadItemsWithIdentifiers: (EX-AD5). Drop an identifier only when
// it is absent from the current snapshot AND positively identified (we removed it).
// Present identifiers and unknown ones go through unchanged (C3).
inline bool KeepUpdate(bool present, bool identified) { return present || !identified; }

// Review B4 (2026-12-01): identifiers appended into a section we omitted never enter
// the snapshot, and most have no rule of their own. They are remembered here (by the
// identifier's hash, bounded, oldest forgotten first) so a later reconfigure/reload of
// them, or an insert anchored on them, is treated like one of our own removals
// (EX-AD5) instead of reaching UIKit as an absent identifier. Only identifiers that are
// absent from the snapshot are ever looked up, so a hash shared with a present item
// changes nothing.
class OmittedChildren {
public:
    explicit OmittedChildren(size_t capacity = 4096) : capacity_(capacity) {}
    void Add(uint64_t hash) {
        if (!capacity_ || set_.count(hash)) return;
        if (order_.size() >= capacity_) {
            set_.erase(order_.front());
            order_.pop_front();
        }
        order_.push_back(hash);
        set_.insert(hash);
    }
    bool Contains(uint64_t hash) const { return set_.count(hash) != 0; }
    size_t Size() const { return order_.size(); }

private:
    size_t capacity_;
    std::deque<uint64_t> order_;
    std::unordered_set<uint64_t> set_;
};

// An absent identifier is ours to keep out of an update or to redirect an insert
// around when a rule identifies it or it was a child of a section we omitted.
inline bool OursAbsent(bool present, bool ruleMatch, bool omittedChild) {
    return !present && (ruleMatch || omittedChild);
}

// Whether the hooks must look at a call at all: a switch of a registered owner is
// ON, or something was removed earlier in this process (EX-AD5 after a switch-off).
inline bool ShouldInspect(uint32_t enabledMask, bool removedEarlier) { return enabledMask != 0 || removedEarlier; }

// The service turns its hooks on only when the UIKit side verified and at least one
// feature registered rules behind its own verified app sites (C2, SPEC C10 exception).
inline bool ServiceActive(bool uikitVerified, unsigned registeredOwners) { return uikitVerified && registeredOwners > 0; }

// ---- More chips reselection (F26/F27, EX-MORE1, EX-MORE2) ----
enum class MoreReselect : uint8_t { Original, Keep, SelectNext };
struct MoreReselectFacts {
    bool hideActive = false;     // F26 or F27 installed with its switch ON
    bool chipsFiltered = false;  // the service removed a More chip in this process
    bool moreShown = false;      // More is the selected tab (this is a reselection)
    long count = 0;              // chips in the single section
    long selected = -1;          // selected chip index, -1 when not exactly one
    bool nextVisible = false;    // the next chip's cell exists and is not hidden
};
inline MoreReselect PlanMoreReselect(const MoreReselectFacts &f, long *next) {
    // EX-MORE2: nothing removed (no such chip on this account) -> native behaviour.
    if (!f.hideActive || !f.chipsFiltered || !f.moreShown) return MoreReselect::Original;
    if (f.count == 1) return MoreReselect::Keep;  // EX-MORE1: only Home is left
    if (f.count < 2 || f.selected < 0 || f.selected >= f.count) return MoreReselect::Keep;
    const long candidate = (f.selected + 1) % f.count;
    if (!f.nextVisible) return MoreReselect::Keep;
    if (next) *next = candidate;
    return MoreReselect::SelectNext;
}

}}  // namespace ktcv2::core
