// Why: std.vm (JIT code, guarded memory) and std.linux need protection
// changes, executable memory that is never writable and executable at once,
// and a raw system call.
//
// What: VmProtect, VmCode with VmCodeNew, VmCodeCommit, VmCodeDecommit,
// VmCodePerPage, VmCodeBeginWrite, VmCodeEndWrite, VmCodeProtect,
// VmCodeTestGrowFault, VmCodeFree, VmFlush and RawSyscall.
//
// How: a code region is two views of one memfd (W^X: the writable mapping
// PROT_READ|PROT_WRITE and the executable mapping PROT_READ|PROT_EXEC on
// committed pages, never one page both; both PROT_NONE elsewhere). An
// aligned executable view is mapped MAP_FIXED into an oversized anonymous
// reservation whose ends are then unmapped; a decommit punches the pages
// out of the memfd (MADV_REMOVE). Each call returns the kernel's errno
// (positive) or 0, so the caller can make vm.Error.Os(code).

import std.raw

const VmProtRead: uint = 1
const VmProtExec: uint = 4
const VmMapShared: uint = 0x01
// MFD_CLOEXEC (include/uapi/linux/memfd.h): the code region's fd is never
// inherited by a child.
const MfdCloexec: uint = 1
// MFD_EXEC (Linux 6.3, the same header): the memfd may be mapped
// executable even under sysctl vm.memfd_noexec=1 or 2.
// An older kernel refuses the unknown flag with EINVAL, and then the
// memfd is made without it, as before 6.3, when every memfd was executable.
const MfdExec: uint = 0x10
const VmEinval: int = -22
// MADV_REMOVE (include/uapi/asm-generic/mman-common.h): frees a shared
// mapping's backing store over the range, so the memfd's pages read as zero
// afterwards; the mapping must be shared and writable.
const VmMadvRemove: uint = 9

/// VmErrno is a raw result's errno, 0 when it is not an error.
/// O(1); allocates nothing.
VmErrno(r: int): i64 {
    return if IsErr(r) { i64(-r) } else { 0 }
}

/// VmProtect sets the protection of [p, p + size), page-aligned and inside
/// a reservation the caller owns: prot 0 none, 1 read, 2 read-write (never
/// executable: std.vm's Prot has no such value). 0, or the errno.
/// O(1): one system call; allocates nothing.
export VmProtect(p: *u8, size: int, prot: u32): i64 {
    pr: uint = if prot == 2 { ProtRW } else if prot == 1 { VmProtRead } else { ProtNone }
    unsafe "system call; [p, p + size) lies in a reservation the caller owns" {
        return VmErrno(Syscall(Nrs().mprotect, raw.Addr(p), Trunc[uint](size), pr, 0, 0, 0))
    }
}

/// VmCode is a code region's two views of one memfd: w the writable view
/// (read-only while sealed, read-write during Edit), x read-execute, each
/// size bytes; err the errno when it could not be made (then both are null).
export struct VmCode {
    export w: *u8
    export x: *u8
    export err: i64
}

// VmName is the memfd's name, as /proc/<pid>/maps shows it ("memfd:mk-code").
const VmName: str = "mk-code\0"

