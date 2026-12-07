// F22: who a join/leave notice is about, and where its nickname is drawn.
// Swift Mirror only, by stored property name (C10), on top of svc.feed_cell's
// cell snapshot. Fields read here (abi.json feed_profile.*): the view model's
// linkableUsers; OpenLinkJoinMessage.innerMembers and linkID; the single
// member's id, linkID and nickName; the record's leaveMemberUserID,
// leaveMemberIDs, feedType and message; ChattingTableViewController.delegate;
// BaseChattingViewController.chat; TalkUser.id and TalkOpenLinkUser.linkID of
// the converted member. Label text comes from svc.feed_cell. Nothing is logged
// here, and no name or ID leaves through a log (C7).
// KakaoTalk 25.11.3 (iOS 16, `joinUsers` != 0, F22FeedProfile.mm variant kJoinUser):
// innerMembers is Set<HashableTalkOpenLinkUser>? and each entry's `user` is a
// TalkSharedBase.TalkOpenLinkUser (id from TalkUser, linkID, nickName String?),
// pinned by the added row feed_profile.fields.join_user_entry and the TalkUser /
// TalkOpenLinkUser descriptor sites; 26.x reads TalkAppBase.OpenLinkJoinMember.
import Foundation

private protocol F22Members {
    var f22Count: Int { get }
    var f22First: Any? { get }
}
extension Set: F22Members {
    fileprivate var f22Count: Int { count }
    fileprivate var f22First: Any? { first.map { $0 as Any } }
}

private struct F22JoinFeed: Decodable {
    struct Member: Decodable {
        let userId: Int64
        let nickName: String
    }
    let feedType: Int32
    let members: [Member]
}

private func f22Name(_ value: Any?) -> String? {
    guard let value, let name = feedCellUnwrapped(value) as? String,
          !name.isEmpty, name.utf16.count <= 128 else { return nil }
    return name
}

// (member id, nickname, path) of a single-member join notice, or nil with
// feedCellLastStage set to the guard that refused (30-37 member set, 40-46
// stored feed JSON). path 1 = innerMembers, 2 = record JSON.
// Diagnosis (C7: shape codes and small numbers only, never text or IDs) of the
// last join-path refusal, read by F22FeedProfile.mm through KTCV2F22JoinShape.
nonisolated(unsafe) var f22ShapeCode: Int32 = 0       // see f22RecordShape
nonisolated(unsafe) var f22ShapeFeedType: Int32 = -1  // record.feedType, -1 absent
nonisolated(unsafe) var f22ShapeMembers: Int32 = 0    // innerMembers: 0 no field, 1 nil, 2 + count

// record type (1 OpenChat, 2 ViewOnly, 3 other) x100000 + message field present
// x10000 + Optional nil x1000 + dynamic type (0 none, 1 String, 2 NSString, 3
// other) x100 + UTF-8 length bucket (0 empty, 1 <64, 2 <256, 3 <1024, 4 <4096,
// 5 <=8192, 6 longer) x10 + first byte '{'.
private func f22RecordShape(_ record: Any) -> Int32 {
    let recordType: Int32 = ["TalkAppBase.OpenChatMessageRecord": 1, "TalkAppBase.ViewOnlyMessageRecord": 2][feedCellTypeName(record)] ?? 3
    var code = recordType * 100000
    guard let stored = feedCellStored(record, "message") else { return code }
    code += 10000
    let mirror = Mirror(reflecting: stored)
    let inner: Any?
    if mirror.displayStyle == .optional {
        inner = mirror.children.first.map { $0.value }
        if inner == nil { return code + 1000 }
    } else {
        inner = stored
    }
    guard let value = inner else { return code }
    var length = -1, brace = false
    if type(of: value) == String.self, let text = value as? String {
        code += 100
        length = text.utf8.count; brace = text.utf8.first == UInt8(ascii: "{")
    } else if let text = value as? NSString {
        code += 200
        let utf8 = (text as String).utf8
        length = utf8.count; brace = utf8.first == UInt8(ascii: "{")
    } else {
        return code + 300
    }
    let bucket: Int32 = length == 0 ? 0 : length < 64 ? 1 : length < 256 ? 2 : length < 1024 ? 3 :
        length < 4096 ? 4 : length <= 8192 ? 5 : 6
    return code + bucket * 10 + (brace ? 1 : 0)
}

