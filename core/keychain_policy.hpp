// Pure keychain access-group choice for re-signed IPA and LiveContainer (EX-INS2).
// The probe (a real SecItemAdd/CopyMatching/Delete of our own random item) is
// injected, so the decision can be tested on the host with fakes.
#pragma once
#include <functional>
#include <string>
#include <vector>

namespace ktcv2 { namespace core {

struct ProbeResult {
    int status;          // OSStatus of the probe (0 success)
    std::string group;   // group the OS assigned/confirmed, empty on failure
};

constexpr int kErrSecMissingEntitlement = -34018;

struct Entitlements {
    bool present = false;            // entitlement API answered
    std::string applicationId;       // application-identifier
    std::vector<std::string> groups; // keychain-access-groups
};

struct GroupChoice {
    std::string group;  // empty => refuse (features stay off)
    bool explicitGroup = false;
    int status = 0;
};

using Probe = std::function<ProbeResult(const std::string &explicitGroup /* empty = default */)>;

// Signed IPA path: an explicit app group from the real entitlements, else the
// OS default group, preferring "<prefix>.<bundle>" when it is entitled.
GroupChoice ChooseSignedGroup(const std::string &bundle, const Entitlements &e, const Probe &probe);

// LiveContainer guest: only the OS default group, and only when it has
// LiveContainer's shared-group shape and is in the host's entitlements.
GroupChoice ChooseGuestGroup(const Entitlements &e, const Probe &probe);

bool IsLiveContainerGroup(const std::string &group, const std::vector<std::string> &entitled);
bool IsTeamPrefix(const std::string &prefix);

}}  // namespace ktcv2::core
