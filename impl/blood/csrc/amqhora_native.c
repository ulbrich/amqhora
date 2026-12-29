// The C side of the Blood library: SQLite through a small, flat interface
// that Blood's FFI can call (handles as 64-bit integers, buffers as pointer
// and length), plus the system clock and random bytes.
//
// Every function here is a thin wrapper. The rules of the format live in the
// Blood code; nothing here decides anything about a container.

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <dirent.h>
#include <stdio.h>
#include <limits.h>
#if defined(__APPLE__)
#include <sys/random.h>
#endif

#include "sqlite3.h"

#define DB(h) ((sqlite3 *)(uintptr_t)(h))
#define ST(h) ((sqlite3_stmt *)(uintptr_t)(h))

// A copy of the bytes with a terminating zero, for the SQLite calls that
// want one. NULL when out of memory.
static char *zcopy(const uint8_t *p, size_t n) {
    char *z = malloc(n + 1);
    if (z == NULL) return NULL;
    if (n > 0) memcpy(z, p, n);
    z[n] = 0;
    return z;
}

// out[0]: the connection, set even when opening fails (close it then).
int32_t amq_open(const uint8_t *path, size_t path_len, int32_t flags, uint64_t *out, size_t out_len) {
    if (out_len < 1) return SQLITE_MISUSE;
    char *z = zcopy(path, path_len);
    if (z == NULL) return SQLITE_NOMEM;
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(z, &db, flags, NULL);
    free(z);
    out[0] = (uint64_t)(uintptr_t)db;
    if (db != NULL) sqlite3_extended_result_codes(db, 1);
    return rc;
}

int32_t amq_close(uint64_t db) { return sqlite3_close_v2(DB(db)); }

int32_t amq_errcode(uint64_t db) { return sqlite3_extended_errcode(DB(db)); }

// The length of the connection's last error message.
uint64_t amq_errmsg_len(uint64_t db) {
    const char *m = sqlite3_errmsg(DB(db));
    return m == NULL ? 0 : strlen(m);
}

void amq_errmsg(uint64_t db, uint8_t *buf, size_t len) {
    const char *m = sqlite3_errmsg(DB(db));
    size_t n = m == NULL ? 0 : strlen(m);
    if (n > len) n = len;
    if (n > 0) memcpy(buf, m, n);
}

int32_t amq_exec(uint64_t db, const uint8_t *sql, size_t len) {
    char *z = zcopy(sql, len);
    if (z == NULL) return SQLITE_NOMEM;
    int rc = sqlite3_exec(DB(db), z, NULL, NULL, NULL);
    free(z);
    return rc;
}

// Prepares the first statement of sql[start..]. out[0]: the statement (0 for
// none, when only white space or comments are left); out[1]: the offset of
// the rest.
int32_t amq_prepare(uint64_t db, const uint8_t *sql, size_t len, uint64_t start, int32_t persistent,
                    uint64_t *out, size_t out_len) {
    if (out_len < 2 || start > len) return SQLITE_MISUSE;
    sqlite3_stmt *st = NULL;
    const char *tail = NULL;
    const char *base = (const char *)sql;
    int rc = sqlite3_prepare_v3(DB(db), base + start, (int)(len - start),
                                persistent ? SQLITE_PREPARE_PERSISTENT : 0, &st, &tail);
    out[0] = (uint64_t)(uintptr_t)st;
    out[1] = tail == NULL ? len : (uint64_t)(tail - base);
    return rc;
}

int32_t amq_step(uint64_t st) { return sqlite3_step(ST(st)); }
int32_t amq_reset(uint64_t st) { return sqlite3_reset(ST(st)); }
int32_t amq_finalize(uint64_t st) { return sqlite3_finalize(ST(st)); }
int32_t amq_clear_bindings(uint64_t st) { return sqlite3_clear_bindings(ST(st)); }
int32_t amq_bind_count(uint64_t st) { return sqlite3_bind_parameter_count(ST(st)); }
int32_t amq_stmt_readonly(uint64_t st) { return sqlite3_stmt_readonly(ST(st)); }

int32_t amq_bind_null(uint64_t st, int32_t i) { return sqlite3_bind_null(ST(st), i); }
int32_t amq_bind_int64(uint64_t st, int32_t i, int64_t v) { return sqlite3_bind_int64(ST(st), i, v); }
int32_t amq_bind_double(uint64_t st, int32_t i, double v) { return sqlite3_bind_double(ST(st), i, v); }

