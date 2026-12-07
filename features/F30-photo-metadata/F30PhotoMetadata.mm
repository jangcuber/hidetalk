// F30 사진 위치·촬영 정보 제거 (SPEC F30, EX-META1, EX-META2, C10 second exception).
// Two routes: ① the transmission file paths of photo/collage messages get a cleaned
// copy; ② the PhotoKit data a photo generating operation asks for is cleaned in the
// result block. Only the switch decides; the original path/data is used whenever
// cleaning cannot be proven (sending is never blocked). Logs: bits and error codes (C7).
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import "KTCV2Runtime.h"
#include <unistd.h>
#include "../../core/privacy_media.hpp"

extern "C" void *KTCV2F30OperationAsset(const void *operation);

namespace {
using PathFn = NSString *(*)(id, SEL);
using PathsFn = NSArray *(*)(id, SEL);
using StartFn = void (*)(id, SEL);
using RequestFn = int32_t (*)(id, SEL, id, id, id);
using ResultBlock = void (^)(NSData *, NSString *, uint32_t, NSDictionary *);
PathFn originalPath = nullptr;
PathsFn originalPaths = nullptr;
StartFn originalStart = nullptr;
RequestFn originalRequest = nullptr;
bool installed = false;
NSString *outputDirectory = nil;
ktcv2::core::CopyCache *copies = nullptr;
NSMapTable<id, NSMutableArray *> *claims = nil;  // asset (identity) -> one token per started operation

constexpr const char kPhotoManager[] = "PHImageManager";
constexpr const char kRequestSelector[] = "requestImageDataAndOrientationForAsset:options:resultHandler:";
constexpr const char kRequestTypes[] = "i40@0:8@16@24@?32";
constexpr const char kPhotosImage[] = "/Photos.framework/Photos";

const char *Key() {
    static const char *key = ktcv2::gen::kNodes[ktcv2::NodeIndex("F30")].prefKey;
    return key;
}
bool Enabled() { return installed && ktcv2::Pref(Key()); }

// ---- metadata facts (core::MetaBits, core::FrameFacts) ----
// Every frame as ImageIO reads it back; gpsCoordinates is set when any frame has both.
std::vector<ktcv2::core::FrameFacts> Frames(CGImageSourceRef source, bool *gpsCoordinates) {
    std::vector<ktcv2::core::FrameFacts> frames;
    const size_t n = source ? CGImageSourceGetCount(source) : 0;
    for (size_t i = 0; i < n; ++i) {
        ktcv2::core::FrameFacts f;
        NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, i, nullptr));
        if (p) {
            f.readable = true;
            NSDictionary *tiff = p[(NSString *)kCGImagePropertyTIFFDictionary];
            NSDictionary *gps = p[(NSString *)kCGImagePropertyGPSDictionary];
            if (gps) f.mask |= ktcv2::core::kMetaGPS;
            if (gpsCoordinates && [gps[(NSString *)kCGImagePropertyGPSLatitude] isKindOfClass:NSNumber.class] &&
                [gps[(NSString *)kCGImagePropertyGPSLongitude] isKindOfClass:NSNumber.class])
                *gpsCoordinates = true;
            if (p[(NSString *)kCGImagePropertyExifDictionary]) f.mask |= ktcv2::core::kMetaExif;
            if (p[(NSString *)kCGImagePropertyIPTCDictionary]) f.mask |= ktcv2::core::kMetaIptc;
            if (p[(NSString *)kCGImagePropertyMakerAppleDictionary]) f.mask |= ktcv2::core::kMetaMakerApple;
            if (tiff[(NSString *)kCGImagePropertyTIFFMake] || tiff[(NSString *)kCGImagePropertyTIFFModel])
                f.mask |= ktcv2::core::kMetaCamera;
            if (tiff[(NSString *)kCGImagePropertyTIFFDateTime]) f.mask |= ktcv2::core::kMetaDate;
            if (tiff[(NSString *)kCGImagePropertyTIFFSoftware]) f.mask |= ktcv2::core::kMetaSoftware;
            id o = p[(NSString *)kCGImagePropertyOrientation];
            f.orientation = [o isKindOfClass:NSNumber.class] ? [o intValue] : 0;
        }
        frames.push_back(f);
    }
    return frames;
}

