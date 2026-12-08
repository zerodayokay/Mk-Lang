// Why: SQLite compiled with SQLITE_OS_OTHER=1 and SQLITE_THREADSAFE=2 defaults
// to no-op mutexes unless the embedder installs real mutex callbacks before
// sqlite3_initialize; VFS callbacks also need the calling operation's Io handle
// without a connection parameter.
//
// What: the Mk sqlite3_mutex_methods implementation (SqliteMutex, MutexMethods,
// EnsureInit, SingleThreadMode), the thread-keyed VFS Io call scope
// (PushCallIo, PopCallIo, ActiveIo), and Sim world keying and PRNG sync
// (WorldKey, SimPrngSync).
//
// How: each SqliteMutex is a plain struct whose lock word and owner thread id
// are accessed atomically through rt.Lock/TryLock/Unlock so SQLite's internal
// mutexes never suspend a task. EnsureInit registers the methods via
// sqlite3_config(SQLITE_CONFIG_MUTEX, ...) before sqlite3_initialize when
// sqlite3_threadsafe() is nonzero, falling back to SingleThreadMode otherwise.
// PushCallIo binds the active Io in a lock-free table keyed by sys.ThreadId().

import c.sqlite3
import std.core
import std.raw
import std.rt
import std.sys

// Result codes and SQLite configuration opcodes (sqlite3.h).
const MutexOk: i32 = 0
const MutexBusy: i32 = 5
const MutexMisuse: i32 = 21
const MutexFast: i32 = 0
const MutexRecursive: i32 = 1
const MutexStaticMin: i32 = 2
const StaticMutexCount: int = 16
const ConfigMultithread: i32 = 2
const ConfigMutex: i32 = 10

// Initialization state values for EnsureInit.
const InitIdle: u32 = 0
const InitDone: u32 = 2

// Thread-keyed active Io call scope table constants.
const CallSlotCount: int = 2048
const CallSlotMask: int = CallSlotCount - 1
const CallHashMult: u64 = 0x9E37_79B9_7F4A_7C15
const CallHashShift: u64 = 53
const WorldFlagsMask: uint = 0xFFFF_0000_FFFF_FFFE

// sqlite3_randomness declared with *u8 so a null pointer resets the PRNG cleanly.
extern sqlite3_randomness(n: i32, p: *u8)

// SqliteMutex is one SQLite mutex record (plain so static slots live in an
// array; word and owner are always accessed atomically).
struct SqliteMutex {
    word: u32
    depth: u32
    owner: u64
    recursive: bool
    is_static: bool
}

// MutexMethods matches C's sqlite3_mutex_methods layout.
struct MutexMethods {
    init: fn(): i32
    end: fn(): i32
    alloc: fn(i32): *SqliteMutex
    free: fn(*SqliteMutex)
    enter: fn(*SqliteMutex)
    try_enter: fn(*SqliteMutex): i32
    leave: fn(*SqliteMutex)
    held: fn(*SqliteMutex): i32
    notheld: fn(*SqliteMutex): i32
}

struct StaticMutexTable {
    slots: [StaticMutexCount]SqliteMutex
}

var StaticMutexes: StaticMutexTable = StaticMutexTable(
    slots: [SqliteMutex(word: 0, depth: 0, owner: 0, recursive: false, is_static: true); StaticMutexCount],
)

var MkMutexMethods: MutexMethods = MutexMethods(
    init: MutexInit,
    end: MutexEnd,
    alloc: MutexAlloc,
    free: MutexFree,
    enter: MutexEnter,
    try_enter: MutexTry,
    leave: MutexLeave,
    held: MutexHeld,
    notheld: MutexNotheld,
)

MutexWord(m: *SqliteMutex): &raw.Atomic[u32] {
    unsafe "m is a live static or heap-allocated SqliteMutex; word has raw.Atomic[u32] layout" {
        return &*raw.PtrCast[u32, raw.Atomic[u32]](raw.Of(&(*m).word))
    }
}

MutexOwner(m: *SqliteMutex): &raw.Atomic[u64] {
    unsafe "m is a live static or heap-allocated SqliteMutex; owner has raw.Atomic[u64] layout" {
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&(*m).owner))
    }
}

MutexInit(): i32 {
    return MutexOk
}

MutexEnd(): i32 {
    return MutexOk
}

