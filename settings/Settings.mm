// Settings screens generated from the feature registry (gen::kNodes), the
// entry gestures (C5) and the C4 privacy alert. Toggle accessibility ids are
// the stored key strings so QA tools can address them.
#import "KTCV2Runtime.h"
#if KTCV2_RULE_RUNTIME
#include "../rule/rule_apply.hpp"
#endif
#import "KTCV2Hooks.h"
#import <UIKit/UIKit.h>
#include <cmath>
#include <cstring>
#include "../core/prefs.hpp"
#include "../core/shake_policy.hpp"
#include "banner/BannerImage.h"
#include "LabPage.h"

extern "C" void *KTCV2SettingsControl(const void *header);

namespace ktcv2 { static UIViewController *TopController(); static UIWindow *KeyWindow(); }
#if KTCV2_RULE_RUNTIME
// SPEC C2c: the mode choice (끔 / 기록만 / 화면 기능 켜기), from the settings row (rule table
// active) or from the unsupported-version notice (the settings screen does not open there).
static void PresentRuleSheet(UIViewController *host, UIView *anchor, void (^after)(void)) {
    if (!host) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"확인 안 된 카톡 버전에서"
        message:[NSString stringWithFormat:@"표가 없는 카카오톡 버전에서 hidetalk이 어떻게 할지 고릅니다. 다음 실행부터 적용됩니다.\n"
                 @"화면 기능 켜기: 광고·탭 숨김 같은 화면 기능만 규칙으로 찾아 켭니다(탈옥 DEB만). 읽음·메시지처럼 DB에 쓰거나 서버로 보내는 기능은 정식 지원 뒤에 켜집니다. 켠 뒤 앱이 연달아 멈추면 자동으로 기록만으로 내려갑니다.\n"
                 @"기록만(기본): 찾기만 하고 아무 것도 켜지 않습니다.\n\n%@", ktcv2::rule::Summary()]
        // no anchor (from the unsupported notice): an alert, whose 취소 is always a visible button;
        // an anchorless action sheet on iOS 26 iPhone hid 취소 and ignored outside taps (stage 12, N)
        preferredStyle:anchor ? UIAlertControllerStyleActionSheet : UIAlertControllerStyleAlert];
    for (int mode : {2, 1, 0}) {
        NSString *title = mode == ktcv2::rule::Mode() ? [ktcv2::rule::ModeTitle(mode) stringByAppendingString:@" ✓"]
                                                      : ktcv2::rule::ModeTitle(mode);
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *) {
            ktcv2::rule::SetMode(mode);
            if (after) after();
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = anchor ?: host.view;
    [host presentViewController:sheet animated:YES completion:nil];
}
#endif

@interface KTCV2PageController : UITableViewController
@property(nonatomic, copy) NSString *section;  // nil = root page
@property(nonatomic, readonly) BOOL isCreditsPage;  // the 크레딧 page (release layout)
@property(nonatomic, readonly) BOOL isOpenLinkPage;  // 실험실 > 카톡 열기 우회 (SPEC LAB1)
@end

// C12 (2026-12-03, main b5eb37a7/78537937): the root page is titled "hidetalk"
// and shows the embedded banner (settings/banner, 1170x532) above its rows.
static NSString *const kRootTitle = @"hidetalk";
static const CGFloat kBannerInsetX = 16, kBannerInsetY = 12, kBannerAspect = 532.0 / 1170.0;

@implementation KTCV2PageController {
    UIView *_banner;
    CGFloat _bannerWidth;
}
- (instancetype)initWithSection:(NSString *)section {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _section = [section copy];
        self.title = section ?: kRootTitle;
    }
    return self;
}
// Root page only. The JPEG lives in the dylib, so every host (DEB, IPA, LC) has it
// without a bundle path. A decode failure leaves the page without a banner (C3).
- (void)installBanner {
    NSData *data = [NSData dataWithBytesNoCopy:(void *)kKTCV2BannerJPEG length:kKTCV2BannerJPEGLength freeWhenDone:NO];
    const CGFloat scale = UIScreen.mainScreen.scale;
    UIImage *image = [UIImage imageWithData:data scale:scale > 0 ? scale : 3];
    if (!image) {
        ktcv2::LogOnce("settings_banner", {{"ev", "settings_banner"}, {"ok", false}, {"reason", "decode"}});
        return;
    }
    UIImageView *view = [[UIImageView alloc] initWithImage:image];
    view.contentMode = UIViewContentModeScaleAspectFill;
    view.clipsToBounds = YES;
    view.layer.cornerRadius = 12;
    view.isAccessibilityElement = YES;
    view.accessibilityLabel = @"hidetalk 배너";  // not the root title: QA finds the root by its single title label
    view.accessibilityTraits = UIAccessibilityTraitImage;
    _banner = [UIView new];
    [_banner addSubview:view];
    _bannerWidth = 0;
    [self layoutBanner];
}
- (void)layoutBanner {
    UITableView *table = self.tableView;
    const CGFloat width = table.bounds.size.width;
    if (!_banner || width <= 0 || width == _bannerWidth) return;
    _bannerWidth = width;
    const UIEdgeInsets safe = table.safeAreaInsets;
    const CGFloat imageWidth = MAX(1, width - safe.left - safe.right - 2 * kBannerInsetX);
    const CGFloat imageHeight = std::round(imageWidth * kBannerAspect);
    _banner.frame = CGRectMake(0, 0, width, imageHeight + 2 * kBannerInsetY);
    _banner.subviews.firstObject.frame = CGRectMake(safe.left + kBannerInsetX, kBannerInsetY, imageWidth, imageHeight);
    table.tableHeaderView = _banner;  // reassigned so the table takes the new height
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutBanner];
}
- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    _bannerWidth = 0;
    [self.view setNeedsLayout];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    // ios18 2026-12-01: the page and its navigation view were see-through while the
    // page slid in (the chat list showed behind it). Opaque grouped background, as the
    // legacy settings page sets.
    UIColor *background = UIColor.systemGroupedBackgroundColor;
    self.view.backgroundColor = background;
    self.tableView.backgroundColor = background;
    self.tableView.opaque = YES;
    self.navigationController.view.backgroundColor = background;
    self.navigationController.view.opaque = YES;
    if (!self.section) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"닫기"
            style:UIBarButtonItemStyleDone target:self action:@selector(close)];
        [self installBanner];
    }
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

