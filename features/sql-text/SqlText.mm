// svc.sql_text: SQLCipher column_text/bytes/int64 and step/reset/finalize behind
// one service (SqlText.h). Text columns are observed only (F13, F36); F12 adds the
// step filter (EX-DB1 restore before a write steps) and then the int64 type
// projection, the single C9 exception. The general text-bind replacement entry was
// removed (review M12, 2026-12-01: no caller, outside the exception). svc.sql_query
// (F15) adds a step observer on the same step hook and runs readonly queries through
// the original step/finalize; it never adds a hook of its own.
//
// Install verifies every site (C2). Hooks go on at the first registration, in an
// order where a partial failure changes nothing: lifetime hooks first
// (step/reset/finalize), then bytes, then text.
#import "SqlText.h"
#include <atomic>
#include <algorithm>
#include <cstring>
#include <mutex>
#include "../../core/gallery_query.hpp"
#include "../../core/history_guard.hpp"

namespace ktcv2 { namespace sqltext {
namespace {
using TextFn = const unsigned char *(*)(void *, int);
using BytesFn = int (*)(void *, int);
using StmtFn = int (*)(void *);
using Int64Fn = long long (*)(void *, int);

Api api{};
TextFn originalText = nullptr;
BytesFn originalBytes = nullptr;
StmtFn originalStep = nullptr, originalReset = nullptr, originalFinalize = nullptr;
Int64Fn originalInt64 = nullptr;
bool verified = false, lifetimeOn = false, textOn = false, int64On = false;

constexpr size_t kMaxProviders = 4;
struct Provider { int column; TextProvider fn; };
Provider providers[kMaxProviders];
std::atomic<size_t> providerCount{0};
std::atomic<StepFilter> stepFilter{nullptr};
std::atomic<StepEvent> stepEvents{nullptr};
const char *stepOwner = "";  // the feature whose restore filter is installed
struct IntProvider { int column; Int64Provider fn; };
IntProvider intProviders[kMaxProviders];
std::atomic<size_t> intProviderCount{0};
thread_local bool inStepFilter = false, inIntProvider = false;

std::mutex copyLock;
core::history::StatementCopies &Copies() {
    static auto *copies = new core::history::StatementCopies(256);  // first use, never destroyed
    return *copies;
}
std::atomic<size_t> liveCopies{0};
thread_local bool inProvider = false;
thread_local bool inObserver = false;
std::atomic<StepObserver> stepObserver{nullptr};
Query query{};
bool queryVerified = false;
// Codex round 4 D12: the query table is published to app worker threads once; entries
// that change later (the original prepare after F12's prepare hook, the original int64
// after F12's int64 hook) are stable wrappers over atomic slots, never rewritten.
using QueryPrepareFn = int (*)(void *, const char *, int, void **, const char **);
using QueryInt64Fn = long long (*)(void *, int);
std::atomic<QueryPrepareFn> queryPrepareSlot{nullptr};
std::atomic<QueryInt64Fn> queryInt64Slot{nullptr};
int QueryPrepare(void *db, const char *sql, int bytes, void **stmt, const char **tail) {
    return queryPrepareSlot.load(std::memory_order_acquire)(db, sql, bytes, stmt, tail);
}
long long QueryInt64(void *stmt, int column) { return queryInt64Slot.load(std::memory_order_acquire)(stmt, column); }
std::atomic<bool> queryReady{false};

TextProvider ProviderFor(int column) {
    const size_t n = providerCount.load(std::memory_order_acquire);
    for (size_t i = 0; i < n; ++i)
        if (providers[i].column == column) return providers[i].fn;
    return nullptr;
}

// Runs the column's observer. Observation only (C9, EX-HIS6; review M12
// 2026-12-01): a provider that asks to replace the value is refused and the app
// always reads its own bytes, so this returns nullptr. The F12 type projection is
// the one documented exception and goes through RegisterInt64, not here.
const std::string *Copy(void *stmt, int column) {
    TextProvider fn = ProviderFor(column);
    if (!fn || !stmt || inProvider) return nullptr;
    inProvider = true;
    std::string out;
    const bool asked = fn(stmt, column, &out);
    inProvider = false;
    if (asked) LogOnce("sql_text.replace", {{"ev", "sql_text"}, {"ok", false}, {"reason", "replace_refused"}});
    return nullptr;
}

void Drop(void *stmt) {
    if (liveCopies.load(std::memory_order_acquire) == 0) return;
    std::lock_guard<std::mutex> guard(copyLock);
    Copies().Drop(reinterpret_cast<uintptr_t>(stmt));
    liveCopies.store(Copies().Size(), std::memory_order_release);
}

const unsigned char *Text(void *stmt, int column) {
    const unsigned char *native = originalText(stmt, column);
    const std::string *copy = native ? Copy(stmt, column) : nullptr;
    return copy ? reinterpret_cast<const unsigned char *>(copy->c_str()) : native;
}
// No value conversion before the provider has matched the statement's shape:
// sqlite3_column_text on a BLOB/number converts it in place and can invalidate a
// pointer the app already took with sqlite3_column_blob. The provider checks the
// SQL, column count/names and read-only flag first and reads values (and sees a
// NULL message) only for its own statements.
int Bytes(void *stmt, int column) {
    if (ProviderFor(column))
        if (const std::string *copy = Copy(stmt, column)) return int(copy->size());
    return originalBytes(stmt, column);
}
// The bytes of the current row live until the statement moves on.
int Step(void *stmt) {
    if (StepObserver observer = stepObserver.load(std::memory_order_acquire); observer && !inObserver && !inProvider) {
        inObserver = true;
        observer(stmt);
        inObserver = false;
    }
    Drop(stmt);
    if (StepFilter filter = stepFilter.load(std::memory_order_acquire); filter && !inStepFilter) {
        inStepFilter = true;
        const int rc = filter(stmt);
        inStepFilter = false;
        if (rc) return rc;
    }
    const int rc = originalStep(stmt);
    if (StepEvent events = stepEvents.load(std::memory_order_acquire)) events(stmt, kStepped, rc);
    return rc;
}

long long Int64(void *stmt, int column) {
    const long long native = originalInt64(stmt, column);
    if (inIntProvider) return native;
    const size_t n = intProviderCount.load(std::memory_order_acquire);
    for (size_t i = 0; i < n; ++i) {
        if (intProviders[i].column != column) continue;
        inIntProvider = true;
        long long out = native;
        const bool replace = intProviders[i].fn(stmt, column, native, &out);
        inIntProvider = false;
        if (!replace) return native;
        if (!core::history::C9ProjectionAllowed(column, native, out)) {  // M4 round 2 B10: enforced here
            LogOnce("sql_text.int64_refused", {{"ev", "sql_int64"}, {"ok", false}, {"reason", "c9_value"}});
            return native;
        }
        return out;
    }
    return native;
}
int Reset(void *stmt) {
    Drop(stmt);
    const int rc = originalReset(stmt);
    if (StepEvent events = stepEvents.load(std::memory_order_acquire)) events(stmt, kReset, rc);
    return rc;
}
std::atomic<StatementNote> statementGone{nullptr};
int Finalize(void *stmt) {
    Drop(stmt);
    if (StepEvent events = stepEvents.load(std::memory_order_acquire)) events(stmt, kFinalize, 0);
    if (StatementNote gone = statementGone.load(std::memory_order_acquire)) gone(stmt);
    return originalFinalize(stmt);
}

// ---- EX-DEL6 prepare rewrite (F12 only) ----
using Prepare2Fn = int (*)(void *, const char *, int, void **, const char **);
using Prepare3Fn = int (*)(void *, const char *, int, unsigned, void **, const char **);
Prepare2Fn originalPrepare2 = nullptr;
Prepare3Fn originalPrepare3 = nullptr;
std::atomic<PrepareRewrite> prepareRewrite{nullptr};
std::atomic<StatementNote> statementAccepted{nullptr};
thread_local bool inRewrite = false;

template <typename Native>
int PrepareCommon(void *db, const char *sql, int length, void **stmt, const char **tail, const Native &native) {
    PrepareRewrite rewrite = prepareRewrite.load(std::memory_order_acquire);
    if (!rewrite || inRewrite || !db || !sql || !stmt) return native(sql, length, stmt, tail);
    // At most 1 KiB of SQL (the viewer page is ~250 bytes): up to the NUL, or up to the
    // byte count the app passed (Codex round 3 #16: nByte == strlen is valid input),
    // never reading past either.
    const size_t bound = length < 0 ? 1025 : std::min<size_t>(size_t(length), 1025);
    const size_t used = strnlen(sql, bound);
    if (used == 0 || used > 1024) return native(sql, length, stmt, tail);
    struct Scope { Scope() { inRewrite = true; } ~Scope() { inRewrite = false; } } scope;
    std::string replacement;
    if (!rewrite(db, sql, used, &replacement) || replacement.empty()) return native(sql, length, stmt, tail);
    void *candidate = nullptr;
    const char *candidateTail = nullptr;
    const int rc = native(replacement.c_str(), -1, &candidate, &candidateTail);
    bool layout = rc == 0 && candidate && api.count(candidate) == 32;
    if (layout) {  // Codex round 3 #10: the reviewed column names and order, not only the count
        const char *names[32];
        for (int k = 0; k < 32; ++k) names[k] = api.name(candidate, k);
        layout = core::gallery::ColumnsOk(32, names);
    }
    if (rc != 0 || !candidate || !api.readOnly(candidate) || !layout || !candidateTail || *candidateTail) {
        if (candidate) originalFinalize(candidate);
        LogOnce("sql_text.rewrite_refused", {{"ev", "sql_prepare"}, {"ok", false}, {"reason", "candidate"}});
        return native(sql, length, stmt, tail);
    }
    *stmt = candidate;
    if (tail) *tail = sql + used;
    if (StatementNote note = statementAccepted.load(std::memory_order_acquire)) note(candidate);
    return 0;
}

int Prepare2(void *db, const char *sql, int length, void **stmt, const char **tail) {
    return PrepareCommon(db, sql, length, stmt, tail, [&](const char *q, int n, void **s, const char **t) {
        return originalPrepare2(db, q, n, s, t);
    });
}
int Prepare3(void *db, const char *sql, int length, unsigned flags, void **stmt, const char **tail) {
    return PrepareCommon(db, sql, length, stmt, tail, [&](const char *q, int n, void **s, const char **t) {
        return originalPrepare3(db, q, n, flags, s, t);
    });
}

// Hooks one site with the live slot its replacement reads (the engine publishes the
// original there before the hook is reachable, review H3). `on` records success per
// hook, so a retry after a partial failure never hooks an installed site again
// (review H4: that would save our own replacement as the original).
template <typename Fn>
const char *Hook(uint16_t site, void *replacement, Fn *original, bool *on) {
    if (*on) return nullptr;
    const InstallOutcome r = HookFunction(site, replacement, reinterpret_cast<void **>(original));
    if (!r.ok) return r.reason ? r.reason : "hook";
    *on = true;
    return nullptr;
}

bool stepOn = false, resetOn = false, finalizeOn = false, bytesOn = false, textHookOn = false, prepare2On = false,
     prepare3On = false;

const char *EnableLifetime() {
    if (lifetimeOn) return nullptr;
    if (!verified) return "service";
    const char *why = Hook(gen::kSite_sql_step, reinterpret_cast<void *>(&Step), &originalStep, &stepOn);
    if (!why) why = Hook(gen::kSite_sql_reset, reinterpret_cast<void *>(&Reset), &originalReset, &resetOn);
    if (!why) why = Hook(gen::kSite_sql_finalize, reinterpret_cast<void *>(&Finalize), &originalFinalize, &finalizeOn);
    if (why) return why;  // the hooks that did go on only drop (absent) copies
    lifetimeOn = true;
    return nullptr;
}

const char *EnableText() {
    if (textOn) return nullptr;
    if (!verified) return "service";
    const char *why = EnableLifetime();
    if (why) return why;
    why = Hook(gen::kSite_sql_column_bytes, reinterpret_cast<void *>(&Bytes), &originalBytes, &bytesOn);
    if (!why) why = Hook(gen::kSite_sql_column_text, reinterpret_cast<void *>(&Text), &originalText, &textHookOn);
    if (why) return why;
    api.text = originalText;
    api.bytes = originalBytes;
    textOn = true;
    return nullptr;
}
}  // namespace

const Api &Original() { return api; }

InstallOutcome RegisterText(const char *feature, int column, TextProvider provider) {
    if (!provider || column < 0) return {false, "argument"};
    if (const char *why = EnableText()) return {false, why};
    const size_t n = providerCount.load(std::memory_order_acquire);
    if (n >= kMaxProviders || ProviderFor(column)) return {false, "provider_taken"};
    providers[n] = {column, provider};
    providerCount.store(n + 1, std::memory_order_release);
    Log({{"f", feature}, {"ev", "sql_text"}, {"ok", true}});
    return {true, nullptr};
}

const Query *QueryApi() { return queryReady.load(std::memory_order_acquire) ? &query : nullptr; }
std::atomic<bool> filterQueryReady{false};
const Query *FilterQueryApi() { return filterQueryReady.load(std::memory_order_acquire) ? &query : nullptr; }

InstallOutcome RegisterPrepareRewriter(const char *feature, PrepareRewrite rewrite, StatementNote accepted,
                                       StatementNote gone) {
    if (!rewrite || !accepted || !gone) return {false, "argument"};
    if (!verified) return {false, "service"};
    if (!feature || std::strcmp(feature, core::history::kC9ProjectionOwner)) return {false, "c10_exception"};  // F12 only
    if (prepareRewrite.load(std::memory_order_acquire)) return {false, "rewriter_taken"};
    // The prepare sites are optional for the service (Codex full N10/N11): verified here,
    // so a mismatch disables only the viewer rewrite, never the column hooks.
    for (uint16_t site : {gen::kSite_sql_prepare_v2, gen::kSite_sql_prepare_v3}) {
        const char *why = nullptr;
        if (!VerifySite(site, &why)) return {false, why ? why : "prepare_site"};
    }
    if (const char *why = EnableLifetime()) return {false, why};  // finalize notes before any rewrite
    statementGone.store(gone, std::memory_order_release);
    statementAccepted.store(accepted, std::memory_order_release);
    const char *why = Hook(gen::kSite_sql_prepare_v2, reinterpret_cast<void *>(&Prepare2), &originalPrepare2, &prepare2On);
    if (!why) why = Hook(gen::kSite_sql_prepare_v3, reinterpret_cast<void *>(&Prepare3), &originalPrepare3, &prepare3On);
    if (why) return {false, why};  // hooks that did go on see no rewriter and prepare natively
    // Codex round 3 #14: svc.sql_query's own SELECTs keep the original function (EX-UNR4),
    // not our hook at the same address.
    if (queryVerified) queryPrepareSlot.store(reinterpret_cast<QueryPrepareFn>(originalPrepare2), std::memory_order_release);
    prepareRewrite.store(rewrite, std::memory_order_release);
    Log({{"f", feature}, {"ev", "sql_prepare"}, {"ok", true}});
    return {true, nullptr};
}

InstallOutcome RegisterStepObserver(const char *feature, StepObserver observer) {
    if (!observer) return {false, "argument"};
    if (!queryVerified) return {false, "service"};
    if (stepObserver.load(std::memory_order_acquire)) return {false, "observer_taken"};
    if (const char *why = EnableLifetime()) return {false, why};
    query.step = reinterpret_cast<int (*)(void *)>(originalStep);
    query.finalize = reinterpret_cast<int (*)(void *)>(originalFinalize);
    queryReady.store(true, std::memory_order_release);
    stepObserver.store(observer, std::memory_order_release);
    Log({{"f", feature}, {"ev", "sql_query"}, {"ok", true}});
    return {true, nullptr};
}

InstallOutcome RegisterStepFilter(const char *feature, StepFilter filter, StepEvent events) {
    if (!filter) return {false, "argument"};
    if (!verified) return {false, "service"};
    // Codex full M12: the write-step filter can stop an app write; only the C9
    // projection owner (F12, EX-DB1) may install it.
    if (!feature || std::strcmp(feature, core::history::kC9ProjectionOwner)) return {false, "c9_exception"};
    if (stepFilter.load(std::memory_order_acquire)) return {false, "step_taken"};
    if (const char *why = EnableLifetime()) return {false, why};
    api.reset = originalReset;  // the filter's owner may reset a finished statement itself (#3)
    if (queryVerified) {  // the owner's row check reads with the originals (EX-DB4)
        query.step = reinterpret_cast<int (*)(void *)>(originalStep);
        query.finalize = reinterpret_cast<int (*)(void *)>(originalFinalize);
        filterQueryReady.store(true, std::memory_order_release);
    }
    stepEvents.store(events, std::memory_order_release);
    stepOwner = feature ? feature : "";
    stepFilter.store(filter, std::memory_order_release);
    Log({{"f", feature}, {"ev", "sql_step"}, {"ok", true}});
    return {true, nullptr};
}

InstallOutcome RegisterInt64(const char *feature, int column, Int64Provider provider) {
    if (!provider || column < 0) return {false, "argument"};
    if (!verified) return {false, "service"};
    // The single C9 exception (EX-HIS6, F12): only the room read's type column, and
    // only after that feature's EX-DB1 restore filter is in place (review M12).
    if (column != core::history::kColType || !stepFilter.load(std::memory_order_acquire) ||
        !feature || std::strcmp(feature, stepOwner) || std::strcmp(feature, core::history::kC9ProjectionOwner))
        return {false, "c9_exception"};
    const size_t n = intProviderCount.load(std::memory_order_acquire);
    for (size_t i = 0; i < n; ++i)
        if (intProviders[i].column == column) return {false, "provider_taken"};
    if (n >= kMaxProviders) return {false, "provider_taken"};
    intProviders[n] = {column, provider};
    if (!int64On) {
        bool hooked = false;
        if (const char *why = Hook(gen::kSite_sql_column_int64, reinterpret_cast<void *>(&Int64), &originalInt64, &hooked))
            return {false, why};
        api.int64 = originalInt64;  // our own reads never come back through the provider
        queryInt64Slot.store(originalInt64, std::memory_order_release);  // nor the readonly query (svc.sql_query)
        int64On = true;
    }
    intProviderCount.store(n + 1, std::memory_order_release);
    Log({{"f", feature}, {"ev", "sql_int64"}, {"ok", true}});
    return {true, nullptr};
}

}}  // namespace ktcv2::sqltext

