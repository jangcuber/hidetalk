// F36 저장된 인용 갱신 (SPEC F36, EX-SQ1, EX-SQ2, EX-QUO2, C2, C3, C7, C10 String? bridge).
// Follows F13's switch (kLocalMessageHistoryKey, legacy). Glue only; the decision is
// core/quote_payload CheckSavedQuote.
//
// Display only: the reply bubble's source line comes from a Swift String? getter
// that SourceMessageView's formatter calls at one pinned site. Through the verified
// String? bridge (runtime/abi, abi.json saved_quote.getter.quote_text) that one call
// may return the source's *current* text instead of the quote stored with the reply,
// when the stored quote is exactly what the app would show and the source's own
// edit history proves it is an earlier revision. The reply's record, attachment and
// every other caller of the getter keep the native value. No setter is called: the
// line refreshes when the app configures the cell again (room reopened, cell reused),
// and, for a source edited while the room is open, F13's edit event (F13EditEvents.h,
// the only hooks on updateMessage:/updateExtraInfo:) refreshes the source facts and
// 120 ms later asks the room table to reload just the visible reply rows that quote
// that source (no animation; the app's own cellForRow configures them again).
//
// Source facts: the room message reads (exact 41 columns) are observed through
// svc.sql_text on column 12 (extraInfo) for edited text rows; the app's own
// sourceMessageCache is the second source (EX-SQ2: absent is fine).
#import "KTCV2Runtime.h"
#import "../../runtime/abi/KTCV2SwiftString.h"
#import "../sql-text/SqlText.h"
#include "../sql-text/RoomKind.hpp"
#import "../feed-cell/FeedCell.h"
#import "../F13-edit-history/F13EditEvents.h"
#import <UIKit/UIKit.h>
#include <algorithm>
#include <atomic>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include "../../core/bounded_memory.hpp"
#include "../../core/history_guard.hpp"
#include "../../core/history_json.hpp"
#include "../../core/quote_payload.hpp"
#include "../../core/revision_merge.hpp"

extern "C" int32_t KTCV2F36Record(const void *model, int64_t *facts, void **texts);
extern "C" void *KTCV2F36SourceCache(const void *reply);

namespace {
using namespace ktcv2;
namespace h = ktcv2::core::history;
namespace q = ktcv2::core::quote;
using CryptFn = id (*)(id, SEL, id, id);

bool active = false;
Class replyClass = Nil, cryptoClass = Nil;
SEL decryptSel = nullptr;
CryptFn decryptImp = nullptr;
std::atomic<unsigned> decideLogs{0};

void DropRemembered();
// EX-SQ5: the switch seen ON since the last drop. Seeing it OFF drops what was remembered
// (lazily here, and at once from the defaults watcher below).
std::atomic<bool> seenOn{false};
bool On() {
    static const char *key = gen::kNodes[NodeIndex("F36")].prefKey;
    const bool on = active && Pref(key);
    if (on) seenOn.store(true, std::memory_order_relaxed);
    else if (active && seenOn.exchange(false)) DropRemembered();
    return on;
}

// ---- observed edited source rows (any thread) ----
struct SourceRow {
    std::string stored, extra;  // as stored (normal rooms: ciphertext body)
    int64_t user = 0;
    q::EditRank rank;  // X1-02: an older edit never replaces a newer one
};
constexpr size_t kMaxRows = 1024;
std::mutex rowsLock;
// EX-SQ5 (db-edge review toggles 2): bumped when the switch goes OFF; a read that checked
// On() before that never remembers into the new generation.
std::atomic<uint64_t> generation{0};  // changed under rowsLock; read without it
bool cacheUntrusted = false;          // rowsLock: an OFF period happened in this run
// EX-SQ6 (large-rooms L3): deleted marks the bounded set dropped.
core::bounded::LostKeys &LostMarks() {
    static auto *lost = new core::bounded::LostKeys();
    return *lost;
}
std::map<h::RowKey, SourceRow> &Rows() {
    static auto *rows = new std::map<h::RowKey, SourceRow>();
    return *rows;
}
std::deque<h::RowKey> &Order() {
    static auto *order = new std::deque<h::RowKey>();
    return *order;
}

std::string_view Column(void *stmt, int column) {
    const sqltext::Api &a = sqltext::Original();
    const unsigned char *text = a.text(stmt, column);
    const int length = text ? a.bytes(stmt, column) : 0;
    return length > 0 ? std::string_view(reinterpret_cast<const char *>(text), size_t(length)) : std::string_view();
}

q::EditRank Rank(const std::string &extra) {
    q::EditRank rank;
    std::vector<h::Revision> revisions;
    if (h::ParseModifyHistory(extra, &revisions) == h::ParseStatus::Ok) rank.count = int(revisions.size());
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:extra.data() length:extra.size()];
        id info = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id value = [info isKindOfClass:NSDictionary.class] ? info[@"revision"] : nil;
        id history = [info isKindOfClass:NSDictionary.class] ? info[@"modifyHistory"] : nil;
        if (rank.count < 0 && [history isKindOfClass:NSArray.class] && [(NSArray *)history count] == 0)
            rank.count = 0;  // an empty array (the raw parser reports it as no history)
        if ([value isKindOfClass:NSNumber.class] && !CFNumberIsFloatType((__bridge CFNumberRef)value))
            rank.revision = [value longLongValue];
    }
    return rank;
}

