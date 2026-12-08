// Why: pure-Mk RFC 7932 decompression lets std.compress and std.http
// read Brotli streams without C dependencies or unsafe blocks.
//
// What: Brotli, BrotliDecoder, BrotliContent, and the streaming state,
// input bit reader, and fill loop that they share.
//
// How: an arena owns the resumable decoder state and its lazily allocated
// buffers. The fill loop advances the current meta-block until the caller
// has enough output or the stream ends.

import std.core

// Error codes held inside BState.bad.
const BBOk = 0
const BBCorrupt = 1
const BBTruncated = 2
const BBTooLarge = 3
const BBOom = 4

// Decoder phases for resumable meta-block and command decoding.
const BPWbits0 = 0
const BPWbits1 = 1
const BPWbits2 = 2
const BPMbStart = 3
const BPMbEmptyFlag = 4
const BPMbMnibbles = 5
const BPMbMetaFlags = 6
const BPMbMetaLen = 7
const BPMbMetaAlign = 8
const BPMbMetaSkip = 9
const BPMbMlen = 10
const BPMbUncompFlag = 11
const BPMbUncompAlign = 12
const BPMbUncompCopy = 13
const BPHdrCat = 14
const BPHdrDistParams = 15
const BPHdrCmodes = 16
const BPHdrNTreesL = 17
const BPHdrCmapL = 18
const BPHdrNTreesD = 19
const BPHdrCmapD = 20
const BPHdrTrees = 21
const BPDataIaC = 22
const BPDataInsExtra = 23
const BPDataCopyExtra = 24
const BPDataLitLoop = 25
const BPDataDistSym = 26
const BPDataDistExtra = 27
const BPDataBackCopy = 28
const BPDataDictCopy = 29
const BPTailAlign = 30
const BPDone = 31

// Prefix tree reader sub-states.
const BTsIdle = 0
const BTsInit = 1
const BTsSimpleCount = 2
const BTsSimpleSyms = 3
const BTsSimpleSelect = 4
const BTsClLens = 5
const BTsSymLens = 6
const BTsSymRepExtra = 7

// Context map reader sub-states.
const BCmIdle = 0
const BCmRleFlag = 1
const BCmRleVal = 2
const BCmTree = 3
const BCmSyms = 4
const BCmRleExtra = 5
const BCmImtf = 6

const BInBufCap = 4096
const BInitialPoolCap = 4096
const BInitialWinCap = 1024

// The most prefix trees a meta-block declares: 256 literal trees, 256
// insert-and-copy block types and 256 distance trees.
const BMaxTrees = 768

// Order in which complex prefix code-length code lengths are stored (RFC 3.5).
const BrClOrder: [18]int = [1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15]

// Distance short-code offsets relative to last (4..9) and second-last (10..15).
const BrShortDelta: [12]int = [-1, 1, -2, 2, -3, 3, -1, 1, -2, 2, -3, 3]

// Two-level canonical Huffman table handle stored in BState.pool.
// When root_bits == 0, decoding consumes 0 bits and yields single.
struct BTree {
    off: int
    root_bits: int
    single: int
}

BEmptyTree(): BTree {
    return BTree(off: 0, root_bits: 0, single: 0)
}

// BState holds all mutable streaming state for Brotli decompression.
struct BState {
    arena: &Arena
    win_limit: int
    phase: int
    bad: int
    eoff: int

    // Input bytes and LSB-first 64-bit accumulator (unused top bits always 0).
    in_buf: ?mut []u8
    ip: int
    ilen: int
    in_total: int
    in_eof: bool
    bb: u64
    nb: int

    // Sliding window ring buffer and last-two literal bytes (p1 is most recent).
    win: ?mut []u8
    win_cap: int
    win_max: int
    wsize: int
    total_written: int
    p1: u8
    p2: u8

    // Distance ring buffer [4th, 3rd, 2nd, last] initialized to [16, 15, 11, 4].
    dist_rb: [4]int
    rb_idx: int

