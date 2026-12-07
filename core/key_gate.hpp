// key_gate: the ordering point for key recovery (12/02 06:16Z, option A: a narrow
// hook that only holds KakaoTalk's own lookups/adds of the six recorded key accounts
// until recovery finishes). Pure decision and timing; the glue owns the hook and the
// condition variable (runtime/key_recovery.mm, svc.key_recovery, default ON; lab builds can turn it off).
//   - A call for any other account, any other class, or with no account is passed straight
//     through, unchanged, never waited on.
//   - A call for one of the six accounts waits only while recovery is Running, at most
//     `kMaxWait` in total per call, and never on the main thread beyond `kMainWait`
//     (recovery runs before main(), so a main-thread wait means something is wrong: pass).
//   - The query and result are never changed; the original function is always called.
//   - Released on success, failure or timeout; after release nothing waits again.
#pragma once
#include <cstdint>
#include <string>

namespace ktcv2::core::keygate {

inline constexpr const char *kAccounts[] = {"OpenChatMessage_V1", "OpenChatMessage_V2_Spare", "VTCipher.local",
                                            "VTCipher.synced",    "SpeechRecognitionDBKey",   "KAOMessageSearchSaltKey"};
inline bool GatedAccount(const std::string &account) {
    for (const char *a : kAccounts)
        if (account == a) return true;
    return false;
}

enum class State { Idle, Running, Released };
inline constexpr int64_t kMaxWaitMs = 2000;   // any thread, per call
inline constexpr int64_t kMainWaitMs = 0;     // the main thread never waits

struct Call {
    bool genericPassword = false;  // kSecClass == kSecClassGenericPassword
    bool hasAccount = false;       // kSecAttrAccount present and a string
    std::string account;
    bool mainThread = false;
};

enum class Action { PassThrough, Wait };
inline Action Decide(const Call &c, State s) {
    if (s != State::Running) return Action::PassThrough;
    if (!c.genericPassword || !c.hasAccount || !GatedAccount(c.account)) return Action::PassThrough;
    return Action::Wait;
}
// How long this call may still wait (ms), given how long it has waited; 0 means go now.
inline int64_t Remaining(const Call &c, int64_t waitedMs) {
    const int64_t limit = c.mainThread ? kMainWaitMs : kMaxWaitMs;
    return waitedMs >= limit ? 0 : limit - waitedMs;
}
// State changes: Idle -> Running (recovery starts), Running -> Released (finished, failed
// or the recovery's own deadline); Released is final for the process.
inline State Start(State s) { return s == State::Idle ? State::Running : s; }
inline State Release(State) { return State::Released; }

}  // namespace ktcv2::core::keygate
