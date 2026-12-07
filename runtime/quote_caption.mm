// Quote caption registry (KTCV2QuoteCaption.h). No feature logic here.
#import "KTCV2QuoteCaption.h"

// Diagnosis hook (C7: codes and counts only). The weak default does nothing, so the
// registry links alone (host test); the tweak's strong definition (F23, the
// provider) writes the log line.
namespace ktcv2 {
__attribute__((weak)) void QuoteCaptionQueryLog(bool, const char *, unsigned) {}
}

namespace {
ktcv2::QuoteCaptionProvider providers[4];
unsigned count = 0;  // main thread only
}  // namespace

namespace ktcv2 {
bool RegisterQuoteCaptionProvider(QuoteCaptionProvider fn) {
    if (!fn || !NSThread.isMainThread || count == sizeof providers / sizeof providers[0]) return false;
    for (unsigned i = 0; i < count; ++i)
        if (providers[i] == fn) return true;
    providers[count++] = fn;
    return true;
}

NSString *QueryQuoteCaption(int64_t room, int64_t link, int64_t source) {
    // One line per query (at most 16 per run; C7: codes and counts only): called,
    // providers present, answer found or why not.
    static unsigned logs = 0;
    auto log = [](bool ok, const char *why) {
        if (logs >= 16) return;
        ++logs;
        QuoteCaptionQueryLog(ok, why, count);
    };
    if (!NSThread.isMainThread) return nil;
    if (room <= 0 || link <= 0 || source <= 0) { log(false, "ids"); return nil; }
    for (unsigned i = 0; i < count; ++i) {
        NSString *caption = providers[i](room, link, source);
        if ([caption isKindOfClass:NSString.class] && caption.length) { log(true, "called"); return [caption copy]; }
    }
    log(false, count ? "no_answer" : "no_provider");
    return nil;
}
}  // namespace ktcv2
