# 카톡 열기 우회 확장 (OpenLink.appex)

SPEC LAB1. `tools/build_ipa.py`가 이 폴더로 Safari 웹 확장을 만들어 KakaoTalk.ipa·KakaoTalk2.ipa의 `PlugIns/OpenLink.appex`에 넣는다. DEB에는 넣지 않는다.

- `Handler.m`: 확장 주 클래스. 네이티브 메시지를 쓰지 않으므로 요청을 바로 끝낸다. 빌더가 `xcrun --sdk iphoneos clang`으로 arm64 실행 파일을 만든다.
- `content.js`: `talk-apps.kakao.com/scheme/*`에서 뒤쪽 custom URL을 꺼내 연다. 공존판은 빌더가 `SUFFIX`를 `"2"`로 바꾼다.
- `Info.plist`·`manifest.json`은 판마다 빌더가 만든다(번들 ID `<앱 ID>.OpenLink`, 앱 버전과 같은 버전). 아이콘은 입력 IPA의 `AppIcon60x60@2x.png`를 쓴다(저장소에 로고를 두지 않음).
- 2026-11-29 시험 기기에서 시험했다.
