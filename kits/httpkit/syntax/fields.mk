// Why: HTTP's optional whitespace is narrower than Unicode whitespace.
// What: small allocation-free helpers for field parsing.
// How: check ASCII separators before slicing borrowed UTF-8 text.

import std.ascii

Space(c: u8): bool {
    return c == 32 || c == 9
}

/// Remove only HTTP optional whitespace (space or horizontal tab) at
/// both ends. The result borrows s. O(bytes), no allocation.
export TrimOWS(s: str): str from s {
    var start := 0
    var end := s.Len()
    for start < end && Space(s.Byte(start)) { start += 1 }
    for end > start && Space(s.Byte(end - 1)) { end -= 1 }
    return s[start..end]
}

/// Compare two values ignoring ASCII letter case. O(bytes), no allocation.
export Equal(a: str, b: str): bool {
    return ascii.EqualFold(a.AsBytes(), b.AsBytes())
}

/// True for a nonempty HTTP token. Excludes whitespace, non-ASCII bytes
/// and field separators. O(bytes), no allocation.
export IsToken(s: str): bool {
    if s.Len() == 0 { return false }
    for c in s.AsBytes() {
        if ascii.IsAlpha(c) || ascii.IsDigit(c) { continue }
        match c {
            b'!' | b'#' | b'$' | b'%' | b'&' | b'\'' | b'*' | b'+' | b'-' | b'.' |
                b'^' | b'_' | b'`' | b'|' | b'~' {}
            _ { return false }
        }
    }
    return true
}
