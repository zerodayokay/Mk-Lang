// Why: the report of a failed Assert should show what was asserted and both
// sides of its comparison, so that most failures need no second run.
//
// What: AssertText and AssertSides, the hooks a failing Assert calls in dev
// and test builds, and the writer that shows one side.
//
// How: lower emits the call in the failing block (internal/lower assert.go)
// and mono drops it in release, so no release binary holds this file. Both
// hooks take Reporting's protocol (panic.mk): the report line is written at
// stage 2, the sides after it at stage 3, where a panic inside a Format
// only ends the process, with the line already out. AssertSides is one call
// of AssertShow per type, so the code each compared type adds stays small.

import std.core
import std.raw
import std.sys

// PanicAssert is the code of a failed Assert.
const PanicAssert: u32 = 7

// SideMax is the longest text of one side, "..." aside.
const SideMax: int = 480

// Side collects the text of one value: at most SideMax bytes, on one line.
struct Side {
    buf: [512]u8
    used: int
    // mark is the quote around a str or a char, whose bytes are escaped as
    // in source; 0 for any other type.
    mark: u8
    cut: bool
}

type Show = fn(*u8, u32, mut core.Writer): WriteError!void

/// AssertText reports a failed Assert at site whose condition is text, and
/// ends the process with status 101: it never returns. Its result is not
/// `never` because the call is dropped in release and the bare panic behind
/// it stays. O(text); allocates nothing.
export AssertText(site: &Site, text: str) {
    AssertLine(site, text)
    EndReport()
}

/// AssertSides is AssertText that also shows both sides of the comparison
/// text spells. It never returns. O(text) plus the two Format calls;
/// allocates nothing of its own.
export AssertSides[T: Format](site: &Site, text: str, left: &T, right: &T) {
    var mark := u8(0)
    if T is str {
        mark = b'"'
    }
    if T is char {
        mark = b'\''
    }
    unsafe "the addresses of two live T, read as T by FmtValue[T]" {
        AssertShow(
            site,
            text,
            core.FmtValue[T],
            raw.PtrCast[T, u8](raw.Of(left)),
            raw.PtrCast[T, u8](raw.Of(right)),
            mark,
        )
    }
}

// AssertShow is AssertSides for values behind pointers, once per program.
AssertShow(site: &Site, text: str, show: Show, left: *u8, right: *u8, mark: u8): never {
    AssertLine(site, text)
    ShowSide("  left:  ", show, left, mark)
    ShowSide("  right: ", show, right, mark)
    EndReport()
}

// AssertLine writes "panic: assert at <file>:<line>:<col>: <text>\n", in one
// write when it fits 1,024 bytes, else in order.
AssertLine(site: &Site, text: str) {
    // Edge: as Report's store: only the winner's hook reads it.
    Panics.code.Store(PanicAssert)
    BeginReport(raw.Of(site), PanicText(PanicAssert), "", "")
    var pos: [64]u8 = [0; 64]
    var n := Put(mut pos, 0, ":")
    n = Digits(mut pos, n, u64(site.line))
    n = Put(mut pos, n, ":")
    n = Digits(mut pos, n, u64(site.col))
    n = Put(mut pos, n, ": ")
    var line: [1024]u8 = [0; 1024]
    var m := Put(mut line, 0, "panic: assert at ")
    m = Put(mut line, m, site.file)
    for i in 0..n {
        if m + i < 1024 {
            line[m + i] = pos[i]
        }
    }
    m = Put(mut line, m + n, text)
    m = Put(mut line, m, "\n")
    if m <= 1024 {
        sys.FatalWrite(line[..m])
    } else {
        sys.FatalWrite("panic: assert at ".AsBytes())
        sys.FatalWrite(site.file.AsBytes())
        sys.FatalWrite(pos[..n])
        sys.FatalWrite(text.AsBytes())
        sys.FatalWrite("\n".AsBytes())
    }
    // Edge: program order only, as Reporting's.
    Panics.stage.Store(3)
}

const SideTable = core.WriterTable(write: SideWrite, flush: SideFlush)