int32_t amq_bind_text(uint64_t st, int32_t i, const uint8_t *p, size_t n) {
    return sqlite3_bind_text64(ST(st), i, n == 0 ? "" : (const char *)p, n, SQLITE_TRANSIENT, SQLITE_UTF8);
}

int32_t amq_bind_blob(uint64_t st, int32_t i, const uint8_t *p, size_t n) {
    if (n == 0) return sqlite3_bind_zeroblob(ST(st), i, 0);
    return sqlite3_bind_blob64(ST(st), i, p, n, SQLITE_TRANSIENT);
}

int32_t amq_column_count(uint64_t st) { return sqlite3_column_count(ST(st)); }
int32_t amq_column_type(uint64_t st, int32_t i) { return sqlite3_column_type(ST(st), i); }
int64_t amq_column_int64(uint64_t st, int32_t i) { return sqlite3_column_int64(ST(st), i); }
double amq_column_double(uint64_t st, int32_t i) { return sqlite3_column_double(ST(st), i); }

// The length of column i, as text (as_text != 0) or as a blob. Call it before
// amq_column_copy, with the same as_text.
uint64_t amq_column_len(uint64_t st, int32_t i, int32_t as_text) {
    if (as_text) (void)sqlite3_column_text(ST(st), i);
    else (void)sqlite3_column_blob(ST(st), i);
    return (uint64_t)sqlite3_column_bytes(ST(st), i);
}

void amq_column_copy(uint64_t st, int32_t i, int32_t as_text, uint8_t *buf, size_t len) {
    const void *p = as_text ? (const void *)sqlite3_column_text(ST(st), i) : sqlite3_column_blob(ST(st), i);
    size_t n = (size_t)sqlite3_column_bytes(ST(st), i);
    if (n > len) n = len;
    if (n > 0 && p != NULL) memcpy(buf, p, n);
}

uint64_t amq_column_name_len(uint64_t st, int32_t i) {
    const char *z = sqlite3_column_name(ST(st), i);
    return z == NULL ? 0 : strlen(z);
}

void amq_column_name(uint64_t st, int32_t i, uint8_t *buf, size_t len) {
    const char *z = sqlite3_column_name(ST(st), i);
    size_t n = z == NULL ? 0 : strlen(z);
    if (n > len) n = len;
    if (n > 0) memcpy(buf, z, n);
}

int64_t amq_changes(uint64_t db) { return sqlite3_changes64(DB(db)); }
int64_t amq_last_insert_rowid(uint64_t db) { return sqlite3_last_insert_rowid(DB(db)); }
int32_t amq_get_autocommit(uint64_t db) { return sqlite3_get_autocommit(DB(db)); }
int32_t amq_busy_timeout(uint64_t db, int32_t ms) { return sqlite3_busy_timeout(DB(db), ms); }
int32_t amq_limit(uint64_t db, int32_t id, int32_t value) { return sqlite3_limit(DB(db), id, value); }
void amq_interrupt(uint64_t db) { sqlite3_interrupt(DB(db)); }

// sqlite3_db_config for the options that take an int and report it back.
int32_t amq_db_config(uint64_t db, int32_t op, int32_t value) {
    int now = -1;
    int rc = sqlite3_db_config(DB(db), op, value, &now);
    return rc == SQLITE_OK ? now : -1;
}

int32_t amq_libversion_number(void) { return sqlite3_libversion_number(); }

// ---------------------------------------------------------------------------
// The state of one connection that SQLite's callbacks get: the guard of the
// statements of a write's callback, and the busy handler. One allocation per
// connection, so any number of containers can be open, on any threads; the
// Blood side keeps the pointer and switches the guard on and off.

#define CONN(h) ((amq_conn *)(uintptr_t)(h))

typedef struct {
    int on;             // 1 while a statement of a write's callback is compiled and runs
    uint8_t *tables;    // the ordinary tables and views of main: each a 4-byte little-endian length,
                        // a kind (0 a table, 1 a view), then the name
    size_t tables_len;
    int64_t limit_ns;   // how long the busy handler waits in all
    int64_t since;
} amq_conn;

