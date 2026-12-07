// F14 답장 인용문 편집 (SPEC F14, EX-QUO1, C2, C3, C7, C10 exception 2).
// Glue only; the copy rules are core/quote_payload CheckCopy.
//
// 1. The reply preview (ChatInputBarReplyPreviewView: main room and open-chat thread
//    detail; ChatInputBarQuickThreadPreviewView: Quick; layoutSubviews inherited from
//    UIView in both) gets a long press that edits the quote text. The edit is kept on that
//    preview with the exact source identity; an overlay label shows it. The app's
//    label, model and record are never changed.
// 2. The send button (ChatInputController inputBarView:didTouchSendButton:, verified)
//    opens a scope for the edit that belongs to that controller (the main room's or the
//    thread screen's inputController; thread detail and Quick sends reach the reply
//    serialization by direct calls inside this call: static trace + legacy device sends, SPEC F14). Only inside it, on
//    the main thread at depth 1, the Foundation JSON hook (SPEC C10 exception 2)
//    serializes a fresh copy of the reply payload dictionary whose `src_message` is
//    the edit (and whose `src_mentions` is dropped); every other call, object and
//    key passes through untouched. One copy per send.
// EX-QUO3: a main-room join/leave notice's source may be a ViewOnlyMessageRecord
// (core RecordAccepted decides per route and kind; F23 caption contract).
// Fail closed: the JSON hook goes on last, only after the send scope and preview hooks.
// 25.11.3 (iOS 16 DEB, variant kBar; the legacy 25.11.3 port, device-checked): the composer is
// ChatInputBarController (send_button's class there) and only the main room route exists; the
// preview is read by KTCV2F14PreviewSourceBar, and a send serializes several quote-shaped
// dictionaries, so the copy is made only inside the reply attachment builders' own
// Dictionary.toString call (quote.bar.*_attachment_builder return address on the stack).
#import "KTCV2Runtime.h"
#import "KTCV2QuoteCaption.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#include <optional>
#include <string>
#include "../../core/quote_payload.hpp"
#include "../../core/view_search.hpp"
#include "F14RootBridge.h"
#include <ptrauth.h>

extern "C" int32_t KTCV2F14PreviewSource(const void *preview, int64_t *facts, void **objects);
extern "C" void *KTCV2F14CurrentQuick(const void *owner);
extern "C" void *KTCV2F14SenderRoom(const void *sender);
// 25.11.3 reader (F14Reflection.swift). This weak definition only lets the host tests, which
// stand in for the 26.x reader alone, link; the tweak's Swift definition replaces it (-1 = read_args).
extern "C" __attribute__((weak)) int32_t KTCV2F14PreviewSourceBar(const void *, int64_t *, void **) { return -1; }

@interface KTCV2F14Edit : NSObject
@property(nonatomic) int64_t room, log, user;
@property(nonatomic, copy) NSString *kind, *caption;
@property(nonatomic, weak) id input;  // the composer this edit belongs to (review round 2 B7)
@end
@implementation KTCV2F14Edit
@end

