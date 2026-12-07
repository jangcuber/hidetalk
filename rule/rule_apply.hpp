// Rule runtime entry points used by runtime/identity.mm, runtime/boot.mm and
// rule/rule_shadow.mm (KTCV2_RULE_RUNTIME=1 builds only; SPEC C2c).
#pragma once
#include <cstddef>
#import <Foundation/Foundation.h>

namespace ktcv2::rule {
int Mode();                                 // 0 off, 1 record only (default), 2 screen features on
bool TryApply(const char *identityReason);  // identity: a run-time table from the cached rule result
bool Active();                              // TryApply succeeded in this launch
bool NodeAllowed(size_t node);              // screen-only node and every site found
void NodeDecided(bool allowed);
void AfterInstall();                        // log + one notice per UUID
void SetMode(int mode);                     // settings / unsupported notice (applies from the next launch)
NSString *ModeTitle(int mode);
NSString *Summary();                        // last search for this UUID: found/total, features on/off
}  // namespace ktcv2::rule
namespace ktcv2 {
NSString *FingerprintHash(size_t index);    // rule/rule_shadow.mm
}  // namespace ktcv2::rule
