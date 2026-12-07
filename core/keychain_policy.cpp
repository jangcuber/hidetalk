#include "keychain_policy.hpp"
#include <algorithm>
#include <cctype>

namespace ktcv2 { namespace core {

static bool Contains(const std::vector<std::string> &v, const std::string &s) {
    return std::find(v.begin(), v.end(), s) != v.end();
}

bool IsTeamPrefix(const std::string &p) {
    if (p.size() != 10) return false;
    return std::all_of(p.begin(), p.end(), [](unsigned char c) {
        return (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
    });
}

static bool ValidGroup(const std::string &g) { return !g.empty() && g.size() <= 1024; }

// An exact application-identifier "<team>.<bundle>" that is itself listed in
// keychain-access-groups. Wildcards never nominate a group.
static std::string ExplicitCandidate(const std::string &bundle, const Entitlements &e) {
    if (!e.present || bundle.empty()) return {};
    const std::string suffix = "." + bundle;
    const std::string &app = e.applicationId;
    if (app.size() <= suffix.size() || app.compare(app.size() - suffix.size(), suffix.size(), suffix) != 0)
        return {};
    if (app.find('*') != std::string::npos || !Contains(e.groups, app)) return {};
    return app;
}

GroupChoice ChooseSignedGroup(const std::string &bundle, const Entitlements &e, const Probe &probe) {
    GroupChoice out;
    const std::string candidate = ExplicitCandidate(bundle, e);
    if (!candidate.empty()) {
        ProbeResult r = probe(candidate);
        out.status = r.status;
        if (r.status == 0 && r.group == candidate) { out.group = candidate; out.explicitGroup = true; }
        return out;
    }
    ProbeResult fallback = probe(std::string());
    out.status = fallback.status;
    if (fallback.status != 0 || !ValidGroup(fallback.group)) { out.status = fallback.status ? fallback.status : -50; return out; }
    const std::string prefix = fallback.group.substr(0, fallback.group.find('.'));
    if (!IsTeamPrefix(prefix)) { out.group = fallback.group; return out; }
    const std::string preferred = prefix + "." + bundle;
    if (preferred == fallback.group) { out.group = fallback.group; return out; }
    ProbeResult p = probe(preferred);
    if (p.status == 0 && p.group == preferred) {
        out.group = preferred; out.explicitGroup = true; out.status = 0; return out;
    }
    // Only a proven missing entitlement allows the already tested default.
    // Locked/transient/cleanup errors must not switch groups.
    if (p.status == kErrSecMissingEntitlement) { out.group = fallback.group; out.status = 0; return out; }
    out.status = p.status ? p.status : -50;
    return out;
}

bool IsLiveContainerGroup(const std::string &g, const std::vector<std::string> &entitled) {
    if (!ValidGroup(g) || !Contains(entitled, g) || g.size() < 11 || g[10] != '.') return false;
    if (!IsTeamPrefix(g.substr(0, 10))) return false;
    const std::string base = "com.kdt.livecontainer.shared";
    const std::string rest = g.substr(11);
    if (rest == base) return true;
    if (rest.compare(0, base.size() + 1, base + ".") != 0) return false;
    const std::string slot = rest.substr(base.size() + 1);
    if (slot.empty() || slot.size() > 3 || slot[0] == '0') return false;
    if (!std::all_of(slot.begin(), slot.end(), [](unsigned char c) { return std::isdigit(c); })) return false;
    const int n = std::stoi(slot);
    return n >= 1 && n <= 127;
}

GroupChoice ChooseGuestGroup(const Entitlements &e, const Probe &probe) {
    GroupChoice out;
    ProbeResult r = probe(std::string());
    out.status = r.status;
    if (r.status != 0) return out;
    if (!IsLiveContainerGroup(r.group, e.groups)) { out.status = kErrSecMissingEntitlement; return out; }
    out.group = r.group;
    out.explicitGroup = true;
    return out;
}

}}  // namespace ktcv2::core
