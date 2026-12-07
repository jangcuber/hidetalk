// Pure rules for the M2 privacy/media group: F32 link routing (EX-BRW1),
// F30 copy cache (EX-META1) and result check, F31 target choice (EX-PROF1).
// No app, UIKit or ObjC knowledge: strings, numbers and plain rects only.
#pragma once
#include <cctype>
#include <cmath>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace ktcv2 { namespace core {

// ---- F32 (SPEC F32, EX-BRW1) ----
inline std::string Lower(std::string s) {
    for (char &c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

// Service domains that stay in the app (the domain itself or any subdomain).
inline bool IsKakaoServiceHost(std::string host) {
    host = Lower(host);
    while (!host.empty() && host.back() == '.') host.pop_back();
    if (host.empty()) return true;  // no usable host: treat as not public
    static const char *const kDomains[] = {"kakao.com", "kakaotalk.com", "kakao.co.kr", "daum.net", "kakaoent.com",
                                           "kakaoenterprise.com", "kakaopay.com", "kakao.link", "kko.to"};
    for (const char *d : kDomains) {
        const std::string domain(d);
        if (host == domain) return true;
        if (host.size() > domain.size() && host.compare(host.size() - domain.size(), domain.size(), domain) == 0 &&
            host[host.size() - domain.size() - 1] == '.')
            return true;
    }
    return false;
}

struct LinkFacts {
    std::string scheme;  // as parsed, any case
    std::string host;    // empty when the URL has none
    bool hasUserOrPassword = false;
};

inline bool IsHttpLink(const LinkFacts &l) {
    const std::string s = Lower(l.scheme);
    return !l.host.empty() && (s == "http" || s == "https");
}

// True only for a plain public http(s) link that may leave the app.
inline bool OpensExternally(const LinkFacts &l) {
    return IsHttpLink(l) && !l.hasUserOrPassword && !IsKakaoServiceHost(l.host);
}

// KAOInAppWebViewController: what initWithUrl:auth: records for viewDidAppear:.
enum class KaoRecord { NativeSession, ExternalCandidate, Nothing };
inline KaoRecord RecordKaoInit(bool auth, bool hasHttpUrl, bool external) {
    if (auth || (hasHttpUrl && !external)) return KaoRecord::NativeSession;
    return hasHttpUrl ? KaoRecord::ExternalCandidate : KaoRecord::Nothing;
}

// viewDidAppear: an initial URL that the visible page no longer matches is a redirect.
inline bool KaoAppearOpens(bool enabled, bool handled, bool nativeSession, bool candidateExternal,
                           bool hasInitial, bool hasVisible, bool visibleEqualsInitial) {
    if (!enabled || handled || nativeSession || !candidateExternal) return false;
    return !hasInitial || !hasVisible || visibleEqualsInitial;
}

// ---- F30 (SPEC F30, EX-META1) ----
// Metadata facts of an image, as bits (logged as numbers only, C7).
enum MetaBits : unsigned {
    kMetaGPS = 1, kMetaExif = 2, kMetaIptc = 4, kMetaMakerApple = 8, kMetaCamera = 16, kMetaDate = 32, kMetaSoftware = 64,
};
// One frame as read back by ImageIO. orientation 0 = no orientation property (reads as 1).
struct FrameFacts {
    bool readable = false;
    int orientation = 0;
    unsigned mask = 0;
};

// EX-META3: a copy is certified clean only when every output frame was read, none carries
// an identifying field, and each frame keeps its own source frame's orientation. A lossless
// copy keeps the frame count; the single-frame re-encode (pass 1) has exactly one frame.
inline bool CopyVerified(const std::vector<FrameFacts> &in, const std::vector<FrameFacts> &out, bool reencoded) {
    auto norm = [](int o) { return o == 0 ? 1 : o; };
    if (in.empty() || out.empty()) return false;
    if (reencoded ? (in.size() != 1 || out.size() != 1) : out.size() != in.size()) return false;
    for (size_t i = 0; i < out.size(); ++i) {
        if (!out[i].readable || out[i].mask != 0) return false;
        if (!in[i].readable || norm(out[i].orientation) != norm(in[i].orientation)) return false;
    }
    return true;
}

// EX-META1: one sanitizing pass per key (path|size|mtime); concurrent requests of the
// same key share one pass and its result, repeated requests reuse a success. Codex
// re-check 13 (legacy KTCImageCopyCache.h:26 removes a failed entry): a failure is
// returned to the requests that shared that pass only; the next request tries again.
// Full audit D-24 (legacy KTCImageCopyCache.h:21-29): a cached copy whose file no longer
// exists (`exists` false, e.g. purged while the app runs) is made again, once, for every
// waiter of that key.
class CopyCache {
public:
    std::string Get(const std::string &key, const std::function<std::string()> &make,
                    const std::function<bool(const std::string &)> &exists = nullptr) {
        for (int round = 0;; ++round) {
            std::shared_ptr<Entry> entry;
            {
                std::lock_guard<std::mutex> g(lock_);
                auto &slot = entries_[key];
                if (!slot) slot = std::make_shared<Entry>();
                entry = slot;
            }
            std::call_once(entry->once, [&] { entry->value = make(); });
            const bool failed = entry->value.empty();
            if (!failed && (!exists || round > 0 || exists(entry->value))) return entry->value;
            {
                std::lock_guard<std::mutex> g(lock_);
                auto &slot = entries_[key];
                if (slot == entry) slot = std::make_shared<Entry>();  // the first to notice replaces it
            }
            if (failed) return entry->value;  // this pass failed; the next request retries
        }
    }
    size_t Size() {
        std::lock_guard<std::mutex> g(lock_);
        return entries_.size();
    }

private:
    struct Entry {
        std::once_flag once;
        std::string value;  // empty = sanitizing failed, use the original
    };
    std::mutex lock_;
    std::map<std::string, std::shared_ptr<Entry>> entries_;
};

// ---- F31 (SPEC F31, EX-PROF1) ----
struct Rect {
    double x = 0, y = 0, w = 0, h = 0;
    bool Empty() const { return !(w > 0) || !(h > 0); }
    bool Contains(double px, double py) const { return !Empty() && px >= x && py >= y && px < x + w && py < y + h; }
};
inline Rect Intersect(const Rect &a, const Rect &b) {
    const double x0 = std::fmax(a.x, b.x), y0 = std::fmax(a.y, b.y);
    const double x1 = std::fmin(a.x + a.w, b.x + b.w), y1 = std::fmin(a.y + a.h, b.y + b.h);
    if (x1 <= x0 || y1 <= y0) return {};
    return {x0, y0, x1 - x0, y1 - y0};
}

// UIViewContentMode raw values (public UIKit enum).
enum ContentMode : int {
    kScaleToFill = 0, kAspectFit = 1, kAspectFill = 2, kRedraw = 3, kCenter = 4, kTop = 5, kBottom = 6, kLeft = 7,
    kRight = 8, kTopLeft = 9, kTopRight = 10, kBottomLeft = 11, kBottomRight = 12,
};

// Where the picture is drawn inside `bounds` (empty when unknown).
inline Rect ImageContentRect(const Rect &bounds, double iw, double ih, int mode) {
    if (bounds.Empty() || !(iw > 0) || !(ih > 0) || !std::isfinite(iw) || !std::isfinite(ih)) return {};
    if (mode == kAspectFit) {
        const double scale = std::fmin(bounds.w / iw, bounds.h / ih);
        const double w = iw * scale, h = ih * scale;
        return {bounds.x + (bounds.w - w) / 2, bounds.y + (bounds.h - h) / 2, w, h};
    }
    if (mode == kScaleToFill || mode == kAspectFill || mode == kRedraw) return bounds;
    double x = bounds.x + (bounds.w - iw) / 2, y = bounds.y + (bounds.h - ih) / 2;
    if (mode == kLeft || mode == kTopLeft || mode == kBottomLeft) x = bounds.x;
    if (mode == kRight || mode == kTopRight || mode == kBottomRight) x = bounds.x + bounds.w - iw;
    if (mode == kTop || mode == kTopLeft || mode == kTopRight) y = bounds.y;
    if (mode == kBottom || mode == kBottomLeft || mode == kBottomRight) y = bounds.y + bounds.h - ih;
    if (mode < 0 || mode > kBottomRight) return {};
    return Intersect(bounds, {x, y, iw, ih});
}

// What a long press saves once the visible players under the press are counted.
enum class MediaChoice { Video, Image, Nothing };
struct PressFacts {
    unsigned visiblePlayers = 0;  // playing layers visible anywhere in the target area
    unsigned playersAtPoint = 0;  // of those, containing the press point
    bool walkExhausted = false;   // the layer walk hit its budget (unknown hierarchy)
    bool imageAtPoint = false;    // a visible, unhidden image contains the press point
};
inline MediaChoice ChooseMedia(const PressFacts &f) {
    // A visible video wins over its poster image; ambiguous or unknown saves nothing.
    if (f.visiblePlayers > 0 || f.walkExhausted)
        return (f.playersAtPoint == 1 && !f.walkExhausted) ? MediaChoice::Video : MediaChoice::Nothing;
    return f.imageAtPoint ? MediaChoice::Image : MediaChoice::Nothing;
}

}}  // namespace ktcv2::core