// Sources that read as deleted (Codex review-lows r1 #1, deep review L7); see Forget.
std::set<h::RowKey> &Gone() {
    static std::set<h::RowKey> *gone = new std::set<h::RowKey>;
    return *gone;
}
[[maybe_unused]] std::atomic<unsigned> rankParses{0};  // host tests (deep review L3)
uint64_t Generation() { return generation.load(); }
void Remember(const h::RowKey &key, std::string stored, std::string extra, int64_t user, uint64_t gen) {
    {
        // Deep review L3: the same row seen again (the text and the bytes call of one read,
        // or a re-read) with the same values: nothing to parse or store.
        std::lock_guard<std::mutex> guard(rowsLock);
        if (Gone().count(key)) return;  // Codex review-lows r1 #1: deleted since
        auto it = Rows().find(key);
        if (it != Rows().end() && it->second.user == user && it->second.extra == extra && it->second.stored == stored)
            return;
    }
    rankParses.fetch_add(1, std::memory_order_relaxed);
    const q::EditRank rank = Rank(extra);
    std::lock_guard<std::mutex> guard(rowsLock);
    if (gen != generation.load()) return;  // EX-SQ5: switched OFF while this read was parsed
    if (Gone().count(key)) return;  // Codex review-lows r2 #1: deleted while this read was parsed
    auto it = Rows().find(key);
    if (it != Rows().end() && q::OlderEdit(rank, it->second.rank)) return;  // X1-02: a late read of an earlier edit
    if (it == Rows().end()) {
        if (Rows().size() >= kMaxRows) {  // oldest first
            Rows().erase(Order().front());
            Order().pop_front();
        }
        Order().push_back(key);
        it = Rows().emplace(key, SourceRow{}).first;
    }
    it->second = {std::move(stored), std::move(extra), user, rank};
}

// Deep review L7 (12/04): a remembered source that is no longer a text (deleted for
// everyone: a deleted type) is forgotten, so the reply's quote line goes back to the
// app's own text instead of the last edit seen before the deletion.
// Codex review-lows r1 #1: the key is also marked gone, so a late read that started
// before the deletion cannot remember it again and Decide leaves that quote to the app
// even when the app's own source cache still holds the edited text (bounded, 1024).
[[maybe_unused]] bool IsGone(const h::RowKey &key) {  // host tests
    std::lock_guard<std::mutex> guard(rowsLock);
    return Gone().count(key) != 0;
}
std::deque<h::RowKey> &GoneOrder() {
    static std::deque<h::RowKey> *order = new std::deque<h::RowKey>;
    return *order;
}
// markAlways: the live event (a known deletion of this message) marks the key even when
// F36 never remembered it, so the app's own cache cannot bring its edits back (r2 #1).
// A room read marks only a remembered key (every deleted row passes through there).
bool Forget(const h::RowKey &key, bool markAlways = false) {
    std::lock_guard<std::mutex> guard(rowsLock);
    auto it = Rows().find(key);
    if (it == Rows().end() && !markAlways) return false;
    if (!Gone().count(key)) {
        if (Gone().size() >= 1024) {  // bounded: the oldest mark goes (r2 #1: not all of them)
            const h::RowKey &old = GoneOrder().front();
            LostMarks().Add(uint64_t(old.kind), uint64_t(old.chat), uint64_t(old.log));  // EX-SQ6
            Gone().erase(old);
            GoneOrder().pop_front();
        }
        Gone().insert(key);
        GoneOrder().push_back(key);
    }
    if (it == Rows().end()) return true;
    Rows().erase(it);
    auto &order = Order();
    order.erase(std::remove(order.begin(), order.end(), key), order.end());
    return true;
}

