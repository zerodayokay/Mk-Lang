// Why: help must describe the same register operations the parser accepts.
// What: the manual combines a renderer with a fixed set of sample traces.
// How: its generator checks the output callback and the example count
// before emitting the parser and the reference table.

import std.ascii
import std.codegen
import std.dyn
import std.term

struct Manual[const N: int] {
    examples: [N]str
    heading: fn(mut Writer, str): WriteError!void
}

export plain view struct Entry {
    name: str
    doc: str
    number: i64
    op: Op
}

struct Sample {
    trace: str
}

interface Renderer {
    Write(&self, sys: &System, item: &dyn.SharedRef): OutOfMemory|WriteError!void
}

gen dyn.OfShared(Renderer)

struct Help {
}

impl Renderer for Help {
    Write(&self, sys: &System, item: &dyn.SharedRef): OutOfMemory|WriteError!void {
        if item.Is[Sample]() {
            try sys.Print("  {trace}\n", (trace: item.Get[Sample]().trace))
            return
        }
        row := item.Get[Entry]()
        args := codegen.Directive(row.doc, "Args").Must()
        summary := codegen.Directive(row.doc, "Summary").Must()
        try sys.Print("  {word} {args}  {summary}\n", (word: row.name, args, summary))
    }
}

struct Source {
    prefix: str
}

impl Renderer for Source {
    Write(&self, sys: &System, item: &dyn.SharedRef): OutOfMemory|WriteError!void {
        if item.Is[Sample]() {
            try sys.Print("// {trace}\n", (trace: item.Get[Sample]().trace))
            return
        }
        row := item.Get[Entry]()
        suffix := try codegen.Pascal(sys.arena, row.name)
        try sys.Print(
            "export const {prefix}{suffix} = {n}\n",
            (prefix: self.prefix, suffix, n: row.number),
        )
    }
}

Basic(w: mut Writer, title: str): WriteError!void {
    try w.Str(title)
    try w.Str("\n")
}

Bold(w: mut Writer, title: str): WriteError!void {
    strong := term.Style(bold: true, ..zero)
    normal := Zero[term.Style]()
    try strong.Format(mut w)
    try w.Str(title)
    try normal.Format(mut w)
    try w.Str("\n")
}

Comment(w: mut Writer, title: str): WriteError!void {
    try w.Str("// ")
    try Basic(mut w, title)
}

Manual[N].Display(&self, sys: &System, render: &RendererDynShared, only: ?Op): Problem!void {
    var w := sys.Stdout()
    try self.heading(mut w, Title)
    try self.heading(mut w, LayoutSummary)
    for i in 0..OpCount {
        row := Command(i).Must()
        if chosen := only {
            if chosen != row.op { continue }
        }
        item := dyn.SharedRef.Of(&row)
        try render.Write(sys, &item)
    }
    if only.IsSome() { return }
    try self.heading(mut w, "Examples")
    for text in self.examples {
        sample := Sample(trace: text)
        item := dyn.SharedRef.Of(&sample)
        try render.Write(sys, &item)
    }
}

Schema(sys: &System): Problem!void {
    args := sys.args
    if args.Len() < 3 || args.Len() > 4 { fail Invalid }
    if args[2] == "mk" {
        prefix := if args.Len() == 4 { args[3] } else { "op" }
        if prefix.Len() == 0 || prefix.Len() > 40 || codegen.IsKeyword(prefix) {
            fail Invalid
        }
        safe := try codegen.SafeIdent(sys.arena, prefix)
        stem := try codegen.Snake(sys.arena, safe)
        // Pascal drops separators, including a leading underscore that
        // SafeIdent may have added before a digit.
        name := try codegen.Pascal(sys.arena, stem)
        if name.Len() == 0 || !ascii.IsAlpha(name.AsBytes()[0]) { fail Invalid }
        source := Source(prefix: name)
        render := RendererDynShared.Of(&source)
        guide := Manual[3](examples: Examples, heading: Comment)
        try guide.Display(sys, &render, none)
        return
    }
    if args[2] != "plain" && args[2] != "ansi" { fail Invalid }
    var only: ?Op = none
    if args.Len() == 4 { only = some(try Operation(args[3])) }
    help := Help()
    render := RendererDynShared.Of(&help)
    guide := Manual[3](examples: Examples, heading: if args[2] == "ansi" { Bold } else { Basic })
    try guide.Display(sys, &render, only)
}
