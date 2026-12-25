// Pattern tests as a program sees them (`x is P`, comma conditions).
// - The table: for each kind of subject, each pattern is asked as `x is P` and as a `match`; a
//   function returns one bit per pattern that holds, and Differ adds a million where the two
//   spellings disagree. The table is a constant too, so the evaluator gives the same answers.
// - Order: the parts of a condition run left to right, a part that fails ends what the earlier
//   parts opened, and the one else runs whichever part failed.
// - Temporaries: a pattern borrows from a call's result, which lives to the end of the block.
// - A linear value that a test names is consumed in the block, one that a test only looks at is
//   still the caller's.
// Expected output: patterntest.out, the same in dev and release.
enum Shape {
    Circle(r: int)
    Rect(w: int, h: int)
    Empty
}

enum Tree[T] {
    Leaf
    Node(v: T)
}

struct Pt {
    x: int
    y: int
}

error Bad(need: int)
error Worse

const K: int = 7

Get(n: int): Bad|Worse!int {
    if n < 0 {
        fail Bad(need: -n)
    }
    if n == 0 {
        fail Worse
    }
    return n
}

Differ(a: bool, b: bool): int {
    return if a == b { 0 } else { 1_000_000 }
}

Enum(x: Shape): int {
    var bits := 0
    if x is .Empty {
        bits += 1
    }
    bits += Differ((x is .Empty), match x {
        .Empty { true }
        _ { false }
    })
    if x is .Circle(r: 3) {
        bits += 2
    }
    bits += Differ((x is .Circle(r: 3)), match x {
        .Circle(r: 3) { true }
        _ { false }
    })
    if x is .Circle(r: n) {
        bits += 4 + 0 * n
    }
    bits += Differ(bits >= 4, match x {
        .Circle(r: n) { n == n }
        _ { false }
    })
    if x is .Circle(r: 0..4) | .Rect(w: 0..4, h: _) {
        bits += 8
    }
    bits += Differ((x is .Circle(r: 0..4) | .Rect(w: 0..4, h: _)), match x {
        .Circle(r: 0..4) | .Rect(w: 0..4, h: _) { true }
        _ { false }
    })
    if x is .Rect(w: 1, h: n) {
        bits += 16 + 0 * n
    }
    bits += Differ(bits >= 16, match x {
        .Rect(w: 1, h: n) { n == n }
        _ { false }
    })
    if x is .Circle | .Empty {
        bits += 32
    }
    bits += Differ((x is .Circle | .Empty), match x {
        .Circle | .Empty { true }
        _ { false }
    })
    if x is Shape.Rect(w: _, h: 5..) {
        bits += 64
    }
    bits += Differ((x is Shape.Rect(w: _, h: 5..)), match x {
        Shape.Rect(w: _, h: 5..) { true }
        _ { false }
    })
    return bits
}

EnumRef(x: &Shape): int {
    var bits := 0
    if x is .Empty {
        bits += 1
    }
    bits += Differ((x is .Empty), match x {
        .Empty { true }
        _ { false }
    })
    if x is .Circle(r: 3) {
        bits += 2
    }
    bits += Differ((x is .Circle(r: 3)), match x {
        .Circle(r: 3) { true }
        _ { false }
    })
    if x is .Rect(w: _, h: 5..) {
        bits += 4
    }
    bits += Differ((x is .Rect(w: _, h: 5..)), match x {
        .Rect(w: _, h: 5..) { true }
        _ { false }
    })
    return bits
}

Errors(x: Bad | Worse): int {
    var bits := 0
    if x is Worse {
        bits += 1
    }
    bits += Differ((x is Worse), match x {
        Worse { true }
        _ { false }
    })
    if x is Bad {
        bits += 2
    }
    bits += Differ((x is Bad), match x {
        Bad { true }
        _ { false }
    })
    if x is Bad(need: 3) {
        bits += 4
    }
    bits += Differ((x is Bad(need: 3)), match x {
        Bad(need: 3) { true }
        _ { false }
    })
    if x is Bad(need: n) {
        bits += 8 + 0 * n
    }
    bits += Differ(bits >= 8, match x {
        Bad(need: n) { n == n }
        _ { false }
    })
    if x is Bad(need: 0..2) | Worse {
        bits += 16
    }
    bits += Differ((x is Bad(need: 0..2) | Worse), match x {
        Bad(need: 0..2) | Worse { true }
        _ { false }
    })
    return bits
}

