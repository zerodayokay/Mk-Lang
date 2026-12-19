// Why: reporting a bad configuration should not echo its contents.
// What: Problem.Message turns the reason into short diagnostic text.
// How: match every reason. The caller supplies the path and position.

/// A short diagnostic for the parser's first failure.
export Problem.Message(self): str {
    return match self {
        .Syntax { "invalid TOML syntax" }
        .BadKey { "expected a key" }
        .BadString { "invalid string or escape" }
        .BadNumber { "invalid number or scalar" }
        .BadTime { "invalid date or time" }
        .Duplicate { "duplicate key or table" }
        .Conflict { "conflicting table or value" }
        .TooLarge { "file exceeds byte limit" }
        .TooDeep { "nesting limit exceeded" }
        .TooMany { "node limit exceeded" }
        .BadLimits { "invalid parser limits" }
    }
}

impl Format for Problem {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Message())
    }
}