// ShowSide writes one line: label and the value at p.
ShowSide(label: str, show: Show, p: *u8, mark: u8) {
    var side := Side(buf: [0; 512], used: 0, mark: 0, cut: false)
    side.AddText(label)
    if mark != 0 {
        side.Add(mark)
    }
    side.mark = mark
    unsafe "side and piece live in this frame, longer than the Writer over them" {
        var piece: [64]u8 = [0; 64]
        var w := core.NewWriter(
            DirectIo(),
            raw.Of(&SideTable),
            raw.Addr(raw.OfMut(mut side)),
            mut piece[..],
        )
        show(p, 0, mut w) else {}
        w.Flush() else {}
    }
    side.mark = 0
    if side.cut {
        side.DropPartial()
        side.AddText("...")
    } else if mark != 0 {
        side.Add(mark)
    }
    side.Add(b'\n')
    sys.FatalWrite(side.buf[..side.used])
}

SideWrite(w: mut core.Writer, b: []u8): WriteError!void {
    unsafe "ShowSide's Side, alive while its Writer is" {
        s := raw.PtrCast[u8, Side](raw.FromAddr[u8](core.WriterCtx(&w)))
        for c in b {
            (*s).Value(c)
        }
    }
}

SideFlush(w: mut core.Writer): WriteError!void {
    return
}

// Add appends c: ShowSide leaves room past SideMax for what ends a line.
Side.Add(mut self, c: u8) {
    if self.used < 512 {
        self.buf[self.used] = c
        self.used += 1
    }
}

Side.AddText(mut self, s: str) {
    for c in s.AsBytes() {
        self.Add(c)
    }
}

// Value appends one byte of the value, escaped so that the line stays one
// line and, inside quotes, reads as a literal.
Side.Value(mut self, c: u8) {
    if self.cut || self.used >= SideMax {
        self.cut = true
        return
    }
    if self.mark != 0 && (c == self.mark || c == b'\\') {
        self.Add(b'\\')
        self.Add(c)
        return
    }
    match c {
        b'\n' {
            self.AddText("\\n")
        }
        b'\r' {
            self.AddText("\\r")
        }
        b'\t' {
            self.AddText("\\t")
        }
        _ {
            if c < 32 || c == 127 {
                self.AddText("\\x")
                self.Add(Hex(c >> 4))
                self.Add(Hex(c & 15))
            } else {
                self.Add(c)
                if c >= 0x80 {
                    self.Unseen()
                }
            }
        }
    }
}

// Unseen writes the character that ends at used as \u{..} when a terminal
// acts on it instead of showing it: a C1 control, a line or paragraph
// separator, a mark or override of the text's direction.
Side.Unseen(mut self) {
    n := self.used
    if n < 2 { return }
    c := u32(self.buf[n - 1])
    b := u32(self.buf[n - 2])
    if b == 0xC2 && c < 0xA0 {
        self.Escape(2, c) // U+0080 to U+009F
        return
    }
    if b == 0xD8 && c == 0x9C {
        self.Escape(2, 0x61C)
        return
    }
    if n < 3 || self.buf[n - 3] != 0xE2 { return }
    u := 0x2000 + ((b & 63) << 6) + (c & 63)
    if u == 0x200E || u == 0x200F || u >= 0x2028 && u <= 0x202E || u >= 0x2066 && u <= 0x2069 {
        self.Escape(3, u)
    }
}

// Escape writes \u{..} of u over the last n bytes.
Side.Escape(mut self, n: int, u: u32) {
    self.used -= n
    self.AddText("\\u{")
    var shift := u32(12)
    for shift > 0 {
        if u >> shift != 0 {
            self.Add(Hex(Trunc[u8](u >> shift & 15)))
        }
        shift -= 4
    }
    self.Add(Hex(Trunc[u8](u & 15)))
    self.Add(b'}')
}

// DropPartial removes a UTF-8 sequence the cut left without its end.
Side.DropPartial(mut self) {
    var i := self.used
    for i > 0 && self.buf[i - 1] & 0xC0 == 0x80 {
        i -= 1
    }
    if i > 0 && self.buf[i - 1] >= 0xC0 {
        self.used = i - 1
    }
}

Hex(n: u8): u8 {
    return if n < 10 {
        b'0' + n
    } else {
        b'a' + (n - 10)
    }
}