Call(x: int): int {
    var bits := 0
    if Get(x) is err(Worse) {
        bits += 1
    }
    bits += Differ((Get(x) is err(Worse)), match Get(x) {
        err(Worse) { true }
        _ { false }
    })
    if Get(x) is err(Bad) {
        bits += 2
    }
    bits += Differ((Get(x) is err(Bad)), match Get(x) {
        err(Bad) { true }
        _ { false }
    })
    if Get(x) is err(Bad(need: 3)) {
        bits += 4
    }
    bits += Differ((Get(x) is err(Bad(need: 3))), match Get(x) {
        err(Bad(need: 3)) { true }
        _ { false }
    })
    if Get(x) is err(Bad(need: n)) {
        bits += 8 + 0 * n
    }
    bits += Differ(bits >= 8, match Get(x) {
        err(Bad(need: n)) { n == n }
        _ { false }
    })
    if Get(x) is ok(5) {
        bits += 16
    }
    bits += Differ((Get(x) is ok(5)), match Get(x) {
        ok(5) { true }
        _ { false }
    })
    if Get(x) is ok(4..9) {
        bits += 32
    }
    bits += Differ((Get(x) is ok(4..9)), match Get(x) {
        ok(4..9) { true }
        _ { false }
    })
    return bits
}

Optional(x: ?int): int {
    var bits := 0
    if x is some(3) {
        bits += 1
    }
    bits += Differ((x is some(3)), match x {
        some(3) { true }
        _ { false }
    })
    if x is some(0..4) {
        bits += 2
    }
    bits += Differ((x is some(0..4)), match x {
        some(0..4) { true }
        _ { false }
    })
    if x is some(1) | none {
        bits += 4
    }
    bits += Differ((x is some(1) | none), match x {
        some(1) | none { true }
        _ { false }
    })
    return bits
}

Nested(x: ?Shape): int {
    var bits := 0
    if x is some(.Empty) {
        bits += 1
    }
    bits += Differ((x is some(.Empty)), match x {
        some(.Empty) { true }
        _ { false }
    })
    if x is some(.Circle(r: n)) {
        bits += 2 + 0 * n
    }
    bits += Differ(bits >= 2, match x {
        some(.Circle(r: n)) { n == n }
        _ { false }
    })
    if x is some(.Circle(r: 3)) | none {
        bits += 4
    }
    bits += Differ((x is some(.Circle(r: 3)) | none), match x {
        some(.Circle(r: 3)) | none { true }
        _ { false }
    })
    return bits
}

Ints(x: int): int {
    var bits := 0
    if x is 3 {
        bits += 1
    }
    bits += Differ((x is 3), match x {
        3 { true }
        _ { false }
    })
    if x is -1 {
        bits += 2
    }
    bits += Differ((x is -1), match x {
        -1 { true }
        _ { false }
    })
    if x is 0..9 {
        bits += 4
    }
    bits += Differ((x is 0..9), match x {
        0..9 { true }
        _ { false }
    })
    if x is 5.. {
        bits += 8
    }
    bits += Differ((x is 5..), match x {
        5.. { true }
        _ { false }
    })
    if x is ..0 {
        bits += 16
    }
    bits += Differ((x is ..0), match x {
        ..0 { true }
        _ { false }
    })
    if x is K {
        bits += 32
    }
    bits += Differ((x is K), match x {
        K { true }
        _ { false }
    })
    if x is 1 | 2 | K {
        bits += 64
    }
    bits += Differ((x is 1 | 2 | K), match x {
        1 | 2 | K { true }
        _ { false }
    })
    return bits
}

