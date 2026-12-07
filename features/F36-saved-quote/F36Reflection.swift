// F36 저장된 인용 갱신: Swift reflection only (SPEC F36, C10). Names, mangled types and
// var/let pinned in targets/abi.json (saved_quote.*, history.*). No offsets. Main thread.
import Foundation

private func f36Unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

private func f36Stored(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 5 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

// A chat message model's record: facts = [kind, chatID, serverLogID, userID];
// texts = [message, attachment, extraInfo] (+1 NSString or nil). 1 when the record
// is a MessageRecord/OpenChatMessageRecord with positive ids.
@_cdecl("KTCV2F36Record")
public func ktcv2F36Record(_ model: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?,
                           _ texts: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    guard Thread.isMainThread, let model, let facts, let texts else { return 0 }
    for i in 0..<3 { texts[i] = nil }
    let object = Unmanaged<AnyObject>.fromOpaque(model).takeUnretainedValue()
    guard !(object is any CustomReflectable),
          let boxed = f36Stored(object, "record"), let record = f36Unwrapped(boxed),
          !(record is any CustomReflectable) else { return 0 }
    let kind: Int64
    switch String(describing: type(of: record)) {
    case "MessageRecord": kind = 0
    case "OpenChatMessageRecord": kind = 1
    default: return 0
    }
    let fields = Mirror(reflecting: record).children
    func field(_ name: String) -> Any? { fields.first(where: { $0.label == name }).flatMap { f36Unwrapped($0.value) } }
    guard let chat = field("chatID") as? Int64, let log = field("serverLogID") as? Int64,
          let user = field("userID") as? Int64, chat > 0, log > 0 else { return 0 }
    facts[0] = kind
    facts[1] = chat
    facts[2] = log
    facts[3] = user
    for (i, name) in ["message", "attachment", "extraInfo"].enumerated() {
        if let text = field(name) as? String, !text.isEmpty {
            texts[i] = Unmanaged.passRetained(text as NSString).toOpaque()
        }
    }
    return 1
}

// ReplyMessage.sourceMessageCache (+1) or nil.
@_cdecl("KTCV2F36SourceCache")
public func ktcv2F36SourceCache(_ reply: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let reply else { return nil }
    let object = Unmanaged<AnyObject>.fromOpaque(reply).takeUnretainedValue()
    guard let boxed = f36Stored(object, "sourceMessageCache"), let value = f36Unwrapped(boxed),
          Mirror(reflecting: value).displayStyle == .class else { return nil }
    return Unmanaged.passRetained(value as AnyObject).toOpaque()
}
