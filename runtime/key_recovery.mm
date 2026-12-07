// svc.key_recovery (IPA/LC only): EX-KEY1 hold + EX-INS2b key recovery revision 4.
// 12/02: never set the database aside (option A, 05:51Z); the narrow SecItem hold is
// allowed (option A, 06:16Z); residual risks R1/R2 accepted, to be verified by a re-sign
// test on a test VM (10:43Z). ON by default in every IPA/LC build (12/02 14:00Z); only a lab
// build with KTCV2KeyRecovery=false skips it (no hook, no keychain access then).
//  - Hold: KakaoTalk's own SecItemCopyMatching/SecItemAdd import stubs (keychain.hold.*,
//    main and TalkSharedBase) go through Hold(): only generic-password calls for the six
//    recorded accounts wait, only while recovery runs, at most 2 s per call, never on the
//    main thread. The original stub is always called with the app's own arguments; the
//    query and the result are never read beyond class/account or changed.
//  - Recovery: decision in core/key_recovery.hpp; here only attribute lookups
//    (kSecReturnAttributes, kSecMatchLimitAll, synchronizable false, never kSecReturnData),
//    group-only SecItemUpdate, exact rereads, and the record file. Logs: counts and reason
//    codes only (C7).
#import "KTCV2Runtime.h"
#import <Security/Security.h>
#import <objc/message.h>
#include <algorithm>
#include <memory>
#include <array>
#include <atomic>
#include <chrono>
#include <thread>
#include <cerrno>
#include <cmath>
#include <fcntl.h>
#include <mutex>
#include <sys/param.h>
#include <sys/stat.h>
#include <unistd.h>
#include "../core/key_gate.hpp"
#include "../core/key_recovery.hpp"
#include "../core/keychain_policy.hpp"

// Host-test seams (tests/runtime_host/test_key_recovery.mm); the device build uses the defaults.
#ifdef KTCV2_KEYREC_HOST_TEST
extern "C" NSString *HostBundle(void);
extern "C" NSString *HostContainerHome(void);
extern "C" NSString *HostBundleId(void);
#endif
#ifndef KTCV2_KEYREC_BUNDLE_PATH
#define KTCV2_KEYREC_BUNDLE_PATH() NSBundle.mainBundle.bundlePath
#endif
#ifndef KTCV2_KEYREC_BUNDLE_ID
#define KTCV2_KEYREC_BUNDLE_ID() NSBundle.mainBundle.bundleIdentifier
#endif
#ifndef KTCV2_KEYREC_CONTAINER_HOME
#define KTCV2_KEYREC_CONTAINER_HOME() NSHomeDirectory()
#endif
#ifndef KTCV2_LAB
#define KTCV2_LAB 0
#endif
#ifndef KTCV2_KEYREC_JUDGE_DELAY_S
#define KTCV2_KEYREC_JUDGE_DELAY_S 60
#endif

namespace ktcv2 {
const std::string &PortableKeychainGroup();
core::Entitlements SignedEntitlements();
}

namespace ktcv2::keyhold {
namespace kg = core::keygate;
using SecFn = OSStatus (*)(CFDictionaryRef, CFTypeRef *);

std::atomic<int> state{int(kg::State::Idle)};
std::atomic<unsigned> appCalls{0};     // gated-account calls seen since the hold was placed
// The hold's single terminal decision (Codex keys6 #1): Open until either recovery finishes
// (Finished) or a covered call reaches its bound first (Contended). Whichever transition
// wins is final; a contended hold is released at once so no later call waits.
// Busy (Codex keys9 #1): recovery took Open->Busy right before one Security call and gives
// it back Busy->Open right after it, so a recovery call can only START while no covered
// call has gone on; a covered call reaching its bound during Busy is the accepted
// in-flight overlap (DETECT-NOT-PREVENT) and turns Busy into Contended.
enum Phase : int { Open = 0, Finished = 1, Contended = 2, Busy = 3 };
std::atomic<int> phase{Open};
SecFn originals[4] = {};

kg::Call Describe(CFDictionaryRef query) {
    kg::Call c;
    c.mainThread = [NSThread isMainThread];
    if (!query || CFGetTypeID(query) != CFDictionaryGetTypeID()) return c;
    CFTypeRef cls = CFDictionaryGetValue(query, kSecClass);
    c.genericPassword = cls && CFEqual(cls, kSecClassGenericPassword);
    CFTypeRef account = CFDictionaryGetValue(query, kSecAttrAccount);
    if (account && CFGetTypeID(account) == CFStringGetTypeID()) {
        char buf[64];
        // Exact: the converted bytes must be the whole string (an embedded NUL or a longer
        // name never compares equal to one of the six; Codex keys4 #4).
        if (CFStringGetCString((CFStringRef)account, buf, sizeof buf, kCFStringEncodingUTF8) &&
            CFIndex(strlen(buf)) == CFStringGetLength((CFStringRef)account)) {
            c.hasAccount = true;
            c.account = buf;
        }
    }
    return c;
}

bool Terminal() { const int p = phase.load(); return p == Finished || p == Contended; }
// Waits only as key_gate decides; never changes the call. Every wait is bounded, including
// taking the lock; the main thread never takes it.
void Hold(CFDictionaryRef query) {
    const kg::State now = kg::State(state.load(std::memory_order_acquire));
    if (now == kg::State::Released || Terminal()) return;  // after launch / after the terminal decision
    const kg::Call c = Describe(query);
    if (c.genericPassword && c.hasAccount && kg::GatedAccount(c.account)) appCalls.fetch_add(1, std::memory_order_relaxed);
    if (kg::Decide(c, now) != kg::Action::Wait) return;
    // Lock-free and polled: no mutex or condition variable, so the bound is hard (Codex
    // keys5 #4). A call that goes on while recovery still runs marks the hold contended.
    const auto start = std::chrono::steady_clock::now();
    for (;;) {
        // One terminal state for waiters and for move admission (Codex keys7 #1).
        if (Terminal() || kg::State(state.load(std::memory_order_acquire)) != kg::State::Running) return;
        const int64_t waited =
            std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
        const int64_t left = kg::Remaining(c, waited);
        if (left <= 0) {  // bounded (main thread: at once)
            int p = phase.load();
            while ((p == Open || p == Busy) && !phase.compare_exchange_weak(p, Contended)) {}
            if (p == Open || p == Busy) state.store(int(kg::State::Released), std::memory_order_release);
            return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(left < 2 ? left : 2));
    }
}

void Start() { state.store(int(kg::Start(kg::State(state.load()))), std::memory_order_release); }
void Release() { state.store(int(kg::State::Released), std::memory_order_release); }
// Ends the hold for recovery; true only if no covered call went on first (then none can).
bool Contended_() { return phase.load() == Contended; }
// Admission for one recovery Security call (Codex keys9 #1); false: do not make the call.
bool Admit() { int open = Open; return phase.compare_exchange_strong(open, Busy); }
// After that call; false: a covered call went on while it ran (now Contended).
bool Done() { int busy = Busy; return phase.compare_exchange_strong(busy, Open); }
bool Finish() {
    int open = Open;
    const bool clean = phase.compare_exchange_strong(open, Finished) || open == Finished;
    Release();
    return clean;
}

// One replacement per stub, so each calls its own original stub.
OSStatus CopyMain(CFDictionaryRef q, CFTypeRef *r) { Hold(q); return originals[0](q, r); }
OSStatus AddMain(CFDictionaryRef q, CFTypeRef *r) { Hold(q); return originals[1](q, r); }
OSStatus CopyShared(CFDictionaryRef q, CFTypeRef *r) { Hold(q); return originals[2](q, r); }
OSStatus AddShared(CFDictionaryRef q, CFTypeRef *r) { Hold(q); return originals[3](q, r); }
}  // namespace ktcv2::keyhold

