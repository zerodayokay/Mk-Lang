// Why: in system-libc mode glibc keeps per-thread state (errno, malloc's
// per-thread cache, the stack canary at %fs:0x28) in a thread control block,
// which a bare clone would share with its parent; such threads must come
// from glibc.
//
// What: PthreadStart and PthreadMain, the thread path of system-libc mode,
// PthreadReap and PthreadSlack.
//
// How: every thread is made by glibc's pthread_create on a stack this file
// maps. glibc places its control block and the static TLS at the
// top of the given stack, so the mapping holds PthreadSlack bytes more. The
// thread records its stack in the stack table as ThreadStart's clone path
// does: exactly stack bytes, ending at the page boundary above its first
// frame, with a guard page right below. Joinable threads keep their join
// record on a separate page below the guard. glibc never unmaps a stack it
// was given, so ThreadStart's threads are made joinable too: such a thread
// lists its join record in the dead table when its entry returns, and a
// sweep joins it with pthread_tryjoin_np and unmaps the mapping
// (PthreadReap); without pthread_tryjoin_np they are detached and keep it.

import std.core
import std.raw

// PthreadRec is the new thread's record, in PthreadStart's frame: the
// parent waits on tid (a futex word) for ThreadStart's value, and the
// thread reads the other fields before it publishes tid. reap is the
// join record's address for a ThreadStart thread the dead table reclaims,
// else 0.
struct PthreadRec {
    entry: fn(*u8)
    arg: *u8
    floor: uint
    stack: int
    tid: raw.Atomic[u32]
    reap: uint
}

// PthreadJoinRec is a joinable thread's join record, the first page of its
// mapping: the pthread_t, the join function (pthread_join for
// ThreadStartJoin's, pthread_tryjoin_np for ThreadStart's), the mapping's
// size, and ready, 1 once the parent has written the rest (a reclaimed
// thread waits for it before it lists the record).
struct PthreadJoinRec {
    id: u64
    join: uint
    size: int
    ready: raw.Atomic[u32]
}

// PthreadTryJoin caches pthread_tryjoin_np's address: 0 not yet looked up,
// 1 missing.
struct PthreadTryJoin {
    addr: raw.Atomic[u64]
}

var TryJoin: PthreadTryJoin = PthreadTryJoin(addr: raw.Atomic[u64].New(0))

// EBusy is EBUSY, pthread_tryjoin_np's answer for a thread still running.
const EBusy: i32 = 16

const PthreadDetached: uint = 1

// PthreadSlack is the room above the recorded stack for glibc's thread
// control block, its static TLS and the thread's first frames (glibc
// 2.39 takes a few KiB).
const PthreadSlack: int = 65536

// PthreadStackMin is glibc's PTHREAD_STACK_MIN, the smallest stack
// pthread_attr_setstack takes: 16 KiB on x86_64, 128 KiB on aarch64.
PthreadStackMin(): int {
    return if Target.arch == Arch.Arm64 { 131072 } else { 16384 }
}

// PthreadSym resolves name from the executable's own libc; 0 when missing.
// Closing this reference leaves libc and the address live until exit.
PthreadSym(name: str): uint {
    lib := DlOpen("libc.so.6", 0)
    if lib.err != core.SysErr.None {
        return 0
    }
    h := Trunc[uint](lib.value)
    defer DlClose(h)
    p := DlSymbol(h, name) else return 0
    return raw.Addr(p)
}

// PthreadJoinAddr is pthread_join's address; 0 when missing.
PthreadJoinAddr(): uint {
    return PthreadSym("pthread_join")
}

// PthreadTryJoinAddr is pthread_tryjoin_np's address, looked up once; 0
// when missing.
PthreadTryJoinAddr(): uint {
    // Edge: any thread's Store of the looked-up word; two first callers
    // store the same value.
    var v := TryJoin.addr.Load()
    if v == 0 {
        a := PthreadSym("pthread_tryjoin_np")
        v = if a == 0 { 1 } else { u64(a) }
        TryJoin.addr.Store(v)
    }
    return if v == 1 { 0 } else { Trunc[uint](v) }
}

