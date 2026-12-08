// Why: profile-guided optimization needs the counts a --pgo-gen build
// collects written to a file on exit, without a C profile runtime.
//
// What: WriteProfile, with the buffered writer ProfOut (ProfPut, ProfLe,
// ProfFlush), ProfPath, ProfFailed and indirect-call VP target resolution.
//
// How: Finish and Exit call WriteProfile. The bytes are the version-1
// format internal/pgo.Read checks: the magic "MKPROF\x00\x01", the record count
// (u64), then per record keyLen (u32), the key, the 16-byte checksum, n
// (u32) and n counters (u64), followed by an optional "MKVP\x00\x00\x00\x01"
// value-profile trailer mapping observed call-target addresses to GUIDs via
// ProfileVPTargets, all little-endian in canonical order. The path is
// MK_PROFILE_DIR (when set) or the executable's directory, plus
// "<name>-<pid>.mkprof", <name> being the executable's file name without
// ".exe".

import std.core
import std.raw
import std.sys

// ProfBufBytes is the write buffer: at most 1 MiB at a time.
const ProfBufBytes: int = 1 << 20

// ProfMagic is the version-1 magic.
const ProfMagic: str = "MKPROF\u{0}\u{1}"

// ProfVPMagic opens the trailing value-profile section.
const ProfVPMagic: str = "MKVP\u{0}\u{0}\u{0}\u{1}"

// The profile being written: the file, the buffer (pages from sys.Reserve,
// not the Heap, so the leak count Finish checks is unchanged), the bytes
// buffered, the file offset of the buffer's first byte, and whether every
// write so far succeeded.
struct ProfOut {
    h: uint
    buf: *u8
    n: int
    at: i64
    ok: bool
}

// VPTargetHit holds a resolved target GUID lookup result.
struct VPTargetHit {
    guid: u64
    ok: bool
}

// ProfFlush writes the buffered bytes at their offset. sys.WriteSync loops
// over short writes itself; a failure or a short total marks the output
// failed.
ProfFlush(w: mut ProfOut) {
    if !w.ok || w.n == 0 {
        w.n = 0
        return
    }
    unsafe "buf holds n bytes of the profile" {
        r := sys.WriteSync(w.h, raw.Slice(w.buf, w.n), w.at)
        if r.err != core.SysErr.None || r.value != i64(w.n) {
            w.ok = false
        }
    }
    w.at += i64(w.n)
    w.n = 0
}

// ProfPut appends data, flushing whenever the buffer is full. O(len).
ProfPut(w: mut ProfOut, data: []u8) {
    var off := 0
    for off < data.Len() {
        if w.n == ProfBufBytes {
            ProfFlush(w)
        }
        var k := data.Len() - off
        if k > ProfBufBytes - w.n {
            k = ProfBufBytes - w.n
        }
        unsafe "buf has ProfBufBytes bytes; n + k fits" {
            raw.Copy(raw.Offset(w.buf, w.n), raw.Offset(raw.Data(data), off), k)
        }
        w.n += k
        off += k
    }
}

// ProfLe appends the low size bytes of x, little-endian.
ProfLe(w: mut ProfOut, x: u64, size: int) {
    var b: [8]u8 = [0; 8]
    for i in 0..size {
        b[i] = Trunc[u8](x >> Trunc[u64](8 * i))
    }
    ProfPut(w, b[..size])
}

// ProfPath writes the profile's path into out and returns its length, or 0
// when the directory cannot be found or the path does not fit.
ProfPath(out: mut []u8): int {
    var exe: [4096]u8 = [0; 4096]
    ne := sys.ExePath(mut exe)
    if ne <= 0 {
        return 0
    }
    // The executable's file name: after the last separator, less ".exe".
    var slash := -1
    for i in 0..ne {
        if exe[i] == 47 || exe[i] == 92 {
            slash = i
        }
    }
    var end := ne
    if end - (slash + 1) > 4 && exe[end - 4] == 46 {
        e := (exe[end - 3] | 32) == 101 && (exe[end - 2] | 32) == 120 && (exe[end - 1] | 32) == 101
        if e {
            end -= 4
        }
    }
    var n := 0
    unsafe "Init ran, so R() is the page it mapped, which lives until exit; out is the caller's buffer" {
        n = sys.GetEnvRaw((*R()).init_sp, "MK_PROFILE_DIR", out)
    }
    if n <= 0 || n > out.Len() {
        if slash < 0 {
            return 0
        }
        // The directory with its separator, so an executable in the root
        // ("/rts", slash 0) keeps "/" rather than becoming relative.
        for i in 0..slash + 1 {
            out[i] = exe[i]
        }
        n = slash + 1
    }
    var sep: u8 = if Target.os == Os.Windows { 92 } else { 47 }
    if n > 0 && out[n - 1] != 47 && out[n - 1] != 92 {
        n = PutByte(out, n, sep)
    }
    for i in slash + 1..end {
        n = PutByte(out, n, exe[i])
    }
    n = PutByte(out, n, 45)
    n = Digits(out, n, sys.Pid())
    n = Put(out, n, ".mkprof")
    return if n > out.Len() { 0 } else { n }
}

