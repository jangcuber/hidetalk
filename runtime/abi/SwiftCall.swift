// runtime/abi: callers of verified native Swift functions (SPEC C10, F22).
// Each native function is declared as a method of an NSObject extension under
// the trampoline symbol in SwiftCall.S, so Swift itself puts the receiver in x20
// (guaranteed: the compiler keeps it alive across the call and never hands its
// ownership over), lowers the argument and the result exactly as the native
// convention in abi.json, and balances every retain/release. NSObject typing
// makes the compiler's own retains objc/unknown-object retains, valid for both
// ObjC and Swift-native receivers. The C side passes object pointers only.
import Foundation

extension NSObject {
    // swift_call_borrowed_object: x20 self, x0 borrowed class reference (may be nil).
    @_silgen_name("KTCV2SwiftCallBorrowedObjectNative")
    func ktcv2SwiftCallBorrowedObjectNative(_ object: AnyObject?)

    // swift_call_optional_int64: x20 self, result payload x0 and nil tag in the low byte of x1.
    @_silgen_name("KTCV2SwiftCallOptionalInt64Native")
    func ktcv2SwiftCallOptionalInt64Native() -> Int64?

    // swift_call_owned_object: x20 self, result an owned (+1) class reference in x0.
    @_silgen_name("KTCV2SwiftCallOwnedObjectNative")
    func ktcv2SwiftCallOwnedObjectNative() -> AnyObject

    // swift_call_borrowed_pair: x20 self, x0 and x1 borrowed class references (may be nil),
    // no result (F23 on 25.11.3: the room screen's reply witness, x0 table, x1 message).
    @_silgen_name("KTCV2SwiftCallBorrowedPairNative")
    func ktcv2SwiftCallBorrowedPairNative(_ first: AnyObject?, _ second: AnyObject?)
}

// Both pointers are borrowed from the C caller for the duration of the call.
@_cdecl("KTCV2SwiftCallBorrowedObject")
public func ktcv2SwiftCallBorrowedObject(_ receiverPointer: UnsafeRawPointer, _ objectPointer: UnsafeRawPointer) {
    let receiver = Unmanaged<NSObject>.fromOpaque(receiverPointer).takeUnretainedValue()
    let object = Unmanaged<AnyObject>.fromOpaque(objectPointer).takeUnretainedValue()
    withExtendedLifetime(object) {
        receiver.ktcv2SwiftCallBorrowedObjectNative(object)
    }
}

// All three pointers are borrowed from the C caller for the duration of the call;
// first goes in x0 and second in x1, in that order.
@_cdecl("KTCV2SwiftCallBorrowedPair")
public func ktcv2SwiftCallBorrowedPair(_ receiverPointer: UnsafeRawPointer, _ firstPointer: UnsafeRawPointer,
                                       _ secondPointer: UnsafeRawPointer) {
    let receiver = Unmanaged<NSObject>.fromOpaque(receiverPointer).takeUnretainedValue()
    let first = Unmanaged<AnyObject>.fromOpaque(firstPointer).takeUnretainedValue()
    let second = Unmanaged<AnyObject>.fromOpaque(secondPointer).takeUnretainedValue()
    withExtendedLifetime((first, second)) {
        receiver.ktcv2SwiftCallBorrowedPairNative(first, second)
    }
}

// 1 and *value when the native result is non-nil, else 0 (value untouched).
@_cdecl("KTCV2SwiftCallOptionalInt64")
public func ktcv2SwiftCallOptionalInt64(_ receiverPointer: UnsafeRawPointer, _ value: UnsafeMutablePointer<Int64>) -> Int32 {
    let receiver = Unmanaged<NSObject>.fromOpaque(receiverPointer).takeUnretainedValue()
    let native: Int64? = receiver.ktcv2SwiftCallOptionalInt64Native()
    guard let native else { return 0 }
    value.pointee = native
    return 1
}

// swift_call_static_optional_int64: a static getter (no instance self; x20 is not an
// argument), result payload x0 and nil tag in the low byte of x1, like the instance form.
@_silgen_name("KTCV2SwiftCallStaticOptionalInt64Native")
func ktcv2SwiftCallStaticOptionalInt64Native() -> Int64?

// 1 and *value when the native result is non-nil, else 0 (value untouched).
@_cdecl("KTCV2SwiftCallStaticOptionalInt64")
public func ktcv2SwiftCallStaticOptionalInt64(_ value: UnsafeMutablePointer<Int64>) -> Int32 {
    let native: Int64? = ktcv2SwiftCallStaticOptionalInt64Native()
    guard let native else { return 0 }
    value.pointee = native
    return 1
}

// The native result is owned by Swift here; the C caller receives one +1
// reference and releases it exactly once (swift_call.mm, __bridge_transfer).
@_cdecl("KTCV2SwiftCallOwnedObject")
public func ktcv2SwiftCallOwnedObject(_ receiverPointer: UnsafeRawPointer) -> UnsafeMutableRawPointer {
    let receiver = Unmanaged<NSObject>.fromOpaque(receiverPointer).takeUnretainedValue()
    let result: AnyObject = receiver.ktcv2SwiftCallOwnedObjectNative()
    return Unmanaged.passRetained(result).toOpaque()
}