private func f22NoteJoinShape(_ snapshot: FeedCellSnapshot, _ boxedMembers: Any?) {
    f22ShapeCode = f22RecordShape(snapshot.record)
    f22ShapeFeedType = (feedCellStored(snapshot.record, "feedType").flatMap(feedCellUnwrapped) as? Int32) ?? -1
    if let boxedMembers {
        if let members = feedCellUnwrapped(boxedMembers) {
            f22ShapeMembers = 2 + Int32((members as? any F22Members)?.f22Count ?? 0)
        } else {
            f22ShapeMembers = 1
        }
    } else {
        f22ShapeMembers = 0
    }
}

@_cdecl("KTCV2F22JoinShape")
public func ktcv2F22JoinShape(_ feedType: UnsafeMutablePointer<Int32>, _ members: UnsafeMutablePointer<Int32>) -> Int32 {
    feedType.pointee = f22ShapeFeedType
    members.pointee = f22ShapeMembers
    return f22ShapeCode
}

private func f22JoinMember(_ snapshot: FeedCellSnapshot, _ joinUsers: Bool) -> (Int64, String, Int32)? {
    let message = snapshot.message
    let boxed = feedCellStored(message, "innerMembers")
    func stop(_ stage: Int32) -> (Int64, String, Int32)? {
        feedCellLastStage = stage
        if stage >= 40 { f22NoteJoinShape(snapshot, boxed) }
        return nil
    }
    guard let boxed else { return stop(30) }
    if let members = feedCellUnwrapped(boxed) {
        guard let set = members as? any F22Members else { return stop(31) }
        guard set.f22Count == 1, let entry = set.f22First else { return stop(32) }
        guard let user = feedCellStored(entry, "user"),
              joinUsers ? (feedCellTypeName(user) == "TalkSharedBase.TalkOpenLinkUser" ||
                           feedCellHasSuperclass(user, "TalkSharedBase.TalkOpenLinkUser"))
                        : feedCellTypeName(user) == "TalkAppBase.OpenLinkJoinMember" else { return stop(33) }
        guard let id = feedCellStored(user, "id") as? Int64, id > 0 else { return stop(34) }
        guard feedCellStored(user, "linkID") as? Int64 == snapshot.linkID else { return stop(35) }
        if let name = f22Name(feedCellStored(user, "nickName")) { return (id, name, 1) }
        // 26.9.2 fills the set before the nickname (it is still ""; 26.10 updates the set
        // through memberUpdateTask). The stored feed JSON below names the member: use it
        // only when it is this same member.
        guard let fromJSON = f22JoinFromJSON(snapshot, stop) else { return nil }  // stage 40-46
        guard fromJSON.0 == id else { return stop(37) }  // the JSON names another member
        return (id, fromJSON.1, 4)  // path 4: member set id, name from the feed JSON
    }
    return f22JoinFromJSON(snapshot, stop)
}

private func f22JoinFromJSON(_ snapshot: FeedCellSnapshot,
                             _ stop: (Int32) -> (Int64, String, Int32)?) -> (Int64, String, Int32)? {
    let message = snapshot.message
    // The notice can be drawn before the member set is filled; the stored feed
    // JSON then names the same single member (record.feedType must agree).
    guard let boxedLink = feedCellStored(message, "linkID"), type(of: boxedLink) == Optional<Int64>.self else { return stop(40) }
    if let link = feedCellUnwrapped(boxedLink) as? Int64, link != snapshot.linkID { return stop(41) }
    guard let feedType = feedCellStored(snapshot.record, "feedType") as? Int32, feedType > 0 else { return stop(42) }
    guard let text = feedCellStored(snapshot.record, "message").flatMap(feedCellUnwrapped) as? String,
          text.utf8.count <= 8192 else { return stop(43) }
    guard let feed = try? JSONDecoder().decode(F22JoinFeed.self, from: Data(text.utf8)) else { return stop(44) }
    guard feed.feedType == feedType, feed.members.count == 1, let member = feed.members.first else { return stop(45) }
    guard member.userId > 0, let name = f22Name(member.nickName) else { return stop(46) }
    return (member.userId, name, 2)
}

