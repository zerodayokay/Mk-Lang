// Why: ECMA-402 Intl.Segmenter provides locale-sensitive grapheme, word, and
// sentence segmentation with isWordLike classification and random-access
// containing(index) queries.
//
// What: Granularity, Segment, Segmenter (New, Next, Containing).
//
// How: reuses std.text.Graphemes, std.text.WordBounds, and std.text.SentenceBounds
// (UAX 29 Unicode 18.0.0) and layers longest-match dictionary word splitting
// over unspaced CJK/Thai/Lao/Khmer/Myanmar runs using Provider.segd.

import blob
import std.text

/// Segmentation granularity per ECMA-402 `Intl.Segmenter`.
export enum Granularity {
    Grapheme
    Word
    Sentence
}

/// One segment produced by `Segmenter`.
export plain view struct Segment {
    /// Start UTF-8 byte offset in the input string.
    export index: int
    /// Exclusive end UTF-8 byte offset in the input string.
    export end: int
    /// Slice view of the segment text.
    export segment: str
    /// True for word granularity when the segment contains a letter, digit, or ideograph.
    export is_word_like: bool
}

/// Stateful iterator over grapheme, word, or sentence segments of a UTF-8 string.
export view struct Segmenter {
    prov: &blob.Provider
    granularity: Granularity
    text: str
    pos: int
    graphemes: text.Clusters
    bounds: text.Bounds
    prev_bound: int
    // Active sub-span for dictionary splitting of CJK/SE-Asian runs.
    dict_pos: int
    dict_end: int
}

/// Creates a new `Segmenter` over `input` at the requested `granularity`.
export Segmenter.New(p: &blob.Provider, gran: Granularity, input: str): Segmenter from p, input {
    return Segmenter(
        prov: p,
        granularity: gran,
        text: input,
        graphemes: text.Graphemes(input),
        bounds: match gran {
            .Word { text.WordBounds(input) }
            .Sentence { text.SentenceBounds(input) }
            .Grapheme { text.WordBounds("") }
        },
        prev_bound: -1,
        ..zero
    )
}

// Decodes one UTF-8 scalar at b[i..] and returns (cp, byte_len).
DecodeUtf8(b: []u8, i: int): (cp: u32, width: int) {
    n := b.Len()
    if i >= n {
        return (cp: 0, width: 0)
    }
    b0 := b[i]
    if b0 < 0x80 {
        return (cp: u32(b0), width: 1)
    }
    if (b0 & 0xE0) == 0xC0 && i + 1 < n {
        cp := ((u32(b0) & 0x1F) << 6) | (u32(b[i + 1]) & 0x3F)
        return (cp, width: 2)
    }
    if (b0 & 0xF0) == 0xE0 && i + 2 < n {
        cp := ((u32(b0) & 0x0F) << 12) | ((u32(b[i + 1]) & 0x3F) << 6) | (u32(b[i + 2]) & 0x3F)
        return (cp, width: 3)
    }
    if (b0 & 0xF8) == 0xF0 && i + 3 < n {
        cp := ((u32(b0) & 0x07) << 18) | ((u32(b[i + 1]) & 0x3F) << 12) | ((u32(b[i + 2]) & 0x3F) << 6) | (u32(b[i + 3]) & 0x3F)
        return (cp, width: 4)
    }
    return (cp: 0xFFFD, width: 1)
}

IsCjkOrSeAsian(cp: u32): bool {
    return (cp >= 0x0E00 && cp <= 0x0E7F) || // Thai
        (cp >= 0x0E80 && cp <= 0x0EFF) || // Lao
        (cp >= 0x1000 && cp <= 0x109F) || // Myanmar
        (cp >= 0x1780 && cp <= 0x17FF) || // Khmer
        (cp >= 0x3040 && cp <= 0x309F) || // Hiragana
        (cp >= 0x30A0 && cp <= 0x30FF) || // Katakana
        (cp >= 0x3400 && cp <= 0x4DBF) || // CJK Ext A
        (cp >= 0x4E00 && cp <= 0x9FFF) || // CJK Unified
        (cp >= 0xF900 && cp <= 0xFAFF) || // CJK Compat
        (cp >= 0x20000 && cp <= 0x2FA1F)  // CJK Ext B..F
}

IsWordLikeCodePoint(cp: u32): bool {
    if (cp >= 0x30 && cp <= 0x39) || (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A) {
        return true
    }
    if cp < 0x80 {
        return false
    }
    if IsCjkOrSeAsian(cp) {
        return true
    }
    // Unicode letters, numbers, Hangul, Cyrillic, Greek, Arabic, Hebrew, Devanagari, Latin-Ext.
    if (cp >= 0x00C0 && cp <= 0x02AF && cp != 0x00D7 && cp != 0x00F7) ||
        (cp >= 0x0370 && cp <= 0x052F) ||
        (cp >= 0x0531 && cp <= 0x08FF) ||
        (cp >= 0x0900 && cp <= 0x1FFF) ||
        (cp >= 0x2C00 && cp <= 0x2DFF) ||
        (cp >= 0xA000 && cp <= 0xD7AF) ||
        (cp >= 0xFF10 && cp <= 0xFF5A) {
        return true
    }
    return false
}

