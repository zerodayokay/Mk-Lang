// Why: std.vm lets a program change page protections and generate machine
// code at run time, and on Windows that must hold to W^X: no page is ever
// writable and executable at once.
//
// What: VmProtect, VmCode with VmCodeNew, VmCodeCommit, VmCodeDecommit,
// VmCodePerPage, VmCodeBeginWrite, VmCodeEndWrite, VmCodeProtect,
// VmCodeTestGrowFault, VmCodeFree and VmFlush.
//
// How: protection changes on committed pages (VirtualProtect), a code
// region's two views of one pagefile-backed section (the writable view kept
// PAGE_READWRITE and never executable, the executable view PAGE_EXECUTE_READ
// and never writable, so Edit/EditRange/Done need zero protection system
// calls; a decommitted page is MEM_RESET and no-access in both until it is
// committed again, when it is zeroed), and the instruction-cache flush
// (FlushInstructionCache).
// An executable view aligned past the 64 KiB allocation granularity comes
// from a section oversized by the alignment, used from its first aligned
// address. Each returns GetLastError's code or 0, so the caller can make
// vm.Error.Os.

import std.raw

const VmPageReadOnly: u32 = 0x02
const VmPageExecuteRead: u32 = 0x20
const VmPageExecuteReadWrite: u32 = 0x40
const VmFileMapWrite: u32 = 0x0002
const VmFileMapRead: u32 = 0x0004
const VmFileMapExecute: u32 = 0x0020
// SEC_RESERVE: a section whose pages are reserved, each committed later by
// VirtualAlloc(MEM_COMMIT) through a view (VmCodeCommit).
const VmSecReserve: u32 = 0x0400_0000
// MEM_RESET: the contents of committed pages are no longer wanted; they
// stay committed, and may read as before or as zero.
const VmMemReset: u32 = 0x8_0000
// INVALID_HANDLE_VALUE: a section backed by the paging file.
const VmPagefile: uint = 0xFFFF_FFFF_FFFF_FFFF
// The allocation granularity: MapViewOfFile places every view at a multiple
// of 64 KiB.
const VmGranule: int = 0x1_0000

/// VmProtect sets the protection of the committed pages [p, p + size):
/// prot 0 none, 1 read, 2 read-write (never executable: std.vm's Prot has no
/// such value). 0, or GetLastError's code (ERROR_INVALID_ADDRESS, 487, for
/// pages that are reserved but not committed).
/// O(1): one system call; allocates nothing.
export VmProtect(p: *u8, size: int, prot: u32): i64 {
    pr: u32 = if prot == 2 { PageReadWrite } else if prot == 1 { VmPageReadOnly } else { PageNoAccess }
    var old: u32 = 0
    unsafe "kernel32; [p, p + size) lies in a reservation the caller owns, and old is a local" {
        if VirtualProtect(p, Trunc[uint](size), pr, raw.OfMut(mut old)) == 0 {
            return i64(GetLastError())
        }
        return 0
    }
}

/// VmCode is a code region's two views of one section: w the writable view
/// (read-write on committed pages, never executable), x read-execute (never
/// writable), each size bytes; err GetLastError's code when it could not be
/// made (then both are null). wv and xv are the views as mapped, which w and
/// x start inside when the region is aligned past 64 KiB.
export struct VmCode {
    export w: *u8
    export x: *u8
    export err: i64
    wv: *u8
    xv: *u8
}

// VmCodeErr is a VmCode that could not be made, with the code e.
VmCodeErr(e: i64): VmCode {
    return VmCode(
        w: raw.Null[u8](),
        x: raw.Null[u8](),
        err: e,
        wv: raw.Null[u8](),
        xv: raw.Null[u8](),
    )
}

