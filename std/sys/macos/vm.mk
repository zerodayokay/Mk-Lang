// Why: std.vm (JIT code, guarded memory) needs protection changes and
// executable memory that is never writable and executable at once (W^X), and
// std.linux's raw system call must answer on every target that names it.
//
// What: VmProtect, VmCode with VmCodeNew, VmCodeCommit, VmCodeDecommit,
// VmCodePerPage, VmCodeBeginWrite, VmCodeEndWrite, VmCodeProtect and
// VmCodeFree, VmFlush, RawSyscall, and VmCodeTestGrowFault for tests.
//
// How: VmProtect is mprotect with Darwin's protections. Code regions use one
// mapping (w == x): on arm64 macOS an anonymous MAP_JIT mapping whose
// writability switches per thread through pthread_jit_write_protect_np (1
// execute mode by default, 0 write mode inside an active CodeWriter, with a
// per-thread nesting table so overlapping edits on one thread do not drop
// write mode early, and a thread that table cannot record, every slot held
// and no page to grow it by, refused with ENOMEM in execute mode) whenever
// the host supports per-thread JIT write protection (bare-metal Apple
// Silicon) and allows MAP_JIT; on x86_64 macOS, and on arm64 macOS guests
// (such as Virtualization.framework / VMAPPLE) where
// pthread_jit_write_protect_supported_np is 0 or MAP_JIT is refused by
// policy, a private anonymous mapping whose committed pages toggle between
// PROT_READ|PROT_EXEC and PROT_READ|PROT_WRITE via mprotect (never RWX).
// An aligned region is mapped align bytes larger and its unused ends are
// unmapped. A decommit maps fresh PROT_NONE pages over a private mapping;
// a MAP_JIT mapping keeps its pages mapped: they are zeroed in write mode,
// given back with madvise(MADV_FREE) and made PROT_NONE.
// macOS has no stable system-call interface (libSystem is the only one), so
// RawSyscall refuses. Each call returns the errno (positive) or 0, so the
// caller can make vm.Error.Os(code).

import std.raw

const VmProtRead: i32 = 1
const VmProtExec: i32 = 4
const VmProtRX: i32 = 5
const VmProtRWX: i32 = 7
// MAP_JIT (<sys/mman.h>): anonymous executable mapping on arm64 macOS whose
// write-vs-execute mode switches per thread via pthread_jit_write_protect_np.
const VmMapJit: i32 = 0x0800
// Darwin errnos that indicate MAP_JIT policy refusal rather than exhaustion.
const VmEperm: i64 = 1
const VmEacces: i64 = 13
const VmEinval: i64 = 22
// MADV_FREE (<sys/mman.h>): the pages' memory may be reused; until it is,
// they keep their contents.
const VmMadvFree: i32 = 5

// JitWrites tracks how many nested CodeWriter windows each OS thread holds on
// arm64 macOS, so an inner Done or a CodeRegion.New on the same thread does
// not re-enable write protection while an outer CodeWriter is still live.
// Grows dynamically by OS pages when more than JitSlots OS threads hold
// open write windows at once.
const JitSlots: int = 64
const JitChunkPage: int = 4096

struct JitChunk {
    next: u64
    tid: [64]u64
    depth: [64]u32
}

var JitWrites: JitChunk = JitChunk(next: 0, tid: [0; 64], depth: [0; 64])

// JitGrowFault, while 1, refuses each page the JitWrites table would grow
// by, as an mmap that finds no memory does (VmCodeTestGrowFault).
var JitGrowFault: raw.Atomic[u32] = raw.Atomic[u32].New(0)

// JitChunkReserve reserves the page a new JitChunk goes in: null when the
// OS refuses or JitGrowFault is on.
JitChunkReserve(): *u8 {
    // Edge: none; a test switch read once per growth.
    if JitGrowFault.Load() != 0 {
        return raw.Null[u8]()
    }
    return Reserve(JitChunkPage, JitChunkPage)
}

JitHeadAddr(): uint {
    unsafe "JitWrites is static for the lifetime of the process" {
        return raw.Addr(raw.Of(&JitWrites))
    }
}

