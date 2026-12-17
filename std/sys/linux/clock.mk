// Why: the runtime, timers and std.time need a monotonic clock, a wall clock
// and a blocking sleep without libc.
//
// What: Now (CLOCK_MONOTONIC), WallNow (CLOCK_REALTIME), SleepNanos, and
// ClockInit, which takes the vDSO's clock_gettime at start.
//
// How: Now and WallNow call the vDSO's clock_gettime, which reads the clock
// without entering the kernel, when ClockInit found it (VdsoClock, from the
// AT_SYSINFO_EHDR ImageBounds reads at rt.Init), and make the clock_gettime
// system call otherwise: before rt.Init, in a library (whose start stack
// has no auxiliary vector), when the image does not parse, and for a read
// the vDSO fails. The vDSO function is called on the caller's stack: it
// needs a few hundred bytes at most, and Now runs on task stacks, carrier
// stacks and signal handlers alike. SleepNanos repeats nanosleep with the
// time left after EINTR.

import std.raw

// The clock ids of clock_gettime.
const ClockRealtime: i32 = 0
const ClockMonotonic: i32 = 1

// NanosPerSecond scales a timespec's seconds.
const NanosPerSecond: i64 = 1_000_000_000

// ClockWords holds the address of the vDSO's clock_gettime, 0 until
// ClockInit found one.
struct ClockWords {
    vdso: raw.Atomic[u64]
}

var Clock: ClockWords = ClockWords(vdso: raw.Atomic[u64].New(0))

// ClockInit makes Now and WallNow read the vDSO's clock_gettime in the
// image at ehdr (AT_SYSINFO_EHDR), or the system call when ehdr is 0 or
// VdsoClock finds no such function. ImageBounds calls it at rt.Init.
// O(image bytes); allocates nothing.
ClockInit(ehdr: uint) {
    // Edge: stored at rt.Init, before any task or thread std starts, which
    // load it after their start; a load of 0, before it, makes the system
    // call, which is as right.
    Clock.vdso.Store(u64(VdsoClock(ehdr)))
}

// ClockRead is clock id's reading in nanoseconds: the vDSO's when ClockInit
// found it and it returns 0, else the system call's.
ClockRead(id: i32): i64 {
    var ts: [2]i64 = [0; 2]
    // Edge: as ClockInit's Store; 0 makes the system call.
    var f := Clock.vdso.Load()
    if f != 0 {
        unsafe "f is the vDSO's clock_gettime (VdsoClock), mapped for the process's life, a C function; ts is a timespec" {
            vclock := raw.Read(raw.PtrCast[u64, fn(i32, *i64): i32](raw.OfMut(mut f)))
            if vclock(id, raw.DataMut(mut ts)) == 0 {
                return ts[0] * NanosPerSecond + ts[1]
            }
        }
    }
    unsafe "system call; ts is a timespec" {
        _ = Syscall(
            Nrs().clock_gettime,
            Trunc[uint](i64(id)),
            raw.Addr(raw.DataMut(mut ts)),
            0,
            0,
            0,
            0,
        )
    }
    return ts[0] * NanosPerSecond + ts[1]
}

/// Now is the monotonic clock in nanoseconds since an arbitrary start.
/// O(1); allocates nothing.
export Now(): i64 {
    return ClockRead(ClockMonotonic)
}

/// WallNow is the wall clock in nanoseconds since the Unix epoch (for
/// db.sqlite): clock_gettime(CLOCK_REALTIME). It jumps when the clock is
/// set; Now is the monotonic one. In range of i64 until the year 2262.
/// O(1); allocates nothing.
export WallNow(): i64 {
    return ClockRead(ClockRealtime)
}

/// SleepNanos blocks the calling thread for at least ns nanoseconds
/// (sqlite's xSleep): nanosleep, made again for the
/// time left when a signal interrupts it (EINTR). ns <= 0 returns at once.
/// It blocks a carrier: for std code below the scheduler (a VFS callback),
/// never for a task that can await a timer.
/// O(1) system calls besides the time asleep; allocates nothing.
export SleepNanos(ns: i64) {
    if ns <= 0 {
        return
    }
    var req: [2]i64 = [ns / NanosPerSecond, ns % NanosPerSecond]
    var rem: [2]i64 = [0; 2]
    unsafe "system call; req and rem are timespecs" {
        for {
            r := Syscall(
                Nrs().nanosleep,
                raw.Addr(raw.Data(&req)),
                raw.Addr(raw.DataMut(mut rem)),
                0,
                0,
                0,
                0,
            )
            if r != -4 {
                return
            }
            req = rem
        }
    }
}