// Group order from features/settings.json (2026-12-04);
// codegen lists only the groups this build has rows for.
static NSArray<NSString *> *Sections() {
    NSMutableArray *out = [NSMutableArray array];
    for (const char *name : ktcv2::gen::kSettingsSections) [out addObject:@(name)];
    return out;
}
static NSArray<NSNumber *> *NodesIn(NSString *section) {
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < ktcv2::gen::kNodes.size(); ++i) {
        const auto &node = ktcv2::gen::kNodes[i];
        if (!node.service && node.section && [@(node.section) isEqualToString:section]) [out addObject:@(i)];
    }
    return out;
}
// Release layout (2026-12-03): the root page shows 기능 and 정보; 정보 has
// one row that opens a separate 크레딧 page with the pre-v2 (0.9.13) structure and
// wording. Lab builds (KTCV2_LAB=1) keep the 호환성 진단 section and the 구현 row (C13).
#ifndef KTCV2_LAB
#define KTCV2_LAB 0
#endif
static NSString *const kCreditsPage = @"크레딧";
static const bool kLabLayout = KTCV2_LAB != 0;
// 실험실 (SPEC LAB1, 2026-12-05): its own root section after 기능 (and the lab build's
// 호환성 진단), before 정보, in release and lab layouts alike.
enum class RootPart { Features, Diagnostics, Lab, Info };
static RootPart RootPartAt(NSInteger index) {
    if (index == 0) return RootPart::Features;
    if (kLabLayout && index == 1) return RootPart::Diagnostics;
    return index == (kLabLayout ? 2 : 1) ? RootPart::Lab : RootPart::Info;
}
// Pre-v2 credits (main pre-v2-main-20261203 Sources/KTCSettings.mm KTCCreditsSections).
static NSArray<NSArray<NSString *> *> *CreditRows() {
    return @[
        @[@"AmpleReVanced Android 패치",
          @"KakaoTalk 기능과 동작을 참고했습니다. iOS 구현은 별도로 분석하고 작성했습니다."],
        @[@"NoMoreDeletedKaTalk (애피)",
          @"삭제·수정된 메시지 표시 방식을 참고했습니다. 애피는 원본 트윅 개발자의 아이폰 탈옥 카페 닉네임입니다."],
        @[@"KakaoTalkRollbackFriends (pookjw)",
          @"친구 탭을 이전 형태로 되돌리는 방식을 참고했습니다."],
        @[@"KakaoTalkNoFeedAD (pookjw)",
          @"친구 탭 광고·숏폼 항목 숨김 방식을 참고했습니다."],
    ];
}
- (BOOL)isCreditsPage { return [self.section isEqualToString:kCreditsPage]; }
- (BOOL)isOpenLinkPage { return [self.section isEqualToString:kOpenLinkPage]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    if (self.isOpenLinkPage) return 3;  // status + about, 켜는 방법, 알아 둘 것
    if (self.section) return 1;
    return kLabLayout ? 4 : 3;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)index {
    if (self.isOpenLinkPage) return index == 1 ? ktcv2::lab::OpenLinkSteps(nil).count : (index == 0 ? 1 : 0);
    if (self.isCreditsPage) return CreditRows().count;
    if (self.section) return NodesIn(self.section).count;
    switch (RootPartAt(index)) {
        case RootPart::Features: return Sections().count;
        case RootPart::Diagnostics: return ktcv2::gen::kNodes.size();
        case RootPart::Lab: return 1;  // 카톡 열기 우회
        case RootPart::Info:
#if KTCV2_RULE_RUNTIME
            // + 확인 안 된 카톡 버전에서 (SPEC C2c), only while a rule table runs: a known version shows nothing new
            return (kLabLayout ? 2 : 1) + (ktcv2::rule::Active() ? 1 : 0);
#endif
            return kLabLayout ? 2 : 1;  // (lab: 구현) + 크레딧
    }
    return 0;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)index {
    if (self.isOpenLinkPage) return index == 1 ? @"켜는 방법" : (index == 2 ? @"알아 둘 것" : nil);
    if (self.isCreditsPage) return @"참고한 작업";
    if (self.section) return nil;
    switch (RootPartAt(index)) {
        case RootPart::Features: return @"기능";
        case RootPart::Diagnostics: return @"호환성 진단";
        case RootPart::Lab: return kLabHeader;
        case RootPart::Info: return @"정보";
    }
    return nil;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)index {
    if (self.isOpenLinkPage) return index == 0 ? ktcv2::lab::kOpenLinkAbout : (index == 2 ? ktcv2::lab::kOpenLinkNotes : nil);
    if (!self.section) return nil;
    bool relaunch = false, adsRestore = false, tabRestore = false;
    for (NSNumber *n in NodesIn(self.section)) {
        const auto &node = ktcv2::gen::kNodes[n.unsignedIntegerValue];
        relaunch = relaunch || node.restart;
        // Full audit A-14: turning these off restores a removed tab or the More spacing
        // only after a relaunch (legacy shows the same instruction).
        adsRestore = adsRestore || !std::strcmp(node.id, "F03");
        for (const char *id : {"F08", "F09", "F10"}) tabRestore = tabRestore || !std::strcmp(node.id, id);
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (relaunch) [lines addObject:@"'다시 실행 후 적용' 설정은 바꾼 뒤 앱을 완전히 종료하고 다시 열어야 적용됩니다."];  // C6
    if (adsRestore) [lines addObject:@"주요 화면 광고 숨김을 끈 뒤 더보기 광고와 간격은 앱을 완전히 종료하고 다시 열어야 돌아옵니다."];
    if (tabRestore) [lines addObject:@"탭 숨김을 끈 뒤 숨겼던 탭은 앱을 완전히 종료하고 다시 열어야 돌아옵니다."];
    return lines.count ? [lines componentsJoinedByString:@"\n"] : nil;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (self.isOpenLinkPage) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (path.section == 0) {
            cell.textLabel.text = @"이 설치본";
            cell.detailTextLabel.text = ktcv2::lab::OpenLinkSummary(ktcv2::lab::OpenLinkStatus(ktcv2::CurrentHost()));
        } else {
            cell.textLabel.text = ktcv2::lab::OpenLinkSteps(ktcv2::lab::OpenLinkExtensionName())[path.row];
        }
    } else if (self.isCreditsPage) {
        NSArray<NSString *> *row = CreditRows()[path.row];
        cell.textLabel.text = row[0];
        cell.detailTextLabel.text = row[1];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;  // text only, no links
    } else if (self.section) {
        const size_t index = NodesIn(self.section)[path.row].unsignedIntegerValue;
        const auto &node = ktcv2::gen::kNodes[index];
        NSString *unavailable = ktcv2::UnavailableReason(index);
        cell.textLabel.text = @(node.title);
        NSString *detail = @(node.detail ?: "");
        if (node.restart) detail = detail.length ? [detail stringByAppendingString:@" · 다시 실행 후 적용"] : @"다시 실행 후 적용";  // C6
        cell.detailTextLabel.text = unavailable ?: detail;
        if (unavailable) cell.detailTextLabel.textColor = UIColor.systemRedColor;  // C13
        UISwitch *toggle = [[UISwitch alloc] init];
        // Full audit A-05 (legacy): a feature that did not install shows OFF and cannot be
        // switched; the stored choice is left as it is.
        toggle.on = unavailable ? NO : ktcv2::Pref(node.prefKey);
        toggle.enabled = unavailable == nil;
        toggle.accessibilityIdentifier = @(node.prefKey);
        toggle.accessibilityLabel = @(node.title);
        [toggle addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (RootPartAt(path.section) == RootPart::Features) {
        NSString *name = Sections()[path.row];
        NSMutableArray *titles = [NSMutableArray array];
        for (NSNumber *n in NodesIn(name)) [titles addObject:@(ktcv2::gen::kNodes[n.unsignedIntegerValue].title)];
        cell.textLabel.text = name;
        cell.detailTextLabel.text = [titles componentsJoinedByString:@" · "];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (RootPartAt(path.section) == RootPart::Lab) {
        cell.textLabel.text = kOpenLinkPage;
        cell.detailTextLabel.text = ktcv2::lab::OpenLinkSummary(ktcv2::lab::OpenLinkStatus(ktcv2::CurrentHost()));
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (RootPartAt(path.section) == RootPart::Diagnostics) {
        const auto &node = ktcv2::gen::kNodes[path.row];
        const ktcv2::NodeStatus s = ktcv2::StatusOf(path.row);
        cell.textLabel.text = @(node.service ? node.id : node.title);  // UTF-8 titles: never %s
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%s%s%s · %.1fms", ktcv2::StateName(s.state),
            s.reason ? " · " : "", s.reason ?: "", s.ms];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (kLabLayout && path.row == 0) {
        cell.textLabel.text = @"구현";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"v2 M0 · 카카오톡 %s · %s · 시작 %.1fms", ktcv2::gen::ActiveTarget().version,
            ktcv2::HostName(ktcv2::CurrentHost()), ktcv2::BootMilliseconds()];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
#if KTCV2_RULE_RUNTIME
    } else if (ktcv2::rule::Active() && path.row == [self tableView:tableView numberOfRowsInSection:path.section] - 2) {
        cell.textLabel.text = @"확인 안 된 카톡 버전에서";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", ktcv2::rule::ModeTitle(ktcv2::rule::Mode()),
                                     ktcv2::rule::Summary()];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
#endif
    } else {
        cell.textLabel.text = kCreditsPage;
        cell.detailTextLabel.text = @"참고한 프로젝트와 개발자";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (self.isOpenLinkPage) return;  // text only (SPEC LAB1: no switch, no links)
    if (self.isCreditsPage) return;  // text only, no links
#if KTCV2_RULE_RUNTIME
    if (!self.section && RootPartAt(path.section) == RootPart::Info && ktcv2::rule::Active() &&
        path.row == [self tableView:tableView numberOfRowsInSection:path.section] - 2) {
        __weak UITableView *weakTable = tableView;
        PresentRuleSheet(self, [tableView cellForRowAtIndexPath:path] ?: tableView, ^{ [weakTable reloadData]; });
        return;
    }
#endif
    if (!self.section && RootPartAt(path.section) == RootPart::Lab) {
        [self.navigationController pushViewController:[[KTCV2PageController alloc] initWithSection:kOpenLinkPage] animated:YES];
        return;
    }
    if (!self.section && RootPartAt(path.section) == RootPart::Info &&
        path.row == [self tableView:tableView numberOfRowsInSection:path.section] - 1) {
        [self.navigationController pushViewController:[[KTCV2PageController alloc] initWithSection:kCreditsPage] animated:YES];
        return;
    }
    if (self.section || path.section != 0) return;
    KTCV2PageController *page = [[KTCV2PageController alloc] initWithSection:Sections()[path.row]];
    [self.navigationController pushViewController:page animated:YES];
}
- (void)toggled:(UISwitch *)sender {
    ktcv2::SetPref(sender.accessibilityIdentifier.UTF8String, sender.on);
    ktcv2::Log({{"ev", "setting"}, {"state", sender.on}});
    ktcv2::LabWriteStatus();
    [self.tableView reloadData];  // C13: guidance updates immediately
    if (sender.on) ktcv2::PrivacySwitchChanged();  // C4: a failed privacy switch turned ON now
}
@end

@interface KTCV2PressTarget : NSObject <UIGestureRecognizerDelegate>
@end
namespace ktcv2 { namespace { void Prioritize(UIView *view, UIGestureRecognizer *ours); } }
@implementation KTCV2PressTarget
- (void)pressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan || !gesture.view.window) return;
    if ([gesture.view isKindOfClass:UIButton.class]) {
        // EX-SET1 (ios18 2026-12-01): only dismissing the native menu left the button in
        // its dimmed pressed look after the page closed (alpha ~0.6). Take the menu off
        // the button for the press, as the legacy tweak did, and put it back after 2.5s
        // behind our press again.
        UIButton *button = (UIButton *)gesture.view;
        UIMenu *menu = button.menu;
        [button.contextMenuInteraction dismissMenu];
        if (menu) {
            button.menu = nil;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (button.menu) return;
                button.menu = menu;
                // Setting the menu builds a new menu interaction whose gestures would beat
                // ours on the next press (ios18: native menu after two opens).
                ktcv2::Prioritize(button, gesture);
            });
        }
    }
    ktcv2::Log({{"ev", "settings_open"}, {"control", "header"}});
    ktcv2::PresentSettings();
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o {
    return YES;
}
@end

