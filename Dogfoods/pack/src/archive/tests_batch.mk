// Why: a backup series reuses one signer while file sizes and framing vary.
// What: signature checks on a batch of manifests, streaming digest checks
// and rejection of malformed lengths.
// How: compare the decoded signer with the archive verifier and compare
// each file read from the inflater with hashes of the original byte range.

import std.crypto
import std.hash

test "one cached key verifies successive signed manifests and rejects altered signatures" (sys: &System) {
    seed: [32]u8 = [43; 32]
    var secret := crypto.Ed25519.FromSeed(&seed)
    defer crypto.Wipe(mut secret[..])
    var public: [32]u8 = [0; 32]
    public.CopyFrom(secret[32..])
    signer := try crypto.Ed25519Public.New(&public)
    var previous: [64]u8 = [0; 64]
    for batch in 0..12 {
        var arena := try Arena.New(sys.heap)
        defer arena.Free()
        sizes := [
            0,
            1,
            55,
            56,
            63,
            64,
            65,
            111,
            112,
            127,
            128,
            129,
            1023,
            1024,
            1025,
            32768 + batch,
        ]
        var total := 0
        for n in sizes {
            total += n
        }
        raw := try arena.Slice[u8](total)
        for i in 0..total {
            raw[i] = Trunc[u8](i * 13 + i / 97 + batch)
        }
        codec := if batch % 2 == 0 { Codec.Deflate } else { Codec.Gzip }
        packed := try Compress(&arena, codec, raw[..])
        var m := Manifest(
            codec,
            total: i64(total),
            packed: i64(packed.Len()),
            packed_digest: Digest(packed),
            entries: List[Entry].New(&arena),
        )
        var offset := 0
        for i, n in sizes {
            path := try arena.Fmt("part-{i:02}", (i))
            try m.entries.Push(Entry(
                path,
                is_dir: false,
                size: i64(n),
                offset: i64(offset),
                digest: Digest(raw[offset..offset + n]),
            ))
            offset += n
        }
        var text := Text.New(&arena)
        try m.Write(&arena, mut text)
        msg := text.Str().AsBytes()
        block := SignatureBlock(&secret, msg)
        try CheckSignature(msg, block[..], some(public))
        var sig: [64]u8 = [0; 64]
        sig.CopyFrom(block[32..])
        Assert(signer.Verify(msg, &sig))
        Assert(!signer.Verify(msg[..msg.Len() - 1], &sig))
        if batch > 0 {
            Assert(!signer.Verify(msg, &previous))
        }
        previous = sig
        // Alternate changes to the encoded point and the scalar.
        at := (batch * 37) % 64
        sig[at] = sig[at] ^ 1
        Assert(!signer.Verify(msg, &sig))
        Assert(!crypto.Ed25519.Verify(&public, msg, &sig))

        parsed := try ParseManifest(&arena, text.Str())
        try CheckPacked(&parsed, packed)
        var stream := Streamed.New(&arena, parsed.codec, Reader.Of(packed))
        var buf: [1025]u8 = [0; 1025]
        for i, e in &parsed.entries {
            var b := hash.Blake3State.New()
            var s := hash.Sha256State.New()
            var wide := hash.Sha512State.New()
            var left := e.size
            for left > 0 {
                width := 1 + (Trunc[int](left) + 97 * batch) % buf.Len()
                n := try ReadPiece(mut stream, mut b, mut buf[..width], left)
                s.Bytes(buf[..n])
                wide.Bytes(buf[..n])
                left -= i64(n)
            }
            try CheckEntry(e, i, b)
            data := raw[Trunc[int](e.offset)..Trunc[int](e.offset + e.size)]
            Assert(crypto.Equal(s.Sum()[..], hash.Sha256(data)[..]))
            Assert(crypto.Equal(wide.Sum()[..], hash.Sha512(data)[..]))
        }
        Assert(try stream.Fill(mut buf[..]) == 0)
    }
}

test "a manifest rejects file sizes whose sum would overflow" (sys: &System) {
    var text := Text.New(sys.arena)
    digest := "0000000000000000000000000000000000000000000000000000000000000000"
    try text.Push(try sys.arena.Fmt(
        "pack-manifest 1\ncodec gzip\ntotal 999999999999999999\npacked 0 {digest}\n",
        (digest),
    ))
    for i in 0..10 {
        try text.Push(try sys.arena.Fmt("file 999999999999999999 {digest} part-{i}\n", (digest, i)))
    }
    _ = ParseManifest(sys.arena, text.Str()) else e {
        match e {
            BadManifest(line) { Assert(line == 6) }
            _ { Assert(false) }
        }
        return
    }
    Assert(false)
}
