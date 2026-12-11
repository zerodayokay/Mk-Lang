// Why: most programs read JSON into typed values they know at compile
// time. Building a DomValue tree first and walking it allocates a List per
// array and object and keeps every value alive, when one pass over the
// text could fill the typed fields directly.
//
// What: DecodeOptions (Default), Kind, Decoder (New, With, Offset, Peek,
// End, the readers ReadNull, TryNull, ReadBool, ReadI64, ReadU64,
// ReadIntRange, ReadUintRange, ReadF64, ReadF32, ReadNumber, ReadStr and
// ReadStrBorrowed, the object and array cursors BeginObject, NextKey,
// Repeated, SkipUnknown, BeginArray and NextElem, and Mismatched), and the
// cursor records ObjectCursor and ArrayCursor. SkipValue and the key
// tracking are decode_skip.mk's.
//
// How: a Decoder is a position in the text and the depth of the arrays and
// objects open around it. Each reader skips whitespace, reads one value
// with the scanners ParseDom uses (NextSpecial, ScanNumber, EscapeLen,
// Unescape, parse.mk), and leaves the position just after it, so the
// grammar, the errors and their offsets are ParseDom's. A key or a string
// with no escape is a slice of the text, matched or copied as it is; one
// with an escape is decoded once into the arena. Nothing else allocates: a
// number is read from its bytes, and a skipped value is only scanned. A
// reader that finds a value of another kind first checks that value's
// grammar (Mismatched), so a text that is not JSON fails with Syntax as
// ParseDom fails, and a JSON value of the wrong kind with Mismatch at its
// first byte; while the options check keys, that skip cannot (it does not
// allocate), so the decoder goes back to the value, for SkipValue. Integers are read exactly: a fraction, an exponent, a
// magnitude past the type's range, or a minus sign on an unsigned type is
// Mismatch, never a rounding.

import std.coll

// InlineKeys is how many unknown keys a Decoder remembers in its own
// storage, across every object open at once, for duplicate checks; past
// it, or for an escaped key longer than InlineEscapedKey, an object's keys
// move to a set in the arena. At most 64, the bits of Decoder.escaped.
const InlineKeys = 32

// InlineEscapedKey is the longest key that held an escape, in bytes of the
// text between its quotes, that the inline store keeps: such a key is
// decoded again, into a stack buffer of this size, each time it is
// compared.
const InlineEscapedKey = 64

/// How a Decoder reads: the limits it enforces and what it refuses.
/// Default is RFC 8259's reading: any number of keys, a repeated key read
/// again (the last one wins), unknown keys skipped, MaxDepth levels.
export struct DecodeOptions {
    /// The deepest nesting of arrays and objects read or skipped: past it
    /// is Depth at the opening bracket. At most MaxDepth: a larger value
    /// reads as MaxDepth, a negative one as 0.
    export max_depth: int
    /// The most keys one object may hold, any object at any depth, skipped
    /// ones included: the key past it is TooManyKeys at its opening quote,
    /// before the key is read. 0 (or less) is no limit.
    export max_keys: int
    /// Refuse an object that holds one key twice, compared after escapes
    /// are decoded ("ab" is "ab"): DuplicateKey at the second. It
    /// covers every object read into a struct and every object inside a
    /// skipped value. The check costs one scan of the keys seen so far up
    /// to 32 unknown keys (an escaped one up to 64 bytes long), then
    /// O(log k) per key in a set in the arena.
    export reject_duplicate_keys: bool
    /// Refuse a key that the struct being read does not declare:
    /// UnknownKey at its opening quote. Objects inside a skipped value have
    /// no declared keys and are not checked.
    export reject_unknown_keys: bool
}

/// The default options: max_depth MaxDepth, no key limit, duplicate and
/// unknown keys allowed. O(1).
export nosuspend noalloc DecodeOptions.Default(): DecodeOptions {
    return DecodeOptions(max_depth: MaxDepth, max_keys: 0, reject_duplicate_keys: false, reject_unknown_keys: false)
}

/// The kind of a JSON value, by its first byte (Peek).
export enum Kind {
    /// null.
    Null
    /// true or false.
    Bool
    /// A number.
    Number
    /// A string.
    String
    /// An array.
    Array
    /// An object.
    Object
}

// KeySpan is an unknown key a Decoder remembers: the bytes text[start..end]
// between its quotes, which are the key itself, or, when its bit of
// Decoder.escaped is set, hold an escape and decode to it.
struct KeySpan {
    start: int
    end: int
}

