// Why: v0.14.0 syntax spacing, trailing-comma normalization and opinionated
// 100-column wrapping must be deterministic, syntax-preserving and strictly
// idempotent across all list and signature forms.
//
// What: unit tests for v0.14.0 syntax (`..zero`, bare `else` jumps, `if/for`
// var/pattern bindings, `valid_until`/`invalidates` clauses), trailing-comma
// normalization (multi-line additions, single-line stripping and exclusions),
// signature and call/literal wrapping at MaxLineWidth, and idempotence.
//
// How: each case formats with Source, checks exact output against the expected
// golden, and formats the output a second time to verify strict 1-pass
// idempotence.

package format

import "testing"

func checkFormatCase(t *testing.T, name, in, want string) {
	t.Helper()
	t.Run(name, func(t *testing.T) {
		got := mustFormat(t, in)
		if got != want {
			t.Errorf("got:\n%s\nwant:\n%s", got, want)
		}
		if again := mustFormat(t, got); again != got {
			t.Errorf("not idempotent:\n%s\nthen:\n%s", got, again)
		}
	})
}

func TestFormatV014Syntax(t *testing.T) {
	t.Parallel()
	checkFormatCase(t, "rest zero spacing",
		"F() {\n    a := Foo( .. zero )\n    b := Foo(a: 1,..zero)\n    c := Foo(a: 1, .. zero , )\n    d := Foo(..zero,)\n}\n",
		"F() {\n    a := Foo(..zero)\n    b := Foo(a: 1, ..zero)\n    c := Foo(a: 1, ..zero)\n    d := Foo(..zero)\n}\n",
	)
	checkFormatCase(t, "bare else jumps",
		"F(): bool {\n    a := f()   else   return   false\n    b := g()  else  err  fail  Wrap(err)\n    outer: for {\n        c := h()  else  break\n        d := k()  else  e  break  outer\n        m := p()  else  continue\n        n := q()  else  e  continue  outer\n        _ = c + d + m + n\n    }\n    return a == b\n}\n",
		"F(): bool {\n    a := f() else return false\n    b := g() else err fail Wrap(err)\n    outer: for {\n        c := h() else break\n        d := k() else e break outer\n        m := p() else continue\n        n := q() else e continue outer\n        _ = c + d + m + n\n    }\n    return a == b\n}\n",
	)
	checkFormatCase(t, "v014 patterns and bind conds",
		"F(opt: ?S, xs: []S, x: S, e: E) {\n    if  var  v  :=  opt {\n        _ = v\n    }\n    for  var  S(a,.. )  :=  opt {\n        _ = a\n    }\n    for  S(a,..)  in  xs {\n        _ = a\n    }\n    Foo( .. )  :=  x\n    match  e {\n        .V(a,..) {}\n        .W( .. ) {}\n    }\n}\n",
		"F(opt: ?S, xs: []S, x: S, e: E) {\n    if var v := opt {\n        _ = v\n    }\n    for var S(a, ..) := opt {\n        _ = a\n    }\n    for S(a, ..) in xs {\n        _ = a\n    }\n    Foo(..) := x\n    match e {\n        .V(a, ..) {}\n        .W(..) {}\n    }\n}\n",
	)
	checkFormatCase(t, "validity clauses continuation",
		"Borrow(p: &Buf): &u8\n// keeps clause indent\nvalid_until p.Reset\ninvalidates p.Clear\n{\n    return p.Data()\n}\n",
		"Borrow(p: &Buf): &u8\n    // keeps clause indent\n    valid_until p.Reset\n    invalidates p.Clear\n{\n    return p.Data()\n}\n",
	)
	checkFormatCase(t, "short single line guard preserved",
		"F(c: bool): int {\n    if c { return 0 }\n    return 1\n}\n",
		"F(c: bool): int {\n    if c { return 0 }\n    return 1\n}\n",
	)
}

