// Entry points between runtime, settings and lab (no feature logic here).
#pragma once
namespace ktcv2 {
void SchedulePrivacyAlert();    // C4 (settings/)
void ScheduleUnsupportedNotice(const char *reason);  // C2b: app version/build not in this build (settings/)
void PrivacySwitchChanged();    // C4 re-check after a switch turned ON (settings/)
void PresentSettings();
void LabApplyPendingPrefs();    // lab builds only; no-op otherwise (lab/)
void LabWriteStatus();
}
