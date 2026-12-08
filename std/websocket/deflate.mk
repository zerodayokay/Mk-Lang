// Why: WebSocket applications exchanging repetitive JSON or text benefit from
// RFC 7692 permessage-deflate compression, while defending against DEFLATE
// expansion zip bombs by enforcing message_bytes strictly on decompressed output.
//
// What: RFC 7692 handshake negotiation (OfferDeflate, ParseDeflateReply,
// DeflateOfferHeader), wire limit bounding (DeflateWireLimit), raw DEFLATE
// message compression with sync-flush tail stripping (DeflateMessage), and
// strictly bounded message decompression (InflateMessage).
//
// How: negotiates stateless per-message compression
// (`server_no_context_takeover; client_no_context_takeover`), compresses with
// std.compress.Encoder (Framing.Raw) plus Flush and strips the 4-byte RFC 7692
// tail (0x00 0x00 0xFF 0xFF), and decompresses via std.compress.Inflate after
// appending the sync-flush tail plus a final empty block, enforcing
// message_bytes inside the inflater before any unbounded allocation occurs.

import std.compress
import std.core
import std.http
import std.net

// RFC 6455 / RFC 7692 frame header RSV bit masks.
const BitFin: u8 = 0x80
const BitRsv1: u8 = 0x40
const MaskRsv23: u8 = 0x30
const MaskRsvAll: u8 = 0x70

// RFC 7692 extension negotiation header lines.
const DeflateOfferHeader: str = "Sec-WebSocket-Extensions: permessage-deflate; server_no_context_takeover; client_no_context_takeover\r\n"
const DeflateAcceptHeaderMaxWin: str = "Sec-WebSocket-Extensions: permessage-deflate; server_no_context_takeover; client_no_context_takeover; server_max_window_bits=15\r\n"
const DeflateExtName: str = "permessage-deflate"
const ParamServerNoCtx: str = "server_no_context_takeover"
const ParamClientNoCtx: str = "client_no_context_takeover"
const ParamServerMaxWin: str = "server_max_window_bits"
const ParamClientMaxWin: str = "client_max_window_bits"

// Negotiated server-side permessage-deflate reply mode (RFC 7692 7.1.2.1).
enum DeflateMode {
    Off
    Plain
    ServerMaxWin15
}

DeflateReplyHeader(mode: DeflateMode): str {
    return match mode {
        .Off { "" }
        .Plain { DeflateOfferHeader }
        .ServerMaxWin15 { DeflateAcceptHeaderMaxWin }
    }
}

// RFC 7692 section 7.2 sync-flush tail and RFC 1951 empty final stored block.
const DeflateSyncTail: [4]u8 = [0x00, 0x00, 0xFF, 0xFF]
const DeflateFinalEmpty: [5]u8 = [0x01, 0x00, 0x00, 0xFF, 0xFF]
const DeflateSyncTailLen: int = 4
const DeflateFinalEmptyLen: int = 5

// Compression parameters and overhead bounds.
const DeflateLevel: int = 6
const DeflateMinWindowBits: int = 8
const DeflateMaxWindowBits: int = 15
const DeflateOverheadShift: int = 11
const DeflateOverheadFixed: int = 64
const DeflateWriteBufLen: int = 1024
const DeflateIntMax: int = 9_223_372_036_854_775_807

// ASCII punctuation bytes for RFC 7692 extension header parsing.
const ByteComma: u8 = 0x2C
const ByteSemicolon: u8 = 0x3B
const ByteEquals: u8 = 0x3D
const ByteDquote: u8 = 0x22
const ByteBackslash: u8 = 0x5C
const ByteZero: u8 = 0x30
const ByteNine: u8 = 0x39

// DeflateWireLimit bounds the buffered compressed payload bytes of a message
// before decompression: message_bytes plus raw DEFLATE stored-block overhead,
// saturated against integer overflow.
DeflateWireLimit(message_bytes: int): int {
    if message_bytes <= 0 {
        return DeflateOverheadFixed
    }
    extra := (message_bytes >> DeflateOverheadShift) + DeflateOverheadFixed
    if message_bytes > DeflateIntMax - extra {
        return DeflateIntMax
    }
    return message_bytes + extra
}

