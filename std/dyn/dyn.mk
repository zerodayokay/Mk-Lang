// Why: Mk has no built-in dynamic dispatch; std.dyn generates it as a library
// product, so a program that wants interface values over many types gets
// them without a language feature.
//
// What: Of and OfShared, the gen functions behind `gen dyn.Of(I)` and
// `gen dyn.OfShared(I)`, and their text helpers (Refusal, FoldMatch, Slot,
// Join).
//
// How: it runs at compile time only; the code it emits uses the lowest layer
// of std alone, so a freestanding program may use it. Soundness rests on
// ref.mk: Ref and SharedRef give an object back only as the type they were
// made from, so a forged table can only panic.
//
// For an interface I, gen dyn.Of(I) emits, in the gen line's module:
// - mut view struct IDyn { obj: dyn.Ref, table: (one fn field per method of
//   I, each the snake_case of its method's name, with `_` after a keyword
//   or contextual word: Error is error_) };
//   the record is the vtable held inline, so a call loads its fn from the
//   object itself and needs no second load through a table pointer; the
//   boxed type is a mut view;
// - IDyn.Of[T: I](x: mut T): IDyn from x, which erases x and fills the
//   fields with IDyn.Adapt<M>[T], generic adapters named as fn values;
// - per method M, the adapter IDyn.Adapt<M>[T: I], which recovers the T
//   from the dyn.Ref (checked against T's key) and calls T's M;
// - impl I for IDyn, one forwarding method per method of I, each a load of
//   its field and one indirect call.
//
// For an &self-only interface I, gen dyn.OfShared(I) emits:
// - plain view struct IDynShared { obj: dyn.SharedRef, table: (...) };
// - IDynShared.Of[T: I + Share](x: &T): IDynShared from x;
// - per method M, IDynShared.Adapt<M>[T: I], taking &dyn.SharedRef;
// - impl I for IDynShared.
//
// The adapter's object parameter (obj) and the forwarding method's fn local
// (f) take a digit (obj2, f2) when a parameter of the method folds to them.
// When I is exported, IDyn / IDynShared and Of are exported; the adapters
// stay private. dyn.Ref and dyn.SharedRef are literal names naming this
// module's own exports: they come out resolved, so the gen line's module
// needs no import for them, and they survive a cache load of std.dyn (an
// import binding of a quote does not).
//
// Refused with E0903 at I (Gen.FailOn): anything but an interface, an
// interface with no method, a mut self method (for dyn.OfShared), and a
// method with a by-value or no receiver, type parameters of its own, a flow
// clause, a const parameter, Self in a parameter or the result, or a name
// that folds (E0206) to a member the output already declares: Of, Obj,
// Table, or one starting with Adapt.
//
// The text helpers below call Must on the run's arena: its pages come from
// the evaluator, which never refuses one (it charges the bytes as fuel, so a
// runaway run ends in E0902 first), so Must cannot fire outside the
// soundness checker's injected allocation failures.

import std.codegen

/// The generator behind `gen dyn.Of(I)`: it writes IDyn, one value type
/// for every type that implements the interface I, which calls the right
/// type's methods at run time. For an interface Shape it emits, in the gen
/// line's module:
///
/// - `mut view struct ShapeDyn`, with `obj: dyn.Ref`, the object, and `table`,
///   a record with one fn field per method;
/// - `ShapeDyn.Of[T: Shape](x: mut T): ShapeDyn from x`, which holds x's
///   exclusive loan;
/// - `impl Shape for ShapeDyn`, whose methods each load one fn from the
///   table and call it, so a ShapeDyn passes wherever a Shape does.
///
/// Each table field is its method's name in snake_case, with `_` after a
/// keyword or a contextual word such as from or result (ReadAt is
/// read_at, Error is error_). The table holds generic
/// functions named ShapeDyn.Adapt<M>[T], one per method M. When I is
/// exported, ShapeDyn and ShapeDyn.Of are too.
///
/// E0903 at I when I is not an interface or has no method, or when a
/// method takes self by value or has no receiver, has type parameters of
/// its own, declares a flow clause, takes a const parameter, or mentions
/// Self. Also E0903 for a method named Of, Obj or Table, or starting with
/// Adapt, compared as E0206 compares names: the output declares those.
/// Runs at compile time, O(methods and their parameters); allocates the
/// emitted code in the run's arena. Each call through the output costs
/// one key comparison and one indirect call.
export Of(g: mut Gen, i: Type) {
    EmitDyn(g, i, false)
}

