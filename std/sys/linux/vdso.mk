// Why: a clock read by system call enters the kernel, several times the cost
// of the read itself; the kernel maps a vDSO into every process whose
// clock_gettime reads the clock in user space, but a static executable has
// no dynamic loader to find it.
//
// What: VdsoClock (the vDSO's clock_gettime from its AT_SYSINFO_EHDR
// address), StackAuxv (an auxiliary vector entry from the initial stack), and
// the parse VdsoClock is made of: VdsoSpan, VdsoParse, VdsoIndex and
// VdsoSym, over byte slices so tests can feed them any image.
//
// How: VdsoSpan reads the ELF header and program headers and returns the
// length of the loadable segment that starts at the image's first byte;
// VdsoParse walks PT_DYNAMIC inside that segment for DT_SYMTAB, DT_STRTAB,
// DT_HASH or DT_GNU_HASH (only to count the symbols), DT_VERSYM and
// DT_VERDEF; VdsoIndex scans the symbols for a defined function of the name
// and version. Every read is checked against the segment first and every
// loop is bounded by it, so a malformed image answers 0 (the caller keeps
// the system call) and never faults or panics. The vDSO is not relocated:
// the table addresses in its dynamic section and its symbol values are
// link-time addresses, moved to the mapping by the segment's p_vaddr (the
// load bias is the mapping's address less it). The lookup is the one of
// glibc's dl-vdso and the kernel's tools/testing/selftests/vDSO/parse_vdso.c.

import std.raw

// AtSysinfoEhdr is AT_SYSINFO_EHDR (include/uapi/linux/auxvec.h): the
// address of the vDSO's ELF header.
const AtSysinfoEhdr: uint = 33

// VdsoHeadBytes is how much of the image VdsoClock reads before it knows
// the segment's length: the smallest Linux page, mapped whole from the
// page-aligned AT_SYSINFO_EHDR whatever the kernel's page size.
const VdsoHeadBytes: int = 4096
// VdsoMaxBytes bounds the segment VdsoSpan accepts (the x86_64 vDSO is two
// pages).
const VdsoMaxBytes: u64 = 1 << 20

// The x86_64 vDSO's clock_gettime and the version it is defined with
// (arch/x86/entry/vdso/vdso.lds.S).
const VdsoClockName: str = "__vdso_clock_gettime"
const VdsoClockVersion: str = "LINUX_2.6"

