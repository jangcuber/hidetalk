// runtime/abi: replacement body for a verified Swift String getter (SPEC C10).
// Swift compiles both sides of the native convention (self in x20 guaranteed,
// String result owned), so ownership is the compiler's, never hand-written:
//   - the original's owned result is either returned as is (moved) or dropped
//     by Swift when a replacement is returned (one release, by the compiler);
//   - a replacement arrives from C as a +1 NSString and is taken exactly once.
// The client is two C function pointers (object pointers only, C convention).
import Foundation

public typealias KTCV2StringGetterGate = @convention(c) (UnsafeRawPointer) -> Int32
public typealias KTCV2StringGetterDecide = @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> UnsafeMutableRawPointer?

private var stringGetterGate: KTCV2StringGetterGate?
private var stringGetterDecide: KTCV2StringGetterDecide?

// Set once, before the hook is placed (runtime/abi/swift_string.mm).
@_cdecl("KTCV2SwiftStringGetterSetClient")
public func ktcv2SwiftStringGetterSetClient(_ gate: KTCV2StringGetterGate, _ decide: KTCV2StringGetterDecide) {
    stringGetterGate = gate
    stringGetterDecide = decide
}

extension NSObject {
    // Forwarded by SwiftStringGetter.S to the original native getter.
    @_silgen_name("KTCV2SwiftStringGetterOriginal")
    func ktcv2SwiftStringGetterOriginal() -> String

    @_silgen_name("KTCV2SwiftStringGetterReplacement")
    public func ktcv2SwiftStringGetterReplacement() -> String {
        let native = ktcv2SwiftStringGetterOriginal()
        let object = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
        // Cheap C gate first: the common path never bridges or allocates.
        guard let gate = stringGetterGate, let decide = stringGetterDecide, gate(object) != 0 else { return native }
        let bridged = native as NSString
        let replacement = withExtendedLifetime(bridged) {
            decide(object, UnsafeRawPointer(Unmanaged.passUnretained(bridged).toOpaque()))
        }
        guard let replacement else { return native }
        return Unmanaged<NSString>.fromOpaque(replacement).takeRetainedValue() as String
    }
}