JitNext(chunk: uint): &raw.Atomic[uint] {
    unsafe "chunk is &JitWrites or a committed JitChunk slab; next at offset 0 has raw.Atomic[uint]'s layout" {
        return &*raw.PtrCast[u8, raw.Atomic[uint]](raw.FromAddr[u8](chunk))
    }
}

JitTidWord(chunk: uint, k: int): &raw.Atomic[u64] {
    unsafe "chunk is a live JitChunk; tid has raw.Atomic[u64]'s layout, and every access is atomic" {
        c := raw.PtrCast[u8, JitChunk](raw.FromAddr[u8](chunk))
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&(*c).tid[k]))
    }
}

JitDepthWord(chunk: uint, k: int): &raw.Atomic[u32] {
    unsafe "chunk is a live JitChunk; slot k's depth is accessed only by its owning thread" {
        c := raw.PtrCast[u8, JitChunk](raw.FromAddr[u8](chunk))
        return &*raw.PtrCast[u32, raw.Atomic[u32]](raw.Of(&(*c).depth[k]))
    }
}

// JitHeld is whether thread me holds a slot: an open CodeWriter window, so
// the thread is in write mode. Only me's own slot can name me, so the answer
// cannot change under the calling thread when it is me.
JitHeld(me: u64): bool {
    var cur := JitHeadAddr()
    for cur != 0 {
        for k in 0..JitSlots {
            if JitTidWord(cur, k).Load() == me {
                return true
            }
        }
        cur = JitNext(cur).Load()
    }
    return false
}

// JitClaim takes a free slot of any chunk for thread me, at depth 1, and is
// whether it found one. It leaves the thread's mode alone.
JitClaim(me: u64): bool {
    var cur := JitHeadAddr()
    for cur != 0 {
        for k in 0..JitSlots {
            if JitTidWord(cur, k).Load() == 0 && JitTidWord(cur, k).Cas(0, me) {
                JitDepthWord(cur, k).StoreOrd(1, 0)
                return true
            }
        }
        cur = JitNext(cur).Load()
    }
    return false
}

// JitEnsureExec puts the calling thread into execute mode unless it already
// holds an open CodeWriter window.
JitEnsureExec() {
    unsafe "pthread_self and pthread_jit_write_protect_np are libSystem calls passing no memory" {
        if !JitHeld(pthread_self()) {
            pthread_jit_write_protect_np(1)
        }
    }
}

// JitWriteEnter opens a write window on the calling thread, switching to write
// mode (0) on the 0 -> 1 nesting transition. 0, or 12 (ENOMEM) when every
// slot is held and the table cannot grow by a page: the thread then stays in
// execute mode, since a window the table does not record would be closed
// under its owner by the thread's next JitWriteExit or JitEnsureExec.
JitWriteEnter(): i64 {
    unsafe "pthread_self and pthread_jit_write_protect_np are libSystem calls passing no memory" {
        me := pthread_self()
        var cur := JitHeadAddr()
        for cur != 0 {
            for k in 0..JitSlots {
                if JitTidWord(cur, k).Load() == me {
                    d := JitDepthWord(cur, k)
                    // Edge: relaxed; slot k belongs to this thread alone while tid[k] == me.
                    d.StoreOrd(d.LoadOrd(0) + 1, 0)
                    return 0
                }
            }
            cur = JitNext(cur).Load()
        }
        cur = JitHeadAddr()
        for {
            for k in 0..JitSlots {
                if JitTidWord(cur, k).Load() == 0 && JitTidWord(cur, k).Cas(0, me) {
                    JitDepthWord(cur, k).StoreOrd(1, 0)
                    pthread_jit_write_protect_np(0)
                    return 0
                }
            }
            nxt := JitNext(cur).Load()
            if nxt != 0 {
                cur = nxt
                continue
            }
            p := JitChunkReserve()
            if !raw.IsNull(p) && Commit(p, JitChunkPage) {
                na := raw.Addr(p)
                JitDepthWord(na, 0).StoreOrd(1, 0)
                // Edge: seq_cst; Cas below publishes the zero-committed slab and
                // slot 0's (tid=me, depth=1) before linking next.
                JitTidWord(na, 0).Store(me)
                if JitNext(cur).Cas(0, na) {
                    pthread_jit_write_protect_np(0)
                    return 0
                }
            }
            if !raw.IsNull(p) {
                Release(p, JitChunkPage)
            }
            nxt2 := JitNext(cur).Load()
            if nxt2 != 0 {
                cur = nxt2
                continue
            }
            // No page for a new chunk: a slot another thread gave back since
            // the scan above still serves; with none, the window is refused.
            if !JitClaim(me) {
                return 12
            }
            pthread_jit_write_protect_np(0)
            return 0
        }
    }
}