namespace ktcv2::keyrecovery {
namespace k = core::keys;

NSString *RecordPath() {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/.ktcv2-key-record.json"];
}

// Absent only when the file provably does not exist; anything present but unreadable or
// unparsable is kept as evidence (readable=false); parsable but invalid contents are
// "present" and fail RecordValid, so neither is ever overwritten (Codex keys4 #5).
// The record file as read at launch; the delayed writer replaces it only if it is still
// exactly this (Codex keys5 #5: a record restored meanwhile is never overwritten).
struct FileMark { bool exists = false; dev_t dev = 0; ino_t ino = 0; off_t size = 0; timespec mtime{}; };
FileMark MarkOf(NSString *path) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return {};
    return {true, st.st_dev, st.st_ino, st.st_size, st.st_mtimespec};
}
bool SameMark(const FileMark &a, const FileMark &b) {
    return a.exists == b.exists && (!a.exists || (a.dev == b.dev && a.ino == b.ino && a.size == b.size &&
                                                  a.mtime.tv_sec == b.mtime.tv_sec && a.mtime.tv_nsec == b.mtime.tv_nsec));
}
// Exact strings only (no embedded NUL) and integral numbers only (Codex keys5 #5).
bool ExactString(id v, std::string *out) {
    if (![v isKindOfClass:NSString.class]) return false;
    const char *c = [(NSString *)v UTF8String];
    if (!c || strlen(c) != [(NSString *)v lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return false;
    *out = c;
    return true;
}
bool ExactInteger(id v, int64_t *out) {
    if (![v isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)v) != CFNumberGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)v))
        return false;  // booleans and fractions are not creation dates
    *out = [(NSNumber *)v longLongValue];
    return true;
}

k::InstallRecord ReadRecord() {
    k::InstallRecord r;
    struct stat st;
    if (lstat(RecordPath().fileSystemRepresentation, &st) != 0) {
        if (errno != ENOENT) r.readable = false;
        return r;
    }
    r.readable = false;
    NSData *data = S_ISREG(st.st_mode) ? [NSData dataWithContentsOfFile:RecordPath()] : nil;
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:NSDictionary.class]) return r;
    r.readable = r.present = true;  // from here on: present; invalid fields fail RecordValid
    NSArray *items = json[@"items"];
    if (!ExactString(json[@"installId"], &r.installId) || !ExactString(json[@"group"], &r.group) ||
        ![items isKindOfClass:NSArray.class]) {
        r.installId.clear();  // invalid as a whole
        return r;
    }
    for (NSDictionary *i in items) {
        k::Item item;
        if (![i isKindOfClass:NSDictionary.class] || !ExactString(i[@"service"], &item.service) ||
            !ExactString(i[@"account"], &item.account) || !ExactInteger(i[@"created"], &item.created)) {
            r.items.clear();  // invalid as a whole
            return r;
        }
        r.items.push_back(item);
    }
    return r;
}

// Publication without losing a record that changed meanwhile (Codex keys6/keys7 #2).
// A unique temp file (fsynced); a first record only if the destination is still absent
// (exclusive rename); a replacement by an atomic swap, kept only if the file swapped out is
// exactly the launch record, otherwise swapped back. Once a swap happened nothing is ever
// unlinked: the displaced file stays (as .prev-XXXXXX, or at the temp name if that rename
// or a swap-back fails). Only our own never-published temp file is removed.
// Unvalidated: a restore landed in the swap window and swapping it back failed, so our
// candidate is active and the other record is kept at the temp name (nothing unlinked).
enum class Publish { No, Synced, Unsynced, Unvalidated };
std::string ContainerId(bool create);
Publish WriteRecord(const k::InstallRecord &r, const FileMark &expected) {
    NSMutableArray *items = [NSMutableArray array];
    for (const k::Item &i : r.items)
        [items addObject:@{@"service": @(i.service.c_str()), @"account": @(i.account.c_str()), @"created": @(i.created)}];
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"installId": @(r.installId.c_str()), @"group": @(r.group.c_str()),
                                                             @"items": items}
                                                   options:0 error:nil];
    if (!data) return Publish::No;
    NSString *path = RecordPath();
    if (!SameMark(MarkOf(path), expected)) return Publish::No;  // changed since launch: leave it
    std::string tmp = std::string(path.fileSystemRepresentation) + ".XXXXXX";
    const int fd = mkstemp(tmp.data());
    if (fd < 0) return Publish::No;
    const bool wrote = write(fd, data.bytes, data.length) == ssize_t(data.length) && fsync(fd) == 0;
    close(fd);
    if (!wrote) { unlink(tmp.c_str()); return Publish::No; }  // ours, never published
    // Last check right before the publishing rename (Codex keys17 #3): still this
    // installation's marker, and the record file still as it was at launch.
    if (ContainerId(false) != r.installId || !SameMark(MarkOf(path), expected)) { unlink(tmp.c_str()); return Publish::No; }
    bool published = false;
    if (!expected.exists) {
        published = renamex_np(tmp.c_str(), path.fileSystemRepresentation, RENAME_EXCL) == 0;
        if (!published) unlink(tmp.c_str());  // ours, never published
    } else if (renamex_np(tmp.c_str(), path.fileSystemRepresentation, RENAME_SWAP) == 0) {
        if (SameMark(MarkOf(@(tmp.c_str())), expected)) {
            published = true;
            std::string prev = std::string(path.fileSystemRepresentation) + ".prev-XXXXXX";
            const int pfd = mkstemp(prev.data());  // a unique name, never an existing .prev
            if (pfd >= 0) {
                close(pfd);
                // The old record moves to .prev-*; our empty placeholder comes back to tmp.
                struct stat st;
                if (renamex_np(tmp.c_str(), prev.c_str(), RENAME_SWAP) == 0) {
                    if (lstat(tmp.c_str(), &st) == 0 && st.st_size == 0) unlink(tmp.c_str());  // the placeholder only
                } else if (lstat(prev.c_str(), &st) == 0 && st.st_size == 0) {
                    unlink(prev.c_str());  // the unused placeholder; the old record stays at tmp
                }
            }
        } else {
            // The other record goes back; ours stays at tmp. If that fails, say so (Codex keys8 #2).
            if (renamex_np(tmp.c_str(), path.fileSystemRepresentation, RENAME_SWAP) != 0) return Publish::Unvalidated;
        }
    } else {
        unlink(tmp.c_str());  // swap failed: ours, never published
    }
    if (!published) return Publish::No;
    const int dir = open(path.stringByDeletingLastPathComponent.fileSystemRepresentation, O_RDONLY);
    const bool synced = dir >= 0 && fsync(dir) == 0;
    if (dir >= 0) close(dir);
    return synced ? Publish::Synced : Publish::Unsynced;
}