namespace ktcv2 {
namespace {
using LayoutFn = void (*)(id, SEL);
using MotionFn = void (*)(id, SEL, UIEventSubtype, UIEvent *);
LayoutFn originalLayout = nullptr, originalMoved = nullptr;
MotionFn originalDelegateMotion = nullptr, originalWindowMotion = nullptr;
char kPressKey;

UIControl *NamedControl(UIView *view) {
    if ([view isKindOfClass:UIControl.class] && [view.accessibilityIdentifier isEqualToString:@"com.kakao.button.setting"])
        return (UIControl *)view;
    for (UIView *child in view.subviews)
        if (UIControl *found = NamedControl(child)) return found;
    return nil;
}

// Settings-core review L-F (2026-12-04): header layout calls Attach every time. A
// recognizer already made to wait for ours is marked and skipped, so a layout only
// pays for the recognizers added since (the menu interaction rebuilt by setting a
// menu, ios18). New recognizers carry no mark and are still ordered after ours.
char kPrioritizedKey, kControlKey;

void Prioritize(UIView *view, UIGestureRecognizer *ours) {
    for (UIGestureRecognizer *g in view.gestureRecognizers) {
        if (g == ours || objc_getAssociatedObject(g, &kPrioritizedKey) == ours) continue;
        [g requireGestureRecognizerToFail:ours];
        objc_setAssociatedObject(g, &kPrioritizedKey, ours, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *child in view.subviews) Prioritize(child, ours);
}

// L-F: the header's settings button is found by Swift reflection (or a subview walk)
// once and remembered on the header (weakly), while it is still inside that header.
UIControl *HeaderControl(UIView *header) {
    UIControl *(^cached)(void) = objc_getAssociatedObject(header, &kControlKey);
    UIControl *control = cached ? cached() : nil;
    if (control && [control isDescendantOfView:header]) return control;
    control = (__bridge UIControl *)KTCV2SettingsControl((__bridge const void *)header) ?: NamedControl(header);
    if (control) {
        __weak UIControl *weakControl = control;
        objc_setAssociatedObject(header, &kControlKey, ^UIControl *{ return weakControl; }, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return control;
}

void Attach(UIView *header) {
    UIControl *control = HeaderControl(header);
    if (!control) return;
    UILongPressGestureRecognizer *existing = objc_getAssociatedObject(control, &kPressKey);
    if (existing) { Prioritize(control, existing); return; }
    static KTCV2PressTarget *target = [KTCV2PressTarget new];
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:target action:@selector(pressed:)];
    press.minimumPressDuration = 0.55;  // C5: long press = tweak, short = KakaoTalk settings
    press.cancelsTouchesInView = YES;
    press.delaysTouchesBegan = YES;
    press.delegate = target;
    press.name = @"KTCV2SettingsLongPress";
    objc_setAssociatedObject(control, &kPressKey, press, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [control addGestureRecognizer:press];
    Prioritize(control, press);
    LogOnce("settings_attach", {{"ev", "settings_entry"}, {"ok", true}});
}

void HeaderLayout(id self, SEL sel) { if (originalLayout) originalLayout(self, sel); Attach(self); }
void HeaderMoved(id self, SEL sel) { if (originalMoved) originalMoved(self, sel); Attach(self); }

// Extend inherited UIKit callbacks only; never replace an app-owned implementation.
bool ExtendHeader(const char *className) {
    Class cls = objc_lookUpClass(className);
    SEL layout = @selector(layoutSubviews), moved = @selector(didMoveToWindow);
    Method baseLayout = class_getInstanceMethod(UIView.class, layout);
    Method baseMoved = class_getInstanceMethod(UIView.class, moved);
    if (!cls || ![cls isSubclassOfClass:UIView.class] ||
        method_getImplementation(class_getInstanceMethod(cls, layout)) != method_getImplementation(baseLayout) ||
        method_getImplementation(class_getInstanceMethod(cls, moved)) != method_getImplementation(baseMoved))
        return false;
    originalLayout = reinterpret_cast<LayoutFn>(method_getImplementation(baseLayout));
    originalMoved = reinterpret_cast<LayoutFn>(method_getImplementation(baseMoved));
    return class_addMethod(cls, layout, reinterpret_cast<IMP>(&HeaderLayout), method_getTypeEncoding(baseLayout)) &&
           class_addMethod(cls, moved, reinterpret_cast<IMP>(&HeaderMoved), method_getTypeEncoding(baseMoved));
}

// F01 gates the shake; without an installed F01 node (EX-SET3) the shake stays.
bool ShakeOpens(UIEventSubtype motion) {
    const int f01 = NodeIndex("F01");
    const bool installed = f01 >= 0 && StatusOf(f01).state == NodeState::Installed;
    return core::ShakeOpensSettings(motion == UIEventSubtypeMotionShake,
                                    f01 >= 0 && Pref(gen::kNodes[f01].prefKey), installed);
}

// C5 shake entry (review H6, then EX-SET4, 2026-12-01): an override of the inherited
// motionEnded:withEvent: on app-owned responder classes only (UIKit classes are never
// changed, C10). EX-SET4: on the ios18 real phone a shake travelled the controller
// chain up to the window but never reached TalkAppDelegate, so the app's own main
// window class (TalkMainWindow) is the entry and the delegate stays as a fallback.
// One shake can pass both; PresentSettings opens nothing while the settings page is
// already on top. (UIKit reuses one motion event with the same timestamp for later
// shakes, ios18 2026-12-01, so the timestamp is no dedupe key.)
// Settings-core review L-C (2026-12-04, reproduced on S 26.10.2): while a text field or
// view is being edited, iOS answers the same shake with its own "undo typing" alert,
// and the settings page opened on top of that alert. With shake to edit on and a text
// input as first responder, the shake belongs to the undo alert: settings stay closed
// (the header long press still opens them).
bool TextInputFocused(UIView *view) {
    if (view.isFirstResponder && [view conformsToProtocol:@protocol(UITextInput)]) return true;
    for (UIView *child in view.subviews)
        if (TextInputFocused(child)) return true;
    return false;
}

bool ShakeIsTextUndo(BOOL shakeToEdit, UIView *window) {
    return shakeToEdit && window && TextInputFocused(window);
}

// Post-0.9.15 review (Medium, 2026-12-04): the undo alert is already up when our motionEnded
// runs (the original runs first; on S the settings page opened over it), and the text field
// may have given up first responder by then, so the check above alone can miss. An alert
// controller that is not ours on top means the shake was answered already: stay closed.
bool ForeignAlertOnTop(UIViewController *top) { return [top isKindOfClass:UIAlertController.class]; }

void ShakeArrived(const char *control, UIEventSubtype motion, UIEvent *event) {
    const char *why = nullptr;
    if (motion != UIEventSubtypeMotionShake) why = "not_shake";
    else if (!NSThread.isMainThread) why = "not_main";
    else if (!ShakeOpens(motion)) why = "switch_on";
    else if (ShakeIsTextUndo(UIApplication.sharedApplication.applicationSupportsShakeToEdit &&
                                 UIAccessibilityIsShakeToUndoEnabled(),
                             KeyWindow()))
        why = "text_input";
    else if (ForeignAlertOnTop(TopController()))
        why = "alert";
    if (why) {
        if (strcmp(why, "not_shake") != 0) Log({{"ev", "shake"}, {"control", control}, {"ok", false}, {"reason", why}});
        return;
    }
    Log({{"ev", "settings_open"}, {"control", control}});
    PresentSettings();
}

void DelegateMotion(id self, SEL sel, UIEventSubtype motion, UIEvent *event) {
    originalDelegateMotion(self, sel, motion, event);
    ShakeArrived("shake_delegate", motion, event);
}

void WindowMotion(id self, SEL sel, UIEventSubtype motion, UIEvent *event) {
    originalWindowMotion(self, sel, motion, event);
    ShakeArrived("shake_window", motion, event);
}
}  // namespace

static UIWindow *KeyWindow() {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive)
            continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (w.isKeyWindow) return w;
    }
    return nil;
}

static UIViewController *KeyRootController() { return KeyWindow().rootViewController; }

static UIViewController *TopOf(UIViewController *top) {
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
    return top;
}

static UIViewController *TopController() { return TopOf(KeyRootController()); }

// Settings-core review L-B (2026-12-04): the settings page counts as open anywhere in
// the presented chain, not only on top. An alert over it (the credits page's "cannot
// open mail", a C4 alert) left the top controller a UIAlertController, and a shake
// opened a second settings page over the alert. Controllers being dismissed end the
// chain, as in TopOf.
static bool SettingsInChain(UIViewController *vc) {
    for (; vc && !vc.isBeingDismissed; vc = vc.presentedViewController) {
        UIViewController *root = [vc isKindOfClass:UINavigationController.class]
            ? ((UINavigationController *)vc).viewControllers.firstObject : vc;
        if ([root isKindOfClass:KTCV2PageController.class]) return true;
    }
    return false;
}

void PresentSettings() {
    UIViewController *root = KeyRootController();
    UIViewController *top = TopOf(root);
    if (!top) return;
    if (SettingsInChain(root)) {
        Log({{"ev", "settings_open"}, {"ok", false}, {"reason", "already_open"}});
        return;
    }
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:[[KTCV2PageController alloc] initWithSection:nil]];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    nav.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    [top presentViewController:nav animated:YES completion:nil];
}

// C4 (review M10, 2026-12-01): every privacy switch that is ON while its feature is
// not installed, including C4 features this build has no node for (their stored key
// from keys.json). Evaluated whenever it may be shown, not once at boot.
static NSArray<NSString *> *FailedPrivacy() {
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    for (size_t i = 0; i < gen::kNodes.size(); ++i) {
        const Node &node = gen::kNodes[i];
        const bool installed = StatusOf(i).state == NodeState::Installed;
        if (node.prefKey && core::NeedsPrivacyAlert(node.privacy, Pref(node.prefKey), installed))
            [failed addObject:@(node.title)];
    }
    for (const core::PrivacyFeature &feature : core::kC4PrivacyFeatures) {
        if (NodeIndex(feature.id) >= 0) continue;  // handled above
        for (const Key &key : gen::kKeys)
            if (!std::strcmp(key.feature, feature.id) && core::NeedsPrivacyAlert(true, Pref(key.key), false)) {
                [failed addObject:@(feature.title)];
                break;
            }
    }
    return failed;
}

// Shows the alert for a set of failed switches once; when no foreground window is
// ready yet it keeps the warning pending and tries again shortly (C4).
// Full audit X1-03: every list shown this session is remembered (not only the last one),
// so a list seen before never repeats (C4: each identical list once; legacy shows one).
static NSMutableSet<NSString *> *ShownPrivacyLists() {
    static NSMutableSet<NSString *> *shown = [NSMutableSet set];
    return shown;
}
// Final review A1-L3: while the C2b notice for an unsupported app is waiting to be shown,
// the C4 warning waits too; the notice carries the failed privacy list (one alert).
static bool unsupportedNoticePending = false;
// Final review 12/04 (Low): one notice chain at a time. inFlight covers the retry chain and
// the presentation; shown means acknowledged with 확인 (or nothing to show) and ends it.
// A retry chain that found no window tries again on the next activation; an alert UIKit
// refused or that left the window untapped is re-shown by the watch (partial recheck 12/04).
static bool unsupportedNoticeInFlight = false, unsupportedNoticeShown = false;

static void PresentPrivacyAlert(unsigned attempt) {
    if (unsupportedNoticePending) return;
    NSArray<NSString *> *failed = FailedPrivacy();
    NSString *list = [failed componentsJoinedByString:@", "];
    if (!failed.count || [ShownPrivacyLists() containsObject:list]) return;
    UIViewController *top = TopController();
    if (!top || !top.view.window || top.isBeingDismissed) {
        if (attempt < 10)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                PresentPrivacyAlert(attempt + 1);
            });
        return;
    }
    [ShownPrivacyLists() addObject:list];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"개인정보 기능이 적용되지 않음"
        message:[NSString stringWithFormat:@"켜져 있지만 이 설치본에서 적용하지 못했습니다: %@", list]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
    Log({{"ev", "privacy_alert"}, {"count", static_cast<unsigned>(failed.count)}});
}