// JitWriteExit closes a write window on the calling thread, restoring execute
// mode (1) on the 1 -> 0 nesting transition.
JitWriteExit() {
    unsafe "pthread_self and pthread_jit_write_protect_np are libSystem calls passing no memory" {
        me := pthread_self()
        var cur := JitHeadAddr()
        for cur != 0 {
            for k in 0..JitSlots {
                if JitTidWord(cur, k).Load() == me {
                    d := JitDepthWord(cur, k)
                    n := d.LoadOrd(0)
                    if n > 1 {
                        d.StoreOrd(n - 1, 0)
                        return
                    }
                    d.StoreOrd(0, 0)
                    // Edge: seq_cst; clears the slot after depth is zeroed so the
                    // next thread claiming slot k never races with depth.
                    JitTidWord(cur, k).Store(0)
                    pthread_jit_write_protect_np(1)
                    return
                }
            }
            cur = JitNext(cur).Load()
        }
        pthread_jit_write_protect_np(1)
    }
}

/// VmProtect sets the protection of [p, p + size), page-aligned and inside
/// a reservation the caller owns: prot 0 none, 1 read, 2 read-write (never
/// executable: std.vm's Prot has no such value). 0, or the errno.
/// O(1): one system call; allocates nothing.
export VmProtect(p: *u8, size: int, prot: u32): i64 {
    pr: i32 = if prot == 2 { ProtRW } else if prot == 1 { VmProtRead } else { ProtNone }
    unsafe "mprotect of [p, p + size), which lies in a reservation the caller owns" {
        return if mprotect(p, Trunc[uint](size), pr) == 0 { 0 } else { Errno() }
    }
}

/// VmCode is a code region's mapping: on macOS w and x name the same mapping
/// of size bytes, sealed by default; err the errno when it could not be made
/// (then both are null). jit records whether this region uses arm64's MAP_JIT
/// per-thread write protection (true) or per-page mprotect toggling (false).
export struct VmCode {
    export w: *u8
    export x: *u8
    export err: i64
    jit: bool
}

/// VmCodeNew makes a code region of size bytes (a whole number of pages),
/// starting at a multiple of align (a power of two), sealed by default: on
/// arm64 macOS an anonymous MAP_JIT mapping (RWX if commit, PROT_NONE
/// otherwise, with pthread_jit_write_protect_np(1) active) when
/// pthread_jit_write_protect_supported_np is non-zero and the OS allows
/// MAP_JIT; on x86_64 macOS, and on arm64 macOS guests where per-thread JIT
/// write protection is unavailable or MAP_JIT is refused by policy, a private
/// anonymous mapping (RX if commit, PROT_NONE otherwise). An align past the
/// page size maps size + align bytes and unmaps the ends around the first
/// aligned address. On failure both views are null and err holds the errno.
/// O(1) system calls; allocates nothing.
export VmCodeNew(size: int, align: int, commit: bool): VmCode {
    if Target.arch == Arch.Arm64 {
        unsafe "libSystem: pthread_jit_write_protect_supported_np, and the MAP_JIT range VmMapCode makes" {
            if pthread_jit_write_protect_supported_np() != 0 {
                prot: i32 = if commit { VmProtRWX } else { ProtNone }
                p := VmMapCode(size, align, prot, MapPrivate | MapAnon | VmMapJit)
                if raw.Addr(p) != MapFailed {
                    JitEnsureExec()
                    return VmCode(w: p, x: p, err: 0, jit: true)
                }
                e := Errno()
                if e != VmEperm && e != VmEacces && e != VmEinval {
                    return VmCode(w: raw.Null[u8](), x: raw.Null[u8](), err: e, jit: false)
                }
            }
        }
    }
    prot: i32 = if commit { VmProtRX } else { ProtNone }
    unsafe "libSystem: the anonymous code range VmMapCode makes" {
        p := VmMapCode(size, align, prot, MapPrivate | MapAnon)
        if raw.Addr(p) == MapFailed {
            return VmCode(w: raw.Null[u8](), x: raw.Null[u8](), err: Errno(), jit: false)
        }
        return VmCode(w: p, x: p, err: 0, jit: false)
    }
}

