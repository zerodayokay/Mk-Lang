// Why: fm runs as a terminal UI, one command or a batch of command lines.
// What: ParseArgs, Args and SplitLine.
// How: cli.Options parses flags around the first command word. A first
// path that names no command opens the interactive file manager.

import std.cli
import src.flags

/// An option fm does not know, or a value that does not read as its type.
export error BadArg(index: int)
/// An option that takes a value came last.
export error MissingValue(index: int)

type ArgError = BadArg | MissingValue | OutOfMemory

struct Args {
    export command: ?str
    export words: []str
    /// Print command help.
    export help: bool
    /// List options and value limits.
    export options: bool
    /// List shell completion words.
    export completions: bool
    /// Include modification times in ls.
    export times: bool
    /// Skip confirmation for cp and rm.
    export yes: bool
    /// Read byte escapes in the last path element for touch.
    export bytes: bool
    /// Maximum depth for ls.
    export depth: ?int
    /// Skip directories with this name.
    export skip: ?str
    /// Wrap text at this many columns.
    export width: int
    /// Memory budget in bytes.
    export mem: ?int
    /// Time limit for du in milliseconds.
    export timeout: ?int
    /// Input seed for selftest.
    export seed: int
    /// Display times in local, utc or a fixed offset.
    export zone: str
    /// Record terminal events here.
    export transcript: ?str
    /// Resolve relative command paths from this directory.
    export root: ?str
}

gen cli.Options(Args, flags.Rules)

Args.Command(&self): str from self {
    return self.command else { "" }
}

// Keep command diagnostics indexed by the option, including when its
// invalid value was supplied as the next argument.
ParseArgs(a: &Arena, argv: []str): ArgError!Args from a, argv {
    return Args.Parse(a, argv) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            cli.UsageError(reason, option, ..) {
                if reason == cli.Reason.MissingValue {
                    fail MissingValue(index: option)
                }
                fail BadArg(index: option)
            }
        }
    }
}

/// Splits one line of a batch script into words: runs of characters
/// between spaces or tabs, or a double-quoted run that may hold them
/// (`""` inside quotes is one quote). O(n); allocates the words in `a`.
SplitLine(a: &Arena, line: str into a): OutOfMemory!List[str] from a, line {
    var out := List[str].New(a)
    var i := 0
    for i < line.Len() {
        b := line.Byte(i)
        if b == b' ' || b == b'\t' {
            i += 1
            continue
        }
        if b != b'"' {
            start := i
            for i < line.Len() && line.Byte(i) != b' ' && line.Byte(i) != b'\t' {
                i += 1
            }
            try out.Push(line[start..i])
            continue
        }
        var t := Text.New(a)
        i += 1
        var start := i
        for i < line.Len() {
            if line.Byte(i) != b'"' {
                i += 1
                continue
            }
            try t.Push(line[start..i])
            if i + 1 < line.Len() && line.Byte(i + 1) == b'"' {
                try t.Push("\"")
                i += 2
                start = i
                continue
            }
            break
        }
        if i >= line.Len() {
            try t.Push(line[start..])
        }
        i += 1
        try out.Push(t.Done())
    }
    return out
}