func TestFormatTrailingCommas(t *testing.T) {
	t.Parallel()
	checkFormatCase(t, "multiline add trailing comma",
		"F(\n    a: int,\n    b: int\n) {\n    x := Call(\n        a,\n        b // note\n    )\n    xs := [\n        1,\n        2\n    ]\n    r := (\n        a: 1,\n        b: 2\n    )\n    _ = (x, xs, r)\n}\n",
		"F(\n    a: int,\n    b: int,\n) {\n    x := Call(\n        a,\n        b, // note\n    )\n    xs := [\n        1,\n        2,\n    ]\n    r := (\n        a: 1,\n        b: 2,\n    )\n    _ = (x, xs, r)\n}\n",
	)
	checkFormatCase(t, "single line strip trailing comma",
		"F(a: int, b: int,) {\n    x := Call(a, b,)\n    xs := [1, 2,]\n    r := (a: 1, b: 2,)\n    s := Foo(a: 1, ..zero,)\n    _ = (x, xs, r, s)\n}\n",
		"F(a: int, b: int) {\n    x := Call(a, b)\n    xs := [1, 2]\n    r := (a: 1, b: 2)\n    s := Foo(a: 1, ..zero)\n    _ = (x, xs, r, s)\n}\n",
	)
	checkFormatCase(t, "trailing comma exclusions",
		"extern open(\n    path: *u8,\n    flags: i32,\n    ...\n): i32\n\nF(p: &int, q: &int): P\n    from (\n        a: p,\n        b: q\n    )\n{\n    a := Foo(\n        x: 1,\n        ..zero\n    )\n    Foo(\n        x,\n        ..\n    ) := a\n    rep := [\n        0;\n        16\n    ]\n    grp := (\n        1 + 2\n    )\n    empty := (\n        // comment only\n    )\n    sl := xs[\n        0..10\n    ]\n    unsafe \"nop\" {\n        asm(\n            \"nop\",\n            options(nomem, nostack)\n        )\n    }\n    _ = (x, rep, grp, empty, sl)\n}\n",
		"extern open(\n    path: *u8,\n    flags: i32,\n    ...\n): i32\n\nF(p: &int, q: &int): P\n    from (\n        a: p,\n        b: q\n    )\n{\n    a := Foo(\n        x: 1,\n        ..zero\n    )\n    Foo(\n        x,\n        ..\n    ) := a\n    rep := [\n        0;\n        16\n    ]\n    grp := (\n        1 + 2\n    )\n    empty := (\n        // comment only\n    )\n    sl := xs[\n        0..10\n    ]\n    unsafe \"nop\" {\n        asm(\n            \"nop\",\n            options(nomem, nostack)\n        )\n    }\n    _ = (x, rep, grp, empty, sl)\n}\n",
	)
	checkFormatCase(t, "array type and pattern some untouched",
		"type Grid = [\n    4\n]u8\n\nF(opt: ?int) {\n    match opt {\n        some(\n            v\n        ) {\n            _ = v\n        }\n        none {}\n    }\n}\n",
		"type Grid = [\n    4\n]u8\n\nF(opt: ?int) {\n    match opt {\n        some(\n            v\n        ) {\n            _ = v\n        }\n        none {}\n    }\n}\n",
	)
}

