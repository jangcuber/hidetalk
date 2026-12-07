// Rule finder core (v2/docs/RULE_RUNTIME.md): find sites in a build from fingerprints alone.
// Shared by the Mac test program (tools/rule_runtime/rule_find.cpp) and the shadow-only
// tweak path (rule/rule_shadow.mm, built only with KTCV2_RULE_RUNTIME=1). Same rule and
// normalization (KNORM1) as tools/rule_runtime/fingerprint.py with RULE_HASH=kn1.
#pragma once
#include <functional>
#include <algorithm>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <chrono>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <map>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace ktcv2rule {
namespace {

constexpr uint64_t kFnvOff = 0xCBF29CE484222325ULL, kFnvPrime = 0x100000001B3ULL;
constexpr uint32_t kShortBody = 32;

// Phase times of one search (ms, steady clock), reported in the result JSON / rule_find stderr.
struct Prof {
    double open = 0, prepare = 0, text = 0, head = 0, shape = 0, kn1 = 0, stub = 0, constant = 0, swift = 0;
};
Prof gProf;
struct Timed {
    double &acc; std::chrono::steady_clock::time_point t0 = std::chrono::steady_clock::now();
    explicit Timed(double &a) : acc(a) {}
    ~Timed() { acc += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count(); }
};

int64_t Sx(uint64_t v, int bits) { return (v & (1ULL << (bits - 1))) ? int64_t(v) - (int64_t(1) << bits) : int64_t(v); }

struct Section { std::string seg, name; uint64_t addr, size; uint32_t offset, flags; };
struct Segment { std::string name; uint64_t vmaddr, vmsize, fileoff, filesize; };

uint64_t Fnv(const std::string &bytes, uint64_t h) {
    for (unsigned char c : bytes) h = (h ^ c) * kFnvPrime;
    return h;
}

void PutU32(std::string &s, uint32_t v) { s.append(reinterpret_cast<const char *>(&v), 4); }
std::string Lp(const std::string &b) { std::string s; PutU32(s, uint32_t(b.size())); return s + b; }

uint32_t Mask(uint32_t w) {
    if ((w & 0x7C000000) == 0x14000000) return w & 0xFC000000;
    if ((w & 0xFF000010) == 0x54000000 || (w & 0x7E000000) == 0x34000000) return w & 0xFF00001F;
    if ((w & 0x7E000000) == 0x36000000) return w & 0xFFF8001F;
    if ((w & 0x1F000000) == 0x10000000) return w & 0x9F00001F;
    if ((w & 0x3B000000) == 0x18000000) return w & 0xFF00001F;
    if ((w & 0xFF800000) == 0x91000000 || (w & 0x3B000000) == 0x39000000) return w & 0xFFC003FF;
    return w;
}

// Forget the ADRP page of a register a 'w' instruction may write (kn1.py clobber).
void Clobber(std::map<uint32_t, uint64_t> &pages, uint32_t w) {
    if ((w & 0x0A000000) == 0x08000000) {
        if ((w & 0x3B000000) != 0x39000000) pages.erase((w >> 5) & 31);
        if ((w >> 22) & 1) {
            pages.erase(w & 31);
            if ((w & 0x3A000000) == 0x28000000) pages.erase((w >> 10) & 31);
        }
    } else pages.erase(w & 31);
}

// The image bytes, mapped read-only (in the app dyld has already mapped it; nothing is copied).
// The file bytes, plus an optional overlay: for an App Store binary the FairPlay range
// [ovLo, ovHi) of the file is still encrypted on disk, so it is read from the loaded image
// instead (dyld maps __TEXT unmodified; the decrypted pages are what the file would hold).
// Everything else (header, __DATA as written by the linker, __LINKEDIT with the chained
// fixups) comes from the file, so no pointer that dyld rewrote is ever read.
struct View {
    const uint8_t *p = nullptr; size_t n = 0;
    const uint8_t *over = nullptr; size_t ovLo = 0, ovHi = 0;
    size_t size() const { return n; }
    const uint8_t &operator[](size_t i) const { return (over && i >= ovLo && i < ovHi) ? over[i - ovLo] : p[i]; }
    // a read must stay on one side of the overlay boundaries
    bool Contiguous(size_t o, size_t len) const {
        if (!over || len == 0) return true;
        return o + len <= ovLo || o >= ovHi || (o >= ovLo && o + len <= ovHi);
    }
};

struct Image {
    ~Image() { if (d.p) munmap(const_cast<uint8_t *>(d.p), d.n); }
    Image(const Image &) = delete;
    Image &operator=(const Image &) = delete;
    View d;
    std::vector<Segment> segs;
    std::vector<Section> secs;  // sorted by addr
    std::vector<uint64_t> starts;
    // Function sizes come from the sorted start list (no per-function map). Size buckets are built
    // in one pass, only for the sizes the fingerprints ask for, with their shapes alongside.
    // head: low 32 bits of the shape of the first eight words (fpfile 'P'; 0 = unknown, never
    // skipped), for every member when a site has heads. Shapes are then hashed only for members
    // whose head matches and are not kept (14단계: less memory than one shape per member).
    // Without heads (old fingerprint files): one shape per member, as before.
    struct Bucket { std::vector<uint32_t> index, head; std::vector<uint64_t> shape; };
    std::unordered_map<uint32_t, Bucket> bySize;
    std::map<int, uint16_t> formats;
    std::vector<std::string> imports;
    uint64_t imageBase = 0, textLo = 0, textHi = 0;
    bool encrypted = false;   // __TEXT still FairPlay-encrypted on disk (cryptid != 0)
    bool hasCrypt = false; uint32_t cryptOff = 0, cryptSize = 0;
    uint8_t uuid[16] = {};
    uint64_t textFileoff = 0, textFilesize = 0, textVmaddr = 0;
    std::unordered_map<uint64_t, uint64_t> kn1Cache;
    std::unordered_map<uint64_t, std::string> descCache;
    size_t shapes = 0, kn1s = 0;