// ELF64 sizes (the System V gABI, <elf.h>): the header, a program header, a
// dynamic entry, a symbol, an Elf64_Verdef and an Elf64_Verdaux, and the
// Elf64_Half and Elf64_Word of the hash and version tables.
const ElfHeaderBytes: u64 = 64
const ElfPhdrBytes: u64 = 56
const ElfDynBytes: u64 = 16
const ElfSymBytes: u64 = 24
const ElfVerdefBytes: u64 = 20
const ElfVerdauxBytes: u64 = 8
const ElfHalfBytes: u64 = 2
const ElfWordBytes: u64 = 4
// "\x7fELF" read as a little-endian word, and e_ident's EI_CLASS, EI_DATA
// and EI_VERSION with the values accepted: ELFCLASS64, ELFDATA2LSB,
// EV_CURRENT.
const ElfMagic: u64 = 0x464C_457F
const EiClass: int = 4
const EiData: int = 5
const EiVersion: int = 6
const ElfClass64: u8 = 2
const ElfData2Lsb: u8 = 1
const ElfIdentVersion: u8 = 1
// e_type ET_DYN; e_machine EM_X86_64.
const ElfTypeDyn: u64 = 3
const ElfMachineX64: u16 = 62
// Header field offsets: e_type, e_machine, e_phoff, e_phentsize, e_phnum.
const EhType: u64 = 16
const EhMachine: u64 = 18
const EhPhoff: u64 = 32
const EhPhentsize: u64 = 54
const EhPhnum: u64 = 56
// Program header field offsets (p_flags, p_offset, p_vaddr, p_filesz), the
// types PT_LOAD and PT_DYNAMIC, and PF_X.
const PhFlags: u64 = 4
const PhOffset: u64 = 8
const PhVaddr: u64 = 16
const PhFilesz: u64 = 32
const PtLoad: u64 = 1
const PtDynamic: u64 = 2
const PfX: u64 = 1
// A dynamic entry's d_val offset, and the tags read.
const DynVal: u64 = 8
const DtNull: u64 = 0
const DtHash: u64 = 4
const DtStrtab: u64 = 5
const DtSymtab: u64 = 6
const DtStrsz: u64 = 10
const DtSyment: u64 = 11
const DtGnuHash: u64 = 0x6FFF_FEF5
const DtVersym: u64 = 0x6FFF_FFF0
const DtVerdef: u64 = 0x6FFF_FFFC
// Symbol field offsets (st_info, st_shndx, st_value; st_name is at 0);
// st_info's type is its low nibble and its binding the high one.
const SymInfo: u64 = 4
const SymShndx: u64 = 6
const SymValue: u64 = 8
const SymTypeMask: u64 = 0xF
const SymBindShift: u64 = 4
const SttFunc: u64 = 2
const StbGlobal: u64 = 1
const StbWeak: u64 = 2
// SHN_UNDEF, and SHN_LORESERVE, where the special sections (ABS, COMMON)
// start: neither is a function's section.
const ShnUndef: u64 = 0
const ShnLoReserve: u64 = 0xFF00
// A versym's index bits (bit 15 is "hidden"), VER_NDX_GLOBAL (unversioned),
// VER_FLG_BASE (the file's own name), and the Elf64_Verdef field offsets
// vd_flags, vd_ndx, vd_aux and vd_next.
const VersymIndex: u64 = 0x7FFF
const VerNdxGlobal: u64 = 1
const VerFlgBase: u64 = 1
const VdFlags: u64 = 2
const VdNdx: u64 = 4
const VdAux: u64 = 12
const VdNext: u64 = 16
// DT_HASH's nchain word, after nbucket.
const HashNchain: u64 = 4
// DT_GNU_HASH's header: nbuckets, symoffset and bloom_size words (then
// bloom_shift), followed by the 8-byte bloom words of ELF64; a chain word's
// low bit ends its chain.
const GnuSymoffset: u64 = 4
const GnuBloomSize: u64 = 8
const GnuHeaderBytes: u64 = 16
const GnuBloomBytes: u64 = 8
const GnuChainEnd: u64 = 1

// VdsoTables is where VdsoParse found an image's tables, as byte offsets in
// it; span 0 when the image was refused. versym and verdef are 0 when the
// image has none.
struct VdsoTables {
    // The loadable segment's length: every offset below is inside it.
    span: int
    // The segment's link-time address (p_vaddr).
    vaddr: u64
    // PT_DYNAMIC's offset.
    dyn: int
    // The symbol table's offset and its symbol count.
    sym: int
    count: int
    // The string table's offset and size.
    strs: int
    strsz: int
    // DT_VERSYM's and DT_VERDEF's offsets, 0 for none.
    versym: int
    verdef: int
}

// VdsoRefused is the tables of an image VdsoParse refused.
VdsoRefused(): VdsoTables {
    return VdsoTables(span: 0, vaddr: 0, dyn: 0, sym: 0, count: 0, strs: 0, strsz: 0, versym: 0, verdef: 0)
}

// VdsoIn reports whether size bytes at off lie in b, without overflow.
VdsoIn(b: []u8, off: u64, size: u64): bool {
    n := Cast[u64](b.Len())
    return off <= n && size <= n - off
}

// VdsoU16, VdsoU32 and VdsoU64 read little-endian words at at, which the
// caller checked with VdsoIn.
VdsoU16(b: []u8, at: u64): u64 {
    i := Trunc[int](at)
    return u64(b[i]) | (u64(b[i + 1]) << 8)
}

VdsoU32(b: []u8, at: u64): u64 {
    return VdsoU16(b, at) | (VdsoU16(b, at + 2) << 16)
}

VdsoU64(b: []u8, at: u64): u64 {
    return VdsoU32(b, at) | (VdsoU32(b, at + 4) << 32)
}

