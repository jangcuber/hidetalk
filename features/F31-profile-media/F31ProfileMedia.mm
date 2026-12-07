// F31 프로필 미디어 길게 눌러 저장 (SPEC F31, EX-PROF1).
// Four verified screen entries attach one long press each. What the press saves is
// core::ChooseMedia over facts measured here (visible players, visible picture).
// Nothing is added to app classes: the gesture target and the save callbacks are
// our own object. Logs carry kinds and results only (C7).
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import "KTCV2Runtime.h"
#include "../../core/privacy_media.hpp"

extern "C" void *KTCV2F31StoredReference(const void *owner, const char *field);

namespace {
using LoadFn = void (*)(UIViewController *, SEL);
using AppearFn = void (*)(UIViewController *, SEL, BOOL);
LoadFn originalPicture = nullptr, originalImage = nullptr, originalHome = nullptr;
AppearFn originalHistory = nullptr;
bool installed = false;
bool historyDirect = false;  // the history photo cell holds its UIImageView itself (25.11.3)
char kGestureKey;

const char *Key() {
    static const char *key = ktcv2::gen::kNodes[ktcv2::NodeIndex("F31")].prefKey;
    return key;
}

id Stored(id owner, const char *field) {
    return owner ? (__bridge_transfer id)KTCV2F31StoredReference((__bridge const void *)owner, field) : nil;
}

bool IsClass(id object, const char *name) { return object && object_getClass(object) == objc_lookUpClass(name); }

ktcv2::core::Rect R(CGRect r) {
    if (CGRectIsNull(r) || CGRectIsInfinite(r)) return {};
    return {r.origin.x, r.origin.y, r.size.width, r.size.height};
}

// Picture area of an image view in `root` coordinates, clipped by clipping ancestors;
// empty when the view or an ancestor is hidden or transparent (EX-PROF1).
ktcv2::core::Rect VisiblePicture(id candidate, UIView *root) {
    if (![candidate isKindOfClass:UIImageView.class]) return {};
    UIImageView *view = candidate;
    if (!view.image || ![view isDescendantOfView:root]) return {};
    const auto picture = ktcv2::core::ImageContentRect(R(view.bounds), view.image.size.width, view.image.size.height,
                                                       static_cast<int>(view.contentMode));
    if (picture.Empty()) return {};
    auto visible = R([view convertRect:CGRectMake(picture.x, picture.y, picture.w, picture.h) toView:root]);
    for (UIView *a = view; a; a = a.superview) {
        if (a.hidden || a.alpha <= 0.01) return {};
        if (a.clipsToBounds) visible = ktcv2::core::Intersect(visible, R([a convertRect:a.bounds toView:root]));
        if (a == root) break;
    }
    return ktcv2::core::Intersect(visible, R(root.bounds));
}

// Counts playing, visible AVPlayerLayers under `layer`; remembers the one at the point.
void Players(CALayer *layer, CALayer *root, CGPoint point, ktcv2::core::PressFacts &facts, AVPlayerLayer **hit,
             unsigned depth, unsigned &budget) {
    if (!layer || layer.hidden || layer.opacity <= 0.01) return;
    // A visible subtree we cannot finish could hold the player: never fall back to its poster.
    if (budget == 0 || depth > 16) { facts.walkExhausted = true; return; }
    --budget;
    if ([layer isKindOfClass:AVPlayerLayer.class] && ((AVPlayerLayer *)layer).player.currentItem) {
        CGRect video = ((AVPlayerLayer *)layer).videoRect;
        auto visible = CGRectIsEmpty(video) ? ktcv2::core::Rect{} : R([layer convertRect:video toLayer:root]);
        CALayer *a = layer;
        for (; a; a = a.superlayer) {
            if (a.hidden || a.opacity <= 0.01) { visible = {}; break; }
            if (a.masksToBounds) visible = ktcv2::core::Intersect(visible, R([a convertRect:a.bounds toLayer:root]));
            if (a == root) break;
        }
        visible = ktcv2::core::Intersect(visible, R(root.bounds));
        if (a == root && !visible.Empty()) {
            ++facts.visiblePlayers;
            if (visible.Contains(point.x, point.y)) { ++facts.playersAtPoint; *hit = (AVPlayerLayer *)layer; }
        }
    }
    for (CALayer *child in layer.sublayers) Players(child, root, point, facts, hit, depth + 1, budget);
}

UIView *CellAt(UIViewController *controller, CGPoint point, bool *video) {
    for (UIView *v = [controller.view hitTest:point withEvent:nil]; v && v != controller.view; v = v.superview) {
        if (IsClass(v, "_TtC7Profile26ProfilePostDetailImageCell")) { *video = false; return v; }
        if (IsClass(v, "_TtC7Profile26ProfilePostDetailVideoCell")) { *video = true; return v; }
    }
    return nil;
}
}  // namespace

