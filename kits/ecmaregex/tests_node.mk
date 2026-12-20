// Why: the engine must match what V8 matches over UTF-16 code units: lone
// surrogates, astral pairs, case folding under i, u and v, sticky and global
// start indices, lookbehind, named groups and backreferences.
// What: NodeCase, NodeOracleJs (the Node script that produced the golden
// results and that the fuzz target runs), NodeResult, NodeRun, the test
// block that checks NodeCases (tests_node_golden.mk) without Node, and
// NodeFuzz, a fuzz target that runs Node as an external oracle through
// sys.io when node is on PATH.
// How: a case is a pattern and a subject in hexadecimal UTF-16 units, flags,
// a start index and a mode (one exec, or every match as ExecAllWtf8 gives
// them). A result is "syntax" for a pattern the engine refuses, "null" for
// no match, else each match as start:end, then |start:end or |- per capture,
// then |name=start:end or |name=- per group name, matches joined by ";".
// Node runs exec with lastIndex at the start index, adding g when neither g
// nor y is set (without them Node ignores lastIndex; the engine always
// searches from the start index), and matchAll for every match.

import std.fs
import std.proc
import std.testing
import std.text.wtf8

// NodeCase is one golden case: pat and subject are hexadecimal UTF-16 units,
// names the group names Node reported (comma-separated), want Node's result.
struct NodeCase {
    pat: str
    flags: str
    subject: str
    last: int
    all: bool
    names: str
    want: str
}

// NodeOracleJs reads a JSON array of cases ({p, s: arrays of units, f, last,
// all}) on stdin and prints one line per case: the group names, a slash and
// the result, in NodeResult's format; "timeout" when a match runs over two
// seconds. TestEcmaregexNode_GoldenUpToDate reads it from this file.
const NodeOracleJs = """
    const vm = require('vm');
    const cases = JSON.parse(require('fs').readFileSync(0, 'utf8'));
    const span = (g) => (g ? g[0] + ':' + g[1] : '-');
    const fmt = (m, names) => {
      const parts = [span(m.indices[0])];
      for (let i = 1; i < m.indices.length; i++) parts.push(span(m.indices[i]));
      for (const k of names) parts.push(k + '=' + span(m.indices.groups[k]));
      return parts.join('|');
    };
    const lines = [];
    for (const c of cases) {
      const p = String.fromCharCode(...c.p);
      const s = String.fromCharCode(...c.s);
      let re;
      try {
        const extra = !c.all && !c.f.includes('g') && !c.f.includes('y') ? 'g' : '';
        re = new RegExp(p, c.f + extra + 'd');
      } catch (e) {
        lines.push('/syntax');
        continue;
      }
      const ctx = { re: re, s: s, last: c.last, all: c.all, out: null };
      try {
        vm.runInNewContext('re.lastIndex = last; out = all ? [...s.matchAll(re)] : [re.exec(s)];', ctx, { timeout: 2000 });
      } catch (e) {
        if (e.code !== 'ERR_SCRIPT_EXECUTION_TIMEOUT') throw e;
        lines.push('/timeout');
        continue;
      }
      const ms = ctx.out.filter((m) => m !== null);
      const names = ms.length > 0 && ms[0].indices.groups ? Object.keys(ms[0].indices.groups) : [];
      const want = ms.length === 0 ? (c.all ? '' : 'null') : ms.map((m) => fmt(m, names)).join(';');
      lines.push(names.join(',') + '/' + want);
    }
    process.stdout.write(lines.join(String.fromCharCode(10)) + String.fromCharCode(10));
    """

// NodeSpan appends "start:end", or "-" for a group that did not take part.
NodeSpan(t: mut Text, a: &Arena, s: ?Span): OutOfMemory!void {
    if g := s {
        try t.Push(try a.Fmt("{start}:{end}", (start: g.start, end: g.end)))
    } else {
        try t.Push("-")
    }
}