// PutByte stores b at at when it fits and returns at + 1 (Put's rule).
PutByte(out: mut []u8, at: int, b: u8): int {
    if at < out.Len() {
        out[at] = b
    }
    return at + 1
}

// VPRecordActiveSites returns the number of indirect-call sites in rec with
// a non-zero call count.
VPRecordActiveSites(rec: ProfileVPRecord): u32 {
    var count: u32 = 0
    unsafe "rec.slots holds rec.sites * 5 u64 words" {
        for si in 0..Trunc[int](rec.sites) {
            if raw.Read(raw.Offset(rec.slots, si * 5)) > 0 {
                count += 1
            }
        }
    }
    return count
}

// SiftVPTarget restores the max-heap property at index root in a[0..limit].
SiftVPTarget(a: mut []ProfileVPTarget, root: int, limit: int) {
    var i := root
    for {
        left := 2 * i + 1
        if left >= limit {
            break
        }
        var best := left
        right := left + 1
        if right < limit && a[right].addr > a[left].addr {
            best = right
        }
        if a[i].addr >= a[best].addr {
            break
        }
        tmp := a[i]
        a[i] = a[best]
        a[best] = tmp
        i = best
    }
}

// SortVPTargets sorts target entries in-place by runtime entry address using
// heapsort so no Heap allocation or recursion is needed.
SortVPTargets(a: mut []ProfileVPTarget) {
    n := a.Len()
    if n < 2 {
        return
    }
    var i := n / 2 - 1
    for i >= 0 {
        SiftVPTarget(a, i, n)
        i -= 1
    }
    var end := n - 1
    for end > 0 {
        tmp := a[0]
        a[0] = a[end]
        a[end] = tmp
        SiftVPTarget(a, 0, end)
        end -= 1
    }
}

