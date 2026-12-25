// verdict: ok
// rule: D-255
// note: a hole reads a local, parameter, loop variable, constant, global or field path in scope; a value that is not plain is borrowed; a written field wins
import std.log

const Limit = 4
var Hits: int = 0

struct Pt {
    x: int
}

struct Row {
    name: str
    at: Pt
}

impl Format for Row {
    Format(&self, w: mut Writer): WriteError!void {
        try Print(mut *w, "{self.name}@{self.at.x:02}")
    }
}

Say[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    try SayOn(mut *w, f, args)
}

SayOn[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    try Print(w, f, args)
}

Show[T: Format](w: mut Writer, v: &T, xs: &List[int]): WriteError|OutOfMemory!void {
    try Print(mut *w, "{v} {xs} {{v}} {v:>9}\n")
}

Apply(const f: fn()) {
    f()
}

export Main(sys: &System): WriteError|OutOfMemory!void {
    r := Row(name: "a", at: Pt(x: 1))
    p := &r
    try sys.Print("{r} {p.name} {Limit} {Hits} {p.at.x:04x} {r}\n")
    for i in 0..Limit {
        try sys.PrintErr("{i} of {n}\n", (n: Limit * 2))
    }
    var out := sys.Stdout()
    try Say(mut out, "{r.name} {q}\n", (q: true))
    n := 1
    try Print(mut out, "{n}\n", (n: "wins"))
    var xs := List[int].New(sys.arena)
    try xs.Push(n)
    try Show(mut out, p, &xs)
    var l := log.Logger.New(mut out, log.Level.Info)
    try l.Info("{n} items")
    s := try sys.arena.Fmt("""
        {r.name}
          {n:+}
        """)
    Apply(fn() {
        sys.Print("{s} {r}\n") else {}
    })
}
