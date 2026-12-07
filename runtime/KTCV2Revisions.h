// runtime/store: the tweak-owned revision store (SPEC F13 EX-HIS1, C9).
// A separate SQLite file in the app's Library/Application Support/
// KakaoTalkCustomizer/MessageRevisions.sqlite, opened through the system
// libsqlite3 (never SQLCipher, never KakaoTalk's databases). Rows keep the native
// modifyHistory item as stored (ciphertext stays ciphertext). A temporary SQLite error
// (busy, full disk, I/O) keeps pending revisions and retries; a corrupt file is moved
// aside once; other errors (or 8 temporary ones in a row) disable the store for the
// process, and callers then behave as with native data only (edge review O2).
#pragma once
#include <vector>
#include "../core/history_guard.hpp"
#include "../core/history_json.hpp"

namespace ktcv2 { namespace revisions {

// Called once at install with the switch value. OFF closes the store and keeps the
// file (full audit #6); ON allows a lazy open. The sink
// receives (stage, sqlite rc) once when the store disables itself. `path` is for
// host tests only (nullptr = the app's Application Support file).
using FailureSink = void (*)(int stage, int rc);
void Configure(bool enabled, FailureSink onFailure = nullptr, const char *path = nullptr);
bool Enabled();
// Stored revisions of one row (ascending). false: store unavailable.
bool Load(const core::history::RowKey &key, std::vector<core::history::Revision> *out);
// INSERT OR IGNORE of revisions the store does not have yet. They are visible to Load at
// once and written shortly after on a serial queue, all pending rows in one transaction
// (deep review M3: no commit inside the app's SQL read).
void Record(const core::history::RowKey &key, const std::vector<core::history::Revision> &revisions);
// Writes pending revisions now (Configure also does this before closing the store).
void Flush();
// Drops every revision of one row (its stored revision 0 belongs to another message).
void Forget(const core::history::RowKey &key);

}}  // namespace ktcv2::revisions