Bytes(x: u8): int {
    var bits := 0
    if x is b'a' {
        bits += 1
    }
    bits += Differ((x is b'a'), match x {
        b'a' { true }
        _ { false }
    })
    if x is 97..102 | 48 {
        bits += 2
    }
    bits += Differ((x is 97..102 | 48), match x {
        97..102 | 48 { true }
        _ { false }
    })
    return bits
}

Chars(x: char): int {
    var bits := 0
    if x is 'a' {
        bits += 1
    }
    bits += Differ((x is 'a'), match x {
        'a' { true }
        _ { false }
    })
    if x is 'a'..'f' | '0' {
        bits += 2
    }
    bits += Differ((x is 'a'..'f' | '0'), match x {
        'a'..'f' | '0' { true }
        _ { false }
    })
    return bits
}

Bools(x: bool): int {
    var bits := 0
    if x is true {
        bits += 1
    }
    bits += Differ((x is true), match x {
        true { true }
        _ { false }
    })
    if x is false {
        bits += 2
    }
    bits += Differ((x is false), match x {
        false { true }
        _ { false }
    })
    return bits
}

Strings(x: str): int {
    var bits := 0
    if x is "a" {
        bits += 1
    }
    bits += Differ((x is "a"), match x {
        "a" { true }
        _ { false }
    })
    if x is "a" | "bc" {
        bits += 2
    }
    bits += Differ((x is "a" | "bc"), match x {
        "a" | "bc" { true }
        _ { false }
    })
    if x is "" {
        bits += 4
    }
    bits += Differ((x is ""), match x {
        "" { true }
        _ { false }
    })
    return bits
}

Structs(x: Pt): int {
    var bits := 0
    if x is Pt(x: 0, y: n) {
        bits += 1 + 0 * n
    }
    bits += Differ(bits >= 1, match x {
        Pt(x: 0, y: n) { n == n }
        _ { false }
    })
    if x is Pt(x: 0, y: 1..) | Pt(x: 1, y: 0) {
        bits += 2
    }
    bits += Differ((x is Pt(x: 0, y: 1..) | Pt(x: 1, y: 0)), match x {
        Pt(x: 0, y: 1..) | Pt(x: 1, y: 0) { true }
        _ { false }
    })
    return bits
}

Field(x: Pt): int {
    var bits := 0
    if x.y is 0 {
        bits += 1
    }
    bits += Differ((x.y is 0), match x.y {
        0 { true }
        _ { false }
    })
    if x.y is 2..5 {
        bits += 2
    }
    bits += Differ((x.y is 2..5), match x.y {
        2..5 { true }
        _ { false }
    })
    return bits
}

Generic(x: Tree[int]): int {
    var bits := 0
    if x is .Leaf {
        bits += 1
    }
    bits += Differ((x is .Leaf), match x {
        .Leaf { true }
        _ { false }
    })
    if x is .Node(v: 3) {
        bits += 2
    }
    bits += Differ((x is .Node(v: 3)), match x {
        .Node(v: 3) { true }
        _ { false }
    })
    if x is .Node(v: n) {
        bits += 4 + 0 * n
    }
    bits += Differ(bits >= 4, match x {
        .Node(v: n) { n == n }
        _ { false }
    })
    return bits
}

