/*
** Why: SQLite's own Windows and Unix file layers take operating system locks
** and flush through the operating system, which programs need when more than
** one process opens a file. The sqlite kit compiles SQLite without them.
**
** What: mk_sqlite_layer, which returns SQLite's default file layer for the
** target, taken from the sqlite kit's amalgamation.
**
** How: every function of the amalgamation is static here, so the compiler
** keeps only what the file layer reaches and no name clashes with the sqlite
** kit's copy. The layer shares no state with that copy by itself. host.c gives
** it that copy's mutexes, allocator and log, so there is one of each, and
** memory that one side allocates may be freed by the other.
*/
#define SQLITE_API static
#define SQLITE_EXTERN

/* The options of the sqlite kit that change what the file layer does. */
#define SQLITE_THREADSAFE 2
#define SQLITE_TEMP_STORE 3
#define SQLITE_DEFAULT_MEMSTATUS 0
#define SQLITE_WITHOUT_MSIZE 1
#define SQLITE_DISABLE_INTRINSIC 1
#define SQLITE_OMIT_LOCALTIME 1
#define SQLITE_OMIT_SEH 1

/* Nothing here may start a second SQLite or pick mutexes of its own. */
#define SQLITE_OMIT_AUTOINIT 1
#define SQLITE_MUTEX_NOOP 1
#define SQLITE_OMIT_LOAD_EXTENSION 1

#if defined(__linux__)
/* What SQLite's configure script finds on glibc. */
#define HAVE_FCHMOD 1
#define HAVE_FCHOWN 1
#define HAVE_FDATASYNC 1
#define HAVE_LSTAT 1
#define HAVE_MREMAP 1
#define HAVE_NANOSLEEP 1
#define HAVE_READLINK 1
#endif

#include "sqlite3.c"

extern const sqlite3_mutex_methods mk_sqlite_host_mutex;
extern const sqlite3_mem_methods mk_sqlite_host_memory;
extern void mk_sqlite_host_log(void *unused, int code, const char *message);

/* Runs once, under host.c's guard. Returns null when memory runs out. */
const sqlite3_vfs *mk_sqlite_layer(void) {
  sqlite3GlobalConfig.bCoreMutex = 1;
  sqlite3GlobalConfig.mutex = mk_sqlite_host_mutex;
  sqlite3GlobalConfig.m = mk_sqlite_host_memory;
  sqlite3GlobalConfig.xLog = mk_sqlite_host_log;
  if (sqlite3MutexInit() != SQLITE_OK || sqlite3MallocInit() != SQLITE_OK ||
      sqlite3_os_init() != SQLITE_OK) {
    return 0;
  }
  return sqlite3_vfs_find(0);
}
