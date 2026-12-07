#import "KTCV2Runtime.h"
#include <cstdlib>
#include <dlfcn.h>

namespace ktcv2 {

bool IsLiveContainerGuest() {
    // LiveContainer sets LC_HOME_PATH for its guest; the signed app never does.
    const char *home = std::getenv("LC_HOME_PATH");
    return home != nullptr && *home != '\0';
}

static Host Detect() {
    if (IsLiveContainerGuest()) return Host::LiveContainer;
    Dl_info info{};
    if (!dladdr(reinterpret_cast<const void *>(&Detect), &info) || !info.dli_fname) return Host::Unknown;
    NSString *own = [NSString stringWithUTF8String:info.dli_fname].stringByResolvingSymlinksInPath;
    NSString *bundle = NSBundle.mainBundle.bundlePath.stringByResolvingSymlinksInPath;
    if (bundle.length && [own hasPrefix:[bundle stringByAppendingString:@"/"]]) return Host::Ipa;
    return Host::Deb;  // injected from outside the app bundle (ElleKit loader)
}

Host CurrentHost() {
    static Host host = Detect();
    return host;
}

uint8_t CurrentHostMask() {
    switch (CurrentHost()) {
        case Host::Deb: return kHostDeb;
        case Host::Ipa: return kHostIpa;
        case Host::LiveContainer: return kHostLiveContainer;
        default: return 0;
    }
}

const char *HostName(Host host) {
    switch (host) {
        case Host::Deb: return "deb";
        case Host::Ipa: return "ipa";
        case Host::LiveContainer: return "lc";
        default: return "unknown";
    }
}

}  // namespace ktcv2
