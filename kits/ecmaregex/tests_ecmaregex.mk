// Why: validate ECMA-262 regular expression compliance, UTF-16 and WTF-8
// indexing, ES2024 unicodeSets operations, lookbehind RTL ordering, and bounded
// backtracking step limits across representative and edge-case patterns.
//
// What: unit and conformance tests for kits/ecmaregex.
//
// How: uses Assert over Compile, CompileWtf8, CompileUnits, Exec*, ExecAllWtf8,
// and Test* inside standard Mk test blocks.

import std.text.wtf8

CheckInvalid(a: &Arena, pat: str, flags: str): bool {
    _ = Compile(a, pat, flags) else err {
        match err {
            InvalidPattern(reason: _, at: _) { return true }
            _ { return false }
        }
    }
    return false
}

CheckMatchStr(a: &Arena, pat: str, flags: str, input: str, want: str): bool {
    re := Compile(a, pat, flags) else {
        return false
    }
    w := wtf8.Wtf8.FromStr(input)
    m := (re.ExecWtf8(a, w, 0) else {
        return false
    }) else {
        return false
    }
    sl := m.SliceWtf8(a, w) else {
        return false
    }
    got := sl.Str() else {
        return false
    }
    return got == want
}

CheckNoMatch(a: &Arena, pat: str, flags: str, input: str): bool {
    re := Compile(a, pat, flags) else {
        return false
    }
    res := re.Test(a, input) else {
        return false
    }
    return !res
}

test "flags validation rejects duplicates unknowns and u+v conflict" (sys: &System) {
    a := sys.arena
    _ = ParseFlags("dgimsuy") else {
        Assert(false)
        return
    }
    _ = ParseFlags("dgimsvy") else {
        Assert(false)
        return
    }
    Assert(CheckInvalid(a, "a", "uv"))
    Assert(CheckInvalid(a, "a", "gg"))
    Assert(CheckInvalid(a, "a", "z"))
}

test "literals classes escapes and character ranges" (sys: &System) {
    a := sys.arena
    Assert(CheckMatchStr(a, "abc", "", "xxabcyy", "abc"))
    Assert(CheckMatchStr(a, "[a-z0-9_]+", "", "!!foo_42!!", "foo_42"))
    Assert(CheckMatchStr(a, "[^a-z]+", "", "abc123def", "123"))
    Assert(CheckMatchStr(a, "\\d+\\s+\\w+", "", "  42\t\nhello!", "42\t\nhello"))
    Assert(CheckMatchStr(a, "\\x41\\u0042\\cC", "", "AB\x03", "AB\x03"))
    Assert(CheckInvalid(a, "[z-a]", ""))
    Assert(CheckInvalid(a, "[\\d-z]", "u"))
    Assert(CheckMatchStr(a, "[\\d-z]+", "", "5-z!", "5-z"))
}

test "quantifiers greedy lazy empty-iteration guard and capture reset" (sys: &System) {
    a := sys.arena
    Assert(CheckMatchStr(a, "a+", "", "baaaac", "aaaa"))
    Assert(CheckMatchStr(a, "a+?", "", "baaaac", "a"))
    Assert(CheckMatchStr(a, "a{2,4}", "", "aaaaa", "aaaa"))
    Assert(CheckMatchStr(a, "a{2,4}?", "", "aaaaa", "aa"))
    Assert(CheckInvalid(a, "a{5,2}", ""))

    // ECMA-262 RepeatMatcher: /(a*)*/ on "" keeps group 1 undefined, not "".
    re1 := Compile(a, "(a*)*", "").Must()
    m1 := re1.Exec(a, "", 0).Must().Must()
    Assert(m1.start == 0 && m1.end == 0 && m1.Group(1).IsNone())

    // On "a", /(a*)*/ stops before zero-width 2nd iteration so group 1 stays "a".
    m2 := re1.Exec(a, "a", 0).Must().Must()
    Assert(m2.start == 0 && m2.end == 1 && m2.Group(1).Must().end == 1)

    // Capture groups strictly inside a quantifier reset on every new iteration.
    re3 := Compile(a, "(?:(a)|(b))*", "").Must()
    m3 := re3.Exec(a, "ab", 0).Must().Must()
    Assert(m3.Group(1).IsNone())
    Assert(m3.Group(2).Must().start == 1 && m3.Group(2).Must().end == 2)

    // /(a?)+/ on "" enforces min=1 first iteration, setting group 1 = "".
    re4 := Compile(a, "(a?)+", "").Must()
    m4 := re4.Exec(a, "", 0).Must().Must()
    Assert(m4.Group(1).Must().start == 0 && m4.Group(1).Must().end == 0)
}

