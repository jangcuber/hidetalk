// runtime/store: tweak-owned revision store (KTCV2Revisions.h). The system
// libsqlite3 is linked by name (two-level namespace), so these calls never reach
// the SQLCipher functions that svc.sql_text hooks.
#import <Foundation/Foundation.h>
#import "KTCV2Revisions.h"
#include <algorithm>
#include <atomic>
#include <dispatch/dispatch.h>
#include <map>
#include <mutex>
#include <sqlite3.h>
#include "../core/revision_merge.hpp"

namespace ktcv2 { namespace revisions {
namespace {
using core::history::Revision;
using core::history::RowKey;
constexpr int kMaxRows = 20000;
constexpr int kPruneEvery = 256;
// Deep review M3 (2026-12-04): Record runs inside the app's SQL read (possibly the main
// thread). New revisions go to the cache at once and are written later on a serial queue,
// all pending rows in one transaction (one commit instead of one per revision).
constexpr int64_t kFlushDelayNs = 150 * int64_t(NSEC_PER_MSEC);
constexpr size_t kMaxPending = 4096;  // beyond this Record writes inline (still one transaction)

// Edge review K1 (2026-12-04): the delayed write is only for the foreground. Once the app
// has left the foreground it can be suspended inside the 150 ms window and later killed
// (no terminate notification), so Record writes at once until the app is active again.
// Unknown at first (launch, or a background launch): treat as not active.
std::atomic<bool> g_foreground{false};

struct Pending {
    RowKey key;
    Revision revision;
    double seen;
};

struct Store {
    std::mutex lock;
    bool enabled = false, failed = false;
    sqlite3 *db = nullptr;
    std::map<RowKey, std::vector<Revision>> cache;
    int insertsSincePrune = 0;
    std::vector<Pending> pending;  // recorded, not yet written (in the cache already)
    bool scheduled = false;
    int transient = 0;         // edge review O2: consecutive temporary errors (busy, full, I/O)
    bool movedAside = false;   // a corrupt file was moved aside once in this process
    bool retrying = false;     // a batch failed temporarily and waits for its retry
    std::string path;          // empty: the app's Application Support file
    FailureSink onFailure = nullptr;
};
Store &S() {
    static Store *store = new Store;  // first use (EX-INS13), never destroyed
    return *store;
}

NSString *Path() {
    if (!S().path.empty()) return @(S().path.c_str());
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                       inDomains:NSUserDomainMask].firstObject;
    return base ? [base.path stringByAppendingPathComponent:@"KakaoTalkCustomizer/MessageRevisions.sqlite"] : nil;
}

void Fail(Store &s, int stage, int rc) {  // caller holds the lock
    if (!s.failed && s.onFailure) s.onFailure(stage, rc);
    s.failed = true;
    s.cache.clear();
    s.pending.clear();
    if (s.db) sqlite3_close_v2(s.db);
    s.db = nullptr;
}

// Edge review O2 (2026-12-04): a busy file, a full disk or an I/O error used to disable the
// store for the whole run and drop the pending revisions. These are temporary: the store
// closes its connection, keeps what is pending and tries again later. Only after
// kMaxTransient errors in a row (no success between) does it give up like before.
constexpr int kMaxTransient = 8;
constexpr int64_t kRetryDelayNs = 2 * int64_t(NSEC_PER_SEC);
bool Transient(int rc) {
    switch (rc & 0xff) {
    case SQLITE_BUSY: case SQLITE_LOCKED: case SQLITE_FULL: case SQLITE_IOERR: case SQLITE_CANTOPEN:
    case SQLITE_NOMEM: case SQLITE_PERM: case SQLITE_READONLY: return true;
    default: return false;
    }
}
bool Corrupt(int rc) { return (rc & 0xff) == SQLITE_CORRUPT || (rc & 0xff) == SQLITE_NOTADB; }

// true: the store is now off (Fail). false: a temporary error; the connection is closed.
bool Trouble(Store &s, int stage, int rc) {
    if (Transient(rc) && ++s.transient <= kMaxTransient) {
        if (s.db) sqlite3_close_v2(s.db);
        s.db = nullptr;
        return false;
    }
    Fail(s, stage, rc);
    return true;
}

// A corrupt file is renamed (never deleted: the user's saved revisions stay on disk for
// recovery) and a new one is created, once per process.
bool MoveAside(Store &s, NSString *path) {
    if (s.movedAside) return false;
    s.movedAside = true;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *stamp = [NSString stringWithFormat:@".corrupt-%lld", (long long)NSDate.date.timeIntervalSince1970];
    bool moved = false;
    for (NSString *suffix in @[@"", @"-wal", @"-shm", @"-journal"]) {
        NSString *from = [path stringByAppendingString:suffix];
        if (![fm fileExistsAtPath:from]) continue;
        moved = [fm moveItemAtPath:from toPath:[[path stringByAppendingString:stamp] stringByAppendingString:suffix]
                             error:nil] || moved;
    }
    return moved;
}

sqlite3 *Open(Store &s) {
    if (!s.enabled || s.failed) return nullptr;
    if (s.db) return s.db;
    NSString *path = Path();
    if (!path) { Fail(s, 1, 0); return nullptr; }
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                                 withIntermediateDirectories:YES
                                                  attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}
                                                       error:&error]) {
        Fail(s, 1, 0);
        return nullptr;
    }
    sqlite3 *db = nullptr;
    int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nullptr);
    if (rc != SQLITE_OK) {
        if (db) sqlite3_close_v2(db);
        if (Corrupt(rc) && MoveAside(s, path)) return Open(s);
        Trouble(s, 2, rc);
        return nullptr;
    }
    s.db = db;
    sqlite3_busy_timeout(db, 200);
    rc = sqlite3_exec(db,
                      "CREATE TABLE IF NOT EXISTS revision(kind INTEGER NOT NULL, chat INTEGER NOT NULL, log INTEGER NOT NULL,"
                      " revision INTEGER NOT NULL, message TEXT NOT NULL, encrypted INTEGER NOT NULL, seen REAL NOT NULL,"
                      " PRIMARY KEY(kind, chat, log, revision));"
                      "CREATE INDEX IF NOT EXISTS revision_seen ON revision(seen);",
                      nullptr, nullptr, nullptr);
    if (rc != SQLITE_OK) {
        if (Corrupt(rc)) {
            sqlite3_close_v2(db);
            s.db = nullptr;
            if (MoveAside(s, path)) return Open(s);
        }
        Trouble(s, 3, rc);
        return nullptr;
    }
    return db;
}