// NodeMatch appends m in NodeResult's format.
NodeMatch(t: mut Text, a: &Arena, m: &Match, groups: int, names: str): OutOfMemory!void {
    try NodeSpan(t, a, m.Group(0))
    for i in 1..groups + 1 {
        try t.Push("|")
        try NodeSpan(t, a, m.Group(i))
    }
    if names.Len() > 0 {
        for name in names.Split(",") {
            try t.Push("|")
            try t.Push(name)
            try t.Push("=")
            try NodeSpan(t, a, m.Named(name))
        }
    }
}

// NodeResult runs pat over subject as a case describes, in the format the
// header gives; "budget" when the engine stops on its step budget.
NodeResult(
    a: &Arena,
    pat: []u16,
    flags: str,
    subject: []u16,
    last: int,
    all: bool,
    names: str,
): OutOfMemory!str from a {
    re := CompileUnits(a, pat, flags) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { return "syntax" }
        }
    }
    var t := Text.New(a)
    if all {
        w := try wtf8.FromUtf16(a, subject)
        ms := re.ExecAllWtf8(a, w, DefaultStepBudget) else e {
            match e {
                OutOfMemory { fail OutOfMemory }
                _ { return "budget" }
            }
        }
        for i in 0..ms.Len() {
            if i > 0 {
                try t.Push(";")
            }
            try NodeMatch(mut t, a, &ms[i], re.CaptureCount(), names)
        }
        return t.Done()
    }
    r := re.ExecUtf16(a, subject, last) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { return "budget" }
        }
    }
    m := r else return "null"
    try NodeMatch(mut t, a, &m, re.CaptureCount(), names)
    return t.Done()
}

// NodeRun is NodeResult for a golden case.
NodeRun(a: &Arena, c: &NodeCase): OutOfMemory!str from a {
    pat := try HexUnits(a, c.pat)
    subject := try HexUnits(a, c.subject)
    return try NodeResult(a, pat, c.flags, subject, c.last, c.all, c.names)
}

test "every golden case gives the result Node gave" (sys: &System) {
    var out := sys.Stdout()
    var bad := 0
    var a := try Arena.New(sys.heap)
    defer a.Free()
    for i in 0..NodeCases.Len() {
        c := NodeCases[i]
        got := try NodeRun(&a, &c)
        if got != c.want {
            bad += 1
            try Print(
                mut out,
                "case {i}: /{p}/{f} on [{s}] from {l} all={all}: got {got}, Node {want}\n",
                (i, p: c.pat, f: c.flags, s: c.subject, l: c.last, all: c.all, got, want: c.want),
            )
        }
        a.Reset()
    }
    try out.Flush()
    Assert(bad == 0)
}

test "every entry point starts a u or v search from inside a pair at the pair" (sys: &System) {
    a := sys.arena
    s := "\u{1F600}x"
    w := wtf8.Wtf8.FromStr(s)
    units := wtf8.ToUtf16(a, w).Must()
    for f in ["u", "v", "yu", "gv", "iu"] {
        dot := Compile(a, ".", f).Must()
        m1 := dot.ExecUtf16(a, units, 1).Must().Must()
        Assert(m1.start == 0 && m1.end == 2)
        m2 := dot.ExecUtf16WithBudget(a, units, 1, DefaultStepBudget).Must().Must()
        Assert(m2.start == 0 && m2.end == 2)
        m3 := dot.Exec(a, s, 1).Must().Must()
        Assert(m3.start == 0 && m3.end == 2 && m3.byte_start == 0 && m3.byte_end == 4)
        m4 := dot.ExecWtf8WithBudget(a, w, 1, DefaultStepBudget).Must().Must()
        Assert(m4.start == 0 && m4.end == 2)
        m5 := dot.ExecWithBudget(a, s, 1, DefaultStepBudget).Must().Must()
        Assert(m5.start == 0 && m5.end == 2)
        lone := Compile(a, "\\uDE00", f).Must()
        Assert(!lone.TestUtf16(a, units, 1).Must())
        Assert(!lone.TestWtf8(a, w, 1).Must())
        start := Compile(a, "^.", f).Must()
        Assert(start.TestUtf16(a, units, 1).Must())
    }
    // Without u or v a pair is two units: the search starts at the second.
    for f in ["", "y", "g", "i"] {
        lone := Compile(a, "\\uDE00", f).Must()
        m := lone.ExecUtf16(a, units, 1).Must().Must()
        Assert(m.start == 1 && m.end == 2)
        start := Compile(a, "^.", f).Must()
        Assert(!start.TestUtf16(a, units, 1).Must())
    }
    // A trail surrogate after no lead stays where it is.
    lone_units := HexUnits(a, "0061 DE00 0062").Must()
    m := Compile(a, ".", "u").Must().ExecUtf16(a, lone_units, 1).Must().Must()
    Assert(m.start == 1 && m.end == 2)
}