// VmMapCode maps size bytes of new anonymous memory with prot and flags at
// a multiple of align: the kernel's choice when align is at most a page,
// else inside a mapping of size + align bytes whose unused ends are
// unmapped. MapFailed, with errno set, when mmap refuses.
VmMapCode(size: int, align: int, prot: i32, flags: i32): *u8 {
    n := Trunc[uint](size)
    unsafe "libSystem: mmap of a new anonymous range, and munmap of the parts of it this function made and does not return" {
        if align <= PageSize() {
            return mmap(raw.Null[u8](), n, prot, flags, -1, 0)
        }
        a := Trunc[uint](align)
        p := mmap(raw.Null[u8](), n + a, prot, flags, -1, 0)
        if raw.Addr(p) == MapFailed {
            return p
        }
        lo := raw.Addr(p)
        at := (lo + a - 1) & ~(a - 1)
        if at > lo {
            Unmap(p, Trunc[int](at - lo))
        }
        if lo + a > at {
            Unmap(raw.FromAddr[u8](at + n), Trunc[int](lo + a - at))
        }
        return raw.FromAddr[u8](at)
    }
}

/// VmCodeCommit commits [offset, offset + size) of a region VmCodeNew made
/// with commit false, page-aligned and inside it, in the sealed state:
/// PROT_READ|PROT_WRITE|PROT_EXEC under MAP_JIT (executable while
/// write-protected), or PROT_READ|PROT_EXEC for a non-MAP_JIT mapping. 0, or
/// the errno.
/// O(1): one system call; allocates nothing.
export VmCodeCommit(c: &VmCode, offset: int, size: int): i64 {
    prot: i32 = if Target.arch == Arch.Arm64 && c.jit { VmProtRWX } else { VmProtRX }
    unsafe "mprotect of [x + offset, x + offset + size), which lies in the caller's code region" {
        p := raw.FromAddr[u8](raw.Addr(c.x) + Trunc[uint](offset))
        return if mprotect(p, Trunc[uint](size), prot) == 0 { 0 } else { Errno() }
    }
}

/// VmCodeDecommit drops the contents of the committed pages [offset, offset
/// + size) of c and takes away all access, so an access faults until
/// VmCodeCommit, which finds them zero: for a private mapping, fresh
/// PROT_NONE pages mapped MAP_FIXED over them (their memory is given back);
/// for an arm64 MAP_JIT mapping, whose pages stay mapped, they are zeroed
/// in write mode, given back with madvise(MADV_FREE) and made PROT_NONE. 0,
/// or the errno.
/// O(1) system calls, plus O(size) zeroing for MAP_JIT; allocates nothing.
export VmCodeDecommit(c: &VmCode, offset: int, size: int): i64 {
    p := raw.Addr(c.x) + Trunc[uint](offset)
    n := Trunc[uint](size)
    unsafe "libSystem: [x + offset, x + offset + size) lies in the caller's code region, committed" {
        if Target.arch == Arch.Arm64 && c.jit {
            // The fill is the whole window and calls out to nothing, so it
            // takes no slot: a thread holding one is in write mode already,
            // and any other switches to it and back.
            held := JitHeld(pthread_self())
            if !held {
                pthread_jit_write_protect_np(0)
            }
            raw.Fill(raw.FromAddr[u8](p), 0, size)
            if !held {
                pthread_jit_write_protect_np(1)
            }
            _ = madvise(raw.FromAddr[u8](p), n, VmMadvFree)
            return if mprotect(raw.FromAddr[u8](p), n, ProtNone) == 0 { 0 } else { Errno() }
        }
        q := mmap(raw.FromAddr[u8](p), n, ProtNone, MapPrivate | MapAnon | MapFixed, -1, 0)
        return if raw.Addr(q) == MapFailed { Errno() } else { 0 }
    }
}