void Bind(sqlite3_stmt *st, const RowKey &k) {
    sqlite3_bind_int64(st, 1, k.kind);
    sqlite3_bind_int64(st, 2, k.chat);
    sqlite3_bind_int64(st, 3, k.log);
}

const std::vector<Revision> *LoadLocked(Store &s, const RowKey &key) {
    if (auto it = s.cache.find(key); it != s.cache.end()) return &it->second;
    sqlite3 *db = Open(s);
    if (!db) return nullptr;
    sqlite3_stmt *st = nullptr;
    int rc = sqlite3_prepare_v2(db, "SELECT revision, message, encrypted FROM revision WHERE kind=? AND chat=? AND log=?"
                                    " ORDER BY revision LIMIT 64", -1, &st, nullptr);
    if (rc != SQLITE_OK) { Trouble(s, 4, rc); return nullptr; }
    Bind(st, key);
    std::vector<Revision> rows;
    while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
        const sqlite3_int64 revision = sqlite3_column_int64(st, 0);
        const unsigned char *text = sqlite3_column_text(st, 1);
        const int length = sqlite3_column_bytes(st, 1);
        if (revision < 0 || revision > INT32_MAX || !text || length <= 0 ||
            size_t(length) > core::history::kMaxItemBytes)
            continue;
        rows.push_back({int32_t(revision), std::string(reinterpret_cast<const char *>(text), size_t(length)),
                        sqlite3_column_int64(st, 2) != 0});
    }
    sqlite3_finalize(st);
    if (rc != SQLITE_DONE) { Trouble(s, 5, rc); return nullptr; }
    // Revisions recorded but not yet written (the cache entry was dropped meanwhile).
    for (const Pending &p : s.pending)
        if (p.key == key && std::none_of(rows.begin(), rows.end(), [&](const Revision &r) { return r.revision == p.revision.revision; }))
            rows.push_back(p.revision);
    std::sort(rows.begin(), rows.end(), [](const Revision &a, const Revision &b) { return a.revision < b.revision; });
    if (s.cache.size() >= 512) s.cache.clear();
    return &(s.cache[key] = std::move(rows));
}