// NodeFlagSets, NodePatTokens and NodeSubjectTokens are what NodeFuzz builds
// a case from: a pattern from regex tokens (lone surrogates and astral
// scalars among them), a subject from UTF-16 unit groups.
const NodeFlagSets = [
    "",
    "g",
    "i",
    "u",
    "v",
    "y",
    "gi",
    "iu",
    "iv",
    "gu",
    "gv",
    "yu",
    "iy",
    "m",
    "s",
    "su",
    "msu",
    "giu",
]
const NodePatTokens = [
    "a",
    "A",
    "b",
    "k",
    "s",
    "\u{DF}",
    "\\u212A",
    ".",
    "\\w",
    "\\W",
    "\\b",
    "\\B",
    "\\d",
    "\\s",
    "^",
    "$",
    "\\uD83D",
    "\\uDE00",
    "\u{1F600}",
    "[a-z]",
    "[^a]",
    "[\\uD800-\\uDFFF]",
    "\\u{1F600}",
    "\\p{L}",
    "(?<=a)",
    "(?<!a)",
    "(?=a)",
    "(?!a)",
    "\\1",
    "\\2",
    "\\k<n>",
    "(",
    "(?:",
    "(?<n>",
    "(?<m>",
    "(?<=",
    "(?<!",
    "(?=",
    "(?!",
    ")",
    "*",
    "+",
    "?",
    "*?",
    "+?",
    "{2}",
    "{1,2}",
    "|",
]
const NodeSubjectTokens = [
    "0061",
    "0041",
    "0062",
    "006B",
    "004B",
    "212A",
    "0073",
    "017F",
    "00DF",
    "1E9E",
    "03C3",
    "03C2",
    "03A3",
    "D83D DE00",
    "D83D",
    "DE00",
    "000A",
    "2028",
    "0031",
    "0020",
    "0130",
    "0069",
    "0131",
    "002C",
]

// NodeJsonUnits appends units as a JSON array of numbers.
NodeJsonUnits(t: mut Text, a: &Arena, units: []u16): OutOfMemory!void {
    try t.Push("[")
    for i in 0..units.Len() {
        if i > 0 {
            try t.Push(",")
        }
        try t.Push(try a.Fmt("{u}", (u: units[i])))
    }
    try t.Push("]")
}