MutexAlloc(id: i32): *SqliteMutex {
    if id == MutexFast || id == MutexRecursive {
        p := rt.HeapAlloc(SizeOf[SqliteMutex](), AlignOf[SqliteMutex]())
        if raw.IsNull(p) {
            return raw.Null[SqliteMutex]()
        }
        unsafe "p is a fresh block of SizeOf[SqliteMutex]() bytes" {
            m := raw.PtrCast[u8, SqliteMutex](p)
            raw.Write(m, SqliteMutex(word: 0, depth: 0, owner: 0, recursive: id == MutexRecursive, is_static: false))
            return m
        }
    }
    idx := int(id - MutexStaticMin)
    if idx >= 0 && idx < StaticMutexCount {
        unsafe "StaticMutexes is static and never freed" {
            return raw.Of(&StaticMutexes.slots[idx])
        }
    }
    return raw.Null[SqliteMutex]()
}

MutexFree(m: *SqliteMutex) {
    if raw.IsNull(m) {
        return
    }
    unsafe "m came from MutexAlloc" {
        if (*m).is_static {
            return
        }
        rt.HeapFree(raw.PtrCast[SqliteMutex, u8](m), SizeOf[SqliteMutex](), AlignOf[SqliteMutex]())
    }
}

MutexEnter(m: *SqliteMutex) {
    if raw.IsNull(m) {
        return
    }
    me := sys.ThreadId() + 1
    unsafe "m is a live SqliteMutex" {
        if (*m).recursive && MutexOwner(m).Load() == me {
            (*m).depth += 1
            return
        }
        rt.Lock(MutexWord(m))
        MutexOwner(m).Store(me)
        (*m).depth = 1
    }
}

MutexTry(m: *SqliteMutex): i32 {
    if raw.IsNull(m) {
        return MutexOk
    }
    me := sys.ThreadId() + 1
    unsafe "m is a live SqliteMutex" {
        if (*m).recursive && MutexOwner(m).Load() == me {
            (*m).depth += 1
            return MutexOk
        }
        if !rt.TryLock(MutexWord(m)) {
            return MutexBusy
        }
        MutexOwner(m).Store(me)
        (*m).depth = 1
    }
    return MutexOk
}

MutexLeave(m: *SqliteMutex) {
    if raw.IsNull(m) {
        return
    }
    unsafe "m is held by the calling thread" {
        if (*m).recursive && (*m).depth > 1 {
            (*m).depth -= 1
            return
        }
        (*m).depth = 0
        MutexOwner(m).Store(0)
        rt.Unlock(MutexWord(m))
    }
}

MutexHeld(m: *SqliteMutex): i32 {
    if raw.IsNull(m) {
        return 1
    }
    return if MutexOwner(m).Load() == sys.ThreadId() + 1 { 1 } else { 0 }
}

MutexNotheld(m: *SqliteMutex): i32 {
    if raw.IsNull(m) {
        return 1
    }
    return if MutexOwner(m).Load() != sys.ThreadId() + 1 { 1 } else { 0 }
}

// One-time SQLite library initialization state.
struct InitBlock {
    lock: raw.Atomic[u32]
    state: raw.Atomic[u32]
    rc: raw.Atomic[i32]
    single_thread: raw.Atomic[u32]
    sim_lock: raw.Atomic[u32]
    sim_table: raw.Atomic[uint]
    sim_flags: raw.Atomic[uint]
}

var Init: InitBlock = InitBlock(
    lock: raw.Atomic[u32].New(0),
    state: raw.Atomic[u32].New(InitIdle),
    rc: raw.Atomic[i32].New(MutexOk),
    single_thread: raw.Atomic[u32].New(0),
    sim_lock: raw.Atomic[u32].New(0),
    sim_table: raw.Atomic[uint].New(0),
    sim_flags: raw.Atomic[uint].New(0),
)

// EnsureInit installs Mk's mutex methods (when SQLite was built threadsafe)
// and runs sqlite3_initialize once per process.
EnsureInit(): i32 {
    if Init.state.Load() == InitDone {
        return Init.rc.Load()
    }
    rt.Lock(&Init.lock)
    if Init.state.Load() == InitDone {
        rc := Init.rc.Load()
        rt.Unlock(&Init.lock)
        return rc
    }
    var rc: i32 = MutexOk
    unsafe "sqlite3_threadsafe, sqlite3_config and sqlite3_initialize run once under Init.lock" {
        if sqlite3.sqlite3_threadsafe() != 0 {
            if SizeOf[MutexMethods]() != SizeOf[sqlite3.Sqlite3MutexMethods]() {
                rc = MutexMisuse
            } else {
                rc = sqlite3.sqlite3_config(ConfigMutex, raw.Of(&MkMutexMethods))
                if rc == MutexOk {
                    _ = sqlite3.sqlite3_config(ConfigMultithread)
                    rc = sqlite3.sqlite3_initialize()
                }
            }
            Init.single_thread.Store(0)
        } else {
            Init.single_thread.Store(1)
            rc = sqlite3.sqlite3_initialize()
        }
    }
    Init.rc.Store(rc)
    Init.state.Store(InitDone)
    rt.Unlock(&Init.lock)
    return rc
}