@interface KTCV2F31Saver : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, weak) UIViewController *controller;
@end

@implementation KTCV2F31Saver
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o {
    return YES;
}

- (void)alert:(NSString *)title message:(NSString *)message {
    UIViewController *c = self.controller;
    if (!c || !c.viewIfLoaded.window) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:nil]];
    [c presentViewController:a animated:YES completion:nil];
}

- (void)confirm:(BOOL)video then:(dispatch_block_t)save {
    UIViewController *c = self.controller;
    if (!c || c.presentedViewController) return;
    NSString *title = video ? @"프로필 동영상 저장" : @"프로필 이미지 저장";
    NSString *body = video ? @"현재 동영상을 사진 앱에 저장할까요?" : @"현재 이미지를 사진 앱에 저장할까요?";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:body
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"저장" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *action) { save(); }]];
    [c presentViewController:a animated:YES completion:nil];
}

- (void)image:(UIImage *)image didFinishSavingWithError:(NSError *)error contextInfo:(void *)info {
    ktcv2::Log({{"f", "F31"}, {"ev", "saved"}, {"state", "image"}, {"ok", error == nil}});
    [self alert:@"프로필 이미지 저장" message:error ? @"저장하지 못했습니다. 사진 접근 권한을 확인하세요." : @"사진 앱에 저장했습니다."];
}

- (void)video:(NSString *)path didFinishSavingWithError:(NSError *)error contextInfo:(void *)info {
    if (path.length) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    ktcv2::Log({{"f", "F31"}, {"ev", "saved"}, {"state", "video"}, {"ok", error == nil}});
    [self alert:@"프로필 동영상 저장" message:error ? @"저장하지 못했습니다. 사진 접근 권한을 확인하세요." : @"사진 앱에 저장했습니다."];
}

- (NSString *)temporaryPath:(NSString *)extension {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"KTCProfile-%@.%@", NSUUID.UUID.UUIDString, extension]];
}

- (void)saveVideoAt:(NSString *)path {
    if (UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(path)) {
        UISaveVideoAtPathToSavedPhotosAlbum(path, self, @selector(video:didFinishSavingWithError:contextInfo:), nullptr);
        return;
    }
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    [self alert:@"프로필 동영상 저장" message:@"동영상을 저장하지 못했습니다. 잠시 후 다시 시도하세요."];
}

// Export failed: an unprotected remote asset is fetched once more (HTTP 200 only).
- (void)download:(NSURL *)url {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 120;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSString *path = [self temporaryPath:@"mp4"];
    [[session downloadTaskWithURL:url completionHandler:^(NSURL *file, NSURLResponse *response, NSError *error) {
        const bool http = [response isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)response).statusCode == 200;
        const bool copied = !error && http && file &&
            [NSFileManager.defaultManager copyItemAtURL:file toURL:[NSURL fileURLWithPath:path] error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            ktcv2::Log({{"f", "F31"}, {"ev", "download"}, {"ok", copied}});
            if (copied) [self saveVideoAt:path];
            else [self alert:@"프로필 동영상 저장" message:@"현재 동영상 원본을 저장하지 못했습니다."];
        });
        [session finishTasksAndInvalidate];
    }] resume];
}

