// F12 삭제된 메시지 보기 (SPEC F12, EX-DB1, EX-DEL1, C2, C3, C7, C9; the
// documented EX-HIS6 exception, 2026-11-30 decision).
// Over the 600-line aim: the projection, its restore (EX-DB1~3, with the binding
// put-back) and the viewer page (EX-DEL6) share one projected-row registry and its
// lock; splitting them would expose that registry across files. Next split candidate:
// the display-only cell code (EX-DEL2) below "appearance".
// Glue only; decisions are core/deleted_projection (and the EX-DEL1 breaker from
// core/history_live).
//
// The exception: in the exact 41-column room read, a deleted *text* row (stored
// type 16385) reads type 1, so the app builds an ordinary text model from the
// stored body it still has. The body bytes are never changed. Because the app may
// save that model back as a whole row, the EX-DB1 restore (svc.sql_text step
// filter: a whole-row UPDATE of a projected row gets its stored type rebound) is
// installed first; without it nothing is projected (fail closed). Projected cells
// are dimmed and badged "삭제됨" (display only), from a svc.feed_cell display
// callback (the room table's willDisplay is hooked once, by that service).
//
// EX-DEL2 (2026-12-01 decision (나), display only): a row deleted while the
// room is open becomes the app's in-memory DeletedMessage without the room read, so
// it is never projected. The same display callback finds that exact model and draws
// a tweak-owned overlay with the body its record still holds (normal rooms through
// the app's own decryption) over the cell's own views, dimmed and badged. No app
// model, read result, update call or DB value changes (C9; EX-HIS6 not widened).
#import "KTCV2Runtime.h"
#import <UIKit/UIKit.h>
#import "../feed-cell/FeedCell.h"
#import "../sql-text/SqlText.h"
#import "F12Live.h"
#include <algorithm>
#include <pthread.h>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <map>
#include <unistd.h>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <tuple>
#include <strings.h>
#include "../../core/deleted_projection.hpp"
#include "../../runtime/links.hpp"
#include "../../core/gallery_query.hpp"
#include "../../core/history_live.hpp"

extern "C" int32_t KTCV2F12CellRow(const void *cell, int64_t *facts, void **content, void **bubble, void **stored);

