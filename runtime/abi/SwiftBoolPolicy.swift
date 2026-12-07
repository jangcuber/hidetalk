// runtime/abi: replacement body for a verified Swift Bool policy (SPEC C10).
// Swift compiles both sides of the native convention (self in x20 guaranteed,
// Bool in w0, Bool out), so nothing about self's ownership is hand-written.
// The client may change only the argument passed to the original, which runs
// exactly once; its result is returned unchanged (never forced true, EX-CMT1).
import Foundation

public typealias KTCV2BoolPolicyDecide = @convention(c) (UnsafeRawPointer, Int32, UInt) -> Int32

private var boolPolicyDecide: KTCV2BoolPolicyDecide?

// Set once, before the hook is placed (runtime/abi/swift_bool_policy.mm).
@_cdecl("KTCV2SwiftBoolPolicySetClient")
public func ktcv2SwiftBoolPolicySetClient(_ decide: KTCV2BoolPolicyDecide) {
    boolPolicyDecide = decide
}

extension NSObject {
    // Forwarded by SwiftBoolPolicy.S to the original native policy.
    @_silgen_name("KTCV2SwiftBoolPolicyOriginal")
    func ktcv2SwiftBoolPolicyOriginal(_ flag: Bool) -> Bool

    // Reached through KTCV2SwiftBoolPolicyEntry, which puts the caller's return
    // address in the second argument register.
    @_silgen_name("KTCV2SwiftBoolPolicyReplacement")
    public func ktcv2SwiftBoolPolicyReplacement(_ flag: Bool, _ caller: UInt) -> Bool {
        var argument = flag
        if let decide = boolPolicyDecide {
            let object = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
            argument = decide(object, flag ? 1 : 0, caller) != 0
        }
        return ktcv2SwiftBoolPolicyOriginal(argument)
    }
}