    // Read the encryption range (or, with force, all of __TEXT after the load commands) from
    // the loaded image whose mach header is at `loaded`. Only ranges the header's own __TEXT
    // segment maps are touched; the loaded image must have this file's LC_UUID.
    bool OverlayFromMemory(const uint8_t *loaded, uint64_t loadedTextVmsize, bool force, std::string &why) {
        if (!loaded) { why = "image not loaded"; return false; }
        uint32_t magic; memcpy(&magic, loaded, 4);
        if (magic != 0xFEEDFACF) { why = "loaded header"; return false; }
        uint32_t ncmds, sizeofcmds; memcpy(&ncmds, loaded + 16, 4); memcpy(&sizeofcmds, loaded + 20, 4);
        bool same = false;
        for (uint64_t at = 32, i = 0; i < ncmds && at + 8 <= 32 + uint64_t(sizeofcmds); ++i) {
            uint32_t cmd, size; memcpy(&cmd, loaded + at, 4); memcpy(&size, loaded + at + 4, 4);
            if (size < 8) break;
            if (cmd == 0x1B && size >= 24) same = !memcmp(loaded + at + 8, uuid, 16);
            at += size;
        }
        if (!same) { why = "loaded image has another UUID"; return false; }
        uint64_t lo, hi;
        if (force) { lo = 32 + U32(20); lo = (lo + 0x3FFF) & ~0x3FFFULL; hi = textFileoff + textFilesize; }   // all of __TEXT after the load commands (device test of the memory path on a decrypted install)
        else if (hasCrypt && cryptSize) { lo = cryptOff; hi = uint64_t(cryptOff) + cryptSize; }
        else { why = "no encryption range"; return false; }
        if (!(textFileoff <= lo && lo < hi && hi <= textFileoff + textFilesize && hi - textFileoff <= loadedTextVmsize && hi <= d.size())) {
            why = "encryption range outside __TEXT"; return false;
        }
        d.over = loaded + (lo - textFileoff);   // __TEXT file offset 0 is the mach header
        d.ovLo = size_t(lo); d.ovHi = size_t(hi);
        encrypted = false;
        return true;
    }
    uint32_t SizeOfIndex(size_t i) const { return uint32_t((i + 1 < starts.size() ? starts[i + 1] : textHi) - starts[i]); }
    // size of the function starting exactly at f, or false
    bool FuncSize(uint64_t f, uint32_t &size) const {
        auto it = std::lower_bound(starts.begin(), starts.end(), f);
        if (it == starts.end() || *it != f) return false;
        size = SizeOfIndex(size_t(it - starts.begin()));
        return true;
    }
    // Size buckets; with heads, every member's head too, in one pass in address order (the
    // file pages are read once, front to back, instead of once per bucket).
    void Prepare(const std::set<uint32_t> &wanted, bool heads = false) {
        Timed timed(gProf.prepare);
        if (wanted.empty()) return;
        uint32_t top = 0;                                       // largest function in the image: a
        for (size_t i = 0; i < starts.size(); ++i) top = std::max(top, SizeOfIndex(i));   // corrupt size costs nothing
        std::vector<bool> want(size_t(std::min(top, *wanted.rbegin())) + 1);   // one bit per size
        for (uint32_t z : wanted) if (z < want.size()) want[z] = true;
        for (size_t i = 0; i < starts.size(); ++i) {
            uint32_t z = SizeOfIndex(i);
            if (z >= want.size() || !want[z]) continue;
            Bucket &b = bySize[z];
            b.index.push_back(uint32_t(i));
            if (heads) b.head.push_back(Head32(starts[i]));
        }
    }
    uint32_t U32(uint64_t o) const { if (o + 4 > d.size()) throw std::runtime_error("read past end"); uint32_t v; memcpy(&v, &d[o], 4); return v; }
    uint64_t U64(uint64_t o) const { if (o + 8 > d.size()) throw std::runtime_error("read past end"); uint64_t v; memcpy(&v, &d[o], 8); return v; }
    uint16_t U16(uint64_t o) const { if (o + 2 > d.size()) throw std::runtime_error("read past end"); uint16_t v; memcpy(&v, &d[o], 2); return v; }