// SingleThreadMode reports whether sqlite3.c was compiled with SQLITE_THREADSAFE=0.
SingleThreadMode(): bool {
    return Init.single_thread.Load() != 0
}

// TableWord returns io's table address (first word of Io's two-word layout).
TableWord(io: Io): uint {
    unsafe "io is a local copy of two words" {
        return raw.Read(raw.PtrCast[Io, uint](raw.Of(&io)))
    }
}

// WorldKey identifies the OS or simulation world behind io so separate Sim runs
// and restarted Sim runs have isolated lock and WAL-index namespaces, while all
// native Ios (including dedicated carriers and NoCancel copies) share (0, 0).
WorldKey(io: Io): (table: uint, flags: uint) {
    if core.IsNative(io) {
        return (table: 0, flags: 0)
    }
    return (table: TableWord(io), flags: core.IoFlags(io) & WorldFlagsMask)
}

// SimPrngSync resets SQLite's global PRNG when entering a new non-native world
// (such as a fresh Sim run or after Sim.Restart) so identical seeds produce
// bit-identical journal nonces, WAL salts and database files.
SimPrngSync(io: Io) {
    if core.IsNative(io) {
        return
    }
    (table: t, flags: f) := WorldKey(io)
    rt.Lock(&Init.sim_lock)
    if Init.sim_table.Load() != t || Init.sim_flags.Load() != f {
        Init.sim_table.Store(t)
        Init.sim_flags.Store(f)
        unsafe "resets SQLite's ChaCha20 PRNG state so xRandomness reseeds from io" {
            sqlite3_randomness(0, raw.Null[u8]())
        }
    }
    rt.Unlock(&Init.sim_lock)
}

// CallEntry binds an active SQLite C call on one OS thread to its Io handle.
struct CallEntry {
    tid: u64
    io: Io
}

struct CallRegistry {
    active: raw.Atomic[i64]
    entries: [CallSlotCount]CallEntry
}

var Calls: CallRegistry = CallRegistry(
    active: raw.Atomic[i64].New(0),
    entries: [CallEntry(tid: 0, io: core.MakeIo(raw.Of(&core.InertIo), 0)); CallSlotCount],
)

CallTid(i: int): &raw.Atomic[u64] {
    unsafe "Calls is static and never freed; tid has raw.Atomic[u64] layout" {
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&Calls.entries[i].tid))
    }
}

CallHash(tid: u64): int {
    return Trunc[int]((tid *% CallHashMult) >> CallHashShift) & CallSlotMask
}

// PushCallIo associates io with the current OS thread for the duration of one
// SQLite C call and returns the slot index to pass to PopCallIo.
PushCallIo(io: Io): int {
    me := sys.ThreadId() + 1
    base := CallHash(me)
    _ = Calls.active.Add(1)
    for {
        for probe in 0..CallSlotCount {
            idx := (base + probe) & CallSlotMask
            if CallTid(idx).Load() == 0 && CallTid(idx).Cas(0, me) {
                unsafe "slot idx is exclusively owned by this OS thread until PopCallIo" {
                    raw.Write(raw.Of(&Calls.entries[idx].io), io)
                }
                return idx
            }
        }
        sys.ThreadYield()
    }
}

// PopCallIo releases the slot acquired by PushCallIo.
PopCallIo(slot: int) {
    CallTid(slot).Store(0)
    _ = Calls.active.Add(-1)
}

// ActiveIo returns the Io bound to the current OS thread by PushCallIo, if any.
ActiveIo(): ?Io {
    if Calls.active.Load() == 0 {
        return none
    }
    me := sys.ThreadId() + 1
    base := CallHash(me)
    for probe in 0..CallSlotCount {
        idx := (base + probe) & CallSlotMask
        if CallTid(idx).Load() == me {
            unsafe "slot idx is owned by this OS thread for the duration of the active call" {
                return some(raw.Read(raw.Of(&Calls.entries[idx].io)))
            }
        }
    }
    return none
}