void SchedulePrivacyAlert() {
    // Every activation re-evaluates (a switch turned ON later, a window not ready before).
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) { PresentPrivacyAlert(0); }];
}

void PrivacySwitchChanged() { PresentPrivacyAlert(0); }

// SPEC C2b (2026-12-03, multi-version DEB): when this build has no table for the
// running KakaoTalk version or build, nothing is hooked; say so once per app version
// (stored under KTCV2UnsupportedNotice, not a feature switch) so the user knows to update.
// Only UIKit presentation, no app code is touched.
// Partial recheck 2026-12-04: on a fresh install's first launch the alert was presented
// (completion ran, the build was stored) but never seen: the app's first-run screens and
// the iOS notification prompt replaced the screen it was presented on. The build is now
// stored only when the user taps 확인. Until then the alert is watched: if it leaves the
// window without that tap it is shown again (a few times this launch, then again on a
// later activation).
static bool unsupportedNoticeShowing = false;  // presented, not yet acknowledged
static unsigned unsupportedNoticeShows = 0;    // presentations this launch
constexpr unsigned kNoticeMaxShows = 6;

static NSString *NoticeBuild() {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *build = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (![version isKindOfClass:NSString.class] || ![build isKindOfClass:NSString.class]) return nil;
    return [version stringByAppendingFormat:@" (%@)", build];
}

