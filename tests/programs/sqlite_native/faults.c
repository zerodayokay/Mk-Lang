/*
** Why: what a commit leaves behind can be seen only by stopping it at each of
** its file operations, and by a disk that refuses one.
**
** What: faults_install, faults_arm, faults_count and faults_trace: a count and
** a list of the file operations of the "native" layer, and one that ends the
** process or fails.
**
** How: the layer calls the system through a table that xSetSystemCall changes.
** Each wrapper counts itself, acts when its turn has come and calls the
** original. The table has no flush on Linux. There a seccomp filter turns fsync
** and fdatasync into a signal, whose handler does what a wrapper does (x86-64
** only). One thread uses the layer while the faults are armed.
*/
typedef struct sqlite3_vfs sqlite3_vfs;
typedef void (*sqlite3_syscall_ptr)(void);

/* The part of sqlite3.h's structure that every version has had since 3.7.6. */
struct sqlite3_vfs {
  int iVersion, szOsFile, mxPathname;
  sqlite3_vfs *pNext;
  const char *zName;
  void *pAppData;
  void *xOpen, *xDelete, *xAccess, *xFullPathname, *xDlOpen, *xDlError, *xDlSym;
  void *xDlClose, *xRandomness, *xSleep, *xCurrentTime, *xGetLastError;
  void *xCurrentTimeInt64;
  int (*xSetSystemCall)(sqlite3_vfs *, const char *, sqlite3_syscall_ptr);
  sqlite3_syscall_ptr (*xGetSystemCall)(sqlite3_vfs *, const char *);
};

sqlite3_vfs *sqlite3_vfs_find(const char *);

/* What the operation numbered `turn` does. */
enum { NOTHING, END, END_IN_WRITE, FAIL_ONCE, FULL_FROM };

static int action, turn, count;
static char trace[8192];
static int traced;

static void Trace(char op, char file) {
  if (traced < (int)sizeof trace - 3) {
    trace[traced++] = op;
    trace[traced++] = file;
    trace[traced++] = ' ';
  }
}

static void End(void);

/* Counts one operation on a file of kind `file`: d for the database, j for its
** journal, w for its write-ahead log, p for the directory they are in, o for any
** other. Returns whether it must
** fail. FULL_FROM counts and fails writes only. */
static int Step(char op, char file) {
  if (action == FULL_FROM && op != 'W') return 0;
  Trace(op, file);
  count++;
  if (action == NOTHING || count < turn) return 0;
  if (action == FULL_FROM) return 1;
  if (count > turn) return 0;
  if (action == END || (action == END_IN_WRITE && op != 'W')) End();
  return action == FAIL_ONCE;
}

/* Whether the write now counted stops halfway. */
static int Torn(void) { return action == END_IN_WRITE && count == turn; }

static char KindOfName(const char *end, int step) {
  /* end is past the last character, and a character is step bytes. */
  switch (end[-step]) {
    case 'l': return end[-2 * step] == 'a' && end[-3 * step] == 'n' ? 'j' : 'w';
    case 'm': return 'o';
    default: return 'd';
  }
}

#define FILES 64
static struct { long long handle; char kind; } files[FILES];

static void Remember(long long handle, char kind) {
  for (int i = 0; i < FILES; i++) {
    if (!files[i].kind) {
      files[i].handle = handle;
      files[i].kind = kind;
      return;
    }
  }
}

static char Kind(long long handle, int forget) {
  for (int i = 0; i < FILES; i++) {
    if (files[i].kind && files[i].handle == handle) {
      char kind = files[i].kind;
      if (forget) files[i].kind = 0;
      return kind;
    }
  }
  return 'o';
}

#if defined(_WIN32)
typedef void *HANDLE;
typedef unsigned long DWORD;
void __stdcall SetLastError(DWORD);
int __stdcall TerminateProcess(HANDLE, unsigned);
#define DISK_FULL 112
#define IO_DEVICE 1117

static void End(void) { TerminateProcess((HANDLE)-1, 9); }

static HANDLE(__stdcall *create)(const unsigned short *, DWORD, DWORD, void *, DWORD, DWORD, HANDLE);
static int(__stdcall *write_file)(HANDLE, const void *, DWORD, DWORD *, void *);
static int(__stdcall *set_end)(HANDLE);
static int(__stdcall *flush)(HANDLE);
static int(__stdcall *delete_file)(const unsigned short *);
static int(__stdcall *close_handle)(HANDLE);
static int(__stdcall *lock)(HANDLE, DWORD, DWORD, DWORD, DWORD, void *);
static int(__stdcall *unlock)(HANDLE, DWORD, DWORD, DWORD, void *);

