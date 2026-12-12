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
// PushCallIo binds the active Io in a lock-free table keyed by the calling
// task's SlotHeader (invariant across carrier migrations and C system-stack
// transitions) or by OS thread ID on off-task threads, with LIFO nesting.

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
// The owner word of a held non-recursive mutex (MutexOwnerOf): never a thread id + 1.
const NonRecursiveOwner: u64 = 0xFFFF_FFFF_FFFF_FFFF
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

// MutexOwnerOf is the owner word a thread entering m stores: its thread id + 1 for a recursive mutex, whose
// re-entry needs it, and NonRecursiveOwner for any other. A non-recursive owner is read only by MutexHeld and
// MutexNotheld, which SQLite calls only inside assert() (compiled out under NDEBUG), so they answer
// conservatively for it rather than every enter paying for the id (a system call on Linux without a cached id).
MutexOwnerOf(m: *SqliteMutex): u64 {
    unsafe "m is a live SqliteMutex" {
        if (*m).recursive {
            return sys.ThreadId() + 1
        }
    }
    return NonRecursiveOwner
}

MutexEnter(m: *SqliteMutex) {
    if raw.IsNull(m) {
        return
    }
    me := MutexOwnerOf(m)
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
    me := MutexOwnerOf(m)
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
    owner := MutexOwner(m).Load()
    if owner == NonRecursiveOwner {
        // Held by some thread, perhaps this one: SQLite asks held to err towards yes.
        return 1
    }
    return if owner == sys.ThreadId() + 1 { 1 } else { 0 }
}

MutexNotheld(m: *SqliteMutex): i32 {
    if raw.IsNull(m) {
        return 1
    }
    owner := MutexOwner(m).Load()
    if owner == NonRecursiveOwner {
        // Held by some thread, perhaps another one: SQLite asks notheld to err towards yes.
        return 1
    }
    return if owner != sys.ThreadId() + 1 { 1 } else { 0 }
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
                    rc = sqlite3.sqlite3_config(ConfigMultithread)
                    if rc == MutexOk {
                        rc = sqlite3.sqlite3_initialize()
                    }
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

const TaskKeyBit: u64 = 1
const ThreadKeyFallback: u64 = 2

// CallOwnerKey returns a non-zero owner key that stays invariant across M:N
// carrier migrations and C system-stack transitions:
// - On a task stack (rt.SlotTop) or anywhere else on a carrier running a
//   task, such as a C callback entered from it (rt.ActiveCarrierSlot), the
//   16-byte-aligned SlotHeader address tagged with bit 0 = 1. Off a task
//   stack, rt.CurrentSlot is either that same carrier header or null, so
//   the carrier is looked up once rather than through CurrentSlot too.
// - On a blocking pool or non-task OS thread, the OS thread ID shifted left by
//   1 (bit 0 = 0, guaranteed non-zero). The thread ID is read once for both
//   the carrier lookup and the key (a system call on Linux).
CallOwnerKey(): u64 {
    top := rt.SlotTop(rt.StackPointer())
    if top != 0 {
        return Trunc[u64](top - Trunc[uint](rt.HeaderBytes)) | TaskKeyBit
    }
    tid := sys.ThreadId()
    carrier := rt.ActiveCarrierSlotOf(tid)
    if !raw.IsNull(carrier) {
        return Trunc[u64](raw.Addr(carrier)) | TaskKeyBit
    }
    k := tid << 1
    if k == 0 {
        return ThreadKeyFallback
    }
    return k
}

// CallEntry binds an active SQLite C call for one task or OS thread to its Io.
struct CallEntry {
    key: u64
    io: Io
}

// CallGuard records an active PushCallIo binding so PopCallIo restores any
// outer Io (LIFO) or releases the slot when the outermost push completes.
struct CallGuard {
    slot: int
    prev: Io
    nested: bool
}

struct CallRegistry {
    active: raw.Atomic[i64]
    max_probe: raw.Atomic[i32]
    entries: [CallSlotCount]CallEntry
}

var Calls: CallRegistry = CallRegistry(
    active: raw.Atomic[i64].New(0),
    max_probe: raw.Atomic[i32].New(0),
    entries: [CallEntry(key: 0, io: core.MakeIo(raw.Of(&core.InertIo), 0)); CallSlotCount],
)

CallKey(i: int): &raw.Atomic[u64] {
    unsafe "Calls is static and never freed; key has raw.Atomic[u64] layout" {
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&Calls.entries[i].key))
    }
}

CallHash(key: u64): int {
    return Trunc[int]((key *% CallHashMult) >> CallHashShift) & CallSlotMask
}

RaiseMaxProbe(probe: i32) {
    for {
        cur := Calls.max_probe.Load()
        if cur >= probe {
            return
        }
        if Calls.max_probe.Cas(cur, probe) {
            return
        }
    }
}

// PushCallIo associates io with the current task or off-task OS thread for the
// duration of one SQLite C call, nesting LIFO if this owner already holds a slot.
PushCallIo(io: Io): CallGuard {
    me := CallOwnerKey()
    base := CallHash(me)
    if Calls.active.Load() > 0 {
        var limit := int(Calls.max_probe.Load()) + 1
        if limit > CallSlotCount {
            limit = CallSlotCount
        }
        for probe in 0..limit {
            idx := (base + probe) & CallSlotMask
            if CallKey(idx).Load() == me {
                unsafe "slot idx is exclusively owned by this task or thread" {
                    prev := raw.Read(raw.Of(&Calls.entries[idx].io))
                    raw.Write(raw.Of(&Calls.entries[idx].io), io)
                    return CallGuard(slot: idx, prev: prev, nested: true)
                }
            }
        }
    }
    _ = Calls.active.Add(1)
    for {
        for probe in 0..CallSlotCount {
            idx := (base + probe) & CallSlotMask
            if CallKey(idx).Load() == 0 && CallKey(idx).Cas(0, me) {
                unsafe "slot idx is exclusively owned by this task or thread until PopCallIo" {
                    raw.Write(raw.Of(&Calls.entries[idx].io), io)
                }
                RaiseMaxProbe(Trunc[i32](probe))
                return CallGuard(slot: idx, prev: io, nested: false)
            }
        }
        sys.ThreadYield()
    }
}

// PopCallIo restores an outer Io binding or releases the slot from PushCallIo.
PopCallIo(g: CallGuard) {
    if g.nested {
        unsafe "slot g.slot remains exclusively owned by this task or thread" {
            raw.Write(raw.Of(&Calls.entries[g.slot].io), g.prev)
        }
        return
    }
    CallKey(g.slot).Store(0)
    _ = Calls.active.Add(-1)
}

// ActiveIo returns the Io bound to the current task or OS thread, if any.
ActiveIo(): ?Io {
    if Calls.active.Load() == 0 {
        return none
    }
    me := CallOwnerKey()
    base := CallHash(me)
    var limit := int(Calls.max_probe.Load()) + 1
    if limit > CallSlotCount {
        limit = CallSlotCount
    }
    for probe in 0..limit {
        idx := (base + probe) & CallSlotMask
        if CallKey(idx).Load() == me {
            unsafe "slot idx is exclusively owned by this task or thread for the active call" {
                return some(raw.Read(raw.Of(&Calls.entries[idx].io)))
            }
        }
    }
    return none
}