/// VmCodeNew makes a code region of size bytes (a whole number of pages)
/// whose executable view starts at a multiple of align (a power of two):
/// memfd_create (MFD_EXEC where the kernel knows it), ftruncate, then one
/// MAP_SHARED read-write (never executable) mapping and one read-execute
/// (never writable) mapping of the same pages (commit), or both with no
/// access until VmCodeCommit (not commit); the fd is closed, the mappings
/// keep the memory. Because w is never executable and x is never writable,
/// Edit, EditRange and Done need zero mprotect system calls. An align past
/// the page size reserves size + align bytes of address space, maps x
/// MAP_FIXED at its first aligned address and unmaps the rest. On any
/// failure what was made is undone and err holds the errno.
/// O(1): five system calls (six on a kernel before 6.3, up to three more
/// for an align past the page size); commits nothing until written.
export VmCodeNew(size: int, align: int, commit: bool): VmCode {
    wp: uint = if commit { ProtRW } else { ProtNone }
    xp: uint = if commit { VmProtRead | VmProtExec } else { ProtNone }
    unsafe "system calls on an fd this function owns and closes; the mappings are new and the caller's" {
        var fd := Syscall(Nrs().memfd_create, raw.Addr(raw.StrData(VmName)), MfdCloexec | MfdExec, 0, 0, 0, 0)
        if fd == VmEinval {
            fd = Syscall(Nrs().memfd_create, raw.Addr(raw.StrData(VmName)), MfdCloexec, 0, 0, 0, 0)
        }
        if IsErr(fd) {
            return VmCode(w: raw.Null[u8](), x: raw.Null[u8](), err: VmErrno(fd))
        }
        ufd := Trunc[uint](fd)
        t := Syscall(Nrs().ftruncate, ufd, Trunc[uint](size), 0, 0, 0, 0)
        if IsErr(t) {
            _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
            return VmCode(w: raw.Null[u8](), x: raw.Null[u8](), err: VmErrno(t))
        }
        w := Syscall(Nrs().mmap, 0, Trunc[uint](size), wp, VmMapShared, ufd, 0)
        if IsErr(w) {
            _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
            return VmCode(w: raw.Null[u8](), x: raw.Null[u8](), err: VmErrno(w))
        }
        x := VmMapAligned(ufd, size, align, xp)
        _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
        if IsErr(x) {
            _ = Syscall(Nrs().munmap, Trunc[uint](w), Trunc[uint](size), 0, 0, 0, 0)
            return VmCode(w: raw.Null[u8](), x: raw.Null[u8](), err: VmErrno(x))
        }
        return VmCode(w: raw.FromAddr[u8](Trunc[uint](w)), x: raw.FromAddr[u8](Trunc[uint](x)), err: 0)
    }
}

// VmMapAligned maps size bytes of the memfd fd MAP_SHARED with protection
// prot at a multiple of align: the kernel's choice when align is at most a
// page, else inside a reservation of size + align bytes, whose unused ends
// are unmapped. The raw result: the address, or -errno.
VmMapAligned(fd: uint, size: int, align: int, prot: uint): int {
    n := Trunc[uint](size)
    unsafe "system calls on a reservation this function makes; the mapping returned is the caller's" {
        if align <= PageSize() {
            return Syscall(Nrs().mmap, 0, n, prot, VmMapShared, fd, 0)
        }
        a := Trunc[uint](align)
        r := Syscall(Nrs().mmap, 0, n + a, ProtNone, MapPrivate | MapAnonymous | MapNoReserve, 0xFFFF_FFFF_FFFF_FFFF, 0)
        if IsErr(r) {
            return r
        }
        lo := Trunc[uint](r)
        at := (lo + a - 1) & ~(a - 1)
        x := Syscall(Nrs().mmap, at, n, prot, VmMapShared | MapFixed, fd, 0)
        if IsErr(x) {
            _ = Syscall(Nrs().munmap, lo, n + a, 0, 0, 0, 0)
            return x
        }
        if at > lo {
            _ = Syscall(Nrs().munmap, lo, at - lo, 0, 0, 0, 0)
        }
        if lo + a > at {
            _ = Syscall(Nrs().munmap, at + n, lo + a - at, 0, 0, 0, 0)
        }
        return x
    }
}

/// VmCodeCommit commits [offset, offset + size) of a region VmCodeNew made
/// with commit false, page-aligned and inside it: the writable view's pages
/// become read-write (never executable), then the executable view's pages
/// become read-execute (never writable); the memfd supplies pages on touch,
/// so nothing is charged before it. When the second mprotect fails the first
/// is undone. 0, or the errno.
/// O(1): two system calls; allocates nothing.
export VmCodeCommit(c: &VmCode, offset: int, size: int): i64 {
    o := Trunc[uint](offset)
    n := Trunc[uint](size)
    unsafe "system calls; both ranges lie in the caller's views" {
        e := Syscall(Nrs().mprotect, raw.Addr(c.w) + o, n, ProtRW, 0, 0, 0)
        if IsErr(e) {
            return VmErrno(e)
        }
        x := Syscall(Nrs().mprotect, raw.Addr(c.x) + o, n, VmProtRead | VmProtExec, 0, 0, 0)
        if IsErr(x) {
            _ = Syscall(Nrs().mprotect, raw.Addr(c.w) + o, n, ProtNone, 0, 0, 0)
            return VmErrno(x)
        }
        return 0
    }
}