namespace {
using namespace ktcv2;
namespace q = ktcv2::core::quote;
using VoidFn = void (*)(id, SEL);
using SendFn = void (*)(id, SEL, id, id);
using JSONFn = id (*)(id, SEL, id, NSUInteger, NSError **);
using CryptFn = id (*)(id, SEL, id, id);

bool active = false;
bool barRoute = false;  // 25.11.3 ChatInputBarController variant (kBar Ready), set once at install
VoidFn originalLayout = nullptr, originalQuickLayout = nullptr;
SendFn originalSend = nullptr;
JSONFn originalJSON = nullptr;
Class previewClass = Nil, quickClass = Nil, inputClass = Nil, cryptoClass = Nil;
SEL decryptSel = nullptr;
CryptFn decryptImp = nullptr;
char kEditKey, kPressKey, kOverlayKey;
// Per composer (weak -> weak): the preview whose edit waits for that composer's send
// (review round 2 B7: one process-wide slot let another composer's edit hide or block it).
NSMapTable<id, UIView *> *PendingPreviews() {
    static NSMapTable<id, UIView *> *table = [NSMapTable weakToWeakObjectsMapTable];
    return table;
}

// The scope the send button opens. Main thread only: the JSON hook leaves every
// off-main call before reading any of this (review item 4 / M1).
unsigned sendDepth = 0;
std::optional<q::Source> scopeSource;  // owned copy, never a pointer into a stack frame
NSString *scopeCaption = nil;
bool scopeConsumed = false;
int scopeRoute = 0;
const char *scopeFeature = "F14";  // F14 (user edit) or F23 (notice caption): log owner only
// EX-QUO9 (SPEC C10 2b): a root Quick comment's source message, set only for an F14 edit scope
// whose Quick preview shows a root message; returned once (+1) by the source witness bridge.
id scopeRootMessage = nil;
bool scopeRootUsed = false;
// Codex f14root: what the getter re-reads to prove the root is still the edited one.
UIView *scopeRootPreview = nil;
id scopeRootInput = nil;
id scopeRootOwner = nil;  // the room controller (preview delegate): its current Quick preview is checked
id scopeRootEdit = nil;  // KTCV2F14Edit
bool scopeRootChecking = false;  // a getter call is re-reading the preview (re-entry refuses)
uintptr_t rootTable = 0;  // the pinned witness table (slot verified at install), 0 = no root hook

// Restores the scope on every exit of the send call, also when the original raises.
struct SendScope {
    SendScope() { ++sendDepth; }
    SendScope(const q::Source &source, NSString *caption, int route, const char *feature) {
        scopeFeature = feature;
        scopeSource = source;
        scopeCaption = caption;
        scopeConsumed = false;
        scopeRoute = route;
        owner = true;
        ++sendDepth;
    }
    ~SendScope() {
        --sendDepth;
        if (!owner) return;
        scopeSource.reset();
        scopeCaption = nil;
        scopeRootMessage = nil;
        scopeRootUsed = false;
        scopeRootPreview = nil;
        scopeRootInput = nil;
        scopeRootOwner = nil;
        scopeRootEdit = nil;
    }
    SendScope(const SendScope &) = delete;
    SendScope &operator=(const SendScope &) = delete;
    bool owner = false;
};

// The exact UTF-8 bytes of a string (an embedded NUL is kept, so CheckCopy sees
// what will be serialized; review item 14).
std::string Utf8Bytes(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    return data ? std::string(static_cast<const char *>(data.bytes), data.length) : std::string();
}

bool On() {
    static const char *key = gen::kNodes[NodeIndex("F14")].prefKey;
    return active && Pref(key);
}

struct Snapshot {
    q::Source source;
    bool normal = false;
    int route = 0;            // 0 main room, 1 open-chat thread detail, 2 Quick
    NSString *stored = nil;   // record.message (normal rooms: ciphertext)
    id owner = nil, input = nil;
    UIView *label = nil;
    id message = nil;         // replyMessage (EX-QUO9 root source)
    int record = -1;          // record class (core quote::Record)
    bool threadNil = false;   // the source record's threadID is nil (a root message)
};

// The preview's source, or nullopt with *why = the step that stopped it (core
// PreviewReason). `notice`: the F23 caption path, which does not need the stored text.
std::optional<Snapshot> Read(UIView *preview, bool notice = false, const char **why = nullptr) {
    int64_t facts[9] = {};
    void *objects[7] = {};
    q::PreviewFacts f;
    f.read = barRoute ? KTCV2F14PreviewSourceBar((__bridge const void *)preview, facts, objects)
                      : KTCV2F14PreviewSource((__bridge const void *)preview, facts, objects);
    NSString *kind = (__bridge_transfer NSString *)objects[0];
    Snapshot s;
    s.stored = (__bridge_transfer NSString *)objects[1];
    s.owner = (__bridge_transfer id)objects[2];
    s.input = (__bridge_transfer id)objects[3];
    id label = (__bridge_transfer id)objects[4];
    id chat = (__bridge_transfer id)objects[5];
    s.message = (__bridge_transfer id)objects[6];
    s.label = [label isKindOfClass:UIView.class] ? label : nil;
    if (f.read == int(q::PreviewRead::Ok)) {
        f.inputClass = [s.input isKindOfClass:inputClass];
        f.kind = kind.length ? std::string(kind.UTF8String ?: "") : std::string();
        f.chat = chat != nil;
        f.record = int(facts[0]);
        f.route = int(facts[5]);
        f.threadNil = facts[6] == 1;
        f.stored = s.stored.length > 0;
        f.normal = facts[0] == int64_t(q::Record::Message);
        // EX-QUO3 (record class per route and kind) is checked inside PreviewReason; the
        // link id is read only for an accepted open-chat source (C3: unknown otherwise).
        if (!f.normal && f.inputClass && !f.kind.empty() && f.chat &&
            q::RecordAccepted(f.record, f.kind, f.route, f.threadNil)) {
            // EX-QUO6: exactly TalkSharedBase.TalkOpenChat and its own Int64 linkID field
            // (F14ChatLink.swift), never the Core Data OpenChat class.
            f.linkClass = facts[8] != -1;
            f.linkSite = facts[8] == 1;
            f.linkPositive = facts[8] == 1 && facts[7] > 0;
            if (f.linkPositive) s.source.link = facts[7];
        }
    }
    if (const char *stop = q::PreviewReason(f, notice)) {
        if (why) *why = stop;
        return std::nullopt;
    }
    s.normal = f.normal;
    s.source.room = facts[1];
    s.source.log = facts[2];
    s.source.user = facts[3];
    s.source.kind = f.kind;
    s.route = f.route;
    s.threadNil = f.threadNil;
    s.record = f.record;
    if (s.route == 1) s.source.thread = facts[4];  // thread detail (open chat only, threadID > 0)
    return s;
}

// The quote the app itself would send: the source body (decrypted in normal rooms).
NSString *NativeQuote(const Snapshot &s) {
    if (!s.stored.length) return nil;
    if (!s.normal) return s.stored;
    @try {
        id plain = decryptImp(cryptoClass, decryptSel, @(s.source.user), s.stored);
        return [plain isKindOfClass:NSString.class] ? plain : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

bool SameSource(KTCV2F14Edit *edit, const q::Source &s) {
    return edit && edit.room == s.room && edit.log == s.log && edit.user == s.user &&
           [edit.kind isEqualToString:@(s.kind.c_str())];
}

// EX-QUO9 (Codex f14root): legacy's root rule. A Quick preview (route 2) of a root message
// (record threadID nil) on an open-chat record, exactly the plain text class (q::PlainTextKind), with its object.
bool RootEligible(const Snapshot &s) {
    return s.route == 2 && s.threadNil && !s.normal && s.record == int(q::Record::OpenChat) &&
           q::PlainTextKind(s.source.kind) && s.message != nil;
}

// At getter time: the composer still shows that same preview, visible, and re-reading it gives
// the same message object, the same composer and the same edited source (no stale root).
// Visible on screen: in a window, non-empty, and no view up to the window hidden or transparent
// (an ancestry deeper than 64 views is not resolved and counts as not visible: refuse).
bool VisibleChain(UIView *view) {
    if (!view.window || view.bounds.size.height <= 0) return false;
    unsigned depth = 0;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01 || ++depth > 64) return false;
    }
    return true;
}
// The Quick preview the room controller shows now (Codex f14root-4): the app's own reference,
// bottomAttachViewController.view.quickThreadView (F14Reflection KTCV2F14CurrentQuick, as legacy
// read it), visible through its window ancestry; never the pending-edit table or a view search.
UIView *ActiveQuickPreview(id owner) {
    if (!owner) return nil;
    UIView *quick = (__bridge_transfer UIView *)KTCV2F14CurrentQuick((__bridge const void *)owner);
    return [quick isKindOfClass:UIView.class] && object_getClass(quick) == quickClass && VisibleChain(quick) ? quick : nil;
}
// A Quick edit is used only while it is what this composer shows (Codex f14root-5): the sending
// input controller's current delegate is the preview's room controller, and that room's current
// Quick preview is this edited preview.
bool QuickIsCurrent(id sender, id owner, UIView *preview) {
    if (!sender || !owner || !preview) return false;
    id room = (__bridge_transfer id)KTCV2F14SenderRoom((__bridge const void *)sender);
    return room == owner && ActiveQuickPreview(owner) == preview;
}

bool CurrentRootMatches() {
    UIView *preview = scopeRootPreview;
    if (!preview || !scopeRootInput || !scopeRootEdit || !scopeRootOwner) return false;
    if (!QuickIsCurrent(scopeRootInput, scopeRootOwner, preview)) return false;
    if ([PendingPreviews() objectForKey:scopeRootInput] != preview) return false;
    if (!VisibleChain(preview)) return false;
    if (objc_getAssociatedObject(preview, &kEditKey) != scopeRootEdit) return false;
    std::optional<Snapshot> now = Read(preview);
    // The open-chat link id too (Codex f14root-2): the one captured at Send.
    const bool sameLink = now && scopeSource && now->source.link && scopeSource->link && *now->source.link == *scopeSource->link;
    return now && RootEligible(*now) && now->message == scopeRootMessage && now->input == scopeRootInput &&
           now->owner == scopeRootOwner &&
           SameSource(scopeRootEdit, now->source) && sameLink;
}

void ShowOverlay(UIView *preview, UIView *label, NSString *text) {
    UILabel *overlay = objc_getAssociatedObject(preview, &kOverlayKey);
    if (!text || !label.superview) { [overlay removeFromSuperview]; return; }
    if (!overlay) {
        overlay = [UILabel new];
        overlay.userInteractionEnabled = NO;
        overlay.lineBreakMode = NSLineBreakByTruncatingTail;
        objc_setAssociatedObject(preview, &kOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (overlay.superview != preview) [preview addSubview:overlay];
    overlay.font = [UIFont systemFontOfSize:14];
    overlay.textColor = UIColor.secondaryLabelColor;
    overlay.backgroundColor = preview.backgroundColor ?: UIColor.systemBackgroundColor;
    overlay.text = text;
    overlay.frame = [label convertRect:label.bounds toView:preview];
}

void Forget(UIView *preview) {
    objc_setAssociatedObject(preview, &kEditKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [(UIView *)objc_getAssociatedObject(preview, &kOverlayKey) removeFromSuperview];
}

// The edit stays only while the preview still shows the same source.
void Refresh(UIView *preview) {
    KTCV2F14Edit *edit = objc_getAssociatedObject(preview, &kEditKey);
    if (!edit) return;
    const auto s = Read(preview);
    if (!On() || !s || !SameSource(edit, s->source)) { Forget(preview); return; }
    ShowOverlay(preview, s->label, edit.caption);
}
}  // namespace

@interface KTCV2F14Press : NSObject
@property(nonatomic, weak) UIView *preview;
- (void)pressed:(UILongPressGestureRecognizer *)recognizer;
@end

@implementation KTCV2F14Press
- (void)pressed:(UILongPressGestureRecognizer *)recognizer {
    UIView *preview = self.preview;
    if (recognizer.state != UIGestureRecognizerStateBegan || !On() || !preview.window) return;
    const char *why = "source";
    const auto s = Read(preview, false, &why);
    if (!s) { Log({{"f", "F14"}, {"ev", "edit"}, {"ok", false}, {"reason", why}}); return; }
    UIResponder *r = preview;
    while (r && ![r isKindOfClass:UIViewController.class]) r = r.nextResponder;
    UIViewController *host = (UIViewController *)r;
    if (!host || host.presentedViewController) return;
    KTCV2F14Edit *edit = objc_getAssociatedObject(preview, &kEditKey);
    NSString *nativeText = NativeQuote(*s);
    NSString *initial = SameSource(edit, s->source) ? edit.caption : nativeText;
    KTCV2F14Edit *draft = [KTCV2F14Edit new];
    draft.room = s->source.room; draft.log = s->source.log; draft.user = s->source.user;
    draft.kind = @(s->source.kind.c_str());
    draft.input = s->input;
    const int route = s->route;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"답장 인용문 편집" message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.text = initial; }];
    [alert addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIView *weakPreview = preview;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        UIView *p = weakPreview;
        NSString *text = weakAlert.textFields.firstObject.text;
        if (!p) return;
        if (!text) text = @"";
        const std::string typed(text.UTF8String ?: ""), native(nativeText.UTF8String ?: "");
        KTCV2F14Edit *current = objc_getAssociatedObject(p, &kEditKey);
        const bool hasCurrent = current && current.room == draft.room && current.log == draft.log &&
                                current.user == draft.user && [current.kind isEqualToString:draft.kind];
        const std::string currentCaption(hasCurrent ? (current.caption.UTF8String ?: "") : "");
        switch (ktcv2::core::quote::DecideConfirm(typed, text.length, native, hasCurrent ? &currentCaption : nullptr)) {
            case ktcv2::core::quote::ConfirmAction::Keep: return;          // B-39: the confirmed caption stays
            case ktcv2::core::quote::ConfirmAction::Native: Forget(p); return;
            case ktcv2::core::quote::ConfirmAction::Reject: {             // B-40/B-41: warn, keep the earlier state
                Log({{"f", "F14"}, {"ev", "edit"}, {"ok", false}, {"reason", "caption"}});
                UIResponder *hr = p;
                while (hr && ![hr isKindOfClass:UIViewController.class]) hr = hr.nextResponder;
                UIViewController *h = (UIViewController *)hr;
                if (h && !h.presentedViewController) {
                    UIAlertController *warn = [UIAlertController alertControllerWithTitle:@"인용문을 바꾸지 않았습니다"
                        message:@"비어 있거나 공백뿐인 인용문, 1000자를 넘는 인용문은 쓸 수 없습니다."
                        preferredStyle:UIAlertControllerStyleAlert];
                    [warn addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:nil]];
                    [h presentViewController:warn animated:YES completion:nil];
                }
                return;
            }
            case ktcv2::core::quote::ConfirmAction::Set: break;
        }
        draft.caption = text;
        objc_setAssociatedObject(p, &kEditKey, draft, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (draft.input) [PendingPreviews() setObject:p forKey:draft.input];
        Refresh(p);
        Log({{"f", "F14"}, {"ev", "edit"}, {"ok", true}, {"state", route}});
    }]];
    [host presentViewController:alert animated:YES completion:nil];
}
@end

