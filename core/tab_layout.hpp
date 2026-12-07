// F08~F10 bottom tab buttons (SPEC EX-TAB1, EX-TAB2). Pure decisions only:
// the glue removes button views; the tab controller array is never touched.
#pragma once
#include <cstring>

namespace ktcv2 { namespace core {

enum class Tab { Friends, Chats, Now, Shopping, More, Unknown };

inline Tab TabFromIdentifier(const char *identifier) {
    static const char prefix[] = "com.kakao.tabbaritem.";
    if (!identifier || std::strncmp(identifier, prefix, sizeof(prefix) - 1) != 0) return Tab::Unknown;
    const char *name = identifier + sizeof(prefix) - 1;
    if (!std::strcmp(name, "friends")) return Tab::Friends;
    if (!std::strcmp(name, "chats")) return Tab::Chats;
    if (!std::strcmp(name, "now")) return Tab::Now;
    if (!std::strcmp(name, "shopping")) return Tab::Shopping;
    if (!std::strcmp(name, "more")) return Tab::More;
    return Tab::Unknown;
}

// Which switches are effective (ON and the feature installed).
struct TabHide {
    bool shopping = false;  // F08
    bool now = false;       // F09
    bool more = false;      // F10
};

// Only the three optional buttons can go. Friends, Chats and anything unknown
// stay (C3), so a removal can never empty the bar.
inline bool ShouldRemoveButton(Tab tab, const TabHide &hide) {
    switch (tab) {
        case Tab::Shopping: return hide.shopping;
        case Tab::Now: return hide.now;
        case Tab::More: return hide.more;
        default: return false;
    }
}

// EX-TAB2: with all three hidden, the two remaining buttons share the bar
// equally. Only when the stack holds exactly Friends and Chats.
struct RemainingStack {
    unsigned arranged = 0;
    bool hasFriends = false;
    bool hasChats = false;
    bool alreadyEqual = false;
};
inline bool ShouldBalance(const TabHide &hide, const RemainingStack &stack) {
    return hide.shopping && hide.now && hide.more && stack.arranged == 2 && stack.hasFriends &&
           stack.hasChats && !stack.alreadyEqual;
}

}}  // namespace ktcv2::core
