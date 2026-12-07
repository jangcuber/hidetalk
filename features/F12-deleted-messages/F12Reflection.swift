// F12 삭제된 메시지 보기: Swift reflection only (SPEC F12, C10). Same Mirror rules as
// F16 (names, mangled types and var/let pinned in targets/abi.json; no offsets).
// Main thread only.
import Foundation

private func f12Unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

private func f12Stored(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 5 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

private func f12Object(_ object: Any, _ name: String) -> AnyObject? {
    guard let boxed = f12Stored(object, name), let value = f12Unwrapped(boxed),
          !(value is any CustomReflectable), Mirror(reflecting: value).displayStyle == .class else { return nil }
    return value as AnyObject
}

// The exact dynamic type name of a message model without its module, or nil when the
// module is not the one that version keeps the model classes in: TalkAppBase on 26.x,
// KakaoTalk on 25.11.3 (iOS 16; the same class names, history.types.* pin the descriptors).
private func f12ModelName(_ message: AnyObject) -> String? {
    let full = String(reflecting: type(of: message))
    for module in ["TalkAppBase.", "KakaoTalk."] where full.hasPrefix(module) {
        let name = String(full.dropFirst(module.count))
        return name.contains(".") ? nil : name
    }
    return nil
}

// The row a chat bubble cell shows now: facts = [kind, chatID, serverLogID, deleted,
// type, status, scope, threadID, userID], plus the cell's body views (chatContentView,
// the lazy bubble image view) retained, or nil. deleted (facts[3]) is 1 only when the
// model's exact type is DeletedMessage (EX-DEL2); then facts[4...8] and
// the stored record message (+1 NSString, normal rooms: ciphertext) are filled.
// Missing optional values read 0. 1 when the identity read exactly as pinned; 0 or a
// negative step code (EX-DEL9 reason log) otherwise.
@_cdecl("KTCV2F12CellRow")
public func ktcv2F12CellRow(_ cell: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?,
                            _ content: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
                            _ bubble: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
                            _ stored: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    guard Thread.isMainThread, let cell, let facts, let content, let bubble, let stored else { return 0 }
    content.pointee = nil
    bubble.pointee = nil
    stored.pointee = nil
    for i in 0..<9 { facts[i] = 0 }
    let owner = Unmanaged<AnyObject>.fromOpaque(cell).takeUnretainedValue()
    // EX-DEL9 reason codes (negative): which step of the pinned path was missing.
    guard let coordinator = f12Object(owner, "coordinator") else { return -1 }
    guard let handler = f12Object(coordinator, "chatSubmenuHandler") else { return -2 }
    guard let message = f12Object(handler, "message") else { return -3 }
    guard let boxed = f12Stored(message, "record"), let record = f12Unwrapped(boxed),
          !(record is any CustomReflectable) else { return -4 }
    let kind: Int64
    switch String(describing: type(of: record)) {
    case "MessageRecord": kind = 0
    case "OpenChatMessageRecord": kind = 1
    default: return -5
    }
    let fields = Mirror(reflecting: record).children
    func field(_ name: String) -> Any? {
        guard let child = fields.first(where: { $0.label == name }) else { return nil }
        return f12Unwrapped(child.value)
    }
    func int64(_ name: String) -> Int64? { field(name) as? Int64 }
    guard let chat = int64("chatID"), let log = int64("serverLogID") else { return -6 }
    facts[0] = kind
    facts[1] = chat
    facts[2] = log
    // EX-DEL2: the in-memory deleted model (exact type; subclasses such as the
    // open-chat admin-hidden one are not this). Pinned names/types: abi.json deleted.*.
    if f12ModelName(message) == "DeletedMessage" {
        facts[3] = 1
        facts[4] = (field("type") as? Int32).map(Int64.init) ?? 0
        facts[5] = (field("status") as? Int).map(Int64.init) ?? 0
        facts[6] = (field("scope") as? Int32).map(Int64.init) ?? 0
        facts[7] = kind == 1 ? (int64("threadID") ?? 0) : 0  // pinned for open chats only
        facts[8] = int64("userID") ?? 0
        if let text = field("message") as? String {
            stored.pointee = Unmanaged.passRetained(text as NSString).toOpaque()
        }
    }
    if let view = f12Object(owner, "chatContentView") { content.pointee = Unmanaged.passRetained(view).toOpaque() }
    if let view = f12Object(owner, "$__lazy_storage_$_bubbleView") { bubble.pointee = Unmanaged.passRetained(view).toOpaque() }
    return 1
}

// EX-DEL12: a message model's own row (the model returned by the room table's
// previousMessage, or the cell's deleted model): facts = [kind, chatID, serverLogID,
// type, modelClass], modelClass 1 PhotoMessage, 2 MovieMessage, 3 AudioMessage,
// 4 CollageMessage, 5 DeletedMessage, 6 TextMessage (the live text swap, EX-DEL12/13), 0 any other (exact dynamic type names pinned by
// history.types.*). 1 when the record read exactly as pinned. Main thread only.
@_cdecl("KTCV2F12ModelRow")
public func ktcv2F12ModelRow(_ object: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?) -> Int32 {
    guard Thread.isMainThread, let object, let facts else { return 0 }
    for i in 0..<5 { facts[i] = 0 }
    let message = Unmanaged<AnyObject>.fromOpaque(object).takeUnretainedValue()
    guard let boxed = f12Stored(message, "record"), let record = f12Unwrapped(boxed),
          !(record is any CustomReflectable) else { return 0 }
    let kind: Int64
    switch String(describing: type(of: record)) {
    case "MessageRecord": kind = 0
    case "OpenChatMessageRecord": kind = 1
    default: return 0
    }
    let fields = Mirror(reflecting: record).children
    func field(_ name: String) -> Any? {
        guard let child = fields.first(where: { $0.label == name }) else { return nil }
        return f12Unwrapped(child.value)
    }
    guard let chat = field("chatID") as? Int64, let log = field("serverLogID") as? Int64,
          let type = field("type") as? Int32 else { return 0 }
    facts[0] = kind
    facts[1] = chat
    facts[2] = log
    facts[3] = Int64(type)
    switch f12ModelName(message) ?? "" {
    case "PhotoMessage": facts[4] = 1
    case "MovieMessage": facts[4] = 2
    case "AudioMessage": facts[4] = 3
    case "CollageMessage": facts[4] = 4
    case "DeletedMessage": facts[4] = 5
    case "TextMessage": facts[4] = 6
    default: facts[4] = 0
    }
    return 1
}