// Whether t is one of the names of the given kind (0 an ordinary table, 1 a
// view) the guard was given. Names are length-prefixed, so no byte inside a
// name can split it into two.
static int conn_has_name(const amq_conn *g, const char *t, uint8_t kind) {
    if (g->tables == NULL || t == NULL) return 0;
    size_t n = strlen(t);
    size_t at = 0;
    while (at + 5 <= g->tables_len) {
        size_t len = (size_t)g->tables[at] | (size_t)g->tables[at + 1] << 8 | (size_t)g->tables[at + 2] << 16 |
                     (size_t)g->tables[at + 3] << 24;
        uint8_t k = g->tables[at + 4];
        at += 5;
        if (len > g->tables_len - at) return 0;
        if (k == kind && len == n && memcmp(g->tables + at, t, n) == 0) return 1;
        at += len;
    }
    return 0;
}

static int conn_has_table(const amq_conn *g, const char *t) { return conn_has_name(g, t, 0); }

// The search index, which a callback may neither read nor write (R12: the
// library trusts cache_search only if it wrote it).
static int search_table(const char *t) { return strcmp(t, "cache_search") == 0 || strncmp(t, "cache_search_", 13) == 0; }

// Whether a callback may read table t of database db: an ordinary table of
// main other than the search index, or the schema. SQLite names no database
// for a table whose columns a statement does not read.
static int readable(const amq_conn *g, const char *db, const char *t) {
    if (t == NULL) return 0;
    return (db == NULL || strcmp(db, "main") == 0) && !search_table(t) &&
           (conn_has_table(g, t) || strcmp(t, "sqlite_master") == 0 || strcmp(t, "sqlite_schema") == 0);
}

// Whether a callback may write table t of database db: a readable table of
// the app, x_... or cache_... (R12).
static int writable(const amq_conn *g, const char *db, const char *t) {
    return readable(g, db, t) && conn_has_table(g, t) && (strncmp(t, "x_", 2) == 0 || strncmp(t, "cache_", 6) == 0);
}

// SQLite's authorizer: while the guard is on, a statement may read the
// ordinary tables and write only the app's; no virtual table, not even an
// eponymous one such as pragma_table_info, no recursive query, no PRAGMA,
// ATTACH, transaction, savepoint or change to the schema. Every library draws
// this line. SQLite asks it when it compiles a statement; off, it allows all.
static int app_authorizer(void *arg, int action, const char *a, const char *b, const char *db,
                          const char *inner) {
    (void)b;
    amq_conn *g = (amq_conn *)arg;
    if (!g->on) return SQLITE_OK;
    int allowed;
    switch (action) {
    case SQLITE_SELECT:
    case SQLITE_FUNCTION:
        allowed = 1;
        break;
    case SQLITE_READ:
        // inner names the inner-most trigger or view the read comes from: a
        // statement that reads a view but none of its columns, as SELECT
        // count(*) FROM v, shows SQLite's authorizer only the tables below it
        allowed = readable(g, db, a) && !conn_has_name(g, inner, 1);
        break;
    case SQLITE_INSERT:
    case SQLITE_UPDATE:
    case SQLITE_DELETE:
        allowed = writable(g, db, a);
        break;
    default:
        allowed = 0;
    }
    return allowed ? SQLITE_OK : SQLITE_DENY;
}