// EX-SQ5: the switch went OFF. Edits and deletions are not observed while OFF, so what was
// remembered may be stale when it comes back ON in this run: drop it, refuse reads begun
// before, and stop trusting the app's own source cache alone for the rest of the run
// (a source deleted while OFF may still sit there with its last edit). Deleted marks stay.
void DropRemembered() {
    std::lock_guard<std::mutex> guard(rowsLock);
    ++generation;
    cacheUntrusted = true;
    Rows().clear();
    Order().clear();
}

bool EditedExtra(std::string_view extra) {
    return !extra.empty() && extra.size() <= h::kMaxExtraBytes &&
           (extra.find("\"modifyHistory\"") != std::string_view::npos || extra.find("\"revision\"") != std::string_view::npos);
}

// svc.sql_text provider for column 12: observe only, never replace.
bool Observe(void *stmt, int column, std::string *) {
    if (column != h::kColExtra) return false;
    const uint64_t gen = Generation();  // before On(): EX-SQ5
    if (!On()) return false;
    const sqltext::Api &a = sqltext::Original();
    if (!a.readOnly(stmt) || a.count(stmt) != 41) return false;
    const int kind = sqltext::CachedRoomReadKind(a, stmt);  // deep review L3
    if (kind < 0) return false;
    const long long type = a.int64(stmt, h::kColType);  // the stored (native) type, never F12's projection
    if (type != 1) {
        if ((type & 0x4000) != 0) {  // L7: a deleted row (deleted type family)
            const h::RowKey gone{kind, a.int64(stmt, h::kColChat), a.int64(stmt, h::kColLog)};
            if (gone.Valid() && Forget(gone)) LogOnce("F36.forget", {{"f", "F36"}, {"ev", "forget"}, {"ok", true}});
        }
        return false;
    }
    const std::string_view extra = Column(stmt, h::kColExtra);
    if (!EditedExtra(extra)) return false;
    const std::string_view stored = Column(stmt, h::kColMessage);
    const h::RowKey key{kind, a.int64(stmt, h::kColChat), a.int64(stmt, h::kColLog)};
    if (!key.Valid() || stored.empty() || stored.size() > 32768) return false;
    Remember(key, std::string(stored), std::string(extra), a.int64(stmt, h::kColUser), gen);
    return false;  // the app keeps its bytes
}