    // Current meta-block header state.
    is_last: bool
    mnibbles: int
    mskip_bytes: int
    mskip_len: int
    mlen: int
    mb_written: int
    hdr_cat: int
    hdr_sub: int
    nbltypes: [3]int
    btype: [3]int
    bprev: [3]int
    blen: [3]int
    btype_trees: [3]BTree
    blen_trees: [3]BTree
    npostfix: int
    ndirect: int
    dist_alpha: int
    cmode: [256]u8
    cmode_i: int
    ntrees_l: int
    ntrees_d: int
    cmap_l: ?mut []u8
    cmap_l_cap: int
    cmap_d: ?mut []u8
    cmap_d_cap: int
    trees: ?mut []BTree
    trees_cap: int
    tree_idx: int
    tree_total: int

    // Huffman table entry pool shared within a meta-block.
    pool: ?mut []u32
    pool_cap: int
    pool_used: int

    // Active command state.
    ins_code: int
    copy_code: int
    zero_dist: bool
    rem_lit: int
    clen: int
    dist: int
    dist_hcode: int
    dist_lcode: int
    ndistbits: int
    rem_copy: int
    copy_dist: int
    xform_buf: [40]u8
    xform_len: int
    xform_off: int

    // Shared sub-state for block switches, VLC integers, prefix trees and cmaps.
    sw_active: bool
    sw_step: int
    sw_cat: int
    sw_sym: int
    vlc_step: int
    vlc_k: int
    ts_state: int
    ts_alpha: int
    ts_nsym: int
    ts_sym_i: int
    ts_alpha_bits: int
    ts_syms: [4]int
    ts_cl_lens: [18]u8
    ts_cl_idx: int
    ts_cl_space: int
    ts_cl_nz: int
    ts_cl_last: int
    ts_cl_table: [32]u32
    ts_cl_root_bits: int
    ts_cl_single: int
    ts_lens: [704]u8
    ts_codes: [704]u16
    ts_sym: int
    ts_prev_len: int
    ts_rep: int
    ts_rep_code: int
    ts_space: int
    ts_nz: int
    ts_pending: int
    cm_state: int
    cm_size: int
    cm_ntrees: int
    cm_rle_max: int
    cm_idx: int
    cm_sym: int
    cm_tree: BTree
}

BAllocIn(a: &Arena): ?mut []u8 {
    s := a.Slice[u8](BInBufCap) else {
        return none
    }
    return some(s)
}

// BTakeIn asks the arena again for the input buffer NewBState could not
// take. Nothing has been decoded while it is missing, so OutOfMemory is
// the only error the state can hold then, and taking the buffer clears it.
BTakeIn(s: mut BState) {
    if s.in_buf.IsSome() {
        return
    }
    if b := BAllocIn(s.arena) {
        s.in_buf = some(b)
        s.bad = BBOk
    }
}