// +1 NSDictionary or nil. Always: departure (Bool), message, roomID, linkID;
// join: names ([String], one) and memberID; leave: memberID when the record has
// it. full != 0 adds table (ChattingTableViewController) and chat (the room's
// managed Chat object), read through table.delegate (OpenChattingViewController).
@_cdecl("KTCV2F22Source")
public func ktcv2F22Source(_ cellPointer: UnsafeRawPointer?, _ full: Int32, _ joinUsers: Int32) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let cellPointer else { return nil }
    let cell = Unmanaged<AnyObject>.fromOpaque(cellPointer).takeUnretainedValue()
    guard let snapshot = feedCellSnapshot(cell) else { return nil }
    guard let links = feedCellStored(snapshot.model, "linkableUsers"),
          Mirror(reflecting: links).displayStyle == .optional, feedCellUnwrapped(links) == nil else {
        feedCellLastStage = 21; return nil
    }
    var result: [String: Any] = ["departure": !snapshot.join, "message": snapshot.message,
                                 "roomID": snapshot.roomID, "linkID": snapshot.linkID]
    if snapshot.join {
        guard let (id, name, path) = f22JoinMember(snapshot, joinUsers != 0) else { return nil }
        result["memberID"] = id
        result["names"] = [name]
        result["path"] = path
    } else {
        // A multi-member departure lists leaveMemberIDs; only a single one is handled.
        guard let many = feedCellStored(snapshot.record, "leaveMemberIDs"),
              Mirror(reflecting: many).displayStyle == .optional, feedCellUnwrapped(many) == nil else {
            feedCellLastStage = 23; return nil
        }
        result["path"] = 3
        if let id = feedCellStored(snapshot.record, "leaveMemberUserID").flatMap(feedCellUnwrapped) as? Int64, id > 0 {
            result["memberID"] = id
        }
    }
    if full != 0 {
        guard let boxedOwner = feedCellStored(snapshot.table, "delegate"),
              let owner = feedCellUnwrapped(boxedOwner),
              feedCellTypeName(owner) == "KakaoTalk.OpenChattingViewController" else {
            feedCellLastStage = 24; return nil
        }
        guard let boxedChat = feedCellStored(owner, "chat"), let chat = feedCellUnwrapped(boxedChat) else {
            feedCellLastStage = 25; return nil
        }
        result["table"] = snapshot.table
        result["chat"] = chat as AnyObject
    }
    return Unmanaged.passRetained(result as NSDictionary).toOpaque()
}

// 1 when the converted member is exactly a TalkOpenLinkMember (a TalkOpenLinkUser,
// a TalkUser) with this id and link, else 0.
@_cdecl("KTCV2F22MemberIdentity")
public func ktcv2F22MemberIdentity(_ userPointer: UnsafeRawPointer?, _ memberID: Int64, _ linkID: Int64) -> Int32 {
    guard let userPointer, memberID > 0, linkID > 0 else { return 0 }
    let user = Unmanaged<AnyObject>.fromOpaque(userPointer).takeUnretainedValue()
    guard feedCellTypeName(user) == "TalkSharedBase.TalkOpenLinkMember",
          feedCellHasSuperclass(user, "TalkSharedBase.TalkOpenLinkUser"), feedCellHasSuperclass(user, "TalkSharedBase.TalkUser"),
          feedCellStored(user, "id") as? Int64 == memberID,
          feedCellStored(user, "linkID") as? Int64 == linkID else { return 0 }
    return 1
}
