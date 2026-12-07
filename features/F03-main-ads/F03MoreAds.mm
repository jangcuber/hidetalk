// F03 주요 화면 광고 숨김 — More tab part (SPEC F03, EX-AD3, EX-AD7, EX-AD9).
// Glue only: verified ObjC delegate boundary + five reviewed instruction choices.
// The snapshot-list part of F03 (friends, chats, OpenChat) is F03ListAds.mm on
// svc.snapshot; the installer below tries both parts independently.
#import "KTCV2Runtime.h"
#include "../../core/more_policy.hpp"
#include <atomic>
#include <cstring>

extern "C" void *KTCV2StoredLoader(const void *owner, const char *field, Class loaderClass);
extern "C" unsigned KTCV2F03InstallLists(const char **firstReason);
extern "C" const char *KTCV2F03ListGroupsBad(void);

namespace {
using namespace ktcv2;
using ReceiveFn = void (*)(id, SEL, id);
using FailFn = void (*)(id, SEL, id, id);

struct Provider {
    uint16_t receiveOne, receiveMany, fail, consumer;
    Class cls = Nil;
    ReceiveFn original[2] = {nullptr, nullptr};
    FailFn failure = nullptr;
};
Provider providers[] = {
    {gen::kSite_more_ad_native_provider_did_receive_ad, gen::kSite_more_ad_native_provider_did_receive_ads,
     gen::kSite_more_ad_native_provider_did_fail, gen::kSite_more_ad_native_provider_fail_consumer},
    {gen::kSite_more_ad_local_provider_did_receive_ad, gen::kSite_more_ad_local_provider_did_receive_ads,
     gen::kSite_more_ad_local_provider_did_fail, gen::kSite_more_ad_local_provider_fail_consumer},
};
const char *const kProviderNames[] = {"native", "local"};  // log values for entry= (C7)
// Installed through a table or variable (round 2 B7; tests/sites check_hook_installers):
// ktcv2-hooks: more_ad_native_provider_did_receive_ad, more_ad_native_provider_did_receive_ads, more_ad_local_provider_did_receive_ad, more_ad_local_provider_did_receive_ads, more_ad_native_frame_height_primary, more_ad_native_frame_height_fallback, more_ad_local_frame_height, more_ad_native_top_padding, more_ad_local_top_padding
const uint16_t kLayout[] = {
    gen::kSite_more_ad_native_frame_height_primary, gen::kSite_more_ad_native_frame_height_fallback,
    gen::kSite_more_ad_local_frame_height, gen::kSite_more_ad_native_top_padding, gen::kSite_more_ad_local_top_padding,
};
// The layout set and its frame helper are F03 optional_sites: 25.11.3 (iOS 16) has none of
// them (all placeholders: InstallLayout keeps the app's layout, ads are still cancelled).
// A present set is verified and planned below exactly as before.
const uint16_t kLayoutVariant[] = {
    gen::kSite_more_ad_native_frame_height_primary, gen::kSite_more_ad_native_frame_height_fallback,
    gen::kSite_more_ad_local_frame_height, gen::kSite_more_ad_native_top_padding, gen::kSite_more_ad_local_top_padding,
    gen::kSite_more_ad_frame_helper,
};
Class loaderClass = Nil;
std::atomic<bool> ready{false};
// EX-AD9: the five layout choices are in place for this whole process (made at launch).
std::atomic<bool> squeezed{false};

const char *Key() { return gen::kNodes[NodeIndex("F03")].prefKey; }

// EX-AD3: the loader is read when the ad arrives, on the main thread.
void Complete(id self, SEL command, id ad, unsigned owner, unsigned kind) {
    Provider &p = providers[owner];
    id loader = nil;
    const bool exact = object_getClass(self) == p.cls;
    if (exact && ready.load(std::memory_order_acquire))
        loader = (__bridge_transfer id)KTCV2StoredLoader((__bridge const void *)self, gen::kSites[p.fail].ivar, loaderClass);
    const core::AdCallbackFacts facts{Pref(Key()), exact && ready.load(std::memory_order_acquire), loader != nil,
                                      p.failure != nullptr, squeezed.load(std::memory_order_acquire)};
    if (core::DecideAdDelivery(facts) == core::AdDelivery::CallOriginal) {
        if ((facts.switchOn || facts.layoutSqueezed) && facts.exactProvider)
            LogOnce(owner ? "F03.original.local" : "F03.original.native", {{"f", "F03"}, {"ev", "ad_original"}, {"entry", kProviderNames[owner]}});
        if (p.original[kind]) p.original[kind](self, command, ad);
        return;
    }
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
    p.failure(self, sel_registerName(gen::kSites[p.fail].selector), loader, error);
    CountRun("F03");
    Log({{"f", "F03"}, {"ev", "ad_cancel"}, {"entry", kProviderNames[owner]}});
}

// Cancelled while F03 is ON, and also after it is turned OFF in a run whose More layout
// was squeezed at launch (EX-AD9: an uncancelled ad never goes into that frame).
bool Cancelling() { return squeezed.load(std::memory_order_acquire) || Pref(Key()); }

void Received(id self, SEL command, id ad, unsigned owner, unsigned kind) {
    if (!Cancelling() || object_getClass(self) != providers[owner].cls) {
        if (providers[owner].original[kind]) providers[owner].original[kind](self, command, ad);
        return;
    }
    if (NSThread.isMainThread) { Complete(self, command, ad, owner, kind); return; }
    dispatch_async(dispatch_get_main_queue(), ^{ Complete(self, command, ad, owner, kind); });
}
void NativeOne(id self, SEL c, id ad) { Received(self, c, ad, 0, 0); }
void NativeMany(id self, SEL c, id ads) { Received(self, c, ads, 0, 1); }
void LocalOne(id self, SEL c, id ad) { Received(self, c, ad, 1, 0); }
void LocalMany(id self, SEL c, id ads) { Received(self, c, ads, 1, 1); }
const IMP kReplacements[2][2] = {{(IMP)&NativeOne, (IMP)&NativeMany}, {(IMP)&LocalOne, (IMP)&LocalMany}};

// The SDK delegate protocol must still declare the three callbacks with these types.
bool ProtocolMatches() {
    Protocol *protocol = objc_getProtocol("_TtP7AdFitPM27AdFitNativeAdLoaderDelegate_");
    if (!protocol) return false;
    for (const Provider &p : providers) {
        for (uint16_t site : {p.receiveOne, p.receiveMany, p.fail}) {
            const Site &s = gen::kSites[site];
            SEL sel = sel_registerName(s.selector);
            objc_method_description d = protocol_getMethodDescription(protocol, sel, NO, YES);
            if (!d.name) d = protocol_getMethodDescription(protocol, sel, YES, YES);
            if (d.name != sel || !d.types || std::strcmp(d.types, s.types)) return false;
        }
    }
    return true;
}

bool VerifyAll(const char **why) {
    for (const Provider &p : providers)
        for (uint16_t site : {p.receiveOne, p.receiveMany, p.fail, p.consumer})
            if (!VerifySite(site, why)) return false;
    if (!VerifySite(gen::kSite_more_ad_adfit_loader_first_ad, why)) return false;
    if (!ProtocolMatches()) { *why = "protocol"; return false; }
    return true;
}

// EX-AD7/EX-AD9: verify the whole set before the first write, apply all or none.
void InstallLayout() {
    const bool on = Pref(Key());
    if (CheckVariant(kLayoutVariant, sizeof(kLayoutVariant) / sizeof(kLayoutVariant[0]), nullptr) == VariantState::Absent) {
        Log({{"f", "F03"}, {"ev", "layout"}, {"enabled", on}, {"ok", false}, {"reason", "unavailable"}});
        return;  // 25.11.3: no reviewed layout choice, nothing squeezed (EX-AD9 not engaged)
    }
    size_t verified = 0;
    for (uint16_t site : kLayout) verified += VerifySite(site, nullptr) ? 1 : 0;
    if (!VerifySite(gen::kSite_more_ad_frame_helper, nullptr)) verified = 0;
    const size_t total = sizeof(kLayout) / sizeof(kLayout[0]);
    if (core::PlanMoreAdLayout(on, true, verified, total) == core::LayoutPlan::Keep) {
        Log({{"f", "F03"}, {"ev", "layout"}, {"enabled", on}, {"ok", verified == total}, {"count", unsigned(verified)}});
        return;
    }
    size_t applied = 0;
    const char *reason = nullptr;
    for (; applied < total; ++applied) {
        const InstallOutcome o = PatchInstruction(kLayout[applied]);
        if (!o.ok) { reason = o.reason; break; }
    }
    if (applied != total) {
        bool undone = true;
        for (uint16_t site : kLayout) undone = RevertInstruction(site) && undone;
        if (!undone) reason = "rollback_incomplete";  // round 2 B8
        // A rollback that did not finish may leave a squeezed frame: keep cancelling then too.
        if (!undone) squeezed.store(true, std::memory_order_release);
    } else {
        squeezed.store(true, std::memory_order_release);
    }
    Log({{"f", "F03"}, {"ev", "layout"}, {"enabled", true}, {"ok", applied == total}, {"count", unsigned(applied)},
         {"reason", reason}});
}

ktcv2::InstallOutcome InstallMoreAds() {
    const char *why = nullptr;
    if (!VerifyAll(&why)) return {false, why};  // C2
    loaderClass = objc_lookUpClass(gen::kSites[gen::kSite_more_ad_adfit_loader_first_ad].cls);
    for (Provider &p : providers) {
        p.cls = objc_lookUpClass(gen::kSites[p.fail].cls);
        Method fail = class_getInstanceMethod(p.cls, sel_registerName(gen::kSites[p.fail].selector));
        p.failure = fail ? reinterpret_cast<FailFn>(method_getImplementation(fail)) : nullptr;
        if (!p.cls || !loaderClass || !p.failure) return {false, "class"};
    }
    for (unsigned i = 0; i < 2; ++i) {
        const uint16_t sites[2] = {providers[i].receiveOne, providers[i].receiveMany};
        for (unsigned j = 0; j < 2; ++j) {
            // The live slot: ad callbacks may arrive on any thread (review H3).
            const InstallOutcome o =
                HookObjC(sites[j], kReplacements[i][j], reinterpret_cast<IMP *>(&providers[i].original[j]));
            if (!o.ok) return o;  // verified above; a failure here is a runtime error
        }
    }
    ready.store(true, std::memory_order_release);
    InstallLayout();
    return {true, nullptr};
}
}  // namespace