// NewBState initializes a fresh Brotli decoder state bounded by window_limit.
NewBState(a: &Arena, window_limit: int): BState {
    var bad := BBOk
    var in_buf: ?mut []u8 = none
    if s := BAllocIn(a) {
        in_buf = some(s)
    } else {
        bad = BBOom
    }
    return BState(
        arena: a,
        win_limit: Lim(window_limit),
        phase: BPWbits0,
        bad: bad,
        eoff: 0,
        in_buf: in_buf,
        ip: 0,
        ilen: 0,
        in_total: 0,
        in_eof: false,
        bb: 0,
        nb: 0,
        win: none,
        win_cap: 0,
        win_max: 0,
        wsize: 0,
        total_written: 0,
        p1: 0,
        p2: 0,
        dist_rb: [16, 15, 11, 4],
        rb_idx: 0,
        is_last: false,
        mnibbles: 0,
        mskip_bytes: 0,
        mskip_len: 0,
        mlen: 0,
        mb_written: 0,
        hdr_cat: 0,
        hdr_sub: 0,
        nbltypes: [1, 1, 1],
        btype: [0, 0, 0],
        bprev: [1, 1, 1],
        blen: [0, 0, 0],
        btype_trees: [BEmptyTree(), BEmptyTree(), BEmptyTree()],
        blen_trees: [BEmptyTree(), BEmptyTree(), BEmptyTree()],
        npostfix: 0,
        ndirect: 0,
        dist_alpha: 0,
        cmode: [0; 256],
        cmode_i: 0,
        ntrees_l: 1,
        ntrees_d: 1,
        cmap_l: none,
        cmap_l_cap: 0,
        cmap_d: none,
        cmap_d_cap: 0,
        trees: none,
        trees_cap: 0,
        tree_idx: 0,
        tree_total: 0,
        pool: none,
        pool_cap: 0,
        pool_used: 0,
        ins_code: 0,
        copy_code: 0,
        zero_dist: false,
        rem_lit: 0,
        clen: 0,
        dist: 0,
        dist_hcode: 0,
        dist_lcode: 0,
        ndistbits: 0,
        rem_copy: 0,
        copy_dist: 0,
        xform_buf: [0; 40],
        xform_len: 0,
        xform_off: 0,
        sw_active: false,
        sw_step: 0,
        sw_cat: 0,
        sw_sym: 0,
        vlc_step: 0,
        vlc_k: 0,
        ts_state: BTsIdle,
        ts_alpha: 0,
        ts_nsym: 0,
        ts_sym_i: 0,
        ts_alpha_bits: 0,
        ts_syms: [0; 4],
        ts_cl_lens: [0; 18],
        ts_cl_idx: 0,
        ts_cl_space: 0,
        ts_cl_nz: 0,
        ts_cl_last: 0,
        ts_cl_table: [0; 32],
        ts_cl_root_bits: 0,
        ts_cl_single: 0,
        ts_lens: [0; 704],
        ts_codes: [0; 704],
        ts_sym: 0,
        ts_prev_len: 8,
        ts_rep: 0,
        ts_rep_code: 0,
        ts_space: 0,
        ts_nz: 0,
        ts_pending: 0,
        cm_state: BCmIdle,
        cm_size: 0,
        cm_ntrees: 0,
        cm_rle_max: 0,
        cm_idx: 0,
        cm_sym: 0,
        cm_tree: BEmptyTree(),
    )
}

BReadSlice(dec: mut BrotliDecoder, r: mut Reader, dst: mut []u8): Error!int {
    return dec.Read(r, dst) else {
        if err := dec.Cause() {
            fail err
        }
        fail Truncated
    }
}

/// Decompresses a complete RFC 7932 brotli stream from data, failing with
/// TooLarge when the output exceeds limit, Corrupt on invalid compressed data,
/// Truncated if data ends prematurely, or OutOfMemory if a cannot grow.
export Brotli(a: &Arena, data: []u8, limit: int): Error![]u8 from a {
    lim := Lim(limit)
    var dec := BrotliDecoder.New(a)
    if err := dec.Cause() {
        fail err
    }
    var r := Reader.Of(data)
    cap := FirstCap(data.Len(), lim)
    var out := try a.Slice[u8](cap)
    var n := 0
    for {
        if n == out.Len() {
            if n == lim {
                var probe: [1]u8 = [0]
                got := try BReadSlice(mut dec, mut r, mut probe)
                if got > 0 {
                    fail TooLarge
                }
                return out[0..n]
            }
            next_cap := if out.Len() <= lim / 2 { out.Len() * 2 } else { lim }
            next := try a.Slice[u8](next_cap)
            (mut next[0..n]).CopyFrom(out[0..n])
            out = next
        }
        got := try BReadSlice(mut dec, mut r, mut out[n..out.Len()])
        if got == 0 {
            return out[0..n]
        }
        n += got
    }
}

