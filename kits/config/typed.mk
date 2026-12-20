// Why: file values carry TOML types, environment variables carry text,
// and a command line parser can supply values that are already typed.
//
// What: Setting.String, Int, Bool and Float for either a generated decoder
// or a hand-written one.
//
// How: only raw overrides undergo string conversion. An incompatible TOML
// type is an error even when its text could be parsed as the target type.

/// Copy the selected string into a, including when it comes from defaults.
/// An empty string remains present.
export Setting.String(&self, a: &Arena, fallback: ?str): Error!?str from a {
    selected := match self.input {
        .Absent { fallback }
        .Raw(text) { some(text) }
        .Parsed(value) {
            v := value.String() else fail self.Error(Problem.Type)
            some(v)
        }
        _ { fail self.Error(Problem.Type) }
    }
    if s := selected { return some(try a.Dup(s)) }
    return none
}

/// A TOML integer, a typed override, or a complete signed decimal string.
export Setting.Int(&self, fallback: ?int): Invalid!?int {
    return match self.input {
        .Absent { fallback }
        .Integer(n) { some(n) }
        .Raw(text) {
            n := text.ParseInt() else fail self.Error(Problem.Type)
            some(Cast[int](n))
        }
        .Parsed(value) {
            n := value.Integer() else fail self.Error(Problem.Type)
            some(Cast[int](n))
        }
        _ { fail self.Error(Problem.Type) }
    }
}

/// A TOML boolean, a typed override, or exactly true or false.
export Setting.Bool(&self, fallback: ?bool): Invalid!?bool {
    return match self.input {
        .Absent { fallback }
        .Boolean(flag) { some(flag) }
        .Raw(text) {
            if text == "true" { some(true) } else if text == "false" { some(false) } else {
                fail self.Error(Problem.Type)
            }
        }
        .Parsed(value) {
            flag := value.Boolean() else fail self.Error(Problem.Type)
            some(flag)
        }
        _ { fail self.Error(Problem.Type) }
    }
}

/// A TOML float, a typed override or a complete str.ParseFloat string.
/// This preserves infinities and NaNs. Integer fields never coerce to f64.
export Setting.Float(&self, fallback: ?f64): Invalid!?f64 {
    return match self.input {
        .Absent { fallback }
        .Float(x) { some(x) }
        .Raw(text) {
            x := text.ParseFloat() else fail self.Error(Problem.Type)
            some(x)
        }
        .Parsed(value) {
            x := value.Float() else fail self.Error(Problem.Type)
            some(x)
        }
        _ { fail self.Error(Problem.Type) }
    }
}
