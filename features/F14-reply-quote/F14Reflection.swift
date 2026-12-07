// F14 답장 인용문 편집: Swift reflection only (SPEC F14, C10). Names, mangled types
// and var/let pinned in targets/abi.json (quote.*, receipts.fields.base_chatting_controller,
// history.*, feed_cell.view_only_record.*, feed_reply.view_only_record.*, quote.view_only_record.*).
// No offsets or layouts. Main thread only.
import Foundation

private func f14Unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

private func f14Stored(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 5 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

private func f14Object(_ object: Any, _ name: String) -> AnyObject? {
    guard let boxed = f14Stored(object, name), let value = f14Unwrapped(boxed),
          !(value is any CustomReflectable), Mirror(reflecting: value).displayStyle == .class else { return nil }
    return value as AnyObject
}

private func f14Retained(_ object: AnyObject?) -> UnsafeMutableRawPointer? {
    object.map { Unmanaged.passRetained($0).toOpaque() }
}

// The source of a reply preview, read now. Three routes (SPEC F14 v2):
//   0 main room: ChatInputBarReplyPreviewView, inThread false, delegate = the room
//     controller (BaseChattingViewController.inputController, quote.room.input_controller)
//   1 open-chat thread detail: ChatInputBarReplyPreviewView, inThread true, delegate =
//     exactly KakaoTalk.OpenChattingThreadViewController (BaseThreadViewController
//     inputController and threadID > 0, quote.thread.*)
//   2 Quick: ChatInputBarQuickThreadPreviewView, delegate = a main room controller
//     (not a thread controller), its inputController as route 0
// facts = [record class (0 MessageRecord, 1 OpenChatMessageRecord, 2 ViewOnlyMessageRecord),
//          chatID, serverLogID, userID, threadID (route 1, else 0), route, record threadID nil (1/0),
//          chat link id, chat link code (F14ChatLink: 1 TalkOpenChat read, -1 other class, -2 no Int64 field)];
// objects = [model kind name (NSString), stored message (NSString, ciphertext in
// normal rooms; nil when the record has none), screen controller (delegate), its
// inputController, messageLabel, chat, replyMessage (EX-QUO9: the root message object a
// root Quick comment's source witness may return)], all +1.
// 1 only when every pinned field read as expected, else the negative code of the first
// failed step (core/quote_payload PreviewRead; C7: a code, never a value).
@_cdecl("KTCV2F14PreviewSource")
public func ktcv2F14PreviewSource(_ preview: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?,
                                  _ objects: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    guard Thread.isMainThread, let preview, let facts, let objects else { return -1 }
    for i in 0..<7 { objects[i] = nil }
    let view = Unmanaged<AnyObject>.fromOpaque(preview).takeUnretainedValue()
    let quick: Bool
    switch String(describing: type(of: view)) {
    case "ChatInputBarReplyPreviewView": quick = false
    case "ChatInputBarQuickThreadPreviewView": quick = true
    default: return -2
    }
    guard let thread = f14Stored(view, "inThread") as? Bool else { return -3 }
    guard let message = f14Object(view, "replyMessage") else { return -4 }
    guard let boxed = f14Stored(message, "record"), let record = f14Unwrapped(boxed),
          !(record is any CustomReflectable) else { return -5 }
    guard let owner = f14Object(view, "delegate") else { return -6 }
    guard let input = f14Object(owner, "inputController") else { return -7 }
    let threadScreen = String(reflecting: type(of: owner)) == "KakaoTalk.OpenChattingThreadViewController"
    var threadID: Int64 = 0
    let route: Int64
    if quick {
        guard !threadScreen else { return -8 }
        route = 2
    } else if thread {
        guard threadScreen, let id = f14Stored(owner, "threadID") as? Int64, id > 0 else { return -8 }
        threadID = id
        route = 1
    } else {
        guard !threadScreen else { return -8 }
        route = 0
    }
    // Record class. Whether it is accepted for this route and message kind is
    // core/quote_payload RecordAccepted (EX-QUO3): the ViewOnly record (exact full
    // Swift name, as svc.feed_cell) only for a main-room join/leave notice with threadID nil.
    let recordClass: Int64
    if String(reflecting: type(of: record)) == "TalkAppBase.ViewOnlyMessageRecord" {
        recordClass = 2
    } else {
        switch String(describing: type(of: record)) {
        case "MessageRecord": recordClass = 0
        case "OpenChatMessageRecord": recordClass = 1
        default: return -9
        }
    }
    let fields = Mirror(reflecting: record).children
    func raw(_ name: String) -> Any? { fields.first(where: { $0.label == name })?.value }
    func field(_ name: String) -> Any? { raw(name).flatMap { f14Unwrapped($0) } }
    guard let chat = field("chatID") as? Int64, let log = field("serverLogID") as? Int64,
          let user = field("userID") as? Int64, chat > 0, log > 0, user >= 0 else { return -10 }
    // The stored text is optional here: the edit path requires it (its starting quote),
    // the notice caption path does not (core PreviewReason; legacy never required it).
    let stored = (field("message") as? String).flatMap { $0.isEmpty ? nil : $0 }
    // threadID (Int64?, abi *.thread_id): 1 only when the stored Optional is nil.
    var threadNil: Int64 = 0
    if let thread = raw("threadID"), Mirror(reflecting: thread).displayStyle == .optional,
       f14Unwrapped(thread) == nil { threadNil = 1 }
    facts[0] = recordClass
    facts[1] = chat
    facts[2] = log
    facts[3] = user
    facts[4] = threadID
    facts[5] = route
    facts[6] = threadNil
    // EX-QUO6: the open-chat link id from the preview's own chat (TalkSharedBase.TalkOpenChat).
    var link: Int64 = 0
    var linkCode: Int32 = -1
    if let chatObject = f14Object(view, "chat") { linkCode = ktcv2F14ChatLink(chatObject, &link) }
    facts[7] = link
    facts[8] = Int64(linkCode)
    objects[0] = f14Retained(String(reflecting: type(of: message)) as NSString)
    objects[1] = f14Retained(stored.map { $0 as NSString })
    objects[2] = f14Retained(owner)
    objects[3] = f14Retained(input)
    objects[4] = f14Retained(f14Object(view, "messageLabel"))
    objects[5] = f14Retained(f14Object(view, "chat"))
    objects[6] = f14Retained(message)
    return 1
}

// EX-QUO9 (SPEC C10 2b, Codex f14root-4): the Quick preview the room controller's bottom attach
// view shows now, as legacy read it (KTCObserveMainQuoteAttachments): the room controller's
// `$__lazy_storage_$_bottomAttachViewController` (receipts.fields.base_chatting_controller; the
// lazy storage itself, so nothing is created), exactly KakaoTalk.ChatBottomAttachViewController,
// its stored `view` (quote.fields.bottom_attach_controller), exactly KakaoTalk.ChatBottomAttachView,
// its `quickThreadView` (quote.fields.bottom_attach_view), exactly
// KakaoTalk.ChatInputBarQuickThreadPreviewView. +1, or nil when any step differs.
@_cdecl("KTCV2F14CurrentQuick")
public func ktcv2F14CurrentQuick(_ owner: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let owner else { return nil }
    let room = Unmanaged<AnyObject>.fromOpaque(owner).takeUnretainedValue()
    guard let controller = f14Object(room, "$__lazy_storage_$_bottomAttachViewController"),
          String(reflecting: type(of: controller)) == "KakaoTalk.ChatBottomAttachViewController",
          let view = f14Object(controller, "view"),
          String(reflecting: type(of: view)) == "KakaoTalk.ChatBottomAttachView",
          let quick = f14Object(view, "quickThreadView"),
          String(reflecting: type(of: quick)) == "KakaoTalk.ChatInputBarQuickThreadPreviewView" else { return nil }
    return f14Retained(quick)
}

// EX-QUO9 (Codex f14root-5): the sending input controller's current `delegate` (the room
// controller), read by name (quote.fields.chat_input_controller), +1 or nil. Legacy checked the
// sender's delegate the same way before trusting the room's Quick preview.
@_cdecl("KTCV2F14SenderRoom")
public func ktcv2F14SenderRoom(_ sender: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let sender else { return nil }
    let input = Unmanaged<AnyObject>.fromOpaque(sender).takeUnretainedValue()
    guard String(reflecting: type(of: input)) == "KakaoTalk.ChatInputController" else { return nil }
    return f14Retained(f14Object(input, "delegate"))
}

// 25.11.3 (iOS 16 DEB, F14 variant kBar): the reply preview of the ChatInputBarController composer,
// read as the legacy 25.11.3 tweak did (KTCOpenChatFeedReflection replyQuotePreviewSnapshot25113,
// device-checked). That version has no ChatInputBarMessagePreviewBaseView: ChatInputBarReplyPreviewView
// (superclass UIView) keeps delegate, isModifyMode (no inThread), chat, replyMessage and messageLabel
// itself (quote.fields.reply_preview). Only the main room route (0) exists here:
//   delegate exactly KakaoTalk.ChattingViewController or KakaoTalk.OpenChattingViewController
//     (BaseChattingViewController fields, quote.fields.room_bar_controller), isModifyMode false;
//   the composer is that room's inputBarController (the send hook's self, compared in the glue);
//   the room's own reply preview ($__lazy_storage_$_bottomAttachViewController.view.replyPreview,
//     quote.fields.bottom_attach_controller / bottom_attach_view) is exactly this view;
//   the source is the room's replyMessage. The preview's own replyMessage is a model the app may
//     fill only after typing: nil, that same object, or a model whose record has the same class and
//     chatID/serverLogID/userID (legacy dtoNil || dtoMatches); anything else refuses.
// 25.11.3 keeps the message model classes in the KakaoTalk module: the kind is reported with the
// 26.x TalkAppBase name (f14BarKind) so core/quote_payload keeps one list.
// Same facts/objects contract and step codes as KTCV2F14PreviewSource (-3: no Bool isModifyMode,
// -4: not the room's current reply or a different preview model, -8: modify mode).
private func f14BarKind(_ message: AnyObject) -> String {
    let name = String(reflecting: type(of: message))
    switch name {
    case "KakaoTalk.TextMessage": return "TalkAppBase.TextMessage"
    case "KakaoTalk.OpenLinkJoinMessage": return "TalkAppBase.OpenLinkJoinMessage"
    case "KakaoTalk.LeaveMessage": return "TalkAppBase.LeaveMessage"
    default: return name
    }
}

@_cdecl("KTCV2F14PreviewSourceBar")
public func ktcv2F14PreviewSourceBar(_ preview: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?,
                                     _ objects: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    guard Thread.isMainThread, let preview, let facts, let objects else { return -1 }
    for i in 0..<7 { objects[i] = nil }
    let view = Unmanaged<AnyObject>.fromOpaque(preview).takeUnretainedValue()
    guard String(reflecting: type(of: view)) == "KakaoTalk.ChatInputBarReplyPreviewView" else { return -2 }
    guard let modify = f14Stored(view, "isModifyMode") as? Bool else { return -3 }
    guard let owner = f14Object(view, "delegate"),
          ["KakaoTalk.ChattingViewController", "KakaoTalk.OpenChattingViewController"]
              .contains(String(reflecting: type(of: owner))) else { return -6 }
    guard let input = f14Object(owner, "inputBarController") else { return -7 }
    guard !modify else { return -8 }
    guard let attach = f14Object(owner, "$__lazy_storage_$_bottomAttachViewController"),
          String(reflecting: type(of: attach)) == "KakaoTalk.ChatBottomAttachViewController",
          let attachView = f14Object(attach, "view"),
          String(reflecting: type(of: attachView)) == "KakaoTalk.ChatBottomAttachView",
          let shown = f14Object(attachView, "replyPreview"), shown === view,
          let message = f14Object(owner, "replyMessage") else { return -4 }
    guard let boxed = f14Stored(message, "record"), let record = f14Unwrapped(boxed),
          !(record is any CustomReflectable) else { return -5 }
    let recordClass: Int64
    if String(reflecting: type(of: record)) == "TalkAppBase.ViewOnlyMessageRecord" {
        recordClass = 2
    } else {
        switch String(describing: type(of: record)) {
        case "MessageRecord": recordClass = 0
        case "OpenChatMessageRecord": recordClass = 1
        default: return -9
        }
    }
    let fields = Mirror(reflecting: record).children
    func raw(_ name: String) -> Any? { fields.first(where: { $0.label == name })?.value }
    func field(_ name: String) -> Any? { raw(name).flatMap { f14Unwrapped($0) } }
    guard let chat = field("chatID") as? Int64, let log = field("serverLogID") as? Int64,
          let user = field("userID") as? Int64, chat > 0, log > 0, user >= 0 else { return -10 }
    if let dto = f14Object(view, "replyMessage"), dto !== message {
        guard let dtoBoxed = f14Stored(dto, "record"), let dtoRecord = f14Unwrapped(dtoBoxed),
              !(dtoRecord is any CustomReflectable),
              String(reflecting: type(of: dtoRecord)) == String(reflecting: type(of: record)) else { return -4 }
        let dtoFields = Mirror(reflecting: dtoRecord).children
        func dtoID(_ name: String) -> Int64? {
            dtoFields.first(where: { $0.label == name }).flatMap { f14Unwrapped($0.value) } as? Int64
        }
        guard dtoID("chatID") == chat, dtoID("serverLogID") == log, dtoID("userID") == user else { return -4 }
    }
    let stored = (field("message") as? String).flatMap { $0.isEmpty ? nil : $0 }
    var threadNil: Int64 = 0
    if let thread = raw("threadID"), Mirror(reflecting: thread).displayStyle == .optional,
       f14Unwrapped(thread) == nil { threadNil = 1 }
    facts[0] = recordClass
    facts[1] = chat
    facts[2] = log
    facts[3] = user
    facts[4] = 0
    facts[5] = 0
    facts[6] = threadNil
    var link: Int64 = 0
    var linkCode: Int32 = -1
    if let chatObject = f14Object(view, "chat") { linkCode = ktcv2F14ChatLink(chatObject, &link) }
    facts[7] = link
    facts[8] = Int64(linkCode)
    objects[0] = f14Retained(f14BarKind(message) as NSString)
    objects[1] = f14Retained(stored.map { $0 as NSString })
    objects[2] = f14Retained(owner)
    objects[3] = f14Retained(input)
    objects[4] = f14Retained(f14Object(view, "messageLabel"))
    objects[5] = f14Retained(f14Object(view, "chat"))
    objects[6] = f14Retained(message)
    return 1
}