// NodeTrial runs one comparison. data[0] picks the flags, data[1] the mode
// (bit 0: every match) and the start index (the rest, mod 8); the bytes up
// to the first 0xFF pick pattern tokens (parentheses balanced), the bytes
// after it subject tokens. The engine's result must equal Node's; a case
// the engine stops on its step budget, or Node on its timeout, is skipped,
// and so is every case when node is not on PATH.
NodeTrial(sys: &System, data: []u8, executable: str): str {
    a := sys.arena
    if data.Len() < 2 {
        return "short"
    }
    all := (data[1] & 1) != 0
    var flags := NodeFlagSets[int(data[0]) % NodeFlagSets.Len()]
    if all && !flags.Has("g") {
        flags = a.Fmt("g{f}", (f: flags)) else { Panic("out of memory") }
    }
    last := if all { 0 } else { int(data[1] >> 1) % 8 }
    var pt := Text.New(a)
    var st := Text.New(a)
    var depth := 0
    var npat := 0
    var nsub := 0
    var in_subject := false
    for i in 2..data.Len() {
        d := data[i]
        if d == 0xFF {
            in_subject = true
            continue
        }
        if in_subject {
            if nsub < 16 {
                if nsub > 0 {
                    st.Push(" ") else { Panic("out of memory") }
                }
                st.Push(NodeSubjectTokens[int(d) % NodeSubjectTokens.Len()]) else { Panic("out of memory") }
                nsub += 1
            }
            continue
        }
        if npat >= 24 {
            continue
        }
        tok := NodePatTokens[int(d) % NodePatTokens.Len()]
        if tok == ")" {
            if depth == 0 {
                continue
            }
            depth -= 1
        } else if tok.StartsWith("(") && !tok.EndsWith(")") {
            depth += 1
        }
        pt.Push(tok) else { Panic("out of memory") }
        npat += 1
    }
    for _ in 0..depth {
        pt.Push(")") else { Panic("out of memory") }
    }
    ptext := pt.Done()
    stext := st.Done()
    pat := wtf8.ToUtf16(a, wtf8.Wtf8.FromStr(ptext)) else { Panic("out of memory") }
    subject := HexUnits(a, stext) else { Panic("out of memory") }

    var js := Text.New(a)
    js.Push("[{\"p\":") else { Panic("out of memory") }
    NodeJsonUnits(mut js, a, pat) else { Panic("out of memory") }
    js.Push(",\"s\":") else { Panic("out of memory") }
    NodeJsonUnits(mut js, a, subject) else { Panic("out of memory") }
    tail := a.Fmt(
        ",\"f\":\"{f}\",\"last\":{l},\"all\":{all}",
        (f: flags, l: last, all),
    ) else { Panic("out of memory") }
    js.Push(tail) else { Panic("out of memory") }
    js.Push("}]") else { Panic("out of memory") }
    args := [executable, "-e", NodeOracleJs]
    r := proc.Run(a, sys.io, &args, js.Done().AsBytes(), 1 << 16) else e {
        match e {
            proc.NotFound { return "missing" }
            proc.Unsupported { return "unsupported" }
            OutOfMemory { Panic("out of memory") }
            _ { return "process" }
        }
    }
    if r.code != 0 {
        return "exit"
    }
    line := str.From(r.stdout) else { Panic("node wrote no UTF-8") }
    body := line.Trim()
    slash := body.Find("/") else { Panic("node wrote no result") }
    names := body[0..slash]
    want := body[slash + 1..]
    if want == "timeout" {
        return "timeout"
    }
    got := NodeResult(a, pat, flags, subject, last, all, names) else { Panic("out of memory") }
    if got == "budget" {
        return "budget"
    }
    if got != want {
        sys.Print(
            "pattern {p}\nflags {f} start {l} all {all}\nsubject [{s}]\nengine {got}\nnode {want}\n",
            (p: ptext, f: flags, l: last, all, s: stext, got, want),
        ) else {}
    }
    Assert(got == want)
    return if got == "syntax" { "syntax" } else { "compared" }
}

// Log completed callbacks as they return. The driver can end a mutation
// loop before FuzzSys returns, including in the middle of a Node call.
// A partial last line is not a completed record.
NodeFuzz(sys: &System, data: []u8) {
    outcome := NodeTrial(sys, data, "node")
    if mode := sys.Env("MK_TESTING_FUZZ") {
        if mode == "run" {
            sys.Print("node {outcome}\n", (outcome)).Must()
        }
    }
    path := sys.Env("MK_ECMAREGEX_REPORT") else return
    if path.Len() == 0 {
        return
    }
    line := sys.arena.Fmt("{outcome}\n", (outcome)).Must()
    var f := fs.OpenWith(sys.io, path, fs.Append).Must()
    f.WriteAll(sys.io, line.AsBytes()).Must()
    f.Close(sys.io).Must()
}

test "fuzz_ecmaregex_node" (sys: &System) {
    testing.FuzzSys(sys, NodeFuzz)
}

test "Node trials distinguish short inputs and missing executables" (sys: &System) {
    missing := "mk-ecmaregex-absent-node-for-test"
    Assert(NodeTrial(sys, b"", missing) == "short")
    Assert(NodeTrial(sys, b"aa", missing) == "missing")
}
