// Why: picking needs the inverse of the same transform the shader uses.
// What: inversion of a row-major matrix, including perspective projections.
// How: reduce [M | I] in f64 with scaled partial pivoting. Check all four
// pivots and every output coefficient before returning an f32 matrix.

import std.math

/// Inverts a matrix. Returns none for a non-finite coefficient, a zero row,
/// a pivot at most 1e-14 of its row's original scale, or an inverse outside
/// the finite f32 range. O(1) time and fixed local storage, no allocation.
export nosuspend noalloc Mat4.Inverse(&self): ?Mat4 {
    var rows: [32]f64 = [0.0; 32]
    var scales: [4]f64 = [0.0; 4]
    for i in 0..4 {
        for j in 0..4 {
            v := f64(self.m[i * 4 + j])
            if !math.IsFinite(v) {
                return none
            }
            rows[i * 8 + j] = v
            if math.Abs(v) > scales[i] {
                scales[i] = math.Abs(v)
            }
        }
        if scales[i] == 0.0 {
            return none
        }
        rows[i * 8 + 4 + i] = 1.0
    }
    for k in 0..4 {
        var pivot := k
        var best := 0.0
        for i in k..4 {
            score := math.Abs(rows[i * 8 + k]) / scales[i]
            if score > best {
                best = score
                pivot = i
            }
        }
        if best <= 1e-14 {
            return none
        }
        if pivot != k {
            old := scales[k]
            scales[k] = scales[pivot]
            scales[pivot] = old
            for j in 0..8 {
                tmp := rows[k * 8 + j]
                rows[k * 8 + j] = rows[pivot * 8 + j]
                rows[pivot * 8 + j] = tmp
            }
        }
        divisor := rows[k * 8 + k]
        for j in 0..8 {
            rows[k * 8 + j] /= divisor
        }
        for i in 0..4 {
            if i == k {
                continue
            }
            factor := rows[i * 8 + k]
            for j in 0..8 {
                rows[i * 8 + j] -= factor * rows[k * 8 + j]
            }
        }
    }
    var m := Identity()
    for i in 0..4 {
        for j in 0..4 {
            m.m[i * 4 + j] = Narrow(rows[i * 8 + 4 + j]) else return none
        }
    }
    return some(m)
}
