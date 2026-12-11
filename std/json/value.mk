// Why: std.json reads JSON two ways, straight into typed values (Decoder,
// gen json.Codec) and into a tree (ParseDom); both need one set of errors,
// and the tree needs one data model that ParseDom fills, Format writes and
// gen json.DomCodec reads, without copying the parsed text.
//
// What: the errors Syntax, Mismatch, Depth, DuplicateKey, TooManyKeys and
// UnknownKey, the Error set, the interfaces Json and Decode, DomValue (the
// JSON tree), DomMember, and DomValue's accessors Get, Int, Float, F32 and
// Str.
//
// How: a DomValue is a tree in the caller's arena. Its strings are views:
// Text and Number hold slices of the parsed text unless the string held an
// escape, in which case Text holds the decoded copy in the arena. Numbers
// stay text (RFC 8259 section 6 allows any precision), so ParseDom never
// rounds and the accessors decide how to read a number. No unsafe, so
// std.json is not in std/pkg.mk's unsafe_modules.

/// The text is not RFC 8259 JSON; offset is the first byte that cannot
/// continue it (the text's length when it ends too soon).
export error Syntax(offset: int)

/// A value does not have the shape the reader asks for: a string where an
/// integer is read, an integer out of the type's range, a missing field.
/// Offset is the first byte of that value in the text (of the object, for a
/// missing field), or -1 from FromDom, since a DomValue keeps no offsets.
export error Mismatch(offset: int)

/// The text nests arrays and objects deeper than the limit (MaxDepth, or
/// DecodeOptions.max_depth); offset is the opening bracket past it.
export error Depth(offset: int)

/// An object holds one key twice while DecodeOptions.reject_duplicate_keys
/// is set; offset is the opening quote of the second.
export error DuplicateKey(offset: int)

/// An object holds more keys than DecodeOptions.max_keys; offset is the
/// opening quote of the first key past the limit.
export error TooManyKeys(offset: int)

/// An object being read into a struct holds a key the struct does not
/// declare while DecodeOptions.reject_unknown_keys is set; offset is the
/// key's opening quote.
export error UnknownKey(offset: int)

/// Every way the readers of std.json fail. They take a str, which is valid
/// UTF-8, so the set has no Utf8Error; every reader but ParseDomWtf8
/// refuses an escape that decodes to a lone surrogate with Syntax at the
/// escape, and ParseDomWtf8 keeps it.
export open type Error = Syntax | Mismatch | Depth | DuplicateKey | TooManyKeys | UnknownKey | OutOfMemory

/// Json is what gen json.Codec(T) implements: FormatJson writes T as compact
/// JSON, so generic code can encode any codec type.
export interface Json {
    FormatJson(&self, w: mut Writer): WriteError!void
}

/// Decode is how a type reads itself from a Decoder: DecodeJson reads one
/// JSON value at d into a T in a, leaving d just after it. gen json.Codec(T)
/// implements it, and a type with a JSON shape no codec writes (a string or
/// an array, say) implements it by hand; a codec type's field of either
/// kind is read through it, so the two compose. A DecodeJson copies what
/// it keeps into a, so its result borrows a alone.
export interface Decode {
    DecodeJson(a: &Arena, d: mut Decoder): Error!Self from a
}

/// A JSON value, a tree in the caller's arena. Number keeps its text, and
/// Text is a view of the parsed text unless the string held an escape. A
/// DomValue formats as compact JSON, so `{v}` in a Print writes it; a
/// Number whose text is not a JSON number fails with WriteError.
export enum DomValue {
    /// null.
    Null
    /// true or false.
    Bool(b: bool)
    /// A number, kept as its text.
    Number(text: str)
    /// A string, its escapes decoded.
    Text(s: str)
    /// An array of values.
    Array(items: List[DomValue])
    /// An object's members.
    Object(members: List[DomMember])
}

/// One member of an Object: its key and its value.
export struct DomMember {
    /// The member's key.
    export key: str
    /// The member's value.
    export value: DomValue
}

/// Get is the value of the last member named key, when self is an Object;
/// none when there is no such member or self is not an Object. RFC 8259
/// leaves duplicate names to the reader; here the last one wins.
/// O(members), a scan from the end; allocates nothing.
export DomValue.Get(&self, key: str): ?&DomValue {
    match self {
        .Object(members) {
            ms := members.Items()
            var i := ms.Len()
            for i > 0 {
                i -= 1
                if ms[i].key == key {
                    return some(&ms[i].value)
                }
            }
            return none
        }
        _ {
            return none
        }
    }
}

/// Int is a Number whose text is an integer (no fraction or exponent) that
/// fits i64: "1.0" and "1e2" give none. None for any other variant.
/// O(text); allocates nothing.
export DomValue.Int(&self): ?i64 {
    return match self {
        .Number(text) {
            n := text.ParseInt() else { return none }
            some(n)
        }
        _ { none }
    }
}

/// Float is a Number's value as the nearest f64, correctly rounded; a
/// magnitude past f64's range gives none, a total underflow a zero with the
/// sign. None for any other variant. O(text); allocates nothing.
export DomValue.Float(&self): ?f64 {
    return match self {
        .Number(text) {
            x := text.ParseFloat() else { return none }
            some(x)
        }
        _ { none }
    }
}

/// F32 is a Number's value as the nearest f32, correctly rounded from the
/// text itself (not from the nearest f64, which would round twice); a
/// magnitude past f32's range gives none. None for any other variant.
/// O(text) almost always; allocates nothing.
export DomValue.F32(&self): ?f32 {
    return match self {
        .Number(text) { NearestF32(*text) }
        _ { none }
    }
}

/// Str is a Text's string, a view of the parsed text or of the arena; none
/// for any other variant. O(1); allocates nothing.
export DomValue.Str(&self): ?str {
    return match self {
        .Text(s) { some(*s) }
        _ { none }
    }
}
