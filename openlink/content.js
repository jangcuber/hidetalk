// 카톡 열기 우회 (SPEC LAB1). Safari web extension content script, runs only on
// https://talk-apps.kakao.com/scheme/* (manifest match), top frame, at document_start.
// KakaoSDK opens KakaoTalk with that universal link; a re-signed KakaoTalk cannot claim
// it, so Safari shows Kakao's download page. This opens the custom URL the link carries.
(function () {
  var SUFFIX = "";  // build_ipa.py writes "2" for the coexist package (its schemes end in 2)
  var marker = "/scheme/";
  if (location.protocol !== "https:" || location.hostname !== "talk-apps.kakao.com") return;
  var path = location.pathname;
  if (path.indexOf(marker) !== 0) return;
  var raw = path.slice(marker.length);
  var target;
  try { target = decodeURIComponent(raw); } catch (e) { return; }
  // Only the two KakaoTalk schemes KakaoSDK sends through this link (AuthController:
  // kakaokompassauth, CertApi: kakaotalk). Not kakao<appkey> (the calling app's own scheme).
  var m = /^(kakaokompassauth|kakaotalk):/i.exec(target);
  if (!m) return;
  if (SUFFIX) target = m[1] + SUFFIX + target.slice(m[1].length);
  location.replace(target);
})();
