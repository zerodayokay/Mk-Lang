// Why: the length of a pipe or a decompressed input need not be known,
// and a small input should not reserve the entire permitted size.
// What: Reader.ReadBounded, the arena counterpart of Reader.ReadAll.
// How: start on the stack. If more bytes follow, fill geometric segments
// in a sub-arena. Copy each byte once into the exact result on success.

/// Reads to EOF into a, returning some(bytes) for at most limit bytes.
/// An empty input gives some(empty). A negative limit gives none without
/// reading. Otherwise none means the reader consumed the first byte past
/// limit. Further bytes read ahead stay buffered in this Reader.
///
/// ReadError (including cancellation) or OutOfMemory can follow a consumed
/// prefix. No partial result is returned. Reopen or rewind the source to
/// retry the whole operation. Use ReadAll for a known frame length.
///
/// O(n) time for n consumed bytes, plus the source reads. The result
/// occupies exactly its length in a and borrows only a. Beyond 1 KiB,
/// scratch segments request less than twice the bytes consumed and at
/// most limit bytes. The sub-arena is freed on every path.
export Reader.ReadBounded(mut self, a: &Arena, limit: int): ReadError|OutOfMemory!?[]u8 from a {
    if limit < 0 {
        return none
    }
    var first: [1024]u8 = [0; 1024]
    want := if limit < first.Len() { limit } else { first.Len() }
    n := try self.ReadAll(mut first[..want])
    var probe: [1]u8 = [0]
    if n < want || try self.Read(mut probe) == 0 {
        var out := try a.BytesUninit(n)
        out.CopyFrom(first[..n])
        return some(out[..])
    }
    if n == limit {
        return none
    }

    var scratch := try a.Sub()
    defer scratch.Free()
    // A full segment doubles total unless it reaches limit, so even an
    // int-sized stream needs at most 53 segments after the first 1 KiB.
    var segments: [53][]u8 = [b""; 53]
    var count := 0
    var total := n
    for {
        left := limit - total
        size := if left < total { left } else { total }
        var block := try scratch.BytesUninit(size)
        block[0] = probe[0]
        got := 1 + try self.ReadAll(mut block[1..])
        segments[count] = block[..got]
        count += 1
        total += got
        if got < size || try self.Read(mut probe) == 0 {
            break
        }
        if total == limit {
            return none
        }
    }
    var out := try a.BytesUninit(total)
    var head := mut out[..n]
    head.CopyFrom(first[..n])
    var at := n
    for block in segments[..count] {
        var dst := mut out[at..at + block.Len()]
        dst.CopyFrom(block)
        at += block.Len()
    }
    return some(out[..])
}