static bool NoticeAcknowledged(NSString *seen) {
    return [[NSUserDefaults.standardUserDefaults stringForKey:@"KTCV2UnsupportedNotice"] isEqualToString:seen];
}

static void PresentUnsupportedNotice(const char *reason, unsigned attempt);

// Every 2 s while the alert is up and not acknowledged: still in a window, keep watching;
// gone without 확인 (its presenter was replaced), show it again.
static void WatchUnsupportedNotice(__weak UIAlertController *weakAlert, const char *reason, NSString *seen) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (NoticeAcknowledged(seen) || !unsupportedNoticeShowing) return;
        UIAlertController *alert = weakAlert;
        // Still being dismissed (the 확인 handler runs after the animation): keep watching.
        if (alert && (alert.isBeingDismissed || alert.viewIfLoaded.window)) {
            WatchUnsupportedNotice(alert, reason, seen);
            return;
        }
        unsupportedNoticeShowing = false;
        Log({{"ev", "unsupported_notice"}, {"ok", false}, {"reason", "gone"}, {"count", unsupportedNoticeShows}});
        if (unsupportedNoticeShows >= kNoticeMaxShows) unsupportedNoticeInFlight = false;  // a later activation tries again
        if (unsupportedNoticeShows < kNoticeMaxShows) PresentUnsupportedNotice(reason, 0);
    });
}