/// VmCodeNew makes a code region of size bytes whose executable view starts
/// at a multiple of align (a power of two): a pagefile-backed section
/// created PAGE_EXECUTE_READWRITE (the most any view may take), committed
/// whole (commit) or SEC_RESERVE (not commit: every page reserved until
/// VmCodeCommit), mapped once FILE_MAP_WRITE and once FILE_MAP_READ |
/// FILE_MAP_EXECUTE; the section handle is closed, the views keep it. An
/// align past 64 KiB makes the section align bytes larger and uses it from
/// the executable view's first aligned address, w at the same section
/// offset (committed whole, the extra bytes are charged too). Because w is
/// never executable and x is never writable, W^X holds without calling
/// VirtualProtect on Edit or Done. On any failure what was made is undone
/// and err holds the code.
/// O(1): three system calls (four on failure); commits nothing until written.
export VmCodeNew(size: int, align: int, commit: bool): VmCode {
    slack := if align > VmGranule { align } else { 0 }
    total := size + slack
    u := Trunc[u64](total)
    prot: u32 = if commit { VmPageExecuteReadWrite } else { VmPageExecuteReadWrite | VmSecReserve }
    unsafe "kernel32 on a handle this function owns and closes; the views are new and the caller's" {
        h := CreateFileMappingW(
            VmPagefile,
            raw.Null[u8](),
            prot,
            Trunc[u32](u >> 32),
            Trunc[u32](u),
            raw.Null[u16](),
        )
        if h == 0 {
            return VmCodeErr(i64(GetLastError()))
        }
        w := MapViewOfFile(h, VmFileMapWrite, 0, 0, Trunc[uint](total))
        if raw.IsNull(w) {
            e := i64(GetLastError())
            _ = CloseHandle(h)
            return VmCodeErr(e)
        }
        x := MapViewOfFile(h, VmFileMapRead | VmFileMapExecute, 0, 0, Trunc[uint](total))
        e := i64(GetLastError())
        _ = CloseHandle(h)
        if raw.IsNull(x) {
            _ = UnmapViewOfFile(w)
            return VmCodeErr(e)
        }
        var d: uint = 0
        if slack > 0 {
            m := Trunc[uint](align) - 1
            d = ((raw.Addr(x) + m) & ~m) - raw.Addr(x)
        }
        return VmCode(
            w: raw.FromAddr[u8](raw.Addr(w) + d),
            x: raw.FromAddr[u8](raw.Addr(x) + d),
            err: 0,
            wv: w,
            xv: x,
        )
    }
}

/// VmCodeCommit commits [offset, offset + size) of a region VmCodeNew made,
/// page-aligned and inside it, pages VmCodeDecommit took included, so that
/// every page reads zero. By runs of pages in one state (VirtualQuery on the
/// writable view): a run the section has not committed is committed through
/// the writable view with PAGE_READWRITE (VirtualAlloc(MEM_COMMIT)) and is
/// zero already; a run it has committed is one VmCodeDecommit made
/// no-access, whose contents MEM_RESET may have left, so its writable view
/// is made read-write and it is zeroed. Only then is the executable view
/// made PAGE_EXECUTE_READ over the whole range, so no stale byte runs. 0, or
/// GetLastError's code.
/// O(size) for the runs VmCodeDecommit took, which are zeroed, O(1) for the
/// rest: two system calls per run, plus one.
export VmCodeCommit(c: &VmCode, offset: int, size: int): i64 {
    var old: u32 = 0
    var mbi: [6]u64 = [0; 6]
    unsafe "kernel32; [w + offset, w + offset + size) and [x + offset, x + offset + size) lie in the caller's views, and mbi and old are locals" {
        var at := raw.Addr(c.w) + Trunc[uint](offset)
        end := at + Trunc[uint](size)
        for at < end {
            // MEMORY_BASIC_INFORMATION: BaseAddress, AllocationBase,
            // AllocationProtect, RegionSize, then State (the low half of
            // the fifth word).
            if VirtualQuery(
                raw.FromAddr[u8](at),
                raw.PtrCast[u64, u8](raw.DataMut(mut mbi)),
                48,
            ) == 0 {
                return i64(GetLastError())
            }
            var stop := Trunc[uint](mbi[0]) + Trunc[uint](mbi[3])
            if stop > end || stop <= at {
                stop = end
            }
            p := raw.FromAddr[u8](at)
            if raw.IsNull(VirtualAlloc(p, stop - at, MemCommit, PageReadWrite)) {
                return i64(GetLastError())
            }
            if Trunc[u32](mbi[4]) == MemCommit {
                raw.Fill(p, 0, Trunc[int](stop - at))
            }
            at = stop
        }
        if VirtualProtect(
            raw.FromAddr[u8](raw.Addr(c.x) + Trunc[uint](offset)),
            Trunc[uint](size),
            VmPageExecuteRead,
            raw.OfMut(mut old),
        ) == 0 {
            return i64(GetLastError())
        }
        return 0
    }
}