/// VmCodePerPage is whether entering and leaving a write window on c updates
/// page protections over each committed run: false for an arm64 MAP_JIT
/// region (handled once per thread by VmCodeBeginWrite and VmCodeEndWrite),
/// true for an mprotect-toggled region.
/// O(1); allocates nothing.
export VmCodePerPage(c: &VmCode): bool {
    return Target.arch != Arch.Arm64 || !c.jit
}

/// VmCodeBeginWrite opens a write window on c: for an arm64 MAP_JIT region
/// switches the calling thread out of JIT write-protection (0), or returns 12
/// (ENOMEM) and leaves it in execute mode when the table of threads holding a
/// window is full and cannot grow by a page; otherwise a no-op (VmCodeProtect
/// toggles the committed pages). 0, or the errno.
/// O(threads holding a window / 64) for MAP_JIT, else O(1); for MAP_JIT, a
/// thread past the table's slots maps one 4 KiB page for it.
export VmCodeBeginWrite(c: &VmCode): i64 {
    if Target.arch == Arch.Arm64 && c.jit {
        return JitWriteEnter()
    }
    return 0
}

/// VmCodeEndWrite closes a write window on c: for an arm64 MAP_JIT region
/// restores the calling thread's JIT write-protection (1) when no nested
/// window remains on this thread; otherwise a no-op. O(1); allocates nothing.
export VmCodeEndWrite(c: &VmCode) {
    if Target.arch == Arch.Arm64 && c.jit {
        JitWriteExit()
    }
}

/// VmCodeTestGrowFault turns on (on) or off a fault that refuses every page
/// the arm64 table of threads holding a MAP_JIT write window would grow by,
/// as an mmap that finds no memory does, so a test can fill the table; true
/// where the table is used (arm64), else false. For tests only.
/// O(1); allocates nothing.
export VmCodeTestGrowFault(on: bool): bool {
    // Edge: seq_cst; a growth that starts after this store sees it.
    JitGrowFault.Store(if on { 1 } else { 0 })
    return Target.arch == Arch.Arm64
}

/// VmCodeProtect switches the committed pages [offset, offset + size) of c
/// between writable (PROT_READ|PROT_WRITE) and sealed (PROT_READ|PROT_EXEC)
/// for an mprotect-toggled region; no-op for an arm64 MAP_JIT region. 0, or
/// the errno.
/// O(1): one system call when per-page; allocates nothing.
export VmCodeProtect(c: &VmCode, offset: int, size: int, writable: bool): i64 {
    if Target.arch == Arch.Arm64 && c.jit {
        return 0
    }
    prot: i32 = if writable { ProtRW } else { VmProtRX }
    unsafe "mprotect of [w + offset, w + offset + size), which lies in the caller's code region" {
        p := raw.FromAddr[u8](raw.Addr(c.w) + Trunc[uint](offset))
        return if mprotect(p, Trunc[uint](size), prot) == 0 { 0 } else { Errno() }
    }
}

/// VmCodeFree unmaps the code region VmCodeNew made of size bytes.
/// O(1): one system call; allocates nothing.
export VmCodeFree(c: &VmCode, size: int) {
    // Both w and x name the single mapping VmCodeNew made, so unmap it once.
    Unmap(c.x, size)
}

/// VmFlush makes code written at [x, x + n) visible to execution there. On
/// arm64 it is libSystem's sys_icache_invalidate (<libkern/OSCacheControl.h>),
/// which cleans the data cache and invalidates the instruction cache over
/// the range; on x86_64 the instruction cache is coherent with stores
/// (Intel SDM vol. 3, 11.6), so a fence suffices.
/// O(n / line); allocates nothing.
export VmFlush(x: *u8, n: int) {
    if Target.arch == Arch.Arm64 {
        if n <= 0 {
            return
        }
        unsafe "cache maintenance over [x, x + n), which the caller's region holds; it writes no memory" {
            sys_icache_invalidate(x, Trunc[uint](n))
        }
    } else {
        raw.Fence()
    }
}

