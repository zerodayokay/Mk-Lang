// Why: a reader skips the values it does not want (unknown keys, ignored
// elements), and an attacker controls them: a skip must check the grammar
// and the depth limit without allocating, and, when the options ask, find
// a repeated key or too many keys in any object inside the skipped value
// in bounded time.
//
// What: Decoder.SkipValue, SkipFast and SkipLimited for allocation-free
// scanning with SkipIter, and SkipStrict for duplicate checks.
// Track checks one object's unknown keys for duplicates with SpanKey and
// SpanIs, which read its inline store. SkipKey and SkipStr scan strings.
//
// How: SkipIter walks a value in a loop. A 64-byte bitset distinguishes
// arrays and objects. SkipLimited supplies one additional key counter per
// level. Both scans validate key strings without retaining decoded text.
// Strings are scanned with NextSpecial and their escapes checked with
// EscapeLen (parse.mk), so the skip refuses exactly what ParseDom refuses.
// SkipStrict runs only when duplicate keys are refused. It reads objects
// with NextKey (which counts the keys) and recurses per level. Its frame
// is small, since the unknown keys of all open
// objects share the Decoder's one inline store. Track checks a key against
// its object's slice of that store (at most InlineKeys keys, each a span of
// the text: compared as raw bytes, or, for a key that held an escape,
// decoded into a stack buffer first, so a few escaped keys cost no
// allocation); when the store is full or an escaped key is longer than
// InlineEscapedKey, the object's keys move to a coll.BTreeSet[str] in the
// arena, O(log k) per key in the worst case whatever the keys are, so an
// attacker who knows the set's order gains nothing (a hash set with a
// fixed function can be made O(k) per key; a keyed one needs a secret from
// an Io, which a pure reader does not have). Closing an object (NextKey
// giving none) drops its slice of the inline store.

import std.simd.kernel

// StackWords holds one bit per level of nesting, MaxDepth levels.
const StackWords = 8

// WordBits is the number of levels one stack word holds.
const WordBits = 64

/// Skips the value at the decoder: its grammar and the depth limit are
/// checked and every object inside it observes max_keys. Counting keys
/// allocates nothing even when a key contains escapes. Rejecting duplicate
/// keys also compares decoded names and may allocate key storage in a.
/// O(value) without duplicate checks, with O(log k) set operations per
/// key past the inline duplicate-check budget.
export Decoder.SkipValue(mut self, a: &Arena): Error!void {
    if self.reject_dup {
        try self.SkipStrict(a)
    } else if self.max_keys > 0 {
        try self.SkipLimited()
    } else {
        try self.SkipFast()
    }
}

// SkipFast skips the value at self.i, checking the grammar and the depth
// limit, with no recursion and no allocation.
Decoder.SkipFast(mut self): Syntax|Depth|TooManyKeys!void {
    var empty: [1]int = [0]
    try self.SkipIter(mut empty[..0])
}

// Key counts need no decoded strings. Reserve counters only in this mode.
Decoder.SkipLimited(mut self): Syntax|Depth|TooManyKeys!void {
    var counts: [MaxDepth]int = [0; MaxDepth]
    try self.SkipIter(mut counts[..])
}

// An empty counts slice requests grammar and depth checks alone, including
// when Mismatched validates a value before rewinding it for recovery.
Decoder.SkipIter(mut self, counts: mut []int): Syntax|Depth|TooManyKeys!void {
    b := self.text.AsBytes()
    n := b.Len()
    base := self.depth
    var objs: [StackWords]u64 = [0; StackWords]
    var i := SkipWs(b, self.i)
    for {
        // A value starts at i.
        if i >= n {
            fail Syntax(offset: n)
        }
        c := b[i]
        if c == 0x7B || c == 0x5B {
            if self.depth >= self.max_depth {
                fail Depth(offset: i)
            }
            lvl := self.depth - base
            bit := Cast[u64](1) << Cast[u64](lvl % WordBits)
            if c == 0x7B {
                objs[lvl / WordBits] = objs[lvl / WordBits] | bit
            } else {
                objs[lvl / WordBits] = objs[lvl / WordBits] & ~bit
            }
            self.depth += 1
            i = SkipWs(b, i + 1)
            close := if c == 0x7B { Cast[u8](0x7D) } else { Cast[u8](0x5D) }
            if i < n && b[i] == close {
                self.depth -= 1
                i += 1
            } else {
                if c == 0x7B {
                    if counts.Len() > 0 {
                        counts[lvl] = 1
                    }
                    i = try self.SkipKey(i)
                }
                continue
            }
        } else if c == 0x22 {
            i = try self.SkipStr(i + 1)
        } else if c == 0x2D || (c -% 0x30) < 10 {
            i = try ScanNumber(b, i)
        } else if c == 0x74 {
            i = try Word(b, i, "true")
        } else if c == 0x66 {
            i = try Word(b, i, "false")
        } else if c == 0x6E {
            i = try Word(b, i, "null")
        } else {
            fail Syntax(offset: i)
        }
        // A value ended at i: close the arrays and objects it ends, or
        // find the next value of the innermost open one.
        var next := false
        for !next {
            if self.depth == base {
                self.i = i
                return
            }
            i = SkipWs(b, i)
            if i >= n {
                fail Syntax(offset: n)
            }
            lvl := self.depth - base - 1
            is_obj := (objs[lvl / WordBits] >> Cast[u64](lvl % WordBits)) & 1 == 1
            d := b[i]
            if d == 0x2C {
                i = SkipWs(b, i + 1)
                if is_obj {
                    if counts.Len() > 0 {
                        // NextKey diagnoses a missing key or a trailing
                        // comma before considering the object budget.
                        if i < n && b[i] == 0x22 && counts[lvl] == self.max_keys {
                            fail TooManyKeys(offset: i)
                        }
                        counts[lvl] += 1
                    }
                    i = try self.SkipKey(i)
                }
                next = true
            } else if (is_obj && d == 0x7D) || (!is_obj && d == 0x5D) {
                self.depth -= 1
                i += 1
            } else {
                fail Syntax(offset: i)
            }
        }
    }
}

