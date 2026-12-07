// svc.feed_cell: what an open chat join/leave system cell currently shows.
// Swift Mirror only, by stored property name (C10): cell.coordinator and
// cell._viewModel.value (BubbleCell), the model's message and chatContainer,
// chatContainer.bubbleChat, the message's record (OpenChatMessageRecord or, as the
// 26.10 notices may be, ViewOnlyMessageRecord), and the coordinator's message,
// chatSubmenuHandler and delegate. Names and mangled types are pinned by the
// field descriptor sites of svc.feed_cell and targets/abi.json (feed_cell.*).
// Every type is compared by its full name; any mismatch is "not this cell" (C3).
// No getter, closure or custom mirror is called. Main thread only.
import Foundation

// The stored property `name` of `object` or one of its first four superclasses.
func feedCellStored(_ object: Any, _ name: String) -> Any? {
    guard !(object is any CustomReflectable) else { return nil }
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 5 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

// The wrapped value of an Optional (nil for .none); any other value as is.
func feedCellUnwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

func feedCellTypeName(_ value: Any) -> String { String(reflecting: type(of: value)) }

struct FeedCellSnapshot {
    let model: Any
    let message: AnyObject
    let record: Any
    let join: Bool          // OpenLinkJoinMessage (false: LeaveMessage)
    let roomID: Int64
    let linkID: Int64
    let table: AnyObject    // ChattingTableViewController (coordinator.delegate)
    let handler: AnyObject
}

let feedCellSystemType =
    "ChatBubble.FeedBubbleCell<KakaoTalk.TalkSystemBubbleCellViewModel, KakaoTalk.TalkSystemBubbleCellCoordinator>"

// The guard a snapshot last stopped at (0 = complete), main thread only. A
// number, never a value: features log it as a reason code (C7).
nonisolated(unsafe) var feedCellLastStage: Int32 = 0

@_cdecl("KTCV2FeedCellLastStage")
public func ktcv2FeedCellLastStage() -> Int32 { feedCellLastStage }

func feedCellSnapshot(_ cell: AnyObject) -> FeedCellSnapshot? {
    func stop(_ stage: Int32) -> FeedCellSnapshot? { feedCellLastStage = stage; return nil }
    guard Thread.isMainThread else { return nil }
    guard feedCellTypeName(cell) == feedCellSystemType else { return stop(1) }
    guard let box = feedCellStored(cell, "_viewModel") else { return stop(2) }
    guard let boxedModel = feedCellStored(box, "value"), let model = feedCellUnwrapped(boxedModel) else { return stop(3) }
    guard feedCellTypeName(model) == "KakaoTalk.TalkSystemBubbleCellViewModel" else { return stop(4) }
    guard let message = feedCellStored(model, "message") else { return stop(5) }
    // 26.x defines the notice messages in TalkAppBase, 25.11.3 (iOS 16) in KakaoTalk; neither
    // build has the other's names, and the fields read below are pinned for both.
    guard let kind = ["TalkAppBase.OpenLinkJoinMessage": true, "TalkAppBase.LeaveMessage": false,
                      "KakaoTalk.OpenLinkJoinMessage": true, "KakaoTalk.LeaveMessage": false][feedCellTypeName(message)]
        else { return stop(6) }
    guard let boxedRecord = feedCellStored(message, "record"), let record = feedCellUnwrapped(boxedRecord) else { return stop(7) }
    guard ["TalkAppBase.OpenChatMessageRecord", "TalkAppBase.ViewOnlyMessageRecord"].contains(feedCellTypeName(record))
        else { return stop(8) }
    guard let roomID = feedCellStored(record, "chatID").flatMap(feedCellUnwrapped) as? Int64, roomID > 0 else { return stop(9) }
    guard let container = feedCellStored(model, "chatContainer"), let chat = feedCellStored(container, "bubbleChat")
        else { return stop(10) }
    guard feedCellTypeName(chat) == "ChatBubbleShared.BubbleChat" else { return stop(11) }
    guard feedCellStored(chat, "chatID") as? Int64 == roomID else { return stop(12) }
    guard feedCellStored(chat, "isOpenChat") as? Bool == true else { return stop(13) }
    guard let linkID = feedCellStored(chat, "linkID").flatMap(feedCellUnwrapped) as? Int64, linkID > 0 else { return stop(14) }
    guard let boxedCoordinator = feedCellStored(cell, "coordinator"), let coordinator = feedCellUnwrapped(boxedCoordinator)
        else { return stop(15) }
    guard feedCellTypeName(coordinator) == "KakaoTalk.TalkSystemBubbleCellCoordinator" else { return stop(16) }
    guard let current = feedCellStored(coordinator, "message"), (current as AnyObject) === (message as AnyObject)
        else { return stop(17) }
    guard let boxedHandler = feedCellStored(coordinator, "chatSubmenuHandler"), let handler = feedCellUnwrapped(boxedHandler),
          feedCellTypeName(handler) == "KakaoTalk.ChatMessageCellViewSubmenuHandler" else { return stop(18) }
    guard let boxedTable = feedCellStored(coordinator, "delegate"), let table = feedCellUnwrapped(boxedTable),
          feedCellTypeName(table) == "KakaoTalk.ChattingTableViewController" else { return stop(19) }
    feedCellLastStage = 0
    return FeedCellSnapshot(model: model, message: message as AnyObject, record: record, join: kind,
                            roomID: roomID, linkID: linkID, table: table as AnyObject, handler: handler as AnyObject)
}

func feedCellHasSuperclass(_ value: Any, _ name: String) -> Bool {
    var mirror = Mirror(reflecting: value).superclassMirror
    for _ in 0..<4 {
        guard let m = mirror else { return false }
        if String(reflecting: m.subjectType) == name { return true }
        mirror = m.superclassMirror
    }
    return false
}

// Fields: StyledLabel parser, attributedText, _text, drawFrame, yOffset and
// StyledLabelParser.attributedText (abi.json feed_profile.styled_label*).
// +1 NSDictionary {text, frame?, yOffset?} for a StyledLabel (or the feed cell's
// StyledLabel subclass), else nil. Only stored drawing state is read; a label
// that has not drawn yet has no frame, and then no tap is accepted.
@_cdecl("KTCV2FeedCellLabelSnapshot")
public func ktcv2FeedCellLabelSnapshot(_ viewPointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let viewPointer else { return nil }
    let label = Unmanaged<AnyObject>.fromOpaque(viewPointer).takeUnretainedValue()
    let type = feedCellTypeName(label)
    guard type == "TalkSharedBase.StyledLabel" ||
        (type == "ChatBubble.FeedBubbleCellStyleLabel" && feedCellHasSuperclass(label, "TalkSharedBase.StyledLabel")) else { return nil }
    let parser = feedCellStored(label, "parser").flatMap(feedCellUnwrapped)
    let parsed = (parser.flatMap { feedCellStored($0, "attributedText") }.flatMap(feedCellUnwrapped) as? NSAttributedString)
        ?? (feedCellStored(label, "attributedText").flatMap(feedCellUnwrapped) as? NSAttributedString)
    let raw = feedCellStored(label, "_text") as? String
    guard let text = (parsed?.string.isEmpty == false ? parsed?.string : raw), !text.isEmpty else { return nil }
    var result: [String: Any] = ["text": text]
    if let frame = feedCellStored(label, "drawFrame").flatMap(feedCellUnwrapped) { result["frame"] = frame as AnyObject }
    if let offset = feedCellStored(label, "yOffset") as? CGFloat { result["yOffset"] = Double(offset) }
    return Unmanaged.passRetained(result as NSDictionary).toOpaque()
}

// The chat message model an ordinary bubble cell shows now: cell.coordinator
// .chatSubmenuHandler.message (fields pinned by receipts.fields.chat_bubble_cell,
// .bubble_coordinator, .submenu_handler; a caller lists those sites and verifies
// them itself, C2). +1 object or nil. Used by F13 and F36 to find the visible row
// of a message before asking the table to redraw it. Main thread only.
@_cdecl("KTCV2BubbleCellMessage")
public func ktcv2BubbleCellMessage(_ cellPointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let cellPointer else { return nil }
    let cell = Unmanaged<AnyObject>.fromOpaque(cellPointer).takeUnretainedValue()
    func object(_ owner: Any, _ name: String) -> AnyObject? {
        guard !(owner is any CustomReflectable), let boxed = feedCellStored(owner, name),
              let value = feedCellUnwrapped(boxed), !(value is any CustomReflectable),
              Mirror(reflecting: value).displayStyle == .class else { return nil }
        return value as AnyObject
    }
    guard let coordinator = object(cell, "coordinator"),
          let handler = object(coordinator, "chatSubmenuHandler"),
          let message = object(handler, "message") else { return nil }
    return Unmanaged.passRetained(message).toOpaque()
}