/// RawSyscall makes no system call on macOS, whose system-call numbers are
/// private to libSystem and change between releases: it returns -78
/// (-ENOSYS) for every nr. std.linux, its only caller, builds for Linux
/// targets alone. O(1); allocates nothing.
export RawSyscall(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint, a4: uint, a5: uint): int {
    return -78
}

const MacUnwPage: int = 4096
const MacUnwSlots: int = 127
const MacRtldDefault: uint = 0xFFFF_FFFF_FFFF_FFFE
const MacRegFrameSym: str = "__register_frame\0"
const MacDeregFrameSym: str = "__deregister_frame\0"

struct MacUnwEntry {
    base: u64
    fde: u64
}

struct MacUnwChunk {
    next: uint
    pad: uint
    entries: [127]MacUnwEntry
}

struct MacUnwState {
    mu: raw.Atomic[u32]
    head: raw.Atomic[uint]
    unreg: raw.Atomic[u64]
    dereg_fn: raw.Atomic[u64]
}

var MacUnw: MacUnwState = MacUnwState(mu: raw.Atomic[u32].New(0), head: raw.Atomic[uint].New(0), unreg: raw.Atomic[u64].New(0), dereg_fn: raw.Atomic[u64].New(0))

MacUnwLock() {
    for !MacUnw.mu.Cas(0, 1) {
        ThreadYield()
    }
}

MacUnwUnlock() {
    MacUnw.mu.StoreOrd(0, 2)
}

MacUnwUnregAll(x_base: uint) {
    MacUnwLock()
    defer MacUnwUnlock()
    df := MacUnw.dereg_fn.Load()
    var cur := MacUnw.head.Load()
    for cur != 0 {
        var nxt: uint = 0
        unsafe "cur is a committed MacUnwChunk slab under MacUnw.mu" {
            ch := raw.PtrCast[u8, MacUnwChunk](raw.FromAddr[u8](cur))
            nxt = (*ch).next
            for k in 0..MacUnwSlots {
                if (*ch).entries[k].base == u64(x_base) {
                    fde := (*ch).entries[k].fde
                    (*ch).entries[k].base = 0
                    (*ch).entries[k].fde = 0
                    if df != 0 && fde != 0 {
                        var df_w := df
                        dereg := raw.Read(raw.PtrCast[u64, fn(*u8)](raw.OfMut(mut df_w)))
                        dereg(raw.FromAddr[u8](Trunc[uint](fde)))
                    }
                }
            }
        }
        cur = nxt
    }
}

MacUnwInstallUnreg() {
    var f: fn(uint) = MacUnwUnregAll
    unsafe "f's bytes are a function pointer written before the atomic hook stores it" {
        MacUnw.unreg.Store(raw.Read(raw.PtrCast[fn(uint), u64](raw.Of(&f))))
    }
}

