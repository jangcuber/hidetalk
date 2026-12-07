// F13 EX-HIS1: native modifyHistory + tweak-owned stored revisions -> the
// revisions to show, the rows to record and whether the stored row is stale.
// Then the display text (current body + "\n\n↶ 수정 전<n>\n<prior>"...).
// Pure: decryption is a callback so host tests use a fake cipher.
#pragma once
#include <algorithm>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>
#include "history_json.hpp"

namespace ktcv2::core::history {

// "\n\n↶ 수정 전" in UTF-8. Kept byte-identical with the legacy display (C1 spirit:
// a user switching implementations sees the same bubble text).
inline constexpr char kSeparator[] = "\n\n\xE2\x86\xB6 \xEC\x88\x98\xEC\xA0\x95 \xEC\xA0\x84";
constexpr size_t kMaxDisplayBytes = 65536;
constexpr size_t kMaxCurrentBytes = 16384;

struct Entry {
    int32_t revision = 0;
    std::string text;  // plain
};

// stored form -> plain, or nullopt (wrong key, not encrypted, native refused).
using Decrypt = std::function<std::optional<std::string>(const Revision &)>;

struct MergeResult {
    std::vector<Entry> entries;       // ascending revision, plain
    std::vector<Revision> toRecord;   // native items that decoded, stored form (INSERT OR IGNORE)
    bool forgetStored = false;        // stored revision 0 is not this message's revision 0
    unsigned failed = 0;              // native items that did not decode
    unsigned filled = 0;              // failed native revisions supplied by the store
    unsigned added = 0;               // stored revisions the native list no longer carries (EX-HIS1 [0,2])
};

inline std::optional<std::string> Plain(const Revision &r, const Decrypt &decrypt) {
    std::optional<std::string> text = r.encrypted ? (decrypt ? decrypt(r) : std::nullopt)
                                                  : std::optional<std::string>(r.message);
    // Never show ciphertext as text; an empty or oversized result is a failure.
    if (!text || text->empty() || text->size() > kMaxItemBytes || text->find('\0') != std::string::npos)
        return std::nullopt;
    return text;
}

// nullopt: nothing to show (keep the native row as it is).
inline std::optional<MergeResult> MergeRevisions(const std::vector<Revision> &native,
                                                 const std::vector<Revision> *stored, const Decrypt &decrypt) {
    if (native.empty() || native.size() > kMaxItems) return std::nullopt;
    MergeResult m;
    size_t displayBytes = 0;
    int32_t newest = -1;
    std::vector<int32_t> failedIds;
    std::optional<std::string> nativeZero;
    for (const Revision &r : native) {
        newest = std::max(newest, r.revision);
        std::optional<std::string> text = Plain(r, decrypt);
        if (!text) { ++m.failed; failedIds.push_back(r.revision); continue; }
        displayBytes += text->size();
        if (displayBytes > kMaxDisplayBytes) return std::nullopt;
        if (r.revision == 0) nativeZero = *text;
        m.entries.push_back({r.revision, std::move(*text)});
        m.toRecord.push_back(r);
    }
    // Merge only with an anchor: native revision 0 decoded and equal to the
    // stored revision 0. A stored revision 0 that differs belongs to another
    // message that reused the key (or a corrupt row): forget it, show native only.
    if (stored && nativeZero) {
        bool anchored = false;
        const auto zero = std::find_if(stored->begin(), stored->end(), [](const Revision &r) { return r.revision == 0; });
        if (zero != stored->end()) {
            const std::optional<std::string> text = Plain(*zero, decrypt);
            if (text && *text == *nativeZero) anchored = true;
            else m.forgetStored = true;
        }
        if (anchored) {
            std::vector<Revision> sorted(*stored);
            std::sort(sorted.begin(), sorted.end(), [](const Revision &a, const Revision &b) { return a.revision < b.revision; });
            for (const Revision &r : sorted) {
                // Revisions newer than the newest native one are superseded by the current body.
                if (r.revision >= newest) continue;
                if (std::any_of(m.entries.begin(), m.entries.end(), [&](const Entry &e) { return e.revision == r.revision; }))
                    continue;
                std::optional<std::string> text = Plain(r, decrypt);
                if (!text) continue;
                if (displayBytes + text->size() > kMaxDisplayBytes || m.entries.size() >= kMaxItems) break;
                displayBytes += text->size();
                if (std::find(failedIds.begin(), failedIds.end(), r.revision) != failedIds.end()) ++m.filled;
                else ++m.added;
                m.entries.push_back({r.revision, std::move(*text)});
            }
        }
    }
    if (!nativeZero) m.toRecord.clear();  // never record without the anchor revision
    if (m.entries.empty()) return std::nullopt;
    std::sort(m.entries.begin(), m.entries.end(), [](const Entry &a, const Entry &b) { return a.revision < b.revision; });
    return m;
}

// Current body first, then every prior in chronological order. The first prior
// has no number ("↶ 수정 전"), later ones are numbered from 2 (legacy display).
inline std::optional<std::string> ComposeDisplay(std::string_view current, const std::vector<Entry> &entries) {
    if (current.empty() || current.size() > kMaxCurrentBytes || current.find('\0') != std::string_view::npos ||
        entries.empty() || entries.size() > kMaxItems)
        return std::nullopt;
    std::string out(current);
    for (size_t i = 0; i < entries.size(); ++i) {
        out += kSeparator;
        if (i > 0) out += std::to_string(i + 1);
        out += '\n';
        out += entries[i].text;
        if (out.size() > kMaxDisplayBytes) return std::nullopt;
    }
    return out;
}

// The store keeps only revisions it does not have yet (INSERT OR IGNORE semantics).
inline std::vector<Revision> NewRevisions(const std::vector<Revision> &known, const std::vector<Revision> &incoming) {
    std::vector<Revision> out;
    for (const Revision &r : incoming) {
        if (r.revision < 0 || r.message.empty() || r.message.size() > kMaxItemBytes) continue;
        const bool have = std::any_of(known.begin(), known.end(), [&](const Revision &k) { return k.revision == r.revision; });
        const bool dup = std::any_of(out.begin(), out.end(), [&](const Revision &k) { return k.revision == r.revision; });
        if (!have && !dup) out.push_back(r);
    }
    return out;
}

// ---- one room-read row ----------------------------------------------------------
struct RowInput {
    int kind = -1;           // 0 normal room (body encrypted at rest), 1 OpenChat
    int64_t type = 0;        // stored message type; only plain text (1) is expanded
    int64_t user = 0;        // author id = the native crypto identifier
    std::string_view extra;  // extraInfo column
    std::string_view raw;    // message column as stored
};

struct RowPlan {
    std::string output;   // bytes to return for the message column
    std::string display;  // plain display text (current + priors)
    MergeResult merge;
};

using TextCipher = std::function<std::optional<std::string>(const std::string &)>;

// The plain display of one row: current body + priors, no re-encryption. Shared by
// the SQL route (PlanRow) and the live route (an edit that arrives in an open room,
// whose display is handed to the app only as a Swift String, never stored).
struct LivePlan {
    std::string current;  // plain current body (what the native getter returns)
    std::string display;  // plain current + priors
    MergeResult merge;
};

// SPEC F13 구현 계약: unknown JSON, a failed decryption or size excess return nullopt.
inline std::optional<LivePlan> PlanDisplay(const RowInput &in, const std::vector<Revision> *stored,
                                           const TextCipher &decrypt, ParseStatus *status = nullptr) {
    ParseStatus ignored;
    ParseStatus &st = status ? *status : ignored;
    st = ParseStatus::NoHistory;
    if ((in.kind != 0 && in.kind != 1) || in.type != 1 || in.raw.empty() || in.raw.size() > kMaxExtraBytes ||
        (in.kind == 0 && (in.user <= 0 || !decrypt)))
        return std::nullopt;
    std::vector<Revision> native;
    st = ParseModifyHistory(in.extra, &native);
    if (st != ParseStatus::Ok) return std::nullopt;
    const Decrypt item = [&](const Revision &r) -> std::optional<std::string> {
        return decrypt ? decrypt(r.message) : std::nullopt;
    };
    std::optional<MergeResult> merged = MergeRevisions(native, stored, item);
    if (!merged) return std::nullopt;
    const std::string raw(in.raw);
    std::optional<std::string> current = in.kind == 0 ? decrypt(raw) : std::optional<std::string>(raw);
    if (!current || current->empty()) return std::nullopt;
    std::optional<std::string> display = ComposeDisplay(*current, merged->entries);
    if (!display) return std::nullopt;
    return LivePlan{std::move(*current), std::move(*display), std::move(*merged)};
}

// SQL route: the bytes for the message column (ciphertext for normal rooms, checked
// by a round trip), or nullopt (the native row is kept).
inline std::optional<RowPlan> PlanRow(const RowInput &in, const std::vector<Revision> *stored,
                                      const TextCipher &decrypt, const TextCipher &encrypt,
                                      ParseStatus *status = nullptr) {
    if (in.kind == 0 && !encrypt) {
        if (status) *status = ParseStatus::NoHistory;
        return std::nullopt;
    }
    std::optional<LivePlan> live = PlanDisplay(in, stored, decrypt, status);
    if (!live) return std::nullopt;
    const std::string raw(in.raw);
    RowPlan plan;
    if (in.kind == 0) {
        // The app's normal path decrypts the stored body itself: hand it ciphertext,
        // and only one that decrypts back to exactly the display text.
        std::optional<std::string> cipher = encrypt(live->display);
        if (!cipher || cipher->empty() || cipher->size() > 2 * kMaxDisplayBytes) return std::nullopt;
        std::optional<std::string> back = decrypt(*cipher);
        if (!back || *back != live->display) return std::nullopt;
        plan.output = std::move(*cipher);
    } else {
        plan.output = live->display;
    }
    if (plan.output.find('\0') != std::string::npos || plan.output == raw) return std::nullopt;
    plan.display = std::move(live->display);
    plan.merge = std::move(live->merge);
    return plan;
}

}  // namespace ktcv2::core::history