void PruneLocked(Store &s) {
    const std::string sql = "DELETE FROM revision WHERE rowid IN (SELECT rowid FROM revision ORDER BY seen LIMIT "
                            "max(0, (SELECT count(*) FROM revision) - " + std::to_string(kMaxRows) + "))";
    const int rc = sqlite3_exec(s.db, sql.c_str(), nullptr, nullptr, nullptr);
    if (rc != SQLITE_OK) { Trouble(s, 10, rc); return; }
    if (sqlite3_changes(s.db) > 0) s.cache.clear();  // a pruned revision 0 only removes the anchor
}
void ScheduleLocked(Store &s, int64_t delayNs);

// A failed batch: rolled back; a temporary error puts it back in front of what was
// recorded meanwhile and retries later (O2), anything else disables the store.
void BatchFailed(Store &s, std::vector<Pending> &batch, int stage, int rc) {
    if (s.db) sqlite3_exec(s.db, "ROLLBACK", nullptr, nullptr, nullptr);
    if (Trouble(s, stage, rc)) return;
    batch.insert(batch.end(), s.pending.begin(), s.pending.end());
    if (batch.size() > kMaxPending) batch.erase(batch.begin(), batch.begin() + (batch.size() - kMaxPending));
    s.pending.swap(batch);
    s.retrying = true;
    ScheduleLocked(s, kRetryDelayNs);
}

// Writes every pending revision in one transaction (INSERT OR IGNORE). An error rolls the
// batch back (stage 7 insert, 11 begin/commit); see BatchFailed.
void FlushLocked(Store &s) {
    s.scheduled = false;
    if (s.pending.empty()) return;
    std::vector<Pending> batch;
    batch.swap(s.pending);
    if (!Open(s)) {  // off, failed (Fail cleared everything) or a temporary open error
        if (s.enabled && !s.failed) {
            batch.insert(batch.end(), s.pending.begin(), s.pending.end());
            s.pending.swap(batch);
            s.retrying = true;
            ScheduleLocked(s, kRetryDelayNs);
        }
        return;
    }
    int rc = sqlite3_exec(s.db, "BEGIN IMMEDIATE", nullptr, nullptr, nullptr);
    if (rc != SQLITE_OK) { BatchFailed(s, batch, 11, rc); return; }
    sqlite3_stmt *st = nullptr;
    rc = sqlite3_prepare_v2(s.db, "INSERT OR IGNORE INTO revision(kind, chat, log, revision, message, encrypted, seen)"
                                  " VALUES(?,?,?,?,?,?,?)", -1, &st, nullptr);
    if (rc != SQLITE_OK) { BatchFailed(s, batch, 6, rc); return; }
    int inserted = 0;
    for (const Pending &p : batch) {
        sqlite3_reset(st);
        Bind(st, p.key);
        sqlite3_bind_int64(st, 4, p.revision.revision);
        sqlite3_bind_text(st, 5, p.revision.message.data(), int(p.revision.message.size()), SQLITE_TRANSIENT);
        sqlite3_bind_int64(st, 6, p.revision.encrypted ? 1 : 0);
        sqlite3_bind_double(st, 7, p.seen);
        rc = sqlite3_step(st);
        if (rc != SQLITE_DONE) {
            sqlite3_finalize(st);
            BatchFailed(s, batch, 7, rc);
            return;
        }
        inserted += sqlite3_changes(s.db) > 0 ? 1 : 0;
    }
    sqlite3_finalize(st);
    rc = sqlite3_exec(s.db, "COMMIT", nullptr, nullptr, nullptr);
    if (rc != SQLITE_OK) { BatchFailed(s, batch, 11, rc); return; }
    s.transient = 0;
    s.retrying = false;
    s.insertsSincePrune += inserted;
    if (s.insertsSincePrune >= kPruneEvery) { s.insertsSincePrune = 0; PruneLocked(s); }
}

void ScheduleLocked(Store &s, int64_t delayNs) {
    if (s.scheduled || s.pending.empty()) return;
    s.scheduled = true;
    static dispatch_queue_t queue = dispatch_queue_create("ktcv2.revisions", DISPATCH_QUEUE_SERIAL);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayNs), queue, ^{ Flush(); });
}
}  // namespace