/// The generator behind `gen dyn.OfShared(I)`: for an `&self`-only
/// interface `I`, it writes `IDynShared`, a copyable `plain view struct`
/// backed by `dyn.SharedRef` for non-exclusive shared dispatch. For an
/// interface `Shape` it emits, in the gen line's module:
///
/// - `plain view struct ShapeDynShared`, with `obj: dyn.SharedRef` and
///   `table`, a record with one `fn(&dyn.SharedRef, ...)` field per method;
/// - `ShapeDynShared.Of[T: Shape + Share](x: &T): ShapeDynShared from x`,
///   holding `x`'s shared loan;
/// - `impl Shape for ShapeDynShared`, forwarding each `&self` method.
///
/// When `I` is exported, `ShapeDynShared` and `ShapeDynShared.Of` are too.
/// Refused with E0903 for everything `dyn.Of` refuses and also when any
/// method takes `mut self`.
export OfShared(g: mut Gen, i: Type) {
    EmitDyn(g, i, true)
}

EmitDyn(g: mut Gen, i: Type, shared: bool) {
    if i.Kind() != TypeKind.Interface {
        g.FailOn(
            i,
            if shared { "dyn.OfShared: needs an interface" } else { "dyn.Of: needs an interface" },
        )
        return
    }
    ms := i.Methods()
    if ms.Len() == 0 {
        g.FailOn(
            i,
            if shared { "dyn.OfShared: the interface has no method to forward" } else { "dyn.Of: the interface has no method to forward" },
        )
        return
    }
    for m in ms {
        why := Refusal(m, !shared)
        if why.Len() > 0 {
            g.FailOn(i, why)
            return
        }
    }
    suffix := if shared { "DynShared" } else { "Dyn" }
    name := g.Ident(Join(&g, i.Text(), suffix))
    // table is the record type of the fn fields and init its value; both
    // are built as Code, one `slot: ...` per method joined by commas.
    var table := quote {}
    var init := quote {}
    var adapters := g.Block()
    var forwards := g.Block()
    var first_slot := true
    for m in ms {
        slot := g.Ident(Slot(&g, m.Name()))
        adapt := g.Ident(Join(&g, "Adapt", m.Name()))
        method := g.Ident(m.Name())
        result := m.Result()
        is_void := result.Kind() == TypeKind.Void
        // o names the adapter's erased-object parameter and f the forwarding
        // method's fn local; each is a name no parameter of m folds to,
        // since both sit beside m's own parameters.
        o := g.Ident(Local(&g, m, "obj"))
        f := g.Ident(Local(&g, m, "f"))
        // obj is the adapter's first parameter and recv how it recovers the
        // T; recvp is the forwarding method's receiver and pass the call's
        // arguments, its object first; slot_ty is the fn type's parameters.
        is_mut := !shared && m.Receiver() == Receiver.Mut
        var obj := if shared { quote { $o: &dyn.SharedRef } } else if is_mut { quote { $o: mut dyn.Ref } } else { quote { $o: &dyn.Ref } }
        var recv := if is_mut { quote { $o.Mut[T]() } } else { quote { $o.Get[T]() } }
        var recvp := if is_mut { quote { mut self } } else { quote { &self } }
        var pass := if is_mut { quote { mut self.obj } } else { quote { &self.obj } }
        var slot_ty := if shared { quote { &dyn.SharedRef } } else if is_mut { quote { mut dyn.Ref } } else { quote { &dyn.Ref } }
        var params := quote {}
        var args := quote {}
        var first := true
        for p in m.Params() {
            params = params.Then(quote { , $(p.Name()): $(p.Type()) })
            slot_ty = slot_ty.Then(quote { , $(p.Type()) })
            pass = pass.Then(quote { , $(p.Name()) })
            args = if first { quote { $(p.Name()) } } else { args.Then(quote { , $(p.Name()) }) }
            first = false
        }
        fn_ty := if is_void { quote { fn($slot_ty) } } else { quote { fn($slot_ty): $result } }
        if first_slot {
            table = quote { $slot: $fn_ty }
            init = quote { $slot: $name.$adapt[T] }
        } else {
            table = table.Then(quote { ,
                    $slot: $fn_ty })
            init = init.Then(quote { ,
                    $slot: $name.$adapt[T] })
        }
        first_slot = false
        // How a body hands back the method's result: nothing for void; for
        // E!void, try and nothing; for E!T, return try; else return.
        give := if is_void {
            quote {}
        } else if result.Kind() != TypeKind.Fallible {
            quote { return }
        } else if result.Elem().Kind() == TypeKind.Void {
            quote { try }
        } else {
            quote { return try }
        }
        res := if is_void { quote {} } else { quote { : $result } }
        adapters.Add(quote {
            $name.$adapt[T: $(i.Name())]($obj $params) $res {
                $give $recv.$method($args)
            }
        })
        forwards.Add(quote {
            $method($recvp $params) $res {
                $f := self.table.$slot
                $give $f($pass)
            }
        })
    }
    // One slot per line past one method: newlines inside ( ) are not
    // statement ends, and the printer indents them.
    if ms.Len() > 1 {
        table = quote {
            $table,
        }
        init = quote {
            $init,
        }
    }
    var head := g.Block()
    if shared {
        if i.Exported() {
            head.Add(quote {
                export plain view struct $name {
                    obj: dyn.SharedRef
                    table: ($table)
                }

                export $name.Of[T: $(i.Name()) + Share](x: &T): $name from x {
                    return $name(obj: dyn.SharedRef.Of(x), table: ($init))
                }
            })
        } else {
            head.Add(quote {
                plain view struct $name {
                    obj: dyn.SharedRef
                    table: ($table)
                }

                $name.Of[T: $(i.Name()) + Share](x: &T): $name from x {
                    return $name(obj: dyn.SharedRef.Of(x), table: ($init))
                }
            })
        }
    } else if i.Exported() {
        head.Add(quote {
            export mut view struct $name {
                obj: dyn.Ref
                table: ($table)
            }

            export $name.Of[T: $(i.Name())](x: mut T): $name from x {
                return $name(obj: dyn.Ref.Of(x), table: ($init))
            }
        })
    } else {
        head.Add(quote {
            mut view struct $name {
                obj: dyn.Ref
                table: ($table)
            }

            $name.Of[T: $(i.Name())](x: mut T): $name from x {
                return $name(obj: dyn.Ref.Of(x), table: ($init))
            }
        })
    }
    g.Emit(quote {
        $head

        $adapters

        impl $(i.Name()) for $name {
            $forwards
        }
    })
}

