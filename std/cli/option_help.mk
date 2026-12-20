// Why: aliases, defaults and restrictions in generated help must describe
// the same fields the parser accepts.
// What: help and shell completion words for cli.Options.
// How: form both strings at compile time. Completion contains only
// command names and option spellings, never help text or supplied values.

PrintOptions(g: mut Gen, t: Type, fs: []Field, rules: []Option) {
    a := g.Arena()
    var out := Text.New(a)
    var words := Text.New(a)
    for f in fs {
        r := RuleFor(&f, rules)
        k := OptionKind(&f, &r)
        out.Push("  ").Must()
        if r.command {
            out.Push("<command>").Must()
        } else if k == Kind.Positionals {
            out.Push(LeftCell(&g, &f)).Must()
        } else {
            if r.short != 0 {
                s := ShortName(&g, r.short)
                out.Push(s).Must()
                out.Push(", ").Must()
                words.Push(s).Must()
                words.Push("\n").Must()
            }
            name := LongName(&g, &f)
            out.Push(name).Must()
            words.Push(name).Must()
            words.Push("\n").Must()
            if k == Kind.IntOpt || k == Kind.MaybeInt || k == Kind.ManyInt {
                out.Push(" <int>").Must()
            } else if k != Kind.Flag {
                out.Push(" <str>").Must()
            }
            if k == Kind.ManyInt || k == Kind.ManyStr {
                out.Push(" (repeatable)").Must()
            }
        }
        if (k == Kind.StrOpt || k == Kind.IntOpt) && r.fallback.IsNone() {
            out.Push(" (required)").Must()
        }
        if choices := r.choices {
            out.Push(" [").Must()
            for i, word in choices {
                if i != 0 {
                    out.Push(" | ").Must()
                }
                out.Push(word).Must()
                if r.command {
                    words.Push(word).Must()
                    words.Push("\n").Must()
                }
            }
            out.Push("]").Must()
        }
        if min := r.min {
            out.Push(a.Fmt(" (min {min})", (min)).Must()).Must()
        }
        if max := r.max {
            out.Push(a.Fmt(" (max {max})", (max)).Must()).Must()
        }
        if value := r.fallback {
            out.Push(a.Fmt(" (default {value})", (value)).Must()).Must()
        }
        if name := r.env {
            out.Push(a.Fmt(" (env {name})", (name)).Must()).Must()
        }
        if group := r.group {
            out.Push(a.Fmt(" (one of {group})", (group)).Must()).Must()
        }
        out.Push("\n").Must()
        if f.Doc() != "" {
            for line in f.Doc().Split("\n") {
                out.Push("    ").Must()
                out.Push(line).Must()
                out.Push("\n").Must()
            }
        }
    }
    pub := if t.Exported() { quote { export } } else { quote {} }
    g.Emit(quote {
        $pub $(t.Name()).Usage(w: mut Writer): WriteError!void {
            try w.Str($(g.Str(out.Str())))
        }
        $pub $(t.Name()).Completions(w: mut Writer): WriteError!void {
            try w.Str($(g.Str(words.Str())))
        }
    })
}
