// svc.snapshot API for features (SPEC C10 exception). A feature registers the
// identifiers it positively knows, behind its own app guard sites. Nothing else
// is filtered (C3).
#pragma once
#import "KTCV2Runtime.h"
#include "../../core/snapshot_filter.hpp"

namespace ktcv2 { namespace snapshot {

// Verifies every guard site (C2), then adds the rules under `feature` (its node
// id; its stored switch is read on every snapshot call). The first successful
// registration turns the UIKit hooks on. `owner` in the given rules is ignored.
InstallOutcome Register(const char *feature, const core::SnapshotRule *rules, size_t count,
                        const uint16_t *guards, size_t guardCount);
// Identifiers removed for `feature` since launch.
unsigned RemovedCount(const char *feature);

template <size_t R, size_t G>
InstallOutcome Register(const char *feature, const core::SnapshotRule (&rules)[R], const uint16_t (&guards)[G]) {
    return Register(feature, rules, R, guards, G);
}

}}  // namespace ktcv2::snapshot
