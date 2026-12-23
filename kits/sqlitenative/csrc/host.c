/*
** Why: the file layer in layer.c is a private copy of code that expects one
** SQLite around it. A second set of mutexes would not exclude the first one's
** threads, and memory from a second allocator could not be freed by the first.
**
** What: the mutexes, allocator and log of the program's SQLite as layer.c takes
** them, and mk_sqlite_native_register, which adds the layer to that SQLite
** under the name "native".
**
** How: this file is compiled against sqlite3.h alone, so every sqlite3_ call
** here reaches the sqlite kit's library.
*/
#include "sqlite3.h"

const sqlite3_vfs *mk_sqlite_layer(void);

static int HostInit(void) { return SQLITE_OK; }
static int HostMemoryInit(void *unused) { return SQLITE_OK; }
static void HostMemoryEnd(void *unused) {}
static int HostSize(void *block) { return (int)sqlite3_msize(block); }
static int HostRoundUp(int bytes) { return (bytes + 7) & ~7; }

const sqlite3_mutex_methods mk_sqlite_host_mutex = {
    HostInit,           HostInit,          sqlite3_mutex_alloc,
    sqlite3_mutex_free, sqlite3_mutex_enter, sqlite3_mutex_try,
    sqlite3_mutex_leave, 0,                 0,
};

const sqlite3_mem_methods mk_sqlite_host_memory = {
    sqlite3_malloc, sqlite3_free,   sqlite3_realloc, HostSize,
    HostRoundUp,    HostMemoryInit, HostMemoryEnd,   0,
};

void mk_sqlite_host_log(void *unused, int code, const char *message) {
  sqlite3_log(code, "%s", message);
}

static sqlite3_vfs native;
static int (*full_pathname)(sqlite3_vfs *, const char *, int, char *);

#if defined(_WIN32)
/* Windows opens a path of at most 259 UTF-16 units, and SQLite adds "-journal"
** to the database's. */
#define MAX_DATABASE_UNITS (259 - 8)

/* Refuses a path whose journal could not be opened. SQLite itself creates the
** database file first and fails afterwards, which leaves an empty file. A path
** with the \\?\ prefix has no such limit. */
static int NativeFullPathname(sqlite3_vfs *vfs, const char *name, int size, char *out) {
  int rc = full_pathname(vfs, name, size, out);
  int units = 0;
  if (rc != SQLITE_OK) {
    return rc;
  }
  if (out[0] == '\\' && out[1] == '\\' && out[2] == '?' && out[3] == '\\') {
    return SQLITE_OK;
  }
  for (const unsigned char *p = (const unsigned char *)out; *p; p++) {
    /* One unit for each first byte, and a second for a four-byte character. */
    units += (*p & 0xC0) != 0x80;
    units += *p >= 0xF0;
  }
  return units > MAX_DATABASE_UNITS ? SQLITE_CANTOPEN : SQLITE_OK;
}
#endif

/* Registers the layer once and returns SQLITE_OK, or SQLITE_NOMEM. The program's
** SQLite must be initialized. Safe from any thread. */
int mk_sqlite_native_register(void) {
  sqlite3_mutex *once = sqlite3_mutex_alloc(SQLITE_MUTEX_STATIC_APP1);
  int rc = SQLITE_OK;
  sqlite3_mutex_enter(once);
  if (!native.zName) {
    const sqlite3_vfs *layer = mk_sqlite_layer();
    if (!layer) {
      rc = SQLITE_NOMEM;
    } else {
      /* A copy, since each SQLite links its registered layers through pNext. */
      native = *layer;
      native.pNext = 0;
      native.zName = "native";
      full_pathname = native.xFullPathname;
#if defined(_WIN32)
      native.xFullPathname = NativeFullPathname;
#endif
      rc = sqlite3_vfs_register(&native, 0);
    }
  }
  sqlite3_mutex_leave(once);
  return rc;
}