// Per-store write evidence across launches (Codex keys19): a store counts as proven for an
// inventory only after a launch wrote it while the current group held exactly that
// inventory. Library/.ktcv2-key-evidence.json: {installId, group, items, stores:[b,b]},
// the tweak's own scratch file (replaced by rename, never app data). The record is
// published only once every pre-existing store is proven for the same inventory.
NSString *EvidencePath() { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/.ktcv2-key-evidence.json"]; }
// Each store's credit carries the file it was earned on (Codex keys20 #2).
struct Credit { bool ok = false; int64_t dev = 0, ino = 0; };
struct Evidence { std::string installId, group; std::vector<k::Item> items; Credit stores[2]; };
bool ReadEvidence(Evidence *e) {
    struct stat st;
    if (lstat(EvidencePath().fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return false;
    NSData *data = [NSData dataWithContentsOfFile:EvidencePath()];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:NSDictionary.class] || ![json[@"items"] isKindOfClass:NSArray.class] ||
        ![json[@"stores"] isKindOfClass:NSArray.class] || [json[@"stores"] count] != 2 ||
        !ExactString(json[@"installId"], &e->installId) || !ExactString(json[@"group"], &e->group))
        return false;
    for (NSDictionary *i in json[@"items"]) {
        k::Item item;
        if (![i isKindOfClass:NSDictionary.class] || !ExactString(i[@"service"], &item.service) ||
            !ExactString(i[@"account"], &item.account) || !ExactInteger(i[@"created"], &item.created))
            return false;
        e->items.push_back(item);
    }
    for (int n = 0; n < 2; ++n) {
        NSDictionary *v = json[@"stores"][n];
        if (![v isKindOfClass:NSDictionary.class] || !ExactInteger(v[@"dev"], &e->stores[n].dev) ||
            !ExactInteger(v[@"ino"], &e->stores[n].ino) || ![v[@"ok"] isKindOfClass:NSNumber.class])
            return false;
        e->stores[n].ok = [v[@"ok"] boolValue];
    }
    return true;
}
bool SameItems(const std::vector<k::Item> &a, const std::vector<k::Item> &b) {
    if (a.size() != b.size()) return false;
    for (size_t n = 0; n < a.size(); ++n)
        if (!(a[n] == b[n]) || a[n].created != b[n].created) return false;
    return true;
}
bool WriteEvidence(const Evidence &e) {
    NSMutableArray *items = [NSMutableArray array];
    for (const k::Item &i : e.items)
        [items addObject:@{@"service": @(i.service.c_str()), @"account": @(i.account.c_str()), @"created": @(i.created)}];
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"installId": @(e.installId.c_str()), @"group": @(e.group.c_str()),
                                                             @"items": items, @"stores": @[
        @{@"ok": @(e.stores[0].ok), @"dev": @(e.stores[0].dev), @"ino": @(e.stores[0].ino)},
        @{@"ok": @(e.stores[1].ok), @"dev": @(e.stores[1].dev), @"ino": @(e.stores[1].ino)}]}
                                                   options:0 error:nil];
    if (!data) return false;
    std::string tmp = std::string(EvidencePath().fileSystemRepresentation) + ".XXXXXX";
    const int fd = mkstemp(tmp.data());
    if (fd < 0) return false;
    const bool ok = write(fd, data.bytes, data.length) == ssize_t(data.length) && fsync(fd) == 0;
    close(fd);
    if (ok && rename(tmp.c_str(), EvidencePath().fileSystemRepresentation) == 0) return true;
    unlink(tmp.c_str());
    return false;
}

// The same record, field for field (created included): replacing it would change nothing.
bool SameRecord(const k::InstallRecord &a, const k::InstallRecord &b) {
    if (!a.present || !a.readable || a.installId != b.installId || a.group != b.group || a.items.size() != b.items.size())
        return false;
    for (size_t n = 0; n < a.items.size(); ++n)
        if (!(a.items[n] == b.items[n]) || a.items[n].created != b.items[n].created) return false;
    return true;
}

NSMutableDictionary *Query(const std::string &account, const std::string *service, const std::string &group) {
    NSMutableDictionary *q = [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: @(account.c_str()),
        (__bridge id)kSecAttrAccessGroup: @(group.c_str()),
        (__bridge id)kSecAttrSynchronizable: @NO,
    } mutableCopy];
    // On a test VM (12/03), KakaoTalk's six keys have no service; an empty one is matched by
    // filtering the results (Look), not by a query value whose meaning is unspecified.
    if (service && !service->empty()) q[(__bridge id)kSecAttrService] = @(service->c_str());
    return q;
}

