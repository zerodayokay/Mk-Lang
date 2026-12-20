// Why: a recorder label can be constrained in bytes on one system and
// in UTF-16 units on another. Keep malformed input out of both.
// What: inspect a hexadecimal UTF-8 label and describe the last path part.
// How: compare byte and string scans with a scalar count. Look up the
// Unicode properties of the leaf in the version shipped with this Mk.

import std.encoding
import std.simd
import std.text

Label(sys: &System, a: &Arena): Problem!void {
    if sys.args.Len() != 3 { fail Invalid }
    var raw: [512]u8 = [0; 512]
    n := try Hex(sys.args[2], mut raw)
    bytes := raw[..n]
    if !simd.ValidWtf8(bytes) { fail Invalid }
    s := encoding.Utf8.DecodeStrict(a, bytes) else fail Invalid
    normalized := s.AsBytes()
    slash := simd.LastIndexByte(normalized, b'/')
    start := if offset := slash { offset + 1 } else { 0 }
    if start == normalized.Len() { fail Invalid }
    leaf := str.From(normalized[start..]).Must()
    var letters := 0
    var numbers := 0
    var latin := 0
    var shared := 0
    var units := 0
    for c in leaf.Scalars() {
        if text.Has(c, text.Property.Alphabetic) { letters += 1 }
        if text.CategoryOf(c) == text.Category.DecimalNumber { numbers += 1 }
        if text.ScriptOf(c) == text.Script.Latin { latin += 1 }
        if text.ScriptExtensions(c).Len() > 1 { shared += 1 }
        units += if u32(c) >= 65536 { 2 } else { 1 }
    }
    if simd.Utf16Len(leaf) != units || simd.Utf16LenBytes(leaf.AsBytes()) != units { fail Inconsistent }
    try sys.Print(
        "unicode {version} bytes {size} units {units} ascii {plain}\n",
        (
            version: text.UnicodeVersion(),
            size: leaf.Len(),
            units,
            plain: simd.IsAscii(leaf.AsBytes()),
        ),
    )
    try sys.Print(
        "letters {letters} decimal {numbers} latin {latin} shared {shared}\n",
        (letters, numbers, latin, shared),
    )
}
