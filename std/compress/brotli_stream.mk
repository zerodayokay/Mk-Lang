// Why: streaming HTTP responses and file writes need incremental RFC 7932
// Brotli compression without buffering the entire payload in memory.
//
// What: compress.BrotliEncoder (New, Write, Flush, Finish, Abandon).
//
// How: buffers incoming bytes in a 128 KiB sliding history buffer (64 KiB
// retained window plus one 64 KiB meta-block), emits compressed or uncompressed
// meta-blocks via BrEmitMetaBlock as each chunk fills or on Flush/Finish, and
// uses a 0-byte empty metadata block on Flush to byte-align the output stream.

// BrEncState holds a streaming BrotliEncoder's scalar state inside its arena.
struct BrEncState {
    level: int
    hn: int
    done: int
    started: bool
    failed: bool
    ds: BrDistState
    bw: BrBitW
}

/// A streaming RFC 7932 Brotli compressor that writes one stream to a Writer.
/// Linear: every path must end with Finish or Abandon.
export linear view struct BrotliEncoder {
    s: mut []BrEncState
    hist: mut []u8
    out: mut []u8
    head: mut []u32
    chain: mut []u32
    lit_buf: mut []u8
    scratch: mut []u8
    cmds: mut []BrCmd
}

/// Creates a streaming BrotliEncoder backed by a at level (<= 0 writes
/// uncompressed meta-blocks only; 1 to 4 enables LZ77 and Huffman compression).
/// Writes nothing until the first Write, Flush or Finish.
///
/// Fails only with OutOfMemory.
export BrotliEncoder.New(a: &Arena, level: int): OutOfMemory!BrotliEncoder from a {
    s := try a.Slice[BrEncState](1)
    s[0] = BrEncState(level: level, hn: 0, done: 0, started: false, failed: false, ds: BrDistInit(), bw: BrBitWNew())
    hist := try a.Slice[u8](BrEncHistCap)
    out := try a.Slice[u8](BrEncOutCap)
    head := try a.Slice[u32](if level <= 0 { 1 } else { BrEncHashSize })
    chain := try a.Slice[u32](if level <= 0 { 1 } else { BrEncBlockMax })
    lit_buf := try a.Slice[u8](if level <= 0 { 1 } else { BrEncBlockMax })
    scratch := try a.Slice[u8](if level <= 0 { 1 } else { BrEncBlockMax + 64 })
    cmds := try a.Slice[BrCmd](if level <= 0 { 1 } else { BrEncMaxCmds })
    return BrotliEncoder(s: s, hist: hist, out: out, head: head, chain: chain, lit_buf: lit_buf, scratch: scratch, cmds: cmds)
}

BrEncStart(s: mut BrEncState, out: mut []u8) {
    if !s.started {
        BrBitWAdd(mut s.bw, out, 0, 1) // WBITS = 16
        s.started = true
    }
}

BrEncSend(s: mut BrEncState, out: []u8, w: mut Writer): WriteError!void {
    if s.bw.pos == 0 {
        return
    }
    w.Bytes(out[0..s.bw.pos]) else {
        s.failed = true
        fail WriteError
    }
    s.bw.pos = 0
}

BrEncSlide(s: mut BrEncState, hist: mut []u8, head: mut []u32, chain: mut []u32) {
    if s.hn <= BrEncBlockMax {
        return
    }
    shift := s.hn - BrEncBlockMax
    MoveDown(hist, shift, BrEncBlockMax)
    s.hn = BrEncBlockMax
    s.done = BrEncBlockMax
    if s.level > 0 {
        sh := Trunc[u32](shift)
        for i in 0..head.Len() {
            v := head[i]
            head[i] = if v > sh { v - sh } else { 0 }
        }
        (mut chain[..]).Fill(0)
    }
}

/// Compresses data into the Brotli stream, emitting a meta-block whenever
/// 64 KiB of uncompressed input accumulates. Fails with WriteError when w fails
/// and on every subsequent Write, Flush or Finish.
export BrotliEncoder.Write(mut self, w: mut Writer, data: []u8): WriteError!void {
    s := mut self.s[0]
    if s.failed {
        fail WriteError
    }
    var p := 0
    for p < data.Len() {
        hn := s.hn
        room := IntMin(BrEncBlockMax - (hn - s.done), BrEncHistCap - hn)
        k := IntMin(data.Len() - p, room)
        (mut self.hist[hn..hn + k]).CopyFrom(data[p..p + k])
        s.hn = hn + k
        p += k
        if k == room {
            BrEncStart(s, mut self.out[..])
            BrEmitMetaBlock(self.hist[..], s.done, s.hn, 0, s.level, false, mut s.ds, mut self.head[..], mut self.chain[..],
                mut self.lit_buf[..], mut self.scratch[..], mut self.cmds[..], mut s.bw, mut self.out[..])
            s.done = s.hn
            try BrEncSend(s, self.out[..], w)
            BrEncSlide(s, mut self.hist[..], mut self.head[..], mut self.chain[..])
        }
    }
}

/// Emits any buffered bytes as a non-final meta-block, appends a 0-byte
/// byte-aligned metadata block so a reader can decode everything written so
/// far, and flushes w.
export BrotliEncoder.Flush(mut self, w: mut Writer): WriteError!void {
    s := mut self.s[0]
    if s.failed {
        fail WriteError
    }
    BrEncStart(s, mut self.out[..])
    if s.done < s.hn {
        BrEmitMetaBlock(self.hist[..], s.done, s.hn, 0, s.level, false, mut s.ds, mut self.head[..], mut self.chain[..],
            mut self.lit_buf[..], mut self.scratch[..], mut self.cmds[..], mut s.bw, mut self.out[..])
        s.done = s.hn
        BrEncSlide(s, mut self.hist[..], mut self.head[..], mut self.chain[..])
    }
    BrWriteEmptyMetaSync(mut s.bw, mut self.out[..])
    try BrEncSend(s, self.out[..], w)
    w.Flush() else {
        s.failed = true
        fail WriteError
    }
}

/// Emits the final meta-block, pads to the final byte boundary, and consumes
/// the BrotliEncoder. Does not flush w. On WriteError the encoder stays the
/// caller's to Abandon.
export BrotliEncoder.Finish(self, w: mut Writer): WriteError!void {
    s := mut self.s[0]
    if s.failed {
        fail WriteError
    }
    BrEncStart(s, mut self.out[..])
    BrEmitMetaBlock(self.hist[..], s.done, s.hn, 0, s.level, true, mut s.ds, mut self.head[..], mut self.chain[..],
        mut self.lit_buf[..], mut self.scratch[..], mut self.cmds[..], mut s.bw, mut self.out[..])
    s.done = s.hn
    BrBitWAlign(mut s.bw, mut self.out[..])
    try BrEncSend(s, self.out[..], w)
    BrotliEncoder(s: _, hist: _, out: _, head: _, chain: _, lit_buf: _, scratch: _, cmds: _) := self
}

/// Ends the BrotliEncoder without finishing the stream and writes nothing.
export BrotliEncoder.Abandon(self) {
    BrotliEncoder(s: _, hist: _, out: _, head: _, chain: _, lit_buf: _, scratch: _, cmds: _) := self
}
