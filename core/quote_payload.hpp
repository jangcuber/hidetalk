// F14 답장 인용문 편집 / F36 저장된 인용 갱신: quote decisions (SPEC F14, F36,
// EX-QUO2, EX-SQ1, EX-SQ2, C3). Pure. The app-side hook layer is not built yet
// (SPEC F14/F36 "v2 상태"); these rules are what any route must apply.
#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace ktcv2 { namespace core { namespace quote {

// ---- F14: the outgoing transmission copy ----

// The reply being sent, as the composer knows it (the edit's identity).
struct Source {
    int64_t room = 0, log = 0, user = 0;  // source message chatID / serverLogID / author
    std::optional<int64_t> thread;        // open-chat thread detail reply
    std::optional<int64_t> link;          // open-chat link id
    std::string kind;                     // source model class (Swift name)
};

// The fields of the native draft dictionary the copy depends on.
struct Draft {
    std::optional<std::string> srcMessage;
    std::optional<int64_t> srcLogId, srcUserId, srcType, srcLinkId;
    bool srcLogIdPositive() const { return srcLogId && *srcLogId > 0; }
};

enum class CopyRefusal {
    None,
    Caption,      // empty, blank, too long, NUL, or identical to the native quote
    Shape,        // draft fields missing or not integers of the expected sign
    Identity,     // draft points at another message/author/link than the edited source
    Kind,         // source type not supported on this route (photo, video, ...)
};

constexpr size_t kMaxCaptionUnits = 1000;  // UTF-16 units, as the legacy composer limit

// Plain-text kinds a reply quote may be edited on (the legacy lists for this app line). Thread
// detail replies quote a text or a reply; main-room replies also the open-chat
// join/leave feed rows (F23 shares this copy).
// The plain text message class. Its module moved between app lines (26.9.2 builds it in
// the main executable as KakaoTalk.TextMessage, 26.10 in TalkAppBase); each is the app's
// own exact class name, never a prefix or substring match.
inline bool PlainTextKind(const std::string &kind) {
    return kind == "TalkAppBase.TextMessage" || kind == "KakaoTalk.TextMessage";
}

inline bool KindAllowed(const Source &s) {
    if (PlainTextKind(s.kind)) return true;
    if (s.thread) return s.kind == "TalkAppBase.ReplyMessage";
    return s.kind == "TalkAppBase.OpenLinkJoinMessage" || s.kind == "TalkAppBase.LeaveMessage";
}

// The source record class a reply preview carries (F14 reflection, exact type names).
enum class Record : int { Message = 0, OpenChat = 1, ViewOnly = 2 };

// EX-QUO3 (2026-12-01): in 26.10 an open-chat join/leave notice may carry a
// ViewOnlyMessageRecord (svc.feed_cell and F23 accept it). A reply preview's record is
// accepted as: MessageRecord on the main room and Quick routes (never thread detail),
// OpenChatMessageRecord on every route, ViewOnlyMessageRecord only on the main room
// (route 0) for a TalkAppBase.OpenLinkJoinMessage / LeaveMessage whose record
// threadID is nil (a room-body notice). Anything else is not a source (C3).
inline bool RecordAccepted(int record, const std::string &kind, int route, bool threadNil) {
    switch (record) {
        case int(Record::Message): return route == 0 || route == 2;
        case int(Record::OpenChat): return route >= 0 && route <= 2;
        case int(Record::ViewOnly):
            return route == 0 && threadNil &&
                   (kind == "TalkAppBase.OpenLinkJoinMessage" || kind == "TalkAppBase.LeaveMessage");
        default: return false;
    }
}

// SPEC F23 인용 문구 계약 (review item 15, 2026-12-01): the F14 send scope asks the
// caption registry only for an open-chat main-room reply whose source is a join or
// leave notice with positive room, link and source log ids.
inline bool NoticeCaptionSource(const Source &s, bool normalRoom, int route) {
    return !normalRoom && route == 0 && !s.thread && s.link && *s.link > 0 && s.room > 0 && s.log > 0 &&
           (s.kind == "TalkAppBase.OpenLinkJoinMessage" || s.kind == "TalkAppBase.LeaveMessage");
}

// The notice path after a preview was read: the composer that pressed send must
// own the preview, and the source must be a notice NoticeCaptionSource accepts.
inline const char *NoticeReason(const Source &s, bool normalRoom, int route, bool sameComposer) {
    if (!sameComposer) return "input_mismatch";
    if (!NoticeCaptionSource(s, normalRoom, route)) return "not_notice";
    return nullptr;
}

