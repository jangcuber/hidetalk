// F13 수정 이전 내용 보기 (SPEC F13, EX-HIS1..5, C2, C3, C7, C9, C10).
// Glue only. Decisions: core/history_json (modifyHistory), core/revision_merge
// (EX-HIS1, display), core/history_guard (room reads), core/history_live
// (presentation). Storage: runtime/revisions. SQL observation: svc.sql_text.
//
// The app's data is never changed (2026-11-30 fix). The room message read (exact
// 41 columns) is only *observed*: a row with modifyHistory is planned into the
// display registry and the native bytes are returned untouched. The bubble text
// changes only through the body getter while the room table draws or measures
// that row (F13Live.mm, runtime/abi bridge). So the app's own models, its live
// edit handling and every write keep the stored body (EX-HIS3, EX-HIS5 by
// construction); the earlier byte replacement made the app's live update of an
// edited row fail intermittently on the device (v2 F13 ON only, never OFF/legacy).
#import "KTCV2Runtime.h"
#import "KTCV2Revisions.h"
#import "../sql-text/SqlText.h"
#include "../sql-text/RoomKind.hpp"
#import "F13Internal.h"
#include <atomic>
#include "../../core/history_guard.hpp"
#include "../../core/history_live.hpp"
#include "../../core/revision_merge.hpp"

extern "C" void *KTCV2F13RecordIdentity(const void *model, int32_t *kind, int64_t *chat, int64_t *log);

