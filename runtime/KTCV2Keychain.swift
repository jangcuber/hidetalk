// Replacement for TalkCommon's keychain access-group getter (EX-INS2).
// The native getter ignores its protocol/generic inputs and returns a Swift
// String in x0/x1, so this must stay a Swift-ABI symbol, not a C function.
import Foundation

private var portableGroup = ""

@_cdecl("KTCV2SetPortableAccessGroup")
public func ktcv2SetPortableAccessGroup(_ group: UnsafePointer<CChar>) {
    // Written once before the static branch is registered, then immutable.
    precondition(portableGroup.isEmpty)
    portableGroup = String(cString: group)
}

@_silgen_name("KTCV2PortableAccessGroup")
public func ktcv2PortableAccessGroup() -> String {
    return portableGroup
}