// ---- F14 preview reading / F23 notice caption: why a step stopped (C7 codes only) ----
// 2026-12-01 (F23 retest on build-m5m): a reply to a join notice in a test open chat sent the native
// quote and no registry query ran, so every early return of the notice path names
// its step. Codes and fixed strings only; never text or IDs.

// KTCV2F14PreviewSource result (F14Reflection.swift): 1 read, else the first failed step.
enum class PreviewRead : int {
    Ok = 1, Args = -1, ViewClass = -2, InThread = -3, ReplyMessage = -4, Record = -5,
    Delegate = -6, InputController = -7, Route = -8, RecordClass = -9, Ids = -10,
};

inline const char *PreviewReadReason(int code) {
    switch (code) {
        case int(PreviewRead::Ok): return nullptr;
        case int(PreviewRead::Args): return "read_args";
        case int(PreviewRead::ViewClass): return "read_view_class";
        case int(PreviewRead::InThread): return "read_in_thread";
        case int(PreviewRead::ReplyMessage): return "read_reply_message";
        case int(PreviewRead::Record): return "read_record";
        case int(PreviewRead::Delegate): return "read_delegate";
        case int(PreviewRead::InputController): return "read_input_controller";
        case int(PreviewRead::Route): return "read_route";
        case int(PreviewRead::RecordClass): return "read_record_class";
        case int(PreviewRead::Ids): return "read_ids";
        default: return "read_unknown";
    }
}

// What the glue saw of one reply preview, in the order Read checks it.
struct PreviewFacts {
    int read = 0;               // KTCV2F14PreviewSource result
    bool inputClass = false;    // the screen's inputController is the composer class
    std::string kind;           // reply model kind (Swift name), empty when unknown
    bool chat = false;          // the preview's chat object is present
    int record = -1;            // Record class code
    int route = 0;
    bool threadNil = false;     // the record's threadID is nil
    bool stored = false;        // the record's stored text is present and non-empty
    bool normal = false;        // record == Message (normal room)
    // open chat only (normal == false):
    bool linkClass = false;     // the chat object is the verified OpenChat class
    bool linkSite = false;      // its linkID implementation is the verified site
    bool linkPositive = false;  // linkID > 0
};

// nullptr when the preview is a usable source, else the step that stopped it.
// The edit path (F14 long press, overlay) needs the stored text (the native quote
// it starts from); the notice path (F23 caption) does not: the legacy notice path
// (KTCOpenChatFeedReflection replyQuotePreviewSnapshot) never required it.
inline const char *PreviewReason(const PreviewFacts &f, bool notice) {
    if (const char *why = PreviewReadReason(f.read)) return why;
    if (!f.inputClass) return "input_class";
    if (f.kind.empty()) return "kind";
    if (!f.chat) return "chat";
    if (!RecordAccepted(f.record, f.kind, f.route, f.threadNil)) return "record";
    if (!notice && !f.stored) return "stored";
    if (!f.normal) {
        if (!f.linkClass) return "link_class";
        if (!f.linkSite) return "link_site";
        if (!f.linkPositive) return "link_value";
    }
    return nullptr;
}

// The send-time preview lookup (legacy FindPreview: from the send bar's view tree,
// exact preview class, visible; two candidates are ambiguous).
// Review round 2 B14: a search cut short by its depth/node budget cannot prove a
// single candidate (incomplete_search).
inline const char *LookupReason(unsigned found, bool multiple, bool incomplete = false) {
    if (multiple) return "multiple_previews";
    if (incomplete) return "incomplete_search";
    return found ? nullptr : "no_preview";
}

// Full audit B-41: blank also means Unicode white space only (NBSP, ideographic space,
// the U+2000 block, line/paragraph separators, BOM...), as the legacy tweak rejects.
inline bool Blank(const std::string &s) {
    size_t i = 0;
    while (i < s.size()) {
        const unsigned char c = (unsigned char)s[i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f') { ++i; continue; }
        uint32_t cp = 0;
        size_t len = 0;
        if (c >= 0xC0 && c < 0xE0) { cp = c & 0x1F; len = 2; }
        else if (c >= 0xE0 && c < 0xF0) { cp = c & 0x0F; len = 3; }
        else return false;
        if (i + len > s.size()) return false;
        for (size_t k = 1; k < len; ++k) {
            const unsigned char d = (unsigned char)s[i + k];
            if ((d & 0xC0) != 0x80) return false;
            cp = (cp << 6) | (d & 0x3F);
        }
        const bool space = cp == 0x85 || cp == 0xA0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200B) || cp == 0x2028 ||
                           cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000 || cp == 0xFEFF || cp == 0x180E;
        if (!space) return false;
        i += len;
    }
    return true;
}

