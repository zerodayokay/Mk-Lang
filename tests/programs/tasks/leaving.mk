// Why: every way out of a block runs the block's cleanups once, latest first. A block with many
// ways out shares one copy of its cleanups between them, so the same function is lowered in two
// forms, and an error that leaves a try scope takes a path of its own.
// What: a line per way out with the cleanups that ran, for functions with few ways out and for
// functions with all of them, through try scope, scope, a try scope in a try scope and behind a
// try scope, then loops whose cleanups hold a loop.
// How: each cleanup and each statement that must or must not run notes one letter in a Trace.
// Capitals are onerr, small letters defer: c is noted by the scope's block, b by the loop's and a
// by the function's, s after the scope and e after the loop. The number is the result.
import std.time

error Late
error Body

type Error = Late | Body | time.TimedOut | Canceled

enum Way {
    End
    Return
    Fail
    Try
    Break
    Continue
    Child
    Deadline
    Cancel
}

struct Trace {
    bytes: [32]u8
    len: int
}

Trace.New(): Trace {
    return Trace(bytes: [0; 32], len: 0)
}

Trace.Note(mut self, letter: u8) {
    self.bytes[self.len] = letter
    self.len += 1
}

Trace.Str(&self): str {
    return str.From(self.bytes[..self.len]) else { return "not UTF-8" }
}

// Work is the task of every scope: it fails, waits for its scope's end, or does nothing.
Work(io: Io, s: &Scope[Error], way: Way): Error!void {
    if way == Way.Child {
        fail Late
    }
    if way == Way.Deadline || way == Way.Cancel {
        io.Sleep(time.Seconds(3_600)) else {
            if s.Expired() {
                fail time.TimedOut
            }
            fail Canceled
        }
    }
}

Nothing() {}

Tick(way: Way): Body!int {
    if way == Way.Try {
        fail Body
    }
    return 1
}

// Many has every way out, so each of its blocks shares its cleanups.
Many(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            if way == Way.Deadline {
                s.CancelAfter(time.Millis(5))
            }
            s.go Work(io, &s, way)
            if way == Way.Return { return 1 }
            if way == Way.Fail { fail Body }
            _ = try Tick(way)
            if way == Way.Break { break }
            if way == Way.Continue { continue }
            if way == Way.Cancel {
                s.Cancel()
                try io.Sleep(time.Seconds(3_600))
            }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    if way == Way.Child { return 2 }
    if way == Way.Deadline { return 3 }
    return 0
}

// ManyPlain is Many through a scope whose tasks cannot fail.
ManyPlain(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        scope s := io.Scope() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            s.go Nothing()
            if way == Way.Return { return 1 }
            if way == Way.Fail { fail Body }
            _ = try Tick(way)
            if way == Way.Break { break }
            if way == Way.Continue { continue }
            if way == Way.Cancel {
                s.Cancel()
                try io.Sleep(time.Seconds(3_600))
            }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    if way == Way.Child { return 2 }
    if way == Way.Deadline { return 3 }
    return 0
}

// ManyNested is Many with a second try scope around the first. Its block notes d.
ManyNested(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope r := io.ScopeOf[Error]() {
            defer t.Note(b'd')
            onerr t.Note(b'D')
            r.go Work(io, &r, Way.End)
            try scope s := io.ScopeOf[Error]() {
                defer t.Note(b'c')
                onerr t.Note(b'C')
                if way == Way.Deadline {
                    s.CancelAfter(time.Millis(5))
                }
                s.go Work(io, &s, way)
                if way == Way.Return { return 1 }
                if way == Way.Fail { fail Body }
                _ = try Tick(way)
                if way == Way.Break { break }
                if way == Way.Continue { continue }
                if way == Way.Cancel {
                    s.Cancel()
                    try io.Sleep(time.Seconds(3_600))
                }
            }
            if way == Way.Child { return 2 }
            if way == Way.Deadline { return 3 }
            if way == Way.Return { return 4 }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    if way == Way.Child { return 2 }
    if way == Way.Deadline { return 3 }
    return 0
}

// ManyAfter has every way out behind its scope, so the error of the scope is the first one that
// needs the shared cleanups of the blocks around it. A round that reaches its end notes f.
ManyAfter(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            if way == Way.Deadline {
                s.CancelAfter(time.Millis(5))
            }
            s.go Work(io, &s, way)
            if way == Way.Cancel {
                s.Cancel()
            }
        }
        t.Note(b's')
        if way == Way.Return { return 1 }
        if way == Way.Fail { fail Body }
        _ = try Tick(way)
        if way == Way.Break { break }
        if way == Way.Continue { continue }
        t.Note(b'f')
    }
    t.Note(b'e')
    if way == Way.Child { return 2 }
    if way == Way.Deadline { return 3 }
    return 0
}

