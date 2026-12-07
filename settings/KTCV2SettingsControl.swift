import UIKit

// Finds the native settings button inside a verified tab header. The field is
// a Swift existential, so use reflection/casts rather than reading raw storage.
@_cdecl("KTCV2SettingsControl")
public func ktcv2SettingsControl(_ pointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard let pointer else { return nil }
    let object = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
    guard let header = object as? UIView else { return nil }
    let mirror = Mirror(reflecting: object)
    guard mirror.displayStyle == .class else { return nil }
    let fields = mirror.children.filter { $0.label == "settingButton" }
    guard fields.count == 1, let control = fields[0].value as? UIControl,
          control.isDescendant(of: header) else { return nil }
    return Unmanaged.passUnretained(control).toOpaque()
}
