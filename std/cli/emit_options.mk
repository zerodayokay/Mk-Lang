// Why: option parsing should leave no run-time rule table to traverse.
// What: the code generator for Options.
// How: build one arm per field, with validation on the command and
// environment paths and a single struct literal for the result.

LongName(g: &Gen, f: &Field): str from g {
    name := OptionName(g, f.Name())
    return g.Arena().Fmt("--{name}", (name)).Must()
}

ShortName(g: &Gen, b: u8): str from g {
    pair := g.Arena().BytesUninit(2).Must()
    pair[0] = b'-'
    pair[1] = b
    // RuleProblem checked that the short name is an ASCII letter.
    return str.From(pair[..]).Must()
}

Accepts(g: mut Gen, choices: []str, value: Code): Code {
    var yes := quote { $value == $(g.Str(choices[0])) }
    for s in choices[1..] {
        yes = yes.Then(quote { || $value == $(g.Str(s)) })
    }
    return yes
}

// Convert before replacing the previous value, even when the same
// option occurs again. Repeatable fields own copies of their strings.
Assign(g: mut Gen, k: Kind, r: &Option, dst: Code, value: Code, bad: Code): Code {
    if k == Kind.Flag {
        return quote {
            if $value != "true" && $value != "false" {
                fail $bad
            }
            $dst = some($value == "true")
        }
    }
    if k == Kind.IntOpt || k == Kind.MaybeInt || k == Kind.ManyInt {
        n := g.Fresh("n")
        var check := g.Block()
        if lo := r.min {
            check.Add(quote { if $n < i64($lo) { fail $bad } })
        }
        if hi := r.max {
            check.Add(quote { if $n > i64($hi) { fail $bad } })
        }
        store := if k == Kind.ManyInt {
            quote { try $dst.Push(Cast[int]($n)) }
        } else {
            quote { $dst = some(Cast[int]($n)) }
        }
        return quote {
            $n := $value.ParseInt() else fail $bad
            $check
            $store
        }
    }
    var filter := quote {}
    if list := r.choices {
        yes := Accepts(g, list, value)
        filter = quote { if !($yes) { fail $bad } }
    }
    store := if k == Kind.ManyStr {
        quote { try $dst.Push(try a.Dup($value)) }
    } else {
        quote { $dst = some($value) }
    }
    return quote {
        $filter
        $store
    }
}

// An occurrence group uses the index of its first rule as its slot.
// Repeating the same field is allowed, even through another spelling.
GroupSlot(rules: []Option, group: str): int {
    for i, r in rules {
        if name := r.group {
            if name == group {
                return i
            }
        }
    }
    return -1
}