Sum(): int {
    var sum := 0
    sum = (sum * 31 + Enum(Shape.Empty)) % 1_000_003
    sum = (sum * 31 + Enum(Shape.Circle(r: 3))) % 1_000_003
    sum = (sum * 31 + Enum(Shape.Circle(r: 4))) % 1_000_003
    sum = (sum * 31 + Enum(Shape.Rect(w: 1, h: 7))) % 1_000_003
    sum = (sum * 31 + Enum(Shape.Rect(w: 9, h: 2))) % 1_000_003
    sum = (sum * 31 + EnumRef(&Shape.Empty)) % 1_000_003
    sum = (sum * 31 + EnumRef(&Shape.Circle(r: 3))) % 1_000_003
    sum = (sum * 31 + EnumRef(&Shape.Rect(w: 1, h: 7))) % 1_000_003
    sum = (sum * 31 + Errors(Worse)) % 1_000_003
    sum = (sum * 31 + Errors(Bad(need: 3))) % 1_000_003
    sum = (sum * 31 + Errors(Bad(need: 1))) % 1_000_003
    sum = (sum * 31 + Call(0)) % 1_000_003
    sum = (sum * 31 + Call(-3)) % 1_000_003
    sum = (sum * 31 + Call(-1)) % 1_000_003
    sum = (sum * 31 + Call(5)) % 1_000_003
    sum = (sum * 31 + Call(20)) % 1_000_003
    sum = (sum * 31 + Optional(none)) % 1_000_003
    sum = (sum * 31 + Optional(some(3))) % 1_000_003
    sum = (sum * 31 + Optional(some(1))) % 1_000_003
    sum = (sum * 31 + Nested(none)) % 1_000_003
    sum = (sum * 31 + Nested(some(Shape.Empty))) % 1_000_003
    sum = (sum * 31 + Nested(some(Shape.Circle(r: 3)))) % 1_000_003
    sum = (sum * 31 + Nested(some(Shape.Circle(r: 8)))) % 1_000_003
    sum = (sum * 31 + Ints(3)) % 1_000_003
    sum = (sum * 31 + Ints(-1)) % 1_000_003
    sum = (sum * 31 + Ints(7)) % 1_000_003
    sum = (sum * 31 + Ints(9)) % 1_000_003
    sum = (sum * 31 + Ints(2)) % 1_000_003
    sum = (sum * 31 + Bytes(b'a')) % 1_000_003
    sum = (sum * 31 + Bytes(b'f')) % 1_000_003
    sum = (sum * 31 + Bytes(b'0')) % 1_000_003
    sum = (sum * 31 + Chars('a')) % 1_000_003
    sum = (sum * 31 + Chars('f')) % 1_000_003
    sum = (sum * 31 + Chars('0')) % 1_000_003
    sum = (sum * 31 + Bools(true)) % 1_000_003
    sum = (sum * 31 + Bools(false)) % 1_000_003
    sum = (sum * 31 + Strings("a")) % 1_000_003
    sum = (sum * 31 + Strings("bc")) % 1_000_003
    sum = (sum * 31 + Strings("")) % 1_000_003
    sum = (sum * 31 + Strings("b")) % 1_000_003
    sum = (sum * 31 + Structs(Pt(x: 0, y: 0))) % 1_000_003
    sum = (sum * 31 + Structs(Pt(x: 0, y: 4))) % 1_000_003
    sum = (sum * 31 + Structs(Pt(x: 1, y: 0))) % 1_000_003
    sum = (sum * 31 + Structs(Pt(x: 1, y: 1))) % 1_000_003
    sum = (sum * 31 + Field(Pt(x: 1, y: 0))) % 1_000_003
    sum = (sum * 31 + Field(Pt(x: 0, y: 4))) % 1_000_003
    sum = (sum * 31 + Generic(Tree[int].Leaf)) % 1_000_003
    sum = (sum * 31 + Generic(Tree[int].Node(v: 3))) % 1_000_003
    sum = (sum * 31 + Generic(Tree[int].Node(v: 4))) % 1_000_003
    return sum
}

