// key_recovery: decisions for keeping KakaoTalk's message-DB keys reachable after a re-sign
// (full audit #2, legacy KTCPortableSigning RecoverMessageKeys). REVISION 3, 2026-12-02,
// after Codex "No" on revisions 1 and 2 (codex-keys.md, keys2/codex-keys2.md) and the
// 12/02 decision (option A): the message database is NEVER set aside or archived. Only
// exact, verified access-group moves of items this installation recorded are made;
// anything else is left untouched, the store and the last good record are kept, and
// success is counted only when KakaoTalk reopens the existing history.
//   - Items: only the (service, account) pairs a known-good launch of THIS container
//     recorded (InstallRecord), each with an identity; lookups are exact (service, account,
//     group, synchronizable=false, MatchLimitAll, attributes only) and bound to that
//     identity, never to a position.
//   - Runs only with the prior group in this signature's exact access-group list, a
//     standalone container proven, not a guest, and the start point proven (no native key
//     lookup or database open can have happened yet, StartPoint below).
//   - A duplicate, a match in both groups, an error or a lookup not performed leaves the
//     item untouched. A move counts only after the update and exact rereads verify it.
//   - The record is replaced only by a complete, verified inventory (never an empty or
//     partial one), and then atomically by the glue.
// Pure: the glue supplies lookup results (attributes only, never key data) and performs
// the actions: runtime/key_recovery.mm (svc.key_recovery, default ON; lab builds can
// turn it off with KTCV2KeyRecovery=false); the VM re-sign test needs the coordinator's OK. R1/R2 accepted
// 12/02 10:43Z.
#pragma once
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace ktcv2::core::keys {

// The generic-password accounts KakaoTalk keeps its message-DB keys under (legacy list).
inline constexpr const char *kAccounts[] = {"OpenChatMessage_V1", "OpenChatMessage_V2_Spare", "VTCipher.local",
                                            "VTCipher.synced",    "SpeechRecognitionDBKey",   "KAOMessageSearchSaltKey"};
inline bool KnownAccount(const std::string &account) {
    for (const char *k : kAccounts)
        if (account == k) return true;
    return false;
}

// One recorded item: its identity is the exact (service, account) pair.
// `created` is the item's kSecAttrCreationDate (milliseconds, attributes only): continuity
// evidence without key bytes (Codex keys3: a replacement item with the same names has a
// new creation date and is never moved).
struct Item {
    std::string service, account;
    int64_t created = 0;
    bool operator==(const Item &o) const { return service == o.service && account == o.account; }
};

// What a known-good launch of this container recorded (a file in the container, written
// only by the tweak, replaced atomically).
struct InstallRecord {
    bool readable = true;   // false: a record file exists but cannot be read (never replaced)
    bool present = false;
    std::string installId;  // random, created once per container
    std::string group;      // the access group of that launch
    std::vector<Item> items;
};

// A record is usable only when it is complete and unambiguous (Codex keys2 Medium: binding
// by identity; duplicates rejected before any update, not at the end).
inline bool RecordValid(const InstallRecord &r) {
    if (!r.readable || !r.present || r.installId.empty() || r.group.empty() || r.items.empty()) return false;
    for (size_t i = 0; i < r.items.size(); ++i) {
        // An empty service is a real value: KakaoTalk's six keys carry none (seen on a test VM, 12/03).
        if (!KnownAccount(r.items[i].account) || r.items[i].created <= 0) return false;
        for (size_t j = 0; j < i; ++j)
            if (r.items[j].account == r.items[i].account) return false;  // one service per account
    }
    return true;
}

// One exact lookup. status: 0 ok, -25300 not found, anything else an error; 1 = not run.
inline constexpr int kFound = 0, kNotFound = -25300;
struct Lookup {
    int status = 1;
    int matches = 0;
    int64_t created = 0;  // the single match's creation date (when matches == 1)
};
inline bool Exactly(const Lookup &l, int n) {
    return n == 0 ? (l.status == kNotFound && l.matches == 0) : (l.status == kFound && l.matches == n);
}
// The lookups for one item, carried with its identity.
struct ItemLookups {
    Item item;
    Lookup current, prior;
};

// Codex keys2 #4: the start point. The glue runs inside the dylib's constructor (boot),
// which dyld runs before the main executable's initializers and before main(); it proves:
//   inDylibConstructor: running from KTCV2Boot's constructor call (not a later install);
//   mainNotStarted: UIApplicationMain has not run (`UIApplication.sharedApplication` is nil
//     and no scene exists), so no app code after main() can have run;
//   noKeyLookupObserved: the portable keychain hook (installed earlier in the same boot,
//     before this check) counted zero access-group requests from app code;
//   noDatabaseOpen: no descriptor of this process refers to a message database file;
//   frameworksChecked: the build-time check that none of the app's embedded frameworks'
//     initializers reference SecItem* (tests/sites, recorded per target) passed.
// All five are required; any doubt means no recovery this launch (it is retried next
// launch, nothing is lost).
struct StartPoint {
    bool inDylibConstructor = false, mainNotStarted = false, noKeyLookupObserved = false, noDatabaseOpen = false,
         frameworksChecked = false;
};
inline bool StartProven(const StartPoint &s) {
    return s.inDylibConstructor && s.mainNotStarted && s.noKeyLookupObserved && s.noDatabaseOpen && s.frameworksChecked;
}

struct Environment {
    std::string installId;           // this data container's own identity (not read from the record; Codex keys4 #2)
    std::string currentGroup;        // the group the keychain hook verified and installed this launch
    std::vector<std::string> signedGroups;  // this process's signed keychain-access-groups, exact strings
    bool guest = true;               // unknown counts as guest
    bool containerProven = false;    // standalone executable in its own container, positively identified
    StartPoint start;
};
// Exact membership; with `wildcard`, also a signed "PREFIX.*" entry (sideload signers and
// the test VM and test device installs sign "TEAMID.*") covering a concrete group with that prefix.
// Wildcard coverage is accepted only for the CURRENT group's same-group baseline (the
// portable keychain probe added, read back and removed an item there this launch). A
// cross-group recovery needs both concrete groups exactly in the signed list (EX-INS2b;
// Codex keys10 #3: a wildcard-only prior "not found" is not proof of absence).
inline bool Entitled(const Environment &env, const std::string &group, bool wildcard = false) {
    if (group.empty() || group.find('*') != std::string::npos) return false;
    for (const std::string &g : env.signedGroups) {
        if (g == group) return true;
        if (wildcard && g.size() >= 3 && g.compare(g.size() - 2, 2, ".*") == 0 && g.find('*') == g.size() - 1 &&
            group.size() > g.size() - 1 && group.compare(0, g.size() - 1, g, 0, g.size() - 1) == 0)
            return true;
    }
    return false;
}

// Before any lookup: whether this launch may look at all, and why not.
inline const char *Gate(const InstallRecord &record, const Environment &env) {
    if (env.guest) return "guest";
    if (!env.containerProven) return "container";
    if (!StartProven(env.start)) return "late";
    if (!RecordValid(record)) return record.present || !record.readable ? "record" : "no_record";
    if (env.installId.empty() || record.installId != env.installId) return "other_install";
    if (env.currentGroup.empty() || !Entitled(env, env.currentGroup, true)) return "no_group";
    if (record.group == env.currentGroup) return "same_group";
    if (!Entitled(env, record.group) || !Entitled(env, env.currentGroup))
        return "prior_unsearchable";  // absence would prove nothing; both groups exactly signed
    return nullptr;
}

enum class ItemAction { Keep, Move, Leave };
struct ItemPlan {
    Item item;
    ItemAction action = ItemAction::Leave;
    const char *reason = "unknown";
};

inline ItemPlan PlanItem(const ItemLookups &l) {
    ItemPlan p{l.item, ItemAction::Leave, "unknown"};
    const bool errors = (l.current.status != kFound && l.current.status != kNotFound) ||
                        (l.prior.status != kFound && l.prior.status != kNotFound);
    if (errors) { p.reason = "error"; return p; }  // includes "not run"
    if (Exactly(l.current, 1) && Exactly(l.prior, 0)) {
        if (l.current.created != l.item.created) { p.reason = "replaced"; return p; }  // Codex keys4 #2
        p.action = ItemAction::Keep;
        p.reason = "present";
        return p;
    }
    if (Exactly(l.current, 0) && Exactly(l.prior, 1)) {
        if (l.prior.created != l.item.created) { p.reason = "replaced"; return p; }  // not the recorded item
        p.action = ItemAction::Move;
        p.reason = "move";
        return p;
    }
    p.reason = Exactly(l.current, 0) && Exactly(l.prior, 0) ? "missing" : "ambiguous";  // untouched either way
    return p;
}

struct Plan {
    bool run = false;
    const char *reason = nullptr;
    std::vector<ItemPlan> items;
    int moves = 0;
};

// Each of the six accounts looked up by account alone (any service) in the prior group.
// Codex keys14: a record can miss a key (e.g. recreated right after a restart); a move then
// must not leave that key behind, so an unlisted account must be exactly 0 there. Codex
// keys15: a listed account must show exactly what its exact (service) lookup showed, so a
// second item under another service also refuses. Any lookup not proven refuses.
struct UnlistedCheck {
    std::string account;
    Lookup prior;
    Lookup current;  // the same by-account lookup in the current group (Codex keys16 #1)
};

// The lookups must cover exactly the recorded items (by identity, any order), and every
// unlisted account must be proven absent from the prior group; otherwise nothing is done.
inline Plan Decide(const InstallRecord &record, const std::vector<ItemLookups> &lookups, const Environment &env,
                   const std::vector<UnlistedCheck> &unlisted) {
    Plan p;
    if (const char *why = Gate(record, env)) { p.reason = why; return p; }
    auto reject = [&](const char *why) { p = Plan{}; p.reason = why; return p; };  // never a partial plan
    for (const char *account : kAccounts) {
        const ItemLookups *listed = nullptr;
        bool inRecord = false;
        for (const Item &i : record.items)
            if (i.account == account) {
                inRecord = true;
                for (const ItemLookups &l : lookups)
                    if (l.item == i) listed = &l;
            }
        if (inRecord && !listed) return reject("lookups");
        int seen = 0;
        for (const UnlistedCheck &u : unlisted)
            if (u.account == account) {
                ++seen;
                const int want = listed ? (Exactly(listed->prior, 1) ? 1 : Exactly(listed->prior, 0) ? 0 : -1) : 0;
                // An exact lookup that is itself ambiguous or failed: PlanItem leaves it and
                // the whole-inventory rule below refuses ("inventory").
                if (want >= 0 && !Exactly(u.prior, want)) return reject("unlisted");
                // Destination: a listed account shows in the current group exactly what its exact
                // lookup showed, so a second service there (B while A moves in) refuses too.
                const int have = listed ? (Exactly(listed->current, 1) ? 1 : Exactly(listed->current, 0) ? 0 : -1) : -1;
                if (have >= 0 && !Exactly(u.current, have)) return reject("unlisted");
                // An unlisted account in the destination: the app's own (0 or 1), never
                // ambiguous or unproven (Codex keys17 #1).
                if (!listed && !Exactly(u.current, 0) && !Exactly(u.current, 1)) return reject("unlisted");
            }
        if (seen != 1) return reject("unlisted");
    }
    if (lookups.size() != record.items.size()) return reject("lookups");
    for (const Item &want : record.items) {
        const ItemLookups *found = nullptr;
        for (const ItemLookups &l : lookups)
            if (l.item == want) {
                if (found) return reject("lookups");  // duplicate lookup
                found = &l;
            }
        if (!found) return reject("lookups");
        ItemLookups bound = *found;
        bound.item = want;  // the record's identity, including its creation date
        p.items.push_back(PlanItem(bound));
        p.moves += p.items.back().action == ItemAction::Move;
    }
    // Codex keys3: whole-inventory preflight. Moves are released only when every item is
    // Keep or Move; one uncertain item stops all of them.
    for (const ItemPlan &i : p.items)
        if (i.action == ItemAction::Leave) return reject("inventory");
    p.run = true;
    p.reason = p.moves ? "move" : "none";
    return p;
}

// A move is verified only by the update's success and exact rereads afterwards.
// Codex keys4 #2: the reread must show the recorded item itself (its creation date).
inline bool MoveVerified(bool updateOk, const Item &item, const Lookup &currentAfter, const Lookup &priorAfter) {
    return updateOk && Exactly(currentAfter, 1) && currentAfter.created == item.created && Exactly(priorAfter, 0);
}

// Whether the record may be replaced by this launch's inventory (Codex keys2 "recording can
// erase the only evidence"): only a complete one. Every recorded account (or, with no
// record yet, every account the app is proven to own after a known-good open) found exactly
// once in the current group, no error, start point proven. Otherwise the last good record
// stays as it is.
struct Observed {
    Item item;       // service, account and the creation date read from the current group
    Lookup current;
};
// Codex keys3: the record advances only for the same installation (or a first record when
// none exists and none is unreadable), keeps every previous exact pair, and after a group
// change only once the whole prior inventory was resolved (all items Keep, moves verified).
inline std::optional<InstallRecord> NextRecord(const InstallRecord &last, const std::string &installId,
                                               const std::vector<Observed> &observed, const Environment &env,
                                               bool knownGoodOpen, bool priorResolved) {
    if (!last.readable) return std::nullopt;  // an unreadable record is evidence: never overwrite it
    if (last.present && !RecordValid(last)) return std::nullopt;  // nor an invalid one (Codex keys4 #5)
    if (env.guest || !env.containerProven || !StartProven(env.start) || !knownGoodOpen) return std::nullopt;
    if (env.currentGroup.empty() || !Entitled(env, env.currentGroup, true) || installId.empty() || observed.empty())
        return std::nullopt;
    if (last.present && last.installId != installId) return std::nullopt;
    if (last.present && last.group != env.currentGroup && !priorResolved) return std::nullopt;
    // Every previous item must still be the same item, also in the same group (Codex keys9
    // #2: a recorded item missing or recreated here may be the one a partial move left in
    // another group; following it would drop that evidence). After the app recreates or
    // deletes one of the six keys only RestartRecord (below) can start a new record.
    InstallRecord next{true, true, installId, env.currentGroup, {}};
    for (const Observed &o : observed) {
        if (!Exactly(o.current, 1) || o.current.created <= 0) return std::nullopt;  // partial or ambiguous
        Item item = o.item;
        item.created = o.current.created;
        next.items.push_back(item);
    }
    if (!RecordValid(next)) return std::nullopt;
    if (last.present)
        for (const Item &old : last.items) {
            bool kept = false;
            for (const Item &n : next.items)  // the exact pair and the same item (creation date), Codex keys4 #2
                kept = kept || (n == old && n.created == old.created);
            if (!kept) return std::nullopt;
        }
    return next;
}

// Narrow restart (12/03): the app itself deletes and recreates these keys
// (TalkSharedBase "[KEY] delete keyName (OpenChatMessage_V1)"), after which NextRecord never
// advances and a later re-sign is refused. Same group only, a new complete inventory after
// a known-good open, and every recorded item that is not in it (same pair and creation
// date) confirmed absent: not in the current group (a recreated pair replaced it there, or
// the account is gone) and exactly 0 matches in EVERY other signed group, each searched
// exactly. A signed wildcard cannot be enumerated, so it rules the restart out. Residual:
// a group this signature no longer lists cannot be searched (accepted with "b").
struct GoneCheck {
    Item item;                    // a recorded item missing from the new inventory
    std::vector<std::string> groups;  // the other signed groups searched for it
    std::vector<Lookup> lookups;      // one exact lookup per group, same order
};
inline std::vector<std::string> OtherSignedGroups(const Environment &env) {
    std::vector<std::string> out;
    for (const std::string &g : env.signedGroups)
        if (g != env.currentGroup) out.push_back(g);
    return out;
}
inline std::optional<InstallRecord> RestartRecord(const InstallRecord &last, const std::string &installId,
                                                  const std::vector<Observed> &observed, const std::vector<GoneCheck> &gone,
                                                  const Environment &env, bool knownGoodOpen) {
    if (!RecordValid(last) || last.installId != installId || installId.empty() || last.group != env.currentGroup)
        return std::nullopt;  // same group and same installation only
    if (env.guest || !env.containerProven || !StartProven(env.start) || !knownGoodOpen) return std::nullopt;
    if (!Entitled(env, env.currentGroup, true) || observed.empty()) return std::nullopt;
    for (const std::string &g : env.signedGroups)
        if (g.empty() || g.find('*') != std::string::npos) return std::nullopt;  // cannot search every group
    InstallRecord next{true, true, installId, env.currentGroup, {}};
    for (const Observed &o : observed) {
        if (!Exactly(o.current, 1) || o.current.created <= 0) return std::nullopt;
        Item item = o.item;
        item.created = o.current.created;
        next.items.push_back(item);
    }
    if (!RecordValid(next)) return std::nullopt;
    const std::vector<std::string> others = OtherSignedGroups(env);
    bool restarted = false;
    for (const Item &old : last.items) {
        bool kept = false;
        for (const Item &n : next.items) kept = kept || (n == old && n.created == old.created);
        if (kept) continue;
        restarted = true;
        const GoneCheck *check = nullptr;
        for (const GoneCheck &c : gone)
            if (c.item == old && c.item.created == old.created) {
                if (check) return std::nullopt;  // one check per item
                check = &c;
            }
        if (!check || check->groups != others || check->lookups.size() != others.size()) return std::nullopt;
        for (const Lookup &l : check->lookups)
            if (!Exactly(l, 0)) return std::nullopt;  // found, or not proven absent (error, not run)
    }
    if (!restarted) return std::nullopt;  // nothing to restart: NextRecord's case
    return next;
}

// Success (12/02): counted only when KakaoTalk reopened the existing history after
// the moves (the glue sees the app's own room read of the OpenChat store return rows that
// existed before this launch). Until then the outcome is "pending" and logged as such.
// Codex keys3: verification results are bound to the planned items (each once).
enum class Outcome { NothingToDo, Pending, Recovered, Failed };
struct Verified { Item item; bool ok = false; };
inline Outcome Classify(const Plan &plan, const std::vector<Verified> &verified, bool historyReopened) {
    if (!plan.run || plan.moves == 0) return Outcome::NothingToDo;
    for (const ItemPlan &i : plan.items) {
        if (i.action != ItemAction::Move) continue;
        int seen = 0;
        bool ok = false;
        for (const Verified &v : verified)
            if (v.item == i.item) { ++seen; ok = v.ok; }
        if (seen != 1 || !ok) return Outcome::Failed;
    }
    return historyReopened ? Outcome::Recovered : Outcome::Pending;
}

}  // namespace ktcv2::core::keys