/// A reader of one JSON text, value by value, with no tree: each read
/// takes the value at the decoder's position and moves past it. A Decoder
/// views its text, so the text must outlive it; what the readers copy
/// lives in the arena they are given.
export view struct Decoder {
    text: str
    i: int
    depth: int
    max_depth: int
    max_keys: int
    reject_dup: bool
    reject_unknown: bool
    nspans: int
    spans: [InlineKeys]KeySpan
    escaped: u64
}

/// An object a Decoder is reading, from BeginObject until NextKey gives
/// none: where it opened, how many keys it has had, where its last key's
/// quotes are, and, while duplicate keys are refused, the unknown keys
/// SkipUnknown has seen in it.
export view struct ObjectCursor {
    open: int
    count: int
    base: int
    key: int
    key_end: int
    spilled: bool
    spill: coll.BTreeSet[str]
}

/// An array a Decoder is reading, from BeginArray until NextElem gives
/// false.
export struct ArrayCursor {
    open: int
    count: int
}

/// A decoder at the start of text with the default options. O(1);
/// allocates nothing.
export nosuspend noalloc Decoder.New(text: str): Decoder from text {
    return Decoder.With(text, DecodeOptions.Default())
}

/// A decoder at the start of text with opts. O(1); allocates nothing.
export nosuspend noalloc Decoder.With(text: str, opts: DecodeOptions): Decoder from text {
    md := if opts.max_depth > MaxDepth { MaxDepth } else if opts.max_depth < 0 { 0 } else { opts.max_depth }
    mk := if opts.max_keys < 0 { 0 } else { opts.max_keys }
    return Decoder(
        text: text,
        i: 0,
        depth: 0,
        max_depth: md,
        max_keys: mk,
        reject_dup: opts.reject_duplicate_keys,
        reject_unknown: opts.reject_unknown_keys,
        nspans: 0,
        spans: [KeySpan(start: 0, end: 0); InlineKeys],
        escaped: 0,
    )
}

/// The byte offset in the text where the next read starts (before any
/// whitespace). O(1).
export nosuspend noalloc Decoder.Offset(&self): int {
    return self.i
}

/// The kind of the next value, by its first byte, after skipping
/// whitespace; nothing of the value is read. Syntax at a byte no value
/// starts with, or at the text's end. O(whitespace); allocates nothing.
export Decoder.Peek(mut self): Syntax!Kind {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i >= b.Len() {
        fail Syntax(offset: i)
    }
    c := b[i]
    if c == 0x22 {
        return Kind.String
    }
    if c == 0x7B {
        return Kind.Object
    }
    if c == 0x5B {
        return Kind.Array
    }
    if c == 0x2D || (c -% 0x30) < 10 {
        return Kind.Number
    }
    if c == 0x74 || c == 0x66 {
        return Kind.Bool
    }
    if c == 0x6E {
        return Kind.Null
    }
    fail Syntax(offset: i)
}

/// Checks that only whitespace follows: the end of a text that held one
/// value. Syntax at the first other byte. O(whitespace).
export Decoder.End(mut self): Syntax!void {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i != b.Len() {
        fail Syntax(offset: i)
    }
}

/// The error for the value at the decoder when it has the wrong kind for
/// the read: the value is skipped (grammar and depth checked, nothing
/// else), and the result is its Syntax or Depth when it is not valid JSON,
/// else Mismatch at its first byte. With the default options the decoder
/// is then past the value. While keys are checked (reject_duplicate_keys
/// or max_keys), which this skip does not do, the decoder is back at the
/// value's first byte: a reader that recovers from the Mismatch must call
/// SkipValue, which checks them, before it reads on. A reader ends with
/// `fail d.Mismatched()`. O(value); allocates nothing.
export Decoder.Mismatched(mut self): Error {
    b := self.text.AsBytes()
    at := SkipWs(b, self.i)
    self.i = at
    self.SkipFast() else err {
        return err
    }
    if self.KeysChecked() {
        self.i = at
    }
    return Mismatch(offset: at)
}

// KeysChecked is whether the options check the keys of every object,
// skipped ones included (reject_duplicate_keys or max_keys), which
// SkipFast does not do.
Decoder.KeysChecked(&self): bool {
    return self.reject_dup || self.max_keys > 0
}

