// F03 EX-AD3: read a More ad provider's stored loader by Swift reflection.
// Mirror reads the declared stored property (strong, weak or optional alike),
// so no field offset or Swift value layout is assumed (C10). Main thread only.
import Foundation

@_cdecl("KTCV2StoredLoader")
public func ktcv2StoredLoader(_ owner: UnsafeRawPointer?, _ field: UnsafePointer<CChar>?,
                              _ loaderClass: AnyClass?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let owner, let field, let loaderClass else { return nil }
    let object = Unmanaged<AnyObject>.fromOpaque(owner).takeUnretainedValue()
    guard !(object is any CustomReflectable) else { return nil }
    let name = String(cString: field)
    // The provider's own stored properties only (no superclass walk).
    guard let child = Mirror(reflecting: object).children.first(where: { $0.label == name }),
          let value = unwrapped(child.value) else { return nil }
    let loader = value as AnyObject
    guard ObjectIdentifier(type(of: loader)) == ObjectIdentifier(loaderClass) else { return nil }
    return Unmanaged.passRetained(loader).toOpaque()
}

private func unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}