static void PresentUnsupportedNotice(const char *reason, unsigned attempt) {
    NSString *seen = NoticeBuild();
    if (!seen || NoticeAcknowledged(seen)) {
        unsupportedNoticePending = unsupportedNoticeInFlight = false;
        unsupportedNoticeShown = true;
        return;
    }
    if (unsupportedNoticeShowing) return;  // already on screen (or being watched)
    UIViewController *top = TopController();
    if (!top || !top.view.window || top.isBeingDismissed) {
        constexpr unsigned kNoticeRetries = 10;  // same wait as the C4 alert
        if (attempt < kNoticeRetries)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                PresentUnsupportedNotice(reason, attempt + 1);
            });
        else
            unsupportedNoticePending = unsupportedNoticeInFlight = false;  // next activation retries; C4 may show meanwhile
        return;
    }
    // Final review A1-L1: the same version and build with another main binary is refused too.
    // Doc review 12/04: one text per reason. A 26.10.x with another build used to get the
    // version text, which listed the user's own version as supported. IPA/LiveContainer
    // users are told to reinstall our IPA, not to update KakaoTalk (that drops the tweak).
    // Unknown (dladdr failed) is treated like DEB, as BundleMatches does.
    const ktcv2::Host host = ktcv2::CurrentHost();
    const bool standalone = host == ktcv2::Host::Ipa || host == ktcv2::Host::LiveContainer;
    NSString *const ipaAdvice = @"최신 hidetalk IPA를 지금 카카오톡 위에 덮어 설치해 주세요. 지우고 설치하면 대화가 사라질 수 있습니다.";
    NSString *body;
    if (!std::strcmp(reason, "main_image"))
        body = [NSString stringWithFormat:@"이 카카오톡은 버전과 빌드는 맞지만 실행 파일이 확인된 빌드와 달라 hidetalk을 껐습니다. 다른 트윅이 들어 있거나 수정된 카카오톡일 때 생깁니다.\n지금 카카오톡: %@\n%@",
            seen, standalone ? ipaAdvice
                             : @"앱스토어에서 받은 원본 카카오톡에서만 켜집니다. 원본으로 바꾸려고 앱을 지우면 대화가 사라질 수 있으니 먼저 백업하세요."];
    else if (!std::strcmp(reason, "build"))
        body = [NSString stringWithFormat:@"이 카카오톡은 아직 확인하지 않은 빌드라 hidetalk이 꺼져 있습니다. 버전이 같아도 빌드 번호가 다르면 꺼집니다.\n지금 카카오톡: %@ · 지원: %s\n%@",
            seen, gen::kSupportedVersions, standalone ? ipaAdvice : @"트윅 업데이트를 기다려 주세요."];
    else
        // Final review 12/04 (Medium): a newer KakaoTalk than the tables needs a tweak update,
        // not a KakaoTalk update.
        body = [NSString stringWithFormat:@"이 카카오톡은 아직 지원하지 않는 버전이라 hidetalk이 꺼져 있습니다.\n지금 카카오톡: %@ · 지원: %s\n%@",
            seen, gen::kSupportedVersions,
            standalone ? ipaAdvice
                       : @"카카오톡이 지원 버전보다 낮으면 카카오톡을 업데이트하고, 높으면 트윅 업데이트를 기다려 주세요."];
    body = [body stringByAppendingString:@"\n카카오톡은 그대로 쓸 수 있지만 트윅 기능은 꺼지고 트윅 설정 화면도 열리지 않습니다."];
    NSArray<NSString *> *failed = FailedPrivacy();  // C4 rides along (A1-L3)
    if (failed.count) {
        body = [body stringByAppendingFormat:@"\n켜 둔 개인정보 기능도 지금은 적용되지 않습니다: %@", [failed componentsJoinedByString:@", "]];
        [ShownPrivacyLists() addObject:[failed componentsJoinedByString:@", "]];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"hidetalk" message:body
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:^(UIAlertAction *) {
        // Seen for certain: the user tapped it. Only now is this build remembered.
        [NSUserDefaults.standardUserDefaults setObject:seen forKey:@"KTCV2UnsupportedNotice"];
        unsupportedNoticeShowing = unsupportedNoticeInFlight = false;
        unsupportedNoticeShown = true;
        Log({{"ev", "unsupported_notice"}, {"ok", true}, {"reason", "ack"}});
    }]];