Rows(sys: &System): WriteError!void {
    try sys.Print("Enum {a} {b} {c} {d} {e}\n", (a: Enum(Shape.Empty), b: Enum(Shape.Circle(r: 3)), c: Enum(Shape.Circle(r: 4)), d: Enum(Shape.Rect(w: 1, h: 7)), e: Enum(Shape.Rect(w: 9, h: 2))))
    try sys.Print("EnumRef {a} {b} {c}\n", (a: EnumRef(&Shape.Empty), b: EnumRef(&Shape.Circle(r: 3)), c: EnumRef(&Shape.Rect(w: 1, h: 7))))
    try sys.Print("Errors {a} {b} {c}\n", (a: Errors(Worse), b: Errors(Bad(need: 3)), c: Errors(Bad(need: 1))))
    try sys.Print("Call {a} {b} {c} {d} {e}\n", (a: Call(0), b: Call(-3), c: Call(-1), d: Call(5), e: Call(20)))
    try sys.Print("Optional {a} {b} {c}\n", (a: Optional(none), b: Optional(some(3)), c: Optional(some(1))))
    try sys.Print("Nested {a} {b} {c} {d}\n", (a: Nested(none), b: Nested(some(Shape.Empty)), c: Nested(some(Shape.Circle(r: 3))), d: Nested(some(Shape.Circle(r: 8)))))
    try sys.Print("Ints {a} {b} {c} {d} {e}\n", (a: Ints(3), b: Ints(-1), c: Ints(7), d: Ints(9), e: Ints(2)))
    try sys.Print("Bytes {a} {b} {c}\n", (a: Bytes(b'a'), b: Bytes(b'f'), c: Bytes(b'0')))
    try sys.Print("Chars {a} {b} {c}\n", (a: Chars('a'), b: Chars('f'), c: Chars('0')))
    try sys.Print("Bools {a} {b}\n", (a: Bools(true), b: Bools(false)))
    try sys.Print("Strings {a} {b} {c} {d}\n", (a: Strings("a"), b: Strings("bc"), c: Strings(""), d: Strings("b")))
    try sys.Print("Structs {a} {b} {c} {d}\n", (a: Structs(Pt(x: 0, y: 0)), b: Structs(Pt(x: 0, y: 4)), c: Structs(Pt(x: 1, y: 0)), d: Structs(Pt(x: 1, y: 1))))
    try sys.Print("Field {a} {b}\n", (a: Field(Pt(x: 1, y: 0)), b: Field(Pt(x: 0, y: 4))))
    try sys.Print("Generic {a} {b} {c}\n", (a: Generic(Tree[int].Leaf), b: Generic(Tree[int].Node(v: 3)), c: Generic(Tree[int].Node(v: 4))))
}
const Table: int = Sum()

linear struct Ticket {
    n: int
}

Ticket.Close(self): int {
    Ticket(n) := self
    return n
}

enum Desk {
    Busy(t: Ticket, who: int)
    Closed(t: Ticket)
    Free
}

// Step writes digit d to the trace and fails on 9.
Step(trace: mut int, d: int): bool {
    *trace = *trace * 10 + d
    return d != 9
}

Maybe(trace: mut int, d: int): ?int {
    return if Step(trace, d) { some(d) } else { none }
}

Order(a: int, b: int, c: int): int {
    var trace := 0
    if x := Maybe(mut trace, a), Step(mut trace, b) && Step(mut trace, x), y := Maybe(mut trace, c) {
        _ = Step(mut trace, y)
    } else {
        _ = Step(mut trace, 0)
    }
    return trace
}

// Boxed is unique: a test that names it takes it from the call's result, and one that only reads
// it leaves it where it is.
struct Boxed {
    text: Text
}

enum Parcel {
    Full(b: Boxed)
    Gone
}

Wrap(a: &Arena, n: int): OutOfMemory!Parcel {
    if n == 0 {
        return Parcel.Gone
    }
    var t := Text.New(a)
    try t.Push(if n < 5 { "small" } else { "larger" })
    return Parcel.Full(b: Boxed(text: t))
}

// Crate is unique as a whole: a test of one field of a call's result reads it there, or takes it
// and leaves the rest.
struct Crate {
    first: Parcel
    tag: Text
    size: Shape
}

Load(a: &Arena, n: int): OutOfMemory!Crate {
    return Crate(first: try Wrap(a, n), tag: Text.New(a), size: Shape.Circle(r: n))
}

Unload(a: &Arena, n: int): int {
    var sum := 0
    if Load(a, n).Must().size is .Circle(r), r > 2 {
        sum += r
    }
    if Load(a, n).Must().first is .Gone {
        sum += 100
    }
    if &Load(a, n).Must().first is .Full(b) {
        sum += b.text.Len() * 1000
    }
    return sum
}