// VdsoSpan is the length of the loadable segment that starts at the first
// byte of the ELF image whose first bytes are head: a little-endian ELF64
// shared object for machine, its program headers in head and in the
// segment, the segment at most VdsoMaxBytes. 0 for anything else. The
// length may exceed head's. O(program headers); allocates nothing.
VdsoSpan(head: []u8, machine: u16): int {
    if !VdsoIn(head, 0, ElfHeaderBytes) {
        return 0
    }
    if VdsoU32(head, 0) != ElfMagic || head[EiClass] != ElfClass64 || head[EiData] != ElfData2Lsb ||
        head[EiVersion] != ElfIdentVersion {
        return 0
    }
    if VdsoU16(head, EhType) != ElfTypeDyn || VdsoU16(head, EhMachine) != u64(machine) ||
        VdsoU16(head, EhPhentsize) != ElfPhdrBytes {
        return 0
    }
    phoff := VdsoU64(head, EhPhoff)
    phnum := VdsoU16(head, EhPhnum)
    if phnum == 0 || !VdsoIn(head, phoff, phnum * ElfPhdrBytes) {
        return 0
    }
    for j in 0..Trunc[int](phnum) {
        p := phoff + Cast[u64](j) * ElfPhdrBytes
        if VdsoU32(head, p) == PtLoad && VdsoU64(head, p + PhOffset) == 0 {
            size := VdsoU64(head, p + PhFilesz)
            if size < phoff + phnum * ElfPhdrBytes || size > VdsoMaxBytes {
                return 0
            }
            return Trunc[int](size)
        }
    }
    return 0
}

// VdsoAt is the offset, in a segment of span bytes at link address vaddr,
// of link address addr; -1 when it lies outside the segment.
VdsoAt(addr: u64, vaddr: u64, span: int): int {
    if addr < vaddr || addr - vaddr >= Cast[u64](span) {
        return -1
    }
    return Trunc[int](addr - vaddr)
}

// VdsoParse finds the tables of the ELF image img (VdsoSpan's image, at
// least its segment long): the segment must be executable and hold
// PT_DYNAMIC and every table it names, DT_SYMENT (when present) must be an
// Elf64_Sym's size, and DT_HASH or, without it, DT_GNU_HASH must count the
// symbols, all of which lie in the segment. VdsoRefused (span 0)
// otherwise. O(segment bytes) at worst; allocates nothing.
VdsoParse(img: []u8, machine: u16): VdsoTables {
    span := VdsoSpan(img, machine)
    if span == 0 || span > img.Len() {
        return VdsoRefused()
    }
    b := img[..span]
    phoff := VdsoU64(b, EhPhoff)
    phnum := Trunc[int](VdsoU16(b, EhPhnum))
    var vaddr: u64 = 0
    var exec := false
    var load := false
    var dyn: u64 = 0
    var dynsz: u64 = 0
    for j in 0..phnum {
        p := phoff + Cast[u64](j) * ElfPhdrBytes
        ty := VdsoU32(b, p)
        if ty == PtLoad && !load && VdsoU64(b, p + PhOffset) == 0 {
            vaddr = VdsoU64(b, p + PhVaddr)
            exec = (VdsoU32(b, p + PhFlags) & PfX) != 0
            load = true
        } else if ty == PtDynamic {
            dyn = VdsoU64(b, p + PhOffset)
            dynsz = VdsoU64(b, p + PhFilesz)
        }
    }
    if !exec || dynsz < ElfDynBytes || !VdsoIn(b, dyn, dynsz) {
        return VdsoRefused()
    }
    var symtab: u64 = 0
    var strtab: u64 = 0
    var strsz: u64 = 0
    var hash: u64 = 0
    var gnu: u64 = 0
    var versym: u64 = 0
    var verdef: u64 = 0
    for k in 0..Trunc[int](dynsz / ElfDynBytes) {
        d := dyn + Cast[u64](k) * ElfDynBytes
        tag := VdsoU64(b, d)
        v := VdsoU64(b, d + DynVal)
        if tag == DtNull {
            break
        }
        if tag == DtSyment && v != ElfSymBytes {
            return VdsoRefused()
        }
        if tag == DtSymtab {
            symtab = v
        } else if tag == DtStrtab {
            strtab = v
        } else if tag == DtStrsz {
            strsz = v
        } else if tag == DtHash {
            hash = v
        } else if tag == DtGnuHash {
            gnu = v
        } else if tag == DtVersym {
            versym = v
        } else if tag == DtVerdef {
            verdef = v
        }
    }
    sym := VdsoAt(symtab, vaddr, span)
    strs := VdsoAt(strtab, vaddr, span)
    if sym < 0 || strs < 0 || !VdsoIn(b, Cast[u64](strs), strsz) {
        return VdsoRefused()
    }
    count := if hash != 0 {
        VdsoHashCount(b, VdsoAt(hash, vaddr, span))
    } else if gnu != 0 {
        VdsoGnuCount(b, VdsoAt(gnu, vaddr, span))
    } else {
        0
    }
    if count <= 0 || !VdsoIn(b, Cast[u64](sym), Cast[u64](count) * ElfSymBytes) {
        return VdsoRefused()
    }
    vs := if versym == 0 { 0 } else { VdsoAt(versym, vaddr, span) }
    vd := if verdef == 0 { 0 } else { VdsoAt(verdef, vaddr, span) }
    if vs < 0 || vd < 0 || (vs > 0 && !VdsoIn(b, Cast[u64](vs), Cast[u64](count) * ElfHalfBytes)) {
        return VdsoRefused()
    }
    return VdsoTables(span: span, vaddr: vaddr, dyn: Trunc[int](dyn), sym: sym, count: count, strs: strs,
        strsz: Trunc[int](strsz), versym: vs, verdef: vd)
}