// Full audit B-39/B-40: what the edit dialog's Confirm does with the typed text.
//  Keep   the text is the caption already in effect (reopened and confirmed): unchanged.
//  Native the text is the native quote again: the edit is dropped.
//  Reject the text cannot be a caption (empty, blank, NUL, too long): a warning is shown
//         and the earlier state (edit or native) stays.
//  Set    a new caption.
enum class ConfirmAction { Keep, Native, Reject, Set };
inline ConfirmAction DecideConfirm(const std::string &text, size_t textUnits, const std::string &native,
                                   const std::string *current) {
    if (current && text == *current) return ConfirmAction::Keep;
    if (text == native) return ConfirmAction::Native;
    if (text.empty() || textUnits == 0 || textUnits > kMaxCaptionUnits || Blank(text) || text.find('\0') != std::string::npos)
        return ConfirmAction::Reject;
    return ConfirmAction::Set;
}

// SPEC C10 exception 2b (2026-12-03, EX-QUO9): the reply-context source witness
// of a Quick comment on the ROOT message returns nil, so the app builds no src_* quote. F14
// returns the preview's existing root message instead, only when every fact holds. The first
// failing fact names the code (C7); nullptr = replace. `nativeNil` false never replaces
// (the native value always wins).
struct RootSourceFacts {
    bool nativeNil = false;     // the original getter returned nil
    bool mainThread = false;
    bool scopeOpen = false;     // F14's own send scope (an edit of this composer), depth 1
    bool quickRoute = false;    // the preview is a Quick preview (route 2)
    bool rootSource = false;    // its record's threadID is nil (a root message, not a comment)
    bool haveMessage = false;   // the preview's replyMessage object was read
    bool openChatText = false;  // an open-chat record and exactly the plain text class (PlainTextKind, legacy's rule)
    bool currentMatches = false;  // re-read now: the same visible preview of this composer, same
                                  // message object, same edited source (Codex f14root: no stale root)
    bool unused = false;        // not replaced yet in this send, and the JSON copy not done yet
    bool callerPinned = false;  // return address == quote.root.context_caller + 0x38
    bool quickSendOnStack = false;  // quote.root.quick_main_send + 0xc among the return addresses
    bool tablePinned = false;   // the caller's witness table is the pinned one (slot checked at install)
};
inline const char *RootSourceReason(const RootSourceFacts &f) {
    if (!f.nativeNil) return "native";
    if (!f.mainThread) return "thread";
    if (!f.scopeOpen) return "scope";
    if (!f.quickRoute) return "route";
    if (!f.rootSource) return "not_root";
    if (!f.haveMessage) return "message";
    if (!f.openChatText) return "kind";
    if (!f.unused) return "used";
    if (!f.callerPinned) return "caller";
    if (!f.tablePinned) return "table";
    if (!f.quickSendOnStack) return "quick_send";
    if (!f.currentMatches) return "stale";
    return nullptr;
}

// The copy changes src_message to `caption` and drops src_mentions (its ranges
// describe the old quote). Everything else - the source record, ids, type,
// author, the reply body and its mentions - is the native value. A sent reply is
// never touched (the copy exists only for this serialization).
inline CopyRefusal CheckCopy(const Draft &d, const Source &s, const std::string &caption, size_t captionUnits) {
    if (caption.empty() || captionUnits == 0 || captionUnits > kMaxCaptionUnits || Blank(caption) ||
        caption.find('\0') != std::string::npos)
        return CopyRefusal::Caption;
    if (!d.srcMessage || !d.srcLogIdPositive() || !d.srcUserId || *d.srcUserId < 0 || !d.srcType || *d.srcType < 0)
        return CopyRefusal::Shape;
    if (s.room <= 0 || s.log <= 0 || s.user < 0 || (s.thread && *s.thread <= 0) || (s.link && *s.link <= 0))
        return CopyRefusal::Identity;
    if (*d.srcLogId != s.log || *d.srcUserId != s.user) return CopyRefusal::Identity;
    if (s.link.has_value() != d.srcLinkId.has_value() || (s.link && *s.link != *d.srcLinkId))
        return CopyRefusal::Identity;
    if (!KindAllowed(s)) return CopyRefusal::Kind;
    if (caption == *d.srcMessage) return CopyRefusal::Caption;  // nothing to change: native path
    return CopyRefusal::None;
}

// ---- F36 / EX-QUO2: showing a saved quote as the source's current text ----

