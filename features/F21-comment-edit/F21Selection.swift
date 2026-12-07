// F21 EX-CMT1 selection: is this policy call the room-body menu of an open chat
// thread reply? Swift reflection only (C10): the handler's message, isThread and
// actionPerformer, the message's record, and the record's threadID, scope,
// status, chatID and serverLogID are read by name; names and mangled types are
// pinned by the field descriptor sites and targets/abi.json. No getter, closure
// or action block of the handler is called (EX-CMT2). Main thread only.
// `performer` 0 is KakaoTalk 25.11.3 (iOS 16): its handler has no actionPerformer
// (F21CommentEdit.mm variant kDirect), and its message classes live in KakaoTalk
// instead of TalkAppBase; the record and its fields are the same.
import Foundation

private func f21Unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

private func f21Stored(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 5 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

// 1 when every condition holds, else 0. `handler` is the submenu handler whose
// invokeSubmenuAction is running; `message` is the policy function's self.
@_cdecl("KTCV2F21Selected")
public func ktcv2F21Selected(_ handlerPointer: UnsafeRawPointer?, _ messagePointer: UnsafeRawPointer?, _ performer: Int32,
                             _ chatOut: UnsafeMutablePointer<Int64>?, _ logOut: UnsafeMutablePointer<Int64>?) -> Int32 {
    guard Thread.isMainThread, let handlerPointer, let messagePointer else { return 0 }
    let handler = Unmanaged<AnyObject>.fromOpaque(handlerPointer).takeUnretainedValue()
    // 26.9.2 builds TextMessage in the main executable (KakaoTalk module) with a performer too.
    let messageTypes: [String] = performer != 0 ? ["TalkAppBase.TextMessage", "KakaoTalk.TextMessage", "TalkAppBase.ReplyMessage"]
                                                : ["KakaoTalk.TextMessage", "KakaoTalk.ReplyMessage"]
    func roomBody() -> Bool {  // 26.x: the menu's performer is the room table
        guard performer != 0 else { return true }
        guard let boxedPerformer = f21Stored(handler, "actionPerformer"), let actor = f21Unwrapped(boxedPerformer)
            else { return false }
        return String(reflecting: type(of: actor)) == "KakaoTalk.ChattingTableViewController"
    }
    guard String(reflecting: type(of: handler)) == "KakaoTalk.ChatMessageCellViewSubmenuHandler",
          !(handler is any CustomReflectable),
          f21Stored(handler, "isThread") as? Bool == false,
          let boxedMessage = f21Stored(handler, "message"), let message = f21Unwrapped(boxedMessage),
          messageTypes.contains(String(reflecting: type(of: message))),
          UnsafeRawPointer(Unmanaged.passUnretained(message as AnyObject).toOpaque()) == messagePointer,
          !(message is any CustomReflectable),
          roomBody(),
          let boxedRecord = f21Stored(message, "record"), let record = f21Unwrapped(boxedRecord),
          String(reflecting: type(of: record)) == "TalkAppBase.OpenChatMessageRecord",
          !(record is any CustomReflectable) else { return 0 }
    let fields = Mirror(reflecting: record).children
    func field(_ name: String) -> Any? {
        fields.first(where: { $0.label == name }).flatMap { f21Unwrapped($0.value) }
    }
    guard let thread = field("threadID") as? Int64, thread > 0,
          let scope = field("scope") as? Int32, scope == 3,
          let status = field("status") as? Int, status == 1,
          let chat = field("chatID") as? Int64, chat > 0,
          let log = field("serverLogID") as? Int64, log > 0 else { return 0 }
    // Full audit D-05: the comment's identity, so F21 can leave a comment F12 recovered
    // (a deleted comment shown again) without the edit item.
    chatOut?.pointee = chat
    logOut?.pointee = log
    return 1
}