// PthreadStart is the system-libc branch (stack already checked).
// The detached handle is the thread ID. The joinable handle is its record.
// A detached thread is made joinable with a join record whenever
// pthread_tryjoin_np exists, so the dead table can join it and unmap its
// mapping (PthreadReap).
PthreadStart(entry: fn(*u8), arg: *u8, stack: int, joinable: bool): OsResult {
    join := if joinable { PthreadJoinAddr() } else { PthreadTryJoinAddr() }
    if joinable && join == 0 {
        return Fail(38)
    }
    keep := join != 0
    ps := PageSize()
    (size, prefix, usable) := PthreadLayout(stack, keep, ps)
    total := prefix + usable
    base := Reserve(total, ps)
    if raw.IsNull(base) {
        return FailWith(MapError(12))
    }
    unsafe "the mapping is the new thread's stack for its whole life; the table's slots are the libc functions the entry bound" {
        stack_base := raw.Offset(base, prefix)
        if (keep && !Commit(base, ps)) || !Commit(stack_base, usable) {
            Release(base, total)
            return FailWith(MapError(12))
        }
        _ = StackTable()
        reap := if keep && !joinable { raw.Addr(base) } else { 0 }
        var rec := PthreadRec(
            entry,
            arg,
            floor: raw.Addr(stack_base),
            stack: size,
            tid: raw.Atomic[u32].New(0),
            reap,
        )
        var attr: [8]u64 = [0; 8]
        a := raw.PtrCast[u64, u8](raw.DataMut(mut attr))
        var w := LibcFn(LcAttrInit)
        init := raw.Read(raw.PtrCast[u64, fn(*u8): i32](raw.OfMut(mut w)))
        if init(a) != 0 {
            Release(base, total)
            return Fail(12)
        }
        w = LibcFn(LcAttrSetStack)
        set_stack := raw.Read(raw.PtrCast[u64, fn(*u8, *u8, uint): i32](raw.OfMut(mut w)))
        w = LibcFn(LcAttrSetDetach)
        set_detach := raw.Read(raw.PtrCast[u64, fn(*u8, i32): i32](raw.OfMut(mut w)))
        w = LibcFn(LcAttrDestroy)
        destroy := raw.Read(raw.PtrCast[u64, fn(*u8): i32](raw.OfMut(mut w)))
        var rc := set_stack(a, stack_base, Trunc[uint](usable))
        if rc == 0 && !keep {
            rc = set_detach(a, i32(PthreadDetached))
        }
        var id: u64 = 0
        if rc == 0 {
            w = LibcFn(LcPthreadCreate)
            create := raw.Read(raw.PtrCast[
                u64,
                fn(*u64, *u8, fn(*u8): *u8, *u8): i32,
            ](raw.OfMut(mut w)))
            rc = create(
                raw.OfMut(mut id),
                a,
                PthreadMain,
                raw.PtrCast[PthreadRec, u8](raw.OfMut(mut rec)),
            )
        }
        _ = destroy(a)
        if rc != 0 {
            Release(base, total)
            return Fail(i64(rc))
        }
        // The thread publishes its tid before it runs entry; rec stays in
        // this frame until then.
        tw := raw.Of(&rec.tid)
        for {
            t := (*tw).Load()
            if t != 0 {
                if keep {
                    // The page is the kernel's zeros, so ready reads 0
                    // until the Store below publishes the fields.
                    jr := raw.PtrCast[u8, PthreadJoinRec](base)
                    (*jr).id = id
                    (*jr).join = join
                    (*jr).size = total
                    rw := raw.Of(&(*jr).ready)
                    // Edge: seq_cst; the Store publishes the fields to the
                    // thread's Load in PthreadMain.
                    (*rw).Store(1)
                    _ = Syscall(Nrs().futex, raw.Addr(rw), FutexWakePrivate, 1, 0, 0, 0)
                }
                if joinable {
                    return Ok(Trunc[i64](raw.Addr(base)))
                }
                return Ok(i64(t))
            }
            _ = Syscall(Nrs().futex, raw.Addr(tw), FutexWaitPrivate, 0, 0, 0, 0)
        }
    }
}

