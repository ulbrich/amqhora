/*
 * A SQLite extension that sets what exqlite cannot: every connection the
 * library opens loads it once, right after sqlite3_open_v2 and before it
 * reads the file. exqlite's NIF has no sqlite3_db_config and no
 * sqlite3_limit, and it builds SQLite with SQLITE_DQS=0. The extension sets,
 * through the routines SQLite hands it:
 *
 *   - SQLITE_DBCONFIG_DEFENSIVE (R10): no writable_schema, no writes to the
 *     shadow tables of a virtual table, no journal_mode = OFF;
 *   - SQLITE_LIMIT_LENGTH 256 MiB and SQLITE_LIMIT_SQL_LENGTH 1 MiB (R10),
 *     as the Go library does;
 *   - double-quoted string literals in DML and DDL, as SQLite's default
 *     build (and so Go's, Rust's and the others') reads them: a write
 *     callback's statement means the same in every library.
 *
 * It registers nothing and stays loaded only as long as the connection.
 * SQLite derives the entry point from the file's name: amqhora_sqlite ->
 * sqlite3_amqhorasqlite_init.
 */

#include "sqlite3ext.h"
SQLITE_EXTENSION_INIT1

#ifdef _WIN32
__declspec(dllexport)
#else
__attribute__((visibility("default")))
#endif
int sqlite3_amqhorasqlite_init(sqlite3 *db, char **error, const sqlite3_api_routines *api) {
  SQLITE_EXTENSION_INIT2(api);
  (void)error;
  static const int on[] = {SQLITE_DBCONFIG_DEFENSIVE, SQLITE_DBCONFIG_DQS_DML, SQLITE_DBCONFIG_DQS_DDL};
  for (unsigned i = 0; i < sizeof on / sizeof on[0]; i++) {
    int set = 0;
    int rc = sqlite3_db_config(db, on[i], 1, &set);
    if (rc != SQLITE_OK) return rc;
    if (set != 1) return SQLITE_ERROR;
  }
  sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 256 << 20);
  sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 1 << 20);
  return SQLITE_OK;
}
