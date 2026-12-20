// Why: a program must find zones on a system with no zone database (Windows,
// containers), and give the same answers on every target.
//
// What: tzdata.Database, the zones built into a program that names it, and
// its lookup Find.
//
// How: the data (zones.mk) is compiled TZif generated from the pinned
// zoneinfo.zip of the Go release std.time is tested against, so it is the
// same on every target and under std.sim. Database searches exact archive
// keys. FindFold accepts mixed case and resolves the Eritrean link.

import std.time

/// The IANA time-zone database built into the program, for Zone.Load's
/// embedded argument: Zone.Load(a, io, "Europe/Paris", some(tzdata.Database)).
/// It is compiled TZif of one IANA release, the same on every target and
/// under std.sim, so a program that uses it finds every zone on a system
/// with no zone database (Windows, a small container). Lookups here use
/// the exact records in the pinned archive.
export const Database: time.Database = time.Database(find: Find)

// Find is the TZif bytes of the zone name, none when the database has no
// such zone: a binary search over the sorted names, O(log n) comparisons
// of at most 255 bytes; allocates nothing.
Find(name: str): ?[]u8 {
    b := name.AsBytes()
    t := NameText.AsBytes()
    var lo := 0
    var hi := NameEnd.Len()
    for lo < hi {
        mid := lo + (hi - lo) / 2
        start := if mid == 0 { 0 } else { int(NameEnd[mid - 1]) }
        c := Compare(t[start..int(NameEnd[mid])], b)
        if c == 0 {
            k := int(NameZone[mid])
            zs := if k == 0 { 0 } else { int(ZoneEnd[k - 1]) }
            return some(ZoneData[zs..int(ZoneEnd[k])])
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

// Compare orders byte strings as Go's sort does: -1, 0 or 1.
Compare(x: []u8, y: []u8): int {
    n := if x.Len() < y.Len() { x.Len() } else { y.Len() }
    for i in 0..n {
        if x[i] != y[i] {
            return if x[i] < y[i] { -1 } else { 1 }
        }
    }
    if x.Len() == y.Len() {
        return 0
    }
    return if x.Len() < y.Len() { -1 } else { 1 }
}

LowerByte(c: u8): u8 {
    return if c >= b'A' && c <= b'Z' { c + 32 } else { c }
}

CompareFold(x: []u8, y: []u8): int {
    n := if x.Len() < y.Len() { x.Len() } else { y.Len() }
    for i in 0..n {
        lx := LowerByte(x[i])
        ly := LowerByte(y[i])
        if lx != ly {
            return if lx < ly { -1 } else { 1 }
        }
    }
    if x.Len() == y.Len() {
        return 0
    }
    return if x.Len() < y.Len() { -1 } else { 1 }
}

NameAtIndex(i: int): str {
    start := if i == 0 { 0 } else { int(NameEnd[i - 1]) }
    return NameText[start..int(NameEnd[i])]
}

ZoneAtIndex(i: int): []u8 {
    k := int(NameZone[i])
    zs := if k == 0 { 0 } else { int(ZoneEnd[k - 1]) }
    return ZoneData[zs..int(ZoneEnd[k])]
}

BuildFoldOrder(): [598]u16 {
    var order: [598]u16 = [0; 598]
    for i in 0..598 {
        order[i] = Trunc[u16](i)
    }
    t := NameText.AsBytes()
    // Insertion sort over 598 nearly-sorted entries at compile time.
    for i in 1..598 {
        key := order[i]
        ks := if key == 0 { 0 } else { int(NameEnd[int(key) - 1]) }
        ke := int(NameEnd[int(key)])
        var j := i - 1
        for j >= 0 {
            cur := order[j]
            cs := if cur == 0 { 0 } else { int(NameEnd[int(cur) - 1]) }
            ce := int(NameEnd[int(cur)])
            if CompareFold(t[cs..ce], t[ks..ke]) <= 0 {
                break
            }
            order[j + 1] = cur
            j -= 1
        }
        order[j + 1] = key
    }
    return order
}

BuildAllNames(): [598]str {
    var out: [598]str = [""; 598]
    for i in 0..598 {
        out[i] = NameAtIndex(i)
    }
    return out
}

const FoldOrder: [598]u16 = BuildFoldOrder() fuel 10_000_000
const AllNames: [598]str = BuildAllNames() fuel 1_000_000

/// Finds an IANA name and compiled TZif bytes ignoring ASCII case, or
/// `none` when no such zone exists. Africa/Asmera resolves to Africa/Asmara
/// with Eritrea's historical offsets. Other keys keep their archive spelling.
/// The binary search takes O(log n) time and allocates nothing.
export FindFold(name: str): ?(canonical: str, data: []u8) {
    b := name.AsBytes()
    t := NameText.AsBytes()
    var lo := 0
    var hi := FoldOrder.Len()
    for lo < hi {
        mid := lo + (hi - lo) / 2
        idx := int(FoldOrder[mid])
        start := if idx == 0 { 0 } else { int(NameEnd[idx - 1]) }
        end := int(NameEnd[idx])
        c := CompareFold(t[start..end], b)
        if c == 0 {
            canonical := NameText[start..end]
            if canonical == "Africa/Asmera" {
                // IANA's backzone links Asmera to Asmara. The archive's
                // compatibility entry instead shares Nairobi's history.
                data := Find("Africa/Asmara") else return none
                return some((canonical: "Africa/Asmara", data))
            }
            return some((canonical, data: ZoneAtIndex(idx)))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

/// Returns all IANA names in the embedded archive, including links, in
/// sorted order. O(1); allocates nothing.
export Names(): []str {
    return &AllNames
}
