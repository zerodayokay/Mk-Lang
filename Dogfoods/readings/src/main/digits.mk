// Why: the displayed value, the binary sample and an integer-only
// destination can each retain different precision.
// What: inspect decimal digits and compare signed and unsigned encodings.
// How: reject trailing input and nonfinite values. Cross-check the compact
// digit buffer and the tree and streaming conversions of the same token.

import std.math
import std.json

DigitsText(d: &math.Digits): str from d {
    if d.len == 0 { return "0" }
    return str.From(d.digits[..d.len]).Must()
}

Digits(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 4 { fail Invalid }
    places := try Unsigned(args[3])
    parsed := args[2].ParseFloatPrefix()
    if places > 18 || parsed.used == 0 || parsed.used != args[2].Len() || !math.IsFinite(parsed.value) {
        fail Invalid
    }
    x := parsed.value
    compact := math.ShortestDigits(x)
    var buf: [17]u8 = [0; 17]
    directly := math.ShortestDigitsInto(mut buf, x)
    if directly.len != compact.len || directly.exp != compact.exp { fail Inconsistent }
    for i in 0..compact.len {
        if buf[i] != compact.digits[i] { fail Inconsistent }
    }
    rounded := math.ExactDigits(x, Cast[int](places), math.DigitMode.Fraction)
    try sys.Print(
        "negative {neg} shortest {s} exp {exp} rounded {r} exp {e}\n",
        (
            neg: compact.neg,
            s: DigitsText(&compact),
            exp: compact.exp,
            r: DigitsText(&rounded),
            e: rounded.exp,
        ),
    )
}

Convert(sys: &System, a: &Arena): Problem!void {
    args := sys.args
    if args.Len() != 3 { fail Invalid }
    text := args[2]
    var stream := json.Decoder.New(text)
    value := try stream.ReadF64()
    try stream.End()
    tree := try json.ParseDom(a, text)
    single := tree.F32() else fail Invalid
    var other := json.Decoder.New(text)
    if single != (try other.ReadF32()) { fail Inconsistent }
    try other.End()
    try sys.Print(
        "wrapped {signed} {unsigned} saturated {wide} {narrow}\n",
        (signed: math.WrapI32(value), unsigned: math.WrapU32(value),
            wide: math.CastSat[i32](value), narrow: math.CastSatF32[i32](single)),
    )
}