static char KindOfPath(const unsigned short *path) {
  const unsigned short *end = path;
  while (*end) end++;
  return KindOfName((const char *)end, 2);
}

static int Refuse(DWORD code) {
  SetLastError(code);
  return 0;
}

static HANDLE __stdcall Create(const unsigned short *path, DWORD access, DWORD share, void *sa,
                               DWORD how, DWORD flags, HANDLE like) {
  char kind = KindOfPath(path);
  if (Step('C', kind)) {
    Refuse(IO_DEVICE);
    return (HANDLE)-1;
  }
  HANDLE h = create(path, access, share, sa, how, flags, like);
  if (h != (HANDLE)-1) Remember((long long)h, kind);
  return h;
}
static int __stdcall Write(HANDLE h, const void *data, DWORD n, DWORD *done, void *at) {
  if (Step('W', Kind((long long)h, 0))) return Refuse(DISK_FULL);
  if (Torn()) {
    write_file(h, data, n / 2, done, at);
    End();
  }
  return write_file(h, data, n, done, at);
}
static int __stdcall SetEnd(HANDLE h) {
  return Step('T', Kind((long long)h, 0)) ? Refuse(IO_DEVICE) : set_end(h);
}
static int __stdcall Flush(HANDLE h) {
  return Step('F', Kind((long long)h, 0)) ? Refuse(IO_DEVICE) : flush(h);
}
static int __stdcall Delete(const unsigned short *path) {
  return Step('D', KindOfPath(path)) ? Refuse(IO_DEVICE) : delete_file(path);
}
/* A close, a lock and an unlock do not fail by themselves, so only END counts
** them. */
static int __stdcall Close(HANDLE h) {
  if (action == END) Step('X', Kind((long long)h, 0));
  Kind((long long)h, 1);
  return close_handle(h);
}
static int __stdcall Lock(HANDLE h, DWORD a, DWORD b, DWORD c, DWORD d, void *at) {
  if (action == END) Step('L', Kind((long long)h, 0));
  return lock(h, a, b, c, d, at);
}
static int __stdcall Unlock(HANDLE h, DWORD a, DWORD b, DWORD c, void *at) {
  if (action == END) Step('U', Kind((long long)h, 0));
  return unlock(h, a, b, c, at);
}

#define WRAPS                                                                                 \
  WRAP("CreateFileW", create, Create) WRAP("WriteFile", write_file, Write)                    \
  WRAP("SetEndOfFile", set_end, SetEnd) WRAP("FlushFileBuffers", flush, Flush)                \
  WRAP("DeleteFileW", delete_file, Delete) WRAP("CloseHandle", close_handle, Close)           \
  WRAP("LockFileEx", lock, Lock) WRAP("UnlockFileEx", unlock, Unlock)
#else
int *__errno_location(void);
#define NO_SPACE 28
#define IO_ERROR 5

static void End(void) { __builtin_trap(); }

static int (*open_file)(const char *, int, int);
static long (*write_at)(int, const void *, unsigned long, long);
static int (*truncate_file)(int, long);
static int (*unlink_file)(const char *);
static int (*close_file)(int);

static char KindOfPath(const char *path) {
  const char *end = path;
  while (*end) end++;
  return KindOfName(end, 1);
}

static int Refuse(int code) {
  *__errno_location() = code;
  return -1;
}

static int Open(const char *path, int flags, int mode) {
  char kind = KindOfPath(path);
  /* A commit opens the database's directory for reading only, to flush it. */
  if (kind == 'd' && (flags & 3) == 0) kind = 'p';
  if (Step('C', kind)) return Refuse(IO_ERROR);
  int fd = open_file(path, flags, mode);
  if (fd >= 0) Remember(fd, kind);
  return fd;
}
static long Write(int fd, const void *data, unsigned long n, long at) {
  if (Step('W', Kind(fd, 0))) return Refuse(NO_SPACE);
  if (Torn()) {
    write_at(fd, data, n / 2, at);
    End();
  }
  return write_at(fd, data, n, at);
}
static int Truncate(int fd, long size) {
  return Step('T', Kind(fd, 0)) ? Refuse(IO_ERROR) : truncate_file(fd, size);
}
static int Unlink(const char *path) {
  return Step('D', KindOfPath(path)) ? Refuse(IO_ERROR) : unlink_file(path);
}
static int Close(int fd) {
  if (action == END) Step('X', Kind(fd, 0));
  Kind(fd, 1);
  return close_file(fd);
}