namespace {
// Reply previews seen by layout (weak): the send button finds its composer's preview
// here when there is no edit (F23 notice caption).
NSHashTable<UIView *> *Previews() {
    static NSHashTable<UIView *> *previews = [NSHashTable weakObjectsHashTable];
    return previews;
}

// One line per reason code, at most 8 of each per run (C7: fixed codes only). Every
// early return of the notice caption path logs `f=F14 ev=quote_caption ok=0 reason=<code>`.
void CaptionLog(bool ok, const char *why, const char *via = nullptr) {
    static NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    NSString *key = @(why ?: "ok");
    const unsigned n = counts[key].unsignedIntValue;
    if (n >= 8) return;
    counts[key] = @(n + 1);
    if (ok) Log({{"f", "F14"}, {"ev", "quote_caption"}, {"ok", true}, {"via", via ?: "none"}});
    else Log({{"f", "F14"}, {"ev", "quote_caption"}, {"ok", false}, {"reason", why}, {"via", via ?: "none"}});
}

// The send's reply preview (EX-QUO4, EX-QUO7): core/view_search from the send bar up to
// five ancestors (legacy FindPreview), exact preview class, visible, non-empty; depth 9
// and scroll views (message list, text views) bound where a preview may be; 512 nodes
// per ancestor. A hit is used only when that search was complete and unique; else the
// one visible preview layout saw (weak table). nil with *why = no_preview |
// multiple_previews | incomplete_search.
UIView *SendPreview(id bar, const char **why, const char **via, Class cls) {
    namespace vs = core::viewsearch;
    auto kids = [](const void *n, const auto &fn) {
        for (UIView *child in ((__bridge UIView *)n).subviews) fn((__bridge const void *)child);
    };
    auto visible = [](const void *n) {
        UIView *v = (__bridge UIView *)n;
        return !v.hidden && v.alpha > 0.01;
    };
    auto match = [cls](const void *n) {
        UIView *v = (__bridge UIView *)n;
        return object_getClass(v) == cls && v.bounds.size.height > 0;
    };
    auto skip = [](const void *n) { return [(__bridge UIView *)n isKindOfClass:UIScrollView.class]; };
    bool cut = false;
    UIView *root = [bar isKindOfClass:UIView.class] ? bar : nil;
    for (unsigned up = 0; root && up < 5; ++up, root = root.superview) {
        unsigned budget = 512;
        vs::Result r;
        vs::Search((__bridge const void *)root, 0, 9, &budget, kids, visible, match, skip, &r);
        switch (vs::Conclude(r)) {
            case vs::Outcome::Found: *via = "bar"; return (__bridge UIView *)r.found;
            case vs::Outcome::Multiple: *why = q::LookupReason(1, true); return nil;
            case vs::Outcome::Incomplete:
                if (r.found) { *why = q::LookupReason(1, false, true); return nil; }  // a hit not proven unique
                cut = true;
                break;
            case vs::Outcome::None: break;
        }
        if (cut) break;  // a wider ancestor would only cut again: try the layout table
    }
    if (cls != previewClass) { *why = q::LookupReason(0, false, cut); return nil; }  // Quick: the bar search only
    UIView *only = nil;
    unsigned count = 0;
    for (UIView *preview in Previews()) {
        if (!preview.window || object_getClass(preview) != previewClass || preview.hidden ||
            preview.alpha <= 0.01 || preview.bounds.size.height <= 0 || preview == only) continue;
        only = preview;
        ++count;
    }
    if (const char *stop = q::LookupReason(count, count > 1, cut && !count)) { *why = stop; return nil; }
    *via = "table";
    return only;
}

// SPEC F23 인용 문구 계약: for a reply to a join/leave notice in an open chat's main
// room, the caption the registry knows for exactly that source (F23 reads its own
// switch), or nil. The snapshot is returned for the scope.
NSString *NoticeCaption(id input, id bar, std::optional<Snapshot> *out) {
    const char *why = nullptr, *via = nullptr;
    UIView *preview = SendPreview(bar, &why, &via, previewClass);
    if (!preview) { CaptionLog(false, why); return nil; }
    std::optional<Snapshot> s = Read(preview, true, &why);
    if (!s) { CaptionLog(false, why, via); return nil; }
    if ((why = q::NoticeReason(s->source, s->normal, s->route, s->input == input))) {
        CaptionLog(false, why, via);
        return nil;
    }
    NSString *caption = QueryQuoteCaption(s->source.room, *s->source.link, s->source.log);
    if (!caption.length) { CaptionLog(false, "no_caption", via); return nil; }
    CaptionLog(true, nullptr, via);
    *out = s;
    return caption;
}

void Attach(UIView *preview) {
    if ([preview isKindOfClass:previewClass]) [Previews() addObject:preview];
    if (On() && !objc_getAssociatedObject(preview, &kPressKey)) {
        KTCV2F14Press *handler = [KTCV2F14Press new];
        handler.preview = preview;
        UILongPressGestureRecognizer *press =
            [[UILongPressGestureRecognizer alloc] initWithTarget:handler action:@selector(pressed:)];
        press.minimumPressDuration = 0.55;
        press.cancelsTouchesInView = NO;
        [preview addGestureRecognizer:press];
        objc_setAssociatedObject(preview, &kPressKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    Refresh(preview);
}

void Layout(id self, SEL sel) {
    originalLayout(self, sel);
    if (NSThread.isMainThread && [self isKindOfClass:previewClass]) Attach(self);
}

void QuickLayout(id self, SEL sel) {
    originalQuickLayout(self, sel);
    if (NSThread.isMainThread && [self isKindOfClass:quickClass]) Attach(self);
}

void Send(id self, SEL sel, id bar, id button) {
    if (!NSThread.isMainThread) return originalSend(self, sel, bar, button);  // never touches the scope
    UIView *preview = [PendingPreviews() objectForKey:self];
    KTCV2F14Edit *edit = preview ? objc_getAssociatedObject(preview, &kEditKey) : nil;
    std::optional<Snapshot> s;
    if (On() && NSThread.isMainThread && sendDepth == 0 && edit && preview.window) s = Read(preview);
    // The edit belongs to this composer and its preview still shows that source.
    // A Quick edit (route 2) opens the scope only while it is the preview this composer shows
    // (Codex f14root-5: a stale Quick edit must not rewrite an ordinary reply to the same source).
    const bool scoped = s && s->input == self && SameSource(edit, s->source) &&
                        (s->route != 2 || QuickIsCurrent(self, s->owner, preview));
    if (!scoped) {
        // No edit of this composer: a reply to a join/leave notice takes the F23 caption
        // through the same scope (one src_message copy, depth 1, main thread, C10 exception 2).
        std::optional<Snapshot> notice;
        NSString *caption = nil;
        if (active && sendDepth != 0) CaptionLog(false, "depth");
        else if (active && edit && edit.input == self) CaptionLog(false, "edit_pending");  // this composer's own edit waits
        else if (active) caption = NoticeCaption(self, bar, &notice);
        if (!caption) {
            SendScope depth;
            originalSend(self, sel, bar, button);
            return;
        }
        {
            SendScope scope(notice->source, caption, notice->route, "F23");
            originalSend(self, sel, bar, button);
        }
        if (!scopeConsumed)
            Log({{"f", "F23"}, {"ev", "send"}, {"ok", false}, {"reason", "not_serialized"}, {"state", notice->route}});
        return;
    }
    {
        SendScope scope(s->source, edit.caption, s->route, "F14");
        // EX-QUO9: a root Quick comment on an open-chat text message only, and the preview the
        // room controller shows now (its quickThreadView) is this edited one (Codex f14root-2..4).
        if (RootEligible(*s)) {  // the scope is open only for the current Quick preview (above)
            scopeRootMessage = s->message;
            scopeRootPreview = preview;
            scopeRootInput = self;
            scopeRootOwner = s->owner;
            scopeRootEdit = edit;
        }
        originalSend(self, sel, bar, button);
    }
    const bool consumed = scopeConsumed;
    if (consumed) Forget(preview);  // the reply went out with the edit; the next reply starts native
    else Log({{"f", "F14"}, {"ev", "send"}, {"ok", false}, {"reason", "not_serialized"}, {"state", s->route}});
}

bool Integer(id value, int64_t *out) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID())
        return false;
    const char *t = [(NSNumber *)value objCType];
    if (!t || t[1] || !std::strchr("cCsSiIlLqQ", t[0])) return false;
    *out = [(NSNumber *)value longLongValue];
    return true;
}

const char *Reason(q::CopyRefusal r) {
    switch (r) {
        case q::CopyRefusal::Caption: return "caption";
        case q::CopyRefusal::Shape: return "shape";
        case q::CopyRefusal::Identity: return "identity";
        case q::CopyRefusal::Kind: return "kind";
        default: return "none";
    }
}

// The reply payload copy, or nil (the native object is serialized).
NSDictionary *Copy(id object) {
    if (![object isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *d = object;
    id message = d[@"src_message"];
    if (![message isKindOfClass:NSString.class]) return nil;  // not a reply payload: untouched
    q::Draft draft;
    draft.srcMessage = Utf8Bytes(message);
    int64_t v = 0;
    if (Integer(d[@"src_logId"], &v)) draft.srcLogId = v;
    if (Integer(d[@"src_userId"], &v)) draft.srcUserId = v;
    if (Integer(d[@"src_type"], &v)) draft.srcType = v;
    if (d[@"src_linkId"] && Integer(d[@"src_linkId"], &v)) draft.srcLinkId = v;
    else if (d[@"src_linkId"]) return nil;
    NSString *caption = scopeCaption;
    const q::CopyRefusal r = q::CheckCopy(draft, *scopeSource, Utf8Bytes(caption), caption.length);
    scopeConsumed = true;  // one attempt per send, also on refusal (never two different payloads)
    if (r != q::CopyRefusal::None) {
        Log({{"f", scopeFeature}, {"ev", "send"}, {"ok", false}, {"reason", Reason(r)}, {"state", scopeRoute}});
        return nil;
    }
    NSMutableDictionary *copy = [d mutableCopy];
    copy[@"src_message"] = caption;
    [copy removeObjectForKey:@"src_mentions"];  // ranges of the old quote
    Log({{"f", scopeFeature}, {"ev", "send"}, {"ok", true}, {"state", scopeRoute}});
    CountRun(scopeFeature);
    return [copy copy];
}

// 25.11.3 (kBar): one send serializes several quote-shaped dictionaries (legacy log
// serializer5/quote3/copy1), so the first one is not necessarily the transmitted draft. Only the
// serialization made by a reply attachment builder's own Dictionary.toString call counts (legacy
// draftReturnVM / feedDraftReturnVM): its pinned return address (set at install from the
// quote.bar.* rows, whose digest fixes the bl before it) must be one of the caller frames.
uintptr_t barReplyReturn = 0, barFeedReturn = 0;
bool BarBuilderOnStack() {
    unsigned frames = 0;
    for (NSNumber *address in [NSThread callStackReturnAddresses]) {
        if (++frames > 40) break;
        const uintptr_t at = reinterpret_cast<uintptr_t>(
            ptrauth_strip(reinterpret_cast<void *>(address.unsignedLongValue), ptrauth_key_return_address));
        if (at == barReplyReturn || at == barFeedReturn) return true;
    }
    return false;
}

// SPEC C10 exception 2: everything outside the send scope is the original call.
id JSON(id self, SEL sel, id object, NSUInteger options, NSError **error) {
    if (!NSThread.isMainThread) return originalJSON(self, sel, object, options, error);  // before any scope read
    if (!scopeSource || scopeConsumed || sendDepth != 1) return originalJSON(self, sel, object, options, error);
    if (barRoute && !BarBuilderOnStack()) return originalJSON(self, sel, object, options, error);  // not consumed
    NSDictionary *copy = Copy(object);
    return originalJSON(self, sel, copy ?: object, options, error);
}

// EX-QUO9 (SPEC C10 exception 2b, 2026-12-03): the reply-context source witness
// bridge (F14RootBridge.h, site quote.root.context_source_getter, abi.json
// quote.root.context_source_swap). The native result is returned unchanged unless it is nil
// and every fact holds (core RootSourceReason); then the Quick preview's own root message is
// returned +1, once per send. The app's quote builder makes its src_* dictionary from it and
// the JSON copy (C10 exception 2) replaces src_message as for every other route.
uintptr_t StripCode(uintptr_t address) {
    return reinterpret_cast<uintptr_t>(ptrauth_strip(reinterpret_cast<void *>(address), ptrauth_key_return_address));
}
bool QuickSendOnStack() {
    const uintptr_t want = SiteAddress(gen::kSite_quote_root_quick_main_send);
    if (!want) return false;
    unsigned frames = 0;
    for (NSNumber *address in [NSThread callStackReturnAddresses]) {
        if (++frames > 32) break;
        if (StripCode(address.unsignedLongValue) == want + 0xc) return true;
    }
    return false;
}
bool (*quickSendCheck)() = &QuickSendOnStack;  // host tests stand in for the real stack
unsigned rootLogs = 0;
void RootLog(bool ok, const char *reason) {
    if (rootLogs >= 24) return;  // per run (C7: codes only)
    ++rootLogs;
    Log({{"f", "F14"}, {"ev", "root_source"}, {"ok", ok}, {"reason", reason ? reason : "-"}});
}
}  // namespace

void *KTCV2F14RootOriginal = nullptr;
extern "C" const void *KTCV2F14RootSource(const void *result, uintptr_t caller, uintptr_t table) {
    using namespace ktcv2;
    if (result) return result;  // the native value always wins (nothing read, nothing logged)
    if (!NSThread.isMainThread) return result;
    q::RootSourceFacts f;
    f.nativeNil = true;
    f.mainThread = true;
    f.scopeOpen = scopeSource.has_value() && sendDepth == 1 && !std::strcmp(scopeFeature, "F14");
    if (!f.scopeOpen) return result;  // no F14 edit scope: not ours to explain
    f.quickRoute = scopeRoute == 2;
    f.rootSource = scopeRootMessage != nil;  // set only for RootEligible sources (route 2, threadNil)
    f.haveMessage = scopeRootMessage != nil;
    f.openChatText = scopeRootMessage != nil;  // RootEligible checked the record and kind
    f.unused = !scopeRootUsed && !scopeConsumed;
    const uintptr_t pinned = SiteAddress(gen::kSite_quote_root_context_caller);
    f.callerPinned = pinned && StripCode(caller) == pinned + 0x38;
    f.quickSendOnStack = f.callerPinned && quickSendCheck();
    f.tablePinned = rootTable != 0 && table == rootTable;
    // The re-read (Swift Mirror) only once everything cheaper holds.
    if (scopeRootChecking) {  // re-entered while re-reading (Codex f14root-2): never a second answer
        RootLog(false, "reentry");
        return result;
    }
    if (f.quickRoute && f.rootSource && f.unused && f.callerPinned && f.tablePinned && f.quickSendOnStack) {
        struct Checking {  // restored on every exit, also when the read throws (Codex f14root-3)
            Checking() { scopeRootChecking = true; }
            ~Checking() { scopeRootChecking = false; }
        } checking;
        f.currentMatches = CurrentRootMatches();
        f.unused = !scopeRootUsed && !scopeConsumed;  // again: the read may have changed them
    }
    if (const char *why = q::RootSourceReason(f)) {
        RootLog(false, why);
        return result;
    }
    scopeRootUsed = true;
    RootLog(true, nullptr);
    return (__bridge_retained const void *)scopeRootMessage;  // +1, as the native getter returns
}

namespace {
KTCV2_F14_ROOT_BRIDGE(KTCV2F14RootBridge)

const char *Resolve() {
    inputClass = objc_lookUpClass(gen::kSites[gen::kSite_quote_composer_send_button].cls);
    previewClass = objc_lookUpClass(gen::kSites[gen::kSite_quote_reply_preview_init_frame].cls);
    // 25.11.3 (kBar): no Quick route; its init_frame row is that version's placeholder.
    quickClass = barRoute ? Nil : objc_lookUpClass(gen::kSites[gen::kSite_quote_quick_preview_init_frame].cls);
    const Site &decrypt = gen::kSites[gen::kSite_history_crypto_decrypt];
    cryptoClass = objc_lookUpClass(decrypt.cls);
    decryptSel = sel_registerName(decrypt.selector);
    Method dm = cryptoClass ? class_getClassMethod(cryptoClass, decryptSel) : nullptr;
    if (!inputClass || !previewClass || (!barRoute && !quickClass) || !dm) return "classes";
    decryptImp = reinterpret_cast<CryptFn>(method_getImplementation(dm));
    return nullptr;
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F14(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F14")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    // Route variants (feature.json optional_sites): 26.x ChatInputController (common preview base,
    // room inputController, thread detail, Quick, EX-QUO9 root) or 25.11.3 (iOS 16)
    // ChatInputBarController (room fields with inputBarController, the reply attachment builders).
    // Exactly one must verify; a half-verified group stops F14 before any hook.
    const uint16_t kModern[] = {gen::kSite_quote_fields_preview_base, gen::kSite_receipts_fields_base_chatting_controller,
                                gen::kSite_quote_quick_preview_init_frame, gen::kSite_quote_fields_quick_preview,
                                gen::kSite_quote_fields_base_thread_controller, gen::kSite_quote_root_context_source_getter,
                                gen::kSite_quote_root_shared_exit, gen::kSite_quote_root_retain_x19_stub,
                                gen::kSite_quote_root_context_caller, gen::kSite_quote_root_quick_main_send,
                                gen::kSite_quote_fields_chat_input_controller};
    const uint16_t kBar[] = {gen::kSite_quote_fields_room_bar_controller, gen::kSite_quote_bar_reply_attachment_builder,
                             gen::kSite_quote_bar_feed_attachment_builder};
    const char *variantWhy = nullptr;
    const VariantState modern = CheckVariant(kModern, sizeof(kModern) / sizeof(kModern[0]), &variantWhy);
    if (modern == VariantState::Bad) return {false, variantWhy};
    const VariantState bar = CheckVariant(kBar, sizeof(kBar) / sizeof(kBar[0]), &variantWhy);
    if (bar == VariantState::Bad) return {false, variantWhy};
    if ((modern == VariantState::Ready) == (bar == VariantState::Ready)) return {false, "route_variant"};
    barRoute = bar == VariantState::Ready;
    if (barRoute) {
        // Each builder's only bl to the Dictionary.toString stub ends just before this offset
        // (decisions quote.bar.*; legacy KTC25113ReplyQuote draftReturnVM / feedDraftReturnVM).
        barReplyReturn = SiteAddress(gen::kSite_quote_bar_reply_attachment_builder) + 0xee8;
        barFeedReturn = SiteAddress(gen::kSite_quote_bar_feed_attachment_builder) + 0xa68;
    }
    if (const char *why = Resolve()) return {false, why};
    // Each hook writes its original straight into the slot its replacement reads,
    // before the replacement is reachable (review H3: JSON runs on any thread).
    InstallOutcome r = HookObjC(gen::kSite_quote_composer_send_button, reinterpret_cast<IMP>(&Send),
                                reinterpret_cast<IMP *>(&originalSend));
    if (!r.ok) return r;
    r = HookObjCInherited(gen::kSite_quote_reply_preview_init_frame, "layoutSubviews", "v16@0:8",
                          reinterpret_cast<IMP>(&Layout), reinterpret_cast<IMP *>(&originalLayout));
    if (!r.ok) return r;  // the send hook alone only counts depth; no scope can open
    if (!barRoute) {
        r = HookObjCInherited(gen::kSite_quote_quick_preview_init_frame, "layoutSubviews", "v16@0:8",
                              reinterpret_cast<IMP>(&QuickLayout), reinterpret_cast<IMP *>(&originalQuickLayout));
        if (!r.ok) return r;
    }
    r = HookFoundationJSON(reinterpret_cast<IMP>(&JSON), reinterpret_cast<IMP *>(&originalJSON));
    if (!r.ok) return r;  // no JSON hook: edits can be made but never sent, so stay OFF
    if (barRoute) {  // 25.11.3: no Quick route, so no EX-QUO9 root witness (kModern Absent)
        Log({{"f", "F14"}, {"ev", "root_install"}, {"ok", false}, {"reason", "bar_route"}});
        active = true;
        return {true, nullptr};
    }
    // EX-QUO9: the root Quick source witness. Its sites were verified with the node above; if
    // the hook itself fails, root Quick edits stay native (not_serialized) and the rest of F14 works.
    // Codex f14root: the live witness table slot must point at the getter (as legacy checked);
    // the table address is then compared with the caller's x1 at every call.
    const uint16_t getterSite = gen::kSite_quote_root_context_source_getter;
    const uintptr_t getter = SiteAddress(getterSite);
    const uintptr_t table = getter ? getter - gen::kSites[getterSite].vm + gen::ActiveTarget().witnesses[gen::kWitness_quote_root_context_source_swap].table : 0;
    const uintptr_t slot = table + gen::ActiveTarget().witnesses[gen::kWitness_quote_root_context_source_swap].slot;
    const bool witnessOk = getter && ImageRangeReadable(gen::kSites[getterSite].image, slot, sizeof(void *)) &&
        reinterpret_cast<uintptr_t>(ptrauth_strip(*reinterpret_cast<void *const *>(slot), ptrauth_key_function_pointer)) == getter;
    if (witnessOk) {
        r = HookFunction(gen::kSite_quote_root_context_source_getter, reinterpret_cast<void *>(&KTCV2F14RootBridge),
                         &KTCV2F14RootOriginal);
        if (r.ok) rootTable = table;
    } else {
        r = {false, "witness"};
    }
    Log({{"f", "F14"}, {"ev", "root_install"}, {"ok", r.ok}, {"reason", r.ok ? "-" : (r.reason ? r.reason : "hook")}});
    active = true;
    return {true, nullptr};
}