/// VmCodeDecommit drops the contents of the committed pages [offset, offset
/// + size) of c and takes away all access: the executable view becomes
/// PAGE_NOACCESS, the writable view's pages are marked MEM_RESET (their
/// contents are no longer wanted: the memory manager may drop them without
/// writing them to the paging file, and touches none that are not in
/// memory), then the writable view becomes PAGE_NOACCESS too, so a read,
/// write or call through either faults until VmCodeCommit, which zeroes
/// them. A section's committed page cannot be decommitted on its own
/// (VirtualFree refuses a mapped view, 87), so the pages keep their commit
/// charge until VmCodeFree. 0, or GetLastError's code.
/// O(1): three system calls; touches no page and allocates nothing.
export VmCodeDecommit(c: &VmCode, offset: int, size: int): i64 {
    var old: u32 = 0
    unsafe "kernel32; [w + offset, w + offset + size) is committed and read-write in the caller's writable view, [x + offset, x + offset + size) in its executable view, and old is a local" {
        w := raw.FromAddr[u8](raw.Addr(c.w) + Trunc[uint](offset))
        if VirtualProtect(
            raw.FromAddr[u8](raw.Addr(c.x) + Trunc[uint](offset)),
            Trunc[uint](size),
            PageNoAccess,
            raw.OfMut(mut old),
        ) == 0 {
            return i64(GetLastError())
        }
        if raw.IsNull(VirtualAlloc(w, Trunc[uint](size), VmMemReset, PageNoAccess)) {
            return i64(GetLastError())
        }
        if VirtualProtect(w, Trunc[uint](size), PageNoAccess, raw.OfMut(mut old)) == 0 {
            return i64(GetLastError())
        }
        return 0
    }
}

/// VmCodePerPage is false on Windows: the separate writable view stays
/// PAGE_READWRITE and never executable while the executable view stays
/// PAGE_EXECUTE_READ, so Edit, EditRange and Done need no VirtualProtect calls.
/// O(1); allocates nothing.
export VmCodePerPage(c: &VmCode): bool {
    return false
}

/// VmCodeBeginWrite is a no-op on Windows (VmCodeProtect unseals committed
/// pages of the writable view). O(1); allocates nothing.
export VmCodeBeginWrite(c: &VmCode): i64 {
    return 0
}

/// VmCodeEndWrite is a no-op on Windows (VmCodeProtect seals committed pages
/// of the writable view). O(1); allocates nothing.
export VmCodeEndWrite(c: &VmCode) {
}

/// VmCodeTestGrowFault has std/sys/macos's contract; Windows keeps no table of
/// threads holding a JIT write window, so it returns false. For tests only.
/// O(1); allocates nothing.
export VmCodeTestGrowFault(on: bool): bool {
    return false
}

/// VmCodeProtect sets the writable view's committed pages [offset, offset +
/// size) to PAGE_READWRITE (writable) or PAGE_READONLY (sealed); the
/// executable view is untouched. 0, or GetLastError's code.
/// O(1): one system call; allocates nothing.
export VmCodeProtect(c: &VmCode, offset: int, size: int, writable: bool): i64 {
    pr: u32 = if writable { PageReadWrite } else { VmPageReadOnly }
    var old: u32 = 0
    unsafe "kernel32; [w + offset, w + offset + size) lies in the caller's writable view" {
        p := raw.FromAddr[u8](raw.Addr(c.w) + Trunc[uint](offset))
        if VirtualProtect(p, Trunc[uint](size), pr, raw.OfMut(mut old)) == 0 {
            return i64(GetLastError())
        }
        return 0
    }
}

/// VmCodeFree unmaps both views VmCodeNew made.
/// O(1): two system calls; gives back the region. Allocates nothing.
export VmCodeFree(c: &VmCode, size: int) {
    unsafe "kernel32; both views are the caller's and no longer used" {
        _ = UnmapViewOfFile(c.wv)
        _ = UnmapViewOfFile(c.xv)
    }
}

