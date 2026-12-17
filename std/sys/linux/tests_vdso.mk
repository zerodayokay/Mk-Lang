// Why: Now and WallNow call into the vDSO image the kernel mapped (vdso.mk,
// clock.mk). A parse that accepted a malformed image would call a wrong
// address; one that missed the real image would keep the system call.
// What: test blocks of std.sys on Linux: the live vDSO defines
// clock_gettime and rt.Init's ClockInit took it; its readings lie between
// system-call readings; a copy of the live image with any one field
// broken, or cut short, resolves to nothing, and with DT_HASH or the version
// tables removed still resolves; the DT_HASH and DT_GNU_HASH counts on small
// tables; StackAuxv, and the system-call clock when there is no
// AT_SYSINFO_EHDR.
// How: the live image is found through /proc/self/auxv, independently of
// the initial stack ClockInit read, and copied into a frame buffer that
// each check changes and restores. Run by `mk test --std=std.sys --target
// x86_64-linux -run Vdso`.

import std.raw

// VdsoCopyBytes holds a copy of the live image (the x86_64 vDSO is two
// pages).
const VdsoCopyBytes: int = 16384
// VdsoAuxvWords is the /proc/self/auxv read: 64 type and value pairs.
const VdsoAuxvWords: int = 128
// Clock reads each comparison makes, and how far a vDSO wall-clock read may
// lie from the system-call reads around it (a clock set in between).
const VdsoRounds: int = 10_000
const VdsoWallSlack: i64 = 1_000_000_000
// A dynamic tag no part of the parse reads (DT_SYMBOLIC): writing it over
// an entry's tag removes the entry.
const VdsoNoTag: u64 = 16
// EM_AARCH64, ET_EXEC, ELFCLASS32, ELFDATA2MSB, STT_OBJECT, STB_LOCAL,
// SHN_ABS and PF_R, the wrong values written.
const VdsoArm64: u64 = 183
const VdsoTypeExec: u64 = 2
const VdsoClass32: u64 = 1
const VdsoData2Msb: u64 = 2
const VdsoSttObject: u64 = 1
const VdsoStbLocal: u64 = 0
const VdsoShnAbs: u64 = 0xFFF1
const VdsoPfR: u64 = 4

// VdsoProcEhdr is AT_SYSINFO_EHDR from /proc/self/auxv, 0 when it is
// missing or procfs cannot be read.
VdsoProcEhdr(): uint {
    var buf: [VdsoAuxvWords]u64 = [0; VdsoAuxvWords]
    var got := 0
    unsafe "system calls; buf is this frame's, and reads stay inside it" {
        r := Syscall(
            Nrs().openat,
            AtFdcwd,
            raw.Addr(raw.StrData("/proc/self/auxv\u{0}")),
            ORdOnly | OCloExec,
            0,
            0,
            0,
        )
        if IsErr(r) {
            return 0
        }
        fd := Trunc[uint](r)
        p := raw.PtrCast[u64, u8](raw.DataMut(mut buf))
        for got < VdsoAuxvWords * 8 {
            n := Syscall(
                Nrs().read,
                fd,
                raw.Addr(raw.Offset(p, got)),
                Trunc[uint](VdsoAuxvWords * 8 - got),
                0,
                0,
                0,
            )
            if n == -4 {
                continue
            }
            if IsErr(n) || n == 0 {
                break
            }
            got += Trunc[int](n)
        }
        _ = Syscall(Nrs().close, fd, 0, 0, 0, 0, 0)
    }
    var i := 0
    for i + 1 < got / 8 && buf[i] != AtNull {
        if buf[i] == u64(AtSysinfoEhdr) {
            return Trunc[uint](buf[i + 1])
        }
        i += 2
    }
    return 0
}