// A busy handler that waits in short steps, up to the limit: 20 us, doubling
// to 1 ms. SQLite's own handler sleeps 1 to 100 ms at a time, so a write
// that collides with another connection's waited milliseconds for a lock
// held for microseconds.
static int busy_wait(void *arg, int count) {
    amq_conn *b = (amq_conn *)arg;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    int64_t t = (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
    if (count == 0) b->since = t;
    else if (t - b->since >= b->limit_ns) return 0;
    int shift = count < 0 ? 0 : (count > 6 ? 6 : count);
    int64_t us = (int64_t)20 << shift;
    if (us > 1000) us = 1000;
    struct timespec d = {0, (long)(us * 1000)};
    nanosleep(&d, NULL);
    return 1;
}

// Gives a connection its state: the guard, off, and the busy handler with a
// limit of busy_ms. The state, or 0 when out of memory (nothing installed).
uint64_t amq_conn_install(uint64_t db, int32_t busy_ms) {
    amq_conn *g = calloc(1, sizeof *g);
    if (g == NULL) return 0;
    g->limit_ns = (int64_t)busy_ms * 1000000;
    if (sqlite3_set_authorizer(DB(db), app_authorizer, g) != SQLITE_OK ||
        sqlite3_busy_handler(DB(db), busy_wait, g) != SQLITE_OK) {
        sqlite3_set_authorizer(DB(db), NULL, NULL);
        sqlite3_busy_handler(DB(db), NULL, NULL);
        free(g);
        return 0;
    }
    return (uint64_t)(uintptr_t)g;
}

// Takes the state off the connection and frees it; before the connection closes.
void amq_conn_release(uint64_t db, uint64_t conn) {
    if (conn == 0) return;
    sqlite3_set_authorizer(DB(db), NULL, NULL);
    sqlite3_busy_handler(DB(db), NULL, NULL);
    free(CONN(conn)->tables);
    free(CONN(conn));
}

// Switches the guard on with the ordinary tables and views of main
// (length-prefixed names with their kind, as amq_conn.tables); SQLITE_NOMEM, guard off, when out of memory.
int32_t amq_guard_on(uint64_t conn, const uint8_t *tables, size_t len) {
    amq_conn *g = CONN(conn);
    uint8_t *copy = malloc(len > 0 ? len : 1);
    if (copy == NULL) return SQLITE_NOMEM;
    if (len > 0) memcpy(copy, tables, len);
    free(g->tables);
    g->tables = copy;
    g->tables_len = len;
    g->on = 1;
    return SQLITE_OK;
}

void amq_guard_off(uint64_t conn) { CONN(conn)->on = 0; }

int32_t amq_stmt_isexplain(uint64_t st) { return sqlite3_stmt_isexplain(ST(st)); }

// The length of the name of parameter i (from 1), or -1 for a parameter
// without a name (?); amq_param_name copies it.
int64_t amq_param_name_len(uint64_t st, int32_t i) {
    const char *n = sqlite3_bind_parameter_name(ST(st), i);
    return n == NULL ? -1 : (int64_t)strlen(n);
}

void amq_param_name(uint64_t st, int32_t i, uint8_t *buf, size_t len) {
    const char *n = sqlite3_bind_parameter_name(ST(st), i);
    if (n != NULL && len > 0) memcpy(buf, n, len);
}

// ---------------------------------------------------------------------------
// The system clock and random source.

int64_t amq_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int64_t amq_monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

// Fills buf with random bytes from the operating system; 0 on success.
int32_t amq_random(uint8_t *buf, size_t len) {
    while (len > 0) {
        size_t n = len > 256 ? 256 : len;
        if (getentropy(buf, n) != 0) return errno == 0 ? -1 : errno;
        buf += n;
        len -= n;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Files: syncing, renaming without replacing, and the modes of new files.

// Flushes a file or folder to the disk (a plain fsync); 0 on success.
int32_t amq_fsync_path(const uint8_t *path, size_t len, int32_t is_dir) {
    char *z = zcopy(path, len);
    if (z == NULL) return ENOMEM;
    int fd = open(z, is_dir ? O_RDONLY : O_RDWR);
    free(z);
    if (fd < 0) return errno;
    int rc = fsync(fd) == 0 ? 0 : errno;
    close(fd);
    return rc;
}

// Creates an empty file that must not exist yet (O_EXCL, so also not when
// another process makes it now); 0 or the errno.
int32_t amq_create_new(const uint8_t *path, size_t len) {
    char *z = zcopy(path, len);
    if (z == NULL) return ENOMEM;
    int fd = open(z, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    free(z);
    if (fd < 0) return errno;
    close(fd);
    return 0;
}

// Removes a file; 0, or the errno (ENOENT for one that is not there).
int32_t amq_remove(const uint8_t *path, size_t len) {
    char *z = zcopy(path, len);
    if (z == NULL) return ENOMEM;
    int rc = unlink(z) == 0 ? 0 : errno;
    free(z);
    return rc;
}

// 1 for a folder, 2 for a regular file, 3 for a symbolic link (not
// followed), 4 for anything else, 0 if nothing is there, -errno on error.
int32_t amq_file_kind(const uint8_t *path, size_t len) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    struct stat st;
    int rc = lstat(z, &st);
    free(z);
    if (rc != 0) return errno == ENOENT || errno == ENOTDIR ? 0 : -errno;
    if (S_ISDIR(st.st_mode)) return 1;
    if (S_ISREG(st.st_mode)) return 2;
    if (S_ISLNK(st.st_mode)) return 3;
    return 4;
}

// ---------------------------------------------------------------------------
// Files for export and import. Paths are bytes, so names that are not UTF-8
// pass through; every call returns a value >= 0, or -errno.

// How amq_file_open opens: 0 read; 1 read a listed file (no link followed,
// non-blocking, so a FIFO swapped in does not block); 2 create a new file to
// write (it must not exist); 3 a folder, no link followed.
int64_t amq_file_open(const uint8_t *path, size_t len, int32_t how) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    int flags;
    switch (how) {
    case 0: flags = O_RDONLY; break;
    case 1: flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK; break;
    case 2: flags = O_WRONLY | O_CREAT | O_EXCL; break;
    case 3: flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW; break;
    default: free(z); return -EINVAL;
    }
    int fd = open(z, flags | O_CLOEXEC, 0644);
    free(z);
    return fd < 0 ? -errno : fd;
}

int32_t amq_file_close(int64_t fd) { return close((int)fd) == 0 ? 0 : -errno; }

// Reads up to len bytes at offset at (or at the file's position if at < 0):
// how many, 0 at the end.
int64_t amq_file_read(int64_t fd, uint8_t *buf, size_t len, int64_t at) {
    for (;;) {
        ssize_t n = at < 0 ? read((int)fd, buf, len) : pread((int)fd, buf, len, (off_t)at);
        if (n >= 0) return n;
        if (errno != EINTR) return -errno;
    }
}

// Writes all of buf at offset at, or at the file's position if at < 0.
int32_t amq_file_write(int64_t fd, const uint8_t *buf, size_t len, int64_t at) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = at < 0 ? write((int)fd, buf + done, len - done)
                           : pwrite((int)fd, buf + done, len - done, (off_t)(at + (int64_t)done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        done += (size_t)n;
    }
    return 0;
}

// A plain fsync: on macOS it does not flush the drive's cache (F_FULLFSYNC),
// as for the folder export of the other libraries.
int32_t amq_file_sync(int64_t fd) { return fsync((int)fd) == 0 ? 0 : -errno; }

int32_t amq_file_truncate(int64_t fd, int64_t len) { return ftruncate((int)fd, (off_t)len) == 0 ? 0 : -errno; }

// out: kind (1 folder, 2 file, 3 link, 4 other), size, inode, device,
// access time s, ns.
static void stat_out(const struct stat *st, uint64_t *out, size_t out_len) {
    uint64_t v[6];
    v[0] = S_ISDIR(st->st_mode) ? 1 : S_ISREG(st->st_mode) ? 2 : S_ISLNK(st->st_mode) ? 3 : 4;
    v[1] = (uint64_t)st->st_size;
    v[2] = (uint64_t)st->st_ino;
    v[3] = (uint64_t)st->st_dev;
#if defined(__APPLE__)
    v[4] = (uint64_t)st->st_atimespec.tv_sec;
    v[5] = (uint64_t)st->st_atimespec.tv_nsec;
#else
    v[4] = (uint64_t)st->st_atim.tv_sec;
    v[5] = (uint64_t)st->st_atim.tv_nsec;
#endif
    for (size_t i = 0; i < out_len && i < 6; i++) out[i] = v[i];
}

int32_t amq_file_fstat(int64_t fd, uint64_t *out, size_t out_len) {
    struct stat st;
    if (fstat((int)fd, &st) != 0) return -errno;
    stat_out(&st, out, out_len);
    return 0;
}

// follow: stat, else lstat. 0, -ENOENT if nothing is there.
int32_t amq_path_stat(const uint8_t *path, size_t len, int32_t follow, uint64_t *out, size_t out_len) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    struct stat st;
    int rc = follow ? stat(z, &st) : lstat(z, &st);
    free(z);
    if (rc != 0) return -errno;
    stat_out(&st, out, out_len);
    return 0;
}

int32_t amq_mkdir(const uint8_t *path, size_t len, int32_t mode) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    int rc = mkdir(z, (mode_t)mode) == 0 ? 0 : -errno;
    free(z);
    return rc;
}