// SkipKey reads, at i, a key, the ':' after it and the whitespace after
// that, and returns where the value starts.
Decoder.SkipKey(&self, i: int): Syntax!int {
    b := self.text.AsBytes()
    n := b.Len()
    if i >= n {
        fail Syntax(offset: n)
    }
    if b[i] != 0x22 {
        fail Syntax(offset: i)
    }
    k := SkipWs(b, try self.SkipStr(i + 1))
    if k >= n {
        fail Syntax(offset: n)
    }
    if b[k] != 0x3A {
        fail Syntax(offset: k)
    }
    return SkipWs(b, k + 1)
}

// SkipStr checks the string whose opening quote is just before i, as
// ParseDom's Unescape checks it, and returns the offset after its closing
// quote.
Decoder.SkipStr(&self, i0: int): Syntax!int {
    b := self.text.AsBytes()
    n := b.Len()
    var i := NextSpecial(self.text, i0)
    for {
        if i >= n {
            fail Syntax(offset: n)
        }
        c := b[i]
        if c == 0x22 {
            return i + 1
        }
        if c != 0x5C {
            // NextSpecial stops only at '"', '\' or a control byte.
            fail Syntax(offset: i)
        }
        i = NextSpecial(self.text, i + try EscapeLen(b, i))
    }
}

// SkipStrict skips the value at self.i, reading every object with NextKey
// (which enforces max_keys) and checking its keys with Track while
// duplicates are refused.
Decoder.SkipStrict(mut self, a: &Arena): Error!void {
    b := self.text.AsBytes()
    i := SkipWs(b, self.i)
    self.i = i
    if i < b.Len() && b[i] == 0x7B {
        var o := try self.BeginObject(a)
        for {
            k := try self.NextKey(a, mut o) else {
                return
            }
            try self.Track(a, mut o, k)
            try self.SkipStrict(a)
        }
    }
    if i < b.Len() && b[i] == 0x5B {
        var c := try self.BeginArray()
        for {
            more := try self.NextElem(mut c)
            if !more {
                return
            }
            try self.SkipStrict(a)
        }
    }
    try self.SkipFast()
}

// Track records key, the unknown key NextKey gave last for o, and fails
// with DuplicateKey at it when o has had it before. o's keys stay in the
// decoder's inline store, as spans of the text, while it has room and no
// escaped key is longer than InlineEscapedKey; otherwise they move to o's
// set in a.
Decoder.Track(mut self, a: &Arena into o, o: mut ObjectCursor, key: str): Error!void {
    var buf: [InlineEscapedKey]u8 = [0; InlineEscapedKey]
    start := o.key + 1
    raw := o.key_end - start
    // Every escape is longer than what it decodes to.
    escaped := raw != key.Len()
    if !o.spilled && self.nspans < InlineKeys && (!escaped || raw <= InlineEscapedKey) {
        for k in o.base..self.nspans {
            if try self.SpanIs(k, key, mut buf[..]) {
                fail DuplicateKey(offset: o.key)
            }
        }
        bit := Cast[u64](1) << Cast[u64](self.nspans)
        self.escaped = if escaped { self.escaped | bit } else { self.escaped & ~bit }
        self.spans[self.nspans] = KeySpan(start: start, end: o.key_end)
        self.nspans += 1
        return
    }
    if !o.spilled {
        for k in o.base..self.nspans {
            _ = try o.spill.Add(try a.Dup(try self.SpanKey(k, mut buf[..])))
        }
        self.nspans = o.base
        o.spilled = true
    }
    added := try o.spill.Add(try a.Dup(key))
    if !added {
        fail DuplicateKey(offset: o.key)
    }
}

// SpanKey is the key span k of the inline store holds: a view of the text,
// or, when the span held an escape, its decoding into buf, which is at
// least InlineEscapedKey long. NextKey checked the escapes, so the Syntax
// cannot happen.
Decoder.SpanKey(&self, k: int, buf: mut []u8): Syntax!str from self.text, buf {
    sp := self.spans[k]
    if (self.escaped >> Cast[u64](k)) & 1 == 0 {
        return self.text[sp.start..sp.end]
    }
    dec := kernel.JsonUnescapeStr(buf, self.text, sp.start, NextSpecial(self.text, sp.start), sp.end)
    if !dec.ok {
        fail Syntax(offset: dec.err_off)
    }
    return dec.s
}

// SpanIs is whether span k of the inline store holds key. A span that held
// an escape decodes to fewer bytes than it has, so it is decoded (into buf)
// only for a shorter key.
Decoder.SpanIs(&self, k: int, key: str, buf: mut []u8): Syntax!bool {
    sp := self.spans[k]
    n := sp.end - sp.start
    if (self.escaped >> Cast[u64](k)) & 1 == 0 {
        return n == key.Len() && self.text[sp.start..sp.end] == key
    }
    if key.Len() >= n {
        return false
    }
    decoded := try self.SpanKey(k, buf)
    return decoded == key
}
