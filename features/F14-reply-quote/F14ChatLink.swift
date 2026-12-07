// F14: the open-chat link id of a reply preview's `chat` (SPEC F14 EX-QUO6). Foundation only,
// so the host test compiles it with a stand-in TalkSharedBase module.
//
// 2026-12-01 F23 retest (build-m5o): the preview's `chat` field is typed
// TalkSharedBase.TalkChat? (abi quote.preview.chat), a pure Swift class. In an open chat
// it is exactly TalkSharedBase.TalkOpenChat (a TalkChat subclass) whose own stored field
// `linkID` is an Int64 (abi quote.talk_open_chat.link_id, descriptor
// quote.fields.talk_open_chat). It is never the Core Data ObjC class OpenChat, which the
// earlier check required, so every open-chat preview failed with link_class.
import Foundation

// Result codes for the glue: 1 = TalkOpenChat with a readable Int64 linkID (written to
// *link), -1 = another class (not exactly TalkOpenChat), -2 = TalkOpenChat without a
// readable Int64 linkID field.
public func ktcv2F14ChatLink(_ chat: AnyObject, _ link: inout Int64) -> Int32 {
    link = 0
    guard String(reflecting: type(of: chat)) == "TalkSharedBase.TalkOpenChat" else { return -1 }
    // The class's own field descriptor (not a superclass's, not a computed property).
    guard let value = Mirror(reflecting: chat).children.first(where: { $0.label == "linkID" })?.value,
          let id = value as? Int64 else { return -2 }
    link = id
    return 1
}
