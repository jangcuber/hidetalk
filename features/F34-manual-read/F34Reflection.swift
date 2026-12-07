// F34/F35 Swift side (SPEC F34, EX-MAN1, EX-MAN5, C10). Reads named stored fields with
// Mirror only (no offsets, no custom mirrors, no app getters); never message text.
import Foundation

private func stored(_ value: Any, _ name: String) -> Any? {
    guard !(value is any CustomReflectable) else { return nil }
    var mirror: Mirror? = Mirror(reflecting: value)
    while let m = mirror {
        if let v = m.children.first(where: { $0.label == name })?.value { return v }
        mirror = m.superclassMirror
    }
    return nil
}

private protocol KTCV2F34Optional { var ktcv2Value: Any? { get } }
extension Optional: KTCV2F34Optional {
    fileprivate var ktcv2Value: Any? { if case .some(let v) = self { return v }; return nil }
}

private func unwrapped(_ value: Any?) -> Any? {
    guard let value else { return nil }
    if let o = value as? any KTCV2F34Optional { return o.ktcv2Value }
    return value
}

// The LOCO syncBadge model types: nested in 26.x, flat in 25.11.3 (iOS 16). Each binary
// has only one of each pair.
private let syncBadgeRequestTypes: Set<String> = ["Messaging.LocoSyncBadge.Request", "Messaging.LocoSyncBadgeRequest"]
private let syncBadgeResponseTypes: Set<String> = ["Messaging.LocoSyncBadge.Response", "Messaging.LocoSyncBadgeResponse"]

private func object(_ p: UnsafeRawPointer?) -> AnyObject? {
    guard let p else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(p).takeUnretainedValue()
}

// A stored object property (+1 retained), or nil.
@_cdecl("KTCV2F34StoredObject")
public func ktcv2F34StoredObject(_ p: UnsafeRawPointer?, _ name: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let o = object(p), let v = unwrapped(stored(o, String(cString: name))) else { return nil }
    guard type(of: v) is AnyClass else { return nil }
    return Unmanaged.passRetained(v as AnyObject).toOpaque()
}

private func record(_ message: AnyObject) -> Any? { unwrapped(stored(message, "record")) }

// EX-MAN1: the serverLogID of a confirmed (status 1) main-scope (1) non-thread row of
// this room, else 0. Pending/failed sends and thread replies are never a target.
@_cdecl("KTCV2F34MessageTarget")
public func ktcv2F34MessageTarget(_ p: UnsafeRawPointer?, _ room: Int64) -> Int64 {
    guard Thread.isMainThread, room > 0, let m = object(p), let r = record(m),
          ["TalkAppBase.MessageRecord", "TalkAppBase.OpenChatMessageRecord"].contains(String(reflecting: type(of: r))),
          unwrapped(stored(r, "chatID")) as? Int64 == room,
          let target = unwrapped(stored(r, "serverLogID")) as? Int64, target > 0,
          unwrapped(stored(r, "status")) as? Int == 1,
          unwrapped(stored(r, "scope")) as? Int32 == 1,
          let threadField = stored(r, "threadID"), let thread = threadField as? any KTCV2F34Optional,
          thread.ktcv2Value == nil else { return 0 }
    return target
}

// EX-MAN5: an unsent/failed own row at the bottom (both outbox record types).
@_cdecl("KTCV2F34OutboxRow")
public func ktcv2F34OutboxRow(_ p: UnsafeRawPointer?) -> Int32 {
    guard Thread.isMainThread, let m = object(p), let r = record(m) else { return 0 }
    let name = String(reflecting: type(of: r))
    return name == "TalkAppBase.OpenChatSendingMessageRecord" || name == "TalkAppBase.SendingMsgRecord" ? 1 : 0
}

// F35: the author of a message record (userID), 0 when unknown.
@_cdecl("KTCV2F34MessageAuthor")
public func ktcv2F34MessageAuthor(_ p: UnsafeRawPointer?) -> Int64 {
    guard Thread.isMainThread, let m = object(p), let r = record(m),
          let author = unwrapped(stored(r, "userID")) as? Int64 else { return 0 }
    return author
}

