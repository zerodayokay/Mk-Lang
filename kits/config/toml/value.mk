// Why: a setting can be absent, have the wrong type or be in the wrong
// table. Diagnostics should name the exact source position in each case.
//
// What: the immutable TOML value tree, source positions and parser limits.
//
// How: one indexed node slice owns the ordering. Each value is a small
// view with an index. Sibling links preserve insertion order through
// later table declarations. No pointers into a growing list escape.

/// Limits count input bytes, non-root nodes and levels below the root.
/// A dotted key creates one level per component. The maximum depth is 64.
export struct Limits {
    export bytes: int
    export nodes: int
    export depth: int
}

/// A 1 MiB file, at most 16,384 values and 32 levels of nesting.
export Limits.Default(): Limits {
    return Limits(bytes: 1 << 20, nodes: 16_384, depth: 32)
}

/// One-based line and byte column, plus zero-based UTF-8 byte offset.
export struct Position {
    export line: int
    export column: int
    export offset: int
}

/// All four date and time kinds preserve the input spelling and precision.
export enum Kind {
    Table
    Array
    String
    Integer
    Float
    Boolean
    LocalDate
    LocalTime
    LocalDateTime
    OffsetDateTime
}

/// The first input error. A duplicate points at the repeated component.
export enum Problem {
    Syntax
    BadKey
    BadString
    BadNumber
    BadTime
    Duplicate
    Conflict
    TooLarge
    TooDeep
    TooMany
    BadLimits
}

/// The parser stopped at the given one-based line and byte column.
export error Invalid(problem: Problem, line: int, column: int, offset: int)

/// Parsing never reads a file or an environment variable.
export type Error = Invalid | OutOfMemory

Reject(problem: Problem, pos: Position): Invalid {
    return Invalid(problem, line: pos.line, column: pos.column, offset: pos.offset)
}

// Table origins matter when deciding whether it can be named again.
enum Form {
    Plain
    Implicit
    Dotted
    Header
    Series
    Inline
}

plain view struct Node {
    key: str
    key_pos: Position
    pos: Position
    kind: Kind
    form: Form
    depth: int
    first: int
    last: int
    next: int
    count: int
    text: str
    integer: i64
    real: f64
    flag: bool
}

/// An immutable node in its document. All decoded strings belong to the
/// result arena. Copying the view does not copy any of the data.
export plain view struct Value {
    nodes: []Node
    id: int
}

/// The TOML type of this value.
export noalloc Value.Kind(&self): Kind {
    return self.nodes[self.id].kind
}

/// The decoded member name. An array element or the root has an empty name.
export noalloc Value.Name(self): str from self {
    return self.nodes[self.id].key
}

/// Start of the key component, including the opening quote if present.
export noalloc Value.KeyPosition(&self): Position {
    return self.nodes[self.id].key_pos
}

/// Start of the value, or the declaring component for a table header.
export noalloc Value.Position(&self): Position {
    return self.nodes[self.id].pos
}

/// Immediate child count, zero on a scalar.
export noalloc Value.Len(&self): int {
    return self.nodes[self.id].count
}

/// Looks up a single decoded table key in insertion order. O(children).
/// A dot in the argument is literal. Chain calls to descend through tables.
export noalloc Value.Get(self, name: str): ?Value from self {
    if self.Kind() != Kind.Table {
        return none
    }
    var i := self.nodes[self.id].first
    for i != 0 {
        if self.nodes[i].key == name {
            return some(Value(nodes: self.nodes, id: i))
        }
        i = self.nodes[i].next
    }
    return none
}

/// An insertion-order traversal of immediate child values.
export view struct Children {
    nodes: []Node
    at: int
}

/// Iterate over a table or array, or over no children for a scalar.
export noalloc Value.Children(self): Children from self {
    return Children(nodes: self.nodes, at: self.nodes[self.id].first)
}

/// Yields one child. The value borrows the document, independent of the cursor.
export noalloc Children.Next(mut self): ?Value from self.nodes {
    i := self.at
    if i == 0 { return none }
    self.at = self.nodes[i].next
    return some(Value(nodes: self.nodes, id: i))
}

/// A decoded string, only for a string node.
export noalloc Value.String(self): ?str from self {
    if self.Kind() != Kind.String { return none }
    return some(self.nodes[self.id].text)
}

/// A signed 64-bit integer, only for an integer node.
export noalloc Value.Integer(&self): ?i64 {
    if self.Kind() != Kind.Integer { return none }
    return some(self.nodes[self.id].integer)
}

/// A double, including explicit infinities and NaNs, only for a float node.
export noalloc Value.Float(&self): ?f64 {
    if self.Kind() != Kind.Float { return none }
    return some(self.nodes[self.id].real)
}

/// The boolean value, including an explicit false.
export noalloc Value.Boolean(&self): ?bool {
    if self.Kind() != Kind.Boolean { return none }
    return some(self.nodes[self.id].flag)
}

/// Validated date or time text without a time zone conversion.
export noalloc Value.DateTime(self): ?str from self {
    return match self.Kind() {
        .LocalDate | .LocalTime | .LocalDateTime | .OffsetDateTime { some(self.nodes[self.id].text) }
        _ { none }
    }
}

/// Validate limits before opening an input. Zero permits only an empty
/// input, no children, or no nesting respectively.
export Limits.Validate(&self): Invalid!void {
    if self.bytes < 0 || self.nodes < 0 || self.depth < 0 || self.depth > 64 {
        fail Invalid(problem: Problem.BadLimits, line: 1, column: 1, offset: 0)
    }
}