namespace {
using namespace ktcv2;
namespace del = ktcv2::core::deleted;
namespace h = ktcv2::core::history;
using CryptFn = id (*)(id, SEL, id, id);
using BindInt64Fn = int (*)(void *, int, long long);
using ExpandedFn = char *(*)(void *);
using FreeFn = void (*)(void *);

bool active = false;
Class cryptoClass = Nil, tableClass = Nil;
SEL decryptSel = nullptr;
CryptFn decryptImp = nullptr;
BindInt64Fn bindInt64 = nullptr;
ExpandedFn expandedSQL = nullptr;
FreeFn freeSQL = nullptr;

std::mutex rowsLock;
del::DeletedRows &Rows() {
    static auto *rows = new del::DeletedRows();  // first use, never destroyed
    return *rows;
}
std::atomic<bool> anyProjected{false};
std::mutex breakerLock;
h::LiveBreaker breaker;
std::atomic<bool> tripped{false};
std::atomic<unsigned> projectLogs{0}, restoreLogs{0};

// Codex re-check 18: every refusal is counted by reason, so the VM run can tally them.
// One line per refusal up to 256 per reason, each with that reason's running count (codes
// only, C7); rebinds have their own budget and never hide a refusal.
std::mutex refuseLock;
std::map<std::string, unsigned> refuseCounts;
// Re-check 19: exact totals. When the app goes to the background, one line per reason with
// its total since launch (beyond the 256 per-refusal lines).
void RefuseSummary() {
    std::map<std::string, unsigned> counts;
    {
        std::lock_guard<std::mutex> g(refuseLock);
        counts = refuseCounts;
    }
    for (const auto &kv : counts)
        Log({{"f", "F12"}, {"ev", "refuse_total"}, {"reason", kv.first.c_str()}, {"count", kv.second}});
}
// EX-DB6: a write let through without the put-back (unknown unique key): status 0, the
// app's own write ran. Counted with the refusals' summary under "skip_<reason>".
void SkipLog(int kind, const char *reason) {
    unsigned n = 0;
    {
        std::lock_guard<std::mutex> g(refuseLock);
        n = ++refuseCounts[std::string("skip_") + (reason ? reason : "?")];
    }
    if (n <= 256)
        Log({{"f", "F12"}, {"ev", "restore"}, {"ok", false}, {"state", kind}, {"reason", reason ? reason : "?"},
             {"count", n}, {"status", 0}});
}

void RefuseLog(int kind, const char *reason) {
    unsigned n = 0;
    {
        std::lock_guard<std::mutex> g(refuseLock);
        n = ++refuseCounts[reason ? reason : "?"];
    }
    if (n <= 256)
        Log({{"f", "F12"}, {"ev", "restore"}, {"ok", false}, {"state", kind}, {"reason", reason ? reason : "?"},
             {"count", n}, {"status", 4 /* SQLITE_ABORT */}});
}
unsigned liveLogs = 0;  // main thread
char kSavedKey, kModeKey, kBadgeKey, kOverlayKey, kLiveModelKey, kLiveTextKey, kLoggedKey;

bool On() {
    static const char *key = gen::kNodes[NodeIndex("F12")].prefKey;
    return active && Pref(key);
}

bool Contains(const h::RowKey &key) {
    if (!anyProjected.load(std::memory_order_acquire)) return false;
    std::lock_guard<std::mutex> guard(rowsLock);
    return Rows().Contains(key);
}

// The plain body of a stored message (normal rooms: the app's own decryption with
// the author id; open chats store plain text), when it is bounded UTF-8; else nil.
NSString *PlainBody(int kind, int64_t user, NSString *source) {
    if (!source.length) return nil;
    @try {
        id plain = source;
        if (kind == 0) {
            if (user <= 0) return nil;
            plain = decryptImp(cryptoClass, decryptSel, @(user), source);
        }
        if (![plain isKindOfClass:NSString.class]) return nil;
        NSData *bytes = [(NSString *)plain dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
        if (!bytes.length || bytes.length > del::kMaxBodyBytes || std::memchr(bytes.bytes, 0, bytes.length)) return nil;
        return plain;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// The stored body is there and reads as bounded UTF-8 text (normal rooms: through
// the app's own decryption with the author id). Admin-hidden open-chat rows have
// an empty body and stay deleted (SPEC F12 하지 않는 것).
bool BodyReadable(void *stmt, int kind) {
    const sqltext::Api &a = sqltext::Original();
    const unsigned char *raw = a.text(stmt, h::kColMessage);
    const int length = raw ? a.bytes(stmt, h::kColMessage) : 0;
    if (length <= 0 || length > 32768 || std::memchr(raw, 0, size_t(length))) return false;
    if (kind == 1) {
        // Open chats store plain text: it must read as UTF-8 (review item 25, SPEC F12).
        return length <= int(del::kMaxBodyBytes) && del::ValidUtf8(raw, size_t(length));
    }
    const long long user = a.int64(stmt, h::kColUser);
    if (user <= 0) return false;
    @autoreleasepool {
        @try {
            NSString *source = [[NSString alloc] initWithBytes:raw length:NSUInteger(length) encoding:NSUTF8StringEncoding];
            if (!source) return false;
            id plain = decryptImp(cryptoClass, decryptSel, @(user), source);
            if (![plain isKindOfClass:NSString.class]) return false;
            NSData *bytes = [(NSString *)plain dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
            return bytes.length > 0 && bytes.length <= del::kMaxBodyBytes && !std::memchr(bytes.bytes, 0, bytes.length);
        } @catch (__unused NSException *e) {
            return false;
        }
    }
}

// EX-DEL5: the deleted media row's attachment (column 27; normal rooms through the
// app's own decryption with the author id), as facts for core MediaAttachmentOk.
constexpr int kColAttachment = 27;
bool HttpsURL(id value) {
    // 8 KiB of UTF-8, not UTF-16 units (Codex full features N15).
    if (![value isKindOfClass:NSString.class] || [(NSString *)value length] == 0 ||
        [(NSString *)value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 8192)
        return false;
    NSURLComponents *u = [NSURLComponents componentsWithString:value];
    return [u.scheme.lowercaseString isEqualToString:@"https"] && u.host.length && !u.user && !u.password;
}

// Codex full features N14: why a deleted media candidate stays deleted, as a code
// logged once each (C7: no attachment value, URL, id or text).
const char *MediaReject(void *stmt, int kind, int64_t stored);
bool MediaReadable(void *stmt, int kind, int64_t stored) {
    const char *why = MediaReject(stmt, kind, stored);
    if (!why) return true;
    std::string once = std::string("F12.media.") + why;
    LogOnce(once.c_str(), {{"f", "F12"}, {"ev", "project"}, {"ok", false}, {"reason", why}});
    return false;
}

const char *MediaReject(void *stmt, int kind, int64_t stored) {
    const sqltext::Api &a = sqltext::Original();
    const unsigned char *raw = a.text(stmt, kColAttachment);
    const int length = raw ? a.bytes(stmt, kColAttachment) : 0;
    if (length <= 0 || length > 65536) return "media_attachment";
    @autoreleasepool {
        @try {
            NSString *source = [[NSString alloc] initWithBytes:raw length:NSUInteger(length) encoding:NSUTF8StringEncoding];
            NSString *plain = source;
            if (source && kind == 0) {
                const long long user = a.int64(stmt, h::kColUser);
                id d = user > 0 ? decryptImp(cryptoClass, decryptSel, @(user), source) : nil;
                plain = [d isKindOfClass:NSString.class] ? d : nil;
                if (!plain) return "media_decrypt";
            }
            NSData *data = [plain dataUsingEncoding:NSUTF8StringEncoding];
            id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *dict = [json isKindOfClass:NSDictionary.class] ? json : nil;
            if (!dict) return "media_json";
            del::AttachmentFacts f;
            f.dict = dict != nil;
            f.url = HttpsURL(dict[@"url"]);
            id d = dict[@"d"];
            f.duration = [d isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)d) == CFNumberGetTypeID() &&
                         !CFNumberIsFloatType((__bridge CFNumberRef)d) && [d longLongValue] > 0;
            NSArray *urls = [dict[@"imageUrls"] isKindOfClass:NSArray.class] ? dict[@"imageUrls"] : nil;
            f.imageUrls = urls ? int(MIN(urls.count, (NSUInteger)1000)) : -1;
            f.imageUrlsValid = urls.count > 0;
            for (id u in urls) f.imageUrlsValid = f.imageUrlsValid && HttpsURL(u);
            return del::MediaAttachmentOk(stored, f) ? nullptr : "media_shape";
        } @catch (__unused NSException *e) {
            return "media_exception";
        }
    }
}

// ---- EX-DEL6 (2026-12-01 decision B): the media viewer page ----
using CreateFunctionFn = int (*)(void *, const char *, int, int, void *, void (*)(void *, int, void **),
                                 void (*)(void *, int, void **), void (*)(void *), void (*)(void *));
using ValueInt64Fn = long long (*)(void *);
using ResultIntFn = void (*)(void *, int);
CreateFunctionFn createFunction = nullptr;
ValueInt64Fn valueInt64 = nullptr;
ResultIntFn resultInt = nullptr;
std::mutex galleryLock;
std::set<void *> galleryStatements;    // replacement statements the app holds now
std::atomic<size_t> galleryCount{0};
std::atomic<unsigned> galleryLogs{0};
constexpr int kSqliteUtf8 = 1, kSqliteDirectOnly = 0x00080000;

bool IsGallery(void *stmt) {
    if (galleryCount.load(std::memory_order_acquire) == 0) return false;
    std::lock_guard<std::mutex> g(galleryLock);
    return galleryStatements.count(stmt) != 0;
}

// The per-row predicate of the replacement SELECT: 1 only for a row this launch
// projected (exact kind, room, log and stored type) while F12 is ON. Reads only.
void DeletedMediaPredicate(void *context, int argc, void **values) {
    int answer = 0;
    if (argc == 4 && On() && !tripped.load(std::memory_order_relaxed)) {  // #9: the breaker stops admission too
        const h::RowKey key{int(valueInt64(values[0])), valueInt64(values[1]), valueInt64(values[2])};
        const long long type = valueInt64(values[3]);
        if (del::IsDeletedMedia(type) && key.Valid()) {
            std::lock_guard<std::mutex> guard(rowsLock);
            answer = Rows().Stored(key) == type;
        }
    }
    resultInt(context, answer);
}

// Connections that hold the predicate (Codex round 3 #8): registered once per live
// connection, because redefining a function expires every statement the connection
// has prepared (and fails while one is stepping). SQLite calls the destructor when the
// connection closes (or the registration fails), so a recycled address starts clean.
// D9: a connection is ready only after sqlite3_create_function_v2 returned 0; while it
// runs (pending) other threads do not rewrite for that connection. Re-check: each
// registration has its own generation, carried as the function's pApp, so SQLite's
// destructor (connection closed, function replaced, or a failed registration) erases
// only the entry of that registration, never a newer one for a reused address.
struct FunctionEntry { bool ready = false; uint64_t gen = 0; };
struct FunctionToken { void *db; uint64_t gen; };
std::map<void *, FunctionEntry> functionDbs;  // galleryLock
uint64_t functionGen = 0;                     // galleryLock
void FunctionGone(void *raw) {
    FunctionToken *token = static_cast<FunctionToken *>(raw);
    if (!token) return;
    {
        std::lock_guard<std::mutex> g(galleryLock);
        auto it = functionDbs.find(token->db);
        if (it != functionDbs.end() && it->second.gen == token->gen) functionDbs.erase(it);
    }
    delete token;
}

bool EnsureFunction(void *db) {
    uint64_t gen = 0;
    {
        std::lock_guard<std::mutex> g(galleryLock);
        auto it = functionDbs.find(db);
        if (it != functionDbs.end()) return it->second.ready;  // pending on another thread: not yet
        if (functionDbs.size() >= 64) return false;
        gen = ++functionGen;
        functionDbs[db] = FunctionEntry{false, gen};
    }
    // pApp is this registration's token, only ever compared (FunctionGone); the lock is
    // not held across SQLite (its destructor takes it).
    auto *token = new FunctionToken{db, gen};
    if (createFunction(db, ktcv2::core::gallery::kFunction, 4, kSqliteUtf8 | kSqliteDirectOnly, token,
                       &DeletedMediaPredicate, nullptr, nullptr, &FunctionGone) == 0) {
        std::lock_guard<std::mutex> g(galleryLock);
        auto it = functionDbs.find(db);
        if (it == functionDbs.end() || it->second.gen != gen) return false;  // gone or replaced meanwhile
        it->second.ready = true;
        return true;
    }
    // SQLite ran the destructor on failure (token freed, this generation's entry erased);
    // erase again by generation only, in case it did not.
    {
        std::lock_guard<std::mutex> g(galleryLock);
        auto it = functionDbs.find(db);
        if (it != functionDbs.end() && it->second.gen == gen) functionDbs.erase(it);
    }
    LogOnce("F12.gallery.function", {{"f", "F12"}, {"ev", "gallery"}, {"ok", false}, {"reason", "function"}});
    return false;
}

// svc.sql_text prepare rewriter: the exact viewer page of a room with projected
// deleted media, while F12 is ON and the breaker has not tripped. Anything else is the
// app's own SQL.
bool RewriteGallery(void *db, const char *sql, size_t length, std::string *out) {
    if (!On() || tripped.load(std::memory_order_relaxed) || !anyProjected.load(std::memory_order_acquire) ||
        length < 40 || strncasecmp(sql, "select", 6) != 0)  // cheap exit: every app prepare lands here
        return false;
    const auto page = ktcv2::core::gallery::Parse(std::string_view(sql, length));
    if (!page) return false;
    {
        std::lock_guard<std::mutex> guard(rowsLock);
        if (!Rows().AnyMediaInChat(page->kind, page->chat)) return false;
    }
    if (!EnsureFunction(db)) return false;
    *out = ktcv2::core::gallery::Replacement(*page);
    return true;
}

void GalleryAccepted(void *stmt) {
    {
        std::lock_guard<std::mutex> g(galleryLock);
        galleryStatements.insert(stmt);
        galleryCount.store(galleryStatements.size(), std::memory_order_release);
    }
    if (galleryLogs.fetch_add(1, std::memory_order_relaxed) < 16)  // codes only (C7)
        Log({{"f", "F12"}, {"ev", "gallery"}, {"ok", true}});
}

void StatementGone(void *stmt) {
    if (galleryCount.load(std::memory_order_acquire) == 0) return;
    std::lock_guard<std::mutex> g(galleryLock);
    galleryStatements.erase(stmt);
    galleryCount.store(galleryStatements.size(), std::memory_order_release);
}

double Now() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

// svc.sql_text int64 provider for column 15 (type).
using AutocommitFn = int (*)(void *);
AutocommitFn getAutocommit = nullptr;  // sql.call.get_autocommit (F12 site, D3)

// The shared tail of a projection (41-column room read, EX-DEL12 live re-read): row
// rules, readable body or attachment, memory for the EX-DB1~3 restore, breaker.
bool ProjectRow(void *stmt, del::RowFacts &f, long long native, long long *out) {
    const bool valid = h::RowKey{f.kind, f.chat, f.log}.Valid();
    if (del::IsDeletedMedia(native)) f.mediaReadable = valid && MediaReadable(stmt, f.kind, native);  // EX-DEL5
    else f.bodyReadable = valid && BodyReadable(stmt, f.kind);
    if (del::DecideProjection(f, true, false) != del::Projection::Project) {
        if (del::IsDeletedMedia(native) && f.mediaReadable)  // a readable media row the row rules keep deleted
            LogOnce("F12.media.rule", {{"f", "F12"}, {"ev", "project"}, {"ok", false}, {"reason", "media_rule"}});
        return false;
    }
    {
        // EX-DB1: only a row we can restore is shown as text or media.
        std::lock_guard<std::mutex> guard(rowsLock);
        if (!Rows().Remember({f.kind, f.chat, f.log}, native, f.id)) {
            // Deep review L4: "full" only at capacity; a row id that already names another
            // message (or a key bound to another id) is "id_taken".
            if (Rows().Full()) LogOnce("F12.full", {{"f", "F12"}, {"ev", "project"}, {"ok", false}, {"reason", "full"}});
            else LogOnce("F12.id_taken", {{"f", "F12"}, {"ev", "project"}, {"ok", false}, {"reason", "id_taken"}});
            return false;
        }
    }
    anyProjected.store(true, std::memory_order_release);
    {
        // EX-DEL1: a full-table reload is fine; three hot windows in a row stop it.
        std::lock_guard<std::mutex> guard(breakerLock);
        if (breaker.Observe(Now())) {
            tripped.store(true, std::memory_order_relaxed);
            Log({{"f", "F12"}, {"ev", "project"}, {"ok", false}, {"reason", "breaker"}});
        }
    }
    if (projectLogs.fetch_add(1, std::memory_order_relaxed) < 32)  // counts only (C7)
        Log({{"f", "F12"}, {"ev", "project"}, {"ok", true}, {"state", f.kind}});
    *out = del::DisplayType(native);
    return true;
}

// EX-DEL12: the room table's previousMessage(chat, log+1) re-read that F12 itself makes
// for one deleted media row (also a text row with f12live::TextSwap, EX-DEL13; f12live::scope,
// main thread): a read-only statement over the table's own 32 reviewed columns (gallery
// ColumnsOk) of that table, returning exactly that (chat, log) with exactly that stored
// type. Anything else reads natively.
bool ProjectLiveRead(void *stmt, long long native, long long *out) {
    f12live::ReadScope &live = f12live::scope;
    const sqltext::Api &a = sqltext::Original();
    if (!live.active || !NSThread.isMainThread || native != live.type ||
        !(del::IsDeletedMedia(native) || (native == del::kDeletedText && f12live::TextSwap())) || !a.readOnly(stmt) ||
        a.count(stmt) != 32)
        return false;
    // Codex exdel12 recheck 1: exactly the previousMessage lookup statement, compared
    // token by token (core PreviousMessageReadKind); the app runs it inside GRDB's read
    // transaction, so no autocommit test. One row per scope: a further read of the
    // admitted row's columns (same statement, same row id) gets the same answer.
    const int kind = del::PreviousMessageReadKind(a.sql(stmt));
    if (live.hits) {
        // Recheck 2 #3: the same statement (not reset or finalized since: StepEvent clears
        // it), the same lookup kind and table, the same row.
        if (stmt && stmt == live.stmt && kind == live.kind && kind >= 0 && live.rowId > 0 &&
            a.int64(stmt, del::kColId) == live.rowId &&
            a.int64(stmt, h::kColChat) == live.chat && a.int64(stmt, h::kColLog) == live.log) {
            *out = del::DisplayType(native);
            return true;
        }
        LogOnce("F12.live.second", {{"f", "F12"}, {"ev", "live_media"}, {"ok", false}, {"reason", "second_row"}});
        return false;
    }
    if (!On() || tripped.load(std::memory_order_relaxed)) return false;
    const char *names[32];
    for (int i = 0; i < 32; ++i) names[i] = a.name(stmt, i);
    if (kind != live.kind || !ktcv2::core::gallery::ColumnsOk(32, names) || a.int64(stmt, h::kColChat) != live.chat ||
        a.int64(stmt, h::kColLog) != live.log) {
        LogOnce("F12.live.read", {{"f", "F12"}, {"ev", "live_media"}, {"ok", false}, {"reason", "read_shape"}});
        return false;
    }
    del::RowFacts f;
    f.kind = kind;
    f.type = native;
    f.status = a.int64(stmt, del::kColStatus);
    f.scope = a.int64(stmt, del::kColScope);
    f.thread = a.int64(stmt, del::kColThread);
    f.chat = live.chat;
    f.log = live.log;
    f.id = a.int64(stmt, del::kColId);  // ColumnsOk: column 0 is "id"
    if (!ProjectRow(stmt, f, native, out)) return false;
    ++live.hits;
    live.stmt = stmt;
    live.rowId = f.id;
    return true;
}

bool ProjectType(void *stmt, int column, long long native, long long *out) {
    if (column != h::kColType || !del::DisplayType(native)) return false;
    const sqltext::Api &a = sqltext::Original();
    // EX-DEL6: a viewer page we prepared (32 reviewed columns, Message/OpenChatMessage.*):
    // its deleted media rows are exactly the ones its predicate admitted (projected rows,
    // while ON and untripped). A row already admitted reads as media for the rest of
    // that execution, even when the switch or the breaker changes mid-page (Codex round
    // 3 #9: SQLite may evaluate the predicate for a whole sorted page before the first row).
    if (del::IsDeletedMedia(native) && IsGallery(stmt) && a.readOnly(stmt) && a.count(stmt) == 32) {
        const h::RowKey key{std::strstr(a.sql(stmt) ?: "", "OpenChatMessage") ? 1 : 0, a.int64(stmt, h::kColChat),
                            a.int64(stmt, h::kColLog)};
        std::lock_guard<std::mutex> guard(rowsLock);
        if (!key.Valid() || Rows().Stored(key) != native) return false;
        *out = del::DisplayType(native);
        return true;
    }
    // EX-DEL12 (main-thread scope). Before the switch/breaker check (recheck 2 #4): a row
    // already admitted in this scope keeps its answer for the rest of the scope; a new row
    // is admitted only through ProjectRow (switch, breaker, memory).
    if (pthread_main_np() && f12live::scope.active && ProjectLiveRead(stmt, native, out)) return true;
    if (!On() || tripped.load(std::memory_order_relaxed)) return false;
    const bool readOnly = a.readOnly(stmt);
    if (!readOnly || a.count(stmt) != 41) return false;
    const char *names[41];
    for (int i = 0; i < 41; ++i) names[i] = a.name(stmt, i);
    del::RowFacts f;
    f.kind = h::RoomReadKind(a.sql(stmt), readOnly, 41, names);
    if (f.kind < 0) return false;
    f.type = native;
    f.status = a.int64(stmt, del::kColStatus);
    f.scope = a.int64(stmt, del::kColScope);
    f.thread = a.int64(stmt, del::kColThread);
    f.chat = a.int64(stmt, h::kColChat);
    f.log = a.int64(stmt, h::kColLog);
    // EX-DB2: the row id (column 0, "id" in the exact room read) names the row a later
    // whole-row save writes; a row without one is never projected.
    f.id = names[del::kColId] && !std::strcmp(names[del::kColId], "id") ? a.int64(stmt, del::kColId) : 0;
    return ProjectRow(stmt, f, native, out);
}

// svc.sql_text step filter (EX-DB1, EX-DB2). Active whenever anything was projected
// in this process, also after the switch is turned off (models built before still
// exist and may be saved). core PlanRestore decides: a write that does not assign
// "type", or while no row of its table was projected, steps untouched (also with the
// switch off: review B5); the strict whole-row save of a projected row (named by its
// WHERE "id") gets its stored type bound back; any other "type" write on a table
// with projected rows returns SQLITE_ABORT instead of stepping, so a projected
// display type is never stored on an unproven row (review B1).
constexpr size_t kExpandedBound = size_t(1) << 22;  // 4 MiB; a projected body is <= 16 KiB
constexpr int kSqliteAbort = 4;

// Codex round 3 #3: SQLite keeps bindings across reset, so the stored type we bound
// would stay on a cached statement the app reuses with only some values rebound. Each
// rebound statement is remembered until its execution ends; the app's own value is
// bound back right after its reset (ours or SQLite's auto-reset on the next step) and
// the record goes at finalize. Residual: a sqlite3_clear_bindings between our rebind
// and the reset gets the app's earlier value back instead of NULL (type is never NULL).
struct Rebound {
    int index = 0;
    long long written = 0, stored = 0;
    bool done = false, recorded = false;
    del::RowKey key;
    int64_t aliasId = 0;
    bool reconcile = false, mainSchema = false;
};
std::mutex reboundLock;
std::map<void *, Rebound> rebound;
std::atomic<size_t> reboundCount{0};

// The table the app's write addresses (Codex round 4 D4/R1): main.<table> when the write
// names main, else the same unqualified name, resolved by SQLite as the write's is.
const char *TableName(int kind, bool mainSchema) {
    if (mainSchema) return kind ? "main.OpenChatMessage" : "main.Message";
    return kind ? "OpenChatMessage" : "Message";
}

// One small readonly query on the statement's own connection with the original SQLite
// functions (on this thread, inside the app's step). `row` gets each result row.
// Returns false on any SQLite failure.
template <typename Row>
bool Read(void *stmt, const std::string &sql, std::initializer_list<int64_t> binds, size_t limit, Row &&row) {
    const sqltext::Query *q = sqltext::FilterQueryApi();
    void *db = q ? q->db(stmt) : nullptr;
    if (!db) return false;
    void *st = nullptr;
    if (q->prepare(db, sql.c_str(), -1, &st, nullptr) != 0 || !st) {
        if (st) q->finalize(st);
        return false;
    }
    bool ok = q->readOnly(st);
    int k = 1;
    for (int64_t b : binds) ok = ok && q->bindInt64(st, k++, b) == 0;
    int rc = 0;
    size_t n = 0;
    while (ok && n < limit && (rc = q->step(st)) == 100 /* SQLITE_ROW */) {
        row(*q, st);
        ++n;
    }
    q->finalize(st);
    return ok && (rc == 100 || rc == 101);
}

// R8: put the app's own value back only while our stored value is still bound (the app
// may have cleared or rebound it since); reboundLock held; the statement is reset.
void PutBack(void *stmt, const Rebound &r) {
    const sqltext::Api &a = sqltext::Original();
    const char *sql = a.sql(stmt);
    char *now = expandedSQL(stmt);
    bool ours = false;
    if (sql && now) {
        const size_t length = strnlen(now, kExpandedBound);
        if (length < kExpandedBound) {
            const auto values = ktcv2::core::sqlupdate::ExpandedValues(std::string_view(now, length), sql);
            ours = values && size_t(r.index) <= values->size() && (*values)[size_t(r.index - 1)].integer &&
                   (*values)[size_t(r.index - 1)].v == r.stored;
        }
    }
    const bool readable = sql && now && strnlen(now, kExpandedBound) < kExpandedBound;
    if (now) freeSQL(now);  // holds bound values: never kept or logged
    // Re-check: when the bound values cannot be read back (no expansion, or longer than
    // the bound), the app's value is put back: leaving the deleted type bound on a cached
    // statement could reach a later ordinary save. A rebind leaves headroom (RestoreType)
    // so this is only an expansion failure.
    if (!readable) {
        LogOnce("F12.restore.putback_blind", {{"f", "F12"}, {"ev", "restore"}, {"ok", true}, {"reason", "putback_blind"}});
        ours = true;
    }
    if (!ours) {
        LogOnce("F12.restore.putback_skip", {{"f", "F12"}, {"ev", "restore"}, {"ok", true}, {"reason", "putback_skip"}});
        return;
    }
    const int rc = bindInt64(stmt, r.index, r.written);
    if (rc != 0) LogOnce("F12.restore.putback", {{"f", "F12"}, {"ev", "restore"}, {"ok", false}, {"reason", "putback"},
                                                  {"status", rc}});
}

// D1/R3: after the rebound write succeeded, the row id that now holds the message.
void Record(void *stmt, const Rebound &r) {
    int64_t id = r.aliasId;
    if (r.reconcile) {
        int64_t found = 0;
        size_t n = 0;
        const std::string sql = std::string("SELECT id FROM ") + TableName(r.key.kind, r.mainSchema) +
                                " WHERE chatId=? AND serverLogId=? LIMIT 2";
        if (Read(stmt, sql, {r.key.chat, r.key.log}, 2, [&](const sqltext::Query &q, void *st) {
                if (q.type(st, 0) == 1) found = q.int64(st, 0);
                ++n;
            }) && n == 1)
            id = found;
    }
    if (id <= 0) return;
    std::lock_guard<std::mutex> guard(rowsLock);
    Rows().Alias(r.key, id);
}

// Fuzz rc/app s144: the step filter runs on every sqlite3_step, also on the steps that
// only return further RETURNING rows of a write SQLite already made. Such a continuation
// was judged at its first step; judging it again (the rows it just wrote now present)
// could fail a write that was applied. A judged write that returned a row is remembered
// until its execution ends (DONE, error, reset, finalize).
std::mutex continuingLock;
std::set<void *> continuing;
std::atomic<size_t> continuingCount{0};
bool Continuing(void *stmt) {
    if (continuingCount.load(std::memory_order_acquire) == 0) return false;
    std::lock_guard<std::mutex> g(continuingLock);
    return continuing.count(stmt) != 0;
}

void NoteContinuation(void *stmt, int event, int rc) {
    // Codex re-check 16: every write that returned a row is a continuation until its
    // execution ends, judged or not (a write that started before the first projection,
    // or one evicted from a list of judged writes, would otherwise be judged mid-way).
    const bool row = event == sqltext::kStepped && rc == 100 /* SQLITE_ROW */;
    if (!row && continuingCount.load(std::memory_order_acquire) == 0) return;
    if (row && sqltext::Original().readOnly(stmt)) return;  // reads are never judged
    std::lock_guard<std::mutex> g(continuingLock);
    if (row) continuing.insert(stmt);
    else continuing.erase(stmt);
    continuingCount.store(continuing.size(), std::memory_order_release);
}

void StepEvent(void *stmt, int event, int rc) {
    // EX-DEL12 recheck 2 #3: a reset or finalized lookup no longer names the admitted row.
    if (event != sqltext::kStepped && pthread_main_np() && f12live::scope.stmt == stmt) {
        f12live::scope.stmt = nullptr;  // recheck 3 #3: no later statement inherits the answer
    }
    NoteContinuation(stmt, event, rc);
    if (reboundCount.load(std::memory_order_acquire) == 0) return;
    Rebound record;
    bool doRecord = false;
    {
        std::lock_guard<std::mutex> g(reboundLock);
        auto it = rebound.find(stmt);
        if (it == rebound.end()) return;
        if (event == sqltext::kStepped) {
            if (rc != 100 /* SQLITE_ROW */) it->second.done = true;  // DONE or an error: the execution ended
            if (rc == 101 /* SQLITE_DONE */ && !it->second.recorded) {
                it->second.recorded = true;
                record = it->second;
                doRecord = true;
            }
        } else {
            if (event == sqltext::kReset) PutBack(stmt, it->second);
            rebound.erase(it);  // reset or finalize
            reboundCount.store(rebound.size(), std::memory_order_release);
        }
    }
    if (doRecord) Record(stmt, record);  // outside reboundLock: it runs a query of its own
}

// 1: this step continues an execution we rebound (RETURNING rows): step it as is.
int FinishRebound(void *stmt) {
    if (reboundCount.load(std::memory_order_acquire) == 0) return 0;
    std::lock_guard<std::mutex> g(reboundLock);
    auto it = rebound.find(stmt);
    if (it == rebound.end()) return 0;
    if (!it->second.done) return 1;
    // A new execution without sqlite3_reset: reset it now (what sqlite3_step does for a
    // finished statement) so the app's own value is bound before it is judged again.
    sqltext::Original().reset(stmt);
    PutBack(stmt, it->second);
    rebound.erase(it);
    reboundCount.store(rebound.size(), std::memory_order_release);
    return 0;
}

// Codex exdb6 #2 / exdb6-2 #1: the row at the id a REPLACE rebind writes (any explicit id)
// is absent or the message itself.
bool AliasRowFree(void *stmt, const del::RestorePlan &plan) {
    bool other = false, bad = false;
    const std::string sql = std::string("SELECT chatId, serverLogId FROM ") + TableName(plan.key.kind, plan.mainSchema) +
                            " WHERE id=? LIMIT 2";
    if (!Read(stmt, sql, {plan.destId}, 2, [&](const sqltext::Query &q, void *st) {
            if (q.type(st, 0) != 1 || q.type(st, 1) != 1) bad = true;
            else if (q.int64(st, 0) != plan.key.chat || q.int64(st, 1) != plan.key.log) other = true;
        }))
        return false;
    return !bad && !other;
}

// EX-DB4/EX-DB5: a proposed rebind is checked against the row the statement's own
// connection holds for that message, in the table the write addresses. Any read
// failure refuses.
del::Check CheckRow(void *stmt, const del::RestorePlan &plan) {
    del::FoundRow found[2];
    size_t n = 0;
    const std::string sql = std::string("SELECT id, type FROM ") + TableName(plan.key.kind, plan.mainSchema) +
                            " WHERE chatId=? AND serverLogId=? LIMIT 2";
    if (!Read(stmt, sql, {plan.key.chat, plan.key.log}, 2, [&](const sqltext::Query &q, void *st) {
            found[n].integers = q.type(st, 0) == 1 && q.type(st, 1) == 1;  // SQLITE_INTEGER
            found[n].id = q.int64(st, 0);
            found[n].type = q.int64(st, 1);
            ++n;
        }))
        return del::Check::Refuse;
    return del::RowCheck(plan, found, n);
}

// Re-check D4: an unqualified write resolves to a TEMP table of the same name first.
// true when such a shadow exists on this connection, or when that cannot be read.
bool TempShadow(void *stmt, int kind) {
    int64_t n = -1;
    const std::string sql = std::string("SELECT count(*) FROM sqlite_temp_master WHERE type='table' AND lower(name)='") +
                            (kind ? "openchatmessage" : "message") + "'";
    if (!Read(stmt, sql, {}, 1, [&](const sqltext::Query &q, void *st) { n = q.type(st, 0) == 1 ? q.int64(st, 0) : -1; }))
        return true;
    return n != 0;
}

// EX-DB6 (2026-12-02): the table's unique keys, read with read-only pragmas on the app's
// own connection. Known keys: {serverLogId} (the app's real `serverLogId integer UNIQUE`,
// DDL in both supported targets) and {chatId, serverLogId}. `other`: any other unique
// index (another column set, partial, expression). Read on every call, never cached (Codex
// exdb6-2 #3: an index created inside the app's transaction and rolled back can leave a
// schema_version a later schema reuses); an unreadable answer reads as unknown (the caller
// passes the app's write unrestored, never aborts it).
struct UniqueKeys {
    bool readable = false, other = true, single = false, pair = false;
};
UniqueKeys ReadUniqueKeys(void *stmt, int kind) {
    UniqueKeys k;
    const std::string table = kind ? "OpenChatMessage" : "Message";
    // One row per unique index: partial, expression columns, column count, and whether it
    // has a serverLogId / chatId column (re-check 16/17: columns compared one by one).
    const std::string sql =
        "SELECT il.partial, "
        "(SELECT count(*) FROM pragma_index_info(il.name, 'main') WHERE cid < 0 OR name IS NULL), "
        "(SELECT count(*) FROM pragma_index_info(il.name, 'main')), "
        "(SELECT count(*) FROM pragma_index_info(il.name, 'main') WHERE lower(name) = 'serverlogid'), "
        "(SELECT count(*) FROM pragma_index_info(il.name, 'main') WHERE lower(name) = 'chatid') "
        "FROM pragma_index_list('" + table + "', 'main') il WHERE il.\"unique\"=1 LIMIT 64";
    bool other = false, single = false, pair = false, bad = false;
    size_t rows = 0;
    if (!Read(stmt, sql, {}, 64, [&](const sqltext::Query &qq, void *st) {
            ++rows;
            for (int c = 0; c < 5; ++c)
                if (qq.type(st, c) != 1) bad = true;
            const int64_t partial = qq.int64(st, 0), expr = qq.int64(st, 1), cols = qq.int64(st, 2),
                          logs = qq.int64(st, 3), chats = qq.int64(st, 4);
            if (partial != 0 || expr != 0) other = true;
            else if (cols == 1 && logs == 1) single = true;
            else if (cols == 2 && logs == 1 && chats == 1) pair = true;
            else other = true;
        }) || bad || rows >= 64)
        return k;
    return {true, other, single, pair};
}
// Codex exdb6-3 A1: the row holding the DO NOTHING insert's key exists, and that key is a
// known unique key the clause targets (or the clause has no target): the insert changes
// nothing. An unreadable answer is "not proven" (planning continues as before).
bool NoopConflict(void *stmt, int kind, const del::NoopKey &k) {
    // Codex exdb6-4: proven only inside the app's transaction (the row cannot go away before
    // the write) and on the main table the write addresses (no TEMP shadow).
    const sqltext::Query *q = sqltext::FilterQueryApi();
    void *db = q ? q->db(stmt) : nullptr;
    if (!db || !getAutocommit || getAutocommit(db) != 0 || TempShadow(stmt, kind)) return false;
    // ... and only for a write on the main table (an attached schema keeps its refusal).
    if (!k.mainTable) return false;
    const UniqueKeys keys = ReadUniqueKeys(stmt, kind);
    if (!keys.readable) return false;
    const bool bySingle = keys.single && (k.anyTarget || k.singleTarget);
    const bool byPair = keys.pair && (k.anyTarget || !k.singleTarget);
    if (!bySingle && !byPair) return false;
    int64_t n = -1;
    const std::string table = kind ? "OpenChatMessage" : "Message";
    const bool ok = bySingle
        ? Read(stmt, "SELECT count(*) FROM main." + table + " WHERE serverLogId=?", {k.log}, 1,
               [&](const sqltext::Query &q, void *st) { n = q.type(st, 0) == 1 ? q.int64(st, 0) : -1; })
        : Read(stmt, "SELECT count(*) FROM main." + table + " WHERE chatId=? AND serverLogId=?", {k.chat, k.log}, 1,
               [&](const sqltext::Query &q, void *st) { n = q.type(st, 0) == 1 ? q.int64(st, 0) : -1; });
    return ok && n > 0;
}


// Re-check 11/14: whether the table declares a REPLACE conflict policy (then a plain
// INSERT or UPDATE deletes conflicting rows like a REPLACE). Matched loosely on the
// stored SQL (any "REPLACE" after "CONFLICT"); true when it cannot be read. Read once per
// (connection, table). A failed read is not
// kept (it refuses this time and is read again next time).
// Keyed by the connection, its main database file (a closed connection's address can be
// reused for another file) and the table.
std::mutex policyLock;
std::map<std::tuple<void *, std::string, int>, bool> policyCache;
bool CachedReplacePolicy(void *stmt, int kind) {
    const sqltext::Query *q = sqltext::FilterQueryApi();
    void *db = q ? q->db(stmt) : nullptr;
    if (!db) return true;
    const char *file = q->filename ? q->filename(db, "main") : nullptr;
    const auto key = std::make_tuple(db, std::string(file ? file : ""), kind);
    if (file && *file) {
        std::lock_guard<std::mutex> guard(policyLock);
        auto it = policyCache.find(key);
        if (it != policyCache.end()) return it->second;
    }
    int64_t n = -1;
    const std::string sql = std::string("SELECT count(*) FROM main.sqlite_master WHERE type='table' AND name='") +
                            (kind ? "OpenChatMessage" : "Message") + "' COLLATE NOCASE AND upper(sql) GLOB '*CONFLICT*REPLACE*'";
    if (!Read(stmt, sql, {}, 1, [&](const sqltext::Query &qq, void *st) { n = qq.type(st, 0) == 1 ? qq.int64(st, 0) : -1; }) || n < 0)
        return true;
    if (file && *file) {  // an in-memory or temporary database is read every time
        std::lock_guard<std::mutex> guard(policyLock);
        if (policyCache.size() >= 64) policyCache.clear();
        policyCache[key] = n != 0;
    }
    return n != 0;
}

// Re-check 17/18: what a rebind could change beyond the type column. `replace`: a CHECK
// constraint on the table, or any foreign key referencing it (a REPLACE deletes the old
// row, firing cascades); `trigger`: any trigger on the table (an UPDATE OF type trigger
// fires on our bound value). Read once per (connection, main file, table); true (hazard)
// when it cannot be read.
struct Hazard { bool replace = true, trigger = true; };
// Re-check 19: read on every rebind (rebinds are rare: only remembered projected messages),
// so a trigger added later is seen; TEMP triggers on the table (sqlite_temp_master) count;
// the table's own outgoing foreign keys count for REPLACE too (a constraint our stored
// type satisfies but the app's value does not).
Hazard RebindHazard(void *stmt, int kind) {
    const std::string table = kind ? "OpenChatMessage" : "Message";
    int64_t checks = -1, refs = -1, triggers = -1;
    const std::string sql =
        "SELECT (SELECT count(*) FROM main.sqlite_master WHERE type='table' AND name='" + table +
        "' COLLATE NOCASE AND upper(sql) GLOB '*CHECK*'), "
        "(SELECT count(*) FROM main.sqlite_master m, pragma_foreign_key_list(m.name, 'main') f "
        " WHERE m.type='table' AND (f.\"table\"='" + table + "' COLLATE NOCASE OR m.name='" + table + "' COLLATE NOCASE)), "
        "(SELECT count(*) FROM main.sqlite_master WHERE type='trigger' AND tbl_name='" + table + "' COLLATE NOCASE) + "
        "(SELECT count(*) FROM temp.sqlite_master WHERE type='trigger' AND tbl_name='" + table + "' COLLATE NOCASE)";
    if (!Read(stmt, sql, {}, 1, [&](const sqltext::Query &qq, void *st) {
            checks = qq.type(st, 0) == 1 ? qq.int64(st, 0) : -1;
            refs = qq.type(st, 1) == 1 ? qq.int64(st, 1) : -1;
            triggers = qq.type(st, 2) == 1 ? qq.int64(st, 2) : -1;
        }) || checks < 0 || refs < 0 || triggers < 0)
        return {};
    return Hazard{checks != 0 || refs != 0, triggers != 0};
}

// Re-check 9: the rows a write with an unremembered key may land on (its id and its key).
del::RestorePlan TombstoneRows(void *stmt, const del::RestorePlan &plan) {
    // EX-DB6 (Codex exdb6 #2-#4): the rows the write can actually reach. By id only when it
    // writes one; by key: a REPLACE on a table whose key is the single serverLogId column
    // reaches any row with that serverLogId (any room); otherwise the (chatId, serverLogId)
    // row. An unknown or unreadable key set passes the write unrestored (never an abort).
    UniqueKeys keys;
    if (plan.uniqueCheck) keys = ReadUniqueKeys(stmt, plan.key.kind);
    if (plan.uniqueCheck && (!keys.readable || keys.other)) {
        del::RestorePlan pass;
        pass.reason = "unique";
        return pass;
    }
    // Codex exdb6-2 #2 / exdb6-3 A2: a plain INSERT ... DO NOTHING never modifies an existing
    // row, whatever the keys (unreadable included): passes.
    if (plan.keepsExisting) return del::RestorePlan{};
    const bool byLog = plan.uniqueCheck && keys.single;
    std::string where;
    std::vector<int64_t> binds;
    if (plan.hasId) { where = "id=?"; binds.push_back(plan.verifyId); }
    if (byLog && plan.hasLog) {
        where += std::string(where.empty() ? "" : " OR ") + "serverLogId=?";
        binds.push_back(plan.givenLog);
    }
    if ((!byLog || keys.pair) && plan.hasChat && plan.hasLog) {
        where += std::string(where.empty() ? "" : " OR ") + "(chatId=? AND serverLogId=?)";
        binds.push_back(plan.givenChat);
        binds.push_back(plan.givenLog);
    }
    del::IdRow found[4];
    size_t n = 0;
    if (!where.empty()) {
        const std::string sql = std::string("SELECT chatId, serverLogId, type, id FROM ") + TableName(plan.key.kind, plan.mainSchema) +
                                " WHERE " + where + " LIMIT 4";
        bool ok = false;
        const auto row = [&](const sqltext::Query &q, void *st) {
            found[n].integers = q.type(st, 0) == 1 && q.type(st, 1) == 1 && q.type(st, 2) == 1;
            found[n].typeInteger = q.type(st, 2) == 1;
            found[n].chat = q.int64(st, 0);
            found[n].log = q.int64(st, 1);
            found[n].type = q.int64(st, 2);
            found[n].hasId = q.type(st, 3) == 1;
            found[n].id = q.int64(st, 3);
            ++n;
        };
        switch (binds.size()) {  // Read takes an initializer list
        case 1: ok = Read(stmt, sql, {binds[0]}, 4, row); break;
        case 2: ok = Read(stmt, sql, {binds[0], binds[1]}, 4, row); break;
        case 3: ok = Read(stmt, sql, {binds[0], binds[1], binds[2]}, 4, row); break;
        case 4: ok = Read(stmt, sql, {binds[0], binds[1], binds[2], binds[3]}, 4, row); break;
        default: break;
        }
        if (!ok) {  // Codex exdb6-4: an unreadable destination never aborts the app's write
            del::RestorePlan pass;
            pass.reason = "read";
            return pass;
        }
    }
    std::lock_guard<std::mutex> guard(rowsLock);
    return del::TombstoneCheck(Rows(), plan, found, n, false);
}

// D1: an id-only save at an id we never recorded: the row at that id decides.
del::RestorePlan ProbeRow(void *stmt, const del::RestorePlan &plan) {
    del::IdRow found[2];
    size_t n = 0;
    const std::string sql = std::string("SELECT chatId, serverLogId, type FROM ") +
                            TableName(plan.key.kind, plan.mainSchema) + " WHERE id=? LIMIT 2";
    if (!Read(stmt, sql, {plan.verifyId}, 2, [&](const sqltext::Query &q, void *st) {
            found[n].integers = q.type(st, 0) == 1 && q.type(st, 1) == 1 && q.type(st, 2) == 1;
            found[n].typeInteger = q.type(st, 2) == 1;
            found[n].chat = q.int64(st, 0);
            found[n].log = q.int64(st, 1);
            found[n].type = q.int64(st, 2);
            ++n;
        }))
        return del::Refused("verify");
    std::lock_guard<std::mutex> guard(rowsLock);
    return del::ProbeCheck(Rows(), plan, found, n);
}

int RestoreType(void *stmt) {
    if (!anyProjected.load(std::memory_order_acquire)) return 0;
    if (FinishRebound(stmt)) return 0;
    if (Continuing(stmt)) return 0;  // further RETURNING rows of a write already judged
    const sqltext::Api &a = sqltext::Original();
    const char *sql = a.sql(stmt);
    const int kind = del::UpdateKind(sql, a.readOnly(stmt));
    if (kind < 0) return 0;
    if (kind == 2 && del::MayWriteType(ktcv2::core::sqlupdate::ParseWrite(std::string_view(sql)), sql)) {
        // re-check 4: an unparsed write naming both tables that may set type: refused
        // while either has projections (re-check 5: one that cannot set type passes).
        bool any = false;
        {
            std::lock_guard<std::mutex> guard(rowsLock);
            any = Rows().AnyOfKind(0) || Rows().AnyOfKind(1);
        }
        if (!any) return 0;
        RefuseLog(kind, "ambiguous");
        return kSqliteAbort;
    }
    if (kind == 2) {
        // Re-check 15: a write naming both tables that never names type still deletes a
        // conflicting tombstone under a declared REPLACE policy of either table.
        bool any = false;
        {
            std::lock_guard<std::mutex> guard(rowsLock);
            any = Rows().AnyOfKind(0) || Rows().AnyOfKind(1);
        }
        if (!any || (!CachedReplacePolicy(stmt, 0) && !CachedReplacePolicy(stmt, 1))) return 0;
        RefuseLog(kind, "schema");
        return kSqliteAbort;
    }
    const std::string_view prepared(sql);
    // Cheap exits before expanding (the expanded text holds the bound body).
    if (!del::MayWriteType(ktcv2::core::sqlupdate::ParseWrite(prepared), prepared)) {
        // Codex re-check 14: on a table that declares a REPLACE conflict policy even a write
        // that never names `type` deletes a conflicting row (a tombstone) and, for an
        // insert, recreates it with the column default. Refused while that table has
        // projections (the policy is read once per connection).
        {
            std::lock_guard<std::mutex> guard(rowsLock);
            if (!Rows().AnyOfKind(kind)) return 0;
        }
        if (!CachedReplacePolicy(stmt, kind)) return 0;
        RefuseLog(kind, "schema");
        return kSqliteAbort;
    }
    {
        std::lock_guard<std::mutex> guard(rowsLock);
        if (!Rows().AnyOfKind(kind)) return 0;
    }
    char *expanded = expandedSQL(stmt);
    std::optional<std::string_view> text;
    size_t length = expanded ? strnlen(expanded, kExpandedBound) : 0;
    if (expanded && length < kExpandedBound) text = std::string_view(expanded, length);
    // Codex exdb6-3 A1: a DO NOTHING insert whose key row already exists is a no-op in
    // SQLite: passed before any planning (no refusal for what will not be written).
    const std::optional<del::NoopKey> noop = del::NoopConflictKey(prepared, text);
    del::RestorePlan plan;
    {
        std::lock_guard<std::mutex> guard(rowsLock);
        plan = del::PlanRestore(Rows(), kind, prepared, text);
    }
    if (expanded) freeSQL(expanded);  // holds the bound message body: never kept or logged
    if (noop && plan.action != del::RestoreAction::Pass && NoopConflict(stmt, kind, *noop)) return 0;
    // Fuzz r2 / Codex re-check 10: a decision that depends on rows is taken only inside the
    // app's own transaction (its snapshot or write lock holds from our proof through its
    // write). Outside one (autocommit) another connection could change the proved rows
    // before the write, and a transaction of ours would span the connection and could not
    // be ended safely in every case, so the checked write is refused (reason=autocommit;
    // GRDB saves run in write transactions). Statements that need no check are untouched.
    if (plan.action == del::RestoreAction::ProbeById || plan.action == del::RestoreAction::ProbeTombstones ||
        plan.action == del::RestoreAction::Rebind) {
        const sqltext::Query *q = sqltext::FilterQueryApi();
        void *db = q ? q->db(stmt) : nullptr;
        const del::RestorePlan checked = plan;
        if (!db || !getAutocommit || getAutocommit(db) != 0) plan = del::Refused("autocommit");
        // EX-DB7 (deep review M1): a write naming no projected message is the app's own:
        // passed unrestored and logged (skip_autocommit), never aborted. This also skips the
        // row reads below for it (M2).
        if (plan.action == del::RestoreAction::Refuse && db && getAutocommit) {
            bool passable = false;
            {
                std::lock_guard<std::mutex> guard(rowsLock);
                passable = del::AutocommitPassable(Rows(), checked);
            }
            // Codex review-fixes r2 #1: a save by row id passes only when the row there is
            // not a deleted row (ProbeCheck passes it, as inside a transaction); otherwise
            // the autocommit refusal stays (DBF-1: no display value over a tombstone).
            if (passable && checked.action == del::RestoreAction::ProbeById)
                passable = ProbeRow(stmt, checked).action == del::RestoreAction::Pass;
            if (passable) plan = del::Passed("autocommit");
        }
    }
    // EX-DB7 / deep review M2: a new message F12 never projected (the common incoming
    // INSERT) needs no table read: TombstoneCheck could only pass it.
    if (plan.action == del::RestoreAction::ProbeTombstones && !CachedReplacePolicy(stmt, kind)) {
        std::lock_guard<std::mutex> guard(rowsLock);
        if (del::TombstoneProbeNeedless(Rows(), plan)) return 0;
    }
    // Re-check D4: an unqualified target shadowed by a TEMP table is not the store the
    // proof would read: nothing is decided from a proof there.
    if ((plan.action == del::RestoreAction::ProbeById || plan.action == del::RestoreAction::ProbeTombstones ||
         plan.action == del::RestoreAction::Rebind) &&
        !plan.mainSchema && TempShadow(stmt, kind))
        plan = del::Refused("schema");
    // Re-check 11: under a declared REPLACE conflict policy every write may delete another
    // row (a tombstone) through any unique constraint: nothing is decided from a proof.
    if ((plan.action == del::RestoreAction::ProbeById || plan.action == del::RestoreAction::ProbeTombstones ||
         plan.action == del::RestoreAction::Rebind) &&
        CachedReplacePolicy(stmt, kind))
        plan = del::Refused("schema");
    if (plan.action == del::RestoreAction::ProbeById) plan = ProbeRow(stmt, plan);
    if (plan.action == del::RestoreAction::ProbeTombstones) plan = TombstoneRows(stmt, plan);
    // Re-check: the rebound statement must still expand within the bound afterwards (the
    // stored value is longer than the written one), so PutBack can read it back.
    // A put-back that could not be read back: the write passes unrestored (never an abort).
    if (plan.action == del::RestoreAction::Rebind && length + 64 >= kExpandedBound) plan = del::Passed("expanded");
    // Re-check 15: a rebind REPLACE must not delete another row through an unknown unique
    // key. EX-DB6: then the app's write passes unrestored (logged), never aborted.
    // Codex exdb6-4: a row we projected keeps its restore when the key metadata cannot be read
    // (the rebind changes only the type value; which rows a REPLACE deletes is the app's own
    // statement); only a readable unknown unique key passes it unrestored.
    if (plan.action == del::RestoreAction::Rebind && plan.uniqueCheck) {
        const UniqueKeys k = ReadUniqueKeys(stmt, plan.key.kind);
        if (k.readable && k.other) {
            plan = del::RestorePlan{};
            plan.reason = "unique";
        }
    }
    // Codex exdb6 #2: a REPLACE re-sync of the projected message that writes another row's
    // id would also delete that row (a stored tombstone the registry never saw): the row at
    // that id must be absent or this message.
    if (plan.action == del::RestoreAction::Rebind && plan.uniqueCheck && plan.hasDest && !AliasRowFree(stmt, plan))
        plan = del::Refused("identity");
    // Re-check 17: our stored type can let a REPLACE pass a CHECK the app's value fails, and
    // a REPLACE deletes the old row (firing cascades on referencing tables). Refused when the
    // schema has a CHECK on that table or any reference to it.
    if (plan.action == del::RestoreAction::Rebind) {
        // Re-check 18: a trigger on the table sees our bound value (any rebind); a REPLACE
        // rebind also must not pass a CHECK or fire a cascade the app's value would not.
        const Hazard h = RebindHazard(stmt, plan.key.kind);
        if (h.trigger || (plan.uniqueCheck && h.replace)) plan = del::Refused("schema");
    }
    if (plan.action == del::RestoreAction::Rebind) {
        const del::Check c = CheckRow(stmt, plan);
        // Re-check 8: every rebind here comes from a probe of the row at its id; a Pass now
        // means the message moved between the two reads (another connection): refused.
        if (c == del::Check::Pass) plan = del::Refused("verify");
        if (c == del::Check::Refuse) plan = del::Refused("verify");
    }
    if (plan.action == del::RestoreAction::Pass) {
        if (plan.reason) SkipLog(kind, plan.reason);  // EX-DB6: passed unrestored (no abort)
        return 0;
    }
    if (plan.action == del::RestoreAction::Refuse) {
        RefuseLog(kind, plan.reason);  // reason codes only (C7)
        return kSqliteAbort;
    }
    {
        // The put-back must be recorded before the rebind; without room for it, refuse.
        std::lock_guard<std::mutex> g(reboundLock);
        if (rebound.size() >= 4096) {
            RefuseLog(kind, "full");
            return kSqliteAbort;
        }
        Rebound r;
        r.index = plan.index;
        r.written = plan.written;
        r.stored = plan.stored;
        r.key = plan.key;
        r.aliasId = plan.aliasId;
        r.reconcile = plan.reconcileId;
        r.mainSchema = plan.mainSchema;
        rebound[stmt] = r;
        reboundCount.store(rebound.size(), std::memory_order_release);
    }
    const int rc = bindInt64(stmt, plan.index, plan.stored);
    if (rc != 0) {
        RefuseLog(kind, "bind");  // re-check 19: a failed rebind stops the write too
        {
            std::lock_guard<std::mutex> g(reboundLock);
            rebound.erase(stmt);  // nothing changed: nothing to put back
            reboundCount.store(rebound.size(), std::memory_order_release);
        }
    }
    // The new row id (alias) is recorded only after the write succeeded (StepEvent).
    if (restoreLogs.fetch_add(1, std::memory_order_relaxed) < 16)  // rebinds: their own budget
        Log({{"f", "F12"}, {"ev", "restore"}, {"ok", rc == 0}, {"state", kind}, {"status", rc}});
    return rc;  // a failed rebind returns its error instead of writing the display type
}

// ---- appearance (display only) ----
void Undo(UITableViewCell *cell) {
    NSArray *saved = objc_getAssociatedObject(cell, &kSavedKey);
    for (NSDictionary *entry in saved) {
        UIView *view = entry[@"view"];
        if (std::fabs(view.alpha - [entry[@"applied"] doubleValue]) < 0.001) view.alpha = [entry[@"original"] doubleValue];
    }
    objc_setAssociatedObject(cell, &kSavedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &kModeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &kLiveModelKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &kLiveTextKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UILabel *badge = objc_getAssociatedObject(cell, &kBadgeKey);
    badge.hidden = YES;
    UIView *overlay = objc_getAssociatedObject(cell, &kOverlayKey);
    overlay.hidden = YES;
}

// Lowers the alpha of `views` by `factor` once per cell, remembering what we set so
// Undo restores only our own value (the app may have changed it since).
// mode: 1 projected row, 2 live deleted row, 3 projected media (EX-DEL9, no dimming);
// a cell reused across modes is undone first.
void Dim(UITableViewCell *cell, NSArray<UIView *> *views, CGFloat factor, int mode) {
    NSNumber *current = objc_getAssociatedObject(cell, &kModeKey);
    if (current && current.intValue != mode) Undo(cell);
    if (objc_getAssociatedObject(cell, &kSavedKey)) return;
    objc_setAssociatedObject(cell, &kModeKey, @(mode), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray *saved = [NSMutableArray array];
    for (UIView *view in views) {
        const CGFloat original = view.alpha, applied = original * factor;
        [saved addObject:@{@"view": view, @"original": @(original), @"applied": @(applied)}];
        view.alpha = applied;
    }
    objc_setAssociatedObject(cell, &kSavedKey, saved, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// EX-DEL10: the row's status labels (read count, time) next to the bubble: visible
// UILabels of the cell outside the bubble, from its top to the cell's bottom (a voice
// row's count sits beside the transcript line below the bubble), horizontally beside
// it (within 80 pt). A count is all digits; a time has a digit and ':' or 오전/오후.
// Reads only those short status texts, never message text (C7: nothing is logged).
void StatusLabels(UITableViewCell *cell, UIView *body, CGRect frame, UILabel *mine, CGRect *count, CGRect *time,
                  CGPoint *slot = nullptr) {
    if (CGRectIsEmpty(frame)) return;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:cell.contentView];
    for (NSUInteger i = 0; i < queue.count && i < 160; ++i) {
        UIView *v = queue[i];
        if (v.hidden || v.alpha <= 0.01) continue;
        if ([v isKindOfClass:UILabel.class] && v != mine && !(body && [v isDescendantOfView:body])) {
            NSString *text = ((UILabel *)v).text;
            const CGRect r = [v convertRect:v.bounds toView:cell];
            // EX-DEL14: the read count label is laid out empty (zero size) when the row is
            // first shown and gets its number later; its origin marks the status column.
            if (slot && !text.length && CGRectIsEmpty(r) && slot->x < 0 &&
                CGRectGetMinY(r) >= CGRectGetMinY(frame) - 2 && CGRectGetMinY(r) <= CGRectGetMaxY(cell.bounds) &&
                (CGRectGetMinX(r) <= CGRectGetMinX(frame) + 1 ? CGRectGetMinX(frame) - CGRectGetMinX(r) < 80
                 : CGRectGetMinX(r) >= CGRectGetMaxX(frame) - 1 && CGRectGetMinX(r) - CGRectGetMaxX(frame) < 80))
                *slot = r.origin;
            const bool beside = CGRectGetMidY(r) >= CGRectGetMinY(frame) - 2 && CGRectGetMidY(r) <= CGRectGetMaxY(cell.bounds) &&
                                (CGRectGetMaxX(r) <= CGRectGetMinX(frame) + 1 ? CGRectGetMinX(frame) - CGRectGetMaxX(r) < 80
                                 : CGRectGetMinX(r) >= CGRectGetMaxX(frame) - 1 && CGRectGetMinX(r) - CGRectGetMaxX(frame) < 80);
            if (beside && text.length && text.length <= 12 && !CGRectIsEmpty(r)) {
                NSCharacterSet *digits = NSCharacterSet.decimalDigitCharacterSet;
                const bool allDigits = [text stringByTrimmingCharactersInSet:digits].length == 0;
                const bool hasDigit = [text rangeOfCharacterFromSet:digits].location != NSNotFound;
                if (allDigits && CGRectIsEmpty(*count)) *count = r;
                else if (hasDigit && ([text containsString:@":"] || [text containsString:@"오전"] || [text containsString:@"오후"] ||
                                      [text containsString:@"AM"] || [text containsString:@"PM"]) && CGRectIsEmpty(*time))
                    *time = r;
            }
            continue;
        }
        for (UIView *c in v.subviews) [queue addObject:c];
    }
}

int lastPlaceBits = 0;  // EX-DEL10 reason bits of the last placement (main thread)
void PlaceBadge(UITableViewCell *cell, UIView *body) {
    UILabel *badge = objc_getAssociatedObject(cell, &kBadgeKey);
    if (!badge) {
        badge = [UILabel new];
        badge.text = @"삭제됨";
        badge.font = [UIFont systemFontOfSize:9 weight:UIFontWeightMedium];
        badge.textColor = UIColor.systemRedColor;
        badge.userInteractionEnabled = NO;
        badge.isAccessibilityElement = YES;
        badge.accessibilityLabel = @"삭제된 메시지";
        objc_setAssociatedObject(cell, &kBadgeKey, badge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (badge.superview != cell) [cell addSubview:badge];
    // EX-DEL16: a row redisplayed during a table update (a live delete, a reload) can still
    // carry its previous layout (the time label at another row's width), which put the badge
    // far to the side for one frame. Measure after the cell's own pending layout.
    if (body) [cell layoutIfNeeded];
    const CGRect frame = body ? [body convertRect:body.bounds toView:cell] : CGRectZero;
    CGSize size = [badge sizeThatFits:CGSizeMake(80, 20)];
    size = CGSizeMake(std::ceil(size.width) + 4, std::ceil(size.height));
    // EX-DEL10/16 placement: on the time's line on its outer side, else beside the status
    // column with room kept for the count (see below). Fallback: outside the bubble on the
    // status side at its top edge. Overlay only.
    const bool own = CGRectGetMidX(frame) > CGRectGetMidX(cell.bounds);
    CGRect count = CGRectZero, time = CGRectZero;
    CGPoint slot = CGPointMake(-1, -1);
    StatusLabels(cell, body, frame, badge, &count, &time, &slot);
    CGRect place;
    // EX-DEL16: one anchor order that does not depend on whether the count already has its
    // number (it is empty on the first pass after a reopen and filled on later passes, so
    // the old count-first order moved the badge on scroll and reopen): the time's line
    // first, then the status column (the filled count's inner edge or the empty slot) with
    // a fixed 24 pt reserve for the count.
    if (!CGRectIsEmpty(time)) {
        // EX-DEL14: the count is drawn right above the time label, so the badge goes on the
        // time's own line, on its outer side. Too wide for the cell: above the count's line.
        const bool left = CGRectGetMidX(time) < CGRectGetMidX(frame);
        place = CGRectMake(left ? CGRectGetMinX(time) - size.width - 3 : CGRectGetMaxX(time) + 3,
                           CGRectGetMidY(time) - size.height / 2, size.width, size.height);
        if (!CGRectContainsRect(cell.bounds, place))
            place = CGRectMake(left ? CGRectGetMaxX(time) - size.width : CGRectGetMinX(time),
                               CGRectGetMinY(time) - 2 * size.height - 3, size.width, size.height);
    } else if (!CGRectIsEmpty(count) || slot.x >= 0) {
        // EX-DEL14/16: no time on this row (a grouped message). The count sits in the status
        // column next to the bubble: keep 24 pt for it (three digits) from its inner edge and
        // sit beside it. A filled count gives that edge and line itself; an empty one only
        // its slot (the slot ends the count's 12 pt line).
        const bool filled = !CGRectIsEmpty(count);
        const bool left = (filled ? CGRectGetMidX(count) : slot.x) < CGRectGetMidX(frame);
        const CGFloat edge = filled ? (left ? CGRectGetMaxX(count) : CGRectGetMinX(count)) : slot.x;
        const CGFloat mid = filled ? CGRectGetMidY(count) : slot.y - 6;
        place = CGRectMake(left ? edge - 24 - size.width : edge + 24, mid - size.height / 2, size.width,
                           size.height);
    } else {
        const CGFloat x = own ? CGRectGetMinX(frame) - size.width - 2 : CGRectGetMaxX(frame) + 2;
        place = CGRectMake(x, CGRectGetMinY(frame), size.width, size.height);
    }
    // The last row's count can sit on the cell's bottom edge: keep the badge inside.
    if (CGRectGetMaxY(place) > CGRectGetMaxY(cell.bounds)) place.origin.y = CGRectGetMaxY(cell.bounds) - size.height;
    lastPlaceBits = (CGRectIsEmpty(count) ? 0 : 32) | (CGRectIsEmpty(time) ? 0 : 64) |
                    (!CGRectContainsRect(cell.bounds, place) ? 128 : 0);
    const bool clear = !CGRectIntersectsRect(place, frame) && !CGRectIntersectsRect(place, count) &&
                       !CGRectIntersectsRect(place, time);
    badge.frame = place;
    badge.hidden = CGRectIsEmpty(frame) || !clear || !CGRectContainsRect(cell.bounds, place);
}

// ---- EX-DEL2: a row deleted while the room is open (display only) ----
// The text for this cell's deleted row: decrypted once per row and kept on the cell
// (the display callback runs twice per display), nil when unreadable. Keyed by the
// row identity and the stored body itself, never by the model's address (review
// 2026-12-01: a later model at a reused address must not get another row's text).
NSString *RowIdentity(const int64_t *facts) {
    return [NSString stringWithFormat:@"%lld:%lld:%lld:%lld", (long long)facts[0], (long long)facts[1],
                                      (long long)facts[2], (long long)facts[8]];
}

NSString *LiveText(UITableViewCell *cell, const int64_t *facts, NSString *stored) {
    NSArray *cached = objc_getAssociatedObject(cell, &kLiveModelKey);
    NSString *identity = RowIdentity(facts);
    if (cached.count == 2 && [cached[0] isEqualToString:identity] && stored && [cached[1] isEqualToString:stored])
        return objc_getAssociatedObject(cell, &kLiveTextKey);
    NSString *text = PlainBody(int(facts[0]), facts[8], stored);
    objc_setAssociatedObject(cell, &kLiveModelKey, stored ? @[identity, [stored copy]] : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &kLiveTextKey, text, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return text;
}

UILabel *Overlay(UITableViewCell *cell) {
    UILabel *overlay = objc_getAssociatedObject(cell, &kOverlayKey);
    if (!overlay) {
        overlay = [UILabel new];
        overlay.numberOfLines = 0;
        overlay.lineBreakMode = NSLineBreakByTruncatingTail;
        overlay.textColor = UIColor.blackColor;
        overlay.layer.cornerRadius = 12;
        overlay.layer.masksToBounds = YES;
        overlay.userInteractionEnabled = NO;
        overlay.isAccessibilityElement = YES;
        objc_setAssociatedObject(cell, &kOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (overlay.superview != cell.contentView) [cell.contentView addSubview:overlay];
    [cell.contentView bringSubviewToFront:overlay];
    return overlay;
}

// Lays the original text over the cell's own (dimmed-out) views within the row the
// app measured for the deleted notice: same side as the native content, at most
// the whole lines that fit; the AX label carries the whole text. Overlay only.
void PlaceOverlay(UITableViewCell *cell, NSString *text) {
    UIView *host = cell.contentView;
    UILabel *overlay = Overlay(cell);
    CGRect anchor = CGRectNull;
    for (UIView *view in host.subviews)
        if (view != overlay && !view.hidden && !CGRectIsEmpty(view.frame)) anchor = CGRectUnion(anchor, view.frame);
    const CGRect bounds = host.bounds;
    if (CGRectIsNull(anchor)) anchor = bounds;
    const CGFloat inset = 10, margin = 16;
    UIFont *font = [UIFont systemFontOfSize:14];
    const CGFloat available = CGRectGetHeight(bounds) - 4;
    int lines = del::FittingLines(available - 2 * 4, font.lineHeight, 6);
    if (lines < 1) {
        font = [UIFont systemFontOfSize:11];
        lines = 1;
    }
    overlay.font = font;
    overlay.numberOfLines = lines;
    overlay.text = text;
    overlay.accessibilityLabel = text;
    const CGFloat maxWidth = std::min<CGFloat>(CGRectGetWidth(bounds) * 0.72, CGRectGetWidth(bounds) - 2 * margin);
    CGSize size = [overlay sizeThatFits:CGSizeMake(maxWidth - 2 * inset, CGFLOAT_MAX)];
    size.width = std::min<CGFloat>(std::ceil(size.width) + 2 * inset, maxWidth);
    size.height = std::min<CGFloat>(std::ceil(std::min<CGFloat>(size.height, font.lineHeight * lines)) + 8, available);
    // Side of the native content: right (own), left (others) or centred (notice).
    const CGFloat mid = CGRectGetMidX(anchor), centre = CGRectGetMidX(bounds);
    CGFloat x = centre - size.width / 2;
    const bool own = mid > centre + 20, other = mid < centre - 20;
    if (own) x = std::min(CGRectGetMaxX(anchor), CGRectGetMaxX(bounds) - margin) - size.width;
    if (other) x = std::max(CGRectGetMinX(anchor), margin);
    overlay.backgroundColor = own ? [UIColor colorWithRed:1 green:0.898 blue:0 alpha:1] : UIColor.whiteColor;
    overlay.textAlignment = NSTextAlignmentCenter;  // UILabel has no padding: centred lines keep the inset
    overlay.frame = CGRectMake(x, CGRectGetMidY(bounds) - size.height / 2, size.width, size.height);
    overlay.alpha = 0.65;  // dimmed like a projected row
    overlay.hidden = NO;
}

// True when this cell shows a deleted model we draw (EX-DEL2), after drawing it.
bool Live(UITableViewCell *cell, UITableView *table, id controller, const int64_t *facts, NSString *stored) {
    if (!facts[3] || !On()) return false;
    del::LiveFacts f;
    f.deletedModel = true;
    f.roomTable = table.delegate == controller;
    f.row.kind = int(facts[0]);
    f.row.chat = facts[1];
    f.row.log = facts[2];
    f.row.type = facts[4];
    f.row.status = facts[5];
    f.row.scope = facts[6];
    f.row.thread = facts[7];
    id model = feed_cell::BubbleMessage(cell);
    // EX-DEL12: media keep their bubble; text too with f12live::TextSwap (EX-DEL13), EX-DEL2's
    // overlay below stays until the swap (and is the fallback when it fails).
    if (f.roomTable && model && (del::IsDeletedMedia(f.row.type) || (f.row.type == del::kDeletedText && f12live::TextSwap())))
        f12live::DeletedCell(cell, table, controller, facts, model);
    // EX-DEL15: while the re-read is still to come, the row stays empty instead of showing the
    // overlay in the app's centred notice cell for a moment (the "grey pill" flash).
    if (f.roomTable && model && f12live::Pending(model)) {
        UILabel *mine = objc_getAssociatedObject(cell, &kOverlayKey);
        if ([objc_getAssociatedObject(cell, &kModeKey) intValue] != 2) {
            NSMutableArray<UIView *> *views = [NSMutableArray array];
            for (UIView *view in cell.contentView.subviews)
                if (view != mine) [views addObject:view];
            Dim(cell, views, 0.0, 2);
        }
        mine.hidden = YES;
        PlaceBadge(cell, nil);  // hides it
        return true;
    }
    NSString *text = model ? LiveText(cell, facts, stored) : nil;
    f.row.bodyReadable = text != nil;
    if (!del::DecideOverlay(f, true, tripped.load(std::memory_order_relaxed))) {
        if (f.row.type == del::kDeletedText)
            LogOnce(text ? "F12.live.rule" : "F12.live.body",
                    {{"f", "F12"}, {"ev", "live"}, {"ok", false}, {"reason", text ? "rule" : "body"}, {"state", f.row.kind}});
        return false;
    }
    if ([objc_getAssociatedObject(cell, &kModeKey) intValue] != 2) {
        NSMutableArray<UIView *> *views = [NSMutableArray array];
        UILabel *mine = objc_getAssociatedObject(cell, &kOverlayKey);
        for (UIView *view in cell.contentView.subviews)
            if (view != mine) [views addObject:view];
        Dim(cell, views, 0.0, 2);
    }  // the native notice stays in the hierarchy, invisible under ours
    PlaceOverlay(cell, text);
    PlaceBadge(cell, objc_getAssociatedObject(cell, &kOverlayKey));
    NSString *identity = RowIdentity(facts);
    if (liveLogs < 32 && ![objc_getAssociatedObject(cell, &kLoggedKey) isEqual:identity]) {  // once per model, counts only (C7)
        ++liveLogs;
        objc_setAssociatedObject(cell, &kLoggedKey, identity, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Log({{"f", "F12"}, {"ev", "live"}, {"ok", true}, {"state", f.row.kind}});
    }
    return true;
}

// EX-DEL9: a visible, laid-out view inside this cell (a badge anchor).
bool VisibleIn(id object, UITableViewCell *cell) {
    if (![object isKindOfClass:UIView.class]) return false;
    UIView *v = object;
    return [v isDescendantOfView:cell] && !v.hidden && v.alpha > 0.01 && !CGRectIsEmpty(v.bounds);
}

// EX-DEL9: a media bubble's own content view can be an empty or full-width holder
// whose children are the laid-out thumbnail/player/waveform (as the legacy tweak
// notes). Visible non-label descendants (bounded walk: at most 96 views enqueued,
// depth 4), largest first, are the later anchor candidates. Display only.
NSArray<UIView *> *ChildCandidates(UIView *root, UITableViewCell *cell) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    unsigned enqueued = 1;
    for (NSUInteger i = 0; i < queue.count; ++i) {
        UIView *v = queue[i];
        const int depth = depths[i].intValue;
        if (v != root && VisibleIn(v, cell) && ![v isKindOfClass:UILabel.class]) [found addObject:v];
        if (depth >= 4 || v.hidden) continue;
        for (UIView *child in v.subviews) {
            if (enqueued >= 96) break;  // R20: the budget bounds what is queued
            [queue addObject:child];
            [depths addObject:@(depth + 1)];
            ++enqueued;
        }
    }
    [found sortUsingComparator:^NSComparisonResult(UIView *x, UIView *y) {
        const CGFloat ax = x.bounds.size.width * x.bounds.size.height, ay = y.bounds.size.width * y.bounds.size.height;
        return ax > ay ? NSOrderedAscending : ax < ay ? NSOrderedDescending : NSOrderedSame;
    }];
    return found;
}

// Returns false when the cell is a known ordinary row (not projected, not a live copy): its
// settle pass after layout has nothing to place (deep review L8).
bool Apply(UITableViewCell *cell, UITableView *table, id controller) {
    int64_t facts[9] = {};
    void *contentRaw = nullptr, *bubbleRaw = nullptr, *storedRaw = nullptr;
    const int32_t rc = KTCV2F12CellRow((__bridge const void *)cell, facts, &contentRaw, &bubbleRaw, &storedRaw);
    const bool known = rc == 1;
    UIView *content = (__bridge_transfer UIView *)contentRaw, *bubble = (__bridge_transfer UIView *)bubbleRaw;
    NSString *stored = (__bridge_transfer NSString *)storedRaw;
    if (rc < 0 && anyProjected.load(std::memory_order_acquire) && rc >= -6) {  // EX-DEL9 reason (codes only)
        static const char *const once[] = {"F12.cell.row1", "F12.cell.row2", "F12.cell.row3",
                                           "F12.cell.row4", "F12.cell.row5", "F12.cell.row6"};
        LogOnce(once[-rc - 1], {{"f", "F12"}, {"ev", "cell"}, {"ok", false}, {"reason", "row"}, {"state", int(-rc)}});
    }
    const h::RowKey key{int(facts[0]), facts[1], facts[2]};
    const bool listed = known && Contains(key);
    if (anyProjected.load(std::memory_order_acquire)) {  // EX-DEL9: silent paths, once each
        LogOnce("F12.cell.seen", {{"f", "F12"}, {"ev", "cell"}, {"ok", true}, {"reason", "seen"}});
        if (rc == 0) LogOnce("F12.cell.row0", {{"f", "F12"}, {"ev", "cell"}, {"ok", false}, {"reason", "row"}, {"state", 0}});
        if (known && !listed) {
            bool mediaChat = false;
            {
                std::lock_guard<std::mutex> guard(rowsLock);
                mediaChat = Rows().AnyMediaInChat(key.kind, key.chat);
            }
            if (mediaChat)  // a cell of a room with projected media whose (chat, log) is not one of them
                LogOnce(key.kind ? "F12.cell.unlisted1" : "F12.cell.unlisted0",
                        {{"f", "F12"}, {"ev", "cell"}, {"ok", false}, {"reason", "unlisted"}, {"state", key.kind}});
        }
    }
    // EX-DEL12 (Codex exdel12 #4): a cell whose model is the app's DeletedMessage is decided
    // from that model (Live), even when the registry remembers its row.
    const bool projected = listed && table.delegate == controller && !facts[3];
    if (listed && !facts[3] && table.delegate != controller)
        LogOnce("F12.cell.table", {{"f", "F12"}, {"ev", "cell"}, {"ok", false}, {"reason", "table"}});
    if (!projected) {
        const bool live = known && Live(cell, table, controller, facts, stored);
        if (!live) Undo(cell);  // reused cell: undo only what we did
        return !known || live;  // a row not readable yet gets the settle pass
    }
    int64_t type = 0;
    {
        std::lock_guard<std::mutex> guard(rowsLock);
        type = Rows().Stored(key);
    }
    const bool media = del::IsDeletedMedia(type);
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    for (UIView *view in @[content ?: (id)NSNull.null, bubble ?: (id)NSNull.null]) {
        if (![view isKindOfClass:UIView.class]) continue;
        if (view == bubble && [content isKindOfClass:UIView.class] &&
            ([view isDescendantOfView:content] || [content isDescendantOfView:view])) continue;
        [views addObject:view];
    }
    // EX-DEL9: deleted media keep their own brightness, badge only (the legacy tweak
    // dims media only behind a separate preference that is off by default, and never
    // dims voice). Text rows stay dimmed.
    Dim(cell, media ? @[] : views, 0.65, media ? 3 : 1);  // own mode: a reused text cell is undone first
    // R17: each candidate must yield a visible, in-cell badge; otherwise try the next.
    NSMutableArray<UIView *> *candidates = [NSMutableArray array];
    if (VisibleIn(bubble, cell)) [candidates addObject:bubble];
    if (VisibleIn(content, cell) && content != bubble) [candidates addObject:content];
    const NSUInteger direct = candidates.count;
    if (media && [content isKindOfClass:UIView.class]) [candidates addObjectsFromArray:ChildCandidates(content, cell)];
    // ios18 a9f442aa: media cells keep chatContentView and the bubble view but neither
    // is laid out (state 5), and the content holder has no visible child. The media
    // body is another subtree of the cell: its large visible views (at least 60x30 pt,
    // narrower than the cell; the avatar and status labels are smaller or labels).
    if (media)
        for (UIView *v in ChildCandidates(cell.contentView, cell))
            if (v.bounds.size.width >= 60 && v.bounds.size.height >= 30 && ![candidates containsObject:v] &&
                ![v isDescendantOfView:content] && v != content)
                [candidates addObject:v];
    bool fallback = false;
    bool placed = false;
    for (NSUInteger i = 0; i < candidates.count && i < 32 && !placed; ++i) {
        PlaceBadge(cell, candidates[i]);
        UILabel *b = objc_getAssociatedObject(cell, &kBadgeKey);
        placed = b && !b.hidden;
        fallback = placed && i >= direct;
    }
    if (!candidates.count) PlaceBadge(cell, nil);  // hides it
    UILabel *badge = objc_getAssociatedObject(cell, &kBadgeKey);
    const int code = (content ? 1 : 0) | (VisibleIn(content, cell) ? 2 : 0) | (bubble ? 4 : 0) |
                     (VisibleIn(bubble, cell) ? 8 : 0) | (fallback ? 16 : 0) | lastPlaceBits;
    const bool shown = badge && !badge.hidden;
    const std::string once = "F12.cell." + std::to_string(type) + "." + std::to_string(code) + (shown ? ".1" : ".0");
    LogOnce(once.c_str(), {{"f", "F12"}, {"ev", "cell"}, {"ok", shown}, {"state", code}, {"status", int(type)}});
    return true;
}

// svc.feed_cell display callback: after the table's original willDisplay, main thread.
void Display(id self, UITableView *table, UITableViewCell *cell) {
    if (anyProjected.load(std::memory_order_acquire))  // EX-DEL9 lab reason (codes only)
        LogOnce(!active ? "F12.disp.inactive" : ![self isKindOfClass:tableClass] ? "F12.disp.class" : !On() ? "F12.disp.off" : "F12.disp.ok",
                {{"f", "F12"}, {"ev", "cell"}, {"ok", active && [self isKindOfClass:tableClass]},
                 {"reason", !active ? "inactive" : ![self isKindOfClass:tableClass] ? "class" : !On() ? "off" : "display"}});
    if (!active || ![self isKindOfClass:tableClass]) return;
    if (!On() || tripped.load(std::memory_order_relaxed)) f12live::Clear();  // EX-DEL12: no copies while OFF
    else if (table.delegate == self) f12live::Drawing(self);
    // Nothing of ours to draw (projected rows stay dimmed after OFF: they are still deleted) or undo.
    if (!On() && !anyProjected.load(std::memory_order_acquire) && !objc_getAssociatedObject(cell, &kSavedKey)) return;
    if (!Apply(cell, table, self)) return;  // deep review L8: an ordinary row needs no second Mirror read
    // Native layout settles after the first display; place the badge once more.
    __weak UITableViewCell *weakCell = cell;
    __weak UITableView *weakTable = table;
    __weak id weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UITableViewCell *c = weakCell;
        if (c.window) Apply(c, weakTable, weakSelf);
    });
}

const char *Resolve() {
    const Site &decrypt = gen::kSites[gen::kSite_history_crypto_decrypt];
    cryptoClass = objc_lookUpClass(decrypt.cls);
    decryptSel = sel_registerName(decrypt.selector);
    Method dm = cryptoClass ? class_getClassMethod(cryptoClass, decryptSel) : nullptr;
    if (!dm) return "crypto";
    decryptImp = reinterpret_cast<CryptFn>(method_getImplementation(dm));
    tableClass = objc_lookUpClass(gen::kSites[gen::kSite_feed_cell_will_display].cls);
    bindInt64 = reinterpret_cast<BindInt64Fn>(SiteFunction(gen::kSite_sql_bind_int64));
    expandedSQL = reinterpret_cast<ExpandedFn>(SiteFunction(gen::kSite_sql_expanded_sql));
    freeSQL = reinterpret_cast<FreeFn>(SiteFunction(gen::kSite_sql_free));
    getAutocommit = reinterpret_cast<AutocommitFn>(SiteFunction(gen::kSite_sql_call_get_autocommit));
    if (!tableClass || !bindInt64 || !expandedSQL || !freeSQL || !getAutocommit) return "functions";
    return nullptr;
}

// EX-DEL6's own sites (optional, Codex full N10): verified right before the viewer
// rewrite is registered, so a mismatch leaves text and media bubbles working.
const char *ResolveGallery() {
    for (uint16_t site : {gen::kSite_sql_call_create_function_v2, gen::kSite_sql_call_value_int64,
                          gen::kSite_sql_call_result_int}) {
        const char *why = nullptr;
        if (!VerifySite(site, &why)) return why ? why : "gallery_site";
    }
    createFunction = reinterpret_cast<CreateFunctionFn>(SiteFunction(gen::kSite_sql_call_create_function_v2));
    valueInt64 = reinterpret_cast<ValueInt64Fn>(SiteFunction(gen::kSite_sql_call_value_int64));
    resultInt = reinterpret_cast<ResultIntFn>(SiteFunction(gen::kSite_sql_call_result_int));
    return createFunction && valueInt64 && resultInt ? nullptr : "gallery_functions";
}
}  // namespace

// Full audit D-05: whether F12 projected (kind, chat, log) in this run (F21 asks, so a
// recovered comment never gets the edit item). 1 yes, 0 no.
extern "C" __attribute__((visibility("default"))) int32_t KTCV2F12Projected(int32_t kind, int64_t chat, int64_t log) {
    if (!anyProjected.load(std::memory_order_acquire)) return 0;
    std::lock_guard<std::mutex> guard(rowsLock);
    return Rows().Contains({kind, chat, log}) ? 1 : 0;
}

// ktcv2::f12::Projected (F12Internal.h): projected this launch while F12 is installed and
// ON, in either message table. Registry only, under rowsLock; no DB access.
extern "C" __attribute__((visibility("default"))) int32_t KTCV2F12ProjectedShown(int64_t chat, int64_t log) {
    // Re-check 15: not gated on the switch. A row projected before F12 was turned OFF can
    // still be on screen as live until its cell reloads with the stored deleted type.
    if (!active || !anyProjected.load(std::memory_order_acquire)) return 0;
    std::lock_guard<std::mutex> guard(rowsLock);
    return Rows().Contains({0, chat, log}) || Rows().Contains({1, chat, log}) ? 1 : 0;
}

// Cross-feature links (runtime/links.hpp): present whenever F12 is compiled in.
__attribute__((constructor)) static void KTCV2F12Links(void) {
    ktcv2::links::Provide(ktcv2::links::kF12ProjectedShown, reinterpret_cast<void *>(&KTCV2F12ProjectedShown));
    ktcv2::links::Provide(ktcv2::links::kF12ProjectedKind, reinterpret_cast<void *>(&KTCV2F12Projected));
}

extern "C" ktcv2::InstallOutcome KTCV2Install_F12(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F12")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    if (const char *why = Resolve()) return {false, why};
    // 1. EX-DB1 restore first: without it the projection is never installed.
    if (const InstallOutcome r = sqltext::RegisterStepFilter("F12", &RestoreType, &StepEvent); !r.ok) return r;
    // 2. The appearance: a projected row must never look like an ordinary message.
    //    Apply undoes its own changes on reused cells, so no clear callback.
    if (const InstallOutcome r = feed_cell::RegisterBinder({nullptr, nullptr, &Display}); !r.ok) return r;
    active = true;
    // Re-check 19: exact refusal totals when the app goes to the background (codes only).
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *) { RefuseSummary(); }];
    // 3. The projection itself.
    const InstallOutcome r = sqltext::RegisterInt64("F12", h::kColType, &ProjectType);
    if (!r.ok) active = false;  // reads as OFF: nothing is projected
    if (!r.ok) return r;
    // 4. EX-DEL6: the media viewer page. An addition: without it deleted media bubbles
    //    still show and the viewer opens with the app's own page (C3).
    const char *galleryWhy = ResolveGallery();
    const InstallOutcome g = galleryWhy ? InstallOutcome{false, galleryWhy}
                                        : sqltext::RegisterPrepareRewriter("F12", &RewriteGallery, &GalleryAccepted,
                                                                           &StatementGone);
    // 5. EX-DEL12: live deleted media (an addition; fails closed alone).
    const InstallOutcome lm = f12live::Install();
    Log({{"f", "F12"}, {"ev", "live_media"}, {"ok", lm.ok}, {"reason", lm.reason}});
    Log({{"f", "F12"}, {"ev", "install"}, {"ok", true}, {"state", g.ok ? 1 : 0}, {"reason", g.reason}});
    if (!g.ok)  // a distinct line: the viewer rewrite is off, the rest of F12 is on (N10)
        Log({{"f", "F12"}, {"ev", "gallery"}, {"ok", false}, {"reason", g.reason ? g.reason : "register"}});
    return r;
}

// EX-DEL12 (Codex exdel12 #3): rechecked at every swap.
namespace ktcv2::f12live {
bool Allowed() { return On() && !tripped.load(std::memory_order_acquire); }
}  // namespace ktcv2::f12live