/// Streaming RFC 7932 brotli decompressor backed by an Arena.
///
/// The sliding window starts small and grows lazily up to the stream's WBITS
/// bound (at most 16 MiB - 16 B, or window_limit when created with
/// NewWithLimit).
export view struct BrotliDecoder {
    f: core.Filtered[BState]
}

/// Returns a BrotliDecoder using a, permitting any RFC 7932 window size
/// (WBITS 10..24, up to 16 MiB - 16 B). It cannot fail: when a cannot give
/// the input buffer, Cause is OutOfMemory and each Read asks a again.
export BrotliDecoder.New(a: &Arena): BrotliDecoder {
    return BrotliDecoder(f: core.Filtered[BState].New(NewBState(a, BrMaxWindow)))
}

/// Returns a BrotliDecoder whose sliding window is bounded by window_limit
/// bytes. Streams declaring a larger window fail with TooLarge. It cannot
/// fail, as New.
export BrotliDecoder.NewWithLimit(a: &Arena, window_limit: int): BrotliDecoder {
    return BrotliDecoder(f: core.Filtered[BState].New(NewBState(a, window_limit)))
}

/// Reads up to buf.Len() uncompressed bytes from r, returning 0 at the end of
/// the brotli stream. Fails with Error on malformed, truncated, or oversized
/// streams, or ReadError when reading from r fails. While the arena has not
/// given the input buffer it asks again, and fails with OutOfMemory when the
/// arena still cannot; an allocation that fails later ends the stream with
/// OutOfMemory.
export BrotliDecoder.Read(mut self, r: mut Reader, buf: mut []u8): Error|ReadError!int {
    s := self.f.Mut()
    if buf.Len() > 0 {
        BTakeIn(s)
    }
    if err := BCause(&*s) {
        fail err
    }
    if buf.Len() == 0 {
        return 0
    }
    n := BrotliFill(s, r, buf) else e {
        if err := BCause(&*s) {
            fail err
        }
        fail e
    }
    return n
}

/// Wraps r as a Reader yielding uncompressed bytes using buf as its inline
/// buffer. Any compress.Error is surfaced as ReadError and retained in Cause.
/// While the arena has not given the input buffer, each read asks it again,
/// as Read does.
export BrotliDecoder.Reader(mut self, r: mut Reader, buf: mut []u8): Reader from self, r, buf {
    return (&BrotliPort).Reader(mut self.f, r, buf)
}

/// Returns the compress.Error that ended decoding, or none while valid.
export BrotliDecoder.Cause(&self): ?Error {
    return BCause(self.f.Ref())
}

/// The RFC 7932 brotli HTTP content coding ("br").
export const BrotliContent = Content(name: "br", wrap: BrotliReader)

// BrotliReader wraps src with a lazy BrotliDecoder allocated in a.
BrotliReader(a: &Arena, src: mut Reader, buf: mut []u8): OutOfMemory!Reader from a, src, buf {
    dec := BrotliDecoder.New(a)
    if dec.Cause().IsSome() {
        fail OutOfMemory
    }
    d := try a.Put(dec)
    return d.Reader(src, buf)
}

BCause(s: &BState): ?Error {
    if s.bad == BBCorrupt {
        e: Error = Corrupt(offset: s.eoff)
        return some(e)
    }
    if s.bad == BBTruncated {
        e: Error = Truncated
        return some(e)
    }
    if s.bad == BBTooLarge {
        e: Error = TooLarge
        return some(e)
    }
    if s.bad == BBOom {
        e: Error = OutOfMemory
        return some(e)
    }
    return none
}

const BrotliPort = core.FilterPort[BState].New(BrotliFill)

BSetErr(s: mut BState, kind: int): ReadError {
    if s.bad == BBOk {
        s.bad = kind
        consumed := s.in_total - (s.ilen - s.ip) - ((s.nb + 7) >> 3)
        s.eoff = if consumed < 0 { 0 } else { consumed }
    }
    return ReadError
}

