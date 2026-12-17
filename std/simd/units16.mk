// Why: UTF-16 buffers, filenames, and UCS-2/UTF-16 streams need the same
// SIMD acceleration and target-aware dispatch that std.simd provides for byte
// slices, without sacrificing freestanding compilation or worst-case bounds.
//
// What: IndexUnit16, Equal16, Count16, PrefilterPair16, and IndexSub16 over
// []u16, dispatched across AVX-512BW (32 lanes), AVX2 (16 lanes), 128-bit
// baseline SSE2/NEON (8 lanes), scalar tails, and freestanding fallbacks.
//
// How: hosted targets keep slice routines out of Target.os == Os.Freestanding
// dead branches so E1108 never fires on vectorless targets; Cpu().Has guards
// wider cpu-attributed kernels inside unsafe dispatch blocks; IndexSub16 uses
// PrefilterPair16 with a linear work budget before falling back to TwoWay16.

import std.raw

const DispatchMin16: int = 32
const WideMin16: int = 128

/// Returns the index of the first `u` in `s`, or `none` if absent. O(s.Len());
/// allocates nothing. Dispatches to AVX-512BW, AVX2, 128-bit baseline vectors,
/// or a freestanding fallback depending on length and CPU features.
export IndexUnit16(s: []u16, u: u16): ?int {
    if Target.os == Os.Freestanding {
        return IndexUnit16Words(s, u)
    }
    n := s.Len()
    if n < 8 {
        return IndexUnit16Scalar(s, u, 0)
    }
    if n >= WideMin16 && Cpu().Has("avx512bw") {
        unsafe "Cpu() reports avx512bw, which IndexUnit16Avx512's clause names" {
            return IndexUnit16Avx512(s, u)
        }
    }
    if n >= DispatchMin16 && Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which IndexUnit16Avx2's clause names" {
            return IndexUnit16Avx2(s, u)
        }
    }
    return IndexUnit16Vec8(s, u)
}

/// Reports whether `a` and `b` have equal length and identical `u16` units.
/// O(a.Len()); allocates nothing.
export Equal16(a: []u16, b: []u16): bool {
    n := a.Len()
    if n != b.Len() {
        return false
    }
    if n == 0 || raw.Same(raw.Data(a), raw.Data(b)) {
        return true
    }
    if Target.os == Os.Freestanding {
        return Equal16Words(a, b)
    }
    if n < 8 {
        return Equal16Scalar(a, b, 0)
    }
    if n >= WideMin16 && Cpu().Has("avx512bw") {
        unsafe "Cpu() reports avx512bw, which Equal16Avx512's clause names" {
            return Equal16Avx512(a, b)
        }
    }
    if n >= DispatchMin16 && Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which Equal16Avx2's clause names" {
            return Equal16Avx2(a, b)
        }
    }
    return Equal16Vec8(a, b)
}

/// Counts occurrences of `u` in `s`. O(s.Len()); allocates nothing.
export Count16(s: []u16, u: u16): int {
    if Target.os == Os.Freestanding {
        return Count16Words(s, u)
    }
    n := s.Len()
    if n < 8 {
        return Count16Scalar(s, u, 0)
    }
    if n >= WideMin16 && Cpu().Has("avx512bw") {
        unsafe "Cpu() reports avx512bw, which Count16Avx512's clause names" {
            return Count16Avx512(s, u)
        }
    }
    if n >= DispatchMin16 && Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which Count16Avx2's clause names" {
            return Count16Avx2(s, u)
        }
    }
    return Count16Vec8(s, u)
}

/// Scans `hay` for the earliest start index `i` (`0 <= i <= hay.Len() -
/// needle_len`) where both `hay[i + off0] == u0` and `hay[i + off1] == u1`.
/// Returns `none` when no candidate fits or either offset lies outside
/// `0..needle_len`. O(hay.Len()); allocates nothing.
export PrefilterPair16(hay: []u16, needle_len: int, off0: int, u0: u16, off1: int, u1: u16): ?int {
    n := hay.Len()
    if needle_len <= 0 || n < needle_len || off0 < 0 || off0 >= needle_len || off1 < 0 || off1 >= needle_len {
        return none
    }
    limit := n - needle_len + 1
    if Target.os == Os.Freestanding {
        return PrefilterPair16Words(hay, limit, off0, u0, off1, u1)
    }
    if limit < 8 {
        return PrefilterPair16Scalar(hay, limit, off0, u0, off1, u1, 0)
    }
    if limit >= WideMin16 && Cpu().Has("avx512bw") {
        unsafe "Cpu() reports avx512bw, which PrefilterPair16Avx512's clause names" {
            return PrefilterPair16Avx512(hay, limit, off0, u0, off1, u1)
        }
    }
    if limit >= DispatchMin16 && Cpu().Has("avx2") {
        unsafe "Cpu() reports avx2, which PrefilterPair16Avx2's clause names" {
            return PrefilterPair16Avx2(hay, limit, off0, u0, off1, u1)
        }
    }
    return PrefilterPair16Vec8(hay, limit, off0, u0, off1, u1)
}