int32_t amq_rmdir(const uint8_t *path, size_t len) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    int rc = rmdir(z) == 0 ? 0 : -errno;
    free(z);
    return rc;
}

int32_t amq_rename(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len) {
    char *a = zcopy(from, from_len);
    char *b = zcopy(to, to_len);
    int rc = a == NULL || b == NULL ? -ENOMEM : rename(a, b) == 0 ? 0 : -errno;
    free(a);
    free(b);
    return rc;
}

int32_t amq_symlink(const uint8_t *target, size_t target_len, const uint8_t *path, size_t len) {
    char *a = zcopy(target, target_len);
    char *b = zcopy(path, len);
    int rc = a == NULL || b == NULL ? -ENOMEM : symlink(a, b) == 0 ? 0 : -errno;
    free(a);
    free(b);
    return rc;
}

// Removes what is at path, a folder with everything in it; links are removed,
// never followed. 0 also when nothing is there.
static int remove_tree(const char *z) {
    struct stat st;
    if (lstat(z, &st) != 0) return errno == ENOENT ? 0 : -errno;
    if (!S_ISDIR(st.st_mode)) return unlink(z) == 0 || errno == ENOENT ? 0 : -errno;
    DIR *d = opendir(z);
    if (d == NULL) return -errno;
    int rc = 0;
    struct dirent *e;
    size_t zl = strlen(z);
    while (rc == 0 && (e = readdir(d)) != NULL) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        size_t n = zl + 1 + strlen(e->d_name) + 1;
        char *child = malloc(n);
        if (child == NULL) {
            rc = -ENOMEM;
            break;
        }
        snprintf(child, n, "%s/%s", z, e->d_name);
        rc = remove_tree(child);
        free(child);
    }
    closedir(d);
    if (rc != 0) return rc;
    return rmdir(z) == 0 || errno == ENOENT ? 0 : -errno;
}

