// Why: Linux system call numbers differ between x86_64 and aarch64, so
// portable Linux system call callers need both architecture tables and the
// active target's selection.
//
// What: Nr, NrX64, NrA64 and Nrs.
//
// How: pure value table; Target.arch is constant per build so Nrs resolves to
// the target's table at compile time.

/// Linux system call numbers for one architecture.
export struct Nr {
    export read: uint
    export write: uint
    export openat: uint
    export close: uint
    export fstat: uint
    export lseek: uint
    export pread64: uint
    export pwrite64: uint
    export ioctl: uint
    export fcntl: uint
    export dup3: uint
    export pipe2: uint
    export memfd_create: uint
    export mmap: uint
    export munmap: uint
    export mprotect: uint
    export madvise: uint
    export getpid: uint
    export gettid: uint
    export getuid: uint
    export geteuid: uint
    export getgid: uint
    export getegid: uint
    export clone3: uint
    export execve: uint
    export exit: uint
    export exit_group: uint
    export wait4: uint
    export waitid: uint
    export kill: uint
    export tgkill: uint
    export sched_yield: uint
    export sched_getaffinity: uint
    export futex: uint
    export clock_gettime: uint
    export nanosleep: uint
    export fsync: uint
    export fdatasync: uint
    export ftruncate: uint
    export mkdirat: uint
    export unlinkat: uint
    export renameat2: uint
    export symlinkat: uint
    export readlinkat: uint
    export fchmodat: uint
    export faccessat2: uint
    export openat2: uint
    export close_range: uint
    export getcwd: uint
    export chdir: uint
    export getdents64: uint
    export statx: uint
    export fstatfs: uint
    export socket: uint
    export socketpair: uint
    export bind: uint
    export listen: uint
    export accept4: uint
    export connect: uint
    export sendto: uint
    export recvfrom: uint
    export shutdown: uint
    export getsockname: uint
    export getpeername: uint
    export setsockopt: uint
    export getsockopt: uint
    export epoll_create1: uint
    export epoll_ctl: uint
    export epoll_pwait: uint
    export epoll_pwait2: uint
    export eventfd2: uint
    export ppoll: uint
    export getrandom: uint
    export prlimit64: uint
    export rt_sigaction: uint
    export rt_sigprocmask: uint
    export pidfd_open: uint
    export pidfd_send_signal: uint
    export copy_file_range: uint
}

/// Linux x86_64 system call numbers.
export const NrX64: Nr = Nr(
    read: 0, write: 1, openat: 257, close: 3, fstat: 5, lseek: 8, pread64: 17, pwrite64: 18,
    ioctl: 16, fcntl: 72, dup3: 292, pipe2: 293, memfd_create: 319, mmap: 9, munmap: 11,
    mprotect: 10, madvise: 28, getpid: 39, gettid: 186, getuid: 102, geteuid: 107, getgid: 104,
    getegid: 108, clone3: 435, execve: 59, exit: 60, exit_group: 231, wait4: 61, waitid: 247,
    kill: 62, tgkill: 234, sched_yield: 24, sched_getaffinity: 204, futex: 202,
    clock_gettime: 228, nanosleep: 35, fsync: 74, fdatasync: 75, ftruncate: 77, mkdirat: 258,
    unlinkat: 263, renameat2: 316, symlinkat: 266, readlinkat: 267, fchmodat: 268,
    faccessat2: 439, openat2: 437, close_range: 436, getcwd: 79, chdir: 80, getdents64: 217,
    statx: 332, fstatfs: 138, socket: 41, socketpair: 53, bind: 49, listen: 50, accept4: 288,
    connect: 42, sendto: 44, recvfrom: 45, shutdown: 48, getsockname: 51, getpeername: 52,
    setsockopt: 54, getsockopt: 55, epoll_create1: 291, epoll_ctl: 233, epoll_pwait: 281,
    epoll_pwait2: 441, eventfd2: 290, ppoll: 271, getrandom: 318, prlimit64: 302,
    rt_sigaction: 13, rt_sigprocmask: 14, pidfd_open: 434, pidfd_send_signal: 424,
    copy_file_range: 326,
)

/// Linux aarch64 system call numbers (`asm-generic/unistd.h`).
export const NrA64: Nr = Nr(
    read: 63, write: 64, openat: 56, close: 57, fstat: 80, lseek: 62, pread64: 67, pwrite64: 68,
    ioctl: 29, fcntl: 25, dup3: 24, pipe2: 59, memfd_create: 279, mmap: 222, munmap: 215,
    mprotect: 226, madvise: 233, getpid: 172, gettid: 178, getuid: 174, geteuid: 175, getgid: 176,
    getegid: 177, clone3: 435, execve: 221, exit: 93, exit_group: 94, wait4: 260, waitid: 95,
    kill: 129, tgkill: 131, sched_yield: 124, sched_getaffinity: 123, futex: 98,
    clock_gettime: 113, nanosleep: 101, fsync: 82, fdatasync: 83, ftruncate: 46, mkdirat: 34,
    unlinkat: 35, renameat2: 276, symlinkat: 36, readlinkat: 78, fchmodat: 53,
    faccessat2: 439, openat2: 437, close_range: 436, getcwd: 17, chdir: 49, getdents64: 61,
    statx: 291, fstatfs: 44, socket: 198, socketpair: 199, bind: 200, listen: 201, accept4: 242,
    connect: 203, sendto: 206, recvfrom: 207, shutdown: 210, getsockname: 204, getpeername: 205,
    setsockopt: 208, getsockopt: 209, epoll_create1: 20, epoll_ctl: 21, epoll_pwait: 22,
    epoll_pwait2: 441, eventfd2: 19, ppoll: 73, getrandom: 278, prlimit64: 261,
    rt_sigaction: 134, rt_sigprocmask: 135, pidfd_open: 434, pidfd_send_signal: 424,
    copy_file_range: 285,
)

/// System call numbers for the target being built (`NrA64` on `aarch64-linux`,
/// `NrX64` on `x86_64-linux`).
export const Nrs: Nr = if Target.arch == .Arm64 { NrA64 } else { NrX64 }