// PthreadLayout is PthreadStart's mapping for a stack of stack bytes on
// pages of page bytes: size, the stack rounded up to whole pages (what
// the thread records); prefix, the pages below the stack (a guard page,
// and for a thread with a join record (joinable) the record's page below
// it); usable, the
// stack glibc is given: size and PthreadSlack, at least PthreadStackMin,
// in whole pages.
PthreadLayout(stack: int, joinable: bool, page: int): (size: int, prefix: int, usable: int) {
    size := PageRoundTo(stack, page)
    want := size + PthreadSlack
    usable := PageRoundTo(if want < PthreadStackMin() { PthreadStackMin() } else { want }, page)
    prefix := if joinable { 2 * page } else { page }
    return (size, prefix, usable)
}

PthreadJoin(h: i64) {
    unsafe "h points to the mapped join record of a joinable pthread that has not been joined" {
        base := raw.FromAddr[u8](Trunc[uint](h))
        rec := raw.Read(raw.PtrCast[u8, PthreadJoinRec](base))
        join := raw.FnFromAddr[fn(u64, **u8): i32](rec.join)
        if join(rec.id, raw.Null[*u8]()) == 0 {
            Release(base, rec.size)
        }
    }
}

// PthreadReap is DeadReap in system-libc mode: v is a listed join record;
// pthread_tryjoin_np joins the thread once the kernel has seen it exit, and
// the whole mapping is unmapped then. true when the record is done with:
// joined and unmapped, or refused by anything but EBUSY (the mapping is
// then kept, as glibc may hold it); false while the thread still runs.
PthreadReap(v: uint): bool {
    unsafe "v is a listed join record, written before the thread listed it, at the base of a mapping only this sweep unmaps" {
        rec := raw.FromAddr[PthreadJoinRec](v)
        tryjoin := raw.FnFromAddr[fn(u64, **u8): i32]((*rec).join)
        rc := tryjoin((*rec).id, raw.Null[*u8]())
        if rc == EBusy {
            return false
        }
        if rc == 0 {
            Release(raw.FromAddr[u8](v), (*rec).size)
        }
    }
    return true
}

// PthreadMain is every system-libc thread's start routine. Its stack is
// [lo, hi): hi the page boundary above its own frame (the scheduler's frames
// under it are inside, as on the clone path; above it is glibc's block),
// lo = hi - stack, with the page below lo
// made the guard (the mapping's own guard page when the slack is used up
// exactly). Then the alternate signal stack, the stack table's entry, the
// tid for the parent, and entry(arg). When the entry returns the thread
// unmaps its alternate stack, and a thread with reap set waits until the
// parent has written its join record, then lists it in the dead table
// (after a sweep of its own). Returning ends the thread through glibc. A
// joined thread's mapping is released by its joiner, a listed one's by a
// sweep (PthreadReap).
PthreadMain(p: *u8): *u8 {
    var top: u64 = 0
    ps := Trunc[uint](PageSize())
    hi := (raw.Addr(raw.Of(&top)) + ps - 1) & ~(ps - 1)
    unsafe "p is the PthreadRec in PthreadStart's frame, which waits for tid" {
        rec := raw.PtrCast[u8, PthreadRec](p)
        f := (*rec).entry
        arg := (*rec).arg
        floor := (*rec).floor
        reap := (*rec).reap
        var lo := hi - Trunc[uint]((*rec).stack)
        if lo < floor {
            lo = floor
        }
        if lo > floor {
            _ = GuardPage(raw.FromAddr[u8](lo - ps))
        }
        alt := AltStackInit()
        e := StackClaim(lo, hi)
        tw := raw.Of(&(*rec).tid)
        (*tw).Store(Trunc[u32](ThreadId()))
        _ = Syscall(Nrs().futex, raw.Addr(tw), FutexWakePrivate, 1, 0, 0, 0)
        f(arg)
        StackFree(e)
        AltStackFree(alt)
        if reap != 0 {
            rw := raw.Of(&(*raw.FromAddr[PthreadJoinRec](reap)).ready)
            // Edge: seq_cst; PthreadStart's Store of 1 after the fields.
            for (*rw).Load() == 0 {
                _ = Syscall(Nrs().futex, raw.Addr(rw), FutexWaitPrivate, 0, 0, 0, 0)
            }
            DeadSweep()
            DeadPut(reap)
        }
    }
    return raw.Null[u8]()
}