// ParseWindowBits parses an RFC 7692 max_window_bits value (8..15, optionally
// enclosed in double quotes). Returns -1 on invalid syntax or range.
ParseWindowBits(raw_val: []u8): int {
    var v := TrimOws(raw_val)
    if v.Len() >= 2 && v[0] == ByteDquote && v[v.Len() - 1] == ByteDquote {
        v = v[1..v.Len() - 1]
    }
    if v.Len() == 0 || v.Len() > 2 {
        return -1
    }
    if v.Len() == 2 && v[0] == ByteZero {
        return -1
    }
    var n := 0
    for b in v {
        if b < ByteZero || b > ByteNine {
            return -1
        }
        n = n * 10 + int(b - ByteZero)
    }
    if n < DeflateMinWindowBits || n > DeflateMaxWindowBits {
        return -1
    }
    return n
}

// FindUnquoted finds the next occurrence of delim in b[at..] outside double
// quotes (honoring RFC 7230 backslash quoted-pair escapes), b.Len() when absent,
// or -1 on an unclosed double quote or dangling backslash inside quotes.
FindUnquoted(b: []u8, at: int, delim: u8): int {
    var i := at
    var quoted := false
    for i < b.Len() {
        c := b[i]
        if quoted && c == ByteBackslash {
            if i + 1 >= b.Len() {
                return -1
            }
            i += 2
            continue
        }
        if c == ByteDquote {
            quoted = !quoted
        } else if !quoted && c == delim {
            return i
        }
        i += 1
    }
    if quoted {
        return -1
    }
    return b.Len()
}

// OfferElementMode validates a single comma-separated extension offer element
// and returns the compatible RFC 7692 server response mode (Off when declined).
OfferElementMode(elem: []u8): DeflateMode {
    e := TrimOws(elem)
    if e.Len() == 0 {
        return DeflateMode.Off
    }
    semi := FindUnquoted(e, 0, ByteSemicolon)
    if semi < 0 {
        return DeflateMode.Off
    }
    name := TrimOws(e[0..semi])
    if !SameBytes(name, DeflateExtName.AsBytes()) {
        return DeflateMode.Off
    }
    var seen_snc := false
    var seen_cnc := false
    var seen_smw := false
    var seen_cmw := false
    var at := semi + 1
    for at <= e.Len() {
        next := FindUnquoted(e, at, ByteSemicolon)
        if next < 0 {
            return DeflateMode.Off
        }
        part := TrimOws(e[at..next])
        at = next + 1
        if part.Len() == 0 {
            return DeflateMode.Off
        }
        eq := FindUnquoted(part, 0, ByteEquals)
        if eq < 0 {
            return DeflateMode.Off
        }
        pname := TrimOws(part[0..eq])
        has_val := eq < part.Len()
        pval := if has_val { TrimOws(part[eq + 1..]) } else { part[0..0] }
        if SameBytes(pname, ParamServerNoCtx.AsBytes()) {
            if seen_snc || has_val {
                return DeflateMode.Off
            }
            seen_snc = true
        } else if SameBytes(pname, ParamClientNoCtx.AsBytes()) {
            if seen_cnc || has_val {
                return DeflateMode.Off
            }
            seen_cnc = true
        } else if SameBytes(pname, ParamServerMaxWin.AsBytes()) {
            if seen_smw || !has_val {
                return DeflateMode.Off
            }
            // Encoder uses a 15-bit window; accept 15 (echoed in 101 per RFC 7692 7.1.2.1).
            if ParseWindowBits(pval) != DeflateMaxWindowBits {
                return DeflateMode.Off
            }
            seen_smw = true
        } else if SameBytes(pname, ParamClientMaxWin.AsBytes()) {
            if seen_cmw {
                return DeflateMode.Off
            }
            if has_val && ParseWindowBits(pval) < 0 {
                return DeflateMode.Off
            }
            seen_cmw = true
        } else {
            return DeflateMode.Off
        }
    }
    return if seen_smw { DeflateMode.ServerMaxWin15 } else { DeflateMode.Plain }
}

// OfferDeflate selects the first compatible RFC 7692 permessage-deflate offer
// across req's Sec-WebSocket-Extensions fields, or DeflateMode.Off.
OfferDeflate(req: &http.Request): DeflateMode {
    for f in req.headers {
        if !SameFold(f.name.AsBytes(), "sec-websocket-extensions".AsBytes()) {
            continue
        }
        v := f.value.AsBytes()
        var at := 0
        for at <= v.Len() {
            end := FindUnquoted(v, at, ByteComma)
            if end < 0 {
                break
            }
            mode := OfferElementMode(v[at..end])
            if mode != DeflateMode.Off {
                return mode
            }
            at = end + 1
        }
    }
    return DeflateMode.Off
}

