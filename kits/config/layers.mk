// Why: a command, its environment and a file can supply the same setting.
// Absent, empty, false and zero mean different things in a configuration.
//
// What: Bind, Layers, Origin, Invalid and the source of each resolved value.
//
// How: two explicit override lists sit above an optional TOML table. Reject
// repeated bindings within one source. Only convert the winning value.

import toml

/// Priority increases from the supplied defaults to the command line.
export enum Source {
    Defaults
    File
    Environment
    CommandLine
}

/// Unknown fields fail by default. Ignore accepts additional fields.
export enum Unknown {
    Reject
    Ignore
}

/// File positions are one-based. Index is a zero-based binding index or
/// table member number. Unavailable positions are zero and indices -1.
export struct Origin {
    export source: Source
    export line: int
    export column: int
    export index: int
}

/// The first invalid entry or constraint.
export enum Problem {
    UnknownKey
    Duplicate
    ExpectedTable
    Type
    Range
    Choice
    Empty
    Required
}

/// Field is the zero-based declaration index, or -1 for an unknown field.
/// Index and positions follow Origin. The error contains no setting text.
export error Invalid(
    problem: Problem,
    source: Source,
    field: int,
    index: int,
    line: int,
    column: int,
)

/// Configuration errors after file parsing.
export type Error = Invalid | OutOfMemory

enum Input {
    Absent
    Raw(text: str)
    Integer(n: int)
    Boolean(flag: bool)
    Float(x: f64)
    Parsed(value: toml.Value)
}

/// A named override. All constructors preserve absence and borrow strings.
export struct Bind {
    export name: str
    value: Input
}

/// Supply text from an environment variable or an option. An empty string
/// is present. Numeric and boolean settings convert the entire string.
export Bind.Text(name: str, value: ?str): Bind from name, value {
    return Bind(name, value: if text := value { Input.Raw(text) } else { Input.Absent })
}

/// Supply an integer already parsed by the command line interface.
export Bind.Int(name: str, value: ?int): Bind from name {
    return Bind(name, value: if n := value { Input.Integer(n) } else { Input.Absent })
}

/// Supply a boolean. Use none for a switch the user did not set.
export Bind.Bool(name: str, value: ?bool): Bind from name {
    return Bind(name, value: if flag := value { Input.Boolean(flag) } else { Input.Absent })
}

/// Supply a floating-point value.
export Bind.Float(name: str, value: ?f64): Bind from name {
    return Bind(name, value: if x := value { Input.Float(x) } else { Input.Absent })
}

Bind.Present(&self): bool {
    return match self.value {
        .Absent { false }
        _ { true }
    }
}

/// No implicit file, environment or argument access. The optional file can
/// be a nested table. Fields bind to its immediate members, case sensitively.
export struct Layers {
    export file: ?toml.Value
    export environment: []Bind
    export arguments: []Bind
    export unknown: Unknown
}

const NoBindings: [0]Bind = []

/// No overrides and strict handling of unknown keys.
export Layers.Empty(): Layers {
    return Layers(
        file: none,
        environment: &NoBindings,
        arguments: &NoBindings,
        unknown: Unknown.Reject,
    )
}

/// The selected input with its source, used by generated and manual decoders.
export plain view struct Setting {
    export origin: Origin
    field: int
    input: Input
}

/// Construct a diagnostic at this setting, including for application rules.
export Setting.Error(&self, problem: Problem): Invalid {
    return Invalid(problem, source: self.origin.source, field: self.field,
        index: self.origin.index, line: self.origin.line, column: self.origin.column)
}

IndexOf(names: []str, key: str): int {
    for i in 0..names.Len() {
        if names[i] == key { return i }
    }
    return -1
}

CheckBindings(names: []str, items: []Bind, source: Source, strict: bool): Invalid!void {
    for i in 0..items.Len() {
        item := items[i]
        if !item.Present() { continue }
        field := IndexOf(names, item.name)
        if strict && field < 0 {
            fail Invalid(problem: Problem.UnknownKey, source, field, index: i, ..zero)
        }
        for j in 0..i {
            if items[j].name == item.name && items[j].Present() {
                fail Invalid(problem: Problem.Duplicate, source, field, index: i, ..zero)
            }
        }
    }
}

/// Check the table and overrides before reading fields. Overrides are small
/// application-provided lists. Validation compares O(bindings squared) keys.
export Layers.Check(&self, names: []str): Invalid!void {
    strict := self.unknown == Unknown.Reject
    if file := self.file {
        if file.Kind() != toml.Kind.Table {
            p := file.Position()
            fail Invalid(problem: Problem.ExpectedTable, source: Source.File, field: -1,
                index: -1, line: p.line, column: p.column)
        }
        if strict {
            var i := 0
            for member in file.Children() {
                if IndexOf(names, member.Name()) < 0 {
                    p := member.KeyPosition()
                    fail Invalid(problem: Problem.UnknownKey, source: Source.File, field: -1,
                        index: i, line: p.line, column: p.column)
                }
                i += 1
            }
        }
    }
    try CheckBindings(names, self.environment, Source.Environment, strict)
    try CheckBindings(names, self.arguments, Source.CommandLine, strict)
}

Override(items: []Bind, source: Source, key: str, field: int): ?Setting from items {
    for i in 0..items.Len() {
        if items[i].name == key && items[i].Present() {
            return some(Setting(
                origin: Origin(source, index: i, ..zero),
                field,
                input: items[i].value,
            ))
        }
    }
    return none
}

/// Find the highest priority value after Check. Field is used only in errors.
export Layers.Pick(&self, key: str, field: int): Setting from self {
    if x := Override(self.arguments, Source.CommandLine, key, field) { return x }
    if x := Override(self.environment, Source.Environment, key, field) { return x }
    if file := self.file {
        var i := 0
        for member in file.Children() {
            if member.Name() == key {
                p := member.Position()
                return Setting(origin: Origin(
                    source: Source.File,
                    index: i,
                    line: p.line,
                    column: p.column,
                ),
                    field, input: Input.Parsed(value: member))
            }
            i += 1
        }
    }
    return Setting(
        origin: Origin(source: Source.Defaults, index: -1, ..zero),
        field,
        input: Input.Absent,
    )
}

/// Return provenance without copying the value or allocating.
export Layers.Origin(&self, key: str): Origin {
    return self.Pick(key, -1).origin
}
