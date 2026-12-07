// 실험실 (SPEC LAB1, 2026-12-05): text and
// status of the 카톡 열기 우회 page. Included only by Settings.mm (one translation unit).
//
// No switch here, by decision: the work is done by a Safari web extension
// (PlugIns/OpenLink.appex, v2/openlink) whose only real on/off is iOS Settings > Apps >
// Safari > Extensions. Its content script cannot read this app's preferences: that needs a
// shared App Group, which re-signed installs (free Apple IDs, Sideloadly, ad-hoc) cannot be
// relied on to carry, and a switch that may silently do nothing would mislead. So the page
// only explains what it does, how to turn it on, and whether this install carries it.
#pragma once
#import <Foundation/Foundation.h>

static NSString *const kLabHeader = @"실험실";
static NSString *const kOpenLinkPage = @"카톡 열기 우회";

namespace ktcv2::lab {

enum class OpenLinkState { Deb, LiveContainer, Bundled, Missing };

// Display name of the extension this install carries (nil if none): the coexist package
// names it "카톡 열기 우회 (카카오톡2)", the name the user looks for in Safari's list.
static NSString *OpenLinkExtensionName() {
    NSString *plugins = NSBundle.mainBundle.builtInPlugInsPath;
    if (!plugins.length) return nil;
    NSBundle *ext = [NSBundle bundleWithPath:[plugins stringByAppendingPathComponent:@"OpenLink.appex"]];
    id name = [ext objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    return [name isKindOfClass:NSString.class] && [name length] ? name : nil;
}

static OpenLinkState OpenLinkStatus(ktcv2::Host host) {
    if (host == ktcv2::Host::Deb) return OpenLinkState::Deb;
    if (host == ktcv2::Host::LiveContainer) return OpenLinkState::LiveContainer;
    return OpenLinkExtensionName() ? OpenLinkState::Bundled : OpenLinkState::Missing;
}

// One line under the root row and on the page's status row.
static NSString *OpenLinkSummary(OpenLinkState state) {
    switch (state) {
        case OpenLinkState::Deb: return @"탈옥(DEB) 설치에는 필요 없음";
        case OpenLinkState::LiveContainer: return @"LiveContainer에서는 쓸 수 없음";
        case OpenLinkState::Bundled: return @"iPhone 설정의 Safari 확장에서 켜기";
        case OpenLinkState::Missing: return @"이 설치본에 확장이 없음(서명 때 빠짐)";
    }
    return @"";
}

static NSString *const kOpenLinkAbout =
    @"다른 앱의 '카카오톡으로 로그인'·'카카오톡으로 열기'가 카카오톡 대신 다운로드 페이지(\"카카오톡이 실행되지 않나요?\")로 "
    @"갈 때, 그 페이지에서 카카오톡을 바로 엽니다. 재서명한 카카오톡은 그 링크를 받지 못해서 생기는 일입니다. "
    @"Safari 확장이라 이 앱 안에는 스위치가 없고, 켜고 끄는 것은 iPhone 설정에서 합니다.";

static NSArray<NSString *> *OpenLinkSteps(NSString *name) {
    NSString *shown = name ?: kOpenLinkPage;
    return @[
        [NSString stringWithFormat:@"1. iPhone 설정 > 앱 > Safari > 확장 프로그램에서 '%@' 확장을 켭니다.", shown],
        @"2. 그 확장의 talk-apps.kakao.com 권한을 '허용'으로 둡니다.",
        @"3. Safari가 기본 브라우저여야 합니다(iOS 18.2 이상은 설정 > 앱 > 기본 앱 > 브라우저 앱).",
        @"4. 카카오톡과 카카오톡2를 모두 설치했다면 둘 중 로그인할 앱의 확장 하나만 켭니다.",
        @"5. 다른 앱에서 카카오톡 로그인을 누르면 Safari가 열리고 카카오톡을 열지 묻습니다. '열기'를 한 번 더 누릅니다.",
    ];
}

static NSString *const kOpenLinkNotes =
    @"IPA 설치 전용입니다. 탈옥(DEB) 설치는 원래 서명이라 필요 없고, LiveContainer에서는 확장이 iOS에 등록되지 않아 쓸 수 없습니다. "
    @"무료 Apple ID로 서명하면 이 확장이 App ID를 하나 더 씁니다. "
    @"카카오톡이 열리지 않거나 이상하면 같은 설정에서 확장을 끄면 원래대로 돌아갑니다.";

}  // namespace ktcv2::lab