// ParseDeflateReply validates a server's 101 Sec-WebSocket-Extensions field
// against the client's `permessage-deflate; server_no_context_takeover;
// client_no_context_takeover` offer (RFC 7692 section 7.1). Fails with
// Handshake(101) on any unoffered extension, missing server_no_context_takeover,
// duplicate or malformed parameter.
ParseDeflateReply(value: []u8): Handshake!bool {
    v := TrimOws(value)
    if v.Len() == 0 {
        fail Handshake(status: 101)
    }
    // Reject unclosed quotes or multiple comma-separated extensions.
    comma := FindUnquoted(v, 0, ByteComma)
    if comma < 0 || comma < v.Len() {
        fail Handshake(status: 101)
    }
    semi := FindUnquoted(v, 0, ByteSemicolon)
    if semi < 0 {
        fail Handshake(status: 101)
    }
    name := TrimOws(v[0..semi])
    if !SameBytes(name, DeflateExtName.AsBytes()) {
        fail Handshake(status: 101)
    }
    var seen_snc := false
    var seen_cnc := false
    var seen_smw := false
    var at := semi + 1
    for at <= v.Len() {
        next := FindUnquoted(v, at, ByteSemicolon)
        if next < 0 {
            fail Handshake(status: 101)
        }
        part := TrimOws(v[at..next])
        at = next + 1
        if part.Len() == 0 {
            fail Handshake(status: 101)
        }
        eq := FindUnquoted(part, 0, ByteEquals)
        if eq < 0 {
            fail Handshake(status: 101)
        }
        pname := TrimOws(part[0..eq])
        has_val := eq < part.Len()
        pval := if has_val { TrimOws(part[eq + 1..]) } else { part[0..0] }
        if SameBytes(pname, ParamServerNoCtx.AsBytes()) {
            if seen_snc || has_val {
                fail Handshake(status: 101)
            }
            seen_snc = true
        } else if SameBytes(pname, ParamClientNoCtx.AsBytes()) {
            if seen_cnc || has_val {
                fail Handshake(status: 101)
            }
            seen_cnc = true
        } else if SameBytes(pname, ParamServerMaxWin.AsBytes()) {
            if seen_smw || !has_val || ParseWindowBits(pval) < 0 {
                fail Handshake(status: 101)
            }
            seen_smw = true
        } else {
            // client_max_window_bits was not offered; unknown params refused.
            fail Handshake(status: 101)
        }
    }
    if !seen_snc {
        fail Handshake(status: 101)
    }
    return true
}

// SliceOut captures Encoder output into a pre-sized slice in an arena.
view struct SliceOut {
    dst: mut []u8
    n: int
}

const SliceOutPort = core.WritePortMut[SliceOut].New(SliceOutWrite, SliceOutFlush)

SliceOutWrite(s: mut SliceOut, io: Io, b: []u8): WriteError!void {
    _ = io
    if b.Len() > s.dst.Len() - s.n {
        fail WriteError
    }
    (mut s.dst[s.n..s.n + b.Len()]).CopyFrom(b)
    s.n += b.Len()
}

SliceOutFlush(s: mut SliceOut, io: Io): WriteError!void {
    _ = s
    _ = io
}

// DeflateMessage compresses data with raw DEFLATE + sync flush and strips the
// RFC 7692 0x00 0x00 0xFF 0xFF tail. Allocates encoder scratch in a sub-arena
// freed before returning so a retains only the compressed bytes.
DeflateMessage(a: &Arena, io: Io, data: []u8): OutOfMemory![]u8 from a {
    bound := DeflateWireLimit(data.Len())
    buf := try a.Slice[u8](bound)
    var scratch := try a.Sub()
    defer scratch.Free()
    var enc := try compress.Encoder.New(&scratch, compress.Framing.Raw, DeflateLevel)
    var sink := SliceOut(dst: buf, n: 0)
    var wb: [DeflateWriteBufLen]u8 = [0; DeflateWriteBufLen]
    var w := (&SliceOutPort).Writer(io, mut sink, mut wb)
    enc.Write(mut w, data) else {
        enc.Abandon()
        fail OutOfMemory
    }
    enc.Flush(mut w) else {
        enc.Abandon()
        fail OutOfMemory
    }
    enc.Abandon()
    SliceOut(dst, n) := sink
    if n >= DeflateSyncTailLen && SameBytes(dst[n - DeflateSyncTailLen..n], &DeflateSyncTail) {
        return dst[0..n - DeflateSyncTailLen]
    }
    return dst[0..n]
}