// VdsoSysClock is clock id's reading by system call, in nanoseconds.
VdsoSysClock(id: i32): i64 {
    var ts: [2]i64 = [0; 2]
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

// VdsoLiveSpan is the length of the live image's segment.
VdsoLiveSpan(ehdr: uint): int {
    unsafe "the kernel maps the vDSO's first page whole at ehdr" {
        return VdsoSpan(raw.Slice(raw.FromAddr[u8](ehdr), VdsoHeadBytes), ElfMachineX64)
    }
}

// VdsoClockOf is VdsoSym for the clock in img read at base.
VdsoClockOf(img: []u8, base: uint): uint {
    return VdsoSym(img, base, ElfMachineX64, VdsoClockName, VdsoClockVersion)
}

// VdsoPut writes v's low width bytes at at, little-endian.
VdsoPut(b: mut []u8, at: int, width: int, v: u64) {
    for k in 0..width {
        b[at + k] = Trunc[u8](v >> (8 * k))
    }
}

// VdsoBroken is VdsoClockOf of img[..n] at base with width bytes at at
// replaced by v; img is as it was after.
VdsoBroken(img: mut []u8, n: int, base: uint, at: int, width: int, v: u64): uint {
    var old: [8]u8 = [0; 8]
    for k in 0..width {
        old[k] = img[at + k]
    }
    VdsoPut(img, at, width, v)
    r := VdsoClockOf(img[..n], base)
    for k in 0..width {
        img[at + k] = old[k]
    }
    return r
}

// VdsoDynEntry is the offset in img of t's dynamic entry with tag, -1 when
// there is none.
VdsoDynEntry(img: []u8, t: &VdsoTables, tag: u64): int {
    var d := t.dyn
    for d + Trunc[int](ElfDynBytes) <= t.span {
        g := VdsoU64(img, Cast[u64](d))
        if g == tag {
            return d
        }
        if g == DtNull {
            return -1
        }
        d += Trunc[int](ElfDynBytes)
    }
    return -1
}

// VdsoPhdr is the offset in img of its first program header of type ty
// (and, for PT_LOAD, file offset 0), -1 when there is none.
VdsoPhdr(img: []u8, ty: u64): int {
    phoff := VdsoU64(img, EhPhoff)
    for j in 0..Trunc[int](VdsoU16(img, EhPhnum)) {
        p := phoff + Cast[u64](j) * ElfPhdrBytes
        if VdsoU32(img, p) == ty && (ty != PtLoad || VdsoU64(img, p + PhOffset) == 0) {
            return Trunc[int](p)
        }
    }
    return -1
}

// VdsoStrAt is the offset in img of the string want in t's string table,
// -1 when it is not there.
VdsoStrAt(img: []u8, t: &VdsoTables, want: str): int {
    for at in 0..t.strsz {
        if VdsoStrIs(img, t, Cast[u64](at), want) {
            return t.strs + at
        }
    }
    return -1
}

test "Vdso the live vDSO defines clock_gettime, rt.Init's ClockInit took it, and without it the clock is the system call's" {
    if Target.arch != Arch.X64 {
        return
    }
    ehdr := VdsoProcEhdr()
    Assert(ehdr != 0)
    a := VdsoClock(ehdr)
    span := VdsoLiveSpan(ehdr)
    Assert(a != 0 && span > 0)
    Assert(a > ehdr && a < ehdr + Cast[uint](span))
    // Edge: none needed: ClockInit stored it at rt.Init, on this thread.
    Assert(Clock.vdso.Load() == u64(a))
    unsafe "the live image's segment is mapped (VdsoLiveSpan)" {
        img := raw.Slice(raw.FromAddr[u8](ehdr), span)
        // The weak alias is the same function.
        Assert(VdsoSym(img, ehdr, ElfMachineX64, "clock_gettime", VdsoClockVersion) == a)
        // A name the vDSO does not define, and a version it does not have.
        Assert(VdsoSym(img, ehdr, ElfMachineX64, "__vdso_clock_gettimf", VdsoClockVersion) == 0)
        Assert(VdsoSym(img, ehdr, ElfMachineX64, VdsoClockName, "LINUX_2.7") == 0)
        // When the image has both hash tables, they count the same symbols.
        t := VdsoParse(img, ElfMachineX64)
        h := VdsoDynEntry(img, &t, DtHash)
        g := VdsoDynEntry(img, &t, DtGnuHash)
        Assert(h >= 0 || g >= 0)
        if h >= 0 && g >= 0 {
            hc := VdsoHashCount(img, VdsoAt(VdsoU64(img, Cast[u64](h) + DynVal), t.vaddr, span))
            gc := VdsoGnuCount(img, VdsoAt(VdsoU64(img, Cast[u64](g) + DynVal), t.vaddr, span))
            Assert(hc == t.count && gc == t.count)
        }
    }
    // No AT_SYSINFO_EHDR, or a misaligned one: no vDSO, and Now and WallNow
    // make the system call.
    Assert(VdsoClock(0) == 0)
    Assert(VdsoClock(ehdr + 8) == 0)
    ClockInit(0)
    // Edge: none needed: this thread's own Store above.
    Assert(Clock.vdso.Load() == 0)
    for _ in 0..VdsoRounds {
        s0 := VdsoSysClock(ClockMonotonic)
        v := Now()
        Assert(s0 <= v && v <= VdsoSysClock(ClockMonotonic))
    }
    ClockInit(ehdr)
    // Edge: none needed: this thread's own Store above.
    Assert(Clock.vdso.Load() == u64(a))
}

test "Vdso Now lies between system-call readings, and WallNow next to them" {
    for _ in 0..VdsoRounds {
        s0 := VdsoSysClock(ClockMonotonic)
        v := Now()
        s1 := VdsoSysClock(ClockMonotonic)
        Assert(s0 <= v && v <= s1)
        w0 := VdsoSysClock(ClockRealtime)
        w := WallNow()
        w1 := VdsoSysClock(ClockRealtime)
        Assert(w >= w0 - VdsoWallSlack && w <= w1 + VdsoWallSlack)
    }
}

test "Vdso a copy of the live image with one field broken, or cut short, resolves to nothing" {
    if Target.arch != Arch.X64 {
        return
    }
    ehdr := VdsoProcEhdr()
    span := VdsoLiveSpan(ehdr)
    Assert(span > 0 && span <= VdsoCopyBytes)
    var buf: [VdsoCopyBytes]u8 = [0; VdsoCopyBytes]
    unsafe "the live image's segment is mapped (VdsoLiveSpan) and fits buf" {
        raw.Copy(raw.DataMut(mut buf), raw.FromAddr[u8](ehdr), span)
    }
    a := VdsoClock(ehdr)
    // The copy, read as if mapped at ehdr, is the live image.
    Assert(a != 0 && VdsoClockOf(buf[..span], ehdr) == a)
    t := VdsoParse(buf[..span], ElfMachineX64)
    i := VdsoIndex(buf[..span], &t, VdsoClockName, VdsoClockVersion)
    Assert(t.span == span && i > 0)
    s := t.sym + i * Trunc[int](ElfSymBytes)
    load := VdsoPhdr(buf[..span], PtLoad)
    dyn := VdsoPhdr(buf[..span], PtDynamic)
    Assert(load >= 0 && dyn >= 0)
    edge := t.vaddr + Cast[u64](span)
    // The header: magic, class, byte order, version, type, machine, program
    // header size, count and offset.
    Assert(VdsoBroken(mut buf, span, ehdr, 0, 1, 0x7E) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, EiClass, 1, VdsoClass32) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, EiData, 1, VdsoData2Msb) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, EiVersion, 1, 0) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, Trunc[int](EhType), 2, VdsoTypeExec) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, Trunc[int](EhMachine), 2, VdsoArm64) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, Trunc[int](EhPhentsize), 2, 32) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, Trunc[int](EhPhnum), 2, 0) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, Trunc[int](EhPhoff), 8, 0xFFFF_FFFF_FFFF_FFF0) == 0)
    // The segment: longer than the image or VdsoMaxBytes, shorter than its
    // headers, not executable; PT_DYNAMIC outside it or empty.
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        load + Trunc[int](PhFilesz),
        8,
        Cast[u64](span + 1),
    ) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, load + Trunc[int](PhFilesz), 8, 1 << 40) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, load + Trunc[int](PhFilesz), 8, ElfHeaderBytes) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, load + Trunc[int](PhFlags), 4, VdsoPfR) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, dyn + Trunc[int](PhOffset), 8, Cast[u64](span)) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, dyn + Trunc[int](PhFilesz), 8, 0) == 0)
    // The dynamic entries: tables outside the segment, a string table past
    // its end, another symbol size, a symbol count past the table.
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        VdsoDynEntry(buf[..span], &t, DtSymtab) + 8,
        8,
        edge,
    ) == 0)
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        VdsoDynEntry(buf[..span], &t, DtStrtab) + 8,
        8,
        edge,
    ) == 0)
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        VdsoDynEntry(buf[..span], &t, DtStrsz) + 8,
        8,
        1 << 32,
    ) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, VdsoDynEntry(buf[..span], &t, DtSyment) + 8, 8, 16) == 0)
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        VdsoDynEntry(buf[..span], &t, DtVersym) + 8,
        8,
        edge,
    ) == 0)
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        VdsoDynEntry(buf[..span], &t, DtVerdef) + 8,
        8,
        edge,
    ) == 0)
    h := VdsoDynEntry(buf[..span], &t, DtHash)
    if h >= 0 {
        nchain := VdsoAt(
            VdsoU64(buf[..span], Cast[u64](h) + DynVal),
            t.vaddr,
            span,
        ) + Trunc[int](HashNchain)
        Assert(VdsoBroken(mut buf, span, ehdr, nchain, 4, 1 << 30) == 0)
    }
    // The symbol: an object, a local, undefined, absolute, its value outside
    // the segment, its name outside the string table, a version the image
    // does not define.
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        s + Trunc[int](SymInfo),
        1,
        (StbGlobal << SymBindShift) | VdsoSttObject,
    ) == 0)
    Assert(VdsoBroken(
        mut buf,
        span,
        ehdr,
        s + Trunc[int](SymInfo),
        1,
        (VdsoStbLocal << SymBindShift) | SttFunc,
    ) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, s + Trunc[int](SymShndx), 2, ShnUndef) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, s + Trunc[int](SymShndx), 2, VdsoShnAbs) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, s + Trunc[int](SymValue), 8, edge) == 0)
    Assert(VdsoBroken(mut buf, span, ehdr, s, 4, Cast[u64](t.strsz)) == 0)
    if t.versym > 0 {
        Assert(VdsoBroken(mut buf, span, ehdr, t.versym + i * 2, 2, 0x7FFE) == 0)
    }
    // The version's own name changed.
    v := VdsoStrAt(buf[..span], &t, VdsoClockVersion)
    if v >= 0 && t.verdef > 0 {
        Assert(VdsoBroken(mut buf, span, ehdr, v + VdsoClockVersion.Len() - 1, 1, 0x37) == 0)
    }
    // Cut short: the segment no longer fits, the header no longer fits.
    Assert(VdsoClockOf(buf[..span - 1], ehdr) == 0)
    Assert(VdsoClockOf(buf[..Trunc[int](ElfHeaderBytes) - 1], ehdr) == 0)
    Assert(VdsoClockOf(buf[..0], ehdr) == 0)
    // Every change was undone.
    Assert(VdsoClockOf(buf[..span], ehdr) == a)
}