unsigned MaskOf(const std::vector<ktcv2::core::FrameFacts> &frames) {
    unsigned mask = 0;
    for (const auto &f : frames) mask |= f.mask;
    return mask;
}

id Orientation(CGImageSourceRef source, size_t index) {
    NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, nullptr));
    return p[(NSString *)kCGImagePropertyOrientation];
}

// Writes `source` into `destination`: pass 0 copies the encoded frames with a fresh
// metadata set holding only the orientation; pass 1 (single frame, e.g. HEIC whose
// lossless copy keeps metadata) decodes and re-encodes at quality 0.92.
bool Write(CGImageSourceRef source, CGImageDestinationRef destination, id orientation, int pass) {
    if (pass == 0) {
        CGMutableImageMetadataRef clean = CGImageMetadataCreateMutable();
        if (orientation)
            CGImageMetadataSetValueMatchingImageProperty(clean, kCGImagePropertyTIFFDictionary,
                                                         kCGImagePropertyTIFFOrientation, (__bridge CFTypeRef)orientation);
        NSDictionary *options = @{(NSString *)kCGImageDestinationMetadata: (__bridge id)clean,
                                  (NSString *)kCGImageDestinationMergeMetadata: @NO,
                                  (NSString *)kCGImageMetadataShouldExcludeXMP: @YES,
                                  (NSString *)kCGImageMetadataShouldExcludeGPS: @YES,
                                  (NSString *)kCGImageDestinationPreserveGainMap: @YES};
        CFErrorRef error = nullptr;
        const bool ok = CGImageDestinationCopyImageSource(destination, source, (__bridge CFDictionaryRef)options, &error);
        if (error) CFRelease(error);
        CFRelease(clean);
        return ok;
    }
    if (CGImageSourceGetCount(source) != 1) return false;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
    if (!image) return false;
    NSMutableDictionary *props = [@{(NSString *)kCGImageDestinationLossyCompressionQuality: @0.92} mutableCopy];
    if (orientation) props[(NSString *)kCGImagePropertyOrientation] = orientation;
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)props);
    CGImageRelease(image);
    return CGImageDestinationFinalize(destination);
}

struct Result {
    NSData *data = nil;
    bool inGPS = false;
    unsigned inMask = 0, outMask = 0;
    long code = 0;  // our own failure code (EX-META2: never a path)
};

// Cleans encoded image data; result.data is nil when it cannot be proven clean.
Result CleanData(NSData *input) {
    Result r;
    CGImageSourceRef source = input.length ? CGImageSourceCreateWithData((__bridge CFDataRef)input, nullptr) : nullptr;
    if (!source || CGImageSourceGetCount(source) == 0 || !CGImageSourceGetType(source)) {
        if (source) CFRelease(source);
        r.code = 11;
        return r;
    }
    const auto in = Frames(source, &r.inGPS);
    r.inMask = MaskOf(in);
    id orientation = Orientation(source, 0);
    for (int pass = 0; pass < 2 && !r.data; ++pass) {
        NSMutableData *out = [NSMutableData data];
        CGImageDestinationRef dest = CGImageDestinationCreateWithData(
            (__bridge CFMutableDataRef)out, CGImageSourceGetType(source), pass == 0 ? CGImageSourceGetCount(source) : 1, nullptr);
        const bool written = dest && Write(source, dest, orientation, pass);
        if (dest) CFRelease(dest);
        if (!written) continue;
        CGImageSourceRef check = CGImageSourceCreateWithData((__bridge CFDataRef)out, nullptr);
        const auto got = Frames(check, nullptr);
        if (ktcv2::core::CopyVerified(in, got, pass == 1)) {  // EX-META3
            r.data = out;
            r.outMask = MaskOf(got);
        }
        if (check) CFRelease(check);
    }
    CFRelease(source);
    if (!r.data) r.code = 13;
    return r;
}