Length(a: &Arena, n: int): int {
    if Wrap(a, n) is ok(.Gone) {
        return 0
    }
    if Wrap(a, n) is ok(.Full(b)), b.text.Len() == 5, n > 1 {
        return b.text.Len() * 10 + n
    }
    p := Wrap(a, n).Must()
    if p is .Gone || n == 1 {
        return 1
    }
    return if p is .Full(b) { b.text.Len() } else { 2 }
}

DeskOf(n: int): Desk {
    if n == 0 {
        return Desk.Free
    }
    if n < 9 {
        return Desk.Busy(t: Ticket(n), who: n + 1)
    }
    return Desk.Closed(t: Ticket(n))
}

Serve(d: Desk): int {
    free := d is .Free
    late := &d is .Busy(t: _, who: 5..)
    extra := (if free { 100 } else { 0 }) + (if late { 1000 } else { 0 })
    match d {
        .Busy(t, who) { return t.Close() * 10 + who + extra }
        .Closed(t) { return t.Close() + extra }
        .Free { return extra }
    }
}

Pick(a: ?int, s: Shape, n: int): int {
    return if x := a, s is .Rect(w, h), w * h > x, Get(n) is err(Bad(need: 1..9)) {
        w * h - x
    } else if s is .Circle(r), r > 2 {
        r
    } else if x := a, x is 5 | 6 {
        x * 100
    } else {
        -1
    }
}

Rect(n: int): Bad|Worse!Shape {
    if n == 0 { fail Bad(need: 7) }
    if n == 1 { fail Worse }
    return if n == 2 { Shape.Empty } else { Shape.Rect(w: n, h: 1) }
}

// A name bound on both sides of an E!T.
Both(n: int): int {
    match Rect(n) {
        err(Bad(need: k)) | ok(.Rect(w: k, h: _)) { return k }
        _ { return -1 }
    }
}

Same(s: &Shape): &Shape {
    return s
}

SameMut(s: mut Shape): mut Shape {
    return s
}

// A call that returns a reference, borrowed again by the subject.
Through(n: int): int {
    var s := Shape.Rect(w: n, h: 2)
    if mut SameMut(mut s) is .Rect(w, h: _) {
        *w += 10
    }
    big := &Same(&s) is .Rect(w: 13.., h: _)
    r := match &Same(&s) {
        .Rect(w, h: 2) { *w }
        _ { 0 }
    }
    return if big { r * 100 } else { r }
}

export Main(sys: &System): WriteError!void {
    try Rows(sys)
    try sys.Print("the evaluator agrees: {ok}\n", (ok: Sum() == Table))
    try sys.Print("order {a} {b} {c} {d} {e}\n", (a: Order(1, 2, 3), b: Order(9, 2, 3), c: Order(1, 9, 3), d: Order(1, 2, 9), e: Order(4, 5, 6)))
    try sys.Print("serve {a} {b} {c} {d}\n", (a: Serve(DeskOf(0)), b: Serve(DeskOf(3)), c: Serve(DeskOf(6)), d: Serve(DeskOf(12))))
    a := sys.arena
    try sys.Print("length {a} {b} {c} {d}\n", (a: Length(a, 0), b: Length(a, 1), c: Length(a, 4), d: Length(a, 7)))
    try sys.Print("unload {a} {b} {c}\n", (a: Unload(a, 0), b: Unload(a, 2), c: Unload(a, 7)))
    try sys.Print("pick {a} {b} {c}", (a: Pick(some(5), Shape.Rect(w: 2, h: 3), -4), b: Pick(some(5), Shape.Rect(w: 2, h: 3), -9), c: Pick(some(6), Shape.Rect(w: 2, h: 3), -4)))
    try sys.Print(" {a} {b} {c}\n", (a: Pick(none, Shape.Circle(r: 3), 1), b: Pick(some(5), Shape.Circle(r: 2), 1), c: Pick(none, Shape.Empty, 1)))
    try sys.Print("both {a} {b} {c} {d}", (a: Both(0), b: Both(1), c: Both(2), d: Both(3)))
    try sys.Print(" through {a} {b}\n", (a: Through(2), b: Through(3)))
}