SegmentIsWordLike(s: str): bool {
    b := s.AsBytes()
    var i := 0
    for i < b.Len() {
        d := DecodeUtf8(b, i)
        if d.width == 0 {
            break
        }
        if IsWordLikeCodePoint(d.cp) {
            return true
        }
        i += d.width
    }
    return false
}

// Longest-match dictionary step inside unspaced CJK/SE-Asian text[pos..limit].
DictNextEnd(p: &blob.Provider, s: str, pos: int, limit: int): int {
    b := s.AsBytes()
    first := DecodeUtf8(b, pos)
    if first.width == 0 {
        return limit
    }
    // Try longest dictionary match up to 6 scalars (24 bytes max).
    var ends: [6]int = [0; 6]
    var scount := 0
    var cur := pos
    for scount < 6 && cur < limit {
        d := DecodeUtf8(b, cur)
        if d.width == 0 || !IsCjkOrSeAsian(d.cp) {
            break
        }
        cur += d.width
        ends[scount] = cur
        scount += 1
    }
    if p.segd.Len() >= 4 && scount >= 2 {
        var k := scount - 1
        for k >= 1 {
            cand := b[pos..ends[k]]
            if p.ListContains(p.segd, 0, cand) {
                return ends[k]
            }
            k -= 1
        }
    }
    // Fallback: single scalar for CJK/SE-Asian (matching ICU/UAX 29 default for unspaced ideographs).
    return pos + first.width
}

/// Yields the next `Segment`, or `none` when all segments have been visited.
export Segmenter.Next(mut self): ?Segment from self.text {
    match self.granularity {
        .Grapheme {
            cl := self.graphemes.Next() else return none
            start := self.pos
            end := start + cl.Len()
            self.pos = end
            return some(Segment(index: start, end, segment: cl, is_word_like: false))
        }
        .Sentence {
            if self.prev_bound < 0 {
                b0 := self.bounds.Next() else return none
                self.prev_bound = b0
            }
            b1 := self.bounds.Next() else return none
            start := self.prev_bound
            self.prev_bound = b1
            return some(Segment(
                index: start,
                end: b1,
                segment: self.text[start..b1],
                is_word_like: false,
            ))
        }
        .Word {
            if self.dict_pos < self.dict_end {
                s := self.dict_pos
                e := DictNextEnd(self.prov, self.text, s, self.dict_end)
                self.dict_pos = e
                seg := self.text[s..e]
                return some(Segment(
                    index: s,
                    end: e,
                    segment: seg,
                    is_word_like: SegmentIsWordLike(seg),
                ))
            }
            if self.prev_bound < 0 {
                b0 := self.bounds.Next() else return none
                self.prev_bound = b0
            }
            b1 := self.bounds.Next() else return none
            start := self.prev_bound
            var run_end := b1
            b := self.text.AsBytes()
            d0 := DecodeUtf8(b, start)
            if d0.width > 0 && IsCjkOrSeAsian(d0.cp) {
                // Coalesce contiguous CJK/SE-Asian UAX-29 single-ideograph breaks into one run
                // before applying longest-match dictionary segmentation.
                for run_end < b.Len() {
                    dn := DecodeUtf8(b, run_end)
                    if dn.width == 0 || !IsCjkOrSeAsian(dn.cp) {
                        break
                    }
                    bnext := self.bounds.Next() else break
                    run_end = bnext
                }
                self.prev_bound = run_end
                if start + d0.width < run_end {
                    e := DictNextEnd(self.prov, self.text, start, run_end)
                    self.dict_pos = e
                    self.dict_end = run_end
                    seg := self.text[start..e]
                    return some(Segment(
                        index: start,
                        end: e,
                        segment: seg,
                        is_word_like: SegmentIsWordLike(seg),
                    ))
                }
                seg := self.text[start..run_end]
                return some(Segment(
                    index: start,
                    end: run_end,
                    segment: seg,
                    is_word_like: SegmentIsWordLike(seg),
                ))
            }
            self.prev_bound = b1
            seg := self.text[start..b1]
            return some(Segment(
                index: start,
                end: b1,
                segment: seg,
                is_word_like: SegmentIsWordLike(seg),
            ))
        }
    }
}

/// Returns the `Segment` containing UTF-8 byte offset `byte_index`, or `none`
/// when `byte_index` is outside `0..input.Len()`.
export Segmenter.Containing(
    p: &blob.Provider,
    gran: Granularity,
    input: str,
    byte_index: int,
): ?Segment from input {
    if byte_index < 0 || byte_index >= input.Len() {
        return none
    }
    var it := Segmenter.New(p, gran, input)
    for seg := it.Next() {
        if byte_index >= seg.index && byte_index < seg.end {
            return some(Segment(
                index: seg.index,
                end: seg.end,
                segment: input[seg.index..seg.end],
                is_word_like: seg.is_word_like,
            ))
        }
    }
    return none
}