// Attributes only (never kSecReturnData). created: the single match's creation date (ms).
// ref: the single match's persistent reference (an item handle, not key data), so a move
// updates exactly the item that was looked at (Codex keys5 #2).
// gated: a launch-time lookup, admitted through the hold (Admit/Done); the delayed judge
// runs after the hold ended and passes false. A lookup not admitted is "not run" (status 1).
k::Lookup Look(const std::string &account, const std::string *service, const std::string &group, std::string *foundService,
               NSData **ref = nullptr, bool gated = true) {
    NSMutableDictionary *q = Query(account, service, group);
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
    q[(__bridge id)kSecReturnAttributes] = @YES;
    if (ref) q[(__bridge id)kSecReturnPersistentRef] = @YES;
    CFTypeRef result = nullptr;
    if (gated && !keyhold::Admit()) return k::Lookup{};
    const OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &result);
    if (gated) keyhold::Done();  // a contention during the call is seen by the caller's next check
    k::Lookup l;
    l.status = int(status);
    NSArray *items = result ? (__bridge_transfer NSArray *)result : nil;
    if (status == errSecSuccess && [items isKindOfClass:NSArray.class] && service && service->empty()) {
        // exactly the items without a service (absent or empty string)
        NSMutableArray *kept = [NSMutableArray array];
        for (id i in items) {
            if (![i isKindOfClass:NSDictionary.class]) { [kept addObject:i]; continue; }  // counted, never used
            id svc = ((NSDictionary *)i)[(__bridge id)kSecAttrService];
            if (!svc || ([svc isKindOfClass:NSString.class] && [(NSString *)svc length] == 0)) [kept addObject:i];
        }
        items = kept;
        if (!items.count) l.status = int(errSecItemNotFound);
    }
    if (l.status == errSecSuccess && [items isKindOfClass:NSArray.class]) {
        l.matches = int(items.count);
        if (items.count == 1 && [items[0] isKindOfClass:NSDictionary.class]) {
            NSDate *created = items[0][(__bridge id)kSecAttrCreationDate];
            l.created = [created isKindOfClass:NSDate.class] ? int64_t(llround(created.timeIntervalSince1970 * 1000.0)) : 0;
            NSString *svc = items[0][(__bridge id)kSecAttrService];
            if (foundService) {
                if (!svc) foundService->clear();  // no service: the empty one
                else if (!ExactString(svc, foundService)) { foundService->clear(); l.matches = -1; }  // unreadable: never a match
            }
            NSData *handle = items[0][(__bridge id)kSecValuePersistentRef];
            if (ref && [handle isKindOfClass:NSData.class]) *ref = handle;
        }
    }
    return l;  // the attribute dictionaries are released here
}

// UIApplicationMain has not run: no shared application yet (UIKit is looked up, not linked
// here, so the host test can supply the class).
bool MainNotStarted() {
    Class app = NSClassFromString(@"UIApplication");
    if (!app) return false;  // unknown: not proven
    return ((id (*)(Class, SEL))objc_msgSend)(app, @selector(sharedApplication)) == nil;
}

// No open descriptor names a database or the message folder. Every descriptor slot is
// checked; a slot that is open but cannot be named counts as not proven. A store opened and
// already closed before this point cannot be seen here (part of the accepted R1).
bool NoDatabaseOpen() {
    const int limit = getdtablesize();
    for (int fd = 0; fd < limit; ++fd) {
        char path[MAXPATHLEN];
        if (fcntl(fd, F_GETPATH, path) != 0) {
            if (errno == EBADF) continue;
            return false;
        }
        if (strstr(path, ".sqlite") || strstr(path, "PrivateDocuments")) return false;
    }
    return true;
}

bool ContainerProven() {
    NSString *bundle = KTCV2_KEYREC_BUNDLE_PATH(), *home = KTCV2_KEYREC_CONTAINER_HOME();
    return !IsLiveContainerGuest() && [bundle hasPrefix:@"/private/var/containers/Bundle/Application/"] &&
           ([home hasPrefix:@"/private/var/mobile/Containers/Data/Application/"] ||
            [home hasPrefix:@"/var/mobile/Containers/Data/Application/"]);
}

