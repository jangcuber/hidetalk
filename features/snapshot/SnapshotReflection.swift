// svc.snapshot: describe one diffable identifier by Swift reflection (SPEC C10
// exception). Reads only the type name, the enum case name, one level of payload
// (its type name and case name) and struct field labels. Payload contents are never
// formatted, no field offset or value layout is assumed (C10). Values with custom
// reflection or custom descriptions are unknown (C3). Thread-safe (no shared state).
import Foundation

public typealias KTCV2TypeGate = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> Bool
public typealias KTCV2FactsSink = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> Void

// Shape codes in the record: "E" enum, "S" struct. Fields are separated by U+0001:
//   shape, type, case, hasPayload("1"/"0"), payloadType, payloadCase, fields
@_cdecl("KTCV2DescribeSnapshotValue")
public func ktcv2DescribeSnapshotValue(_ object: UnsafeRawPointer?, _ context: UnsafeMutableRawPointer?,
                                       _ gate: KTCV2TypeGate?, _ sink: KTCV2FactsSink?) -> Bool {
    guard let object, let gate, let sink else { return false }
    let boxed = Unmanaged<AnyObject>.fromOpaque(object).takeUnretainedValue()
    // Diffable identifiers are Hashable; the standard cast unwraps a bridged Swift
    // value without depending on the bridge box layout.
    guard let value = (boxed as? AnyHashable)?.base else { return false }
    let type = String(reflecting: Swift.type(of: value))
    guard type.withCString({ gate(context, $0) }) else { return false }
    guard !(value is any CustomReflectable) else { return false }
    let mirror = Mirror(reflecting: value)
    var record: [String]
    switch mirror.displayStyle {
    case .enum?:
        if let child = mirror.children.first {
            guard let label = child.label else { return false }
            let payload = describePayload(child.value)
            record = ["E", type, label, "1", payload.type, payload.label, ""]
        } else {
            guard let label = payloadFreeCase(value) else { return false }
            record = ["E", type, label, "0", "", "", ""]
        }
    case .struct?:
        let children = Array(mirror.children)
        guard !children.isEmpty, children.allSatisfy({ $0.label != nil }) else { return false }
        let first = describePayload(children[0].value)
        record = ["S", type, "", "0", first.type, first.label, children.map { $0.label! }.joined(separator: ",")]
    default:
        return false
    }
    record.joined(separator: "\u{1}").withCString { sink(context, $0) }
    return true
}

private func payloadFreeCase(_ value: Any) -> String? {
    guard !(value is any CustomStringConvertible), !(value is any CustomDebugStringConvertible) else { return nil }
    return String(describing: value)
}

// One level only: the payload's type name and, when it is an enum, its case name.
private func describePayload(_ value: Any) -> (type: String, label: String) {
    let type = String(reflecting: Swift.type(of: value))
    guard !(value is any CustomReflectable) else { return (type, "") }
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .enum else { return (type, "") }
    if let label = mirror.children.first?.label { return (type, label) }
    return (type, payloadFreeCase(value) ?? "")
}