/// VmCodeDecommit drops the contents and the memory of the committed pages
/// [offset, offset + size) of c and takes away all access: madvise
/// MADV_REMOVE on the writable view punches them out of the memfd (both
/// views read zero there afterwards), then both views become PROT_NONE, so
/// an access through either faults until VmCodeCommit. 0, or the errno.
/// O(1): three system calls; allocates nothing.
export VmCodeDecommit(c: &VmCode, offset: int, size: int): i64 {
    o := Trunc[uint](offset)
    n := Trunc[uint](size)
    unsafe "system calls; both ranges lie in the caller's views, committed" {
        e := Syscall(Nrs().madvise, raw.Addr(c.w) + o, n, VmMadvRemove, 0, 0, 0)
        if IsErr(e) {
            return VmErrno(e)
        }
        x := Syscall(Nrs().mprotect, raw.Addr(c.x) + o, n, ProtNone, 0, 0, 0)
        if IsErr(x) {
            return VmErrno(x)
        }
        return VmErrno(Syscall(Nrs().mprotect, raw.Addr(c.w) + o, n, ProtNone, 0, 0, 0))
    }
}

/// VmCodePerPage is false on Linux: the separate writable view stays
/// PROT_READ|PROT_WRITE (never PROT_EXEC) while the executable view stays
/// PROT_READ|PROT_EXEC, so Edit, EditRange and Done need no mprotect calls.
/// O(1); allocates nothing.
export VmCodePerPage(c: &VmCode): bool {
    return false
}

/// VmCodeBeginWrite is a no-op on Linux (VmCodeProtect unseals committed
/// pages of the writable view). O(1); allocates nothing.
export VmCodeBeginWrite(c: &VmCode): i64 {
    return 0
}

/// VmCodeEndWrite is a no-op on Linux (VmCodeProtect seals committed pages of
/// the writable view). O(1); allocates nothing.
export VmCodeEndWrite(c: &VmCode) {
}

/// VmCodeTestGrowFault has std/sys/macos's contract; Linux keeps no table of
/// threads holding a JIT write window, so it returns false. For tests only.
/// O(1); allocates nothing.
export VmCodeTestGrowFault(on: bool): bool {
    return false
}

/// VmCodeProtect sets the writable view's committed pages [offset, offset +
/// size) to PROT_READ|PROT_WRITE (writable) or PROT_READ (sealed); the
/// executable view is untouched. 0, or the errno.
/// O(1): one system call; allocates nothing.
export VmCodeProtect(c: &VmCode, offset: int, size: int, writable: bool): i64 {
    pr: uint = if writable { ProtRW } else { VmProtRead }
    unsafe "system call; [w + offset, w + offset + size) lies in the caller's writable view" {
        return VmErrno(Syscall(Nrs().mprotect, raw.Addr(c.w) + Trunc[uint](offset), Trunc[uint](size), pr, 0, 0, 0))
    }
}

/// VmCodeFree unmaps both views VmCodeNew made of size bytes.
/// O(1): two system calls; gives back the region. Allocates nothing.
export VmCodeFree(c: &VmCode, size: int) {
    unsafe "system calls; both views are the caller's and no longer used" {
        _ = Syscall(Nrs().munmap, raw.Addr(c.w), Trunc[uint](size), 0, 0, 0, 0)
        _ = Syscall(Nrs().munmap, raw.Addr(c.x), Trunc[uint](size), 0, 0, 0, 0)
    }
}