// This container's own identity. NOT the data container's folder UUID: a test VM showed it
// changes on every over-install while the data moves along (12/03, B19C4FAF -> 1367854B),
// so every update looked like another installation. Instead a random id the tweak writes
// once into this container (Library/.ktcv2-install-id, created exclusively, never
// rewritten), kept with the data across updates and re-signs. Never read from the record
// (Codex keys4 #2); a copied container is still bound by the items' creation dates.
NSString *InstallIdPath() { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/.ktcv2-install-id"]; }
std::string ReadInstallId() {
    struct stat st;
    if (lstat(InstallIdPath().fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size != 36) return "";
    NSString *text = [[NSString alloc] initWithData:[NSData dataWithContentsOfFile:InstallIdPath()] encoding:NSUTF8StringEncoding];
    std::string id;
    return text && [[NSUUID alloc] initWithUUIDString:text] && ExactString(text, &id) ? id : "";
}
// The identity is "<marker>@<bundle id>" (Codex keys16 #2): a container copied into another
// installation on this device (another bundle id, e.g. the KakaoTalk2 coexist build) never
// matches; one bundle id has one data container per device.
std::string WithBundle(const std::string &marker) {
    NSString *bundle = KTCV2_KEYREC_BUNDLE_ID();
    std::string b;
    return marker.empty() || !ExactString(bundle, &b) || b.empty() ? "" : marker + "@" + b;
}
// Creates the marker only when asked (after the start checks passed, keys16 #3).
std::string ContainerId(bool create) {
    struct stat st;
    if (lstat(InstallIdPath().fileSystemRepresentation, &st) == 0) return WithBundle(ReadInstallId());  // as it is, or nothing
    if (errno != ENOENT || !create) return "";
    NSData *fresh = [NSUUID.UUID.UUIDString dataUsingEncoding:NSUTF8StringEncoding];
    const int fd = open(InstallIdPath().fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return WithBundle(ReadInstallId());  // another writer won: use what is there
    const bool ok = write(fd, fresh.bytes, fresh.length) == ssize_t(fresh.length) && fsync(fd) == 0;
    close(fd);
    return ok ? WithBundle(ReadInstallId()) : "";  // a short file reads as nothing and is never rewritten
}

// The message stores as they were at launch, to judge later whether KakaoTalk opened and
// wrote the same pre-existing files (Codex keys4 #1: the evidence for a known-good open).
struct StoreFacts { bool exists = false; dev_t dev = 0; ino_t ino = 0; off_t size = 0; bool error = false; };
constexpr const char *kStores[] = {"Library/PrivateDocuments/OpenChatMessage.sqlite", "Library/PrivateDocuments/Message.sqlite"};
StoreFacts StatStore(const char *relative, struct stat *out) {
    StoreFacts f;
    struct stat st;
    if (stat([NSHomeDirectory() stringByAppendingPathComponent:@(relative)].fileSystemRepresentation, &st) != 0) {
        f.error = errno != ENOENT;  // absent is not the same as unobservable (Codex keys6 #4)
        return f;
    }
    if (out) *out = st;
    return {true, st.st_dev, st.st_ino, st.st_size, false};
}
bool HeldOpen(const StoreFacts &f) {
    const int limit = getdtablesize();
    for (int fd = 0; fd < limit; ++fd) {
        struct stat st;
        if (fstat(fd, &st) == 0 && st.st_dev == f.dev && st.st_ino == f.ino) return true;
    }
    return false;
}
bool After(const timespec &t, const timespec &launched) {
    return t.tv_sec > launched.tv_sec || (t.tv_sec == launched.tv_sec && t.tv_nsec > launched.tv_nsec);
}
// Known-good open (Codex keys5 #1), sampled before any lookup or move: every store that
// existed non-empty at launch is still the same file (not replaced, not shrunk below half)
// and held open by this process, and at least one of them was written after launch (the file or
// its -wal). Opened-and-written is evidence the keys worked for those files; it does not
// prove the old rows were shown (the device test checks that). No non-empty store at
// launch: no evidence.
// why (reason log, AGENTS: a refusal names itself): store_error, store_replaced,
// store_closed (entry = 0 OpenChat, 1 Message) or no_store. Writes: the caller.
struct StoreFlags {
    bool needed[2] = {false, false};
    timespec wrote[2] = {};  // the latest write seen (file or non-empty -wal mtime)
    dev_t dev[2] = {0, 0};
    ino_t ino[2] = {0, 0};
};
timespec Later(const timespec &a, const timespec &b) { return After(a, b) ? a : b; }
bool KnownGoodOpen(const std::array<StoreFacts, 2> &atLaunch, const char **why = nullptr, int *entry = nullptr,
                   StoreFlags *flags = nullptr) {
    bool any = false;
    auto fail = [&](const char *w, int i) { if (why) *why = w; if (entry) *entry = i; return false; };
    for (int i = 0; i < 2; ++i) {
        if (atLaunch[i].error) return fail("store_error", i);
        if (!atLaunch[i].exists || atLaunch[i].size <= 0) continue;
        struct stat st{}, wal{};
        const StoreFacts now = StatStore(kStores[i], &st);
        if (!now.exists || now.ino != atLaunch[i].ino || now.dev != atLaunch[i].dev || now.size < atLaunch[i].size / 2)
            return fail("store_replaced", i);  // replaced or emptied: never a baseline
        const std::string walPath = std::string(kStores[i]) + "-wal";
        // An empty -wal created after launch is not a write (Codex keys6 #4).
        const bool walUsed = StatStore(walPath.c_str(), &wal).exists && wal.st_size > 0;
        if (!HeldOpen(now)) return fail("store_closed", i);
        // Seen on a test VM (12/03): on a quiet launch a store may stay unwritten for many minutes, so
        // writes are credited per store and per inventory by the judge (evidence file).
        if (flags) {
            flags->needed[i] = true;
            flags->wrote[i] = walUsed ? Later(st.st_mtimespec, wal.st_mtimespec) : st.st_mtimespec;
            flags->dev[i] = now.dev;
            flags->ino[i] = now.ino;
        }
        any = true;
    }
    // Writes are judged per store and per inventory by the caller (evidence file); here only
    // "same file, held open" for every pre-existing store.
    return any || fail("no_store", -1);
}

k::Environment Observe(bool hooksPlaced) {
    k::Environment env;
    env.currentGroup = PortableKeychainGroup();
    for (const std::string &g : SignedEntitlements().groups) env.signedGroups.push_back(g);
    env.guest = IsLiveContainerGuest();
    env.containerProven = ContainerProven();
    env.installId = env.containerProven ? ContainerId(false) : "";  // created in Run, after the start checks
    env.start.inDylibConstructor = !BootCompleted();  // the boot graph runs inside KTCV2Boot's constructor
    env.start.mainNotStarted = MainNotStarted();
    // Sampled after all four hooks: a gated app call before them would have to come from
    // an earlier image initializer (R1, accepted).
    env.start.noKeyLookupObserved = hooksPlaced && keyhold::appCalls.load() == 0;
    env.start.noDatabaseOpen = NoDatabaseOpen();
    // The stubs of both images that name the six accounts are hooked (bindings checked at
    // build time, check_sites import_stubs). Other images reaching them indirectly (R1) and
    // the notification extension (R2) are the residual risks accepted 12/02 10:43Z,
    // to be checked by a re-sign test on a test VM.
    env.start.frameworksChecked = hooksPlaced;
    return env;
}

// EX-KEY1 (deep review 12/03 M): a move set that stopped part-way on a failed update or a
// failed reread (not on contention) is put back, so the keys never stay split between the two
// groups. Each item that this run updated goes back to the recorded group by the same
// persistent reference, last first, and is reread there (ungated: the hold has ended or is
// contended). A failed put-back is logged (ev=keychain_rollback ok=0 reason=update|verify)
// and the rest are still tried; nothing is deleted.
struct Updated { k::Item item; NSData *ref; };
void Rollback(const std::vector<Updated> &updated, const std::string &recordGroup, const std::string &currentGroup) {
    unsigned back = 0;
    const char *why = nullptr;
    for (auto it = updated.rbegin(); it != updated.rend(); ++it) {
        NSDictionary *query = @{(__bridge id)kSecValuePersistentRef: it->ref};
        NSDictionary *attrs = @{(__bridge id)kSecAttrAccessGroup: @(recordGroup.c_str())};
        // Codex review-fixes r2 #3: admitted through the hold like a move, so an app lookup
        // waits for it; once an app call went past its bound the put-back stops (logged).
        if (!keyhold::Admit()) { why = "contended"; break; }
        const OSStatus up = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attrs);
        if (!keyhold::Done() && !why) why = "contended";
        if (up != errSecSuccess) { if (!why) why = "update"; continue; }
        const k::Lookup prior = Look(it->item.account, &it->item.service, recordGroup, nullptr, nullptr, false);
        const k::Lookup current = Look(it->item.account, &it->item.service, currentGroup, nullptr, nullptr, false);
        if (k::MoveVerified(true, it->item, prior, current)) ++back;
        else if (!why) why = "verify";
    }
    Log({{"ev", "keychain_rollback"}, {"ok", why == nullptr}, {"reason", why ? why : "partial"},
         {"count", back}, {"state", int(updated.size())}});
}

// The verified moves. Each update names the item by the persistent reference the preflight
// saw (plus its exact attributes), so only that item can move. Stops at the first failure,
// and as soon as an app call went on while recovery was running, checked before and after
// every update (exclusion lost: Codex keys4/keys5 #4); a contended run never resolves.
// A run that stopped before every planned item was updated puts back what it moved
// (Rollback).
std::vector<k::Verified> Move(const k::Plan &plan, const k::InstallRecord &record, const std::vector<NSData *> &refs,
                              const k::Environment &env, bool *stopped) {
    std::vector<k::Verified> verified;
    std::vector<Updated> updated;
    size_t planned = 0;
    for (const k::ItemPlan &i : plan.items) planned += i.action == k::ItemAction::Move ? 1 : 0;
    for (const k::ItemPlan &i : plan.items) {
        if (i.action != k::ItemAction::Move) continue;
        if (keyhold::Contended_()) { *stopped = true; break; }
        NSData *ref = nil;
        for (size_t n = 0; n < record.items.size(); ++n)
            if (record.items[n] == i.item) ref = refs[n];
        NSDictionary *query = ref.length ? @{(__bridge id)kSecValuePersistentRef: ref} : nil;
        NSDictionary *attrs = @{(__bridge id)kSecAttrAccessGroup: @(env.currentGroup.c_str())};
        bool ok = false;
        // Admission is checked as the last step before each keychain call (Codex keys8 #1);
        // only a call already under way can overlap a covered call (DETECT-NOT-PREVENT).
        if (query && keyhold::Admit()) {  // handles checked for every move before the first one (HandlesReady)
            // The validated persistent reference is the sole selector (Codex keys6 #3); the
            // exact preflight before and the exact rereads after stay.
            const OSStatus up = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attrs);
            const bool clean = keyhold::Done();
            if (up == errSecSuccess) updated.push_back({i.item, ref});
            if (up == errSecSuccess && clean) {  // rereads only after a successful, uncontended update
                const k::Lookup moved = Look(i.item.account, &i.item.service, env.currentGroup, nullptr);
                if (!keyhold::Contended_())
                    ok = k::MoveVerified(true, i.item, moved, Look(i.item.account, &i.item.service, record.group, nullptr));
            }
        }
        verified.push_back({i.item, ok});
        if (keyhold::Contended_()) { *stopped = true; break; }
        if (!ok) break;  // the old record stays
    }
    // Every planned item updated: the keys are together in the current group (a run that
    // became contended after its last update keeps them; the record does not advance).
    // Codex review-fixes r1 #3: not under contention: an app lookup that already passed its
    // bound may be on its way to the keychain, and a put-back could hide the moved key from
    // it (the app would then make a replacement). Contended stops stay as before (logged).
    if (!updated.empty() && updated.size() < planned) {
        if (*stopped || keyhold::Contended_())
            Log({{"ev", "keychain_rollback"}, {"ok", false}, {"reason", "contended"}, {"count", 0u}, {"state", int(updated.size())}});
        else
            Rollback(updated, record.group, env.currentGroup);
    }
    return verified;
}

// Every planned move has a non-empty handle before the first update (Codex keys6 #3).
bool HandlesReady(const k::Plan &plan, const k::InstallRecord &record, const std::vector<NSData *> &refs) {
    for (const k::ItemPlan &i : plan.items) {
        if (i.action != k::ItemAction::Move) continue;
        bool found = false;
        for (size_t n = 0; n < record.items.size(); ++n)
            if (record.items[n] == i.item) found = refs[n].length > 0;
        if (!found) return false;
    }
    return true;
}

std::atomic<unsigned> generation{0};
// Runs once, synchronously, from the installer (inside KTCV2Boot's constructor).
void Run(bool hooksPlaced) {
    const unsigned gen = generation.load();  // advanced by the installer at every launch
    k::Environment env = Observe(hooksPlaced);
    // Codex keys3: guests, unproven containers and unproven start points touch neither the
    // keychain nor files (not even the record).
    if (!env.guest && env.containerProven && k::StartProven(env.start) && env.installId.empty())
        env.installId = ContainerId(true);  // first launch: the marker is born only on a proven start
    const bool mayLook = !env.guest && env.containerProven && !env.installId.empty() && k::StartProven(env.start);
    // Store evidence is sampled before any lookup or move (Codex keys5 #1).
    std::array<StoreFacts, 2> atLaunch;
    for (int i = 0; i < 2 && mayLook; ++i) atLaunch[i] = StatStore(kStores[i], nullptr);
    const FileMark recordMark = mayLook ? MarkOf(RecordPath()) : FileMark{};
    const k::InstallRecord record = mayLook ? ReadRecord() : k::InstallRecord{};
    std::vector<k::ItemLookups> lookups;
    std::vector<k::UnlistedCheck> unlisted;
    std::vector<NSData *> refs(record.items.size(), nil);
    bool contendedEarly = false;
    if (mayLook && !k::Gate(record, env)) {
        for (size_t n = 0; n < record.items.size(); ++n) {
            const k::Item &i = record.items[n];
            NSData *ref = nil;
            // No further lookup once a covered call went on (Codex keys8 #1).
            if ((contendedEarly = keyhold::Contended_())) break;
            const k::Lookup current = Look(i.account, &i.service, env.currentGroup, nullptr);
            if ((contendedEarly = keyhold::Contended_())) break;
            lookups.push_back({i, current, Look(i.account, &i.service, record.group, nullptr, &ref)});
            refs[n] = ref;
        }
        // Codex keys14/15: every account by account alone in the prior group (core Decide).
        for (const char *account : k::kAccounts) {
            if (contendedEarly) break;
            if ((contendedEarly = keyhold::Contended_())) break;
            const k::Lookup prior = Look(account, nullptr, record.group, nullptr);
            if ((contendedEarly = keyhold::Contended_())) break;
            unlisted.push_back({account, prior, Look(account, nullptr, env.currentGroup, nullptr)});
        }
    }
    k::Plan plan = contendedEarly ? k::Plan{false, "contended", {}, 0} : k::Decide(record, lookups, env, unlisted);
    if (plan.run && !HandlesReady(plan, record, refs)) plan = k::Plan{false, "handle", {}, 0};
    bool stopped = false;
    const std::vector<k::Verified> verified = plan.run ? Move(plan, record, refs, env, &stopped) : std::vector<k::Verified>{};
    // The hold's terminal decision is taken here, before anything is logged or judged: a
    // covered call that went on at any point before this makes the run contended, with or
    // without moves (Codex keys6 #1).
    stopped = !keyhold::Finish() || stopped;
    const k::Outcome outcome = k::Classify(plan, verified, false);  // history is checked on the device
    unsigned moved = 0;
    for (const k::Verified &v : verified) moved += v.ok ? 1 : 0;
    const char *reason = stopped ? "contended" : plan.reason ? plan.reason : "none";
    const bool normal = plan.run || !strcmp(reason, "no_record") || !strcmp(reason, "same_group");
    Log({{"ev", "keychain_recover"}, {"ok", normal && !stopped && outcome != k::Outcome::Failed}, {"reason", reason},
         {"count", moved}, {"state", int(outcome)}});
    // The record may advance only: as a first record (none, nothing unreadable), in the same
    // group, or after this launch's whole-inventory plan resolved a group change without
    // contention (Codex keys4 #1: a refused recovery never resolves anything); and only for
    // an entitled current group, wildcard allowed for this baseline (keys5: no delayed lookup otherwise).
    const bool resolved = plan.run && !stopped && (outcome == k::Outcome::NothingToDo || outcome == k::Outcome::Pending);
    const bool canAdvance = mayLook && !stopped && record.readable && k::Entitled(env, env.currentGroup, true) &&
                            (!record.present || (k::RecordValid(record) && record.installId == env.installId &&
                                                 (record.group == env.currentGroup || resolved)));
    if (!canAdvance) return;
    // The judge looks at 1x, 3x and 10x the delay (60 s, 3 min, 10 min on the device): the
    // OpenChat store is often opened only when the user goes there (a test VM, 12/03:
    // store_unwritten at 60 s). The first attempt that sees the known-good open goes on;
    // the others then do nothing.
    auto judged = std::make_shared<std::atomic<bool>>(false);
    struct Seen { bool has = false; std::vector<k::Item> items; timespec at{}; };
    auto seen = std::make_shared<Seen>();
    void (^attempt)(unsigned) = ^(unsigned n) {
        if (judged->load() || gen != generation.load()) return;
        const char *why = nullptr;
        int entry = -1;
        StoreFlags flags;
        // Every pre-existing store the same file and held open, at least one written now.
        if (!KnownGoodOpen(atLaunch, &why, &entry, &flags)) {
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", why}, {"state", entry}, {"count", n}});
            if (n == 3 && outcome == k::Outcome::Pending) Log({{"ev", "keychain_recover"}, {"ok", false}, {"reason", "pending"}});
            return;
        }
        if (!SameMark(MarkOf(RecordPath()), recordMark)) return;
        if (ContainerId(false) != env.installId) {  // the marker changed meanwhile (keys16 #3)
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "install_id"}});
            return;
        }
        std::vector<k::Observed> observed;
        for (const char *account : k::kAccounts) {
            const k::Item *known = nullptr;
            for (const k::Item &i : record.items) if (i.account == account) known = &i;
            std::string service = known ? known->service : "";
            // A recorded account is looked up by its exact service; another account only to
            // discover a new single item.
            // By account alone (keys16 #1): a second service under a recorded account shows as 2
            // and refuses; a recorded account now under another service fails the kept check.
            std::string found;
            const k::Lookup l = Look(account, nullptr, env.currentGroup, &found, nullptr, false);
            if (!known && l.status == errSecItemNotFound) continue;  // that account is not used here
            if (k::Exactly(l, 1)) service = found;
            observed.push_back({{service, account, 0}, l});
        }
        // Per-store evidence for exactly this inventory, merged across launches (Codex keys19).
        std::vector<k::Item> inventory;
        bool single = true;
        for (const k::Observed &o : observed) {
            if (k::Exactly(o.current, 0)) continue;  // a recorded account now absent (restart case)
            single = single && k::Exactly(o.current, 1) && o.current.created > 0;
            inventory.push_back({o.item.service, o.item.account, o.current.created});
        }
        if (!single || inventory.empty()) {
            seen->has = false;  // an invalid scan restarts the clock (Codex keys21 #1)
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "inventory"}, {"count", n}});
            return;
        }
        // Fresh writes only (Codex keys20 #1): a write counts for this inventory only if it came
        // after an earlier attempt of THIS launch already saw exactly this inventory; the first
        // sighting (or a changed inventory) only starts the clock.
        timespec scanned{};
        clock_gettime(CLOCK_REALTIME, &scanned);
        if (!seen->has || !SameItems(seen->items, inventory)) {
            seen->has = true;
            seen->items = inventory;
            seen->at = scanned;
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "inventory_seen"}, {"count", n}});
            return;
        }
        Evidence ev, old;
        const bool same = ReadEvidence(&old) && old.installId == env.installId && old.group == env.currentGroup &&
                          SameItems(old.items, inventory);
        ev = {env.installId, env.currentGroup, inventory, {}};
        bool covered = true, changed = !same, freshAny = false;
        int missing = -1;
        for (int s = 0; s < 2; ++s) {
            ev.stores[s].dev = int64_t(flags.dev[s]);
            ev.stores[s].ino = int64_t(flags.ino[s]);
            const bool fresh = flags.needed[s] && After(flags.wrote[s], seen->at);
            // An earlier credit counts only for the very same file (Codex keys20 #2).
            const bool kept = same && old.stores[s].ok && old.stores[s].dev == ev.stores[s].dev && old.stores[s].ino == ev.stores[s].ino;
            ev.stores[s].ok = fresh || kept;
            freshAny = freshAny || fresh;
            changed = changed || ev.stores[s].ok != old.stores[s].ok || ev.stores[s].dev != old.stores[s].dev ||
                      ev.stores[s].ino != old.stores[s].ino;
            if (flags.needed[s] && !ev.stores[s].ok) { covered = false; if (missing < 0) missing = s; }
        }
        if (changed && !WriteEvidence(ev)) {  // keys20: a save failure is named
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "evidence_write"}, {"count", n}});
            if (!covered) return;
        }
        // The publishing launch itself must have written a store (Codex keys21 #2).
        if (covered && !freshAny) {
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "store_unwritten"}, {"count", n}});
            return;
        }
        if (!covered) {
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "store_partial"}, {"state", missing}, {"count", n}});
            return;
        }
        if (judged->exchange(true)) return;
        const bool goodOpen = true;
        if (outcome == k::Outcome::Pending) Log({{"ev", "keychain_recover"}, {"ok", true}, {"reason", "store_written"}});
        std::optional<k::InstallRecord> next = k::NextRecord(record, env.installId, observed, env, goodOpen, resolved);
        bool restart = false;
        if (!next && record.present && record.group == env.currentGroup) {
            // Narrow restart (12/03, core RestartRecord): rediscover the current
            // inventory by account, then look for every recorded item missing from it in every
            // other signed group (attributes only, exact service/account/group).
            // The app may change its keys while we look (Codex keys12): the inventory is
            // scanned before and after the other-group checks and must be identical.
            auto scan = [&](std::vector<k::Observed> *out) {
                for (const char *account : k::kAccounts) {
                    std::string service;
                    const k::Lookup l = Look(account, nullptr, env.currentGroup, &service, nullptr, false);
                    if (l.status == errSecItemNotFound) continue;
                    if (!k::Exactly(l, 1)) return false;
                    out->push_back({{service, account, 0}, l});
                }
                return true;
            };
            std::vector<k::Observed> now;
            bool clean = scan(&now);
            std::vector<k::GoneCheck> gone;
            for (const k::Item &old : record.items) {
                bool kept = false;
                for (const k::Observed &o : now) kept = kept || (o.item == old && o.current.created == old.created);
                if (kept || !clean) continue;
                k::GoneCheck c{old, k::OtherSignedGroups(env), {}};
                if (std::any_of(c.groups.begin(), c.groups.end(), [](const std::string &g) { return g.find('*') != std::string::npos; }))
                    { clean = false; break; }
                for (const std::string &g : c.groups) c.lookups.push_back(Look(old.account, &old.service, g, nullptr, nullptr, false));
                gone.push_back(c);
            }
            std::vector<k::Observed> again;
            if (clean) clean = scan(&again) && again.size() == now.size();
            for (size_t n = 0; clean && n < now.size(); ++n)
                clean = again[n].item == now[n].item && again[n].current.created == now[n].current.created;
            // Last word on absence (Codex keys13): an account absent in both scans is looked up
            // once more after the whole second scan, so a key recreated during it is seen. Only
            // an absent account can be dropped; a change after this point is a later launch's
            // mismatch (the strict record holds then), never a drop decided here.
            for (const char *account : k::kAccounts) {
                if (!clean) break;
                bool present = false;
                for (const k::Observed &o : again) present = present || o.item.account == account;
                if (!present) clean = Look(account, nullptr, env.currentGroup, nullptr, nullptr, false).status == errSecItemNotFound;
            }
            // The restart publishes only the inventory the evidence covered (Codex keys20 #3).
            std::vector<k::Item> nowItems;
            for (const k::Observed &o : now) nowItems.push_back({o.item.service, o.item.account, o.current.created});
            clean = clean && SameItems(nowItems, inventory);
            if (clean) next = k::RestartRecord(record, env.installId, now, gone, env, goodOpen);
            restart = next.has_value();
            if (!restart) Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "held"}});  // the old record stays
        }
        if (!next && !(record.present && record.group == env.currentGroup))  // a refusal names itself
            Log({{"ev", "keychain_record"}, {"ok", false}, {"reason", "next_refused"}, {"count", n}});
        if (next) {
            if (SameRecord(record, *next)) return;  // nothing new: no write, no .prev (Codex keys8, default ON)
            if (ContainerId(false) != env.installId) return;  // keys16 #3: still this installation's marker
            const Publish p = WriteRecord(*next, recordMark);  // status: 1 published but the directory sync failed
            // status: 1 published, directory sync failed; 2 published but a restored record sits at the temp name
            Log({{"ev", "keychain_record"}, {"ok", p == Publish::Synced || p == Publish::Unsynced},
                 {"status", p == Publish::Unsynced ? 1 : p == Publish::Unvalidated ? 2 : 0},
                 {"count", unsigned(next->items.size())}, {"reason", restart ? "restart" : nullptr}});
        }
    };
    const unsigned factors[3] = {1, 3, 10};
    // One serial queue: attempts never overlap, so the logs stay in order (keys16 #4).
    dispatch_queue_t judge = dispatch_queue_create("ktcv2.keyrecovery.judge", DISPATCH_QUEUE_SERIAL);
    for (unsigned n = 1; n <= 3; ++n)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(factors[n - 1]) * int64_t(KTCV2_KEYREC_JUDGE_DELAY_S) * int64_t(NSEC_PER_SEC)),
                       judge, ^{ attempt(n); });
}
}  // namespace ktcv2::keyrecovery