EmitOptions(g: mut Gen, t: Type, fs: []Field, rules: []Option) {
    var decls := g.Block()
    var arms := g.Block()
    var aliases := g.Block()
    var finish := g.Block()
    var lit := quote {}
    var command := quote {}
    var words := quote { fail cli.UsageError(reason: cli.Reason.UnknownOption, field: -1, option: i, arg: i) }
    var has_groups := false
    var has_aliases := false
    var has_help := false
    var named := false
    for f in fs {
        if f.Name() == "help" && KindOf(f.Type()) == Kind.Flag {
            has_help = true
        }
    }
    help := g.Fresh("help")
    for j, f in fs {
        r := RuleFor(&f, rules)
        k := OptionKind(&f, &r)
        dst := if has_help && f.Name() == "help" { help } else { g.Fresh(f.Name()) }
        if j > 0 {
            lit = lit.Then(quote { , })
        }
        lit = lit.Then(quote { $(f.Name()): })
        if k == Kind.Positionals {
            positions := PositionalCode(g, quote { arg }, quote { i })
            decls.Add(positions.decl)
            words = positions.step
            finish.Add(positions.finish)
            lit = lit.Then(positions.pos)
            continue
        }
        if k == Kind.ManyInt || k == Kind.ManyStr {
            elem := if k == Kind.ManyInt { quote { int } } else { quote { str } }
            decls.Add(quote { var $dst := List[$elem].New(a) })
            lit = lit.Then(quote { $dst.Done()[..] })
        } else {
            elem := if k == Kind.Flag {
                quote { bool }
            } else if k == Kind.IntOpt || k == Kind.MaybeInt {
                quote { int }
            } else {
                quote { str }
            }
            decls.Add(quote { var $dst: ?$elem = none })
            if k == Kind.Flag {
                lit = lit.Then(quote { $dst else { false } })
            } else if k == Kind.MaybeInt || k == Kind.MaybeStr {
                lit = lit.Then(quote { $dst })
            } else {
                missing := quote { cli.UsageError(reason: cli.Reason.MissingOption, field: $j, option: -1, arg: -1) }
                if has_help {
                    zero := if k == Kind.IntOpt { quote { 0 } } else { quote { "" } }
                    lit = lit.Then(quote { $dst else { if ($help else { false }) { $zero } else { fail $missing } } })
                } else {
                    lit = lit.Then(quote { $dst else fail $missing })
                }
            }
        }
        if r.command {
            yes := Accepts(g, r.choices.Must(), quote { arg })
            decls.Add(quote { var first := true })
            var unknown := quote {}
            if k == Kind.StrOpt {
                unknown = quote { fail cli.UsageError(reason: cli.Reason.InvalidValue, field: $j, option: i, arg: i) }
            }
            command = quote {
                if first {
                    first = false
                    if $yes {
                        $dst = some(arg)
                        i += 1
                        continue
                    }
                    $unknown
                }
            }
            continue
        }
        named = true
        long := g.Str(LongName(&g, &f))
        if r.short != 0 {
            has_aliases = true
            short := g.Str(ShortName(&g, r.short))
            aliases.Add(quote { if key == $short { key = $long } })
        }
        var conflict := quote {}
        if group := r.group {
            has_groups = true
            slot := GroupSlot(rules, group)
            conflict = quote {
                if groups[$slot] != -1 && groups[$slot] != $j {
                    fail cli.UsageError(reason: cli.Reason.Conflict, field: $j, option: i, arg: i)
                }
                groups[$slot] = $j
            }
        }
        var take := quote { if !has { value = "true" } }
        if k != Kind.Flag {
            take = quote {
                if !has {
                    if i + 1 == args.Len() {
                        fail cli.UsageError(reason: cli.Reason.MissingValue, field: $j, option: i, arg: i)
                    }
                    i += 1
                    value = args[i]
                }
            }
        }
        bad := quote { cli.UsageError(reason: cli.Reason.InvalidValue, field: $j, option: at, arg: i) }
        set := Assign(g, k, &r, dst, quote { value }, bad)
        arms.Add(quote {
            $long {
                $conflict
                $take
                $set
            }
        })
        if env_name := r.env {
            failed := quote { cli.UsageError(reason: cli.Reason.InvalidEnvironment, field: $j, option: -1, arg: slot) }
            env_set := Assign(g, k, &r, dst, quote { env[slot].value }, failed)
            finish.Add(quote {
                if $dst.IsNone() {
                    var slot := env.Len()
                    for slot > 0 {
                        slot -= 1
                        if env[slot].name == $(g.Str(env_name)) {
                            $env_set
                            break
                        }
                    }
                }
            })
        }
        if fallback := r.fallback {
            // RuleProblem has already checked the fallback.
            var constant := g.Str(fallback)
            if k == Kind.Flag {
                constant = quote { $(fallback == "true") }
            } else if k == Kind.IntOpt || k == Kind.MaybeInt {
                constant = quote { $(Cast[int](fallback.ParseInt().Must())) }
            }
            finish.Add(quote { if $dst.IsNone() { $dst = some($constant) } })
        }
    }
    if has_groups {
        decls.Add(quote { var groups: [$(rules.Len())]int = [-1; $(rules.Len())] })
    }
    var parse := quote { fail cli.UsageError(reason: cli.Reason.UnknownOption, field: -1, option: i, arg: i) }
    if named {
        parse = quote {
            at := i
            var key := arg
            var value := ""
            var has := false
            if eq := arg.Find("=") {
                key = arg[..eq]
                value = arg[eq + 1..]
                has = true
            }
            $aliases
            match key {
                $arms
                _ { fail cli.UsageError(reason: cli.Reason.UnknownOption, field: -1, option: i, arg: i) }
            }
            i += 1
        }
    }
    pub := if t.Exported() { quote { export } } else { quote {} }
    empty := g.Fresh("NoEnv")
    g.Emit(quote {
        const $empty: [](name: str, value: str) = []
        $pub $(t.Name()).Parse(a: &Arena, args: []str): cli.UsageError|OutOfMemory!$(t.Name()) from a, args {
            return try $(t.Name()).ParseEnv(a, args, $empty)
        }
        $pub $(t.Name()).ParseEnv(
            a: &Arena, args: []str, env: [](name: str, value: str),
        ): cli.UsageError|OutOfMemory!$(t.Name()) from a, args, env {
            $decls
            var rest := false
            var i := 0
            for i < args.Len() {
                arg := args[i]
                if !rest && arg == "--" {
                    rest = true
                    i += 1
                    continue
                }
                if rest || arg.Len() < 2 || arg.Byte(0) != b'-' || (!$has_aliases && arg.Byte(1) != b'-') {
                    $command
                    $words
                }
                $parse
            }
            $finish
            return $(t.Name())($lit)
        }
    })
    PrintOptions(g, t, fs, rules)
}