// The More part and the list part are independent: F03 is installed when either
// works; each part logs its own result (ev=part).
ktcv2::InstallOutcome KTCV2F03InstallBottomBanner();  // F03BottomBanner.mm (EX-AD4, optional part)
ktcv2::InstallOutcome KTCV2F03InstallOpenChatBanner();  // F03OpenChatBanner.mm (EX-AD10, optional part)

extern "C" ktcv2::InstallOutcome KTCV2Install_F03(void) {
    // Sites that were required before the 25.11.3 port: a partly present group fails closed.
    const char *bad = nullptr;
    if (CheckVariant(kLayoutVariant, sizeof(kLayoutVariant) / sizeof(kLayoutVariant[0]), &bad) == VariantState::Bad)
        return {false, bad ? bad : "site"};
    if (const char *why = KTCV2F03ListGroupsBad()) return {false, why};
    const ktcv2::InstallOutcome banner = KTCV2F03InstallBottomBanner();
    ktcv2::Log({{"f", "F03"}, {"ev", "part"}, {"entry", "bottom_banner"}, {"ok", banner.ok}, {"reason", banner.reason}});
    const ktcv2::InstallOutcome room = KTCV2F03InstallOpenChatBanner();
    ktcv2::Log({{"f", "F03"}, {"ev", "part"}, {"entry", "openchat_banner"}, {"ok", room.ok}, {"reason", room.reason}});
    const ktcv2::InstallOutcome more = InstallMoreAds();
    ktcv2::Log({{"f", "F03"}, {"ev", "part"}, {"entry", "more"}, {"ok", more.ok}, {"reason", more.reason}});
    const char *listWhy = nullptr;
    const unsigned groups = KTCV2F03InstallLists(&listWhy);
    ktcv2::Log({{"f", "F03"}, {"ev", "part"}, {"entry", "lists"}, {"ok", groups > 0}, {"count", groups}});
    if (more.ok || groups > 0) return {true, nullptr};
    return {false, more.reason ? more.reason : listWhy};
}
