// verdict: ok
// rule: D-255
// note: a hole reads the scope in an evaluation, in a fields loop, and of a value lent by a generic function; a reference takes the specs of its value; an escape is no hole
const Base = 0x1f

const Label = Join(EvalArena(), 3)

struct Pt {
    x: int
    y: str
}

linear struct Tok {
    n: int
}

impl Format for Tok {
    Format(&self, w: mut Writer): WriteError!void {
        try Print(w, "T{self.n:02}")
    }
}

Join(a: &Arena, n: int): str from a {
    return a.Fmt("{n}/{Base:x}") else { "" }
}

Each(w: mut Writer, p: &Pt): WriteError!void {
    for name, value in fields(&*p) {
        try Print(mut *w, "{name}={value};")
    }
}

ByValue[T: Format](w: mut Writer, v: T): T {
    Print(w, "[{v}]") else {}
    return v
}

export Main(sys: &System): WriteError!void {
    var out := sys.Stdout()
    p := Pt(x: 1, y: "b")
    try Each(mut out, &p)
    Tok(n: _) := ByValue(mut out, Tok(n: 3))
    r := &p.x
    try sys.Print("{Label} {r:3}|{r:04x} caf\u{e9} \u{ab}\n")
    try sys.Print("{r:3}\n", (r))
}