- (void)exportVideo:(AVAsset *)asset {
    AVAssetExportSession *session = asset ? [[AVAssetExportSession alloc] initWithAsset:asset
                                                                             presetName:AVAssetExportPresetHighestQuality] : nil;
    NSString *type = [session.supportedFileTypes containsObject:AVFileTypeMPEG4] ? AVFileTypeMPEG4
                   : [session.supportedFileTypes containsObject:AVFileTypeQuickTimeMovie] ? AVFileTypeQuickTimeMovie : nil;
    if (!session || !type) {
        [self alert:@"프로필 동영상 저장" message:@"이 동영상은 저장 가능한 형식으로 내보낼 수 없습니다."];
        return;
    }
    NSString *path = [self temporaryPath:[type isEqualToString:AVFileTypeMPEG4] ? @"mp4" : @"mov"];
    session.outputURL = [NSURL fileURLWithPath:path];
    session.outputFileType = type;
    session.shouldOptimizeForNetworkUse = YES;
    [session exportAsynchronouslyWithCompletionHandler:^{
        const bool done = session.status == AVAssetExportSessionStatusCompleted;
        dispatch_async(dispatch_get_main_queue(), ^{
            ktcv2::Log({{"f", "F31"}, {"ev", "session"}, {"ok", done}});
            if (done) { [self saveVideoAt:path]; return; }
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            NSURL *url = [asset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)asset).URL : nil;
            NSString *scheme = url.scheme.lowercaseString;
            if (([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) && !asset.hasProtectedContent)
                [self download:url];
            else
                [self alert:@"프로필 동영상 저장" message:@"동영상을 저장하지 못했습니다. 잠시 후 다시 시도하세요."];
        });
    }];
}

- (void)pressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIViewController *c = self.controller;
    if (!c || !installed || !ktcv2::Pref(Key())) return;
    UIView *root = c.view;
    const CGPoint point = [gesture locationInView:root];
    CALayer *media = nil;
    id image = nil;
    bool historyVideo = false;
    if (IsClass(c, "_TtC9KakaoTalk20ProfilePictureViewer")) {
        id layer = Stored(c, "playerLayer");
        if ([layer isKindOfClass:AVPlayerLayer.class]) media = layer;
        image = Stored(c, "$__lazy_storage_$_imageView");
    } else if (IsClass(c, "_TtC7Profile36ProfileHomeMediaDetailViewController")) {
        id view = Stored(c, "mediaView");
        if (!IsClass(view, "_TtC7Profile16ProfileMediaView") || ![(UIView *)view isDescendantOfView:root]) return;
        id player = Stored(view, "playerView");
        if ([player isKindOfClass:UIView.class] && [(UIView *)player isDescendantOfView:view]) media = ((UIView *)player).layer;
        image = Stored(view, "imageView");
    } else if (IsClass(c, "_TtC9KakaoTalk26ProfileImageViewController")) {
        id zoom = Stored(c, "zoomImageview");
        if (IsClass(zoom, "_TtC9KakaoTalk13ZoomImageView")) image = Stored(zoom, "zoomView");
    } else {  // profile history
        UIView *cell = CellAt(c, point, &historyVideo);
        if (!cell) return;
        if (historyVideo) media = cell.layer;  // never the poster frame
        else image = historyDirect ? Stored(cell, "imageView") : Stored(Stored(cell, "imageView"), "imageView");
    }
    ktcv2::core::PressFacts facts;
    AVPlayerLayer *hit = nil;
    unsigned budget = 128;
    Players(media, root.layer, point, facts, &hit, 0, budget);
    facts.imageAtPoint = !historyVideo && VisiblePicture(image, root).Contains(point.x, point.y);
    const auto choice = ktcv2::core::ChooseMedia(facts);
    ktcv2::Log({{"f", "F31"}, {"ev", "press"}, {"state", choice == ktcv2::core::MediaChoice::Video ? "video"
                                                      : choice == ktcv2::core::MediaChoice::Image ? "image" : "none"},
                {"count", facts.visiblePlayers}});
    if (choice == ktcv2::core::MediaChoice::Video) {
        AVAsset *asset = hit.player.currentItem.asset;
        [self confirm:YES then:^{ [self exportVideo:asset]; }];
    } else if (choice == ktcv2::core::MediaChoice::Image) {
        UIImage *picture = ((UIImageView *)image).image;
        [self confirm:NO then:^{
            UIImageWriteToSavedPhotosAlbum(picture, self, @selector(image:didFinishSavingWithError:contextInfo:), nullptr);
        }];
    }
}
@end