// ---- main-thread decision ----
NSString *Plain(int kind, int64_t user, NSString *stored) {
    if (!stored.length) return nil;
    if (kind == 1) return stored;
    if (user <= 0) return nil;
    @try {
        id plain = decryptImp(cryptoClass, decryptSel, @(user), stored);
        return [plain isKindOfClass:NSString.class] && [(NSString *)plain length] ? plain : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

std::string UTF8(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    return d ? std::string(static_cast<const char *>(d.bytes), d.length) : std::string();
}

id JSONObject(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!d.length || d.length > h::kMaxExtraBytes) return nil;
    @try {
        return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

bool Integer(id value, int64_t *out) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return false;
    const char *t = [(NSNumber *)value objCType];
    if (!t || t[1] || !std::strchr("cCsSiIlLqQ", t[0])) return false;
    *out = [(NSNumber *)value longLongValue];
    return true;
}

struct Record {
    int kind = -1;
    int64_t chat = 0, log = 0, user = 0;
    NSString *message = nil, *attachment = nil, *extra = nil;
};

bool ReadRecord(id model, Record *r) {
    int64_t facts[4] = {};
    void *texts[3] = {};
    if (!model || !KTCV2F36Record((__bridge const void *)model, facts, texts)) return false;
    r->kind = int(facts[0]);
    r->chat = facts[1];
    r->log = facts[2];
    r->user = facts[3];
    r->message = (__bridge_transfer NSString *)texts[0];
    r->attachment = (__bridge_transfer NSString *)texts[1];
    r->extra = (__bridge_transfer NSString *)texts[2];
    return true;
}

// A reply model's record and the quote stored with it (normal rooms: encrypted with
// the reply's author): src_message and a positive src_logId.
bool Quoted(id reply, Record *r, int64_t *sourceLog, NSString **wire) {
    if (![reply isKindOfClass:replyClass] || !ReadRecord(reply, r) || !r->attachment) return false;
    id parsed = JSONObject(Plain(r->kind, r->user, r->attachment));
    NSDictionary *attachment = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
    *wire = [attachment[@"src_message"] isKindOfClass:NSString.class] ? attachment[@"src_message"] : nil;
    return *wire && Integer(attachment[@"src_logId"], sourceLog) && *sourceLog > 0;
}

// Fill the source side (current text, provenance) from extraInfo.
void Provenance(int kind, int64_t user, NSString *extra, q::SavedQuote *out) {
    std::vector<h::Revision> revisions;
    const std::string bytes = UTF8(extra);
    const h::ParseStatus status = h::ParseModifyHistory(bytes, &revisions);
    id parsed = JSONObject(extra);
    NSDictionary *info = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
    // Review round 2 B6: presence from the decoded object; an empty array is "present,
    // parsed, nothing earlier" (the raw parser reports it as NoHistory); anything else
    // present but unparsed is invalid.
    const bool present = info[@"modifyHistory"] != nil;
    const bool emptyArray = [info[@"modifyHistory"] isKindOfClass:NSArray.class] &&
                            [(NSArray *)info[@"modifyHistory"] count] == 0;
    q::SetHistoryState(out, present, status == h::ParseStatus::Ok, emptyArray);
    if (present && status == h::ParseStatus::Ok) {
        for (const h::Revision &r : revisions) {
            const auto text = h::Plain(r, [&](const h::Revision &item) -> std::optional<std::string> {
                NSString *source = [[NSString alloc] initWithBytes:item.message.data() length:item.message.size()
                                                          encoding:NSUTF8StringEncoding];
                NSString *plain = source ? Plain(kind, user, source) : nil;
                return plain ? std::optional<std::string>(UTF8(plain)) : std::nullopt;
            });
            if (text) out->priors.push_back(*text);
        }
    }
    int64_t revision = 0;
    if (Integer(info[@"revision"], &revision) && revision >= INT32_MIN && revision <= INT32_MAX)
        out->revision = int32_t(revision);
}

NSString *Decide(const void *object, NSString *native) {
    if (!On()) return nil;
    Record r;
    int64_t sourceLog = 0;
    NSString *wire = nil;
    if (!Quoted((__bridge id)object, &r, &sourceLog, &wire)) return nil;
    if (![native isEqualToString:wire]) return nil;  // only the exact stored quote, never a media summary
    q::SavedQuote quote;
    quote.wire = UTF8(wire);
    // The app's own source cache (EX-SQ2: none is fine).
    Record cache;
    id cached = (__bridge_transfer id)KTCV2F36SourceCache(object);
    const bool haveCache = ReadRecord(cached, &cache) && cache.kind == r.kind && cache.chat == r.chat && cache.log == sourceLog;
    NSString *cacheText = haveCache ? Plain(cache.kind, cache.user, cache.message) : nil;
    if (cacheText) quote.peerCache = UTF8(cacheText);
    // The source row: the observed room read, else the cache. A deleted source (L7) leaves
    // the quote to the app; checked under the same lock as the row read (r2 #1).
    SourceRow row;
    bool haveRow = false;
    const char *unsafe = nullptr;
    {
        std::lock_guard<std::mutex> guard(rowsLock);
        if (Gone().count(h::RowKey{r.kind, r.chat, sourceLog})) return nil;
        // EX-SQ6: a deleted mark the bounded set dropped (or a key that may be one) is still
        // treated as deleted.
        if (LostMarks().MayContain(uint64_t(r.kind), uint64_t(r.chat), uint64_t(sourceLog))) unsafe = "lost_mark";
        auto it = Rows().find(h::RowKey{r.kind, r.chat, sourceLog});
        if (it != Rows().end()) { row = it->second; haveRow = true; }
        else if (!unsafe && cacheUntrusted && haveCache) unsafe = "cache_after_off";  // EX-SQ5
    }
    if (unsafe) {
        LogOnce(unsafe[0] == 'l' ? "F36.lost_mark" : "F36.cache_after_off",
                {{"f", "F36"}, {"ev", "quote"}, {"ok", false}, {"reason", unsafe}});
        return nil;
    }
    NSString *stored = nil, *extra = nil;
    int64_t user = 0;
    if (haveRow) {
        stored = [[NSString alloc] initWithBytes:row.stored.data() length:row.stored.size() encoding:NSUTF8StringEncoding];
        extra = [[NSString alloc] initWithBytes:row.extra.data() length:row.extra.size() encoding:NSUTF8StringEncoding];
        user = row.user;
    } else if (haveCache) {
        stored = cache.message;
        extra = cache.extra;
        user = cache.user;
    }
    NSString *current = Plain(r.kind, user, stored);
    if (!current || !extra) return nil;
    quote.current = UTF8(current);
    Provenance(r.kind, user, extra, &quote);
    const q::SavedRefusal refusal = q::CheckSavedQuote(quote);
    if (decideLogs.fetch_add(1, std::memory_order_relaxed) < 32)  // reason codes only (C7)
        Log({{"f", "F36"}, {"ev", "quote"}, {"ok", refusal == q::SavedRefusal::None}, {"state", int(refusal)},
             {"status", haveRow ? 1 : haveCache ? 2 : 0}});
    if (refusal != q::SavedRefusal::None) return nil;
    CountRun("F36");
    return current;
}

// ---- live refresh (source edited while the room is open) ----
std::atomic<unsigned> refreshLogs{0};
unsigned pendingRefresh = 0;  // main thread; bounded like F13's pending checks

void RefreshLog(bool ok, int count, const char *reason) {
    if (refreshLogs.fetch_add(1, std::memory_order_relaxed) < 32)  // counts only (C7)
        Log({{"f", "F36"}, {"ev", "refresh"}, {"ok", ok}, {"count", count}, {"reason", reason}});
}

// Reload only the visible reply rows of `table` whose stored quote names `source`.
void Refresh(UITableView *table, h::RowKey source, bool mayRetry) {
    if (!On() || !table.window) { RefreshLog(false, 0, "window"); return; }
    if (table.dragging || table.decelerating || table.hasUncommittedUpdates) {
        if (mayRetry) {
            __weak UITableView *weak = table;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 180 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                Refresh(weak, source, false);
            });
            return;
        }
        RefreshLog(false, 0, "busy");
        return;
    }
    NSArray<UITableViewCell *> *cells = table.visibleCells;
    if (cells.count > 128) { RefreshLog(false, 0, "cells"); return; }
    NSMutableArray<NSIndexPath *> *rows = [NSMutableArray array];
    for (UITableViewCell *cell in cells) {
        Record r;
        int64_t log = 0;
        NSString *wire = nil;
        if (!Quoted(feed_cell::BubbleMessage(cell), &r, &log, &wire) || r.kind != source.kind || r.chat != source.chat ||
            log != source.log)
            continue;
        NSIndexPath *path = [table indexPathForCell:cell];
        if (path && [table cellForRowAtIndexPath:path] == cell) [rows addObject:path];
    }
    if (!rows.count) { RefreshLog(false, 0, "not_visible"); return; }
    @try {
        [UIView performWithoutAnimation:^{
            [table reloadRowsAtIndexPaths:rows withRowAnimation:UITableViewRowAnimationNone];
        }];
    } @catch (__unused NSException *e) {
        RefreshLog(false, int(rows.count), "reload");
        return;
    }
    RefreshLog(true, int(rows.count), nullptr);
}