/// VmFlush makes code written through a region's writable view visible to
/// execution at [x, x + n): FlushInstructionCache, which Windows documents
/// as required after writing code, though x86_64 keeps the caches coherent.
/// O(1): one system call; allocates nothing.
export VmFlush(x: *u8, n: int) {
    unsafe "kernel32; [x, x + n) is a view the caller owns" {
        _ = FlushInstructionCache(GetCurrentProcess(), x, Trunc[uint](n))
    }
}

const WinUnwPage: int = 4096
const WinUnwSlots: int = 127

struct WinUnwEntry {
    base: u64
    table: u64
}

struct WinUnwChunk {
    next: uint
    pad: uint
    entries: [127]WinUnwEntry
}

struct WinUnwState {
    mu: raw.Atomic[u32]
    head: raw.Atomic[uint]
    unreg: raw.Atomic[u64]
}

var WinUnw: WinUnwState = Zero[WinUnwState]()

WinUnwLock() {
    // Edge: seq_cst acquire of WinUnw.mu; pairs with WinUnwUnlock's release
    // store so prior chunk-list mutations are visible.
    for !WinUnw.mu.Cas(0, 1) {
        unsafe "kernel32 yield while contended" {
            _ = SwitchToThread()
        }
    }
}

WinUnwUnlock() {
    // Edge: release store (order 2) on WinUnw.mu; publishes chunk-list and
    // entry mutations to the next WinUnwLock Cas.
    WinUnw.mu.StoreOrd(0, 2)
}

WinUnwUnregAll(x_base: uint) {
    WinUnwLock()
    defer WinUnwUnlock()
    // Edge: serialized by WinUnw.mu (acquired in WinUnwLock); reads head
    // published before the previous WinUnwUnlock.
    var cur := WinUnw.head.Load()
    for cur != 0 {
        var nxt: uint = 0
        unsafe "cur is a committed WinUnwChunk slab under WinUnw.mu" {
            ch := raw.PtrCast[u8, WinUnwChunk](raw.FromAddr[u8](cur))
            nxt = (*ch).next
            for k in 0..WinUnwSlots {
                if (*ch).entries[k].base == u64(x_base) {
                    tbl := (*ch).entries[k].table
                    (*ch).entries[k].base = 0
                    (*ch).entries[k].table = 0
                    _ = RtlDeleteFunctionTable(raw.FromAddr[u8](Trunc[uint](tbl)))
                }
            }
        }
        cur = nxt
    }
}

WinUnwInstallUnreg() {
    var f: fn(uint) = WinUnwUnregAll
    unsafe "f's bytes are a function pointer written before the atomic hook stores it" {
        // Edge: seq_cst release publication of WinUnwUnregAll; pairs with
        // VmCodeUnregisterUnwind's unreg.Load.
        WinUnw.unreg.Store(raw.Read(raw.PtrCast[fn(uint), u64](raw.Of(&f))))
    }
}