#if defined(__x86_64__)
enum { SIGACTION = 13, SIGRETURN = 15, FSYNC = 74, FDATASYNC = 75, PRCTL = 157, SECCOMP = 317 };
/* The sixth argument of this program's own calls, which the filter lets pass. */
#define OWN 0x5AFEF1A5

static long System(long number, long a, long b, long c, long d) {
  register long r10 __asm__("r10") = d;
  register long r8 __asm__("r8") = 0;
  register long r9 __asm__("r9") = OWN;
  long result;
  __asm__ volatile("syscall"
                   : "=a"(result)
                   : "a"(number), "D"(a), "S"(b), "d"(c), "r"(r10), "r"(r8), "r"(r9)
                   : "rcx", "r11", "memory");
  return result;
}

/* Runs in place of a flush. The interrupted registers hold the call and its
** file, and rax takes the result. */
static void Flush(int signal, void *info, void *context) {
  enum { REGISTERS = 5, RDI = 8, RAX = 13 };
  long *reg = (long *)context + REGISTERS;
  (void)signal, (void)info;
  reg[RAX] = Step('F', Kind(reg[RDI], 0)) ? -IO_ERROR : System(reg[RAX], reg[RDI], 0, 0, 0);
}

void faults_return(void);
__asm__(".text\nfaults_return:\n  mov $15, %eax\n  syscall\n");

static int TrapFlushes(void) {
  enum { SIGSYS = 31, SA_SIGINFO = 4, SA_RESTORER = 0x04000000 };
  static const struct {
    void (*handler)(int, void *, void *);
    unsigned long flags;
    void (*restorer)(void);
    unsigned long mask;
  } on_flush = {Flush, SA_SIGINFO | SA_RESTORER, faults_return, 0};
  /* Classic BPF over struct seccomp_data: the call's number is at 0 and its sixth
  ** argument at 56. A jump skips that many instructions. */
  enum { LOAD = 0x20, IF_EQUAL = 0x15, RETURN = 0x06, ALLOW = 0x7fff0000, TRAP = 0x00030000 };
  static const struct {
    unsigned short code;
    unsigned char yes, no;
    unsigned value;
  } filter[] = {
      {LOAD, 0, 0, 0},  {IF_EQUAL, 1, 0, FSYNC}, {IF_EQUAL, 0, 2, FDATASYNC},
      {LOAD, 0, 0, 56}, {IF_EQUAL, 0, 1, OWN},   {RETURN, 0, 0, ALLOW},
      {RETURN, 0, 0, TRAP},
  };
  static const struct {
    unsigned short count;
    const void *filter;
  } program = {sizeof filter / sizeof filter[0], filter};
  enum { SET_NO_NEW_PRIVS = 38, SET_MODE_FILTER = 1, ALL_THREADS = 1 };
  return System(SIGACTION, SIGSYS, (long)&on_flush, 0, sizeof on_flush.mask) ||
         System(PRCTL, SET_NO_NEW_PRIVS, 1, 0, 0) ||
         System(SECCOMP, SET_MODE_FILTER, ALL_THREADS, (long)&program, 0);
}
#else
static int TrapFlushes(void) { return 0; }
#endif

#define WRAPS                                                                                 \
  WRAP("open", open_file, Open) WRAP("pwrite", write_at, Write)                               \
  WRAP("ftruncate", truncate_file, Truncate) WRAP("unlink", unlink_file, Unlink)              \
  WRAP("close", close_file, Close)
#endif

/* Puts the wrappers in place. Returns 0, or 1 when the layer lacks a call. */
int faults_install(void) {
  sqlite3_vfs *vfs = sqlite3_vfs_find("native");
  if (!vfs) return 1;
#define WRAP(name, original, wrapper)                                     \
  original = (void *)vfs->xGetSystemCall(vfs, name);                      \
  if (!original || vfs->xSetSystemCall(vfs, name, (sqlite3_syscall_ptr)wrapper)) return 1;
  WRAPS
#if defined(_WIN32)
  return 0;
#else
  return TrapFlushes();
#endif
}

void faults_arm(int what, int at) {
  action = what;
  turn = at;
  count = 0;
  traced = 0;
  trace[0] = 0;
}

int faults_count(void) { return count; }

const char *faults_trace(void) {
  trace[traced] = 0;
  return trace;
}
