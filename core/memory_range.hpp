// Whether a byte range lies inside one readable mapped segment (review M4,
// 2026-12-01). runtime/sites and the static engine describe the image's
// LC_SEGMENT_64 commands (slid start, size, initprot) and ask this before hashing
// or comparing bytes, so a bad catalog address fails verification instead of
// faulting. Pure: no Mach-O parsing here.
#pragma once
#include <cstddef>
#include <cstdint>

namespace ktcv2 { namespace core {

struct Segment {
    uintptr_t start = 0;
    uint64_t size = 0;
    int prot = 0;  // VM_PROT_* bits; 1 = read
};

inline bool RangeInSegments(const Segment *segments, size_t count, uintptr_t address, size_t length) {
    if (!length || address + length < address) return false;
    for (size_t i = 0; i < count; ++i) {
        const Segment &s = segments[i];
        if (!(s.prot & 1) || s.start + s.size < s.start) continue;
        if (address >= s.start && address + length <= s.start + s.size) return true;
    }
    return false;  // also across two segments: one readable segment must hold it all
}

}}  // namespace ktcv2::core