/// Finds the first occurrence of `needle` inside `hay`, or `none` if absent.
/// Returns `some(0)` when `needle` is empty. Uses `PrefilterPair16` + `Equal16`
/// verification and switches to O(1)-space Two-Way matching if false positives
/// exceed a linear work budget. O(hay.Len() + needle.Len()) worst case;
/// allocates nothing.
export IndexSub16(hay: []u16, needle: []u16): ?int {
    m := needle.Len()
    n := hay.Len()
    if m == 0 {
        return some(0)
    }
    if m > n {
        return none
    }
    if m == 1 {
        return IndexUnit16(hay, needle[0])
    }
    off0 := 0
    var off1 := m - 1
    u0 := needle[off0]
    if needle[off1] == u0 && m > 2 {
        for k in 1..(m - 1) {
            if needle[k] != u0 {
                off1 = k
                break
            }
        }
    }
    u1 := needle[off1]
    max_probes := 32 + (n / m)
    var pos := 0
    var probes := 0
    for pos <= n - m {
        hit := PrefilterPair16(hay[pos..], m, off0, u0, off1, u1)
        match hit {
            none { return none }
            some(rel) {
                pos += rel
                if Equal16(hay[pos..pos + m], needle) {
                    return some(pos)
                }
                pos += 1
                probes += 1
                if probes > max_probes {
                    match TwoWay16(hay[pos..], needle) {
                        some(k) { return some(pos + k) }
                        none { return none }
                    }
                }
            }
        }
    }
    return none
}

// --- IndexUnit16 kernels ---

IndexUnit16Vec8(s: []u16, u: u16): ?int {
    n := s.Len()
    needle := Vec[u16, 8].Splat(u)
    var i := 0
    for i + 8 <= n {
        m := Vec[u16, 8].FromSlice(s, i) == needle
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 8
    }
    return IndexUnit16Scalar(s, u, i)
}

IndexUnit16Avx2(s: []u16, u: u16): ?int cpu "avx2" {
    n := s.Len()
    needle := Vec[u16, 16].Splat(u)
    var i := 0
    for i + 16 <= n {
        m := Vec[u16, 16].FromSlice(s, i) == needle
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 16
    }
    if i + 8 <= n {
        m := Vec[u16, 8].FromSlice(s, i) == Vec[u16, 8].Splat(u)
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 8
    }
    return IndexUnit16Scalar(s, u, i)
}

IndexUnit16Avx512(s: []u16, u: u16): ?int cpu "avx512bw" {
    n := s.Len()
    needle := Vec[u16, 32].Splat(u)
    var i := 0
    for i + 32 <= n {
        m := Vec[u16, 32].FromSlice(s, i) == needle
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 32
    }
    if i + 16 <= n {
        m := Vec[u16, 16].FromSlice(s, i) == Vec[u16, 16].Splat(u)
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 16
    }
    return IndexUnit16Scalar(s, u, i)
}

IndexUnit16Words(s: []u16, u: u16): ?int {
    n := s.Len()
    var i := 0
    for i + 4 <= n {
        if s[i] == u {
            return some(i)
        }
        if s[i + 1] == u {
            return some(i + 1)
        }
        if s[i + 2] == u {
            return some(i + 2)
        }
        if s[i + 3] == u {
            return some(i + 3)
        }
        i += 4
    }
    return IndexUnit16Scalar(s, u, i)
}

IndexUnit16Scalar(s: []u16, u: u16, start: int): ?int {
    n := s.Len()
    var i := start
    for i < n {
        if s[i] == u {
            return some(i)
        }
        i += 1
    }
    return none
}

// --- Equal16 kernels ---

Equal16Vec8(a: []u16, b: []u16): bool {
    n := a.Len()
    var i := 0
    for i + 8 <= n {
        if (Vec[u16, 8].FromSlice(a, i) != Vec[u16, 8].FromSlice(b, i)).Any() {
            return false
        }
        i += 8
    }
    if i < n {
        if (Vec[u16, 8].FromSlice(a, n - 8) != Vec[u16, 8].FromSlice(b, n - 8)).Any() {
            return false
        }
    }
    return true
}

Equal16Avx2(a: []u16, b: []u16): bool cpu "avx2" {
    n := a.Len()
    var i := 0
    for i + 16 <= n {
        if (Vec[u16, 16].FromSlice(a, i) != Vec[u16, 16].FromSlice(b, i)).Any() {
            return false
        }
        i += 16
    }
    if i < n {
        if (Vec[u16, 16].FromSlice(a, n - 16) != Vec[u16, 16].FromSlice(b, n - 16)).Any() {
            return false
        }
    }
    return true
}