#if KTCV2_RULE_RUNTIME
    // SPEC C2c: the settings screen does not open on an unknown version, so the notice opens
    // the mode choice itself (DEB only). Nothing changes unless the user picks a mode there.
    if (!standalone && std::strcmp(reason, "main_image")) {
        alert.message = [alert.message stringByAppendingString:@"\n\n'확인 안 된 버전 설정'에서 광고·탭 숨김 같은 화면 기능만 규칙으로 켤 수 있습니다(기본은 기록만)."];
        [alert addAction:[UIAlertAction actionWithTitle:@"확인 안 된 버전 설정" style:UIAlertActionStyleDefault handler:^(UIAlertAction *) {
            [NSUserDefaults.standardUserDefaults setObject:seen forKey:@"KTCV2UnsupportedNotice"];
            unsupportedNoticeShowing = unsupportedNoticeInFlight = false;
            unsupportedNoticeShown = true;
            Log({{"ev", "unsupported_notice"}, {"ok", true}, {"reason", "rule_menu"}});
            dispatch_async(dispatch_get_main_queue(), ^{ PresentRuleSheet(TopController(), nil, nil); });
        }]];
    }
#endif
    unsupportedNoticePending = false;
    unsupportedNoticeShowing = true;
    ++unsupportedNoticeShows;
    __weak UIAlertController *weakAlert = alert;
    [top presentViewController:alert animated:YES completion:^{
        UIAlertController *shown = weakAlert;
        Log({{"ev", "unsupported_notice_presented"}, {"window", shown.viewIfLoaded.window != nil}, {"count", unsupportedNoticeShows}});
    }];
    // 12/04 merge: the presentation is not trusted (Codex multiversion M1, final review 12/04);
    // the watch below re-shows an alert UIKit refused or that left the window untapped.
    WatchUnsupportedNotice(alert, reason, seen);
}

