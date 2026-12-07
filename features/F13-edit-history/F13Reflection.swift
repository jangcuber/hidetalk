// F13 EX-HIS3: identify a chat message model by Swift reflection only.
// Mirror reads the declared stored properties by name (ChatMessage.record, then
// the record's chatID, serverLogID and message). The names and mangled types are
// pinned by the field descriptor sites and targets/abi.json; no field offset or
// Swift value layout is used (C10). Main thread only, except the live capture
// (KTCV2F13LiveRecordHere) which reads a model on the thread that just received it
// from the app's own update call (deep review L5: no read of a model another thread
// may be changing later on main).
import Foundation

private func unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

// The stored property `name` of `object` or one of its first four superclasses.
private func stored(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 5 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

// Returns the record's stored message (retained NSString; ciphertext for normal
// rooms) and its (kind, chat, log), or nil when anything is not exactly as pinned.
@_cdecl("KTCV2F13RecordIdentity")
public func ktcv2F13RecordIdentity(_ model: UnsafeRawPointer?, _ kind: UnsafeMutablePointer<Int32>?,
                                   _ chat: UnsafeMutablePointer<Int64>?,
                                   _ log: UnsafeMutablePointer<Int64>?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    return recordIdentity(model, kind, chat, log)
}

// The model's `record` read once (Codex review-lows r1 #2: one copy of the Swift value;
// every field below comes from that copy), with its kind, or nil when not as pinned.
private func readRecord(_ model: UnsafeRawPointer) -> (record: Any, kind: Int32)? {
    let object = Unmanaged<AnyObject>.fromOpaque(model).takeUnretainedValue()
    guard !(object is any CustomReflectable),
          let boxed = stored(object, "record"), let record = unwrapped(boxed),
          !(record is any CustomReflectable) else { return nil }
    switch String(describing: type(of: record)) {
    case "MessageRecord": return (record, 0)
    case "OpenChatMessageRecord": return (record, 1)
    default: return nil
    }
}

private func identity(_ record: Any) -> (chat: Int64, log: Int64, message: String)? {
    let fields = Mirror(reflecting: record).children
    func int64(_ name: String) -> Int64? {
        guard let child = fields.first(where: { $0.label == name }) else { return nil }
        return unwrapped(child.value) as? Int64
    }
    guard let chatID = int64("chatID"), let logID = int64("serverLogID"), chatID > 0, logID > 0,
          let child = fields.first(where: { $0.label == "message" }),
          let message = unwrapped(child.value) as? String, !message.isEmpty else { return nil }
    return (chatID, logID, message)
}

private func recordIdentity(_ model: UnsafeRawPointer?, _ kind: UnsafeMutablePointer<Int32>?,
                            _ chat: UnsafeMutablePointer<Int64>?,
                            _ log: UnsafeMutablePointer<Int64>?) -> UnsafeMutableRawPointer? {
    guard let model, let kind, let chat, let log, let (record, recordKind) = readRecord(model),
          let id = identity(record) else { return nil }
    kind.pointee = recordKind
    chat.pointee = id.chat
    log.pointee = id.log
    return Unmanaged.passRetained(id.message as NSString).toOpaque()
}

// Live route (SPEC F13 v2 실시간): the record facts of a model the app just updated
// (updateMessage:/updateExtraInfo: result). Same Mirror rules as above, plus the
// pinned userID (Int64?), type (Int32?) and extraInfo (String?) fields. Returns 1
// and two retained NSStrings (stored message, extraInfo) or 0.
@_cdecl("KTCV2F13LiveRecord")
public func ktcv2F13LiveRecord(_ model: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?,
                               _ message: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
                               _ extra: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    guard Thread.isMainThread else { return 0 }
    return liveRecord(model, facts, message, extra)
}

// Deep review L5: the same read on the calling thread, made right after the app's own
// updateMessage:/updateExtraInfo: returned the model there (F13Live Observe off main).
@_cdecl("KTCV2F13LiveRecordHere")
public func ktcv2F13LiveRecordHere(_ model: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?,
                                   _ message: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
                                   _ extra: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    return liveRecord(model, facts, message, extra)
}

private func liveRecord(_ model: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?,
                        _ message: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
                        _ extra: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    guard let model, let facts, let message, let extra else { return 0 }
    message.pointee = nil
    extra.pointee = nil
    guard let (record, kind) = readRecord(model), let id = identity(record) else { return 0 }
    let fields = Mirror(reflecting: record).children
    func field(_ name: String) -> Any? {
        fields.first(where: { $0.label == name }).flatMap { unwrapped($0.value) }
    }
    guard let user = field("userID") as? Int64, let type = field("type") as? Int32,
          let extraInfo = field("extraInfo") as? String, !extraInfo.isEmpty else { return 0 }
    facts[0] = Int64(kind)
    facts[1] = id.chat
    facts[2] = id.log
    facts[3] = user
    facts[4] = Int64(type)
    message.pointee = Unmanaged.passRetained(id.message as NSString).toOpaque()
    extra.pointee = Unmanaged.passRetained(extraInfo as NSString).toOpaque()
    return 1
}