/// VmFlush makes code written through a region's writable view visible to
/// execution through its executable view at [x, x + n). On x86_64 the
/// instruction cache is coherent with stores (Intel SDM vol. 3, 11.6), so a
/// fence suffices. aarch64 cleans each data cache line to the point of
/// unification (dc cvau) and invalidates each instruction cache line (ic
/// ivau), at the line sizes CTR_EL0 states (Arm ARM, B2.4.4), then
/// synchronizes the pipeline (isb). Linux lets EL0 read CTR_EL0 and run
/// both maintenance instructions.
/// O(n / line); allocates nothing.
export VmFlush(x: *u8, n: int) {
    if Target.arch == Arch.Arm64 {
        if n <= 0 {
            return
        }
        lo := raw.Addr(x)
        hi := lo + Trunc[uint](n)
        unsafe "cache maintenance over [x, x + n), which the caller's region holds; it writes no memory" {
            asm("mrs {c}, ctr_el0\nmov {s}, #4\nubfx {t}, {c}, #16, #4\nlsl {t}, {s}, {t}\nsub {u}, {t}, #1\nbic {p}, {lo}, {u}\n1:\ndc cvau, {p}\nadd {p}, {p}, {t}\ncmp {p}, {hi}\nb.lo 1b\ndsb ish\nand {t}, {c}, #15\nlsl {t}, {s}, {t}\nsub {u}, {t}, #1\nbic {p}, {lo}, {u}\n2:\nic ivau, {p}\nadd {p}, {p}, {t}\ncmp {p}, {hi}\nb.lo 2b\ndsb ish\nisb",
                c: out(reg) _, s: out(reg) _, t: out(reg) _, u: out(reg) _, p: out(reg) _, lo: in(reg) lo, hi: in(reg) hi, options(nostack))
        }
    } else {
        raw.Fence()
    }
}

/// RawSyscall is std.linux's Syscall: the kernel's raw result, -4095 to -1
/// being -errno. It passes no Mk memory of its own: what each
/// argument means is the call's.
/// O(1): one system call. Allocates nothing.
export RawSyscall(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint, a4: uint, a5: uint): int {
    unsafe "std.linux.Syscall is unsafe only (E1101): its caller justifies every argument" {
        return Syscall(nr, a0, a1, a2, a3, a4, a5)
    }
}

const LinUnwPage: int = 4096
const LinUnwSlots: int = 127
const LinRegFrameSym: str = "__register_frame\0"
const LinDeregFrameSym: str = "__deregister_frame\0"

struct LinUnwEntry {
    base: u64
    table: u64
}

struct LinUnwChunk {
    next: uint
    pad: uint
    entries: [127]LinUnwEntry
}

struct LinUnwState {
    mu: raw.Atomic[u32]
    head: raw.Atomic[uint]
    unreg: raw.Atomic[u64]
    dereg_fn: raw.Atomic[u64]
}

var LinUnw: LinUnwState = LinUnwState(mu: raw.Atomic[u32].New(0), head: raw.Atomic[uint].New(0), unreg: raw.Atomic[u64].New(0), dereg_fn: raw.Atomic[u64].New(0))

LinUnwLock() {
    // Edge: seq_cst acquire of LinUnw.mu; pairs with LinUnwUnlock's release
    // store so prior chunk-list mutations are visible.
    for !LinUnw.mu.Cas(0, 1) {
        ThreadYield()
    }
}

LinUnwUnlock() {
    // Edge: release store (order 2) on LinUnw.mu; publishes chunk-list and
    // entry mutations to the next LinUnwLock Cas.
    LinUnw.mu.StoreOrd(0, 2)
}

LinUnwUnregAll(x_base: uint) {
    LinUnwLock()
    defer LinUnwUnlock()
    // Edge: seq_cst; dereg_fn is stored before LinUnwInstallUnreg publishes
    // unreg, and head is serialized by LinUnw.mu (acquired by LinUnwLock).
    df := LinUnw.dereg_fn.Load()
    var cur := LinUnw.head.Load()
    for cur != 0 {
        var nxt: uint = 0
        unsafe "cur is a committed LinUnwChunk slab under LinUnw.mu" {
            ch := raw.PtrCast[u8, LinUnwChunk](raw.FromAddr[u8](cur))
            nxt = (*ch).next
            for k in 0..LinUnwSlots {
                if (*ch).entries[k].base == u64(x_base) {
                    tbl := (*ch).entries[k].table
                    (*ch).entries[k].base = 0
                    (*ch).entries[k].table = 0
                    if df != 0 && tbl != 0 {
                        var df_w := df
                        dereg := raw.Read(raw.PtrCast[u64, fn(*u8)](raw.OfMut(mut df_w)))
                        dereg(raw.FromAddr[u8](Trunc[uint](tbl)))
                    }
                }
            }
        }
        cur = nxt
    }
}

LinUnwInstallUnreg() {
    var f: fn(uint) = LinUnwUnregAll
    unsafe "f's bytes are a function pointer written before the atomic hook stores it" {
        // Edge: seq_cst release publication of LinUnwUnregAll and prior
        // dereg_fn store; pairs with VmCodeUnregisterUnwind's unreg.Load.
        LinUnw.unreg.Store(raw.Read(raw.PtrCast[fn(uint), u64](raw.Of(&f))))
    }
}