// ① A cleaned copy of a transmission file (same extension, new name), or nil.
NSString *CleanCopy(NSString *path, long *code) {
    BOOL directory = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory] || directory) { *code = 2; return nil; }
    NSData *input = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    Result r = CleanData(input);
    if (!r.data) { *code = r.code; return nil; }
    if (![NSFileManager.defaultManager createDirectoryAtPath:outputDirectory withIntermediateDirectories:YES
                                                  attributes:nil error:nil]) { *code = 4; return nil; }
    NSString *name = NSUUID.UUID.UUIDString;
    if (path.pathExtension.length) name = [name stringByAppendingPathExtension:path.pathExtension];
    NSString *out = [outputDirectory stringByAppendingPathComponent:name];
    if (![r.data writeToFile:out options:NSDataWritingAtomic error:nil]) { *code = 5; return nil; }
    return out;
}

NSString *Transmission(NSString *path) {
    if (!Enabled() || ![path isKindOfClass:NSString.class] || !path.length || [path hasPrefix:outputDirectory]) return path;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    NSString *key = [NSString stringWithFormat:@"%@|%@|%@", path, attrs[NSFileSize] ?: @0,
                     @([attrs[NSFileModificationDate] ?: NSDate.distantPast timeIntervalSince1970])];
    const std::string cleaned = copies->Get(key.UTF8String ?: "", [&] {  // EX-META1
        long code = 0;
        NSString *copy = CleanCopy(path, &code);
        ktcv2::CountRun("F30");
        ktcv2::Log({{"f", "F30"}, {"ev", "clean"}, {"entry", "file"}, {"ok", copy != nil},
                    {"reason", copy ? nullptr : "metadata"}, {"status", static_cast<int>(code)}});
        return std::string(copy.fileSystemRepresentation ?: "");
    }, [](const std::string &copy) {  // D-24: a purged copy is made again
        return access(copy.c_str(), F_OK) == 0;
    });
    return cleaned.empty() ? path : [NSFileManager.defaultManager stringWithFileSystemRepresentation:cleaned.c_str()
                                                                                              length:cleaned.size()];
}

NSString *PhotoPath(id self, SEL selector) {
    return Transmission(originalPath ? originalPath(self, selector) : nil);
}

NSArray *CollagePaths(id self, SEL selector) {
    NSArray *paths = originalPaths ? originalPaths(self, selector) : nil;
    if (!Enabled() || ![paths isKindOfClass:NSArray.class] || !paths.count) return paths;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:paths.count];
    bool changed = false;
    for (id value in paths) {
        id next = [value isKindOfClass:NSString.class] ? Transmission(value) : value;
        changed |= ![next isEqual:value];
        [out addObject:next ?: NSNull.null];
    }
    return changed ? out : paths;
}

// ② One claim per started photo operation; the next data request for that asset consumes it.
id AddClaim(id asset) {
    NSObject *token = [NSObject new];
    @synchronized(claims) {
        NSMutableArray *list = [claims objectForKey:asset];
        if (!list) [claims setObject:(list = [NSMutableArray array]) forKey:asset];
        [list addObject:token];
    }
    return token;
}

bool TakeClaim(id asset, id token) {
    if (!asset) return false;
    @synchronized(claims) {
        NSMutableArray *list = [claims objectForKey:asset];
        const NSUInteger at = token ? [list indexOfObjectIdenticalTo:token] : (list.count ? 0 : NSNotFound);
        if (at == NSNotFound) return false;
        [list removeObjectAtIndex:at];
        if (!list.count) [claims removeObjectForKey:asset];
        return true;
    }
}

void OperationStart(id self, SEL selector) {
    id asset = Enabled() ? (__bridge_transfer id)KTCV2F30OperationAsset((__bridge const void *)self) : nil;
    id token = asset ? AddClaim(asset) : nil;
    if (originalStart) originalStart(self, selector);
    if (token)  // expire only this operation's claim if no request consumed it
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                       ^{ TakeClaim(asset, token); });
}