// NumberMismatch is the Mismatch for the number text[at..end] that a reader
// cannot take: the decoder is after the number, or at it while keys are
// checked, where Mismatched leaves a value.
Decoder.NumberMismatch(mut self, at: int, end: int): Error {
    self.i = if self.KeysChecked() { at } else { end }
    return Mismatch(offset: at)
}

/// Reads null. Mismatched for any other value. O(1).
export Decoder.ReadNull(mut self): Error!void {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && b[i] == 0x6E {
        self.i = try Word(b, i, "null")
        return
    }
    fail self.Mismatched()
}

/// Reads null and gives true when the next value is null; gives false and
/// reads nothing of any other value. Syntax when the text has "n" there but
/// not "null". O(1).
export Decoder.TryNull(mut self): Syntax!bool {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && b[i] == 0x6E {
        self.i = try Word(b, i, "null")
        return true
    }
    return false
}

/// Reads true or false. Mismatched for any other value. O(1).
export Decoder.ReadBool(mut self): Error!bool {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() {
        if b[i] == 0x74 {
            self.i = try Word(b, i, "true")
            return true
        }
        if b[i] == 0x66 {
            self.i = try Word(b, i, "false")
            return false
        }
    }
    fail self.Mismatched()
}

/// Reads an integer in lo..=hi exactly: a number with a fraction or an
/// exponent ("1.0", "1e2"), or out of the range, is Mismatch at its first
/// byte, with the decoder after it (at it while keys are checked, as
/// Mismatched leaves it). A number ends where the JSON grammar ends it, so
/// "01" reads 0 and leaves the decoder at the "1", which the next read (or
/// End) refuses with Syntax; a text that is no number at all ("+1", "1.")
/// is Syntax here. Mismatched for any other value. O(digits); allocates
/// nothing.
export Decoder.ReadIntRange(mut self, lo: i64, hi: i64): Error!i64 {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && (b[i] == 0x2D || (b[i] -% 0x30) < 10) {
        s := try ScanInt(b, i)
        if s.fits {
            if v := SignedOf(&s) {
                if v >= lo && v <= hi {
                    self.i = s.end
                    return v
                }
            }
        }
        fail self.NumberMismatch(i, s.end)
    }
    fail self.Mismatched()
}

/// Reads an unsigned integer at most hi exactly: a minus sign (even "-0"),
/// a fraction, an exponent or a value past hi is Mismatch at the number's
/// first byte, with the decoder after it (at it while keys are checked).
/// Text past a number's grammar is ReadIntRange's: "01" reads 0, "+1" is
/// Syntax. Mismatched for any other value. O(digits); allocates nothing.
export Decoder.ReadUintRange(mut self, hi: u64): Error!u64 {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && (b[i] == 0x2D || (b[i] -% 0x30) < 10) {
        s := try ScanInt(b, i)
        if s.fits && !s.neg && s.mag <= hi {
            self.i = s.end
            return s.mag
        }
        fail self.NumberMismatch(i, s.end)
    }
    fail self.Mismatched()
}

/// Reads an i64 exactly, as ReadIntRange over all of i64. O(digits).
export Decoder.ReadI64(mut self): Error!i64 {
    return try self.ReadIntRange(Cast[i64](0) - Cast[i64](I64MinMagnitude - 1) - 1, Cast[i64](I64MinMagnitude - 1))
}

/// Reads a u64 exactly, as ReadUintRange over all of u64. O(digits).
export Decoder.ReadU64(mut self): Error!u64 {
    return try self.ReadUintRange(U64MaxDiv10 * 10 + U64MaxLastDigit)
}

/// Reads a number's text as it is written, a view of the decoder's text,
/// for a reader that keeps the precision (a big integer, a decimal).
/// Mismatched for any other value. O(digits); allocates nothing.
export Decoder.ReadNumber(mut self): Error!str from self.text {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && (b[i] == 0x2D || (b[i] -% 0x30) < 10) {
        e := try ScanNumber(b, i)
        self.i = e
        return self.text[i..e]
    }
    fail self.Mismatched()
}

/// Reads a number as the nearest f64, correctly rounded; a magnitude past
/// f64's range is Mismatch at its first byte, with the decoder after it (at
/// it while keys are checked). Mismatched for any other value. O(digits);
/// allocates nothing.
export Decoder.ReadF64(mut self): Error!f64 {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && (b[i] == 0x2D || (b[i] -% 0x30) < 10) {
        e := try ScanNumber(b, i)
        x := self.text[i..e].ParseFloat() else {
            fail self.NumberMismatch(i, e)
        }
        self.i = e
        return x
    }
    fail self.Mismatched()
}