test "Vdso a copy of the live image without DT_HASH, or without version tables, still resolves" {
    if Target.arch != Arch.X64 {
        return
    }
    ehdr := VdsoProcEhdr()
    span := VdsoLiveSpan(ehdr)
    Assert(span > 0 && span <= VdsoCopyBytes)
    var buf: [VdsoCopyBytes]u8 = [0; VdsoCopyBytes]
    unsafe "the live image's segment is mapped (VdsoLiveSpan) and fits buf" {
        raw.Copy(raw.DataMut(mut buf), raw.FromAddr[u8](ehdr), span)
    }
    a := VdsoClock(ehdr)
    t := VdsoParse(buf[..span], ElfMachineX64)
    i := VdsoIndex(buf[..span], &t, VdsoClockName, VdsoClockVersion)
    Assert(a != 0 && i > 0)
    // DT_GNU_HASH alone counts the symbols.
    h := VdsoDynEntry(buf[..span], &t, DtHash)
    if h >= 0 && VdsoDynEntry(buf[..span], &t, DtGnuHash) >= 0 {
        Assert(VdsoBroken(mut buf, span, ehdr, h, 8, VdsoNoTag) == a)
    }
    // Without DT_VERSYM or DT_VERDEF every symbol is unversioned; a symbol
    // whose index is VER_NDX_GLOBAL is too; the hidden bit is ignored.
    vs := VdsoDynEntry(buf[..span], &t, DtVersym)
    vd := VdsoDynEntry(buf[..span], &t, DtVerdef)
    if vs >= 0 && vd >= 0 {
        Assert(VdsoBroken(mut buf, span, ehdr, vs, 8, VdsoNoTag) == a)
        Assert(VdsoBroken(mut buf, span, ehdr, vd, 8, VdsoNoTag) == a)
        ver := VdsoU16(buf[..span], Cast[u64](t.versym + i * 2))
        Assert(VdsoBroken(mut buf, span, ehdr, t.versym + i * 2, 2, VerNdxGlobal) == a)
        Assert(VdsoBroken(mut buf, span, ehdr, t.versym + i * 2, 2, ver | (VersymIndex + 1)) == a)
    }
    // Without any hash table nothing counts the symbols.
    g := VdsoDynEntry(buf[..span], &t, DtGnuHash)
    if h >= 0 && g >= 0 {
        VdsoPut(mut buf, h, 8, VdsoNoTag)
        Assert(VdsoBroken(mut buf, span, ehdr, g, 8, VdsoNoTag) == 0)
        VdsoPut(mut buf, h, 8, DtHash)
    }
    Assert(VdsoClockOf(buf[..span], ehdr) == a)
}