// Our own request on the relay: Messaging.LocoRequest whose model is exactly
// LocoSyncBadge.Request (25.11.3: LocoSyncBadgeRequest)(chatID room, cur, max == cur, count 0).
@_cdecl("KTCV2F34RequestMatches")
public func ktcv2F34RequestMatches(_ p: UnsafeRawPointer?, _ room: Int64, _ cur: Int64, _ max: Int64) -> Int32 {
    guard let o = object(p), room > 0, cur >= 0, max == cur,
          String(reflecting: type(of: o)) == "Messaging.LocoRequest",
          let model = stored(o, "model"),
          syncBadgeRequestTypes.contains(String(reflecting: type(of: model))),
          stored(model, "chatID") as? Int64 == room, stored(model, "cur") as? Int64 == cur,
          stored(model, "max") as? Int64 == max, stored(model, "count") as? Int32 == 0 else { return 0 }
    return 1
}

// 1 when the relay request is a LocoSyncBadge request for `room` (whatever its cursors).
@_cdecl("KTCV2F34RequestIsRoomSyncBadge")
public func ktcv2F34RequestIsRoomSyncBadge(_ p: UnsafeRawPointer?, _ room: Int64) -> Int32 {
    guard let o = object(p), room > 0, String(reflecting: type(of: o)) == "Messaging.LocoRequest",
          let model = stored(o, "model"), syncBadgeRequestTypes.contains(String(reflecting: type(of: model))),
          stored(model, "chatID") as? Int64 == room else { return 0 }
    return 1
}

// The chat ID of a LocoSyncBadge request, 0 when the request is not one or cannot be read.
@_cdecl("KTCV2F34RequestSyncBadgeRoom")
public func ktcv2F34RequestSyncBadgeRoom(_ p: UnsafeRawPointer?) -> Int64 {
    guard let o = object(p), String(reflecting: type(of: o)) == "Messaging.LocoRequest",
          let model = stored(o, "model"), syncBadgeRequestTypes.contains(String(reflecting: type(of: model))),
          let room = stored(model, "chatID") as? Int64, room > 0 else { return 0 }
    return room
}

// 1 only for an OK LocoSyncBadge.Response with status code 0.
@_cdecl("KTCV2F34ResponseAccepted")
public func ktcv2F34ResponseAccepted(_ p: UnsafeRawPointer?) -> Int32 {
    guard let o = object(p), String(reflecting: type(of: o)) == "Messaging.LocoResponse",
          let model = unwrapped(stored(o, "model")),
          syncBadgeResponseTypes.contains(String(reflecting: type(of: model))),
          stored(model, "isOK") as? Bool == true,
          let packet = stored(o, "packet"), String(reflecting: type(of: packet)) == "Messaging.LocoPacket",
          let header = stored(packet, "header"), String(reflecting: type(of: header)) == "Messaging.LocoHeader",
          stored(header, "statusCode") as? UInt16 == 0 else { return 0 }
    return 1
}

// The closure context we hand to the native send: a real Swift object, so the
// native swift_retain/swift_release on it are valid (C10).
private final class KTCV2F34Context {
    let generation: UInt32
    init(_ g: UInt32) { generation = g }
}
@_cdecl("KTCV2F34ContextCreate")
public func ktcv2F34ContextCreate(_ g: UInt32) -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(KTCV2F34Context(g)).toOpaque()
}
@_cdecl("KTCV2F34ContextRelease")
public func ktcv2F34ContextRelease(_ p: UnsafeRawPointer) { Unmanaged<KTCV2F34Context>.fromOpaque(p).release() }
@_cdecl("KTCV2F34ContextGeneration")
public func ktcv2F34ContextGeneration(_ p: UnsafeRawPointer?) -> UInt32 {
    guard let p else { return 0 }
    return Unmanaged<AnyObject>.fromOpaque(p).takeUnretainedValue() is KTCV2F34Context
        ? Unmanaged<KTCV2F34Context>.fromOpaque(p).takeUnretainedValue().generation : 0
}