/// Reads a number as the nearest f32, correctly rounded from the text (as
/// DomValue.F32); a magnitude past f32's range is Mismatch at its first
/// byte, with the decoder after it (at it while keys are checked).
/// Mismatched for any other value. O(digits) almost always; allocates
/// nothing.
export Decoder.ReadF32(mut self): Error!f32 {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && (b[i] == 0x2D || (b[i] -% 0x30) < 10) {
        e := try ScanNumber(b, i)
        x := NearestF32(self.text[i..e]) else {
            fail self.NumberMismatch(i, e)
        }
        self.i = e
        return x
    }
    fail self.Mismatched()
}

/// Reads a string into a: one exact allocation, the text's bytes copied or
/// its escapes decoded, so the result borrows a alone. An escape of a lone
/// surrogate is Syntax at its backslash, as in ParseDom. Mismatched for
/// any other value. O(string); allocates the string in a.
export Decoder.ReadStr(mut self, a: &Arena): Error!str from a {
    b := self.text.AsBytes()
    n := b.Len()
    i := SkipWs(b, self.i)
    self.i = i
    if i < n && b[i] == 0x22 {
        j := NextSpecial(self.text, i + 1)
        if j >= n {
            fail Syntax(offset: n)
        }
        c := b[j]
        if c == 0x22 {
            s := try a.Dup(self.text[i + 1..j])
            self.i = j + 1
            return s
        }
        if c == 0x5C {
            var p := Cursor(i: 0, depth: 0)
            s := try Unescape(a, self.text, i + 1, j, mut p)
            self.i = p.i
            return s
        }
        fail Syntax(offset: j)
    }
    fail self.Mismatched()
}

/// Reads a string without copying it when it holds no escape: then the
/// result is a view of the decoder's text; one with an escape is decoded
/// into a. Errors as ReadStr. O(string); allocates only for an escaped
/// string.
export Decoder.ReadStrBorrowed(mut self, a: &Arena): Error!str from a, self.text {
    b := self.text.AsBytes()
    n := b.Len()
    i := SkipWs(b, self.i)
    self.i = i
    if i < n && b[i] == 0x22 {
        j := NextSpecial(self.text, i + 1)
        if j >= n {
            fail Syntax(offset: n)
        }
        c := b[j]
        if c == 0x22 {
            self.i = j + 1
            return self.text[i + 1..j]
        }
        if c == 0x5C {
            var p := Cursor(i: 0, depth: 0)
            s := try Unescape(a, self.text, i + 1, j, mut p)
            self.i = p.i
            return s
        }
        fail Syntax(offset: j)
    }
    fail self.Mismatched()
}

/// Opens the object at the decoder: read its keys with NextKey until it
/// gives none, each key's value with a reader. Depth at the '{' past the
/// limit; Mismatched for any other value. O(whitespace); allocates
/// nothing.
export Decoder.BeginObject(mut self, a: &Arena): Error!ObjectCursor from a {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && b[i] == 0x7B {
        if self.depth >= self.max_depth {
            fail Depth(offset: i)
        }
        self.depth += 1
        self.i = i + 1
        return ObjectCursor(open: i, count: 0, base: self.nspans, key: i, key_end: i, spilled: false, spill: coll.BTreeSet[str].New(a))
    }
    fail self.Mismatched()
}

