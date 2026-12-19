// Why: operators need to see why a configuration changed without logging
// values that might be private.
//
// What: source and problem names and a declaration-order provenance report.
//
// How: look up the position of each declared key. The writer receives only
// the field name, source and file position, never an override value.

/// Short diagnostic name, stable across locales.
export Source.Name(self): str {
    return match self {
        .Defaults { "default" }
        .File { "file" }
        .Environment { "environment" }
        .CommandLine { "command line" }
    }
}

/// Explain an error without formatting its input.
export Problem.Message(self): str {
    return match self {
        .UnknownKey { "unknown key" }
        .Duplicate { "duplicate setting" }
        .ExpectedTable { "expected a table" }
        .Type { "wrong value type" }
        .Range { "value outside the allowed range" }
        .Choice { "unknown choice" }
        .Empty { "empty value" }
        .Required { "missing required setting" }
    }
}

/// Write one line per field after successful resolution. Pass the generated
/// T.SettingName as name_of. Time is linear in fields times settings.
export Layers.WriteSources(
    &self,
    out: mut Writer,
    const name_of: fn(int): ?str,
): WriteError!void {
    var i := 0
    for name := name_of(i) {
        p := self.Origin(name)
        try Print(out, "{name} = {source}", (name, source: p.source.Name()))
        if p.source == Source.File {
            try Print(out, ":{p.line}:{p.column}", (p))
        }
        try out.Str("\n")
        i += 1
    }
}

impl Format for Problem {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Message())
    }
}

impl Format for Source {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Name())
    }
}
