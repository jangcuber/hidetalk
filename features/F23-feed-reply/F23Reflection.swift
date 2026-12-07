// F23: which notice a swipe replies to. Swift Mirror only, by stored property
// name (C10), on top of svc.feed_cell's cell snapshot: the record's serverLogID
// (the reply source) and threadID (must be nil: a room-body notice), for
// OpenChatMessageRecord or ViewOnlyMessageRecord (abi.json *.server_log_id,
// *.thread_id). No getter, closure or stored action block is called; nothing
// is logged here (C7).
import Foundation

// +1 NSDictionary {roomID, linkID, sourceID, message, handler} or nil.
@_cdecl("KTCV2F23Source")
public func ktcv2F23Source(_ cellPointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let cellPointer else { return nil }
    let cell = Unmanaged<AnyObject>.fromOpaque(cellPointer).takeUnretainedValue()
    guard let snapshot = feedCellSnapshot(cell) else { return nil }
    guard let source = feedCellStored(snapshot.record, "serverLogID").flatMap(feedCellUnwrapped) as? Int64, source > 0,
          let thread = feedCellStored(snapshot.record, "threadID"),
          Mirror(reflecting: thread).displayStyle == .optional, feedCellUnwrapped(thread) == nil else {
        feedCellLastStage = 31; return nil
    }
    let result: NSDictionary = ["roomID": snapshot.roomID, "linkID": snapshot.linkID, "sourceID": source,
                                "message": snapshot.message, "handler": snapshot.handler]
    return Unmanaged.passRetained(result).toOpaque()
}

// 25.11.3 (iOS 16, variant kOwner): the room screen that owns this notice's table. The
// cell's table (svc.feed_cell: coordinator.delegate, KakaoTalk.ChattingTableViewController)
// and its weak `delegate` (ChattingTableViewController field descriptor
// feed_profile.ranges.10; abi.json feed_profile.table.delegate), whose dynamic type must be
// exactly KakaoTalk.OpenChattingViewController (feed_profile.fields.open_chatting_view_controller).
// Stored properties only; no getter, closure or witness is read here.
// +1 NSDictionary {owner, table, message} from one snapshot, or nil.
@_cdecl("KTCV2F23Owner")
public func ktcv2F23Owner(_ cellPointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let cellPointer else { return nil }
    let cell = Unmanaged<AnyObject>.fromOpaque(cellPointer).takeUnretainedValue()
    guard let snapshot = feedCellSnapshot(cell) else { return nil }
    guard let boxed = feedCellStored(snapshot.table, "delegate"), let owner = feedCellUnwrapped(boxed),
          feedCellTypeName(owner) == "KakaoTalk.OpenChattingViewController" else {
        feedCellLastStage = 32; return nil
    }
    let result: NSDictionary = ["owner": owner as AnyObject, "table": snapshot.table, "message": snapshot.message]
    return Unmanaged.passRetained(result).toOpaque()
}
