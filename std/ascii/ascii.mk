// Why: parsers for URLs, dates and identifiers agree on ASCII digits
// and letters even when their other byte classes differ.
//
// What: IsAlpha, IsDigit, Lower, HexValue and EqualFold.
//
// How: compare the ASCII ranges directly. Fold the case bit only for
// letters and compare slices in place without decoding or copying them.

/// True for A through Z and a through z. O(1).
export nosuspend noalloc IsAlpha(c: u8): bool {
    lower := c | 0x20
    return lower >= b'a' && lower <= b'z'
}

/// True for 0 through 9. O(1).
export nosuspend noalloc IsDigit(c: u8): bool {
    return c >= b'0' && c <= b'9'
}

/// Maps A through Z to a through z. Returns every other byte unchanged. O(1).
export nosuspend noalloc Lower(c: u8): u8 {
    if c >= b'A' && c <= b'Z' {
        return c | 0x20
    }
    return c
}

/// Decodes a single hexadecimal digit in either case. Returns none for
/// every byte outside 0–9, A–F and a–f. O(1).
export nosuspend noalloc HexValue(c: u8): ?u8 {
    if IsDigit(c) {
        return some(c - b'0')
    }
    lower := c | 0x20
    if lower >= b'a' && lower <= b'f' {
        return some(10 + (lower - b'a'))
    }
    return none
}

/// Compares two borrowed slices, ignoring ASCII letter case. All other
/// bytes must match exactly. Stops at the first difference. O(1) for
/// different lengths, O(n) worst case with O(1) space. Retains neither slice.
export nosuspend noalloc EqualFold(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if Lower(a[i]) != Lower(b[i]) {
            return false
        }
    }
    return true
}
