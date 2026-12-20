// Why: the same archive can be created on Unix and extracted on Windows.
// What: one portable spelling for every path and an index of claimed paths.
// How: reject ambiguous components before a filesystem call. Remember the
// implied parents so a file cannot later replace a directory or vice versa.

import std.ascii
import std.hash

// Windows device names also apply before an extension. The three raised
// digits are U+00B9, U+00B2 and U+00B3.
Device(s: str): bool {
    var end := if at := s.Find(".") { at } else { s.Len() }
    for end > 0 && s.Byte(end - 1) == b' ' { end -= 1 }
    stem := s.AsBytes()[..end]
    for word in ["con", "prn", "aux", "nul", "conin$", "conout$", "clock$"] {
        if ascii.EqualFold(stem, word.AsBytes()) { return true }
    }
    if end < 4 { return false }
    if !ascii.EqualFold(stem[..3], "com".AsBytes()) &&
        !ascii.EqualFold(stem[..3], "lpt".AsBytes()) { return false }
    if end == 4 { return ascii.IsDigit(stem[3]) }
    return end == 5 && stem[3] == 0xc2 && (stem[4] == 0xb9 || stem[4] == 0xb2 || stem[4] == 0xb3)
}

/// Check an entry's relative UTF-8 path using limits.name and limits.depth.
/// Reject empty, dot, parent, drive, device and ambiguous components.
/// This scans the path once with constant scratch and no filesystem access.
export CheckPath(name: str, limits: Limits): Invalid!void {
    if name.Len() > limits.name || name.Len() > 4096 { fail Invalid(problem: Problem.Limits) }
    var depth := 0
    var start := 0
    for i in 0..name.Len() + 1 {
        if i < name.Len() {
            c := name.Byte(i)
            if c < 32 || c == 127 || c == b'\\' || c == b':' || c == b'<' || c == b'>' ||
                c == b'"' || c == b'|' || c == b'*' || c == b'?' { fail Invalid(problem: Problem.Path) }
            if c != b'/' { continue }
        }
        depth += 1
        if depth > limits.depth || depth > 128 { fail Invalid(problem: Problem.Limits) }
        if start == i || i - start > 255 || name.Byte(i - 1) == b'.' || name.Byte(i - 1) == b' ' ||
            Device(name[start..i]) { fail Invalid(problem: Problem.Path) }
        start = i + 1
    }
}

// Keep byte offsets in the growable path buffer. This also keeps the
// metadata independent of the caller's reader, writer and temporary names.
struct Meta {
    start: int
    end: int
    kind: Kind
    size: ?int
    modified: ?i64
    permissions: ?u16
}

struct Claim {
    parent: int
    start: int
    end: int
    next: int
    dir: bool
    implicit: bool
}

view struct Index {
    key: HashKey
    names: List[u8]
    paths: Map[u64, int]
    claims: List[Claim]
    entries: List[Meta]
    budget: Budget
    fresh: int
}

Index.New(a: &Arena, io: Io, limits: Limits): Canceled!Index from a {
    return Index(key: try HashKey.New(io), names: List[u8].New(a), paths: Map[u64, int].New(a),
        claims: List[Claim].New(a), entries: List[Meta].New(a), budget: Budget(
            limits,
            ..zero
        ), fresh: 0)
}

Index.At(&self, i: int): Entry from self {
    m := self.entries.Items()[i]
    // Both offsets delimit exactly one checked UTF-8 string.
    name := str.From(self.names.Items()[m.start..m.end]).Must()
    return Entry(name, kind: m.kind, size: m.size, modified: m.modified, permissions: m.permissions)
}

// Hash one folded component with the ID of its parent. A matching hash
// still needs an exact comparison. Resolve collisions by walking the
// chain of claims with that hash. ID zero is the root and chain end.
Index.ClaimPath(mut self, parent: int, start: int, end: int, part: bool, dir: bool): Error!int {
    var b: [259]u8 = Zero()
    SetWord(mut b, 0, Cast[u32](parent))
    component := self.names.Items()[start..end]
    for i, c in component { b[i + 4] = ascii.Lower(c) }
    key := hash.Sip13(b[..component.Len() + 4], self.key)
    var slot := self.paths.Entry(&key)
    first := if found := slot.Value() { *found } else { 0 }
    var id := first
    for id > 0 {
        c := self.claims.Items()[id - 1]
        other := self.names.Items()[c.start..c.end]
        if parent == c.parent && ascii.EqualFold(other, component) {
            for i, x in component {
                if x != other[i] { fail Invalid(problem: Problem.Conflict) }
            }
            if !c.dir || (!part && (!c.implicit || !dir)) { fail Invalid(problem: Problem.Conflict) }
            if !part { self.claims.ItemsMut()[id - 1].implicit = false }
            return id
        }
        id = c.next
    }
    try self.claims.Push(Claim(parent, start, end, next: first, dir, implicit: part))
    id = self.claims.Len()
    if prev := slot.Value() {
        *prev = id
    } else {
        _ = try slot.Insert(key, id)
    }
    return id
}

Index.Register(mut self, entry: Entry): Error!void {
    name := entry.name
    try self.budget.Accept(name, self.entries.Len(), entry.size)
    if entry.kind == Kind.Directory {
        n := entry.size else fail Invalid(problem: Problem.Size)
        if n != 0 { fail Invalid(problem: Problem.Size) }
    }
    before := self.claims.Len()
    pos := self.names.Len()
    try self.names.Extend(name.AsBytes())
    var parent := 0
    var start := pos
    for i in 0..name.Len() + 1 {
        part := i < name.Len()
        if part && name.Byte(i) != b'/' { continue }
        parent = try self.ClaimPath(
            parent,
            start,
            pos + i,
            part,
            part || entry.kind == Kind.Directory,
        )
        start = pos + i + 1
    }
    self.fresh = self.claims.Len() - before
    try self.entries.Push(Meta(start: pos, end: pos + name.Len(), kind: entry.kind, size: entry.size,
        modified: entry.modified, permissions: entry.permissions))
}