func TestFormatLineWrapping(t *testing.T) {
	t.Parallel()
	checkFormatCase(t, "long top-level signature",
		"export ComputeTransform(source_buffer: []u8, target_buffer: mut []u8, config: &TransformConfig, arena: &Arena): OutOfMemory!int {\n    return 0\n}\n",
		"export ComputeTransform(\n    source_buffer: []u8,\n    target_buffer: mut []u8,\n    config: &TransformConfig,\n    arena: &Arena,\n): OutOfMemory!int {\n    return 0\n}\n",
	)
	checkFormatCase(t, "long signature with requires and ensures",
		"export ClampRange(first_value: i64, second_value: i64, lower_bound: i64, upper_bound: i64, fallback_value: i64): i64\n    requires lower_bound <= upper_bound\n    ensures result >= lower_bound\n{\n    return first_value\n}\n",
		"export ClampRange(\n    first_value: i64,\n    second_value: i64,\n    lower_bound: i64,\n    upper_bound: i64,\n    fallback_value: i64,\n): i64\n    requires lower_bound <= upper_bound\n    ensures result >= lower_bound\n{\n    return first_value\n}\n",
	)
	checkFormatCase(t, "long extern variadic signature",
		"extern snprintf_custom(buffer: *u8, buffer_size: usize, format_string: *u8, extra_flags: u32, ...): i32\n",
		"extern snprintf_custom(\n    buffer: *u8,\n    buffer_size: usize,\n    format_string: *u8,\n    extra_flags: u32,\n    ...\n): i32\n",
	)
	checkFormatCase(t, "long interface and impl methods",
		"export interface Processor {\n    ProcessBatch(&self, input_items: []Item, output_buffer: mut []Item, scratch_arena: &Arena): OutOfMemory!int\n}\n\nimpl Processor for Worker {\n    ProcessBatch(&self, input_items: []Item, output_buffer: mut []Item, scratch_arena: &Arena): OutOfMemory!int {\n        return 0\n    }\n}\n",
		"export interface Processor {\n    ProcessBatch(\n        &self,\n        input_items: []Item,\n        output_buffer: mut []Item,\n        scratch_arena: &Arena,\n    ): OutOfMemory!int\n}\n\nimpl Processor for Worker {\n    ProcessBatch(\n        &self,\n        input_items: []Item,\n        output_buffer: mut []Item,\n        scratch_arena: &Arena,\n    ): OutOfMemory!int {\n        return 0\n    }\n}\n",
	)
	checkFormatCase(t, "long signature with multi-target into",
		"export TransferValues(first_ref: &Alpha into dest_a, dest_b, second_ref: &Beta into dest_c.slot, dest_d.slot, dest_a: mut A): void {\n}\n",
		"export TransferValues(\n    first_ref: &Alpha into dest_a, dest_b,\n    second_ref: &Beta into dest_c.slot, dest_d.slot,\n    dest_a: mut A,\n): void {\n}\n",
	)
	checkFormatCase(t, "author-broken multiline signature stays multiline",
		"Short(\n    a: int,\n    b: int\n): int {\n    return a + b\n}\n",
		"Short(\n    a: int,\n    b: int,\n): int {\n    return a + b\n}\n",
	)
	checkFormatCase(t, "long signature with trailing comment wraps code only",
		"export WithComment(first_param: VeryLongType, second_param: VeryLongType, third_param: VeryLongType): int { // keep\n    return 0\n}\n",
		"export WithComment(\n    first_param: VeryLongType,\n    second_param: VeryLongType,\n    third_param: VeryLongType,\n): int { // keep\n    return 0\n}\n",
	)
	checkFormatCase(t, "short signature with long trailing comment not wrapped",
		"export Short(a: int, b: int): int { // this trailing comment makes the raw line well over one hundred characters long\n    return a + b\n}\n",
		"export Short(a: int, b: int): int { // this trailing comment makes the raw line well over one hundred characters long\n    return a + b\n}\n",
	)
	checkFormatCase(t, "long multi-arg call struct and array literals",
		"F() {\n    res := ComputeSomething(first_argument_value, second_argument_value, third_argument_value, fourth_argument_value)\n    cfg := Config(max_connections: 1024, read_timeout_ms: 5000, write_timeout_ms: 5000, ..zero)\n    nums := [100000000, 200000000, 300000000, 400000000, 500000000, 600000000, 700000000, 800000000, 900000000]\n    _ = (res, cfg, nums)\n}\n",
		"F() {\n    res := ComputeSomething(\n        first_argument_value,\n        second_argument_value,\n        third_argument_value,\n        fourth_argument_value,\n    )\n    cfg := Config(max_connections: 1024, read_timeout_ms: 5000, write_timeout_ms: 5000, ..zero)\n    nums := [\n        100000000,\n        200000000,\n        300000000,\n        400000000,\n        500000000,\n        600000000,\n        700000000,\n        800000000,\n        900000000,\n    ]\n    _ = (res, cfg, nums)\n}\n",
	)
	checkFormatCase(t, "long struct literal with rest zero",
		"F() {\n    cfg := ServerConfiguration(max_connections: 1024, read_timeout_ms: 5000, write_timeout_ms: 5000, ..zero)\n    _ = cfg\n}\n",
		"F() {\n    cfg := ServerConfiguration(\n        max_connections: 1024,\n        read_timeout_ms: 5000,\n        write_timeout_ms: 5000,\n        ..zero\n    )\n    _ = cfg\n}\n",
	)
	checkFormatCase(t, "nested long struct literals settle in one pass",
		"F(): Outer {\n    return Outer(inner: Inner(first_field: alpha_value_one, second_field: beta_value_two, third_field: gamma_value_three), tail: delta_value)\n}\n",
		"F(): Outer {\n    return Outer(\n        inner: Inner(\n            first_field: alpha_value_one,\n            second_field: beta_value_two,\n            third_field: gamma_value_three,\n        ),\n        tail: delta_value,\n    )\n}\n",
	)
	checkFormatCase(t, "single-arg long call and repeat and asm not wrapped",
		"F(x: u64) {\n    Print(\"this is a very very very very very very very very very very very very very very long single argument string\")\n    buf := [initial_value_expression_with_very_long_name_one; repeat_count_expression_with_very_long_name_two]\n    unsafe \"asm\" {\n        asm(\"nop\", in(reg) x, in(\"rax\") x, in(\"rbx\") x, in(\"rcx\") x, in(\"rdx\") x, options(nomem, nostack))\n    }\n    _ = buf\n}\n",
		"F(x: u64) {\n    Print(\"this is a very very very very very very very very very very very very very very long single argument string\")\n    buf := [initial_value_expression_with_very_long_name_one; repeat_count_expression_with_very_long_name_two]\n    unsafe \"asm\" {\n        asm(\"nop\", in(reg) x, in(\"rax\") x, in(\"rbx\") x, in(\"rcx\") x, in(\"rdx\") x, options(nomem, nostack))\n    }\n    _ = buf\n}\n",
	)
	checkFormatCase(t, "parenthesized fn type with from clause wraps inner fn params",
		"struct Holder {\n    wrap: (fn(a: &Arena, src: mut Reader, buf: mut []u8): OutOfMemory!Reader from a, src, buf)\n}\n",
		"struct Holder {\n    wrap: (fn(a: &Arena, src: mut Reader, buf: mut []u8): OutOfMemory!Reader from a, src, buf)\n}\n",
	)
	checkFormatCase(t, "long parenthesized fn type with from clause wraps inner fn params",
		"export struct Content {\n    export wrap: (fn(a: &Arena, src: mut Reader, buf: mut []u8): OutOfMemory!Reader from a, src, buf)\n}\n",
		"export struct Content {\n    export wrap: (fn(\n        a: &Arena,\n        src: mut Reader,\n        buf: mut []u8,\n    ): OutOfMemory!Reader from a, src, buf)\n}\n",
	)
}