// Refusal is why m cannot be forwarded through an erased object, or "".
Refusal(m: Method, allow_mut: bool): str {
    r := m.Receiver()
    if r == Receiver.Value {
        return "a method takes self by value, which would move the object out of its owner"
    }
    if r == Receiver.Static {
        return "a method has no receiver, so there is no object to dispatch on"
    }
    if !allow_mut && r == Receiver.Mut {
        return "dyn.OfShared: a method takes mut self, which a shared reference cannot call"
    }
    if m.Generic() {
        return "a method has type parameters, and a fn value needs all of its types"
    }
    if m.HasFlows() {
        return "a method declares a flow clause, which cannot be stated over the erased object"
    }
    n := m.Name()
    if FoldMatch(n, "of", true) || FoldMatch(n, "obj", true) || FoldMatch(
        n,
        "table",
        true,
    ) || FoldMatch(
        n,
        "adapt",
        false,
    ) {
        return "a method's name, ignoring case and underscores, is Of, Obj or Table or starts with Adapt, which the generated type already uses (E0206)"
    }
    for p in m.Params() {
        if p.Const() {
            return "a method has a const parameter, which a fn value cannot have"
        }
        if HasSelf(p.Type()) {
            return "a method mentions Self, whose type an erased object does not know"
        }
    }
    if HasSelf(m.Result()) {
        return "a method mentions Self, whose type an erased object does not know"
    }
    return ""
}