Equal16Avx512(a: []u16, b: []u16): bool cpu "avx512bw" {
    n := a.Len()
    var i := 0
    for i + 32 <= n {
        if (Vec[u16, 32].FromSlice(a, i) != Vec[u16, 32].FromSlice(b, i)).Any() {
            return false
        }
        i += 32
    }
    if i < n {
        if (Vec[u16, 32].FromSlice(a, n - 32) != Vec[u16, 32].FromSlice(b, n - 32)).Any() {
            return false
        }
    }
    return true
}

Equal16Words(a: []u16, b: []u16): bool {
    n := a.Len()
    var i := 0
    for i + 4 <= n {
        if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] || a[i + 3] != b[i + 3] {
            return false
        }
        i += 4
    }
    return Equal16Scalar(a, b, i)
}

Equal16Scalar(a: []u16, b: []u16, start: int): bool {
    n := a.Len()
    var i := start
    for i < n {
        if a[i] != b[i] {
            return false
        }
        i += 1
    }
    return true
}

// --- Count16 kernels ---

// Accumulate hits in u16 lanes and fold via ReduceSumWide every 32768 vectors
// so per-lane counters never approach 65536 even on huge slices.
Count16Vec8(s: []u16, u: u16): int {
    n := s.Len()
    needle := Vec[u16, 8].Splat(u)
    ones := Vec[u16, 8].Splat(1)
    zeros := Vec[u16, 8].Zero()
    var total := 0
    var i := 0
    for i + 8 <= n {
        var acc := zeros
        var steps := 0
        for i + 8 <= n && steps < 32768 {
            m := Vec[u16, 8].FromSlice(s, i) == needle
            acc +%= m.Select(ones, zeros)
            i += 8
            steps += 1
        }
        total += Cast[int](acc.ReduceSumWide())
    }
    return total + Count16Scalar(s, u, i)
}

Count16Avx2(s: []u16, u: u16): int cpu "avx2" {
    n := s.Len()
    needle := Vec[u16, 16].Splat(u)
    ones := Vec[u16, 16].Splat(1)
    zeros := Vec[u16, 16].Zero()
    var total := 0
    var i := 0
    for i + 16 <= n {
        var acc := zeros
        var steps := 0
        for i + 16 <= n && steps < 32768 {
            m := Vec[u16, 16].FromSlice(s, i) == needle
            acc +%= m.Select(ones, zeros)
            i += 16
            steps += 1
        }
        total += Cast[int](acc.ReduceSumWide())
    }
    return total + Count16Scalar(s, u, i)
}

Count16Avx512(s: []u16, u: u16): int cpu "avx512bw" {
    n := s.Len()
    needle := Vec[u16, 32].Splat(u)
    ones := Vec[u16, 32].Splat(1)
    zeros := Vec[u16, 32].Zero()
    var total := 0
    var i := 0
    for i + 32 <= n {
        var acc := zeros
        var steps := 0
        for i + 32 <= n && steps < 32768 {
            m := Vec[u16, 32].FromSlice(s, i) == needle
            acc +%= m.Select(ones, zeros)
            i += 32
            steps += 1
        }
        total += Cast[int](acc.ReduceSumWide())
    }
    return total + Count16Scalar(s, u, i)
}

Count16Words(s: []u16, u: u16): int {
    n := s.Len()
    var total := 0
    var i := 0
    for i + 4 <= n {
        if s[i] == u {
            total += 1
        }
        if s[i + 1] == u {
            total += 1
        }
        if s[i + 2] == u {
            total += 1
        }
        if s[i + 3] == u {
            total += 1
        }
        i += 4
    }
    return total + Count16Scalar(s, u, i)
}

Count16Scalar(s: []u16, u: u16, start: int): int {
    n := s.Len()
    var total := 0
    var i := start
    for i < n {
        if s[i] == u {
            total += 1
        }
        i += 1
    }
    return total
}

// --- PrefilterPair16 kernels ---

PrefilterPair16Vec8(hay: []u16, limit: int, off0: int, u0: u16, off1: int, u1: u16): ?int {
    k0 := Vec[u16, 8].Splat(u0)
    k1 := Vec[u16, 8].Splat(u1)
    var i := 0
    for i + 8 <= limit {
        v0 := Vec[u16, 8].FromSlice(hay, i + off0)
        v1 := Vec[u16, 8].FromSlice(hay, i + off1)
        m := (v0 == k0) & (v1 == k1)
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 8
    }
    return PrefilterPair16Scalar(hay, limit, off0, u0, off1, u1, i)
}