test "captures named groups ES2025 branches and backreferences" (sys: &System) {
    a := sys.arena
    re := Compile(a, "(?<year>\\d{4})-(?<month>\\d{2})", "d").Must()
    m := re.Exec(a, "date: 2026-12!", 0).Must().Must()
    Assert(m.start == 6 && m.end == 13)
    Assert(m.Named("year").Must().start == 6 && m.Named("year").Must().end == 10)
    Assert(m.Named("month").Must().start == 11 && m.Named("month").Must().end == 13)

    // Duplicate named capture across separate '|' branches is allowed (ES2025).
    Assert(CheckMatchStr(a, "(?:(?<x>a)|(?<x>b))\\k<x>", "", "bb", "bb"))
    Assert(CheckMatchStr(a, "(?:(?<x>a)|(?<x>b))\\k<x>", "", "aa", "aa"))
    Assert(CheckNoMatch(a, "(?:(?<x>a)|(?<x>b))\\k<x>", "", "ab"))
    // Same named capture twice in the same sequential branch is invalid.
    Assert(CheckInvalid(a, "(?<x>a)(?<x>b)", ""))

    // Unmatched capture backreference matches "".
    Assert(CheckMatchStr(a, "^(a)?\\1b$", "", "b", "b"))
    // Case-insensitive backreference.
    Assert(CheckMatchStr(a, "(?<w>[a-z]+)=\\k<w>", "i", "Foo=fOO", "Foo=fOO"))
}

test "lookahead and RTL lookbehind assertions with captures and backrefs" (sys: &System) {
    a := sys.arena
    // Positive & negative lookahead.
    Assert(CheckMatchStr(a, "\\w+(?=\\.mk)", "", "main.mk tests.go", "main"))
    Assert(CheckMatchStr(a, "foo(?!bar)", "", "foobar foobaz", "foo"))

    // Atomic lookaround (ECMA-262): (?=(a|ab))\1$ must NOT match "ab".
    Assert(CheckNoMatch(a, "(?=(a|ab))\\1$", "", "ab"))
    Assert(CheckMatchStr(a, "(?=(a|ab))\\1b", "", "ab", "ab"))

    // Variable-length lookbehind and negative lookbehind.
    Assert(CheckMatchStr(a, "(?<=\\$\\d+)\\s*USD", "", "$123 USD", " USD"))
    Assert(CheckNoMatch(a, "(?<!un)known", "", "unknown"))
    Assert(CheckMatchStr(a, "(?<!un)known", "", "known", "known"))

    // Lookbehind capture ordering & right-to-left backreference.
    re_lb := Compile(a, "(?<=(a)(b))c", "").Must()
    m_lb := re_lb.Exec(a, "abc", 0).Must().Must()
    Assert(m_lb.Group(1).Must().start == 0 && m_lb.Group(1).Must().end == 1)
    Assert(m_lb.Group(2).Must().start == 1 && m_lb.Group(2).Must().end == 2)

    Assert(CheckMatchStr(a, "(?<=\\k<tag>(?<tag>\\w+))!", "", "abcabc!", "!"))
    Assert(CheckNoMatch(a, "(?<=\\k<tag>(?<tag>\\w+))!", "", "abcdef!"))
}

test "anchors multiline dotall sticky global and inline modifiers" (sys: &System) {
    a := sys.arena
    Assert(CheckMatchStr(a, "^bar$", "m", "foo\nbar\nbaz", "bar"))
    Assert(CheckNoMatch(a, "^bar$", "", "foo\nbar\nbaz"))
    Assert(CheckNoMatch(a, "a.b", "", "a\nb"))
    Assert(CheckMatchStr(a, "a.b", "s", "a\nb", "a\nb"))

    // Sticky matches strictly at start_index.
    re_y := Compile(a, "\\d+", "y").Must()
    Assert(re_y.Exec(a, "abc123", 0).Must().IsNone())
    m_y := re_y.Exec(a, "abc123", 3).Must().Must()
    Assert(m_y.start == 3 && m_y.end == 6 && m_y.next_index == 6)

    // Inline modifier group (?i:...) inside case-sensitive pattern.
    Assert(CheckMatchStr(a, "(?i:abc)def", "", "AbCdef", "AbCdef"))
    Assert(CheckNoMatch(a, "(?i:abc)def", "", "AbCDEF"))
}

test "ignoreCase u vs non-u canonicalization and word boundaries" (sys: &System) {
    a := sys.arena
    // In Unicode i mode: U+017F (long s) and U+212A (Kelvin) match s/k and \b.
    Assert(CheckMatchStr(a, "s", "iu", "\u{017F}", "\u{017F}"))
    Assert(CheckMatchStr(a, "k", "iu", "\u{212A}", "\u{212A}"))
    Assert(CheckMatchStr(a, "\\b\\w\\b", "iu", "\u{017F}", "\u{017F}"))
    // In non-Unicode i mode: U+017F and U+212A do NOT fold to ASCII 's'/'k'.
    Assert(CheckNoMatch(a, "s", "i", "\u{017F}"))
    Assert(CheckNoMatch(a, "k", "i", "\u{212A}"))
    // Deseret supplementary letters fold in iu mode.
    Assert(CheckMatchStr(a, "\\u{10400}", "iu", "\u{10428}", "\u{10428}"))
}

