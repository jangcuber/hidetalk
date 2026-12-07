// F02 classic friends list decisions (SPEC F02, EX-FR1). Pure; the feature glue
// owns the view controllers.
#pragma once

namespace ktcv2 { namespace core {

enum class ClassicAction { None, AttachAndShow, Show, Hide };

// Every appearance of the friends tab container. OFF never creates the classic
// list (it loads its own data and ads); OFF only hides one created while ON.
inline ClassicAction ClassicOnAppear(bool on, bool attached) {
    if (on) return attached ? ClassicAction::Show : ClassicAction::AttachAndShow;
    return attached ? ClassicAction::Hide : ClassicAction::None;
}

// Native layout may move the feed above the classic list after viewWillAppear:.
inline bool NeedsFrontFix(bool on, bool attached, bool hidden, bool isFrontmost) {
    return on && attached && !hidden && !isFrontmost;
}

enum class TouchUp { CallOriginal, KeepClassic };

// Bottom tab touch-up. Only a re-tap of the selected Friends tab with the classic
// list attached skips the native action (which would switch to the new screen).
// EX-FR1: nothing else is done here; the native touch-down haptic already played.
inline TouchUp FriendsTouchUp(bool on, bool friendsButton, bool reselection, bool classicAttached) {
    return on && friendsButton && reselection && classicAttached ? TouchUp::KeepClassic : TouchUp::CallOriginal;
}

}}  // namespace ktcv2::core
