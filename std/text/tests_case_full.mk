// Why: full Unicode 18.0.0 SpecialCasing expansions, Greek Final_Sigma,
// and Lithuanian/Turkish/Azeri locales must work consistently inside std.text.
//
// What: unit tests for ToUpperFull, ToLowerFull, ToUpperLocale, and
// ToLowerLocale covering multi-codepoint casings, Final_Sigma boundaries,
// combining mark interactions, and all four CaseLocale variants.
//
// How: exercises representative strings from UCD 18.0.0 SpecialCasing.txt
// including U+1DF95, sharp-s variants, precomposed Greek, dotted/dotless I,
// and soft-dotted letters inside standard Arena-backed std.text tests.

test "ToUpperFull multi-codepoint expansions" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    Assert(try ToUpperFull(&ar, "") == "")
    Assert(try ToUpperFull(&ar, "hello ASCII 123!") == "HELLO ASCII 123!")
    Assert(try ToUpperFull(&ar, "gro\u{DF}") == "GROSS")
    Assert(try ToUpperFull(&ar, "\u{1E9E}") == "\u{1E9E}")
    Assert(try ToUpperFull(&ar, "\u{1DF95}") == "SS")
    Assert(try ToUpperFull(
        &ar,
        "\u{FB00}\u{FB01}\u{FB02}\u{FB03}\u{FB04}\u{FB05}\u{FB06}",
    ) == "FFFIFLFFIFFLSTST")
    Assert(try ToUpperFull(&ar, "\u{0587}") == "\u{0535}\u{0552}")
    Assert(try ToUpperFull(&ar, "\u{0390}") == "\u{0399}\u{0308}\u{0301}")
}

test "ToLowerFull SpecialCasing and Final_Sigma" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    Assert(try ToLowerFull(&ar, "") == "")
    Assert(try ToLowerFull(&ar, "HELLO world!") == "hello world!")
    Assert(try ToLowerFull(&ar, "\u{0130}STANBUL") == "i\u{0307}stanbul")

    // Final_Sigma: standalone stays medial sigma; word-final becomes final sigma.
    Assert(try ToLowerFull(&ar, "\u{03A3}") == "\u{03C3}")
    Assert(try ToLowerFull(&ar, "\u{039F}\u{03A3}") == "\u{03BF}\u{03C2}")
    Assert(try ToLowerFull(&ar, "\u{039F}\u{03A3}\u{039F}") == "\u{03BF}\u{03C3}\u{03BF}")
    Assert(try ToLowerFull(&ar, "\u{039F}'\u{03A3}'") == "\u{03BF}'\u{03C2}'")
    Assert(try ToLowerFull(&ar, "\u{039F}\u{03A3}'\u{039F}") == "\u{03BF}\u{03C3}'\u{03BF}")
    // U+02B0 and U+0345 have both Cased and Case_Ignorable; Unicode Table 3-17
    // skips Case_Ignorable before testing Cased (possessive Case_Ignorable*).
    Assert(try ToLowerFull(&ar, "\u{039F}\u{03A3}\u{02B0}") == "\u{03BF}\u{03C2}\u{02B0}")
    Assert(try ToLowerFull(&ar, "\u{02B0}\u{03A3}") == "\u{02B0}\u{03C3}")
    Assert(try ToLowerFull(&ar, "\u{039F}\u{02B0}\u{03A3}") == "\u{03BF}\u{02B0}\u{03C2}")
    Assert(try ToLowerFull(
        &ar,
        "\u{039F}\u{03A3}\u{02B0}\u{039F}",
    ) == "\u{03BF}\u{03C3}\u{02B0}\u{03BF}")
    Assert(try ToLowerFull(&ar, "\u{039F}\u{03A3}\u{0345}") == "\u{03BF}\u{03C2}\u{0345}")
    Assert(try ToLowerFull(&ar, "\u{0345}\u{03A3}") == "\u{0345}\u{03C3}")
    Assert(try ToLowerFull(&ar, "\u{039F}\u{0345}\u{03A3}") == "\u{03BF}\u{0345}\u{03C2}")
    Assert(try ToLowerFull(
        &ar,
        "\u{039F}\u{03A3}\u{0345}\u{039F}",
    ) == "\u{03BF}\u{03C3}\u{0345}\u{03BF}")
}

test "ToUpperLocale and ToLowerLocale for Lithuanian, Turkish, Azeri" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // Lithuanian
    Assert(try ToLowerLocale(
        &ar,
        "I J \u{012E} I\u{0300} J\u{0300} \u{012E}\u{0300}",
        CaseLocale.Lithuanian,
    ) == "i j \u{012F} i\u{0307}\u{0300} j\u{0307}\u{0300} \u{012F}\u{0307}\u{0300}")
    Assert(try ToLowerLocale(
        &ar,
        "\u{00CC}\u{00CD}\u{0128}",
        CaseLocale.Lithuanian,
    ) == "i\u{0307}\u{0300}i\u{0307}\u{0301}i\u{0307}\u{0303}")
    Assert(try ToUpperLocale(
        &ar,
        "i\u{0307} j\u{0307} \u{012F}\u{0307} i\u{0323}\u{0307} a\u{0307}",
        CaseLocale.Lithuanian,
    ) == "I J \u{012E} I\u{0323} A\u{0307}")

    // Turkish and Azeri
    Assert(try ToLowerLocale(
        &ar,
        "\u{0130} I I\u{0307} I\u{0323}\u{0307}",
        CaseLocale.Turkish,
    ) == "i \u{0131} i i\u{0323}")
    Assert(try ToUpperLocale(&ar, "i \u{0131}", CaseLocale.Turkish) == "\u{0130} I")
    Assert(try ToLowerLocale(&ar, "\u{0130} I I\u{0307}", CaseLocale.Azeri) == "i \u{0131} i")
    Assert(try ToUpperLocale(&ar, "i \u{0131}", CaseLocale.Azeri) == "\u{0130} I")
}
