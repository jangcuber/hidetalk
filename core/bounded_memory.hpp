// Bounded in-memory records that stay safe when they drop entries (SPEC F36 EX-SQ6,
// F18 EX-BADGE7; 2026-12-04 db-edge review large-rooms L1/L3). No app, UIKit or ObjC.
// Not thread-safe: callers hold their own lock.
#pragma once
#include <bitset>
#include <cstddef>
#include <cstdint>
#include <list>
#include <map>
#include <utility>

namespace ktcv2::core::bounded {

inline uint64_t Mix(uint64_t x) {  // splitmix64 finalizer
    x += 0x9e3779b97f4a7c15ull;
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ull;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebull;
    return x ^ (x >> 31);
}

// Keys a bounded memory had to drop. MayContain never answers "no" for a dropped key; it
// may answer "yes" for a key never dropped (more so as it fills), and the caller then
// takes its safe path. Fixed size (8 KiB), no allocation.
class LostKeys {
public:
    void Add(uint64_t a, uint64_t b, uint64_t c) {
        const uint64_t h = Hash(a, b, c);
        bits_.set(size_t(h % kBits));
        bits_.set(size_t((h >> 32) % kBits));
        any_ = true;
    }
    bool MayContain(uint64_t a, uint64_t b, uint64_t c) const {
        if (!any_) return false;
        const uint64_t h = Hash(a, b, c);
        return bits_.test(size_t(h % kBits)) && bits_.test(size_t((h >> 32) % kBits));
    }
    bool Any() const { return any_; }

private:
    static constexpr size_t kBits = 65536;
    static uint64_t Hash(uint64_t a, uint64_t b, uint64_t c) { return Mix(Mix(Mix(a) ^ b) ^ c); }
    std::bitset<kBits> bits_;
    bool any_ = false;
};

// A map that keeps at most `capacity` keys and, past it, drops the least recently touched
// one (never the key being touched). onDrop(key) is called for each dropped key.
template <typename Key, typename Value>
class LruMap {
public:
    explicit LruMap(size_t capacity) : capacity_(capacity < 1 ? 1 : capacity) {}

    template <typename OnDrop>
    Value &Touch(const Key &key, OnDrop &&onDrop) {
        auto it = map_.find(key);
        if (it != map_.end()) {
            order_.splice(order_.begin(), order_, it->second.second);
            return it->second.first;
        }
        order_.push_front(key);
        it = map_.emplace(key, std::make_pair(Value{}, order_.begin())).first;
        while (map_.size() > capacity_) {
            const Key victim = order_.back();
            order_.pop_back();
            map_.erase(victim);
            onDrop(victim);
        }
        return it->second.first;
    }
    const Value *Find(const Key &key) const {
        auto it = map_.find(key);
        return it == map_.end() ? nullptr : &it->second.first;
    }
    size_t Size() const { return map_.size(); }
    void Clear() {
        map_.clear();
        order_.clear();
    }

private:
    size_t capacity_;
    std::list<Key> order_;  // most recent first
    std::map<Key, std::pair<Value, typename std::list<Key>::iterator>> map_;
};

}  // namespace ktcv2::core::bounded