// VdsoHashCount is the symbol count of the DT_HASH table at off: its nchain
// word. -1 when the header is outside b.
VdsoHashCount(b: []u8, off: int): int {
    if off < 0 || !VdsoIn(b, Cast[u64](off), HashNchain + ElfWordBytes) {
        return -1
    }
    return Trunc[int](VdsoU32(b, Cast[u64](off) + HashNchain))
}

// VdsoGnuCount is the symbol count of the DT_GNU_HASH table at off: one
// past the last symbol of the chain the highest bucket starts, whose chain
// word has the end bit; symoffset when every bucket is empty. -1 when a word
// it needs is outside b or the chain runs off b's end.
VdsoGnuCount(b: []u8, off: int): int {
    if off < 0 || !VdsoIn(b, Cast[u64](off), GnuHeaderBytes) {
        return -1
    }
    o := Cast[u64](off)
    nbuckets := VdsoU32(b, o)
    symoffset := VdsoU32(b, o + GnuSymoffset)
    buckets := o + GnuHeaderBytes + VdsoU32(b, o + GnuBloomSize) * GnuBloomBytes
    if !VdsoIn(b, buckets, nbuckets * ElfWordBytes) {
        return -1
    }
    var top: u64 = 0
    for k in 0..Trunc[int](nbuckets) {
        v := VdsoU32(b, buckets + Cast[u64](k) * ElfWordBytes)
        if v > top {
            top = v
        }
    }
    if top < symoffset {
        return Trunc[int](symoffset)
    }
    chain := buckets + nbuckets * ElfWordBytes
    var i := top
    for VdsoIn(b, chain + (i - symoffset) * ElfWordBytes, ElfWordBytes) {
        if (VdsoU32(b, chain + (i - symoffset) * ElfWordBytes) & GnuChainEnd) != 0 {
            return Trunc[int](i + 1)
        }
        i += 1
    }
    return -1
}

// VdsoStrIs reports whether the string at index at of t's string table is
// want, NUL-terminated inside the table.
VdsoStrIs(b: []u8, t: &VdsoTables, at: u64, want: str): bool {
    w := want.AsBytes()
    n := Cast[u64](w.Len())
    if at >= Cast[u64](t.strsz) || n >= Cast[u64](t.strsz) - at {
        return false
    }
    s := Trunc[int](Cast[u64](t.strs) + at)
    for k in 0..w.Len() {
        if b[s + k] != w[k] {
            return false
        }
    }
    return b[s + w.Len()] == 0
}

// VdsoVersionIs reports whether symbol i of t has version: its DT_VERSYM
// index (bit 15 off) names the DT_VERDEF entry, not the file's own
// (VER_FLG_BASE), whose first name is version. An image with either table
// missing, or a symbol of index VER_NDX_GLOBAL or below, is unversioned,
// which is accepted. The entry walk is bounded by the segment.
VdsoVersionIs(b: []u8, t: &VdsoTables, i: int, version: str): bool {
    if t.versym == 0 || t.verdef == 0 {
        return true
    }
    ver := VdsoU16(b, Cast[u64](t.versym) + Cast[u64](i) * ElfHalfBytes) & VersymIndex
    if ver <= VerNdxGlobal {
        return true
    }
    var d := Cast[u64](t.verdef)
    for _ in 0..Trunc[int](Cast[u64](t.span) / ElfVerdefBytes) {
        if !VdsoIn(b, d, ElfVerdefBytes) {
            return false
        }
        if (VdsoU16(b, d + VdFlags) & VerFlgBase) == 0 && (VdsoU16(b, d + VdNdx) & VersymIndex) == ver {
            aux := d + VdsoU32(b, d + VdAux)
            return VdsoIn(b, aux, ElfVerdauxBytes) && VdsoStrIs(b, t, VdsoU32(b, aux), version)
        }
        next := VdsoU32(b, d + VdNext)
        if next == 0 {
            return false
        }
        d += next
    }
    return false
}