int32_t Request(id self, SEL selector, id asset, id options, id handler) {
    if (!originalRequest) return 0;
    // The claim is consumed either way; with the switch OFF now the app's own handler runs untouched.
    if (!handler || !TakeClaim(asset, nil) || !Enabled()) return originalRequest(self, selector, asset, options, handler);
    ResultBlock app = [handler copy];
    ResultBlock wrapped = ^(NSData *data, NSString *uti, uint32_t orientation, NSDictionary *info) {
        if (!Enabled()) { app(data, uti, orientation, info); return; }  // switched OFF since the request
        Result r = data ? CleanData(data) : Result{};
        ktcv2::CountRun("F30");
        ktcv2::Log({{"f", "F30"}, {"ev", "clean"}, {"entry", "photokit"}, {"ok", r.data != nil},
                    {"state", r.inGPS ? "gps" : "nogps"}, {"count", r.inMask}, {"status", static_cast<int>(r.outMask)}});
        app(r.data ?: data, uti, orientation, info);
    };
    return originalRequest(self, selector, asset, options, wrapped);
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F30(void) {
    using namespace ktcv2;
    const uint16_t guards[] = {gen::kSite_image_metadata_collage_paths_body,
                               gen::kSite_image_metadata_operation_start_body, gen::kSite_image_metadata_fields_media_operation,
                               gen::kSite_image_metadata_fields_photo_operation, gen::kSite_image_metadata_photo_path,
                               gen::kSite_image_metadata_collage_paths, gen::kSite_image_metadata_operation_start};
    const char *why = nullptr;
    for (uint16_t site : guards)
        if (!VerifySite(site, &why)) return {false, why};
    // Optional site: 26.x reaches the photo path through a 12-byte thunk and its own Swift
    // body; 25.11.3 inlines that body into the ObjC IMP (image_metadata.photo_path covers
    // it there). All placeholders = no separate body on this version; a real row that
    // does not verify stops F30 (CheckVariant).
    const uint16_t kOutlinedPath[] = {gen::kSite_image_metadata_photo_path_body};
    if (CheckVariant(kOutlinedPath, 1, &why) == VariantState::Bad) return {false, why};
    Class operation = objc_lookUpClass(gen::kSites[gen::kSite_image_metadata_operation_start].cls);
    if (!operation || class_getSuperclass(operation) != objc_lookUpClass("_TtC9KakaoTalk31MediaMessageGeneratingOperation") ||
        !objc_lookUpClass("PHAsset"))
        return {false, "operation_class"};
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    outputDirectory = [caches stringByAppendingPathComponent:@"KakaoTalkCustomizer/StrippedUploads"];
    [NSFileManager.defaultManager removeItemAtPath:outputDirectory error:nil];  // our own copies of the last run
    copies = new core::CopyCache();
    claims = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality
                                       valueOptions:NSPointerFunctionsStrongMemory capacity:0];
    // ② first: if the system method cannot be taken, nothing of the app is touched (C2).
    InstallOutcome r = HookSystemObjC(kPhotoManager, kRequestSelector, kRequestTypes, kPhotosImage,
                                      reinterpret_cast<IMP>(&Request), reinterpret_cast<IMP *>(&originalRequest));
    if (r.ok) r = HookObjC(gen::kSite_image_metadata_operation_start, reinterpret_cast<IMP>(&OperationStart),
                           reinterpret_cast<IMP *>(&originalStart));
    if (r.ok) r = HookObjC(gen::kSite_image_metadata_photo_path, reinterpret_cast<IMP>(&PhotoPath),
                           reinterpret_cast<IMP *>(&originalPath));
    if (r.ok) r = HookObjC(gen::kSite_image_metadata_collage_paths, reinterpret_cast<IMP>(&CollagePaths),
                           reinterpret_cast<IMP *>(&originalPaths));
    installed = r.ok;  // hooks that went in stay pass-through otherwise
    Log({{"f", "F30"}, {"ev", "install"}, {"ok", r.ok}, {"reason", r.reason}});
    return r;
}