    explicit Image(const std::string &path) {
        Timed timed(gProf.open);
        int fd = open(path.c_str(), O_RDONLY);
        if (fd < 0) throw std::runtime_error("cannot open " + path);
        struct stat st;
        if (fstat(fd, &st) != 0) { close(fd); throw std::runtime_error("cannot stat " + path); }
        void *m = mmap(nullptr, size_t(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
        close(fd);
        if (m == MAP_FAILED) throw std::runtime_error("cannot map " + path);
        d.p = static_cast<const uint8_t *>(m); d.n = size_t(st.st_size);
        if (d.size() < 32 || U32(0) != 0xFEEDFACF) throw std::runtime_error("not a thin arm64 Mach-O: " + path);
        uint32_t ncmds = U32(16), sizeofcmds = U32(20);
        uint64_t at = 32, end = 32 + uint64_t(sizeofcmds), fsOff = 0, fsSize = 0, fxOff = 0, fxSize = 0;
        if (end > d.size()) throw std::runtime_error("load commands past end");
        for (uint32_t i = 0; i < ncmds; ++i) {
            uint32_t cmd = U32(at), size = U32(at + 4);
            if (size < 8 || at + size > end) throw std::runtime_error("bad load command");
            if (cmd == 0x19) {
                Segment s{std::string(reinterpret_cast<const char *>(&d[at + 8]), strnlen(reinterpret_cast<const char *>(&d[at + 8]), 16)),
                          U64(at + 24), U64(at + 32), U64(at + 40), U64(at + 48)};
                if (s.name == "__TEXT") { imageBase = s.vmaddr; textFileoff = s.fileoff; textFilesize = s.filesize; textVmaddr = s.vmaddr; }
                uint32_t n = U32(at + 64);
                for (uint32_t k = 0; k < n; ++k) {
                    uint64_t r = at + 72 + 80ULL * k;
                    if (r + 80 > at + size) throw std::runtime_error("sections past segment command");
                    Section c{std::string(reinterpret_cast<const char *>(&d[r + 16]), strnlen(reinterpret_cast<const char *>(&d[r + 16]), 16)),
                              std::string(reinterpret_cast<const char *>(&d[r]), strnlen(reinterpret_cast<const char *>(&d[r]), 16)),
                              U64(r + 32), U64(r + 40), U32(r + 48), U32(r + 64)};
                    secs.push_back(c);
                    if (c.seg == "__TEXT" && c.name == "__text") { textLo = c.addr; textHi = c.addr + c.size; }
                }
                segs.push_back(s);
            } else if (cmd == 0x26) { fsOff = U32(at + 8); fsSize = U32(at + 12); }
            else if (cmd == 0x80000034) { fxOff = U32(at + 8); fxSize = U32(at + 12); }
            else if (cmd == 0x2C && size >= 20) {   // LC_ENCRYPTION_INFO_64
                hasCrypt = true; cryptOff = U32(at + 8); cryptSize = U32(at + 12); encrypted = U32(at + 16) != 0;
            }
            else if (cmd == 0x1B && size >= 24) memcpy(uuid, &d[at + 8], 16);
            at += size;
        }
        std::sort(secs.begin(), secs.end(), [](const Section &a, const Section &b) { return a.addr < b.addr; });
        // LC_FUNCTION_STARTS: ULEB128 deltas from the __TEXT base, stop at a zero delta
        uint64_t address = imageBase, cur = fsOff, fend = fsOff + fsSize;
        if (fend > d.size()) throw std::runtime_error("function starts past end");
        while (cur < fend) {
            uint64_t value = 0; int shift = 0;
            while (true) {
                if (cur >= fend || shift >= 64) throw std::runtime_error("bad ULEB128");
                uint8_t b = d[cur++];
                value |= uint64_t(b & 0x7F) << shift; shift += 7;
                if (!(b & 0x80)) break;
            }
            if (!value) break;
            address += value;
            starts.push_back(address);
        }

        if (fxSize >= 28 && fxOff + fxSize <= d.size()) Fixups(fxOff, fxSize);
    }

    void Fixups(uint64_t h, uint64_t size) {
        uint64_t end = h + size, img = h + U32(h + 4);
        if (img < end) {
            uint32_t count = U32(img);
            for (uint32_t i = 0; i < count && i < 64; ++i) {
                uint32_t off = U32(img + 4 + 4 * i);
                if (off && img + off + 8 <= end) formats[int(i)] = U16(img + off + 6);
            }
        }
        uint32_t importsOff = U32(h + 8), symbolsOff = U32(h + 12), count = U32(h + 16), fmt = U32(h + 20);
        unsigned width = fmt == 1 ? 4 : fmt == 2 ? 8 : fmt == 3 ? 16 : 0;
        for (uint32_t i = 0; width && i < count; ++i) {
            uint64_t e = h + importsOff + uint64_t(width) * i;
            uint64_t nameOff = fmt == 3 ? (U64(e) >> 32) : (U32(e) >> 9);
            uint64_t s = h + symbolsOff + nameOff;
            if (s >= d.size()) { imports.emplace_back(); continue; }
            imports.emplace_back(reinterpret_cast<const char *>(&d[s]), strnlen(reinterpret_cast<const char *>(&d[s]), d.size() - s));
        }
    }

    bool Off(uint64_t vm, uint64_t len, uint64_t &off) const {
        for (const auto &s : segs)
            if (s.vmaddr <= vm && vm < s.vmaddr + s.filesize) {
                if (vm + len > s.vmaddr + s.filesize) return false;
                off = s.fileoff + vm - s.vmaddr;
                return off + len <= d.size() && d.Contiguous(off, len);
            }
        return false;
    }
    bool Read32(uint64_t vm, uint32_t &v) const { uint64_t o; if (!Off(vm, 4, o)) return false; v = U32(o); return true; }

    const Section *SectionAt(uint64_t vm) const {
        auto it = std::upper_bound(secs.begin(), secs.end(), vm, [](uint64_t v, const Section &s) { return v < s.addr; });
        if (it == secs.begin()) return nullptr;
        --it;
        return vm < it->addr + it->size ? &*it : nullptr;
    }

    // ('bind', name) -> kind 1, ('rebase', target) -> kind 2, unknown -> 0 (chained.py decode)
    int Pointer(uint64_t vm, std::string &name, uint64_t &target) const {
        int idx = -1;
        for (size_t i = 0; i < segs.size(); ++i)
            if (segs[i].vmaddr <= vm && vm < segs[i].vmaddr + segs[i].vmsize) { idx = int(i); break; }
        if (idx < 0) return 0;
        auto f = formats.find(idx);
        if (f == formats.end()) return 0;
        uint16_t fmt = f->second;
        uint64_t o;
        if (!Off(vm, 8, o)) return 0;
        uint64_t v = U64(o);
        if (fmt == 2 || fmt == 6) {
            if (v >> 63) { uint64_t ord = v & 0xFFFFFF; name = ord < imports.size() ? imports[ord] : ""; return 1; }
            if ((v >> 36) & 0xFF) return 0;
            target = (v & 0xFFFFFFFFFULL) + (fmt == 6 ? imageBase : 0);
            return 2;
        }
        if (fmt == 1 || fmt == 9 || fmt == 12) {
            uint64_t auth = v >> 63, bind = (v >> 62) & 1;
            if (bind) { uint64_t ord = v & (fmt == 12 ? 0xFFFFFF : 0xFFFF); name = ord < imports.size() ? imports[ord] : ""; return 1; }
            if (auth) { target = (v & 0xFFFFFFFFULL) + imageBase; return 2; }
            if ((v >> 43) & 0xFF) return 0;
            target = (v & 0x7FFFFFFFFFFULL) + (fmt == 1 ? 0 : imageBase);
            return 2;
        }
        return 0;
    }

    std::string CStr(uint64_t vm, const Section &s) const {
        uint8_t type = s.flags & 0xFF;
        if (type == 1 || type == 0xC || type == 0x12) return "";
        uint64_t len = std::min<uint64_t>(256, s.addr + s.size - vm), o;
        if (!Off(vm, len, o)) return "";
        std::string raw(reinterpret_cast<const char *>(&d[o]), strnlen(reinterpret_cast<const char *>(&d[o]), len));
        if (s.name == "__swift5_typeref") {
            std::string out;
            for (size_t i = 0; i < raw.size();) { unsigned char c = raw[i]; out.push_back(char(c)); i += (c >= 1 && c <= 0x17) ? 5 : 1; }
            raw = out;
        }
        if (raw.compare(0, 7, "/Users/") == 0) {
            size_t slash = raw.find('/', 7);
            if (slash != std::string::npos && slash > 7) raw = "/Users/*/" + raw.substr(slash + 1);
        }
        return raw;
    }

    static bool StringSection(const std::string &n) {
        return n == "__cstring" || n == "__objc_methname" || n == "__objc_classname" || n == "__swift5_reflstr" ||
               n == "__swift5_typeref" || n == "__objc_methtype";
    }

    std::string StubName(uint64_t t, bool objc) {
        uint32_t a, b;
        if (!Read32(t, a) || !Read32(t + 4, b)) return "";
        uint32_t reg = objc ? 1 : 16;
        if ((a & 0x9F00001F) != (0x90000000 | reg) || (b & 0xFFC003FF) != (0xF9400000 | reg | (reg << 5))) return "";
        uint64_t page = (t & ~0xFFFULL) + uint64_t(Sx(((a >> 29) & 3) | (((a >> 5) & 0x7FFFF) << 2), 21) << 12);
        std::string name; uint64_t target = 0;
        int k = Pointer(page + ((b >> 10) & 0xFFF) * 8, name, target);
        if (!objc) return k == 1 ? name : "";
        if (k != 2) return "";
        const Section *s2 = SectionAt(target);
        return s2 ? CStr(target, *s2) : "";
    }

    const std::string &Desc(uint64_t t) {
        auto it = descCache.find(t);
        if (it != descCache.end()) return it->second;
        std::string out;
        const Section *s = SectionAt(t);
        if (!s) out = "?";
        else if (s->name == "__stubs") { std::string n = StubName(t, false); out = n.empty() ? "S?" : "S" + n; }
        else if (s->name == "__objc_stubs") {
            uint32_t a, b; bool ok = Read32(t, a) && Read32(t + 4, b) && (a & 0x9F00001F) == 0x90000001 && (b & 0xFFC003FF) == 0xF9400021;
            std::string n = ok ? StubName(t, true) : "";
            out = ok && !n.empty() ? "O" + n : (ok ? "O" : "O?");
            if (ok && n.empty()) {  // selector pointer that is not a rebase into a section
                std::string nm; uint64_t tg = 0;
                uint64_t page = (t & ~0xFFFULL) + uint64_t(Sx(((a >> 29) & 3) | (((a >> 5) & 0x7FFFF) << 2), 21) << 12);
                int k = Pointer(page + ((b >> 10) & 0xFFF) * 8, nm, tg);
                out = (k == 2 && SectionAt(tg)) ? "O" : "O?";
            }
        }
        else if (StringSection(s->name)) out = "T" + CStr(t, *s);
        else if (s->name == "__objc_selrefs" || s->name == "__got" || s->name == "__objc_classrefs" || s->name == "__objc_superrefs") {
            char tag = s->name == "__objc_selrefs" ? 'R' : s->name == "__got" ? 'G' : 'K';
            std::string nm; uint64_t tg = 0;
            int k = Pointer(t - t % 8, nm, tg);
            if (!k) out = std::string(1, tag) + "?";
            else if (k == 1) out = std::string(1, tag) + nm;
            else if (tag == 'R') { const Section *s2 = SectionAt(tg); out = std::string("R") + (s2 ? CStr(tg, *s2) : "?"); }
            else out = std::string(1, tag);
        }
        else if (s->name == "__text" && s->seg == "__TEXT") {
            uint32_t z;
            if (FuncSize(t, z)) { out = "F"; PutU32(out, z); } else out = "f";
        }
        else out = "D" + s->seg + "," + s->name;
        return descCache.emplace(t, out).first->second;
    }

    bool Words(uint64_t start, std::vector<uint32_t> &w) const {
        uint32_t size;
        if (!FuncSize(start, size)) return false;
        uint64_t o;
        if (!Off(start, size - size % 4, o)) return false;
        w.resize(size / 4);
        memcpy(w.data(), &d[o], (size / 4) * 4);
        return true;
    }

    // shape of the first eight words (kn1.py head); false when the body cannot be read
    bool Head(uint64_t start, uint64_t &head) const {
        uint32_t size;
        if (!FuncSize(start, size)) return false;
        uint32_t n = std::min<uint32_t>(8, size / 4), w[8];
        uint64_t o, h = kFnvOff;
        if (n && !Off(start, uint64_t(n) * 4, o)) return false;
        if (n) memcpy(w, &d[o], size_t(n) * 4);
        for (uint32_t i = 0; i < n; ++i) h = (h ^ Mask(w[i])) * kFnvPrime;
        head = h;
        return true;
    }
    uint32_t Head32(uint64_t start) const { uint64_t h = 0; return Head(start, h) ? uint32_t(h) : 0; }
    uint64_t Shape(uint64_t start) {
        std::vector<uint32_t> w; uint64_t h = kFnvOff;
        if (Words(start, w)) for (uint32_t x : w) h = (h ^ Mask(x)) * kFnvPrime;
        else h = 0;
        ++shapes;
        return h;
    }

    uint64_t Kn1(uint64_t start, std::vector<uint64_t> *refs = nullptr) {
        auto it = kn1Cache.find(start);
        if (it != kn1Cache.end() && !refs) return it->second;
        Timed timed(gProf.kn1);
        ++kn1s;
        std::vector<uint32_t> w;
        if (!Words(start, w)) return kn1Cache[start] = 0;
        uint32_t fsz = 0; FuncSize(start, fsz);
        uint64_t end = start + fsz, h = kFnvOff;
        std::map<uint32_t, uint64_t> pages;
        for (size_t i = 0; i < w.size(); ++i) {
            uint32_t x = w[i];
            uint64_t pc = start + 4 * i;
            std::string tok;
            if ((x & 0x7C000000) == 0x14000000) {
                uint64_t t = pc + 4 * Sx(x & 0x3FFFFFF, 26);
                if (start <= t && t < end) { tok = "j"; PutU32(tok, x & 0xFC000000); PutU32(tok, uint32_t(t - start)); }
                else tok = std::string(x >> 31 ? "c" : "b") + Lp(Desc(t));
            } else if ((x & 0xFF000010) == 0x54000000 || (x & 0x7E000000) == 0x34000000 || (x & 0x7E000000) == 0x36000000) {
                uint64_t t; uint32_t m;
                if ((x & 0x7E000000) == 0x36000000) { t = pc + 4 * Sx((x >> 5) & 0x3FFF, 14); m = 0xFFF8001F; }
                else { t = pc + 4 * Sx((x >> 5) & 0x7FFFF, 19); m = 0xFF00001F; }
                if (start <= t && t < end) { tok = "w"; PutU32(tok, x); }
                else { tok = "x"; PutU32(tok, x & m); tok += Lp(Desc(t)); }
            } else if ((x & 0x9F000000) == 0x10000000) {
                uint64_t t = pc + Sx(((x >> 29) & 3) | (((x >> 5) & 0x7FFFF) << 2), 21);
                pages.erase(x & 31);
                tok = "a"; PutU32(tok, x & 0x9F00001F); tok += Lp(Desc(t));
                if (refs) refs->push_back(t);
            } else if ((x & 0x9F000000) == 0x90000000) {
                pages[x & 31] = (pc & ~0xFFFULL) + uint64_t(Sx(((x >> 29) & 3) | (((x >> 5) & 0x7FFFF) << 2), 21) << 12);
                tok = "p"; PutU32(tok, x & 0x9F00001F);
            } else if ((x & 0x3B000000) == 0x18000000) {
                uint64_t t = pc + 4 * Sx((x >> 5) & 0x7FFFF, 19);
                tok = "l"; PutU32(tok, x & 0xFF00001F); tok += Lp(Desc(t));
                if (refs) refs->push_back(t);
            } else if ((x & 0xFF800000) == 0x91000000 && pages.count((x >> 5) & 31)) {
                uint32_t rn = (x >> 5) & 31, rd = x & 31;
                uint64_t imm = uint64_t((x >> 10) & 0xFFF) << ((x & 0x400000) ? 12 : 0);
                tok = "d"; PutU32(tok, x & 0xFFC003FF); tok += Lp(Desc(pages[rn] + imm));
                if (refs) refs->push_back(pages[rn] + imm);
                pages.erase(rd);
            } else if ((x & 0x3B000000) == 0x39000000 && pages.count((x >> 5) & 31)) {
                uint32_t rn = (x >> 5) & 31, rt = x & 31;
                uint32_t scale = (x >> 30) | ((((x >> 26) & 1) && ((x >> 23) & 1)) ? 4 : 0);
                uint64_t t = pages[rn] + (uint64_t((x >> 10) & 0xFFF) << scale);
                tok = "d"; PutU32(tok, x & 0xFFC003FF); tok += Lp(Desc(t));
                if (refs) refs->push_back(t);
                if (((x >> 22) & 1) && !((x >> 26) & 1)) pages.erase(rt);
            } else { tok = "w"; PutU32(tok, x); Clobber(pages, x); }
            if ((x & 0xFC000000) == 0x94000000) for (uint32_t r = 0; r < 19; ++r) pages.erase(r);
            h = Fnv(tok, h);
        }
        return kn1Cache[start] = h;
    }


    // ---- Swift data keys: mirrors data_match.Image ctx/ind/mangled/fieldmd/swift_objects and kn1.canon/rt1
    std::unordered_map<uint64_t, std::string> ctxCache, mangledCache;
    uint64_t lo() const { return secs.empty() ? 0 : secs.front().addr; }
    uint64_t hi() const { uint64_t h = 0; for (auto &s : secs) h = std::max(h, s.addr + s.size); return h; }
    int32_t S32(uint64_t vm) const { uint64_t o; if (!Off(vm, 4, o)) throw std::runtime_error("s32 not file-backed"); int32_t v; memcpy(&v, &d[o], 4); return v; }
    static void Utf8(std::string &out, unsigned c) {
        if (c < 0x80) out.push_back(char(c));
        else { out.push_back(char(0xC0 | (c >> 6))); out.push_back(char(0x80 | (c & 0x3F))); }
    }
    std::string DmCStr(uint64_t vm) const {   // data_match.cstr: up to 4096 bytes or the image end, to NUL
        uint64_t len = std::min<uint64_t>(4096, hi() - vm), o;
        if (vm >= hi() || !Off(vm, len, o)) throw std::runtime_error("cstr not file-backed");   // like MachO.read
        return std::string(reinterpret_cast<const char *>(&d[o]), strnlen(reinterpret_cast<const char *>(&d[o]), len));
    }
    std::string Target(int kind, const std::string &name, uint64_t t, int depth) {
        if (kind == 2) return Ctx(t, depth);
        if (kind == 1) return "import:" + name;
        return "<?unknown-pointer>";
    }
    std::string Ind(uint64_t vm, int depth) {
        int32_t v = S32(vm);
        if (!v) return "";
        if (v & 1) { std::string nm; uint64_t tg = 0; int k = Pointer(vm + (int64_t(v) & ~int64_t(1)), nm, tg); return Target(k, nm, tg, depth + 1); }
        return Ctx(vm + int64_t(v), depth + 1);
    }
    std::string Ctx(uint64_t vm, int depth = 0) {
        auto it = ctxCache.find(vm);
        if (it != ctxCache.end()) return it->second;
        if (depth > 32 || !(lo() <= vm && vm < hi())) return "?";
        uint32_t flags = uint32_t(S32(vm)), kind = flags & 0x1F;
        std::string parent = Ind(vm + 4, depth), name;
        if (kind == 0 || kind == 3 || kind == 16 || kind == 17 || kind == 18) name = DmCStr(vm + 8 + int64_t(S32(vm + 8)));
        else if (kind == 1) name = Mangled(vm + 8 + int64_t(S32(vm + 8)), depth + 1);
        std::string tag;
        switch (kind) { case 0: tag = "M"; break; case 1: tag = "E"; break; case 2: tag = "A"; break; case 3: tag = "P"; break;
                        case 4: tag = "O"; break; case 16: tag = "C"; break; case 17: tag = "S"; break; case 18: tag = "N"; break;
                        default: tag = "k" + std::to_string(kind); }
        std::string key = (parent.empty() ? "" : parent + "/") + tag + ":" + name;
        ctxCache[vm] = key;
        return key;
    }
    std::string Mangled(uint64_t vm, int depth = 0) {
        auto it = mangledCache.find(vm);
        if (it != mangledCache.end()) return it->second;
        std::string out; size_t pieces = 0; uint64_t at = vm, o;
        while (pieces < 2048) {
            if (!Off(at, 1, o)) throw std::runtime_error("mangled not file-backed");
            unsigned c = d[o];
            if (c == 0) break;
            if (c >= 1 && c <= 0x17) {
                uint64_t target = at + 1 + int64_t(S32(at + 1));
                if (c == 1) out += "<" + Ctx(target, depth + 1) + ">";
                else if (c == 2) { std::string nm; uint64_t tg = 0; int k = Pointer(target, nm, tg); out += "<" + Target(k, nm, tg, depth + 1) + ">"; }
                else out += "<ref" + std::to_string(c) + ">";
                at += 5;
            } else if (c >= 0x18 && c <= 0x1F) { out += "<abs" + std::to_string(c) + ">"; at += 9; }
            else { Utf8(out, c); at += 1; }
            ++pieces;
        }
        mangledCache[vm] = out;
        return out;
    }
    const Section *Sec(const char *seg, const char *name) const {
        for (auto &s : secs) if (s.seg == seg && s.name == name) return &s;
        return nullptr;
    }
    std::vector<std::pair<uint64_t, std::string>> SwiftTable(bool fieldmd) {
        std::vector<std::pair<uint64_t, std::string>> rows;
        if (fieldmd) {
            const Section *s = Sec("__TEXT", "__swift5_fieldmd");
            if (!s) return rows;
            uint64_t at = s->addr, end = s->addr + s->size;
            while (at + 16 <= end) {
                int32_t tn = S32(at), sup = S32(at + 4);
                uint16_t kind, rsize; uint32_t n; uint64_t o;
                if (!Off(at + 8, 8, o)) return {};
                memcpy(&kind, &d[o], 2); memcpy(&rsize, &d[o + 2], 2); memcpy(&n, &d[o + 4], 4);
                uint64_t size = 16 + uint64_t(rsize) * n;
                if ((n && rsize < 12) || at + size > end) return {};
                std::string key = "F|" + (tn ? Mangled(at + tn) : "") + "|" + (sup ? Mangled(at + 4 + sup) : "") + "|" + std::to_string(kind) + "|";
                for (uint32_t i = 0; i < n; ++i) {
                    uint64_t r = at + 16 + uint64_t(rsize) * i;
                    int32_t ft = S32(r + 4), fn = S32(r + 8);
                    if (i) key += ";";
                    key += std::to_string(uint32_t(S32(r))) + "," + (ft ? Mangled(r + 4 + ft) : "") + "," + (fn ? DmCStr(r + 8 + fn) : "");
                }
                rows.push_back({at, key});
                at += size;
            }
            return rows;
        }
        std::map<uint64_t, std::string> found;
        const Section *cs = Sec("__TEXT", "__constg_swiftt");
        auto inConst = [&](uint64_t vm) { return cs && cs->addr <= vm && vm < cs->addr + cs->size && SectionAt(vm) == cs; };
        auto addCtx = [&](uint64_t vm) {
            int depth = 0;
            while (vm && !found.count(vm) && depth < 32 && inConst(vm)) {
                found[vm] = "X|" + Ctx(vm);
                int32_t v = S32(vm + 4);
                if (!v || (v & 1)) break;
                vm = vm + 4 + int64_t(v); ++depth;
            }
        };
        if (const Section *t = Sec("__TEXT", "__swift5_types"))
            for (uint64_t at = t->addr; at < t->addr + t->size; at += 4) { int32_t v = S32(at); if ((v & 3) == 0) addCtx(at + int64_t(v)); }
        if (const Section *p = Sec("__TEXT", "__swift5_protos"))
            for (uint64_t at = p->addr; at < p->addr + p->size; at += 4) addCtx(at + int64_t(S32(at)));
        if (const Section *p = Sec("__TEXT", "__swift5_proto"))
            for (uint64_t at = p->addr; at < p->addr + p->size; at += 4) {
                uint64_t c = at + int64_t(S32(at));
                if (!inConst(c)) continue;
                uint32_t flags = uint32_t(S32(c + 12)), tkind = (flags >> 3) & 7;
                std::string proto = Ind(c, 0), typ;
                uint64_t r = c + 4 + int64_t(S32(c + 4));
                if (tkind == 0) typ = Ctx(r);
                else if (tkind == 1) { std::string nm; uint64_t tg = 0; int k = Pointer(r, nm, tg); typ = Target(k, nm, tg, 0); }
                else typ = "objc:" + DmCStr(r);
                found[c] = "P|" + proto + "|" + typ;
            }
        for (auto &kv : found) rows.push_back(kv);
        return rows;
    }
    std::string NameBytes(uint64_t t, const Section &s) const {
        uint64_t len = std::min<uint64_t>(4096, s.addr + s.size - t), o;
        if (!Off(t, len, o)) return "";
        std::string out;
        for (uint64_t i = 0; i < len && out.size() < 256;) {
            unsigned char c = d[o + i];
            if (!c) break;
            out.push_back(char(c));
            i += (c >= 1 && c <= 0x17) ? 5 : (c >= 0x18 && c <= 0x1F) ? 9 : 1;
        }
        if (out.compare(0, 7, "/Users/") == 0) { size_t sl = out.find('/', 7); if (sl != std::string::npos && sl > 7) out = "/Users/*/" + out.substr(sl + 1); }
        return out;
    }
    std::string Rt1(uint64_t vm, uint32_t length) {
        uint64_t h = kFnvOff, o;
        for (uint32_t i = 0; i + 4 <= length; i += 4) {
            if (!Off(vm + i, 4, o)) return "";
            int32_t w; memcpy(&w, &d[o], 4);
            uint64_t t = vm + i + (int64_t(w) & ~int64_t(1));
            const Section *s = (w && std::llabs(int64_t(w)) > 0x40) ? SectionAt(t) : nullptr;
            std::string tok;
            uint8_t z = s ? (s->flags & 0xFF) : 0;
            bool zf = z == 1 || z == 0xC || z == 0x12;
            if (!s) { tok = "w"; tok.append(reinterpret_cast<const char *>(&w), 4); }
            else if (StringSection(s->name) && !zf) { tok = "s"; tok.push_back(char(w & 1)); tok += Lp(NameBytes(t, *s)); }
            else if (s->name == "__constg_swiftt") {
                std::string path;
                try { path = Ctx(t); } catch (const std::exception &) { path = "?"; }   // kn1.rt1: unreadable target
                tok = "c"; tok.push_back(char(w & 1)); tok += Lp(path);
            }
            else { tok = "o"; tok.push_back(char(w & 1)); tok += Lp(s->name); }
            h = Fnv(tok, h);
        }
        char b[20]; snprintf(b, sizeof b, "%016" PRIx64, h);
        return b;
    }
    bool noShape = false;
    // Functions of this size with this shape and KNORM1. With a head (fpfile 'P'), a member whose
    // head differs is skipped without hashing its body: the same shape needs the same first eight
    // masked words (up to a 64-bit FNV collision), so the answer is the shape-only one.
    std::vector<uint64_t> Matches(uint32_t size, uint64_t shape, uint64_t kn1, const uint64_t *head = nullptr) {
        std::vector<uint64_t> out;
        auto it = bySize.find(size);
        if (it == bySize.end()) return out;
        Bucket &b = it->second;
        const size_t n = b.index.size();
        if (head && !noShape) {
            if (b.head.size() != n) {   // Prepare was not asked for heads
                Timed timed(gProf.head);
                b.head.resize(n);
                for (size_t k = 0; k < n; ++k) b.head[k] = Head32(starts[b.index[k]]);
            }
            const uint32_t want = uint32_t(*head);
            for (size_t k = 0; k < n; ++k) {
                if (b.head[k] && b.head[k] != want) continue;
                uint64_t f = starts[b.index[k]];
                uint64_t sh;
                { Timed timed(gProf.shape); sh = Shape(f); }
                if (sh == shape && Kn1(f) == kn1) out.push_back(f);
            }
            return out;
        }
        if (b.shape.empty() && !noShape) { Timed timed(gProf.shape); b.shape.reserve(n); for (uint32_t i : b.index) b.shape.push_back(Shape(starts[i])); }
        for (size_t k = 0; k < n; ++k) {
            uint64_t f = starts[b.index[k]];
            if ((noShape || b.shape[k] == shape) && Kn1(f) == kn1) out.push_back(f);
        }
        return out;
    }
};

struct Hash { uint32_t size; uint64_t shape, kn1; };
struct Site {
    std::string id, kind, name, content; int image = 0; uint32_t length = 0, offset = 0;
    Hash body{};
    bool hasHeads = false; uint64_t head = 0; std::vector<uint64_t> callerHeads;   // fpfile 'P'
    std::vector<std::string> objc;
    std::vector<std::pair<Hash, std::vector<uint32_t>>> callers;
    std::vector<std::pair<int, Hash>> neighbours;
    std::vector<std::pair<size_t, uint32_t>> constRefs;   // const: (referrer site index, data reference n)
};

std::vector<std::string> Split(const std::string &s) {
    std::vector<std::string> out; std::string cur; std::istringstream in(s);
    while (std::getline(in, cur, '\t')) out.push_back(cur);
    return out;
}


// ObjC runtime stand-in: image index + (class, selector, types) -> IMP vm (unslid), or false.
using ObjcLookup = std::function<bool(int, const std::vector<std::string> &, uint64_t &)>;

// One result per site, in order: {"0x<vm>" or "-", why}. Same rule as fingerprint.py find (kn1).
std::vector<std::pair<std::string, std::string>> FindAll(std::vector<Site> &sites, std::map<int, Image *> &images,
                                                         const ObjcLookup &objc) {
    std::vector<std::pair<std::string, std::string>> out;
    std::map<int, std::map<std::string, std::vector<uint64_t>>> stubNames[2];
    std::map<int, std::unordered_map<uint64_t, std::vector<uint64_t>>> swiftIndex[2];   // FNV of the key
    for (auto &s : sites) {
        auto im = images.find(s.image);
        std::string vm = "-", why;
        if (im == images.end()) { out.push_back({vm, "image not given"}); continue; }
        Image &img = *im->second;
        Timed timed(s.kind == "text" ? gProf.text : s.kind == "const" ? gProf.constant
                    : (s.kind == "fieldmd" || s.kind == "swiftt") ? gProf.swift : gProf.stub);
        if (s.kind == "text") {
            std::map<uint64_t, std::set<std::string>> votes;
            uint64_t imp = 0;
            if (!s.objc.empty() && objc && objc(s.image, s.objc, imp)) votes[imp].insert("objc");
            auto body = img.Matches(s.body.size, s.body.shape, s.body.kn1, s.hasHeads ? &s.head : nullptr);
            if (body.size() == 1) votes[body[0]].insert("body");
            for (size_t ci = 0; ci < s.callers.size(); ++ci) {
                auto &c = s.callers[ci];
                const bool ch = s.hasHeads && ci < s.callerHeads.size();
                auto cands = img.Matches(c.first.size, c.first.shape, c.first.kn1, ch ? &s.callerHeads[ci] : nullptr);
                if (cands.size() != 1) continue;
                std::set<uint64_t> targets; bool bad = false;
                for (uint32_t o : c.second) {
                    uint32_t w;
                    if (!img.Read32(cands[0] + o, w) || (w & 0xFC000000) != 0x94000000) { bad = true; break; }
                    targets.insert(cands[0] + o + 4 * Sx(w & 0x3FFFFFF, 26));
                }
                if (!bad && targets.size() == 1) votes[*targets.begin()].insert("callers");
            }
            std::vector<uint64_t> check;
            for (auto &kv : votes) check.push_back(kv.first);
            check.insert(check.end(), body.begin(), body.end());
            for (uint64_t t : check) {
                uint32_t tz;
                if (!img.FuncSize(t, tz)) continue;
                size_t i = std::lower_bound(img.starts.begin(), img.starts.end(), t) - img.starts.begin();
                int eq = 0;
                for (auto &n : s.neighbours) {
                    long j = long(i) + n.first;
                    if (j < 0 || j >= long(img.starts.size())) continue;
                    uint64_t f = img.starts[size_t(j)];
                    if (img.SizeOfIndex(size_t(j)) == n.second.size && img.Shape(f) == n.second.shape && img.Kn1(f) == n.second.kn1) ++eq;
                }
                if (eq >= 3) votes[t].insert("neighbours");
            }
            std::set<uint64_t> named;
            for (auto &kv : votes) { std::set<std::string> m = kv.second; m.erase("neighbours"); if (!m.empty()) named.insert(kv.first); }
            if (named.size() > 1) why = "methods name different functions";
            else if (votes.empty()) why = "not found";
            else {
                auto best = votes.begin();
                for (auto it = votes.begin(); it != votes.end(); ++it) if (it->second.size() > best->second.size()) best = it;
                uint64_t t = best->first; auto &m = best->second;
                uint32_t tz = 0;
                bool same = img.FuncSize(t, tz) && tz == s.body.size && img.Shape(t) == s.body.shape && img.Kn1(t) == s.body.kn1;
                std::string ms; for (auto &x : m) ms += (ms.empty() ? "" : ",") + x;
                if (!same) why = "body differs from the fingerprint";
                else if (s.body.size < kShortBody && !m.count("objc") && !m.count("callers")) why = "short body needs callers or objc (" + ms + ")";
                else if (m.count("objc") || m.size() >= 2) {
                    char b[32]; snprintf(b, sizeof b, "0x%" PRIx64, t + s.offset); vm = b;
                    why = m.count("objc") ? "objc+body" : "";
                    if (why.empty()) { for (auto &x : m) why += (why.empty() ? "" : "+") + x; }
                } else why = "one method only (" + ms + ")";
            }
        } else if (s.kind == "stub" || s.kind == "objc_stub") {
            bool oc = s.kind == "objc_stub";
            auto &table = stubNames[oc][s.image];
            if (table.empty()) {
                for (const auto &sec : img.secs) {
                    if (sec.name != (oc ? "__objc_stubs" : "__stubs")) continue;
                    if (!oc) for (uint64_t pc = sec.addr; pc + 12 <= sec.addr + sec.size; pc += 12) table[img.StubName(pc, false)].push_back(pc);
                    else for (uint64_t pc = sec.addr; pc + 8 <= sec.addr + sec.size; pc += 4) {
                        uint32_t a, b;
                        if (img.Read32(pc, a) && img.Read32(pc + 4, b) && (a & 0x9F00001F) == 0x90000001 && (b & 0xFFC003FF) == 0xF9400021)
                            table[img.StubName(pc, true)].push_back(pc);
                    }
                }
            }
            auto it = table.find(s.name);
            if (it == table.end() || it->second.size() != 1) why = "key found " + std::to_string(it == table.end() ? 0 : it->second.size()) + " times";
            else { char b[32]; snprintf(b, sizeof b, "0x%" PRIx64, it->second[0]); vm = b; why = "key+content"; }
        } else if (s.kind == "const") {   // fingerprint.py const_fp: referrers' n-th data reference
            std::set<uint64_t> targets; bool bad = false;
            for (auto &q : s.constRefs) {
                if (q.first >= out.size() || out[q.first].first == "-") continue;
                std::vector<uint64_t> refs;
                img.Kn1(std::stoull(out[q.first].first, nullptr, 16), &refs);
                if (q.second < refs.size()) targets.insert(refs[q.second]); else bad = true;
            }
            uint64_t o;
            if (targets.empty() && !bad) why = "no referrer found";
            else if (targets.size() != 1 || bad) why = "referrers disagree";
            else if (!img.Off(*targets.begin(), s.length, o)) why = "content differs";
            else {
                char hx[20]; snprintf(hx, sizeof hx, "%016" PRIx64, Fnv(std::string(reinterpret_cast<const char *>(&img.d[o]), s.length), kFnvOff));
                if (s.content != hx) why = "content differs";
                else { char b[32]; snprintf(b, sizeof b, "0x%" PRIx64, *targets.begin()); vm = b; why = "referrer+content"; }
            }
        } else if (s.kind == "fieldmd" || s.kind == "swiftt") {
            bool fm = s.kind == "fieldmd";
            auto &idx = swiftIndex[fm][s.image];
            if (idx.empty()) {
                for (auto &row : img.SwiftTable(fm)) idx[Fnv(row.second, kFnvOff)].push_back(row.first);
                img.mangledCache.clear();
            }
            auto it = idx.find(Fnv(s.name, kFnvOff));
            if (it == idx.end() || it->second.size() != 1) why = "key found " + std::to_string(it == idx.end() ? 0 : it->second.size()) + " times";
            else {
                uint64_t at = it->second[0] + s.offset;
                std::string content = fm ? "keyed" : img.Rt1(at, s.length);
                if (content != s.content) why = "content differs";
                else { char b[32]; snprintf(b, sizeof b, "0x%" PRIx64, at); vm = b; why = "key+content"; }
            }
        } else why = "no fingerprint for this site kind";
        out.push_back({vm, why});
    }
    return out;
}

// Fingerprint file (fpfile.py) -> image names and sites.
void ParseFingerprints(std::istream &in, std::vector<std::string> &imageNames, std::vector<Site> &sites) {
    std::string line;
    while (std::getline(in, line)) {
        auto f = Split(line);
        if (f.empty()) continue;
        if (f[0] == "I") { imageNames.resize(std::stoul(f[1]) + 1); imageNames[std::stoul(f[1])] = f[2]; }
        else if (f[0] == "S") {
            Site s; s.image = std::stoi(f[2]); s.kind = f[3]; s.length = uint32_t(std::stoul(f[4]));
            if (s.kind == "text") {
                s.offset = uint32_t(std::stoul(f[5]));
                s.body = {uint32_t(std::stoul(f[6])), std::stoull(f[7], nullptr, 16), std::stoull(f[8], nullptr, 16)};
                s.id = f[9];
            } else if (s.kind == "fieldmd" || s.kind == "swiftt") {
                s.offset = uint32_t(std::stoul(f[5])); s.content = f[6]; s.id = f[7];
            } else if (s.kind == "const") {
                s.content = f[5]; s.id = f[6];
            } else { s.name = f[5]; s.id = f[6]; }
            sites.push_back(s);
        } else if (f[0] == "O") sites[std::stoul(f[1])].objc = {f[2], f[3], f[4]};
        else if (f[0] == "Q") sites[std::stoul(f[1])].constRefs.push_back({std::stoul(f[2]), uint32_t(std::stoul(f[3]))});
        else if (f[0] == "K") { size_t p = line.find('\t', 2); sites[std::stoul(f[1])].name = line.substr(p + 1); }
        else if (f[0] == "C") {
            std::vector<uint32_t> offs; std::istringstream o(f[5]); std::string x;
            while (std::getline(o, x, ',')) offs.push_back(uint32_t(std::stoul(x)));
            sites[std::stoul(f[1])].callers.push_back({{uint32_t(std::stoul(f[2])), std::stoull(f[3], nullptr, 16), std::stoull(f[4], nullptr, 16)}, offs});
        } else if (f[0] == "P") {
            Site &t = sites.at(std::stoul(f[1]));
            t.hasHeads = true; t.head = std::stoull(f[2], nullptr, 16);
            if (f.size() > 3) { std::istringstream o(f[3]); std::string x; while (std::getline(o, x, ',')) t.callerHeads.push_back(std::stoull(x, nullptr, 16)); }
        } else if (f[0] == "N")
            sites[std::stoul(f[1])].neighbours.push_back({std::stoi(f[2]), {uint32_t(std::stoul(f[3])), std::stoull(f[4], nullptr, 16), std::stoull(f[5], nullptr, 16)}});
    }
}

// Whether any text site of this image has heads (fpfile 'P').
bool WantHeads(const std::vector<Site> &sites, int image) {
    for (auto &s : sites) if (s.image == image && s.kind == "text" && s.hasHeads) return true;
    return false;
}

// Size buckets for the sizes this image's fingerprints ask for.
std::set<uint32_t> WantedSizes(const std::vector<Site> &sites, int image) {
    std::set<uint32_t> wanted;
    for (auto &s : sites)
        if (s.image == image && s.kind == "text") {
            wanted.insert(s.body.size);
            for (auto &c : s.callers) wanted.insert(c.first.size);
        }
    return wanted;
}

}  // namespace
}  // namespace ktcv2rule