func TestFormatV014AdversarialFixes(t *testing.T) {
	t.Parallel()
	// [H1] Multiline array type with comment and newline before element type must not get a trailing comma or ICE.
	checkFormatCase(t, "multiline array type with comment before element",
		"F(x: [\n    4\n] // len\n    u8) {\n    _ = x\n}\n",
		"F(x: [\n    4\n] // len\n    u8) {\n    _ = x\n}\n",
	)
	// [H2] Long `from (...)` continuation line and depth-0 continuation single-arg call must not be wrapped as signatures.
	checkFormatCase(t, "long from clause and depth-0 continuation call not wrapped as signature",
		"export Build(a: &int, b: &int): Pair\n    from (first_field_value: a, second_field_value: b, third_field_value: a, fourth_field_value: b, fifth_field_value: a)\n{\n    return Pair(a: a, b: b)\n}\n\nconst LongVal: str =\n    Wrap(\"this is a very very very very very very very very very very very very very very long single argument string\")\n",
		"export Build(a: &int, b: &int): Pair\n    from (first_field_value: a, second_field_value: b, third_field_value: a, fourth_field_value: b, fifth_field_value: a)\n{\n    return Pair(a: a, b: b)\n}\n\nconst LongVal: str =\n    Wrap(\"this is a very very very very very very very very very very very very very very long single argument string\")\n",
	)
	// [M2] Multiline `..zero,` converges canonically to `..zero` (no trailing comma).
	checkFormatCase(t, "multiline rest zero strips trailing comma",
		"F() {\n    a := Foo(\n        x: 1,\n        ..zero,\n    )\n    b := Foo(\n        ..zero,\n    )\n    _ = (a, b)\n}\n",
		"F() {\n    a := Foo(\n        x: 1,\n        ..zero\n    )\n    b := Foo(\n        ..zero\n    )\n    _ = (a, b)\n}\n",
	)
	// [M3] `.from(...)` method calls and `from(...)` function calls get normal trailing commas and wrapping.
	checkFormatCase(t, "method and function named from normalized and wrapped",
		"F(x: Builder) {\n    a := x.from(\n        first_arg,\n        second_arg\n    )\n    b := from(\n        first_arg,\n        second_arg\n    )\n    c := x.from(very_long_argument_alpha, very_long_argument_beta, very_long_argument_gamma, very_long_argument_delta)\n    _ = (a, b, c)\n}\n",
		"F(x: Builder) {\n    a := x.from(\n        first_arg,\n        second_arg,\n    )\n    b := from(\n        first_arg,\n        second_arg,\n    )\n    c := x.from(\n        very_long_argument_alpha,\n        very_long_argument_beta,\n        very_long_argument_gamma,\n        very_long_argument_delta,\n    )\n    _ = (a, b, c)\n}\n",
	)
	// [M4] Parameter named `into: T` and unnamed types after `into` in `fn(...)` types split cleanly.
	checkFormatCase(t, "param named into and fn type unnamed param after into",
		"export Dispatch(into: VeryLongTargetType, second_value: VeryLongSecondType, third_value: VeryLongThirdType): void {\n}\n\ntype Handler = fn(src: &VeryLongAlpha into dest_a, VeryLongUnnamedBeta, dest_a: mut VeryLongDestA): void\n",
		"export Dispatch(\n    into: VeryLongTargetType,\n    second_value: VeryLongSecondType,\n    third_value: VeryLongThirdType,\n): void {\n}\n\ntype Handler = fn(\n    src: &VeryLongAlpha into dest_a,\n    VeryLongUnnamedBeta,\n    dest_a: mut VeryLongDestA,\n): void\n",
	)
	// [L1] `section` and raw strings on signature clause lines keep continuation indentation.
	checkFormatCase(t, "section and raw string cpu clauses continuation",
		"Boot(x: int): int\n// keep clause indent\ncpu r\"avx2\"\nsection r\".text.boot\"\n{\n    return x\n}\n",
		"Boot(x: int): int\n    // keep clause indent\n    cpu r\"avx2\"\n    section r\".text.boot\"\n{\n    return x\n}\n",
	)
}