MacUnwAddEntry(x_base: uint, fde: u64, df: u64): bool {
    var free_chunk: uint = 0
    var free_idx: int = -1
    var cur := MacUnw.head.Load()
    var prev: uint = 0
    for cur != 0 {
        unsafe "cur is a committed MacUnwChunk slab under MacUnw.mu" {
            ch := raw.PtrCast[u8, MacUnwChunk](raw.FromAddr[u8](cur))
            nxt := (*ch).next
            for k in 0..MacUnwSlots {
                if (*ch).entries[k].base == u64(x_base) && (*ch).entries[k].fde == fde {
                    if df != 0 {
                        var df_w := df
                        dereg := raw.Read(raw.PtrCast[u64, fn(*u8)](raw.OfMut(mut df_w)))
                        dereg(raw.FromAddr[u8](Trunc[uint](fde)))
                    }
                    (*ch).entries[k].base = 0
                    (*ch).entries[k].fde = 0
                }
                if (*ch).entries[k].base == 0 && free_chunk == 0 {
                    free_chunk = cur
                    free_idx = k
                }
            }
            prev = cur
            cur = nxt
        }
    }
    if free_chunk == 0 {
        p := Reserve(MacUnwPage, MacUnwPage)
        if raw.IsNull(p) {
            return false
        }
        if !Commit(p, MacUnwPage) {
            Release(p, MacUnwPage)
            return false
        }
        free_chunk = raw.Addr(p)
        free_idx = 0
        if prev == 0 {
            MacUnw.head.Store(free_chunk)
        } else {
            unsafe "prev is the tail MacUnwChunk slab under MacUnw.mu" {
                (*raw.PtrCast[u8, MacUnwChunk](raw.FromAddr[u8](prev))).next = free_chunk
            }
        }
    }
    unsafe "free_chunk is a committed MacUnwChunk slab" {
        (*raw.PtrCast[u8, MacUnwChunk](raw.FromAddr[u8](free_chunk))).entries[free_idx] = MacUnwEntry(base: u64(x_base), fde: fde)
    }
    return true
}

/// VmCodeRegisterUnwind registers each FDE in [x_base + offset, x_base + offset
/// + len) with libSystem's libunwind (`__register_frame`) via dlsym(RTLD_DEFAULT).
export VmCodeRegisterUnwind(x_base: uint, x_total: int, offset: int, len: int): i64 {
    if len <= 0 || (offset & 3) != 0 || offset < 0 || offset + len > x_total {
        return 22
    }
    unsafe "dlsym looks up __register_frame and __deregister_frame in libSystem; records lie inside [x_base + offset, x_base + offset + len)" {
        rf := dlsym(raw.FromAddr[u8](MacRtldDefault), raw.StrData(MacRegFrameSym))
        if raw.IsNull(rf) {
            _ = dlerror()
            return 0
        }
        df := dlsym(raw.FromAddr[u8](MacRtldDefault), raw.StrData(MacDeregFrameSym))
        if raw.IsNull(df) {
            _ = dlerror()
        } else {
            MacUnw.dereg_fn.Store(u64(raw.Addr(df)))
        }
        df_w := u64(raw.Addr(df))
        var rf_w := u64(raw.Addr(rf))
        reg := raw.Read(raw.PtrCast[u64, fn(*u8)](raw.OfMut(mut rf_w)))
        MacUnwInstallUnreg()
        MacUnwLock()
        defer MacUnwUnlock()
        start := x_base + Trunc[uint](offset)
        end := start + Trunc[uint](len)
        var p := start
        for p + 4 <= end {
            rec_len := raw.ReadUnaligned(raw.FromAddr[u32](p))
            if rec_len == 0 {
                break
            }
            if rec_len == 0xFFFF_FFFF {
                break
            }
            nxt := p + 4 + Trunc[uint](rec_len)
            if nxt > end {
                break
            }
            if rec_len >= 4 {
                cie_id := raw.ReadUnaligned(raw.FromAddr[u32](p + 4))
                if cie_id != 0 {
                    if !MacUnwAddEntry(x_base, u64(p), df_w) {
                        return -1
                    }
                    reg(raw.FromAddr[u8](p))
                }
            }
            p = nxt
        }
    }
    return 0
}

/// VmCodeUnregisterUnwind deregisters libunwind FDEs for region base x_base.
export VmCodeUnregisterUnwind(x_base: uint) {
    w := MacUnw.unreg.Load()
    if w == 0 {
        return
    }
    unsafe "w was installed by MacUnwInstallUnreg" {
        var f := raw.Read(raw.PtrCast[u64, fn(uint)](raw.Of(&w)))
        f(x_base)
    }
}

/// Snapshot of one virtual-memory page's OS state and protection.
export struct VmPageInfo {
    export ok: bool
    export reserved: bool
    export committed: bool
    export prot: u32
    export other_prot: bool
    export executable: bool
}

/// Reports whether VmQuery is implemented on this target.
export VmQuerySupported(): bool {
    return false
}

/// Page query stub on macOS (returns ok: false).
export VmQuery(addr: uint): VmPageInfo {
    _ = addr
    return VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
}
