// Frameworks/KTCAppGroup.dylib (SPEC EX-INS16): loaded by one weak load command that
// tools/build_ipa.py adds to each KakaoTalk app extension. Only the group lookups of
// appgroup/app_group.mm; the tweak runtime is never loaded into an extension.
#import <Foundation/Foundation.h>
#include <os/log.h>
#include "KTCAppGroup.h"

static void KTCAppGroupLogLine(const char *ev, int ok, const char *reason, unsigned count, const char *via) {
    os_log(OS_LOG_DEFAULT, "[KTCAppGroup] ev=%{public}s ok=%d reason=%{public}s count=%u via=%{public}s", ev, ok,
           reason ?: "-", count, via ?: "-");
}

__attribute__((constructor)) static void KTCAppGroupBoot(void) {
    @autoreleasepool {
        KTCAppGroupInstall(&KTCAppGroupLogLine);
    }
}