extern "C" ktcv2::InstallOutcome KTCV2Install_SqlText(void) {
    using namespace ktcv2;
    using namespace ktcv2::sqltext;
    const Node &node = gen::kNodes[NodeIndex("svc.sql_text")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    api.text = reinterpret_cast<decltype(api.text)>(SiteFunction(gen::kSite_sql_column_text));
    api.bytes = reinterpret_cast<decltype(api.bytes)>(SiteFunction(gen::kSite_sql_column_bytes));
    api.int64 = reinterpret_cast<decltype(api.int64)>(SiteFunction(gen::kSite_sql_column_int64));
    api.sql = reinterpret_cast<decltype(api.sql)>(SiteFunction(gen::kSite_sql_statement_sql));
    api.count = reinterpret_cast<decltype(api.count)>(SiteFunction(gen::kSite_sql_column_count));
    api.name = reinterpret_cast<decltype(api.name)>(SiteFunction(gen::kSite_sql_column_name));
    api.readOnly = reinterpret_cast<decltype(api.readOnly)>(SiteFunction(gen::kSite_sql_stmt_readonly));
    if (!api.text || !api.bytes || !api.int64 || !api.sql || !api.count || !api.name || !api.readOnly)
        return {false, "functions"};
    verified = true;
    return {true, nullptr};
}

// svc.sql_query: verifies the four call-only C API sites (exported SQLCipher
// symbols, SHA) on top of svc.sql_text. Never hooks; the step observer goes on
// only when a feature registers one (RegisterStepObserver).
extern "C" ktcv2::InstallOutcome KTCV2Install_SqlQuery(void) {
    using namespace ktcv2;
    using namespace ktcv2::sqltext;
    const Node &node = gen::kNodes[NodeIndex("svc.sql_query")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    if (!verified) return {false, "service"};
    // The original prepare when svc.sql_text already hooked it (F12 EX-DEL6, #14).
    queryPrepareSlot.store(prepare2On ? reinterpret_cast<QueryPrepareFn>(originalPrepare2)
                                      : reinterpret_cast<QueryPrepareFn>(SiteFunction(gen::kSite_sql_call_prepare_v2)),
                           std::memory_order_release);
    query.prepare = &QueryPrepare;
    {   // Optional (Codex round 4 D10/D11): F15's recount needs it, F12's row check does not.
        const char *why = nullptr;
        query.txnState = VerifySite(gen::kSite_sql_call_txn_state, &why)
                             ? reinterpret_cast<decltype(query.txnState)>(SiteFunction(gen::kSite_sql_call_txn_state))
                             : nullptr;
    }
    // Optional (Codex e #9): without a verified sqlite3_db_filename only the home
    // connection itself serves proofs (the original N3 rule); F12 does not need it.
    {
        const char *why = nullptr;
        query.filename = VerifySite(gen::kSite_sql_call_db_filename, &why)
                             ? reinterpret_cast<decltype(query.filename)>(SiteFunction(gen::kSite_sql_call_db_filename))
                             : nullptr;
    }
    query.bindInt64 = reinterpret_cast<decltype(query.bindInt64)>(SiteFunction(gen::kSite_sql_bind_int64));
    query.type = reinterpret_cast<decltype(query.type)>(SiteFunction(gen::kSite_sql_call_column_type));
    query.db = reinterpret_cast<decltype(query.db)>(SiteFunction(gen::kSite_sql_call_db_handle));
    queryInt64Slot.store(api.int64, std::memory_order_release);
    query.int64 = &QueryInt64;
    query.readOnly = api.readOnly;
    if (!query.prepare || !query.bindInt64 || !query.type || !query.db || !query.int64 || !query.readOnly)
        return {false, "functions"};
    queryVerified = true;
    return {true, nullptr};
}