// Diagnosis (lab): why a visible cell gives no target. 0 ok, 10 no coordinator,
// 11 no submenu handler, 12 no message, 1 no record, 2 record type, 3 room, 4 log ID,
// 5 status, 6 scope, 7 thread. Type names only (C7).
@_cdecl("KTCV2F34DiagCell")
public func ktcv2F34DiagCell(_ p: UnsafeRawPointer?, _ room: Int64, _ name: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int32 {
    guard Thread.isMainThread, let cell = object(p) else { return 10 }
    func put(_ s: String) {
        guard let name, size > 0 else { return }
        let bytes = Array(s.utf8.prefix(size - 1))
        for (i, b) in bytes.enumerated() { name[i] = CChar(bitPattern: b) }
        name[bytes.count] = 0
    }
    guard let c = unwrapped(stored(cell, "coordinator")) else { put(String(reflecting: type(of: cell))); return 10 }
    guard let h = unwrapped(stored(c, "chatSubmenuHandler")) else { put(String(reflecting: type(of: c))); return 11 }
    guard let m = unwrapped(stored(h, "message")) else { put(String(reflecting: type(of: h))); return 12 }
    guard type(of: m) is AnyClass, let r = record(m as AnyObject) else { put(String(reflecting: type(of: m))); return 1 }
    let rn = String(reflecting: type(of: r)); put(rn)
    guard ["TalkAppBase.MessageRecord", "TalkAppBase.OpenChatMessageRecord"].contains(rn) else { return 2 }
    guard unwrapped(stored(r, "chatID")) as? Int64 == room else {
        put("chatID:" + String(reflecting: type(of: unwrapped(stored(r, "chatID")) as Any))); return 3 }
    guard let t = unwrapped(stored(r, "serverLogID")) as? Int64, t > 0 else {
        put("serverLogID:" + String(reflecting: type(of: unwrapped(stored(r, "serverLogID")) as Any))); return 4 }
    guard unwrapped(stored(r, "status")) as? Int == 1 else {
        put("status:" + String(reflecting: type(of: unwrapped(stored(r, "status")) as Any))); return 5 }
    guard unwrapped(stored(r, "scope")) as? Int32 == 1 else {
        put("scope:" + String(reflecting: type(of: unwrapped(stored(r, "scope")) as Any))); return 6 }
    guard let thf = stored(r, "threadID"), let th = thf as? any KTCV2F34Optional, th.ktcv2Value == nil else { return 7 }
    return 0
}

// EX-MAN7 (option B): a main-room row of this room as (serverLogID, deleted). The record
// keeps its serverLogID when it is deleted for everyone; only its type moves to the
// deleted range (stored type + 16384, device 12/02, F12 ON and OFF). -1 when the row is
// not a confirmed main-scope non-thread row of `room`, 0 live, 1 deleted.
@_cdecl("KTCV2F34RowDeleteState")
public func ktcv2F34RowDeleteState(_ p: UnsafeRawPointer?, _ room: Int64, _ logId: UnsafeMutablePointer<Int64>?) -> Int32 {
    guard Thread.isMainThread, room > 0, let m = object(p), let r = record(m),
          ["TalkAppBase.MessageRecord", "TalkAppBase.OpenChatMessageRecord"].contains(String(reflecting: type(of: r))),
          unwrapped(stored(r, "chatID")) as? Int64 == room,
          let target = unwrapped(stored(r, "serverLogID")) as? Int64, target > 0,
          unwrapped(stored(r, "status")) as? Int == 1,
          unwrapped(stored(r, "scope")) as? Int32 == 1,
          let threadField = stored(r, "threadID"), let thread = threadField as? any KTCV2F34Optional,
          thread.ktcv2Value == nil else { return -1 }
    let t = unwrapped(stored(r, "type"))
    let kind: Int64
    if let x = t as? Int { kind = Int64(x) } else if let x = t as? Int64 { kind = x } else if let x = t as? Int32 { kind = Int64(x) } else { return -1 }
    logId?.pointee = target
    return kind >= 16384 ? 1 : 0
}
