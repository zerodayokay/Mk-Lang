// Why: TOML uses different escaping and newline rules for single-line,
// multiline, basic and literal strings. Source positions refer to bytes.
//
// What: Cursor, whitespace, comments, keys and string decoding.
//
// How: scan ASCII delimiters on UTF-8 boundaries. Copy whole runs between
// escapes, validating Unicode scalar values before constructing a char.

import std.ascii

plain view struct Cursor {
    s: str
    i: int
    line: int
    start: int
}

Cursor.Pos(&self): Position {
    return Position(line: self.line, column: self.i - self.start + 1, offset: self.i)
}

Cursor.End(&self): bool {
    return self.i == self.s.Len()
}

Cursor.Head(&self): u8 {
    return if self.End() { 0 } else { self.s.Byte(self.i) }
}

Cursor.Take(mut self, c: u8): bool {
    if self.End() || self.s.Byte(self.i) != c { return false }
    self.i += 1
    return true
}

Cursor.Expect(mut self, c: u8): Invalid!void {
    if !self.Take(c) { fail Reject(Problem.Syntax, self.Pos()) }
}

Cursor.Space(mut self) {
    for self.Head() == 32 || self.Head() == 9 { self.i += 1 }
}

Cursor.Newline(mut self): Invalid!bool {
    if self.Head() == 13 {
        if self.i + 1 >= self.s.Len() || self.s.Byte(self.i + 1) != 10 {
            fail Reject(Problem.Syntax, self.Pos())
        }
        self.i += 1
    }
    if !self.Take(10) { return false }
    self.line += 1
    self.start = self.i
    return true
}

Control(c: u8): bool {
    return (c < 32 && c != 9) || c == 127
}

Cursor.Comment(mut self): Invalid!void {
    if !self.Take(b'#') { return }
    for !self.End() && self.Head() != 10 && self.Head() != 13 {
        if Control(self.Head()) { fail Reject(Problem.Syntax, self.Pos()) }
        self.i += 1
    }
}

// Before expressions and inside arrays, comments can run to EOF.
Cursor.Skip(mut self): Invalid!void {
    for {
        self.Space()
        try self.Comment()
        if !try self.Newline() { return }
    }
}

Cursor.Key(mut self, a: &Arena): Error!str from a {
    self.Space()
    c := self.Head()
    if c == 39 || c == 34 { return try self.Quoted(a, false) }
    begin := self.i
    for {
        b := self.Head()
        if !ascii.IsAlpha(b) && !ascii.IsDigit(b) && b != b'-' && b != b'_' { break }
        self.i += 1
    }
    if begin == self.i { fail Reject(Problem.BadKey, self.Pos()) }
    return try a.Dup(self.s[begin..self.i])
}

Cursor.HexChar(mut self, width: int): Invalid!char {
    at := self.Pos()
    var cp: u32 = 0
    for _ in 0..width {
        n := ascii.HexValue(self.Head()) else fail Reject(Problem.BadString, self.Pos())
        cp = (cp << 4) | u32(n)
        self.i += 1
    }
    if cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) { fail Reject(Problem.BadString, at) }
    return Cast[char](cp)
}

Cursor.Escape(mut self, text: mut Text, multi: bool): Error!void {
    at := self.Pos()
    if multi {
        self.Space()
        if try self.Newline() {
            for {
                self.Space()
                if !try self.Newline() { break }
            }
            return
        }
        if self.i != at.offset { fail Reject(Problem.BadString, at) }
    }
    if self.End() { fail Reject(Problem.BadString, at) }
    c := self.Head()
    self.i += 1
    match c {
        b'b' { try text.PushChar(Cast[char](8)) }
        b't' { try text.Push("\t") }
        b'n' { try text.Push("\n") }
        b'f' { try text.PushChar(Cast[char](12)) }
        b'r' { try text.Push("\r") }
        b'"' { try text.Push("\"") }
        b'\\' { try text.Push("\\") }
        b'u' { try text.PushChar(try self.HexChar(4)) }
        b'U' { try text.PushChar(try self.HexChar(8)) }
        _ { fail Reject(Problem.BadString, at) }
    }
}

Cursor.Quoted(mut self, a: &Arena, allow_multi: bool): Error!str from a {
    delim := self.Head()
    self.i += 1
    var multi := false
    if allow_multi && self.i + 1 < self.s.Len() &&
        self.Head() == delim && self.s.Byte(self.i + 1) == delim {
        self.i += 2
        multi = true
        _ = try self.Newline()
    }
    var result := Text.New(a)
    for {
        begin := self.i
        for !self.End() {
            c := self.Head()
            if c == delim || Control(c) || (c == 92 && delim == 34) { break }
            self.i += 1
        }
        if self.i > begin {
            try result.Push(self.s[begin..self.i])
        }
        if self.End() { fail Reject(Problem.BadString, self.Pos()) }
        if self.Head() == delim {
            if !multi {
                self.i += 1
                return result.Done()
            }
            // One or two quotes may occur immediately before the delimiter.
            start := self.i
            for self.i - start < 5 && self.Take(delim) {}
            n := self.i - start
            if n >= 3 {
                try result.Push(self.s[start..start + n - 3])
                return result.Done()
            }
            try result.Push(self.s[start..self.i])
        } else if self.Take(92) {
            try self.Escape(mut result, multi)
        } else if multi && try self.Newline() {
            try result.Push("\n")
        } else {
            fail Reject(Problem.BadString, self.Pos())
        }
    }
}
