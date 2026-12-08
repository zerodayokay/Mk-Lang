// Why: CRC-32C (Castagnoli) must match RFC 3720 / iSCSI reference vectors
// bit-for-bit across one-shot and arbitrarily chunked incremental calls.
//
// What: unit tests for Crc32c and Crc32cState (New, Bytes, Sum, zero-valid).
//
// How: verifies empty input, standard check string "123456789", RFC 3720
// Appendix B.4 32-byte vectors, and multi-block chunked streaming equivalence.

test "Crc32c matches standard Castagnoli and RFC 3720 vectors" {
    var empty: [0]u8 = [0; 0]
    Assert(Crc32c(empty[..]) == 0)
    Assert(Crc32c("123456789".AsBytes()) == 0xE3069283)

    // RFC 3720 Appendix B.4 test vectors (32 bytes each).
    var zeros: [32]u8 = [0; 32]
    Assert(Crc32c(zeros[..]) == 0x8A9136AA)
    var ones: [32]u8 = [0xFF; 32]
    Assert(Crc32c(ones[..]) == 0x62A8AB43)
    var asc: [32]u8 = [0; 32]
    var desc: [32]u8 = [0; 32]
    for i in 0..32 {
        asc[i] = Trunc[u8](i)
        desc[i] = Trunc[u8](31 - i)
    }
    Assert(Crc32c(asc[..]) == 0x46DD794E)
    Assert(Crc32c(desc[..]) == 0x113FDB5C)
}

test "Crc32cState streaming matches one-shot across arbitrary chunk sizes" {
    var data: [257]u8 = [0; 257]
    for i in 0..257 {
        data[i] = Trunc[u8]((i * 73 + 19) & 0xFF)
    }
    want := Crc32c(data[..])

    // Zero-initialized state is valid and equals empty checksum.
    var z := Crc32cState(crc: 0)
    Assert(z.Sum() == 0)

    for step in [1, 3, 7, 8, 15, 16, 17, 33, 64] {
        var st := Crc32cState.New()
        var off := 0
        for off < data.Len() {
            end := if off + step > data.Len() { data.Len() } else { off + step }
            st.Bytes(data[off..end])
            off = end
        }
        Assert(st.Sum() == want)
    }
}