extern "C" ktcv2::InstallOutcome KTCV2Install_KeyRecovery(void) {
    using namespace ktcv2;
    ++keyrecovery::generation;  // one launch per process; the host test runs many (Codex keys22)
    // ON by default (12/02: match the legacy tweak, which always recovers). Release
    // builds never read a preference, so no persisted value can turn it off. Lab builds may
    // turn it off with an explicit KTCV2KeyRecovery=false (absent = ON); OFF = nothing at all.
    bool on = true;
    if (KTCV2_LAB && PrefStored("KTCV2KeyRecovery", &on) && !on) {
        keyhold::Release();
        return {true, nullptr};
    }
    const uint16_t sites[4] = {gen::kSite_keychain_hold_main_copy_matching_stub, gen::kSite_keychain_hold_main_add_stub,
                               gen::kSite_keychain_hold_shared_copy_matching_stub, gen::kSite_keychain_hold_shared_add_stub};
    void *replacements[4] = {reinterpret_cast<void *>(&keyhold::CopyMain), reinterpret_cast<void *>(&keyhold::AddMain),
                             reinterpret_cast<void *>(&keyhold::CopyShared), reinterpret_cast<void *>(&keyhold::AddShared)};
    keyhold::Start();  // before the hooks: a call between them waits only while Running
    bool placed = true;
    for (int i = 0; i < 4 && placed; ++i) {
        const InstallOutcome r = HookFunction(sites[i], replacements[i], reinterpret_cast<void **>(&keyhold::originals[i]));
        placed = r.ok && keyhold::originals[i];
    }
    if (placed) keyrecovery::Run(true);
    else Log({{"ev", "keychain_recover"}, {"ok", false}, {"reason", "hold"}});
    keyhold::Release();  // success, failure or no hooks: nothing waits after this
    return {true, nullptr};  // recovery never blocks the other features
}