// F13 edit event (main thread): keep the source facts current, then refresh.
void OnEdit(const f13::EditEvent &e) {
    if (!On()) return;
    const h::RowKey key{e.kind, e.chat, e.log};
    if ((e.type & 0x4000) != 0) {  // L7: the source became a deleted row (deleted type family): the app's own quote
        if (!key.Valid() || !Forget(key, true)) return;
        LogOnce("F36.forget", {{"f", "F36"}, {"ev", "forget"}, {"ok", true}});
        if (!e.table || pendingRefresh >= 16) return;
        ++pendingRefresh;
        __weak UITableView *weak = e.table;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            --pendingRefresh;
            Refresh(weak, key, true);
        });
        return;
    }
    if (e.type != 1) return;  // other kinds (photo, reply, ...): nothing to remember or forget
    const std::string stored = UTF8(e.stored), extra = UTF8(e.extra);
    if (!key.Valid() || stored.empty() || stored.size() > 32768 || !EditedExtra(extra)) return;
    Remember(key, stored, extra, e.user, Generation());  // main thread, as DropRemembered
    if (!e.table || pendingRefresh >= 16) return;
    ++pendingRefresh;
    __weak UITableView *weak = e.table;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        --pendingRefresh;
        Refresh(weak, key, true);
    });
}