namespace {
using namespace ktcv2;
namespace h = ktcv2::core::history;
using CryptFn = id (*)(id, SEL, id, id);

bool active = false;
Class cryptoClass = Nil, tableClass = Nil, chatMessageClass = Nil;
SEL decryptSel = nullptr;
CryptFn decryptImp = nullptr;
std::atomic<unsigned> planLogs{0};
// 26.x outlined helpers of the body getter and the previousMessage thunk that 25.11.3
// (iOS 16) inlines: all verify (Ready) or are all placeholders (Absent); a half set stops
// F13 before any hook. On 25.11.3 that code lies inside the verified ranges of
// history.view.decryptable_message_getter and history.table.previous_message, and
// abi.json's guards for the getter are that version's own (decisions "abi:").
const uint16_t kOutlinedGetter[] = {
    gen::kSite_history_abi_getter_self_isa,     gen::kSite_history_abi_getter_record_call,
    gen::kSite_history_abi_getter_cast,         gen::kSite_history_abi_getter_destroy,
    gen::kSite_history_abi_getter_type_a,       gen::kSite_history_abi_getter_type_b,
    gen::kSite_history_abi_getter_body_call,    gen::kSite_history_abi_getter_result_move,
    gen::kSite_history_abi_getter_fallback_type, gen::kSite_history_abi_getter_fallback_call,
    gen::kSite_history_abi_getter_fallback_release, gen::kSite_history_abi_getter_return,
    gen::kSite_history_abi_getter_epilogue,     gen::kSite_history_abi_stub_release_x21};
const uint16_t kOutlinedPrevious[] = {gen::kSite_history_table_previous_message_prologue};
// 25.11.3 only (an added row, a placeholder on 26.x): the TalkTextContentViewModel init
// that builds the bubble's Text config from the body getter. There the cell pass binds a
// model built outside it (device r7: row measured expanded, bubble shows the current
// body), so F13Live shows the earlier versions as a caption (step 5). Absent on 26.x:
// the bubble itself shows them, as before.
const uint16_t kCaption[] = {gen::kSite_history_view_text_config_init};
// The StyledLabel field descriptors the post-cell readback reads through svc.feed_cell
// (abi.json feed_profile.styled_label*). Not verified: no readback (logs reason=unread),
// no caption; F13 itself stays on (26.x installs exactly as before).
const uint16_t kLabel[] = {gen::kSite_feed_profile_fields_styled_label,
                           gen::kSite_feed_profile_fields_styled_label_parser};

bool On() {
    static const char *key = gen::kNodes[NodeIndex("F13")].prefKey;
    return active && Pref(key);
}

std::optional<std::string> Decrypt(int64_t user, const std::string &source) {
    @autoreleasepool {
        @try {
            NSString *input = [[NSString alloc] initWithBytes:source.data() length:source.size() encoding:NSUTF8StringEncoding];
            if (!input || user <= 0) return std::nullopt;
            id result = decryptImp(cryptoClass, decryptSel, @(user), input);
            if (![result isKindOfClass:NSString.class]) return std::nullopt;
            NSData *bytes = [(NSString *)result dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
            if (!bytes.length || bytes.length > 2 * h::kMaxDisplayBytes) return std::nullopt;
            return std::string(static_cast<const char *>(bytes.bytes), bytes.length);
        } @catch (__unused NSException *e) {
            return std::nullopt;
        }
    }
}

std::string_view Column(void *stmt, int column) {
    const sqltext::Api &a = sqltext::Original();
    const unsigned char *text = a.text(stmt, column);
    const int length = text ? a.bytes(stmt, column) : 0;
    return length > 0 ? std::string_view(reinterpret_cast<const char *>(text), size_t(length)) : std::string_view();
}

// svc.sql_text provider for column 18 (message): observe only, never replace.
bool Observe(void *stmt, int column, std::string *) {
    if (column != h::kColMessage || !On()) return false;
    const sqltext::Api &a = sqltext::Original();
    if (!a.readOnly(stmt) || a.count(stmt) != 41) return false;
    const int kind = sqltext::CachedRoomReadKind(a, stmt);  // deep review L3
    if (kind < 0) return false;
    // Review round 2 B5: the row key first, so every way this newer read fails to
    // support a plan drops the plan an earlier read registered for the row.
    const h::RowKey key{kind, a.int64(stmt, h::kColChat), a.int64(stmt, h::kColLog)};
    if (a.int64(stmt, h::kColType) != 1) { if (key.Valid()) f13::Withdraw(key); return false; }
    const std::string_view extra = Column(stmt, h::kColExtra);
    if (extra.empty() || extra.size() > h::kMaxExtraBytes || extra.find("\"modifyHistory\"") == std::string_view::npos) {
        if (key.Valid()) f13::Withdraw(key);
        return false;
    }
    const std::string_view raw = Column(stmt, h::kColMessage);
    const int64_t user = a.int64(stmt, h::kColUser);
    const uint64_t history = h::HistorySignature(extra);
    if (!key.Valid() || raw.empty() || f13::Planned(key, raw, history)) return false;
    std::vector<h::Revision> stored;
    const bool haveStore = revisions::Load(key, &stored);
    const h::TextCipher decrypt = [&](const std::string &s) { return Decrypt(user, s); };
    h::ParseStatus status;
    std::optional<h::LivePlan> plan = h::PlanDisplay({kind, 1, user, extra, raw}, haveStore ? &stored : nullptr,
                                                     decrypt, &status);
    if (!plan) {
        f13::Withdraw(key);  // B5: this read cannot support an earlier plan
        if (status != h::ParseStatus::Ok && status != h::ParseStatus::NoHistory)
            LogOnce("F13.parse", {{"f", "F13"}, {"ev", "expand"}, {"ok", false}, {"reason", "history_json"}});
        return false;
    }
    if (plan->merge.forgetStored) revisions::Forget(key);
    if (!plan->merge.toRecord.empty()) revisions::Record(key, plan->merge.toRecord);
    const unsigned count = unsigned(plan->merge.entries.size());
    f13::RegisterDisplay(key, std::move(plan->current), std::move(plan->display), count, std::string(raw), false,
                         history);
    if (planLogs.fetch_add(1, std::memory_order_relaxed) < 32)  // counts only (C7)
        Log({{"f", "F13"}, {"ev", "expand"}, {"ok", true}, {"state", kind}, {"count", count},
             {"status", int(plan->merge.added + plan->merge.filled)}});
    return false;  // the app keeps its bytes
}

using f13::Identity;
std::optional<Identity> IdentityOf(id model) {
    if (![model isKindOfClass:chatMessageClass]) return std::nullopt;
    Identity out;
    int32_t kind = -1;
    void *text = KTCV2F13RecordIdentity((__bridge const void *)model, &kind, &out.key.chat, &out.key.log);
    if (!text) return std::nullopt;
    NSString *message = (__bridge_transfer NSString *)text;
    NSData *bytes = [message dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    out.key.kind = kind;
    if (!bytes.length || !out.key.Valid()) return std::nullopt;
    out.stored.assign(static_cast<const char *>(bytes.bytes), bytes.length);
    return out;
}

void StoreFailed(int stage, int rc) {
    Log({{"f", "F13"}, {"ev", "store"}, {"ok", false}, {"state", stage}, {"status", rc}});
}

const char *Resolve() {
    const Site &decrypt = gen::kSites[gen::kSite_history_crypto_decrypt];
    cryptoClass = objc_lookUpClass(decrypt.cls);
    decryptSel = sel_registerName(decrypt.selector);
    Method dm = cryptoClass ? class_getClassMethod(cryptoClass, decryptSel) : nullptr;
    if (!dm) return "crypto";
    decryptImp = reinterpret_cast<CryptFn>(method_getImplementation(dm));
    const Site &previous = gen::kSites[gen::kSite_history_table_previous_message];
    tableClass = objc_lookUpClass(previous.cls);
    // The model class whose `record` the Mirror sites pin (history.fields.chat_message).
    chatMessageClass = objc_lookUpClass("_TtC11TalkAppBase11ChatMessage");
    if (!tableClass || !chatMessageClass) return "classes";
    return nullptr;
}
}  // namespace

namespace ktcv2::f13 {
bool On() { return ::On(); }
std::optional<std::string> Decrypt(int64_t user, const std::string &source) { return ::Decrypt(user, source); }
std::optional<Identity> IdentityOf(id model) { return ::IdentityOf(model); }
Class RoomTableClass() { return tableClass; }
}  // namespace ktcv2::f13

extern "C" ktcv2::InstallOutcome KTCV2Install_F13(void) {
    using namespace ktcv2;
    const Node &node = gen::kNodes[NodeIndex("F13")];
    for (uint16_t i = 0; i < node.siteCount; ++i) {
        const char *why = nullptr;
        if (!VerifySite(node.sites[i], &why)) return {false, why};
    }
    const char *variantWhy = nullptr;
    if (CheckVariant(kOutlinedGetter, sizeof(kOutlinedGetter) / sizeof(kOutlinedGetter[0]), &variantWhy) ==
            VariantState::Bad ||
        CheckVariant(kOutlinedPrevious, 1, &variantWhy) == VariantState::Bad)
        return {false, variantWhy};
    const VariantState captionState = CheckVariant(kCaption, 1, &variantWhy);
    if (captionState == VariantState::Bad) return {false, variantWhy};
    const bool labelReadable = CheckVariant(kLabel, 2, nullptr) == VariantState::Ready;
    if (const char *why = Resolve()) return {false, why};
    // The store opens lazily if the switch is on (or turned on during this run). OFF never
    // removes the saved revisions (full audit #6: user data is kept).
    revisions::Configure(true, &StoreFailed);
    // Display needs the presentation route; without it nothing is shown (C2).
    if (const InstallOutcome live = f13::InstallLive(labelReadable, captionState == VariantState::Ready); !live.ok)
        return live;
    active = true;
    const InstallOutcome r = sqltext::RegisterText("F13", h::kColMessage, &Observe);
    if (!r.ok) active = false;  // switch reads as OFF: every getter stays native
    return r;
}