// BEnsureIn pulls one non-empty chunk into s.in_buf unless r hits EOF.
BEnsureIn(s: mut BState, r: mut Reader): ReadError!bool {
    if s.ip < s.ilen {
        return true
    }
    if s.in_eof {
        return false
    }
    var got := 0
    if ib := mut s.in_buf {
        got = try r.Read(mut ib[..])
    } else {
        fail BSetErr(s, BBOom)
    }
    if got == 0 {
        s.in_eof = true
        return false
    }
    s.ip = 0
    s.ilen = got
    s.in_total += got
    return true
}

// BFillMin pulls bytes into s.bb until s.nb >= want or EOF is reached.
BFillMin(s: mut BState, r: mut Reader, want: int): ReadError!void {
    for s.nb < want && s.nb <= 56 {
        if !try BEnsureIn(s, r) {
            return
        }
        var byte_val: u8 = 0
        if ib := &s.in_buf {
            byte_val = ib[s.ip]
        }
        s.bb = s.bb | (u64(byte_val) << s.nb)
        s.ip += 1
        s.nb += 8
    }
}

// BReadBits reads exactly n (0..24) bits into an int, failing Truncated at EOF.
BReadBits(s: mut BState, r: mut Reader, n: int): ReadError!int {
    if n == 0 {
        return 0
    }
    try BFillMin(s, r, n)
    if s.nb < n {
        fail BSetErr(s, BBTruncated)
    }
    mask := (u64(1) << n) - 1
    v := Trunc[int](s.bb & mask)
    s.bb = s.bb >> n
    s.nb -= n
    return v
}

// BDropAlign verifies remaining bits in the current byte are zero and aligns.
BDropAlign(s: mut BState): ReadError!void {
    rem := s.nb & 7
    if rem > 0 {
        mask := (u64(1) << rem) - 1
        if (s.bb & mask) != 0 {
            fail BSetErr(s, BBCorrupt)
        }
        s.bb = s.bb >> rem
        s.nb -= rem
    }
}

// BConsumeAlignedByte reads 1 byte after alignment from buffered bits or r.
BConsumeAlignedByte(s: mut BState, r: mut Reader): ReadError!u8 {
    if s.nb >= 8 {
        b := Trunc[u8](s.bb & 0xFF)
        s.bb = s.bb >> 8
        s.nb -= 8
        return b
    }
    if !try BEnsureIn(s, r) {
        fail BSetErr(s, BBTruncated)
    }
    var b: u8 = 0
    if ib := &s.in_buf {
        b = ib[s.ip]
    }
    s.ip += 1
    return b
}

// BReadVlc decodes a resumable 1..256 variable-length integer (RFC 9.2).
BReadVlc(s: mut BState, r: mut Reader): ReadError!int {
    if s.vlc_step == 0 {
        b0 := try BReadBits(s, r, 1)
        if b0 == 0 {
            return 1
        }
        s.vlc_step = 1
    }
    if s.vlc_step == 1 {
        s.vlc_k = try BReadBits(s, r, 3)
        s.vlc_step = 2
    }
    extra := try BReadBits(s, r, s.vlc_k)
    s.vlc_step = 0
    return (1 << s.vlc_k) + extra + 1
}

// BrotliFill is the FilterPort fill function driving decompression into dst.
BrotliFill(s: mut BState, r: mut Reader, dst: mut []u8): ReadError!int {
    BTakeIn(s)
    if s.bad != BBOk {
        fail ReadError
    }
    var dp := 0
    for {
        if s.phase == BPDone {
            return dp
        }
        if s.phase == BPTailAlign {
            try BDropAlign(s)
            s.phase = BPDone
            return dp
        }
        var dst_full := false
        if s.phase <= BPMbUncompCopy {
            dst_full = try BStepStreamAndMb(s, r, dst, mut dp)
        } else if s.phase <= BPHdrTrees {
            try BStepHeader(s, r)
        } else {
            dst_full = try BStepCommand(s, r, dst, mut dp)
        }
        if dst_full {
            return dp
        }
    }
}