void ScheduleUnsupportedNotice(const char *reason) {
    static const char *kinds[] = {"version", "build", "main_image"};
    const char *kind = nullptr;
    for (const char *k : kinds)
        if (reason && !std::strcmp(reason, k)) kind = k;
    if (!kind) return;
    Log({{"ev", "unsupported"}, {"reason", kind}});
    unsupportedNoticePending = true;
    // Every activation until the user taps 확인 (PresentUnsupportedNotice returns at once
    // when it was acknowledged or is on screen now).
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) {
            if (unsupportedNoticeShown || unsupportedNoticeInFlight || unsupportedNoticeShowing) return;
            unsupportedNoticeInFlight = true;
            PresentUnsupportedNotice(kind, 0);
        }];
}

}  // namespace ktcv2

// svc.settings_shake: the shake entry (C5) on the verified app-owned main window class
// (EX-SET4) and app delegate class only.
// Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):
// ktcv2-hooks: settings_shake_main_window_init/motionEnded:withEvent:
// ktcv2-hooks: settings_shake_app_delegate_launch/motionEnded:withEvent:
static ktcv2::InstallOutcome ShakeOn(uint16_t anchor, Class expectedSuper, IMP replacement, ktcv2::MotionFn *original) {
    using namespace ktcv2;
    const char *why = nullptr;
    if (!VerifySite(anchor, &why)) return {false, why};  // C2: the exact app class
    Class cls = objc_lookUpClass(gen::kSites[anchor].cls);
    if (class_getSuperclass(cls) != expectedSuper) return {false, "class_shape"};
    return HookObjCInherited(anchor, "motionEnded:withEvent:", "v32@0:8q16@24", replacement,
                             reinterpret_cast<IMP *>(original));
}

extern "C" ktcv2::InstallOutcome KTCV2Install_SettingsShake(void) {
    using namespace ktcv2;
    const uint16_t window = gen::kSite_settings_shake_main_window_init;
    const uint16_t delegate = gen::kSite_settings_shake_app_delegate_launch;
    // An app-owned UIWindow subclass, and a responder outside views, controllers and the application.
    const InstallOutcome w = ShakeOn(window, UIWindow.class, reinterpret_cast<IMP>(&WindowMotion), &originalWindowMotion);
    const InstallOutcome d = ShakeOn(delegate, UIResponder.class, reinterpret_cast<IMP>(&DelegateMotion),
                                     &originalDelegateMotion);
    // Codex round 4 D15/R19: each failed entry logs its own reason code, and a partial
    // install says which entry is missing (on ios18 shakes reach the window only, so a
    // delegate-only install is not a working entry there; EX-SET4).
    if (!w.ok) Log({{"ev", "settings_shake"}, {"entry", "window"}, {"ok", false}, {"reason", w.reason ?: "-"}});
    if (!d.ok) Log({{"ev", "settings_shake"}, {"entry", "delegate"}, {"ok", false}, {"reason", d.reason ?: "-"}});
    Log({{"ev", "settings_shake"}, {"window", w.ok}, {"main", d.ok}, {"state", (w.ok ? 1 : 0) | (d.ok ? 2 : 0)}});
    if (w.ok && d.ok) return {true, nullptr};
    if (w.ok) return {true, "partial_no_delegate"};
    if (d.ok) return {true, "partial_no_window"};
    return {false, w.reason ?: d.reason};
}

// svc.settings_entry: header long press when the exact header actions verify (C5).
extern "C" ktcv2::InstallOutcome KTCV2Install_SettingsEntry(void) {
    using namespace ktcv2;
    const char *why = nullptr;
    const bool main = VerifySite(gen::kSite_settings_header_main_setting_action, &why) &&
                      ExtendHeader("_TtC11TalkAppBase14MainHeaderView");
    const bool shopper = VerifySite(gen::kSite_settings_header_shopper_init, nullptr) &&
                         ExtendHeader("_TtC9KakaoTalk17ShopperHeaderView");
    const bool friends = VerifySite(gen::kSite_settings_header_friends_show_settings, nullptr) &&
                         ExtendHeader("_TtC23FriendsFeedPresentation20FriendsTabHeaderView");
    Log({{"ev", "settings_headers"}, {"main", main}, {"shopper", shopper}, {"friends", friends}});
    return (main || friends) ? InstallOutcome{true, nullptr} : InstallOutcome{false, why ?: "headers"};
}
