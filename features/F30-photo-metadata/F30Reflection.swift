// F30: the PHAsset of a photo generating operation, read by name through Mirror only.
// MediaMessageGeneratingOperation.asset (PHAsset?, var) is pinned by the descriptor
// site image_metadata.fields.media_operation and targets/abi.json; its ObjC ivar
// encoding is empty, so no ivar or offset is used (C10).
import Foundation

@_cdecl("KTCV2F30OperationAsset")
public func ktcv2F30OperationAsset(_ pointer: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard let pointer else { return nil }
    let operation = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
    guard String(reflecting: type(of: operation)) == "KakaoTalk.PhotoMessageGeneratingOperation",
          !(operation is any CustomReflectable),
          let parent = Mirror(reflecting: operation).superclassMirror,
          String(reflecting: parent.subjectType) == "KakaoTalk.MediaMessageGeneratingOperation",
          let child = parent.children.first(where: { $0.label == "asset" }) else { return nil }
    let boxed = Mirror(reflecting: child.value)
    let value: Any? = boxed.displayStyle == .optional ? boxed.children.first?.value : child.value
    guard let asset = value as? NSObject, let assetClass = NSClassFromString("PHAsset"),
          asset.isKind(of: assetClass) else { return nil }
    return Unmanaged.passRetained(asset).toOpaque()
}