// ValidDeflateEnd reports whether offset is a legal RFC 7692 7.2.1 / 7.2.3.4
// BFINAL=1 DEFLATE stream termination offset inside payload || sync_tail || final_empty:
//   - plen + 4: BFINAL=1 on the stripped empty sync-flush stored block,
//   - plen: BFINAL=1 block ending cleanly at payload's end,
//   - plen - 1 with payload[plen - 1] == 0: BFINAL=1 block followed by a stripped
//     empty non-final stored block (RFC 7692 7.2.3.4).
ValidDeflateEnd(payload: []u8, offset: int): bool {
    plen := payload.Len()
    if offset == plen + DeflateSyncTailLen || offset == plen {
        return true
    }
    return plen > 0 && offset == plen - 1 && payload[plen - 1] == 0
}

// InflateMessage decompresses an RFC 7692 permessage-deflate payload into a,
// strictly enforcing limit (Options.message_bytes) on the decompressed output
// and allocating only the exact 1x decoded byte count in caller arena a.
// Returns none when a runs out of memory so Recv remains repeatable; fails
// with TooLarge (close 1009) past limit and Protocol(1002) on corrupt DEFLATE
// or trailing garbage.
InflateMessage(h: &Heap, a: &Arena, payload: []u8, limit: int): Error!?[]u8 from a {
    var tmp := try Arena.New(h)
    defer tmp.Free()
    plen := payload.Len()
    in_buf := try tmp.Slice[u8](plen + DeflateSyncTailLen + DeflateFinalEmptyLen)
    if plen > 0 {
        (mut in_buf[0..plen]).CopyFrom(payload)
    }
    (mut in_buf[plen..plen + DeflateSyncTailLen]).CopyFrom(&DeflateSyncTail)
    (mut in_buf[plen + DeflateSyncTailLen..]).CopyFrom(&DeflateFinalEmpty)
    var sub := try tmp.Sub()
    var retry_end := -1
    match compress.Inflate(&sub, in_buf[..], limit) {
        ok(out) {
            dst := a.Slice[u8](out.Len()) else {
                sub.Free()
                return none
            }
            dst.CopyFrom(out)
            sub.Free()
            return some(dst[..])
        }
        err(e) {
            sub.Free()
            match e {
                compress.TooLarge { fail TooLarge }
                OutOfMemory { fail OutOfMemory }
                compress.Corrupt(offset) {
                    if ValidDeflateEnd(payload, offset) {
                        retry_end = offset
                    } else {
                        fail Protocol(code: CloseProtocol)
                    }
                }
                _ { fail Protocol(code: CloseProtocol) }
            }
        }
    }
    var sub2 := try tmp.Sub()
    defer sub2.Free()
    out2 := compress.Inflate(&sub2, in_buf[0..retry_end], limit) else e2 {
        match e2 {
            compress.TooLarge { fail TooLarge }
            OutOfMemory { fail OutOfMemory }
            _ { fail Protocol(code: CloseProtocol) }
        }
    }
    dst2 := a.Slice[u8](out2.Len()) else {
        return none
    }
    dst2.CopyFrom(out2)
    return some(dst2[..])
}

// DeliverPayload returns the finalized message bytes in a (decompressing if
// compressed, copying otherwise), or none when a runs out of memory.
DeliverPayload(h: &Heap, a: &Arena, raw_bytes: []u8, compressed: bool, limit: int): Error!?[]u8 from a {
    if compressed {
        return try InflateMessage(h, a, raw_bytes, limit)
    }
    buf := a.Slice[u8](raw_bytes.Len()) else {
        return none
    }
    buf.CopyFrom(raw_bytes)
    return some(buf[..])
}

// WriteDeflated compresses data on a temporary arena from h and sends it as a
// single RSV1-marked frame through hv.
WriteDeflated(hv: &State, h: &Heap, conn: &net.Conn, io: Io, op: u8, data: []u8): Error!void {
    var scratch := try Arena.New(h)
    defer scratch.Free()
    compressed := try DeflateMessage(&scratch, io, data)
    try hv.Write(conn, io, op | BitRsv1, compressed)
}