// HasSelf reports whether ty is Self or holds it as an element, a generic
// argument, a record field or a part of a fn type.
HasSelf(ty: Type): bool {
    k := ty.Kind()
    if k == TypeKind.SelfType {
        return true
    }
    if k == TypeKind.Fn {
        for p in ty.FnParams() {
            if HasSelf(p.Type()) {
                return true
            }
        }
        if HasSelf(ty.FnResult()) {
            return true
        }
        match ty.FnError() {
            some(e) {
                return HasSelf(e)
            }
            none {
                return false
            }
        }
    }
    if k == TypeKind.Ref || k == TypeKind.Slice || k == TypeKind.Array || k == TypeKind.Optional || k == TypeKind.RawPtr || k == TypeKind.Fallible {
        return HasSelf(ty.Elem())
    }
    if k == TypeKind.Record {
        for f in ty.Fields() {
            if HasSelf(f.Type()) {
                return true
            }
        }
        return false
    }
    if k == TypeKind.Struct || k == TypeKind.Enum {
        for a in ty.Args() {
            if HasSelf(a) {
                return true
            }
        }
    }
    return false
}

// FoldMatch reports whether name, ignoring case and underscores (the
// folding of E0206), is want (whole) or begins with it (!whole);
// want is lower case with no underscore. ASCII only: a member name is.
FoldMatch(name: str, want: str, whole: bool): bool {
    b := name.AsBytes()
    w := want.AsBytes()
    var j := 0
    for i in 0..b.Len() {
        c := b[i]
        if c != 95 {
            if j == w.Len() {
                return !whole
            }
            l := if c >= 65 && c <= 90 { c + 32 } else { c }
            if l != w[j] {
                return false
            }
            j += 1
        }
    }
    return j == w.Len()
}

// Slot is the table field of the method name: its snake_case, with an
// underscore after it when that is a keyword or a contextual word (Error
// is error_, Is is is_, Type is type_), which Gen.Ident refuses or a
// reader would take for the word. The escape cannot collide with another
// method's slot: two methods whose names fold to one (E0206) are already
// refused by the interface.
Slot(g: &Gen, name: str): str from g {
    ar := g.Arena()
    return codegen.SafeIdent(ar, codegen.Snake(ar, name).Must()).Must()
}

// Local is a name for a local the generated code declares beside the
// parameters of m (the adapter's erased object, the forwarding method's fn):
// base when no parameter's name folds to it (E0206: case and underscores
// ignored, and a local cannot shadow one), else base followed by the first
// of 2, 3, ... that none folds to. With k parameters at most k
// candidates are taken, so the loop ends by the (k+1)th. base is lower case
// with no underscore.
Local(g: &Gen, m: Method, base: str): str from g {
    ar := g.Arena()
    ps := m.Params()
    var n := 1
    for {
        var t := Text.New(ar)
        t.Push(base).Must()
        if n > 1 {
            PushDec(mut t, n)
        }
        cand := ar.Dup(t.Str()).Must()
        var taken := false
        for p in ps {
            if FoldMatch(p.Name(), cand, true) {
                taken = true
                break
            }
        }
        if !taken {
            return cand
        }
        n += 1
    }
}

// PushDec appends n, which is positive, in decimal.
PushDec(t: mut Text, n: int) {
    if n >= 10 {
        PushDec(t, n / 10)
    }
    t.PushChar(Cast[char](48 + n % 10)).Must()
}

// Join is a followed by b, in the run's arena.
Join(g: &Gen, a: str, b: str): str from g {
    ar := g.Arena()
    var t := Text.New(ar)
    t.Push(a).Must()
    t.Push(b).Must()
    return ar.Dup(t.Str()).Must()
}
