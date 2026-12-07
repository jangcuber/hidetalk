// runtime/abi: replacement body for a verified Swift String? getter (SPEC C10, F36).
// Same ownership rule as SwiftStringGetter.swift: Swift compiles both sides of the
// native convention (self in x20 guaranteed, String? result owned), so the
// original's result is either returned as is or dropped by the compiler, and a
// replacement arrives from C as a +1 NSString taken exactly once. nil from the
// original is always returned unchanged (never replaced).
import Foundation

public typealias KTCV2OptionalStringGetterGate = @convention(c) (UnsafeRawPointer) -> Int32
public typealias KTCV2OptionalStringGetterDecide = @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> UnsafeMutableRawPointer?

private var optionalGetterGate: KTCV2OptionalStringGetterGate?
private var optionalGetterDecide: KTCV2OptionalStringGetterDecide?

// Set once, before the hook is placed (runtime/abi/swift_string.mm).
@_cdecl("KTCV2SwiftOptionalStringGetterSetClient")
public func ktcv2SwiftOptionalStringGetterSetClient(_ gate: KTCV2OptionalStringGetterGate,
                                                    _ decide: KTCV2OptionalStringGetterDecide) {
    optionalGetterGate = gate
    optionalGetterDecide = decide
}

extension NSObject {
    // Forwarded by SwiftOptionalStringGetter.S to the original native getter.
    @_silgen_name("KTCV2SwiftOptionalStringGetterOriginal")
    func ktcv2SwiftOptionalStringGetterOriginal() -> String?

    @_silgen_name("KTCV2SwiftOptionalStringGetterReplacement")
    public func ktcv2SwiftOptionalStringGetterReplacement() -> String? {
        let native = ktcv2SwiftOptionalStringGetterOriginal()
        let object = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let text = native, let gate = optionalGetterGate, let decide = optionalGetterDecide,
              gate(object) != 0 else { return native }
        let bridged = text as NSString
        let replacement = withExtendedLifetime(bridged) {
            decide(object, UnsafeRawPointer(Unmanaged.passUnretained(bridged).toOpaque()))
        }
        guard let replacement else { return native }
        return Unmanaged<NSString>.fromOpaque(replacement).takeRetainedValue() as String
    }
}
