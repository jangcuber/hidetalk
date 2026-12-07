// svc.sql_text API (SPEC F12·F13 SQL read route, C9). One owner for the SQLCipher
// column hooks so features never hook the same C function twice (IPA static
// sites take one target each). Features register an observer for one column of
// statements they positively recognise (F12: the restore filter, then the type
// projection). Nothing is
// hooked until the first registration (fail-closed, zero cost while unused).
#pragma once
#import "KTCV2Runtime.h"
#include <string>
#include <string_view>

namespace ktcv2 { namespace sqltext {

// Original SQLCipher entry points (valid after svc.sql_text installed). The
// statement is an opaque sqlite3_stmt *; these never reach the system libsqlite3.
struct Api {
    const unsigned char *(*text)(void *stmt, int column);
    int (*bytes)(void *stmt, int column);
    long long (*int64)(void *stmt, int column);
    const char *(*sql)(void *stmt);
    int (*count)(void *stmt);
    const char *(*name)(void *stmt, int column);
    int (*readOnly)(void *stmt);
    int (*reset)(void *stmt);  // the original sqlite3_reset (set once the step filter is registered)
};
const Api &Original();

// Observes one text column of statements a feature positively recognises (F13,
// F36). Observation only (C9, EX-HIS6; review M12 2026-12-01): return false; a
// provider that returns true is refused (logged) and the app always reads its own
// bytes. Runs on the database thread, never re-entered on the same thread.
using TextProvider = bool (*)(void *stmt, int column, std::string *out);

// Integer column provider (sqlite3_column_int64): the single C9 exception (F12
// type projection, EX-HIS6). Accepted only for the room read's type column and only
// from the feature whose step filter (EX-DB1 restore) is already registered.
// `native` is the stored value; return true with `*out` to project it. Called for
// every int64 read of `column`, so it must reject cheaply on `native` first.
using Int64Provider = bool (*)(void *stmt, int column, long long native, long long *out);
// Runs before every sqlite3_step while registered (any thread, never re-entered on
// the same thread). Return 0 to step normally, or an SQLite error code to return
// that instead of stepping (a failed rebind must not write).
using StepFilter = int (*)(void *stmt);
// The step filter's owner hears how each statement's execution ends (Codex round 3
// #3: a binding the filter changed must be put back before the app can reuse the
// statement). kStepped: the original step returned `rc`; kReset: right after the
// original sqlite3_reset; kFinalize: right before the original finalize.
enum StepEventKind : int { kStepped = 0, kReset = 1, kFinalize = 2 };
using StepEvent = void (*)(void *stmt, int event, int rc);

InstallOutcome RegisterText(const char *feature, int column, TextProvider provider);
// Order for a projection that the app may write back (F12 EX-DB1): register the
// step filter first, and the int64 provider only after it succeeded.
InstallOutcome RegisterStepFilter(const char *feature, StepFilter filter, StepEvent events = nullptr);
InstallOutcome RegisterInt64(const char *feature, int column, Int64Provider provider);
// ---- svc.sql_query (2026-11-30, F15 EX-UNR1): readonly queries of our own on the
// app's connection, run only from a step observer, i.e. on the thread that is
// stepping the app's statement on that connection (its owner queue). Additive:
// nothing changes for F12/F13 until a feature registers an observer.
struct Query {
    int (*prepare)(void *db, const char *sql, int bytes, void **stmt, const char **tail);  // sqlite3_prepare_v2
    int (*bindInt64)(void *stmt, int index, long long value);
    int (*step)(void *stmt);        // the original step (no observer, no copies)
    long long (*int64)(void *stmt, int column);
    int (*type)(void *stmt, int column);
    int (*finalize)(void *stmt);    // the original finalize
    int (*readOnly)(void *stmt);
    void *(*db)(void *stmt);        // sqlite3_db_handle
    int (*txnState)(void *db, const char *schema);  // sqlite3_txn_state (2 = inside a write transaction)
    const char *(*filename)(void *db, const char *schema);  // sqlite3_db_filename (compared, never logged)
};
// Called before the app's sqlite3_step, never re-entered on the same thread and
// never for our own statements. Must return quickly when it has nothing to do.
using StepObserver = void (*)(void *stmt);
InstallOutcome RegisterStepObserver(const char *feature, StepObserver observer);
// nullptr until svc.sql_query verified its sites and an observer is registered.
const Query *QueryApi();
// The same original functions for the step filter's owner (F12 EX-DB4 row check):
// valid once svc.sql_query verified its sites and the step filter is registered.
// Called only from the step filter, i.e. on the thread stepping that connection.
const Query *FilterQueryApi();

// ---- EX-DEL6 (2026-12-01 decision B, SPEC C10 exception 4): one prepare
// rewriter (F12 only). Called for every sqlite3_prepare_v2/v3 of the app (any thread,
// never re-entered on the same thread) with the SQL bytes the app passed (at most 1
// KiB, up to its NUL or its byte count); return true with a replacement to prepare
// instead. The service prepares it with the original function and uses it only when
// it is one read-only statement with no tail whose 32 result columns are the message
// table's reviewed layout (core gallery::ColumnsOk); otherwise (or when false) the
// app's own SQL is prepared unchanged. svc.sql_query keeps the original prepare.
// `accepted` is told about each replacement statement the app received, `gone` about
// every finalized statement (so a reused pointer is never mistaken for ours).
using PrepareRewrite = bool (*)(void *db, const char *sql, size_t length, std::string *replacement);
using StatementNote = void (*)(void *stmt);
InstallOutcome RegisterPrepareRewriter(const char *feature, PrepareRewrite rewrite, StatementNote accepted,
                                       StatementNote gone);

}}  // namespace ktcv2::sqltext
