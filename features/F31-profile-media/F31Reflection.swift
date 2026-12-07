// F31 대상 고르기: Swift stored properties read by name through Mirror only.
// Names, mangled types and var/let are pinned by the profile_media.fields.* descriptor
// sites and targets/abi.json (profile_media.*). Only class references come out; no
// field offset or value layout is used (C10). Main thread only.
import Foundation

private let allowed: Set<String> = [
    "KakaoTalk.ProfilePictureViewer|playerLayer",
    "KakaoTalk.ProfilePictureViewer|$__lazy_storage_$_imageView",
    "KakaoTalk.ProfileImageViewController|zoomImageview",  // declared on AbstractImageViewController
    "KakaoTalk.ZoomImageView|zoomView",
    "Profile.ProfileHomeMediaDetailViewController|mediaView",
    "Profile.ProfileMediaView|playerView",
    "Profile.ProfileMediaView|imageView",
    "Profile.ProfilePostDetailImageCell|imageView",  // 25.11.3: the UIImageView itself
    "Profile.ProfilePostDetailAspectImageView|imageView",
]

private func unwrapped(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    return mirror.children.first.map { $0.value }
}

// The stored property `name` of `object` or one of its first two superclasses.
private func stored(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    var depth = 0
    while let m = mirror, depth < 3 {
        if let child = m.children.first(where: { $0.label == name }) { return child.value }
        mirror = m.superclassMirror
        depth += 1
    }
    return nil
}

// A retained class reference held in `field` of `owner`, or nil when the pair is not
// one of the pinned ones or the value is absent / not a class instance.
@_cdecl("KTCV2F31StoredReference")
public func ktcv2F31StoredReference(_ owner: UnsafeRawPointer?, _ field: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let owner, let field else { return nil }
    let object = Unmanaged<AnyObject>.fromOpaque(owner).takeUnretainedValue()
    let name = String(cString: field)
    guard allowed.contains(String(reflecting: type(of: object)) + "|" + name),
          !(object is any CustomReflectable),
          let boxed = stored(object, name), let value = unwrapped(boxed),
          type(of: value) is AnyClass else { return nil }
    return Unmanaged.passRetained(value as AnyObject).toOpaque()
}
