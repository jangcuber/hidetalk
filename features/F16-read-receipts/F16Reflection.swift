// F16 메시지 읽은 사람 보기: Swift reflection only (SPEC F16, C10).
// Mirror reads declared stored properties by name; every name, mangled type and
// var/let is pinned by a field descriptor site and targets/abi.json
// (receipts.*, history.chat_message.record, history.*_record.{chat_id,server_log_id,user_id}).
// No field offset or value layout is used. Main thread only.
import Foundation

private func f16Unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

// Stored property `name` of `object` or one of its first four superclasses (the
// concrete cell and coordinator classes subclass the pinned declaring types).
private func f16Stored(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 5 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

private func f16Object(_ object: Any, _ name: String) -> AnyObject? {
    guard let boxed = f16Stored(object, name), let value = f16Unwrapped(boxed),
          !(value is any CustomReflectable), Mirror(reflecting: value).displayStyle == .class else { return nil }
    return value as AnyObject
}

// The message the cell shows now (EX-RR1): cell.coordinator.chatSubmenuHandler.message.record.
// facts = [kind (0 normal, 1 open), chatID, serverLogID, userID]; 1 when every field
// read as pinned, else 0. A record without serverLogID (failed/pending send) reads 0
// there (EX-RR2 is decided by core).
@_cdecl("KTCV2F16CellMessage")
public func ktcv2F16CellMessage(_ cell: UnsafeRawPointer?, _ facts: UnsafeMutablePointer<Int64>?) -> Int32 {
    guard Thread.isMainThread, let cell, let facts else { return 0 }
    let owner = Unmanaged<AnyObject>.fromOpaque(cell).takeUnretainedValue()
    guard let coordinator = f16Object(owner, "coordinator"),
          let handler = f16Object(coordinator, "chatSubmenuHandler"),
          let message = f16Object(handler, "message"),
          let boxed = f16Stored(message, "record"), let record = f16Unwrapped(boxed),
          !(record is any CustomReflectable) else { return 0 }
    let kind: Int64
    switch String(describing: type(of: record)) {
    case "MessageRecord": kind = 0
    case "OpenChatMessageRecord": kind = 1
    default: return 0
    }
    let fields = Mirror(reflecting: record).children
    func int64(_ name: String) -> Int64? {
        guard let child = fields.first(where: { $0.label == name }) else { return nil }
        guard let value = f16Unwrapped(child.value) else { return 0 }  // nil Optional = none
        return value as? Int64
    }
    guard let chat = int64("chatID"), let log = int64("serverLogID"), let user = int64("userID") else { return 0 }
    facts[0] = kind
    facts[1] = chat
    facts[2] = log
    facts[3] = user
    return 1
}

// The open room's Chat and table controller from the room screen controller:
// chat, and messageContentController.surface.table when the surface's dynamic type
// is exactly ChattingTableSurface. 25.11.3 (iOS 16, direct != 0) has no content
// controller: chat and chattingTableViewController of the controller itself (the
// caller then requires the exact table class and the cell's table delegate).
// Both returned +1 (or nil); 1 on success.
@_cdecl("KTCV2F16RoomObjects")
public func ktcv2F16RoomObjects(_ controller: UnsafeRawPointer?, _ direct: Int32,
                                _ chat: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
                                _ table: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32 {
    guard Thread.isMainThread, let controller, let chat, let table else { return 0 }
    chat.pointee = nil
    table.pointee = nil
    let owner = Unmanaged<AnyObject>.fromOpaque(controller).takeUnretainedValue()
    guard let room = f16Object(owner, "chat") else { return 0 }
    let tableController: AnyObject
    if direct != 0 {
        guard let t = f16Object(owner, "chattingTableViewController") else { return 0 }
        tableController = t
    } else {
        guard let content = f16Object(owner, "messageContentController"),
              let surface = f16Object(content, "surface"),
              String(describing: type(of: surface)) == "ChattingTableSurface",
              let t = f16Object(surface, "table") else { return 0 }
        tableController = t
    }
    chat.pointee = Unmanaged.passRetained(room).toOpaque()
    table.pointee = Unmanaged.passRetained(tableController).toOpaque()
    return 1
}