/// The next key of the object o, with the ':' after it read, so the
/// decoder is at the key's value; none, with the '}' read, when the object
/// ends. The key is a view of the text unless it held an escape, which is
/// decoded into a. Syntax at a missing ',' ':' or '"', a trailing comma, or
/// the text's end; TooManyKeys past DecodeOptions.max_keys, before the key
/// is read. Every value must be read (or skipped) before the next call.
/// O(key); allocates only for an escaped key.
export Decoder.NextKey(mut self, a: &Arena, o: mut ObjectCursor): Error!?str from a, self.text {
    b := self.text.AsBytes()
    n := b.Len()
    var i := SkipWs(b, self.i)
    if i >= n {
        fail Syntax(offset: n)
    }
    if o.count > 0 {
        if b[i] == 0x2C {
            i = SkipWs(b, i + 1)
            if i >= n {
                fail Syntax(offset: n)
            }
            if b[i] != 0x22 {
                fail Syntax(offset: i)
            }
        } else if b[i] != 0x7D {
            fail Syntax(offset: i)
        }
    }
    if b[i] == 0x7D {
        self.i = i + 1
        self.depth -= 1
        self.nspans = o.base
        return none
    }
    if b[i] != 0x22 {
        fail Syntax(offset: i)
    }
    o.count += 1
    if self.max_keys > 0 && o.count > self.max_keys {
        fail TooManyKeys(offset: i)
    }
    o.key = i
    j := NextSpecial(self.text, i + 1)
    if j >= n {
        fail Syntax(offset: n)
    }
    var key := ""
    var after := 0
    c := b[j]
    if c == 0x22 {
        key = self.text[i + 1..j]
        after = j + 1
    } else if c == 0x5C {
        var p := Cursor(i: 0, depth: 0)
        key = try Unescape(a, self.text, i + 1, j, mut p)
        after = p.i
    } else {
        fail Syntax(offset: j)
    }
    o.key_end = after - 1
    k := SkipWs(b, after)
    if k >= n {
        fail Syntax(offset: n)
    }
    if b[k] != 0x3A {
        fail Syntax(offset: k)
    }
    self.i = k + 1
    return some(key)
}

/// What a reader does on a key of o it has read before: DuplicateKey at the
/// key's opening quote while duplicate keys are refused, else nothing (the
/// reader then reads the value again, and the last one wins). O(1).
export Decoder.Repeated(&self, o: &ObjectCursor): DuplicateKey!void {
    if self.reject_dup {
        fail DuplicateKey(offset: o.key)
    }
}

/// Skips the value of a key the reader does not declare: UnknownKey at the
/// key while unknown keys are refused, DuplicateKey at it when it repeats
/// an unknown key of o while duplicates are refused, then SkipValue. key
/// is what NextKey gave. O(value); allocates only as SkipValue and the
/// duplicate check do.
export Decoder.SkipUnknown(mut self, a: &Arena into o, o: mut ObjectCursor, key: str): Error!void {
    if self.reject_unknown {
        fail UnknownKey(offset: o.key)
    }
    if self.reject_dup {
        try self.Track(a, o, key)
    }
    try self.SkipValue(a)
}

/// Opens the array at the decoder: call NextElem before each element, and
/// read the element when it gives true. Depth at the '[' past the limit;
/// Mismatched for any other value. O(whitespace); allocates nothing.
export Decoder.BeginArray(mut self): Error!ArrayCursor {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && b[i] == 0x5B {
        if self.depth >= self.max_depth {
            fail Depth(offset: i)
        }
        self.depth += 1
        self.i = i + 1
        return ArrayCursor(open: i, count: 0)
    }
    fail self.Mismatched()
}

/// True when another element of the array c follows, with the ',' before
/// it read; false, with the ']' read, when the array ends. Syntax at a
/// missing ',', a trailing comma, or the text's end. O(whitespace).
export Decoder.NextElem(mut self, c: mut ArrayCursor): Syntax!bool {
    b := self.text.AsBytes()
    n := b.Len()
    var i := SkipWs(b, self.i)
    if i >= n {
        fail Syntax(offset: n)
    }
    if b[i] == 0x5D {
        self.i = i + 1
        self.depth -= 1
        return false
    }
    if c.count > 0 {
        if b[i] != 0x2C {
            fail Syntax(offset: i)
        }
        i = SkipWs(b, i + 1)
        if i >= n {
            fail Syntax(offset: n)
        }
        if b[i] == 0x5D {
            fail Syntax(offset: i)
        }
    }
    c.count += 1
    self.i = i
    return true
}

/// The offset of the object's '{'. O(1).
export nosuspend noalloc ObjectCursor.Open(&self): int {
    return self.open
}

/// The offset of the opening quote of the key NextKey gave last. O(1).
export ObjectCursor.Key(&self): int {
    return self.key
}

/// How many keys NextKey has given. O(1).
export nosuspend noalloc ObjectCursor.Count(&self): int {
    return self.count
}

/// The offset of the array's '['. O(1).
export nosuspend noalloc ArrayCursor.Open(&self): int {
    return self.open
}

/// How many elements NextElem has announced. O(1).
export nosuspend noalloc ArrayCursor.Count(&self): int {
    return self.count
}
