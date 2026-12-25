// Why: generators across std and user packages share identifier case
// conversion, keyword escaping, and structured doc-directive parsing.
//
// What: Snake, Pascal, IsKeyword, SafeIdent, and Directive.
//
// How: pure byte scans over UTF-8 str views; string-building functions allocate
// in the caller's Arena and return OutOfMemory!str, while Directive returns a
// zero-allocation slice of the input doc.

const UPPER = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
const LOWER = "abcdefghijklmnopqrstuvwxyz"

/// Converts an identifier or name to snake_case in arena `a` (`HTTPServer`
/// -> `http_server`, `UserID` -> `user_id`, `content-type` -> `content_type`).
/// O(n) in `name.Len()`.
export Snake(a: &Arena, name: str): OutOfMemory!str from a {
    var t := Text.New(a)
    b := name.AsBytes()
    n := b.Len()
    var run := 0
    for i in 0..n {
        c := b[i]
        if c == 45 {
            if run < i {
                try t.Push(name[run..i])
            }
            try t.Push("_")
            run = i + 1
        } else if c >= 65 && c <= 90 {
            if run < i {
                try t.Push(name[run..i])
            }
            if i > 0 && b[i - 1] != 95 && b[i - 1] != 45 {
                prev_upper := b[i - 1] >= 65 && b[i - 1] <= 90
                next_lower := i + 1 < n && b[i + 1] >= 97 && b[i + 1] <= 122
                if !prev_upper || next_lower {
                    try t.Push("_")
                }
            }
            k := Cast[int](c - 65)
            try t.Push(LOWER[k..k + 1])
            run = i + 1
        }
    }
    if run < n {
        try t.Push(name[run..n])
    }
    return try a.Dup(t.Str())
}

/// Converts a `snake_case` or `kebab-case` name to `PascalCase` in arena `a`
/// (`http_server` -> `HttpServer`, `content-type` -> `ContentType`). O(n) in
/// `name.Len()`.
export Pascal(a: &Arena, name: str): OutOfMemory!str from a {
    var t := Text.New(a)
    b := name.AsBytes()
    n := b.Len()
    var upper_next := true
    var run := 0
    for i in 0..n {
        c := b[i]
        if c == 95 || c == 45 {
            if run < i {
                try t.Push(name[run..i])
            }
            upper_next = true
            run = i + 1
        } else if upper_next {
            upper_next = false
            if c >= 97 && c <= 122 {
                if run < i {
                    try t.Push(name[run..i])
                }
                k := Cast[int](c - 97)
                try t.Push(UPPER[k..k + 1])
                run = i + 1
            }
        }
    }
    if run < n {
        try t.Push(name[run..n])
    }
    return try a.Dup(t.Str())
}

/// Reports whether `w` is an Mk keyword or contextual keyword (`from`,
/// `into`, `ends`, `fuel`, `packed`, `self`, `result`, `fields`).
export IsKeyword(w: str): bool {
    for k in ["import", "export", "struct", "enum", "error", "interface", "impl", "type", "const", "var",
        "linear", "view", "gen", "quote", "test", "extern", "if", "else", "for", "in", "match", "return",
        "break", "continue", "defer", "onerr", "fail", "try", "scope", "go", "unsafe", "mut", "fn", "is",
        "requires", "ensures", "invariant", "asm", "become",
        "from", "into", "ends", "fuel", "packed", "self", "result", "fields"] {
        if k == w { return true }
    }
    return false
}

/// Returns a valid non-keyword Mk identifier derived from `name` in arena
/// `a`: replaces non-identifier bytes with `_`, prefixes `_` if `name` starts
/// with a digit, turns `""` or `"_"` into `"__"`, and appends `_` when the
/// result is a keyword. O(n) in `name.Len()`.
export SafeIdent(a: &Arena, name: str): OutOfMemory!str from a {
    b := name.AsBytes()
    n := b.Len()
    if n == 0 { return try a.Dup("__") }
    var t := Text.New(a)
    if b[0] >= 48 && b[0] <= 57 {
        try t.Push("_")
    }
    var run := 0
    for i in 0..n {
        if !IdentByte(b[i]) {
            if run < i {
                try t.Push(name[run..i])
            }
            try t.Push("_")
            run = i + 1
        }
    }
    if run < n {
        try t.Push(name[run..n])
    }
    s := t.Str()
    if s == "_" { return try a.Dup("__") }
    if IsKeyword(s) {
        try t.Push("_")
    }
    return try a.Dup(t.Str())
}

/// Finds the first line of `doc` whose trimmed content begins with `key:` and
/// returns the trimmed remainder after `:` as a view of `doc`, or `none`.
/// O(doc.Len()); allocates nothing.
export Directive(doc: str, key: str): ?str from doc {
    db := doc.AsBytes()
    kb := key.AsBytes()
    dn := db.Len()
    kn := kb.Len()
    if kn == 0 { return none }
    var pos := 0
    for pos < dn {
        var end := pos
        for end < dn && db[end] != 10 {
            end += 1
        }
        var lo := pos
        for lo < end && IsSpace(db[lo]) {
            lo += 1
        }
        var hi := end
        for hi > lo && IsSpace(db[hi - 1]) {
            hi -= 1
        }
        if hi - lo > kn && BytesEqualAt(db, lo, kb) {
            var j := lo + kn
            for j < hi && (db[j] == 32 || db[j] == 9) {
                j += 1
            }
            if j < hi && db[j] == 58 {
                j += 1
                for j < hi && (db[j] == 32 || db[j] == 9) {
                    j += 1
                }
                return some(doc[j..hi])
            }
        }
        pos = end + 1
    }
    return none
}

IdentByte(c: u8): bool {
    return c == 95 || (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
}

IsSpace(c: u8): bool {
    return c == 32 || c == 9 || c == 13
}

BytesEqualAt(hay: []u8, off: int, needle: []u8): bool {
    for i in 0..needle.Len() {
        if hay[off + i] != needle[i] { return false }
    }
    return true
}