void Configure(bool enabled, FailureSink onFailure, const char *path) {
    // Codex review-fixes r1 #2: pending revisions are written when the app leaves the
    // foreground or terminates (a kill inside the 150 ms window can still lose them).
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSString *name in @[@"UIApplicationDidEnterBackgroundNotification", @"UIApplicationWillResignActiveNotification",
                                 @"UIApplicationWillTerminateNotification"])
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil
                                                        usingBlock:^(NSNotification *) {
                                                            g_foreground.store(false);
                                                            Flush();
                                                        }];
        [NSNotificationCenter.defaultCenter addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil
                                                         queue:nil usingBlock:^(NSNotification *) { g_foreground.store(true); }];
        // Configured after the app became active (late first use): read the state once.
        if (NSThread.isMainThread) {
            id app = [NSClassFromString(@"UIApplication") valueForKey:@"sharedApplication"];
            if (app && [[app valueForKey:@"applicationState"] integerValue] == 0) g_foreground.store(true);
        }
    });
    Store &s = S();
    std::lock_guard<std::mutex> guard(s.lock);
    FlushLocked(s);  // M3: what was recorded before is written before the store closes
    s.pending.clear();
    s.enabled = enabled;
    s.failed = false;
    s.onFailure = onFailure;
    s.path = path ? path : "";
    if (s.db) { sqlite3_close_v2(s.db); s.db = nullptr; }
    s.cache.clear();
    // Full audit #6: OFF only closes the store; the saved revisions file is never removed
    // (the legacy 26.10.1 tweak skipped this path; users upgrading with F13 OFF keep them).
}

bool Enabled() {
    Store &s = S();
    std::lock_guard<std::mutex> guard(s.lock);
    return s.enabled && !s.failed;
}

bool Load(const RowKey &key, std::vector<Revision> *out) {
    if (!key.Valid() || !out) return false;
    Store &s = S();
    std::lock_guard<std::mutex> guard(s.lock);
    const std::vector<Revision> *rows = LoadLocked(s, key);
    if (!rows) return false;
    *out = *rows;
    return true;
}

void Record(const RowKey &key, const std::vector<Revision> &revisions) {
    if (!key.Valid() || revisions.empty() || revisions.size() > core::history::kMaxItems) return;
    Store &s = S();
    std::lock_guard<std::mutex> guard(s.lock);
    const std::vector<Revision> *known = LoadLocked(s, key);
    const double now = NSDate.date.timeIntervalSince1970;
    if (!known) {  // O2: a temporary read error still keeps what came in (INSERT OR IGNORE dedups)
        if (!s.enabled || s.failed) return;
        for (const Revision &r : revisions) s.pending.push_back({key, r, now});
        if (!s.retrying && (s.pending.size() >= kMaxPending || !g_foreground.load())) FlushLocked(s);
        else ScheduleLocked(s, kFlushDelayNs);
        return;
    }
    const std::vector<Revision> fresh = core::history::NewRevisions(*known, revisions);
    if (fresh.empty()) return;
    std::vector<Revision> &cached = s.cache[key];
    for (const Revision &r : fresh) {
        if (std::any_of(cached.begin(), cached.end(), [&](const Revision &c) { return c.revision == r.revision; })) continue;
        cached.push_back(r);
        s.pending.push_back({key, r, now});
    }
    std::sort(cached.begin(), cached.end(), [](const Revision &a, const Revision &b) { return a.revision < b.revision; });
    if (cached.size() > core::history::kMaxItems) cached.resize(core::history::kMaxItems);
    // While a temporary error waits for its retry, new revisions join the queue instead of
    // trying (and counting another error) on every edit (review of O2, M-1).
    if (!s.retrying && (s.pending.size() >= kMaxPending || !g_foreground.load())) { FlushLocked(s); return; }
    ScheduleLocked(s, kFlushDelayNs);
}

void Flush() {
    Store &s = S();
    std::lock_guard<std::mutex> guard(s.lock);
    FlushLocked(s);
}

void Forget(const RowKey &key) {
    if (!key.Valid()) return;
    Store &s = S();
    std::lock_guard<std::mutex> guard(s.lock);
    s.cache.erase(key);
    s.pending.erase(std::remove_if(s.pending.begin(), s.pending.end(), [&](const Pending &p) { return p.key == key; }),
                    s.pending.end());
    sqlite3 *db = Open(s);
    if (!db) return;
    sqlite3_stmt *st = nullptr;
    int rc = sqlite3_prepare_v2(db, "DELETE FROM revision WHERE kind=? AND chat=? AND log=?", -1, &st, nullptr);
    if (rc != SQLITE_OK) { Trouble(s, 8, rc); return; }
    Bind(st, key);
    rc = sqlite3_step(st);
    sqlite3_finalize(st);
    if (rc != SQLITE_DONE) Trouble(s, 9, rc);
    else s.transient = 0;
}

}}  // namespace ktcv2::revisions