/// VmCodeRegisterUnwind registers a Win64 `.pdata` RUNTIME_FUNCTION array
/// at [x_base + offset, x_base + offset + len) with base address x_base via
/// RtlAddFunctionTable. Returns 0 on success, -1 on OOM, or GetLastError's code.
export VmCodeRegisterUnwind(x_base: uint, x_total: int, offset: int, len: int): i64 {
    if len <= 0 || len % 12 != 0 || offset < 0 || offset + len > x_total {
        return 87
    }
    tbl_addr := x_base + Trunc[uint](offset)
    WinUnwInstallUnreg()
    WinUnwLock()
    defer WinUnwUnlock()
    var free_chunk: uint = 0
    var free_idx: int = -1
    // Edge: serialized by WinUnw.mu (acquired in WinUnwLock); reads head
    // published before the previous WinUnwUnlock.
    var cur := WinUnw.head.Load()
    var prev: uint = 0
    for cur != 0 {
        var nxt: uint = 0
        unsafe "cur is a committed WinUnwChunk slab under WinUnw.mu" {
            ch := raw.PtrCast[u8, WinUnwChunk](raw.FromAddr[u8](cur))
            nxt = (*ch).next
            for k in 0..WinUnwSlots {
                var b := (*ch).entries[k].base
                if b == u64(x_base) && (*ch).entries[k].table == u64(tbl_addr) {
                    _ = RtlDeleteFunctionTable(raw.FromAddr[u8](tbl_addr))
                    (*ch).entries[k].base = 0
                    (*ch).entries[k].table = 0
                    b = 0
                }
                if b == 0 && free_chunk == 0 {
                    free_chunk = cur
                    free_idx = k
                }
            }
        }
        prev = cur
        cur = nxt
    }
    if free_chunk == 0 {
        p := Reserve(WinUnwPage, WinUnwPage)
        if raw.IsNull(p) {
            return -1
        }
        if !Commit(p, WinUnwPage) {
            Release(p, WinUnwPage)
            return -1
        }
        free_chunk = raw.Addr(p)
        free_idx = 0
        if prev == 0 {
            // Edge: serialized by WinUnw.mu; publishes the zero-committed
            // first chunk before WinUnwUnlock's release store.
            WinUnw.head.Store(free_chunk)
        } else {
            unsafe "prev is the tail WinUnwChunk slab under WinUnw.mu" {
                (*raw.PtrCast[u8, WinUnwChunk](raw.FromAddr[u8](prev))).next = free_chunk
            }
        }
    }
    unsafe "free_chunk is a committed WinUnwChunk slab and tbl_addr holds len/12 RUNTIME_FUNCTION entries" {
        if RtlAddFunctionTable(raw.FromAddr[u8](tbl_addr), Trunc[u32](len / 12), x_base) == 0 {
            e := i64(GetLastError())
            return if e != 0 { e } else { 87 }
        }
        ch := raw.PtrCast[u8, WinUnwChunk](raw.FromAddr[u8](free_chunk))
        (*ch).entries[free_idx] = WinUnwEntry(base: u64(x_base), table: u64(tbl_addr))
    }
    return 0
}

/// VmCodeUnregisterUnwind unregisters every dynamic function table
/// previously registered for region base x_base.
export VmCodeUnregisterUnwind(x_base: uint) {
    // Edge: seq_cst acquire pairing with WinUnwInstallUnreg's unreg.Store so
    // the unregister function pointer is visible.
    w := WinUnw.unreg.Load()
    if w == 0 {
        return
    }
    unsafe "w was installed by WinUnwInstallUnreg" {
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

const VmMemCommit: u32 = 0x1000
const VmMemReserve: u32 = 0x2000
const VmPageExec: u32 = 0x10
const VmPageExecRead: u32 = 0x20
const VmPageExecRW: u32 = 0x40
const VmPageExecWC: u32 = 0x80

/// Reports whether VmQuery is implemented on Windows.
export VmQuerySupported(): bool {
    return true
}

/// Queries OS page reservation/commit state and protection at `addr` via VirtualQuery.
export VmQuery(addr: uint): VmPageInfo {
    var mbi: [6]u64 = [0; 6]
    var n: uint = 0
    unsafe "kernel32; mbi is a local 48-byte MEMORY_BASIC_INFORMATION" {
        n = VirtualQuery(raw.FromAddr[u8](addr), raw.PtrCast[u64, u8](raw.DataMut(mut mbi)), 48)
    }
    if n < 48 {
        return Zero[VmPageInfo]()
    }
    // MEMORY_BASIC_INFORMATION x64 layout:
    // [0] BaseAddress, [1] AllocationBase, [2] AllocationProtect(lo u32),
    // [3] RegionSize, [4] State(lo u32) | Protect(hi u32).
    alloc_prot := Trunc[u32](mbi[2] & 0xFFFF_FFFF)
    state := Trunc[u32](mbi[4] & 0xFFFF_FFFF)
    prot_raw := Trunc[u32](mbi[4] >> 32)
    is_res := state == VmMemReserve
    is_com := state == VmMemCommit
    eff := if is_com { prot_raw } else { alloc_prot }
    var norm: u32 = 0
    var other := false
    if eff == PageNoAccess {
        norm = 0
    } else if eff == VmPageReadOnly {
        norm = 1
    } else if eff == PageReadWrite {
        norm = 2
    } else {
        other = true
    }
    is_exec := is_com && (eff == VmPageExec || eff == VmPageExecRead || eff == VmPageExecRW || eff == VmPageExecWC)
    return VmPageInfo(
        ok: true,
        reserved: is_res,
        committed: is_com,
        prot: norm,
        other_prot: other,
        executable: is_exec,
    )
}