// VdsoGnu is VdsoGnuCount over a table of nbuckets 2, symoffset 3 and one
// bloom word, with buckets b0 and b1 and chain words c3, c4 and c5 (symbols
// 3 to 5), the first n bytes of it.
VdsoGnu(b0: u32, b1: u32, c3: u32, c4: u32, c5: u32, n: int): int {
    var w: [10]u32 = [2, 3, 1, 0, 0, 0, b0, b1, c3, c4]
    var buf: [44]u8 = [0; 44]
    for k in 0..10 {
        VdsoPut(mut buf, k * 4, 4, u64(w[k]))
    }
    VdsoPut(mut buf, 40, 4, u64(c5))
    return VdsoGnuCount(buf[..n], 0)
}

test "Vdso the DT_GNU_HASH count ends at the last chain's end bit, and DT_HASH's is nchain" {
    // Buckets 3 and 5; symbol 4 ends the first chain, 5 the second.
    Assert(VdsoGnu(3, 5, 0x10, 0x11, 0x21, 44) == 6)
    Assert(VdsoGnu(5, 3, 0x10, 0x11, 0x21, 44) == 6)
    // Every bucket empty: only the symbols below symoffset.
    Assert(VdsoGnu(0, 0, 0, 0, 0, 44) == 3)
    // The last chain has no end bit, or is cut short: no count.
    Assert(VdsoGnu(3, 5, 0x10, 0x11, 0x20, 44) == -1)
    Assert(VdsoGnu(3, 5, 0x10, 0x11, 0x21, 40) == -1)
    // The buckets cut short, the header cut short, no table.
    Assert(VdsoGnu(3, 5, 0x10, 0x11, 0x21, 28) == -1)
    Assert(VdsoGnu(3, 5, 0x10, 0x11, 0x21, 12) == -1)
    Assert(VdsoGnu(3, 5, 0x10, 0x11, 0x21, 44) == 6)
    var b: [8]u8 = [1, 0, 0, 0, 7, 0, 0, 0]
    Assert(VdsoHashCount(b[..], 0) == 7)
    Assert(VdsoHashCount(b[..7], 0) == -1)
    Assert(VdsoHashCount(b[..], -1) == -1)
    Assert(VdsoHashCount(b[..], 4) == -1)
}