PrefilterPair16Avx2(
    hay: []u16,
    limit: int,
    off0: int,
    u0: u16,
    off1: int,
    u1: u16,
): ?int cpu "avx2" {
    k0 := Vec[u16, 16].Splat(u0)
    k1 := Vec[u16, 16].Splat(u1)
    var i := 0
    for i + 16 <= limit {
        v0 := Vec[u16, 16].FromSlice(hay, i + off0)
        v1 := Vec[u16, 16].FromSlice(hay, i + off1)
        m := (v0 == k0) & (v1 == k1)
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 16
    }
    return PrefilterPair16Scalar(hay, limit, off0, u0, off1, u1, i)
}

PrefilterPair16Avx512(
    hay: []u16,
    limit: int,
    off0: int,
    u0: u16,
    off1: int,
    u1: u16,
): ?int cpu "avx512bw" {
    k0 := Vec[u16, 32].Splat(u0)
    k1 := Vec[u16, 32].Splat(u1)
    var i := 0
    for i + 32 <= limit {
        v0 := Vec[u16, 32].FromSlice(hay, i + off0)
        v1 := Vec[u16, 32].FromSlice(hay, i + off1)
        m := (v0 == k0) & (v1 == k1)
        if m.Any() {
            match m.FirstSet() {
                some(k) { return some(i + k) }
                none {}
            }
        }
        i += 32
    }
    return PrefilterPair16Scalar(hay, limit, off0, u0, off1, u1, i)
}

PrefilterPair16Words(hay: []u16, limit: int, off0: int, u0: u16, off1: int, u1: u16): ?int {
    var i := 0
    for i + 4 <= limit {
        if hay[i + off0] == u0 && hay[i + off1] == u1 {
            return some(i)
        }
        if hay[i + 1 + off0] == u0 && hay[i + 1 + off1] == u1 {
            return some(i + 1)
        }
        if hay[i + 2 + off0] == u0 && hay[i + 2 + off1] == u1 {
            return some(i + 2)
        }
        if hay[i + 3 + off0] == u0 && hay[i + 3 + off1] == u1 {
            return some(i + 3)
        }
        i += 4
    }
    return PrefilterPair16Scalar(hay, limit, off0, u0, off1, u1, i)
}

PrefilterPair16Scalar(
    hay: []u16,
    limit: int,
    off0: int,
    u0: u16,
    off1: int,
    u1: u16,
    start: int,
): ?int {
    var i := start
    for i < limit {
        if hay[i + off0] == u0 && hay[i + off1] == u1 {
            return some(i)
        }
        i += 1
    }
    return none
}

// --- TwoWay16 exact linear-time O(n + m), O(1)-space fallback ---

MaxSuffix16(x: []u16, rev: bool): (crit: int, period: int) {
    n := x.Len()
    var ms := -1
    var j := 0
    var k := 1
    var p := 1
    for j + k < n {
        a := x[j + k]
        b := x[ms + k]
        lt := if rev { a > b } else { a < b }
        if lt {
            j += k
            k = 1
            p = j - ms
        } else if a == b {
            if k != p {
                k += 1
            } else {
                j += p
                k = 1
            }
        } else {
            ms = j
            j = ms + 1
            k = 1
            p = 1
        }
    }
    return (crit: ms + 1, period: p)
}

TwoWay16(hay: []u16, needle: []u16): ?int {
    n := hay.Len()
    m := needle.Len()
    if m == 0 {
        return some(0)
    }
    if m > n {
        return none
    }
    r1 := MaxSuffix16(needle, false)
    r2 := MaxSuffix16(needle, true)
    var ell := r1.crit
    var p := r1.period
    if r2.crit > ell {
        ell = r2.crit
        p = r2.period
    }
    if ell <= p && Equal16(needle[0..ell], needle[p..p + ell]) {
        var pos := 0
        var memory := 0
        for pos <= n - m {
            var i := if ell > memory { ell } else { memory }
            for i < m && hay[pos + i] == needle[i] {
                i += 1
            }
            if i < m {
                pos += i + 1 - ell
                memory = 0
                continue
            }
            var j := ell - 1
            for j >= memory && hay[pos + j] == needle[j] {
                j -= 1
            }
            if j < memory {
                return some(pos)
            }
            pos += p
            memory = m - p
        }
        return none
    }
    right := m - ell
    q := (if ell > right { ell } else { right }) + 1
    var pos := 0
    for pos <= n - m {
        var i := ell
        for i < m && hay[pos + i] == needle[i] {
            i += 1
        }
        if i < m {
            pos += i + 1 - ell
            continue
        }
        var j := ell - 1
        for j >= 0 && hay[pos + j] == needle[j] {
            j -= 1
        }
        if j < 0 {
            return some(pos)
        }
        pos += q
    }
    return none
}