test "UTF-16 surrogate pairs lone surrogates and WTF-8 byte offsets" (sys: &System) {
    a := sys.arena
    w_emoji := wtf8.Wtf8.FromStr("a😀b")
    re_u := Compile(a, ".", "gu").Must()
    ms := re_u.ExecAllWtf8(a, w_emoji, DefaultStepBudget).Must()
    Assert(ms.Len() == 3)
    Assert(ms[0].start == 0 && ms[0].end == 1 && ms[0].byte_start == 0 && ms[0].byte_end == 1)
    Assert(ms[1].start == 1 && ms[1].end == 3 && ms[1].byte_start == 1 && ms[1].byte_end == 5)
    Assert(ms[2].start == 3 && ms[2].end == 4 && ms[2].byte_start == 5 && ms[2].byte_end == 6)

    // Empty global match advances past surrogate pairs (+2) in u/v mode.
    re_empty := Compile(a, "", "gu").Must()
    ms_e := re_empty.ExecAllWtf8(a, wtf8.Wtf8.FromStr("😀a"), DefaultStepBudget).Must()
    Assert(ms_e.Len() == 3)
    Assert(ms_e[0].start == 0 && ms_e[1].start == 2 && ms_e[2].start == 3)

    // Trailing surrogate alone does not match inside paired surrogate under u mode,
    // while lone surrogate in raw UTF-16 / Wtf8 does match.
    var paired: [2]u16 = [0xD83D, 0xDE00]
    re_de00 := Compile(a, "\\uDE00", "u").Must()
    Assert(!re_de00.TestUtf16(a, &paired, 0).Must())

    var lone: [2]u16 = [0xD800, u16(b'x')]
    w_lone := wtf8.FromUtf16(a, &lone).Must()
    re_surr := Compile(a, "\\p{Surrogate}x", "u").Must()
    m_surr := re_surr.ExecWtf8(a, w_lone, 0).Must().Must()
    Assert(m_surr.start == 0 && m_surr.end == 2)
}

test "Unicode property escapes and ES2024 v unicodeSets mode" (sys: &System) {
    a := sys.arena
    Assert(CheckMatchStr(a, "\\p{Script=Greek}+", "u", "abc Ωmega", "Ω"))
    Assert(CheckMatchStr(a, "[a-z--[aeiou]]+", "v", "aeibcd!", "bcd"))
    Assert(CheckMatchStr(a, "[[a-z]&&\\p{ASCII_Hex_Digit}]+", "v", "xyzdeadbeef!", "deadbeef"))
    Assert(CheckMatchStr(a, "[\\p{Letter}&&\\p{sc=Greek}]+", "v", "αβγ123", "αβγ"))

    // ES2024 v-mode string disjunction \q{...} longest-first + backtracking.
    Assert(CheckMatchStr(a, "[\\q{a|ab}]b", "v", "ab", "ab"))
    Assert(CheckInvalid(a, "[^\\q{ab}]", "v"))
    Assert(CheckInvalid(a, "[a&&b--c]", "v"))
    Assert(CheckInvalid(a, "[a!!b]", "v"))
    // \P{Ll} in iv vs iu: ES2024 v folds before negation so \P{Ll} matches neither a nor A!
    Assert(CheckNoMatch(a, "\\P{Ll}", "iv", "A"))
    Assert(CheckMatchStr(a, "\\P{Ll}", "iu", "a", "a"))

    // ES2024 string properties (Basic_Emoji, Emoji_Keycap_Sequence, Flag, ZWJ).
    Assert(CheckMatchStr(a, "\\p{Emoji_Keycap_Sequence}", "v", "x1\u{FE0F}\u{20E3}y", "1\u{FE0F}\u{20E3}"))
    Assert(CheckMatchStr(a, "\\p{Basic_Emoji}", "v", "hi 😀!", "😀"))
    Assert(CheckInvalid(a, "[^\\p{Basic_Emoji}]", "v"))
}

test "backtracking step budget prevents catastrophic ReDoS hang" (sys: &System) {
    a := sys.arena
    re := Compile(a, "^(a+)+$", "").Must()
    // 26 'a's followed by 'X' causes exponential backtracking -> aborted cleanly by budget.
    var hit_budget := false
    _ = re.ExecWithBudget(a, "aaaaaaaaaaaaaaaaaaaaaaaaaaX", 0, 5000) else err {
        match err {
            StepBudgetExceeded { hit_budget = true }
            _ {}
        }
    }
    Assert(hit_budget)

    // Matching input completes well within budget.
    m := re.ExecWithBudget(a, "aaaaaaaa", 0, 5000).Must().Must()
    Assert(m.start == 0 && m.end == 8 && m.steps_used > 0 && m.steps_used <= 5000)
}
