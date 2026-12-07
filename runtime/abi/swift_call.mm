// runtime/abi: arm and call side of the Swift call bridge (SPEC C10).
// The C++ here never sees a Swift value: it verifies the abi.json entry's site
// and guard sites, stores the native address in the trampoline's pointer
// (SwiftCall.S), and passes object pointers to the Swift-compiled callers in
// SwiftCall.swift. A convention whose pointer is not set is never called.
#import "KTCV2SwiftCall.h"
#include <atomic>

extern "C" void *KTCV2SwiftCallBorrowedObjectPointer;  // SwiftCall.S
extern "C" void *KTCV2SwiftCallOptionalInt64Pointer;
extern "C" void *KTCV2SwiftCallOwnedObjectPointer;
extern "C" void *KTCV2SwiftCallStaticOptionalInt64Pointer;
extern "C" void *KTCV2SwiftCallBorrowedPairPointer;
extern "C" int32_t KTCV2SwiftCallStaticOptionalInt64(int64_t *);
extern "C" void KTCV2SwiftCallBorrowedObject(const void *, const void *);  // SwiftCall.swift
extern "C" int32_t KTCV2SwiftCallOptionalInt64(const void *, int64_t *);
extern "C" void *KTCV2SwiftCallOwnedObject(const void *);
extern "C" void KTCV2SwiftCallBorrowedPair(const void *, const void *, const void *);

namespace {
using namespace ktcv2;
constexpr uint32_t kNone = 0x10000;

struct Slot {
    void **pointer;
    std::atomic<uint32_t> site{kNone};  // set after the pointer, read before a call
};
Slot borrowed{&KTCV2SwiftCallBorrowedObjectPointer};
Slot optionalInt64{&KTCV2SwiftCallOptionalInt64Pointer};
Slot owned{&KTCV2SwiftCallOwnedObjectPointer};
Slot staticInt64{&KTCV2SwiftCallStaticOptionalInt64Pointer};
Slot pair{&KTCV2SwiftCallBorrowedPairPointer};

template <typename Table>
const SwiftAbiFunction *Find(const Table &table, uint16_t site) {
    for (const SwiftAbiFunction &f : table)
        if (f.site == site) return &f;
    return nullptr;
}

bool Armed(const Slot &slot, uint16_t site) {
    return slot.site.load(std::memory_order_acquire) == site;
}

InstallOutcome Arm(Slot &slot, const SwiftAbiFunction &entry) {
    const char *why = nullptr;
    if (!VerifySite(entry.site, &why)) return {false, why};
    for (uint16_t i = 0; i < entry.guardCount; ++i)
        if (!VerifySite(entry.guards[i], &why)) return {false, why};
    const uintptr_t address = SiteAddress(entry.site);
    if (!address) return {false, "address"};
    const uint32_t current = slot.site.load(std::memory_order_acquire);
    if (current == entry.site) return {true, nullptr};
    if (current != kNone) return {false, "abi_taken"};
    *slot.pointer = reinterpret_cast<void *>(address);  // raw address; the trampoline strips
    uint32_t expected = kNone;
    if (!slot.site.compare_exchange_strong(expected, entry.site, std::memory_order_acq_rel))
        return {false, "abi_taken"};
    return {true, nullptr};
}
}  // namespace

namespace ktcv2::abi {
InstallOutcome ArmSwiftCall(uint16_t site) {
    if (const SwiftAbiFunction *f = Find(gen::kSwiftCallBorrowedObject, site)) return Arm(borrowed, *f);
    if (const SwiftAbiFunction *f = Find(gen::kSwiftCallOptionalInt64, site)) return Arm(optionalInt64, *f);
    if (const SwiftAbiFunction *f = Find(gen::kSwiftCallOwnedObject, site)) return Arm(owned, *f);
    if (const SwiftAbiFunction *f = Find(gen::kSwiftCallStaticOptionalInt64, site)) return Arm(staticInt64, *f);
    if (const SwiftAbiFunction *f = Find(gen::kSwiftCallBorrowedPair, site)) return Arm(pair, *f);
    return {false, "abi_unlisted"};  // no verified convention for this site
}

bool SwiftCallArmed(uint16_t site) {
    return Armed(borrowed, site) || Armed(optionalInt64, site) || Armed(owned, site) || Armed(staticInt64, site) ||
           Armed(pair, site);
}

bool SwiftCallBorrowedObject(uint16_t site, id receiver, id object) {
    if (!receiver || !object || !Armed(borrowed, site)) return false;
    KTCV2SwiftCallBorrowedObject((__bridge const void *)receiver, (__bridge const void *)object);
    return true;
}

bool SwiftCallOptionalInt64(uint16_t site, id receiver, int64_t *value) {
    if (!receiver || !value || !Armed(optionalInt64, site)) return false;
    int64_t result = 0;
    if (KTCV2SwiftCallOptionalInt64((__bridge const void *)receiver, &result) != 1) return false;
    *value = result;
    return true;
}

bool SwiftCallStaticOptionalInt64(uint16_t site, int64_t *value) {
    if (!value || !Armed(staticInt64, site)) return false;
    int64_t result = 0;
    if (KTCV2SwiftCallStaticOptionalInt64(&result) != 1) return false;
    *value = result;
    return true;
}

id SwiftCallOwnedObject(uint16_t site, id receiver) {
    if (!receiver || !Armed(owned, site)) return nil;
    return (__bridge_transfer id)KTCV2SwiftCallOwnedObject((__bridge const void *)receiver);
}

bool SwiftCallBorrowedPair(uint16_t site, id receiver, id first, id second) {
    if (!receiver || !first || !second || !Armed(pair, site)) return false;
    KTCV2SwiftCallBorrowedPair((__bridge const void *)receiver, (__bridge const void *)first,
                               (__bridge const void *)second);
    return true;
}
}  // namespace ktcv2::abi
