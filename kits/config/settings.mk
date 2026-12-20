// Why: handwritten loading code repeats field names, optionality and
// conversions. A struct should describe the public settings once.
//
// What: Settings generates Resolve and SettingName for a typed schema.
//
// How: emit source selection in declaration order, typed conversions and
// constraints on the selected values. Only strings borrow the result arena.

import std.codegen

/// Generate T.Resolve(a, &layers, &defaults) and T.SettingName(index).
/// Use exported str, int, bool and f64 fields or their optionals. Each field
/// maps to its exact Mk name in one table. A doc line beginning with
/// `config:` can specify required, nonempty, range MIN MAX, or oneof WORDS.
/// A required field must be present outside the defaults. Other constraints
/// also check defaults and apply only to present values.
export Settings(g: mut Gen, t: Type) {
    if t.Kind() != TypeKind.Struct {
        g.FailOn(t, "config.Settings requires a struct")
        return
    }
    fs := t.Fields()
    if fs.Len() == 0 {
        g.FailOn(t, "config.Settings needs at least one field")
        return
    }
    var body := g.Block()
    var names := quote {}
    var arms := g.Block()
    var lit := quote {}
    var borrows := false
    var index := 0
    for f in fs {
        if !f.Exported() {
            g.FailAt(f, "config.Settings requires exported fields")
            return
        }
        ty := f.Type()
        optional := ty.Kind() == TypeKind.Optional
        elem := if optional { ty.Elem() } else { ty }
        kind := elem.Text()
        if elem.Kind() != TypeKind.Scalar ||
            (kind != "str" && kind != "int" && kind != "bool" && kind != "f64") {
            g.FailAt(f, "config.Settings accepts str, int, bool, f64 or their optionals")
            return
        }
        key := g.Str(f.Name())
        if index != 0 {
            names = names.Then(quote { , })
            lit = lit.Then(quote { , })
        }
        names = names.Then(key)
        arms.Add(quote { $index { return some($key) } })
        source := g.Fresh("setting")
        value := g.Fresh("value")
        item := g.Fresh("item")
        var fallback := quote { defaults.$(f.Name()) }
        if !optional {
            fallback = quote { some($fallback) }
        }
        body.Add(quote { $source := layers.Pick($key, $index) })
        if kind == "str" {
            borrows = true
            body.Add(quote { $value := try $source.String(a, $fallback) })
        } else if kind == "int" {
            body.Add(quote { $value := try $source.Int($fallback) })
        } else if kind == "bool" {
            body.Add(quote { $value := try $source.Bool($fallback) })
        } else {
            body.Add(quote { $value := try $source.Float($fallback) })
        }
        for line in f.Doc().Lines() {
            if spec := codegen.Directive(line, "config") {
                rule := Constraint(mut g, f, spec, kind, source, value, item)
                body.Add(rule)
            }
        }
        if optional {
            lit = lit.Then(quote { $(f.Name()): $value })
        } else {
            // The fallback was some(defaults.field). No source can clear it.
            lit = lit.Then(quote { $(f.Name()): $value.Must() })
        }
        index += 1
    }
    pub := if t.Exported() { quote { export } } else { quote {} }
    flow := if borrows { quote { from a } } else { quote {} }
    use_a := if borrows { quote {} } else { quote { _ = a } }
    g.Emit(quote {
        $pub $(t.Name()).Resolve(
            a: &Arena, layers: &config.Layers, defaults: &$(t.Name()),
        ): config.Error!$(t.Name()) $flow {
            $use_a
            try layers.Check(&[$names])
            $body
            return $(t.Name())($lit)
        }

        $pub $(t.Name()).SettingName(index: int): ?str {
            match index {
                $arms
                _ { return none }
            }
        }
    })
}

Constraint(
    g: mut Gen, field: Field, spec: str, kind: str, origin: Code, value: Code, item: Code,
): Code {
    if spec == "required" {
        return quote {
            if $origin.origin.source == config.Source.Defaults {
                fail $origin.Error(config.Problem.Required)
            }
        }
    }
    if kind == "str" && spec == "nonempty" {
        return quote {
            if $item := $value {
                if $item.Len() == 0 { fail $origin.Error(config.Problem.Empty) }
            }
        }
    }
    var words := spec.Words()
    rule := words.Next() else { "" }
    if kind == "int" && rule == "range" {
        low := (words.Next() else { "" }).ParseInt() else {
            g.FailAt(field, "config range needs a signed minimum")
            return quote {}
        }
        high := (words.Next() else { "" }).ParseInt() else {
            g.FailAt(field, "config range needs a signed maximum")
            return quote {}
        }
        if low > high || words.Next().IsSome() {
            g.FailAt(field, "config range expects MIN MAX with MIN <= MAX")
            return quote {}
        }
        return quote {
            if $item := $value {
                if $item < $low || $item > $high { fail $origin.Error(config.Problem.Range) }
            }
        }
    }
    if kind == "str" && rule == "oneof" {
        var valid := quote {}
        var count := 0
        for word := words.Next() {
            if count != 0 { valid = valid.Then(quote { || }) }
            valid = valid.Then(quote { $item == $(g.Str(word)) })
            count += 1
        }
        if count == 0 {
            g.FailAt(field, "config oneof needs at least one choice")
            return quote {}
        }
        return quote {
            if $item := $value {
                if !($valid) { fail $origin.Error(config.Problem.Choice) }
            }
        }
    }
    g.FailAt(field, "unknown config constraint or incompatible field type")
    return quote {}
}