test "Vdso StackAuxv reads an entry of the start stack's vector, and 0 when it is missing" {
    // argc 1, argv[0], NULL, envp[0], NULL, (AT_PAGESZ, 4096),
    // (AT_SYSINFO_EHDR, 0x7000_0000), AT_NULL.
    var has: [11]u64 = [
        1,
        0x1000,
        0,
        0x2000,
        0,
        AtPagesz,
        4096,
        u64(AtSysinfoEhdr),
        0x7000_0000,
        0,
        0,
    ]
    // argc 0, NULL, NULL, (AT_PAGESZ, 4096), AT_NULL.
    var lacks: [7]u64 = [0, 0, 0, AtPagesz, 4096, 0, 0]
    unsafe "has and lacks are this frame's, laid out as start stacks" {
        Assert(StackAuxv(raw.PtrCast[u64, u8](raw.DataMut(mut has)), AtSysinfoEhdr) == 0x7000_0000)
        Assert(StackAuxv(raw.PtrCast[u64, u8](raw.DataMut(mut has)), 6) == 4096)
        Assert(StackAuxv(raw.PtrCast[u64, u8](raw.DataMut(mut has)), 3) == 0)
        Assert(StackAuxv(raw.PtrCast[u64, u8](raw.DataMut(mut lacks)), AtSysinfoEhdr) == 0)
        Assert(StackAuxv(raw.PtrCast[u64, u8](raw.DataMut(mut lacks)), 6) == 4096)
    }
    Assert(StackAuxv(raw.Null[u8](), AtSysinfoEhdr) == 0)
}