// The Few functions have one way out beside the end, so every exit has its own cleanups.
FewReturn(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            s.go Work(io, &s, way)
            if way == Way.Return { return 1 }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    return 0
}

FewFail(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            s.go Work(io, &s, way)
            if way == Way.Fail { fail Body }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    return 0
}

FewTry(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            s.go Work(io, &s, way)
            _ = try Tick(way)
        }
        t.Note(b's')
    }
    t.Note(b'e')
    return 0
}

FewBreak(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            s.go Work(io, &s, way)
            if way == Way.Break { break }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    return 0
}

FewContinue(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            s.go Work(io, &s, way)
            if way == Way.Continue { continue }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    return 0
}

// FewCancel ends by itself, by its task's error, by a deadline or by its own cancel.
FewCancel(io: Io, t: mut Trace, way: Way): Error!int {
    defer t.Note(b'a')
    onerr t.Note(b'A')
    for _ in 0..2 {
        defer t.Note(b'b')
        onerr t.Note(b'B')
        try scope s := io.ScopeOf[Error]() {
            defer t.Note(b'c')
            onerr t.Note(b'C')
            if way == Way.Deadline {
                s.CancelAfter(time.Millis(5))
            }
            s.go Work(io, &s, way)
            if way == Way.Cancel {
                s.Cancel()
                try io.Sleep(time.Seconds(3_600))
            }
        }
        t.Note(b's')
    }
    t.Note(b'e')
    return 0
}

type Leaver = fn(io: Io, t: mut Trace, way: Way): Error!int

// Show prints one line: what ran, then the result or the error.
Show(sys: &System, name: str, form: str, f: Leaver, way: Way): WriteError!void {
    var t := Trace.New()
    n := f(sys.io, mut t, way) else e {
        try sys.Print("{name}, {form}: {ran} {e}\n", (name, form, ran: t.Str(), e))
        return
    }
    try sys.Print("{name}, {form}: {ran} {n}\n", (name, form, ran: t.Str(), n))
}

// ShowAll prints one way through few, which has only that way, and through each form of Many.
ShowAll(sys: &System, name: str, few: Leaver, way: Way): WriteError!void {
    try Show(sys, name, "few", few, way)
    try Show(sys, name, "many", Many, way)
    try Show(sys, name, "plain", ManyPlain, way)
    try Show(sys, name, "nested", ManyNested, way)
    try Show(sys, name, "after", ManyAfter, way)
}

// ShowOuter is Show in a scope that is cancelled already.
ShowOuter(sys: &System, form: str, f: Leaver): WriteError!void {
    var t := Trace.New()
    var why := "nothing failed"
    scope p := sys.io.Scope() {
        p.Cancel()
        _ = f(sys.io, mut t, Way.Deadline) else e {
            why = match e {
                Canceled { "Canceled" }
                _ { "another error" }
            }
            0
        }
    }
    try sys.Print("cancelled from outside, {form}: {ran} {why}\n", (form, ran: t.Str(), why))
}

// Sum leaves its loop at one place, and the cleanup on that way holds a loop.
Sum(n: int): int {
    var sum := 0
    for {
        defer {
            for i in 0..3 { sum += i }
        }
        sum += 100
        if sum > n { break }
    }
    return sum
}

// Deep leaves two loops at once.
Deep(n: int): int {
    var sum := 0
    outer: for {
        defer {
            for i in 0..3 { sum += i }
        }
        for {
            defer {
                for i in 0..5 { sum += i }
            }
            sum += 100
            if sum > n { break outer }
        }
    }
    return sum
}

export Main(sys: &System): WriteError!void {
    try ShowAll(sys, "end", FewCancel, Way.End)
    try ShowAll(sys, "return", FewReturn, Way.Return)
    try ShowAll(sys, "fail", FewFail, Way.Fail)
    try ShowAll(sys, "try", FewTry, Way.Try)
    try ShowAll(sys, "break", FewBreak, Way.Break)
    try ShowAll(sys, "continue", FewContinue, Way.Continue)
    try ShowAll(sys, "child", FewCancel, Way.Child)
    try ShowAll(sys, "deadline", FewCancel, Way.Deadline)
    try ShowAll(sys, "cancel", FewCancel, Way.Cancel)
    try ShowOuter(sys, "few", FewCancel)
    try ShowOuter(sys, "many", Many)
    try ShowOuter(sys, "nested", ManyNested)
    try ShowOuter(sys, "after", ManyAfter)
    try sys.Print("loops in cleanups: {a} {b}\n", (a: Sum(250), b: Deep(250)))
}