int32_t amq_remove_tree(const uint8_t *path, size_t len) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    int rc = remove_tree(z);
    free(z);
    return rc;
}

// Makes a new private folder (0700) from a template ending in XXXXXX, written
// back into buf.
int32_t amq_mkdtemp(uint8_t *buf, size_t len) {
    char *z = zcopy(buf, len);
    if (z == NULL) return -ENOMEM;
    int rc = mkdtemp(z) == NULL ? -errno : 0;
    if (rc == 0) memcpy(buf, z, len);
    free(z);
    return rc;
}

// The path with links resolved, into buf: its length (larger than buf_len if
// it does not fit).
int64_t amq_realpath(const uint8_t *path, size_t len, uint8_t *buf, size_t buf_len) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    char *r = realpath(z, NULL);
    free(z);
    if (r == NULL) return -errno;
    size_t n = strlen(r);
    if (n <= buf_len) memcpy(buf, r, n);
    free(r);
    return (int64_t)n;
}

// The names in a folder, each followed by a zero byte, without "." and "..":
// the bytes it takes (larger than buf_len if they do not fit).
int64_t amq_list_dir(const uint8_t *path, size_t len, uint8_t *buf, size_t buf_len) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    DIR *d = opendir(z);
    free(z);
    if (d == NULL) return -errno;
    size_t at = 0;
    struct dirent *e;
    errno = 0;
    while ((e = readdir(d)) != NULL) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        size_t n = strlen(e->d_name) + 1;
        if (at + n <= buf_len) memcpy(buf + at, e->d_name, n);
        at += n;
    }
    int failed = errno;
    closedir(d);
    if (failed != 0) return -failed;
    return (int64_t)at;
}

// Sets a file's modification time; the access time to atime_s, atime_ns.
int32_t amq_set_times(const uint8_t *path, size_t len, int64_t atime_s, int64_t atime_ns, int64_t mtime_s, int64_t mtime_ns) {
    char *z = zcopy(path, len);
    if (z == NULL) return -ENOMEM;
    struct timespec ts[2];
    ts[0].tv_sec = (time_t)atime_s;
    ts[0].tv_nsec = (long)atime_ns;
    ts[1].tv_sec = (time_t)mtime_s;
    ts[1].tv_nsec = (long)mtime_ns;
    int rc = utimensat(AT_FDCWD, z, ts, 0) == 0 ? 0 : -errno;
    free(z);
    return rc;
}

// 1 on Linux with /proc/self/fd, where a listed file opens relative to its
// opened folder.
int32_t amq_proc_fd(void) {
#if defined(__linux__)
    struct stat st;
    return stat("/proc/self/fd", &st) == 0 && S_ISDIR(st.st_mode) ? 1 : 0;
#else
    return 0;
#endif
}

// What an errno is, the same on every system: 1 ENOENT, 2 EEXIST, 3 ELOOP,
// 4 ENOTDIR, 5 EMLINK (a link refused by O_NOFOLLOW on some BSDs), 0 another.
int32_t amq_errno_kind(int32_t e) {
    if (e == ENOENT) return 1;
    if (e == EEXIST) return 2;
    if (e == ELOOP) return 3;
    if (e == ENOTDIR) return 4;
    if (e == EMLINK) return 5;
    return 0;
}
