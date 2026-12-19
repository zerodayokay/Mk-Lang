// Why: a reader can split a character at any byte, and a strict importer
// needs the offending unit's position in the original stream.
// What: Encoding.StrictDecoder, StrictDecoder.Push and StrictDecoder.Finish.
// How: size and validate with the same two-part pass as Decoder.Push. Count
// accepted input bytes, including a skipped mark and any pending prefix.
// Write and commit only after both parts pass and fit the caller's buffer.

/// StrictDecoder decodes one stream as DecodeStrict does, keeping the codec
/// state and at most three bytes of an unfinished unit between calls. It
/// borrows neither input nor output. A successful Finish starts a new stream.
export struct StrictDecoder {
    decoder: Decoder
    bytes: int
}

/// StrictDecoder starts a strict stream in this encoding. O(1), no allocation.
export Encoding.StrictDecoder(self): StrictDecoder {
    return StrictDecoder(decoder: self.Decoder(), bytes: 0)
}

/// Push accepts chunk and returns the UTF-8 it completes in the front of
/// dst. BadInput names the malformed unit's first byte, counted from zero
/// in the stream, including any initial byte order mark. TooLarge means
/// the text exceeds dst or the stream length would exceed int. Either
/// error leaves dst and the decoder unchanged. Retry the whole chunk.
/// For standard encodings 3 * (chunk.Len() + 3) bytes always suffice.
/// O(chunk.Len() + 1), no allocation.
export StrictDecoder.Push(mut self, dst: mut []u8, chunk: []u8): BadInput|TooLarge!str from dst {
    return try self.DecodeChunk(dst, chunk, false)
}

/// Finish ends this stream and returns any final UTF-8 in the front of dst.
/// A standard encoding emits no final text. A Codec can resolve a pending
/// unit at end of input. BadInput names the start of an incomplete or
/// malformed unit as in Push. TooLarge means the text exceeds dst. Either
/// error leaves dst and the decoder unchanged, so more input or a larger
/// buffer can be supplied. O(1), no allocation.
export StrictDecoder.Finish(mut self, dst: mut []u8): BadInput|TooLarge!str from dst {
    return try self.DecodeChunk(dst, b"", true)
}

StrictDecoder.DecodeChunk(
    mut self,
    dst: mut []u8,
    chunk: []u8,
    last: bool,
): BadInput|TooLarge!str from dst {
    if chunk.Len() > 9223372036854775807 - self.bytes {
        fail TooLarge
    }
    if self.decoder.enc.id == IdReplacement && chunk.Len() > 0 {
        fail BadInput(offset: 0)
    }
    p := self.decoder.Prepare(chunk, last, true)
    if p.first.bad >= 0 {
        fail BadInput(offset: self.bytes - p.pending + p.first.bad)
    }
    if p.rest.bad >= 0 {
        fail BadInput(offset: self.bytes + p.start + p.rest.bad)
    }
    if p.first.wrote > dst.Len() - p.rest.wrote {
        fail TooLarge
    }
    self.bytes = if last { 0 } else { self.bytes + chunk.Len() }
    return self.decoder.Emit(&p, chunk, last, mut dst[..p.first.wrote + p.rest.wrote])
}