namespace {
void Attach(UIViewController *controller, const char *screen) {
    if (!controller.viewIfLoaded || objc_getAssociatedObject(controller, &kGestureKey)) return;
    KTCV2F31Saver *saver = [KTCV2F31Saver new];
    saver.controller = controller;
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:saver
                                                                                       action:@selector(pressed:)];
    press.minimumPressDuration = 0.65;
    press.cancelsTouchesInView = NO;
    press.delegate = saver;
    [controller.view addGestureRecognizer:press];
    objc_setAssociatedObject(controller, &kGestureKey, saver, OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // the target lives with it
    ktcv2::LogOnce(screen, {{"f", "F31"}, {"ev", "attach"}, {"entry", screen}});
}

void PictureLoad(UIViewController *self, SEL s) { if (originalPicture) originalPicture(self, s); Attach(self, "picture"); }
void ImageLoad(UIViewController *self, SEL s) { if (originalImage) originalImage(self, s); Attach(self, "image"); }
void HomeLoad(UIViewController *self, SEL s) { if (originalHome) originalHome(self, s); Attach(self, "home"); }
void HistoryAppear(UIViewController *self, SEL s, BOOL a) {
    if (originalHistory) originalHistory(self, s, a);
    Attach(self, "history");
}
}  // namespace

extern "C" ktcv2::InstallOutcome KTCV2Install_F31(void) {
    using namespace ktcv2;
    const uint16_t guards[] = {
        gen::kSite_profile_media_fields_profile_picture_viewer, gen::kSite_profile_media_fields_abstract_image_controller,
        gen::kSite_profile_media_fields_zoom_image_view, gen::kSite_profile_media_fields_post_detail_video_cell,
        gen::kSite_profile_media_fields_profile_media_view, gen::kSite_profile_media_fields_home_media_detail,
        gen::kSite_profile_media_picture_viewer_load, gen::kSite_profile_media_image_controller_load,
        gen::kSite_profile_media_home_media_load, gen::kSite_profile_media_history_appear};
    const char *why = nullptr;
    for (uint16_t site : guards)
        if (!VerifySite(site, &why)) return {false, why};
    // Optional sites: the history photo cell's picture. 26.x wraps it
    // (ProfilePostDetailImageCell.imageView: ProfilePostDetailAspectImageView, whose
    // imageView is the UIImageView); 25.11.3 has no wrapper type and the cell's imageView
    // is the UIImageView (added row post_detail_image_cell_direct). Exactly one variant
    // must verify; a half-verified one stops F31 (CheckVariant).
    const uint16_t kHistoryWrapped[] = {gen::kSite_profile_media_fields_post_detail_image_cell,
                                        gen::kSite_profile_media_fields_post_detail_aspect_image};
    const uint16_t kHistoryDirect[] = {gen::kSite_profile_media_fields_post_detail_image_cell_direct};
    const VariantState wrapped = CheckVariant(kHistoryWrapped, 2, &why);
    if (wrapped == VariantState::Bad) return {false, why};
    const VariantState direct = CheckVariant(kHistoryDirect, 1, &why);
    if (direct == VariantState::Bad) return {false, why};
    if ((wrapped == VariantState::Ready) == (direct == VariantState::Ready)) return {false, "history_image_variant"};
    historyDirect = direct == VariantState::Ready;
    InstallOutcome r = HookObjC(gen::kSite_profile_media_picture_viewer_load, reinterpret_cast<IMP>(&PictureLoad),
                                reinterpret_cast<IMP *>(&originalPicture));
    if (r.ok) r = HookObjC(gen::kSite_profile_media_image_controller_load, reinterpret_cast<IMP>(&ImageLoad),
                           reinterpret_cast<IMP *>(&originalImage));
    if (r.ok) r = HookObjC(gen::kSite_profile_media_home_media_load, reinterpret_cast<IMP>(&HomeLoad),
                           reinterpret_cast<IMP *>(&originalHome));
    if (r.ok) r = HookObjC(gen::kSite_profile_media_history_appear, reinterpret_cast<IMP>(&HistoryAppear),
                           reinterpret_cast<IMP *>(&originalHistory));
    installed = r.ok;
    Log({{"f", "F31"}, {"ev", "install"}, {"ok", r.ok}, {"reason", r.reason}});
    return r;
}
