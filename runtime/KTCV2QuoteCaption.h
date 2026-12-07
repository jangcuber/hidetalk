// Quote caption registry (SPEC F23 "인용 문구 계약"). A neutral meeting point
// between a feature that knows a better quote text for a reply source (F23:
// a join/leave notice) and the quote composer that builds the outgoing quote
// (F14). Neither side includes the other. With no provider registered the
// query answers nil and the composer keeps its own text (no change).
//
// Contract: the quote composer calls QueryQuoteCaption on the main thread,
// while it builds the outgoing quote of a reply, with the source's open chat
// room ID, link ID and the source message's server log ID. A non-nil answer
// is the quote text to show and send for that reply only; it is never written
// into a stored message body or any KakaoTalk database (C9).
#pragma once
#import <Foundation/Foundation.h>
#include <cstdint>

namespace ktcv2 {
// Returns the caption for exactly this (room, link, source), or nil. Called on
// the main thread; must not block or call back into the composer.
using QuoteCaptionProvider = NSString *(*)(int64_t room, int64_t link, int64_t source);
// Main thread. At most four providers; false when full or fn is null.
bool RegisterQuoteCaptionProvider(QuoteCaptionProvider fn);
// Main thread. The first non-empty answer in registration order, or nil when
// no provider knows this source (or any ID is not positive).
NSString *QueryQuoteCaption(int64_t room, int64_t link, int64_t source);
// One diagnosis line per query (at most 16 per run): ok = an answer came back;
// why = called | ids | no_answer | no_provider; count = providers registered.
// Weak no-op in the registry; F23 defines the logging one.
void QuoteCaptionQueryLog(bool ok, const char *why, unsigned count);
}  // namespace ktcv2