// LookupVPGuid binary-searches sorted targets by entry address.
LookupVPGuid(sorted: []ProfileVPTarget, addr: u64): VPTargetHit {
    if addr == 0 {
        return VPTargetHit(guid: 0, ok: false)
    }
    var lo := 0
    var hi := sorted.Len()
    for lo < hi {
        mid := lo + (hi - lo) / 2
        cur := sorted[mid].addr
        if cur == addr {
            return VPTargetHit(guid: sorted[mid].guid, ok: true)
        }
        if cur < addr {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return VPTargetHit(guid: 0, ok: false)
}

// WriteVPSection appends the canonical MKVP trailer when any VP record has
// observed indirect-call executions. Returns false if temporary page allocation
// failed.
WriteVPSection(w: mut ProfOut, vp_table: []ProfileVPRecord, vp_recs: u32): bool {
    targets := ProfileVPTargets()
    var t_reserve := 0
    var tbuf: *u8 = raw.Null()
    var sorted: []ProfileVPTarget = targets[..0]
    if targets.Len() > 0 {
        t_reserve = ((targets.Len() * 16 + 65535) / 65536) * 65536
        unsafe "allocates an OS page buffer outside the Heap for address sorting" {
            tbuf = sys.Reserve(t_reserve, 65536)
            if raw.IsNull(tbuf) || !sys.Commit(tbuf, t_reserve) {
                if !raw.IsNull(tbuf) {
                    sys.Release(tbuf, t_reserve)
                }
                return false
            }
            var mut_sorted := raw.SliceMut(raw.PtrCast[u8, ProfileVPTarget](tbuf), targets.Len())
            for i in 0..targets.Len() {
                mut_sorted[i] = targets[i]
            }
            SortVPTargets(mut_sorted)
            sorted = mut_sorted[..]
        }
    }
    ProfPut(w, ProfVPMagic.AsBytes())
    ProfLe(w, Trunc[u64](vp_recs), 4)
    for i in 0..vp_table.Len() {
        rec := vp_table[i]
        num_sites := VPRecordActiveSites(rec)
        if num_sites == 0 {
            continue
        }
        ProfLe(w, Trunc[u64](rec.rec_idx), 4)
        ProfLe(w, Trunc[u64](num_sites), 4)
        unsafe "rec.slots holds rec.sites * 5 u64 words" {
            for si in 0..Trunc[int](rec.sites) {
                base := si * 5
                tot := raw.Read(raw.Offset(rec.slots, base))
                if tot == 0 {
                    continue
                }
                a0 := raw.Read(raw.Offset(rec.slots, base + 1))
                c0 := raw.Read(raw.Offset(rec.slots, base + 2))
                a1 := raw.Read(raw.Offset(rec.slots, base + 3))
                c1 := raw.Read(raw.Offset(rec.slots, base + 4))
                var h0 := VPTargetHit(guid: 0, ok: false)
                var h1 := VPTargetHit(guid: 0, ok: false)
                if c0 > 0 {
                    h0 = LookupVPGuid(sorted, a0)
                }
                if c1 > 0 {
                    h1 = LookupVPGuid(sorted, a1)
                }
                var g0: u64 = 0
                var k0: u64 = 0
                var g1: u64 = 0
                var k1: u64 = 0
                var ntgt := 0
                if h0.ok && h1.ok {
                    if h0.guid == h1.guid {
                        g0 = h0.guid
                        k0 = if c0 <= 0xFFFF_FFFF_FFFF_FFFF - c1 { c0 + c1 } else { 0xFFFF_FFFF_FFFF_FFFF }
                        ntgt = 1
                    } else if h0.guid < h1.guid {
                        g0 = h0.guid
                        k0 = c0
                        g1 = h1.guid
                        k1 = c1
                        ntgt = 2
                    } else {
                        g0 = h1.guid
                        k0 = c1
                        g1 = h0.guid
                        k1 = c0
                        ntgt = 2
                    }
                } else if h0.ok {
                    g0 = h0.guid
                    k0 = c0
                    ntgt = 1
                } else if h1.ok {
                    g0 = h1.guid
                    k0 = c1
                    ntgt = 1
                }
                ProfLe(w, Trunc[u64](si), 4)
                ProfLe(w, tot, 8)
                ProfLe(w, Trunc[u64](ntgt), 4)
                if ntgt >= 1 {
                    ProfLe(w, g0, 8)
                    ProfLe(w, k0, 8)
                }
                if ntgt >= 2 {
                    ProfLe(w, g1, 8)
                    ProfLe(w, k1, 8)
                }
            }
        }
    }
    if t_reserve > 0 {
        unsafe "releases temporary sort buffer allocated above" {
            sys.Release(tbuf, t_reserve)
        }
    }
    return true
}

/// WriteProfile writes the profile of a --pgo-gen build. It runs in Finish
/// and in Exit, before every exit path; a panic or a fault writes none. Nothing when the table is empty
/// (every build but --pgo-gen). The bytes go to <path>.tmp, renamed to
/// <path> once whole, so a process killed while it writes leaves no
/// truncated profile under the name `mk profile merge` reads. A failure
/// writes "mk: cannot write profile <path>" to standard error, removes the
/// partial file and leaves the exit status alone. The counters
/// are read while other tasks may still run (Exit does not join them), so a
/// count may miss the increments of that moment; a profile is a sample.
/// Cost: O(table bytes) time, one 1 MiB reservation, no Heap allocation.
export WriteProfile() {
    table := ProfileTable()
    if table.Len() == 0 {
        return
    }
    var path: [4096]u8 = [0; 4096]
    np := ProfPath(mut path)
    // The temporary name is the path and ".tmp", in the same buffer.
    nt := Put(mut path, np, ".tmp")
    if np == 0 || nt > path.Len() {
        WriteErr("mk: cannot write profile: no path for it\n".AsBytes())
        return
    }
    unsafe "path holds nt bytes of UTF-8, its first np the profile's path" {
        p := raw.Str(raw.Data(&path), np)
        tmp := raw.Str(raw.Data(&path), nt)
        f := sys.OpenFile(tmp, 1, false)
        buf := sys.Reserve(ProfBufBytes, 65536)
        if f.err != core.SysErr.None || raw.IsNull(buf) || !sys.Commit(buf, ProfBufBytes) {
            if f.err == core.SysErr.None {
                _ = sys.Close(Trunc[uint](f.value))
            }
            if !raw.IsNull(buf) {
                sys.Release(buf, ProfBufBytes)
            }
            if f.err == core.SysErr.None {
                _ = sys.Remove(tmp)
            }
            ProfFailed(p)
            return
        }
        var w := ProfOut(h: Trunc[uint](f.value), buf: buf, n: 0, at: 0, ok: true)
        ProfPut(mut w, ProfMagic.AsBytes())
        ProfLe(mut w, Trunc[u64](table.Len()), 8)
        for i in 0..table.Len() {
            rec := table[i]
            kb := rec.key.AsBytes()
            ProfLe(mut w, Trunc[u64](kb.Len()), 4)
            ProfPut(mut w, kb)
            ProfPut(mut w, &rec.sum)
            ProfLe(mut w, Trunc[u64](rec.counts.Len()), 4)
            for j in 0..rec.counts.Len() {
                ProfLe(mut w, rec.counts[j], 8)
            }
        }
        vp_table := ProfileVPTable()
        var vp_recs: u32 = 0
        for i in 0..vp_table.Len() {
            if VPRecordActiveSites(vp_table[i]) > 0 {
                vp_recs += 1
            }
        }
        if vp_recs > 0 {
            if !WriteVPSection(mut w, vp_table, vp_recs) {
                w.ok = false
            }
        }
        ProfFlush(mut w)
        c := sys.Close(w.h)
        sys.Release(buf, ProfBufBytes)
        if !w.ok || c.err != core.SysErr.None || sys.Rename(tmp, p).err != core.SysErr.None {
            _ = sys.Remove(tmp)
            ProfFailed(p)
        }
    }
}

// ProfFailed writes the line that reports a failed profile write.
ProfFailed(p: str) {
    WriteErr("mk: cannot write profile ".AsBytes())
    WriteErr(p.AsBytes())
    WriteErr("\n".AsBytes())
}
