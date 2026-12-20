// Why: adding a new opcode used to require a separate parser edit.
// What: one sealed operation table and a small set of sample traces.
// How: reflect the enum and bank, check the output callback and turn
// the package's data file into string literals during generation.

import std.build
import std.codegen

export Operations(g: mut Gen, op: Type, bank: Type, manual: Type) {
    g.Seal()
    a := g.Arena()
    examples := Examples(g, manual)
    details := Layout(g, bank)
    kind := g.Ident("Entry")
    pick := g.Ident("EntryAt")
    count := op.Variants().Len()
    var rows := quote {}
    var names := quote {}
    for i, v in op.Variants() {
        name := codegen.Snake(a, v.Name()).Must()
        usage := v.Doc()
        if codegen.Directive(
            usage,
            "Summary",
        ).IsNone() || codegen.Directive(usage, "Args").IsNone() {
            g.FailOn(op, "every operation needs help")
            return
        }
        id := v.Discr() else { i64(i) }
        member := g.Ident(v.Name())
        names = names.Then(quote {
            if word == $(g.Str(name)) { return some($(op.Name()).$member) }
        })
        rows = rows.Then(quote {
            $i { return $kind(name: $(g.Str(name)), doc: $(g.Str(usage)), number: $id, op: $(op.Name()).$member) }
        })
    }
    title := g.Str(op.Doc())
    g.Emit(quote {
        $pick(i: int): $kind {
            match i {
                $rows
                _ { Panic("operation number outside table") }
            }
        }
        export const OpCount = $count

        export Lookup(word: str): ?$(op.Name()) {
            $names
            return none
        }

        export Command(i: int): ?$kind {
            if i < 0 || i >= $count { return none }
            return some($pick(i))
        }

        export const Title: str = $title
        export const LayoutSummary: str = $(g.Str(details))
        export const Examples: [$(manual.ConstArgs()[0])]str = [$examples]
    })
}

// The callback must write its heading to a caller-owned Writer. A
// renderer which swallows a failed write would report success on EOF.
Examples(g: mut Gen, manual: Type): Code {
    args := manual.ConstArgs()
    members := manual.Fields()
    if args.Len() != 1 || members.Len() != 2 {
        g.FailOn(manual, "manual needs a fixed list of examples and a heading")
        return quote {}
    }
    cb := members[1].Type()
    params := cb.FnParams()
    if params.Len() != 2 || !params[0].Type().IsMut() || cb.FnResult().Kind() != TypeKind.Void ||
        cb.FnError().IsNone() {
        g.FailAt(members[1], "headings take a mutable writer and text and may fail")
        return quote {}
    }
    text := str.From(g.Input("data/examples.txt")) else {
        g.Fail("example file must be UTF-8")
        return quote {}
    }
    var n := i64(0)
    var out := quote {}
    for raw in text.Lines() {
        line := raw.Trim()
        if line.Len() == 0 { continue }
        if build.Profile != build.ProfileKind.Release && line.Len() > 80 {
            g.Fail("example exceeds one terminal row")
        }
        out = out.Then(quote { $(g.Str(line)), })
        n += 1
    }
    if n != args[0] {
        g.Fail("example count differs from the manual")
    }
    return out
}

Layout(g: mut Gen, t: Type): str {
    a := g.Arena()
    var size := 0
    for f in t.Fields() {
        if f.Name() == "words" { size = f.Type().ArrayLen() }
    }
    g.Emit(quote { export const Registers = $size })
    for m in t.Methods() {
        if m.Name() != "Cells" || !m.HasFlows() { continue }
        for flow in m.Flows() {
            if flow.Kind() == FlowKind.From && flow.Field() == "" &&
                flow.Param() == "result" && flow.Path() == "self" {
                return a.Fmt("{size} registers. {doc}", (size, doc: m.Doc())).Must()
            }
        }
    }
    g.FailOn(t, "the register view must say which cells it borrows")
    return ""
}