// EX-SQ5: the switch going OFF is seen even when nothing calls On() meanwhile. queue:nil
// and one main-thread check per burst, as F03 (a mainQueue observer froze launch, 12/03).
std::atomic<bool> switchPending{false};
void WatchSwitch() {
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *) {
        if (!seenOn.load(std::memory_order_relaxed) || switchPending.exchange(true)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            switchPending.store(false);
            (void)On();  // OFF now: drops what was remembered
        });
    }];
}

bool Gate(const void *object) {
    return On() && NSThread.isMainThread && object && [(__bridge id)object isKindOfClass:replyClass];
}

const char *Resolve() {
    // The type of saved_quote.fields.reply_message: TalkAppBase on 26.x, KakaoTalk on
    // 25.11.3 (iOS 16; the same class, its descriptor pinned by that row).
    replyClass = objc_lookUpClass("_TtC11TalkAppBase12ReplyMessage") ?: objc_lookUpClass("_TtC9KakaoTalk12ReplyMessage");
    const Site &decrypt = gen::kSites[gen::kSite_history_crypto_decrypt];
    cryptoClass = objc_lookUpClass(decrypt.cls);
    decryptSel = sel_registerName(decrypt.selector);
    Method dm = cryptoClass ? class_getClassMethod(cryptoClass, decryptSel) : nullptr;
    if (!replyClass || !dm) return "classes";
    decryptImp = reinterpret_cast<CryptFn>(method_getImplementation(dm));
    return nullptr;
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F36(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F36")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    // 26.x outlined helpers of the quote text getter that 25.11.3 (iOS 16) inlines: all
    // verify (Ready) or are all placeholders (Absent); a half set stops F36 before any hook.
    // On 25.11.3 that code lies inside the verified range of saved_quote.view.quote_text_getter
    // and abi.json's guards for the getter are that version's own (decisions "abi:").
    const uint16_t outlined[] = {gen::kSite_saved_quote_abi_result_move, gen::kSite_saved_quote_abi_retain_x19,
                                 gen::kSite_saved_quote_abi_release_x22, gen::kSite_saved_quote_abi_release_x19,
                                 gen::kSite_saved_quote_abi_release_x20, gen::kSite_saved_quote_abi_release_x21,
                                 gen::kSite_saved_quote_abi_inner_result, gen::kSite_saved_quote_abi_inner_call};
    const char *variantWhy = nullptr;
    if (CheckVariant(outlined, sizeof(outlined) / sizeof(outlined[0]), &variantWhy) == VariantState::Bad)
        return {false, variantWhy};
    if (const char *why = Resolve()) return {false, why};
    active = true;  // the observer and the bridge read On() on every call
    if (const InstallOutcome r = sqltext::RegisterText("F36", h::kColExtra, &Observe); !r.ok) {
        active = false;
        return r;
    }
    const InstallOutcome r = abi::HookSwiftOptionalStringGetter(gen::kSite_saved_quote_view_quote_text_getter,
                                                                {&Gate, &Decide});
    if (!r.ok) {
        active = false;  // the observer then records nothing (On() is false)
        return r;
    }
    // The live refresh needs F13's edit events; without them the line still
    // refreshes on reconfiguration (reopened room), so this is not a failure.
    WatchSwitch();
    const InstallOutcome live = f13::AddEditListener(&OnEdit);
    Log({{"f", "F36"}, {"ev", "live"}, {"ok", live.ok}, {"reason", live.reason}});
    return r;
}