struct SavedQuote {
    std::string wire;                       // the quote text stored with the reply (src_message)
    std::string current;                    // the source's current body (decrypted, raw: no F13 display)
    std::optional<std::string> peerCache;   // the app's cached source text, if it has one
    bool hasHistory = false;                // source extraInfo has a modifyHistory array
    bool historyInvalid = false;            // a modifyHistory is present but malformed or over the bound
    std::vector<std::string> priors;        // decoded earlier revisions (when hasHistory)
    std::optional<int32_t> revision;        // source extraInfo.revision (Int32); no longer decides (D-55)
};

enum class SavedRefusal {
    None,
    Same,          // the quote already is the current text
    NotRaw,        // current carries an F13 display marker (never quote a display copy, EX-HIS3)
    Cache,         // the app's own cache disagrees with the current text
    NoProvenance,  // EX-SQ1 / EX-QUO2: the source has no native edit provenance
    CustomQuote,   // the quote is none of the source's revisions (an F14 custom quote): keep as sent
    History,       // a present modifyHistory could not be read: provenance unknown, keep the quote
};

// F13's display separator; a current text containing it is a display copy.
inline constexpr const char *kHistoryMarker = "\n\n\xE2\x86\xB6 \xEC\x88\x98\xEC\xA0\x95 \xEC\xA0\x84";  // "\n\n↶ 수정 전"

// Review round 2 B6: whether the source's extraInfo has a top-level modifyHistory is
// decided from the decoded JSON (`present`), not from the raw text (an escaped key
// spelling misses a substring search). Present and parsed: its priors decide. Present
// and an empty array: a history with no earlier text (a custom quote is kept). Present
// but not readable: invalid (keep the quote). Only an absent field takes the
// revision-only fallback (EX-QUO2).
inline void SetHistoryState(SavedQuote *q, bool present, bool parsedOk, bool parsedEmpty) {
    q->hasHistory = false;
    q->historyInvalid = false;
    if (!present) { q->priors.clear(); return; }
    if (parsedOk) { q->hasHistory = true; return; }
    q->priors.clear();
    if (parsedEmpty) { q->hasHistory = true; return; }
    q->historyInvalid = true;
}

inline SavedRefusal CheckSavedQuote(const SavedQuote &q) {
    if (q.current.empty() || q.wire == q.current) return SavedRefusal::Same;
    // Review item 18 (2026-12-01): an unreadable history is not "no history"; the
    // revision-only path must not prove an edit the history might contradict.
    if (q.historyInvalid) return SavedRefusal::History;
    if (q.current.find(kHistoryMarker) != std::string::npos) return SavedRefusal::NotRaw;
    // EX-SQ2: a nil cache is not a refusal; a present one must agree: the current
    // text, or (EX-SQ3) an earlier revision the source's own history proves (the
    // app keeps the cache it had before an edit that arrived in the open room).
    if (q.peerCache && *q.peerCache != q.current) {
        bool earlier = false;
        if (q.hasHistory)
            for (const std::string &p : q.priors) earlier = earlier || p == *q.peerCache;
        if (!earlier) return SavedRefusal::Cache;
    }
    if (q.hasHistory) {
        // EX-SQ1: the native history proves the edit; the quote must be one of its earlier texts.
        for (const std::string &p : q.priors)
            if (p == q.wire) return SavedRefusal::None;
        return SavedRefusal::CustomQuote;
    }
    // Full audit D-55 (legacy KTCDeletedMessageReflection.swift:95-124 requires the history
    // array): a positive revision alone proves an edit but not that the saved quote was an
    // earlier text, so an F14 custom quote would be replaced. Without a history the quote
    // stays as sent (EX-QUO2, revised 12/02).
    return SavedRefusal::NoProvenance;
}

// Full audit X1-02: which of two observed source states is the later edit. A room read
// that started before an edit can deliver the earlier text after the edit event: the
// kept source facts never go back to it. `count` is the number of modifyHistory entries
// (-1 unreadable), `revision` the top-level extraInfo.revision (nullopt when absent).
struct EditRank {
    int count = -1;
    std::optional<int64_t> revision;
};
// Codex re-check 15: the revision decides first (a pruned history can be shorter after
// a later edit); the history count only when either revision is missing.
inline bool OlderEdit(const EditRank &incoming, const EditRank &held) {
    if (incoming.revision && held.revision) return *incoming.revision < *held.revision;
    if (incoming.count >= 0 && held.count >= 0 && incoming.count != held.count) return incoming.count < held.count;
    // Re-check 16: an observation with no readable order (unreadable history, no revision)
    // never replaces one that has an order.
    if (incoming.count < 0 && !incoming.revision && (held.count >= 0 || held.revision)) return true;
    return false;  // not comparable: the newest observation wins, as before
}

}}}  // namespace ktcv2::core::quote
