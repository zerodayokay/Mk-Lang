/*
** Why: SQLite's Unix file layer includes the C library's headers, which a build
** for Linux from another system does not have.
**
** What: the glibc types, constants and functions that layer uses on x86_64 and
** aarch64, and nothing else. The standard header names beside this file all
** include it.
**
** How: each declaration has glibc's ABI for the target. The size checks at the
** end stop a build whose layout differs. A name that SQLite starts to use fails
** to compile here.
*/
#ifndef MK_SQLITE_POSIX_H
#define MK_SQLITE_POSIX_H

#if !defined(__linux__)
#error "sqlitenative has a file layer for Windows and Linux only"
#endif

#include <stddef.h>

typedef long ssize_t;
typedef long off_t;
typedef long time_t;
typedef int pid_t;
typedef unsigned int mode_t;
typedef unsigned int uid_t;
typedef unsigned int gid_t;
typedef unsigned long dev_t;
typedef unsigned long ino_t;

struct timespec {
  time_t tv_sec;
  long tv_nsec;
};

struct timeval {
  time_t tv_sec;
  long tv_usec;
};

#if defined(__x86_64__)
struct stat {
  dev_t st_dev;
  ino_t st_ino;
  unsigned long st_nlink;
  mode_t st_mode;
  uid_t st_uid;
  gid_t st_gid;
  int mk_pad0;
  dev_t st_rdev;
  off_t st_size;
  long st_blksize;
  long st_blocks;
  struct timespec st_atim;
  struct timespec st_mtim;
  struct timespec st_ctim;
  long mk_reserved[3];
};
#define MK_STAT_BYTES 144
#define O_NOFOLLOW 0400000
#elif defined(__aarch64__)
struct stat {
  dev_t st_dev;
  ino_t st_ino;
  mode_t st_mode;
  unsigned int st_nlink;
  uid_t st_uid;
  gid_t st_gid;
  dev_t st_rdev;
  unsigned long mk_pad1;
  off_t st_size;
  int st_blksize;
  int mk_pad2;
  long st_blocks;
  struct timespec st_atim;
  struct timespec st_mtim;
  struct timespec st_ctim;
  int mk_reserved[2];
};
#define MK_STAT_BYTES 128
#define O_NOFOLLOW 0100000
#else
#error "sqlitenative has no Unix file layer for this architecture"
#endif

#define st_mtime st_mtim.tv_sec

#define S_IFMT 0170000
#define S_ISDIR(mode) (((mode)&S_IFMT) == 0040000)
#define S_ISREG(mode) (((mode)&S_IFMT) == 0100000)
#define S_ISLNK(mode) (((mode)&S_IFMT) == 0120000)

struct flock {
  short l_type;
  short l_whence;
  off_t l_start;
  off_t l_len;
  pid_t l_pid;
};

#define F_RDLCK 0
#define F_WRLCK 1
#define F_UNLCK 2
#define F_GETFD 1
#define F_SETFD 2
#define F_GETLK 5
#define F_SETLK 6
#define FD_CLOEXEC 1

#define SEEK_SET 0
#define O_RDONLY 0
#define O_RDWR 02
#define O_CREAT 0100
#define O_EXCL 0200
#define O_CLOEXEC 02000000
#define F_OK 0
#define W_OK 2
#define R_OK 4

#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_SHARED 1
#define MAP_FAILED ((void *)-1)
#define MREMAP_MAYMOVE 1
#define _SC_PAGESIZE 30

#define EPERM 1
#define ENOENT 2
#define EINTR 4
#define EIO 5
#define EAGAIN 11
#define EACCES 13
#define EBUSY 16
#define EEXIST 17
#define EISDIR 21
#define ENOSPC 28
#define ERANGE 34
#define ENOLCK 37
#define ETIMEDOUT 110

int *__errno_location(void);
#define errno (*__errno_location())

int access(const char *, int);
int close(int);
int fchmod(int, mode_t);
int fchown(int, uid_t, gid_t);
int fcntl(int, int, ...);
int fdatasync(int);
int fstat(int, struct stat *);
int fsync(int);
int ftruncate(int, off_t);
char *getcwd(char *, size_t);
char *getenv(const char *);
uid_t geteuid(void);
pid_t getpid(void);
int gettimeofday(struct timeval *, void *);
off_t lseek(int, off_t, int);
int lstat(const char *, struct stat *);
int mkdir(const char *, mode_t);
void *mmap(void *, size_t, int, int, int, off_t);
void *mremap(void *, size_t, size_t, int, ...);
int munmap(void *, size_t);
int nanosleep(const struct timespec *, struct timespec *);
int open(const char *, int, ...);
ssize_t pread(int, void *, size_t, off_t);
ssize_t pwrite(int, const void *, size_t, off_t);
ssize_t read(int, void *, size_t);
ssize_t readlink(const char *, char *, size_t);
int rmdir(const char *);
int stat(const char *, struct stat *);
char *strerror(int);
long sysconf(int);
time_t time(time_t *);
int unlink(const char *);
int utimes(const char *, const struct timeval *);
ssize_t write(int, const void *, size_t);

_Static_assert(sizeof(struct stat) == MK_STAT_BYTES, "struct stat");
_Static_assert(sizeof(struct flock) == 32, "struct flock");

#endif