/// VmCodeRegisterUnwind notifies dynamically linked libgcc/libunwind
/// (`__register_frame`) of a zero-terminated `.eh_frame` table at
/// [x_base + offset, x_base + offset + len) when available via dlsym. Static
/// Linux builds return 0 and rely on std.rt's `.eh_frame` unwinder.
export VmCodeRegisterUnwind(x_base: uint, x_total: int, offset: int, len: int): i64 {
    if len <= 0 || (offset & 3) != 0 || offset < 0 || offset + len > x_total {
        return 22
    }
    var dw := LibcFn(LcDlsym)
    if dw == 0 || len < 4 {
        return 0
    }
    tbl_addr := x_base + Trunc[uint](offset)
    var zero_term := false
    unsafe "tbl_addr + len - 4 is inside the committed executable mapping" {
        zero_term = raw.ReadUnaligned(raw.FromAddr[u32](tbl_addr + Trunc[uint](len - 4))) == 0
    }
    if !zero_term {
        return 0
    }
    unsafe "dlsym via LibcFn looks up C unwind registration symbols when dynamic" {
        sym := raw.Read(raw.PtrCast[u64, fn(*u8, *u8): *u8](raw.OfMut(mut dw)))
        rf := sym(raw.Null[u8](), raw.StrData(LinRegFrameSym))
        df := sym(raw.Null[u8](), raw.StrData(LinDeregFrameSym))
        if raw.IsNull(rf) {
            return 0
        }
        if !raw.IsNull(df) {
            // Edge: seq_cst; stored before LinUnwInstallUnreg publishes unreg,
            // and every dlsym resolves the same __deregister_frame symbol.
            LinUnw.dereg_fn.Store(u64(raw.Addr(df)))
        }
        LinUnwInstallUnreg()
        LinUnwLock()
        defer LinUnwUnlock()
        var free_chunk: uint = 0
        var free_idx: int = -1
        // Edge: serialized by LinUnw.mu (acquired in LinUnwLock); reads head
        // published before the previous LinUnwUnlock.
        var cur := LinUnw.head.Load()
        var prev: uint = 0
        for cur != 0 {
            ch := raw.PtrCast[u8, LinUnwChunk](raw.FromAddr[u8](cur))
            nxt := (*ch).next
            for k in 0..LinUnwSlots {
                if (*ch).entries[k].base == u64(x_base) && (*ch).entries[k].table == u64(tbl_addr) {
                    if !raw.IsNull(df) {
                        var df_w := u64(raw.Addr(df))
                        dereg := raw.Read(raw.PtrCast[u64, fn(*u8)](raw.OfMut(mut df_w)))
                        dereg(raw.FromAddr[u8](tbl_addr))
                    }
                    (*ch).entries[k].base = 0
                    (*ch).entries[k].table = 0
                }
                if (*ch).entries[k].base == 0 && free_chunk == 0 {
                    free_chunk = cur
                    free_idx = k
                }
            }
            prev = cur
            cur = nxt
        }
        if free_chunk == 0 {
            p := Reserve(LinUnwPage, LinUnwPage)
            if raw.IsNull(p) {
                return -1
            }
            if !Commit(p, LinUnwPage) {
                Release(p, LinUnwPage)
                return -1
            }
            free_chunk = raw.Addr(p)
            free_idx = 0
            if prev == 0 {
                // Edge: serialized by LinUnw.mu; publishes the zero-committed
                // first chunk before LinUnwUnlock's release store.
                LinUnw.head.Store(free_chunk)
            } else {
                (*raw.PtrCast[u8, LinUnwChunk](raw.FromAddr[u8](prev))).next = free_chunk
            }
        }
        var rf_w := u64(raw.Addr(rf))
        reg := raw.Read(raw.PtrCast[u64, fn(*u8)](raw.OfMut(mut rf_w)))
        reg(raw.FromAddr[u8](tbl_addr))
        (*raw.PtrCast[u8, LinUnwChunk](raw.FromAddr[u8](free_chunk))).entries[free_idx] = LinUnwEntry(base: u64(x_base), table: u64(tbl_addr))
    }
    return 0
}

