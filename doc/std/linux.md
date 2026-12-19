# std.linux

`std.linux` makes raw Linux system calls: a call number and arguments in, the kernel's result and `errno` out, with no C library in between, on both `x86_64-linux` and `aarch64-linux`. Reach for it when a Linux program needs a system call that std does not wrap. For files, processes, sockets and time, use `std.fs`, `std.proc`, `std.net` and `std.time`, which also work on Windows and under a simulated `Io`.

Read [unsafe code](../reference.md#14-unsafe-and-c) and [per-target modules](../reference.md#per-target-modules) in the reference first.

```mk
// verdict: parse
import std.linux
```

## Contents

- [The main pieces](#the-main-pieces)
- [Targets](#targets)
- [Results and errors](#results-and-errors)
- [Blocking and cost](#blocking-and-cost)
- [Examples](#examples): [make system calls](#make-system-calls), [turn errno into an error](#turn-errno-into-an-error), [choose a module per target](#choose-a-module-per-target)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Make a system call | `Syscall(nr, a0, a1, a2, a3, a4, a5)` or `Syscall0`..`Syscall5` |
| Pick portable call numbers | `Nrs` (or `NrX64` / `NrA64`, values of `Nr`) |
| Tell success from failure | the result's `errno`: 0 on success |
| Pass a buffer or a string | `raw.Addr(raw.StrData(s))` or `raw.Addr(raw.Data(b))` from `std.raw` for bytes the kernel reads; `raw.Addr(raw.DataMut(mut b))` for a buffer it writes |

`Syscall` and `Syscall0`..`Syscall5` are callable only inside an `unsafe "reason" { }` block (E1101): the meaning of each argument, and whether the call is safe, are the system call's. The module that holds the block is listed in the manifest's `unsafe_modules` (E1102, [grants for unsafe code](../packages.md#11-grants-for-unsafe-code)).

The [`noalloc` guarantee](../reference.md#effect-guarantees) covers Mk allocator calls and task storage. It places no limit on memory mappings or other resources a system call can request from the kernel.

## Targets

`std.linux` exists on `x86_64-linux` and `aarch64-linux` only. On any other target, its import is E0202 at the import (`reason: target-selected`), even in code that never runs there.

So a package that also builds for Windows or macOS imports `std.linux` only in a module that its manifest's `targets` select for `linux`. It gives the same module name a non-Linux directory too. The rest of the package imports that module by its one name. `mk check --all-targets` checks that the alternatives export the same API (E0213).

## Results and errors

`Syscall` and `Syscall0`..`Syscall5` return `(r: uint, errno: int)`:

- `r` is the kernel's result as it came back, a `uint`.
- When the result, read as a signed number, is from -4095 to -1, the call failed. Then `errno` is its negation, such as 9 for `EBADF` or 38 for `ENOSYS`, and `r` holds the raw negative value. Otherwise `errno` is 0.

Pass 0 for arguments `Syscall` does not use, or call `Syscall0`..`Syscall5` for the exact arity. Call numbers differ between `x86_64-linux` (`asm/unistd_64.h`) and `aarch64-linux` (`asm-generic/unistd.h`); `Nrs` selects `NrX64` or `NrA64` for the target being built. `errno` values are the kernel's `errno.h` values.

## Blocking and cost

`Syscall` is one `syscall` (`x86_64`) or `svc #0` (`aarch64`) instruction and nothing more. It does not retry on `EINTR`, and it does not suspend the task. A call that blocks, such as a `read` of a pipe, blocks the carrier thread under the task. Run such a call through `runtime.Blocking`, which takes it off the carriers ([blocking foreign calls](runtime.md#blocking-foreign-calls)). `Syscall` allocates nothing and costs the system call itself.

## Examples

The programs are for Linux (`x86_64-linux` or `aarch64-linux`): build them with `mk build --target x86_64-linux` or `mk build --target aarch64-linux`, from any host, and run them on Linux. The first two need a Linux machine to run, so no output is shown for them (and hard-coded numbers there are `x86_64-linux`; portable code uses `linux.Nrs`). The last also builds and runs on Windows.

### Make system calls

```mk
// verdict: parse
import std.linux
import std.raw

const SysWrite: uint = 1
const SysGetpid: uint = 39
const SysClose: uint = 3

export Main(sys: &System): WriteError!void {
    msg := "hello from write(2)\n"
    unsafe "write(1, msg, len) reads len bytes of msg and nothing else" {
        r := linux.Syscall(SysWrite, 1, raw.Addr(raw.StrData(msg)), Cast[uint](msg.Len()), 0, 0, 0)
        if r.errno != 0 {
            try sys.Print("write failed: errno {e}\n", (e: r.errno))
        }
    }
    unsafe "getpid takes no arguments and cannot fail" {
        pid := linux.Syscall(SysGetpid, 0, 0, 0, 0, 0, 0)
        try sys.Print("pid {p}\n", (p: pid.r))
    }
    unsafe "close of a descriptor this program never opened touches nothing" {
        bad := linux.Syscall(SysClose, 9999, 0, 0, 0, 0, 0)
        try sys.Print("close(9999): errno {e}\n", (e: bad.errno)) // 9, EBADF
    }
}
```

- Its package lists the module in `unsafe_modules`, for the `unsafe` blocks and for `std.raw`.
- `raw.Addr(raw.StrData(msg))` passes the string's address as the integer the kernel expects.

### Turn errno into an error

```mk
// verdict: parse
import std.linux

// Errno is a failed system call, with the kernel's error number.
error Errno(code: int)

// Dup duplicates the file descriptor fd with dup(2), and returns the new one.
Dup(fd: uint): Errno!uint {
    unsafe "dup reads only its argument, a descriptor number" {
        r := linux.Syscall(32, fd, 0, 0, 0, 0, 0)
        if r.errno != 0 {
            fail Errno(code: r.errno)
        }
        return r.r
    }
}

// Close closes fd with close(2).
Close(fd: uint): Errno!void {
    unsafe "close ends only the descriptor fd, which this program owns" {
        r := linux.Syscall(3, fd, 0, 0, 0, 0, 0)
        if r.errno != 0 {
            fail Errno(code: r.errno)
        }
    }
}

export Main(sys: &System): Errno|WriteError!void {
    fd := try Dup(1) // a second descriptor for standard output
    try sys.Print("dup(1) = {fd}\n", (fd))
    try Close(fd)
    Close(fd) else e { // closed already
        match e {
            Errno(code) { try sys.Print("second close: errno {code}\n", (code)) }
        }
    }
}
```

- `Errno` carries the number, so a caller can `match` on it as on any error.
- The second `Close` fails, since the descriptor is closed already: `EBADF`, 9.

### Choose a module per target

A package that builds for Linux and Windows names one module, `pid`, with a directory per target:

```mk
// verdict: parse
const Package = pkg.Package(
    name: "sel",
    mk: "0.1",
    bins: [pkg.Bin(name: "sel", root: "src/main", subsystem: "console")],
    targets: [
        pkg.Select(os: "linux", modules: [pkg.Module(name: "pid", dir: "src/pid/linux")]),
        pkg.Select(os: "windows", modules: [pkg.Module(name: "pid", dir: "src/pid/windows")]),
    ],
    unsafe_modules: ["src/pid/linux", "src/pid/windows"],
)
```

`src/pid/linux/pid.mk`, the only file that imports `std.linux`:

```mk
// verdict: parse
import std.linux

// Current is this process's id, from getpid(2).
export Current(): uint {
    unsafe "getpid takes no arguments and cannot fail" {
        return linux.Syscall(39, 0, 0, 0, 0, 0, 0).r
    }
}
```

`src/pid/windows/pid.mk`:

```mk
// verdict: ok
extern GetCurrentProcessId(): u32

// Current is this process's id, from GetCurrentProcessId.
export Current(): uint {
    unsafe "GetCurrentProcessId takes no arguments and cannot fail" {
        return uint(GetCurrentProcessId())
    }
}
```

`src/main/main.mk`, the same on both targets:

```mk
// verdict: parse
import pid

export Main(sys: &System): WriteError!void {
    try sys.Print("pid {p}\n", (p: pid.Current()))
}
```

```text
$ mk run
pid 30956
```

- The output is from Windows; the number differs on every run. `mk check --target x86_64-linux` and `mk check --all-targets` pass for the package as well.
- Without the selection, `import std.linux` anywhere in the package is E0202 on Windows.

## API

<!-- api:begin -->
Stability: Stable.

### `Nr`

```
export struct Nr
```

Linux system call numbers for one architecture.

Fields:

- `read: uint`
- `write: uint`
- `openat: uint`
- `close: uint`
- `fstat: uint`
- `lseek: uint`
- `pread64: uint`
- `pwrite64: uint`
- `ioctl: uint`
- `fcntl: uint`
- `dup3: uint`
- `pipe2: uint`
- `memfd_create: uint`
- `mmap: uint`
- `munmap: uint`
- `mprotect: uint`
- `madvise: uint`
- `getpid: uint`
- `gettid: uint`
- `getuid: uint`
- `geteuid: uint`
- `getgid: uint`
- `getegid: uint`
- `clone3: uint`
- `execve: uint`
- `exit: uint`
- `exit_group: uint`
- `wait4: uint`
- `waitid: uint`
- `kill: uint`
- `tgkill: uint`
- `sched_yield: uint`
- `sched_getaffinity: uint`
- `futex: uint`
- `clock_gettime: uint`
- `nanosleep: uint`
- `fsync: uint`
- `fdatasync: uint`
- `ftruncate: uint`
- `mkdirat: uint`
- `unlinkat: uint`
- `renameat2: uint`
- `symlinkat: uint`
- `readlinkat: uint`
- `fchmodat: uint`
- `faccessat2: uint`
- `openat2: uint`
- `close_range: uint`
- `getcwd: uint`
- `chdir: uint`
- `getdents64: uint`
- `statx: uint`
- `fstatfs: uint`
- `socket: uint`
- `socketpair: uint`
- `bind: uint`
- `listen: uint`
- `accept4: uint`
- `connect: uint`
- `sendto: uint`
- `recvfrom: uint`
- `shutdown: uint`
- `getsockname: uint`
- `getpeername: uint`
- `setsockopt: uint`
- `getsockopt: uint`
- `epoll_create1: uint`
- `epoll_ctl: uint`
- `epoll_pwait: uint`
- `epoll_pwait2: uint`
- `eventfd2: uint`
- `ppoll: uint`
- `getrandom: uint`
- `prlimit64: uint`
- `rt_sigaction: uint`
- `rt_sigprocmask: uint`
- `pidfd_open: uint`
- `pidfd_send_signal: uint`
- `copy_file_range: uint`

### `NrA64`

```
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
```

Linux aarch64 system call numbers (`asm-generic/unistd.h`).

### `NrX64`

```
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
```

Linux x86_64 system call numbers.

### `Nrs`

```
export const Nrs: Nr
```

System call numbers for the target being built (`NrA64` on `aarch64-linux`,
`NrX64` on `x86_64-linux`).

### `Syscall`

```
export Syscall(
    nr: uint,
    a0: uint,
    a1: uint,
    a2: uint,
    a3: uint,
    a4: uint,
    a5: uint,
): (r: uint, errno: int)
```

Makes the Linux system call nr with the arguments a0 to a5, through the
x86_64 `syscall` or aarch64 `svc #0` instruction; pass 0 for arguments the
call does not use. r is the kernel's result as it came back. When that
result, read as a signed number, is from -4095 to -1, the call failed and
errno is its negation (9 for EBADF); otherwise errno is 0. Needs unsafe
(E1101): what each argument means is the call's.

It is one system call and nothing more: no retry on EINTR, and no task
suspension, so a call that blocks blocks the carrier thread under it.
Run such a call through runtime.Blocking, which takes it off the
carriers. O(1) besides the call; allocates nothing.

### `Syscall0`

```
export Syscall0(nr: uint): (r: uint, errno: int)
```

Makes a zero-argument Linux system call (`syscall` on x86_64, `svc #0` on
aarch64). Needs unsafe (E1101).

### `Syscall1`

```
export Syscall1(nr: uint, a0: uint): (r: uint, errno: int)
```

Makes a one-argument Linux system call (`syscall` on x86_64, `svc #0` on
aarch64). Needs unsafe (E1101).

### `Syscall2`

```
export Syscall2(nr: uint, a0: uint, a1: uint): (r: uint, errno: int)
```

Makes a two-argument Linux system call (`syscall` on x86_64, `svc #0` on
aarch64). Needs unsafe (E1101).

### `Syscall3`

```
export Syscall3(nr: uint, a0: uint, a1: uint, a2: uint): (r: uint, errno: int)
```

Makes a three-argument Linux system call (`syscall` on x86_64, `svc #0` on
aarch64). Needs unsafe (E1101).

### `Syscall4`

```
export Syscall4(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint): (r: uint, errno: int)
```

Makes a four-argument Linux system call (`syscall` on x86_64, `svc #0` on
aarch64). Needs unsafe (E1101).

### `Syscall5`

```
export Syscall5(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint, a4: uint): (r: uint, errno: int)
```

Makes a five-argument Linux system call (`syscall` on x86_64, `svc #0` on
aarch64). Needs unsafe (E1101).

<!-- api:end -->
