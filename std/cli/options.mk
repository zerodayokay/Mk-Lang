// Why: option aliases, defaults and validation must agree with help.
// What: Options, its field rules and the errors of the emitted parser.
// How: check an imported rule table at generation time. Only field
// parsing, checked values and constant help text reach the executable.

/// One field's command-line policy for Options. Use ..zero for the
/// settings the field does not need. A rule on []str turns a positional
/// list into a repeatable option. []int is always repeatable.
export struct Option {
    /// The field name as written in the struct.
    export field: str
    /// An ASCII letter, or zero for no short spelling.
    export short: u8
    /// Inclusive lower and upper bounds for each integer.
    export min: ?int
    export max: ?int
    /// Text to parse if the option and environment entry are both absent.
    export fallback: ?str
    /// Name to look up in the bindings supplied to ParseEnv.
    export env: ?str
    /// At most one field in this group can occur on the command line.
    export group: ?str
    /// Accepted string values, or the names of the subcommands.
    export choices: ?[]str
    /// Take the first positional word as a command instead of an option.
    export command: bool
}

/// Why the arguments or an explicitly supplied binding could not be used.
export enum Reason {
    UnknownOption
    MissingOption
    MissingValue
    InvalidValue
    InvalidEnvironment
    Conflict
}

impl Format for Reason {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(match *self {
            .UnknownOption { "UnknownOption" }
            .MissingOption { "MissingOption" }
            .MissingValue { "MissingValue" }
            .InvalidValue { "InvalidValue" }
            .InvalidEnvironment { "InvalidEnvironment" }
            .Conflict { "Conflict" }
        })
    }
}

/// Zero-based positions. field is the declaration index, or -1 for an
/// unknown argument. option and arg index the option and offending value.
/// Missing options have neither (-1). For InvalidEnvironment, option is
/// -1 and arg indexes the binding. Conflict names the second option.
export error UsageError(reason: Reason, field: int, option: int, arg: int)

/// Emits Parse, ParseEnv, Usage and Completions for a struct. Supply an
/// imported const of type []cli.Option. Bool fields are switches. Int
/// and str fields are required unless given a fallback. ?int and ?str
/// are optional. []int and named []str options collect every occurrence.
/// An unlisted []str collects positional words. The command field, if
/// present, is str or ?str with choices. An unrecognized first positional
/// word is left for the positional list when the command is optional.
///
/// Parse takes an arena and the arguments without the executable name.
/// ParseEnv also takes a slice of (name: str, value: str) bindings. The
/// last binding for a name applies only if the option was omitted. No
/// ambient environment is read. Scalars and one contiguous positional run
/// borrow strings. Repeated string options and interrupted positional lists
/// copy strings into the arena. Failed parses retain arena allocations
/// until reset. Help skips missing required values as in Args.
///
/// Generation compares fields and rules at compile time. Runtime uses
/// one pass over arguments, plus choice checks and one scan of bindings
/// per absent environment option: O((arguments + bindings) * options).
/// Usage and Completions write constants.
export Options(g: mut Gen, t: Type, rules: []Option) {
    if t.Kind() != TypeKind.Struct {
        g.FailOn(t, "cli.Options needs a struct")
        return
    }
    fs := t.Fields()
    for i, r in rules {
        var found := false
        for f in fs {
            if f.Name() == r.field {
                found = true
            }
        }
        if !found {
            g.FailOn(t, g.Arena().Fmt("cli.Options has no field {name}", (name: r.field)).Must())
            return
        }
        for prev in rules[..i] {
            if prev.field == r.field || (prev.short != 0 && prev.short == r.short) {
                g.FailOn(t, "cli.Options repeats a field or short option")
                return
            }
        }
    }
    var words := false
    var command := false
    for f in fs {
        r := RuleFor(&f, rules)
        k := OptionKind(&f, &r)
        if !f.Exported() || k == Kind.Refused {
            g.FailAt(
                f,
                "cli.Options needs exported bool, int, str, ?int, ?str, []int or []str fields",
            )
            return
        }
        if k == Kind.Positionals && words || r.command && command {
            g.FailAt(f, "cli.Options allows one positional list and one command field")
            return
        }
        words = words || k == Kind.Positionals
        command = command || r.command
        if why := RuleProblem(k, &r) {
            g.FailAt(f, why)
            return
        }
    }
    EmitOptions(g, t, fs, rules)
}

// A zero-length field distinguishes an unlisted []str from a repeated
// option. Field identifiers cannot be empty.
RuleFor(f: &Field, rules: []Option): Option from rules {
    for r in rules {
        if f.Name() == r.field {
            return r
        }
    }
    return Option(field: "", ..zero)
}

OptionKind(f: &Field, r: &Option): Kind {
    ty := f.Type()
    if ty.Kind() == TypeKind.Slice && ty.Elem().Text() == "int" {
        return Kind.ManyInt
    }
    k := KindOf(ty)
    if k == Kind.Positionals && r.field != "" {
        return Kind.ManyStr
    }
    return k
}

Letter(c: u8): bool {
    return (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z')
}

CommandName(s: str): bool {
    if s.Len() == 0 || !Letter(s.Byte(0)) {
        return false
    }
    for b in s.AsBytes() {
        if !Letter(b) && (b < b'0' || b > b'9') && b != b'-' && b != b'_' {
            return false
        }
    }
    return true
}

InRange(v: i64, r: &Option): bool {
    if n := r.min {
        if v < i64(n) {
            return false
        }
    }
    if n := r.max {
        if v > i64(n) {
            return false
        }
    }
    return true
}

RuleProblem(k: Kind, r: &Option): ?str {
    num := k == Kind.IntOpt || k == Kind.MaybeInt || k == Kind.ManyInt
    text := k == Kind.StrOpt || k == Kind.MaybeStr || k == Kind.ManyStr
    if r.short != 0 && !Letter(r.short) {
        return some("a short option must be an ASCII letter")
    }
    if (k == Kind.ManyStr || k == Kind.ManyInt) && (!r.fallback.IsNone() || !r.env.IsNone()) {
        return some("a repeated option takes its values only from the arguments")
    }
    if r.command && (r.short != 0 || !r.env.IsNone() || !r.fallback.IsNone() ||
        !r.group.IsNone() || r.choices.IsNone() || (k != Kind.StrOpt && k != Kind.MaybeStr)) {
        return some("a command needs str or ?str and a list of choices only")
    }
    if (r.env else { "_" }) == "" || (r.group else { "_" }) == "" {
        return some("an environment name or group cannot be empty")
    }
    if !num && (!r.min.IsNone() || !r.max.IsNone()) {
        return some("only integer options can have a minimum or maximum")
    }
    if lo := r.min {
        if !InRange(i64(lo), r) {
            return some("minimum exceeds maximum")
        }
    }
    if choices := r.choices {
        if !text || choices.Len() == 0 {
            return some("choices need a string field and a nonempty list")
        }
        for i, s in choices {
            if choices[..i].Has(&s) || (r.command && !CommandName(s)) {
                return some("repeated choice or invalid command name")
            }
        }
    }
    if v := r.fallback {
        if num {
            n := v.ParseInt() else return some("invalid integer default")
            if !InRange(n, r) {
                return some("default outside the permitted range")
            }
        }
        if k == Kind.Flag && v != "true" && v != "false" {
            return some("a switch default must be true or false")
        }
        if choices := r.choices {
            if !choices.Has(&v) {
                return some("default is not one of the choices")
            }
        }
    }
    return none
}