// VdsoIndex is the index in t's symbol table of the function name of
// version version (or unversioned), global or weak, defined in a section
// and with its value inside the segment, in the image img VdsoParse read t
// from; -1 when there is none. O(symbols * name); allocates nothing.
VdsoIndex(img: []u8, t: &VdsoTables, name: str, version: str): int {
    if t.span == 0 || t.span > img.Len() {
        return -1
    }
    b := img[..t.span]
    for i in 1..t.count {
        s := Cast[u64](t.sym) + Cast[u64](i) * ElfSymBytes
        info := u64(b[Trunc[int](s + SymInfo)])
        bind := info >> SymBindShift
        if (info & SymTypeMask) != SttFunc || (bind != StbGlobal && bind != StbWeak) {
            continue
        }
        shndx := VdsoU16(b, s + SymShndx)
        if shndx == ShnUndef || shndx >= ShnLoReserve || VdsoAt(VdsoU64(b, s + SymValue), t.vaddr, t.span) < 0 {
            continue
        }
        if VdsoStrIs(b, t, VdsoU32(b, s), name) && VdsoVersionIs(b, t, i, version) {
            return i
        }
    }
    return -1
}

// VdsoSym is the address of the function name of version version (or
// unversioned) in the ELF image img mapped at base: base plus the symbol's
// offset in the segment. 0 when VdsoParse refuses img or VdsoIndex finds no
// such function. O(segment bytes); allocates nothing.
VdsoSym(img: []u8, base: uint, machine: u16, name: str, version: str): uint {
    t := VdsoParse(img, machine)
    i := VdsoIndex(img, &t, name, version)
    if i < 0 {
        return 0
    }
    value := VdsoU64(img, Cast[u64](t.sym) + Cast[u64](i) * ElfSymBytes + SymValue)
    return base + Trunc[uint](value - t.vaddr)
}

// VdsoClock is the address of clock_gettime in the vDSO whose ELF header
// the kernel mapped at ehdr (AT_SYSINFO_EHDR): __vdso_clock_gettime of
// version LINUX_2.6, or unversioned. 0 when ehdr is 0 or not page-aligned,
// on a target other than x86_64, or when the image does not parse; the
// caller then makes the system call. Reads only the mapped image, so it is
// async-signal-safe. O(image bytes); allocates nothing.
VdsoClock(ehdr: uint): uint {
    if ehdr == 0 || ehdr % Trunc[uint](VdsoHeadBytes) != 0 || Target.arch != Arch.X64 {
        return 0
    }
    unsafe "the kernel maps the vDSO from the page-aligned ehdr for the process's life, at least one page, and VdsoSpan's length is its loadable segment, all mapped" {
        p := raw.FromAddr[u8](ehdr)
        span := VdsoSpan(raw.Slice(p, VdsoHeadBytes), ElfMachineX64)
        if span == 0 {
            return 0
        }
        return VdsoSym(raw.Slice(p, span), ehdr, ElfMachineX64, VdsoClockName, VdsoClockVersion)
    }
}

// StackAuxv is the value of the auxiliary vector entry of type t on the
// initial stack at sp (argc, argv, NULL, envp, NULL, then type and value
// pairs up to AT_NULL); 0 when sp is null or the vector has no such entry.
// O(n) in the arguments, environment and vector; allocates nothing.
StackAuxv(sp: *u8, t: uint): uint {
    if raw.IsNull(sp) {
        return 0
    }
    var i := Trunc[int](Word(sp, 0)) + 2
    for Word(sp, i) != 0 {
        i += 1
    }
    i += 1
    for Word(sp, i) != 0 {
        if Word(sp, i) == t {
            return Word(sp, i + 1)
        }
        i += 2
    }
    return 0
}