/// VmCodeUnregisterUnwind deregisters OS `.eh_frame` entries for region x_base.
export VmCodeUnregisterUnwind(x_base: uint) {
    // Edge: seq_cst acquire pairing with LinUnwInstallUnreg's unreg.Store so
    // dereg_fn and the unregister function pointer are visible.
    w := LinUnw.unreg.Load()
    if w == 0 {
        return
    }
    unsafe "w was installed by LinUnwInstallUnreg" {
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

/// Reports whether VmQuery is implemented on Linux.
export VmQuerySupported(): bool {
    return true
}

VmHexDigit(b: u8): int {
    if b >= 48 && b <= 57 {
        return int(b - 48)
    }
    if b >= 97 && b <= 102 {
        return int(b - 87)
    }
    if b >= 65 && b <= 70 {
        return int(b - 55)
    }
    return -1
}

VmParseMapsLine(line: []u8, addr: uint): VmPageInfo {
    n := line.Len()
    var i := 0
    var start: u64 = 0
    var sd := 0
    for i < n {
        d := VmHexDigit(line[i])
        if d < 0 {
            break
        }
        if sd >= 16 {
            return VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
        }
        start = (start << 4) | Cast[u64](d)
        sd += 1
        i += 1
    }
    if sd == 0 || i >= n || line[i] != 45 {
        return VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
    }
    i += 1
    var end: u64 = 0
    var ed := 0
    for i < n {
        d := VmHexDigit(line[i])
        if d < 0 {
            break
        }
        if ed >= 16 {
            return VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
        }
        end = (end << 4) | Cast[u64](d)
        ed += 1
        i += 1
    }
    if ed == 0 || i + 4 >= n || line[i] != 32 {
        return VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
    }
    uaddr := u64(addr)
    if uaddr < start || uaddr >= end {
        return VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
    }
    r := line[i + 1] == b'r'
    w := line[i + 2] == b'w'
    x := line[i + 3] == b'x'
    if !r && !w && !x {
        return VmPageInfo(ok: true, reserved: true, committed: false, prot: 0, other_prot: false, executable: false)
    }
    var norm: u32 = 0
    var other := false
    if x {
        other = true
    } else if r && w {
        norm = 2
    } else if r {
        norm = 1
    } else {
        other = true
    }
    return VmPageInfo(ok: true, reserved: false, committed: true, prot: norm, other_prot: other, executable: x)
}

/// Queries OS page reservation/commit state and protection at `addr` via `/proc/self/maps`.
export VmQuery(addr: uint): VmPageInfo {
    var fd: int = -1
    unsafe "Linux openat(/proc/self/maps, O_RDONLY|O_CLOEXEC)" {
        fd = Syscall(Nrs().openat, AtFdcwd, raw.Addr(raw.StrData("/proc/self/maps\u{0}")), ORdOnly | OCloExec, 0, 0, 0)
    }
    if IsErr(fd) {
        return VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
    }
    ufd := Trunc[uint](fd)
    var buf: [4096]u8 = [0; 4096]
    var line: [256]u8 = [0; 256]
    var llen := 0
    var trunc := false
    var res := VmPageInfo(ok: false, reserved: false, committed: false, prot: 0, other_prot: false, executable: false)
    for !res.ok {
        var got: int = 0
        unsafe "Linux read on local /proc/self/maps fd into local buf" {
            got = Syscall(Nrs().read, ufd, raw.Addr(raw.DataMut(mut buf)), 4096, 0, 0, 0)
        }
        if got == -4 {
            continue
        }
        if got <= 0 {
            break
        }
        for i in 0..got {
            c := buf[i]
            if c == 10 {
                if llen > 0 {
                    cand := VmParseMapsLine(line[..llen], addr)
                    if cand.ok {
                        res = cand
                        break
                    }
                }
                llen = 0
                trunc = false
            } else if !trunc {
                if llen < 256 {
                    line[llen] = c
                    llen += 1
                } else {
                    trunc = true
                }
            }
        }
    }
    if !res.ok && llen > 0 {
        cand := VmParseMapsLine(line[..llen], addr)
        if cand.ok {
            res = cand
        }
    }
    unsafe "Linux close on local /proc/self/maps fd" {
        _ = Syscall(Nrs().close, ufd, 0, 0, 0, 0, 0)
    }
    return res
}
