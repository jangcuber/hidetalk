// Deep review L3 (2026-12-04): the room-read shape check (h::RoomReadKind: SQL
// tokenizing and 41 column names) for the statement a text provider is called on,
// remembered per thread for the last statement and its SQL text. The app reads the
// text and the bytes of a column (two provider calls per row) and many rows per
// statement; the shape is a function of the SQL alone. Observation only (C9 unchanged).
#pragma once
#include <string>
#include "SqlText.h"
#include "../../core/history_guard.hpp"

namespace ktcv2 { namespace sqltext {

inline int CachedRoomReadKind(const Api &a, void *stmt) {
    thread_local const void *lastStmt = nullptr;
    thread_local std::string lastSql;
    thread_local int lastKind = -1;
    const char *sql = a.sql(stmt);
    if (!sql) return -1;
    if (stmt == lastStmt && lastSql == sql) return lastKind;  // a reused address with other SQL is re-read
    const char *names[41];
    for (int i = 0; i < 41; ++i) names[i] = a.name(stmt, i);
    const int kind = core::history::RoomReadKind(sql, true, 41, names);
    lastStmt = stmt;
    lastSql = sql;
    lastKind = kind;
    return kind;
}

}}  // namespace ktcv2::sqltext
