// Tweak-owned storage. M0: switches in NSUserDefaults(standard) under the
// exact legacy key strings (C1). Never touches KakaoTalk's own databases (C9).
#import "KTCV2Runtime.h"
#include "../core/prefs.hpp"
#include <cstring>

namespace ktcv2 {

namespace {
// Full audit A-04/C-04/D-04/E-23: legacy (KTCConfig.mm:110-125) reads a switch's own value
// only when it is an NSNumber; any other stored object (a string "YES", a dictionary)
// reads as the default OFF and does not fall back to the old opt-ins.
// 1: an NSNumber (value set), 0: nothing stored, -1: stored but not a number.
int StoredNumber(const char *key, bool *value) {
    if (!key) return 0;
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:@(key)];
    if (!stored) return 0;
    if (![stored isKindOfClass:NSNumber.class]) return -1;
    if (value) *value = [stored boolValue];
    return 1;
}
}  // namespace

bool PrefStored(const char *key, bool *value) { return StoredNumber(key, value) == 1; }

bool Pref(const char *key) {
    core::StoredBool own{false, false};
    own.present = PrefStored(key, &own.value);
    if (!own.present && key && StoredNumber(key, nullptr) == 0) {  // EX-FEED3: keys.json fallbacks
        // Legacy reads the old opt-ins with -boolForKey: (a string "YES" counts there).
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        bool legacyPresent = false, legacyOn = false;
        for (const KeyFallback &f : gen::kKeyFallbacks) {
            if (std::strcmp(f.key, key) != 0 || ![defaults objectForKey:@(f.legacy)]) continue;
            legacyPresent = true;
            legacyOn = legacyOn || [defaults boolForKey:@(f.legacy)];
        }
        own = core::WithLegacyFallback(own, legacyPresent, legacyOn);
    }
    return core::EffectiveBool(key, own.value, own.present, gen::kRetiredKeys);
}

void SetPref(const char *key, bool value) {
    if (!key) return;
    [NSUserDefaults.standardUserDefaults setBool:value forKey:@(key)];
}

NSDictionary *StoredDictionary(const char *key) {
    return key ? [NSUserDefaults.standardUserDefaults dictionaryForKey:@(key)] : nil;
}

void SetStoredDictionary(const char *key, NSDictionary *value) {
    if (!key) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (value) [defaults setObject:value forKey:@(key)];
    else if ([defaults objectForKey:@(key)] != nil) [defaults removeObjectForKey:@(key)];
    [defaults synchronize];  // safety state (F17 baselines): a kill right after must not lose it
}

}  // namespace ktcv2
