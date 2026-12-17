// Why: WebP images wrap VP8 lossy or VP8L lossless payloads inside a RIFF
// container, optionally combining VP8X extended headers and ALPH alpha planes.
//
// What: DecodeWebp and Decode (auto-sniffing JPEG, GIF, WebP, and PNG, all
// under the caller's limits).
//
// How: validates RIFF/WEBP framing, parses VP8X/ALPH/VP8L/VP8 chunks with
// dimension and size bounds, and applies ALPH alpha filtering when present.

import std.image

/// DecodeWebp decodes a WebP image (VP8L lossless, VP8 lossy, or VP8X+ALPH) under limits.
export DecodeWebp(a: &Arena, data: []u8, limits: Limits): image.Error!image.Image from a {
    if data.Len() < 12 || !MatchesMagic(data[0..4], "RIFF") || !MatchesMagic(data[8..12], "WEBP") {
        fail image.Invalid(why: image.Why.BadSignature)
    }
    riff_sz := try ReadU32LE(data, 4)
    end := if Trunc[u32](data.Len()) - 8 < riff_sz { data.Len() } else { Cast[int](riff_sz) + 8 }
    if end < 20 {
        fail image.Invalid(why: image.Why.Truncated)
    }

    var pos := 12
    var has_vp8x := false
    var vp8x_w := 0
    var vp8x_h := 0
    var alph_payload: []u8 = data[0..0]
    var has_alph := false
    var first_img: ?image.Image = none

    for pos + 8 <= end {
        tag := data[pos..pos + 4]
        csz_u := try ReadU32LE(data, pos + 4)
        pos += 8
        csz := Cast[int](csz_u)
        if csz < 0 || pos + csz > data.Len() {
            fail image.Invalid(why: image.Why.Truncated)
        }
        payload := data[pos..pos + csz]
        pos += csz + (csz & 1)

        if MatchesMagic(tag, "VP8X") {
            if csz < 10 {
                fail image.Invalid(why: image.Why.BadHeader)
            }
            vp8x_w = 1 + (Cast[int](payload[4]) | (Cast[int](payload[5]) << 8) | (Cast[int](payload[6]) << 16))
            vp8x_h = 1 + (Cast[int](payload[7]) | (Cast[int](payload[8]) << 8) | (Cast[int](payload[9]) << 16))
            _ = try CheckImageDims(vp8x_w, vp8x_h, 4, limits)
            has_vp8x = true
            continue
        }
        if MatchesMagic(tag, "ALPH") {
            alph_payload = payload
            has_alph = true
            continue
        }
        if MatchesMagic(tag, "VP8L") {
            img := try DecodeVp8lChunk(a, payload, limits)
            first_img = some(img)
            break
        }
        if MatchesMagic(tag, "VP8 ") {
            img := try DecodeVp8Chunk(a, payload, limits)
            first_img = some(img)
            break
        }
        if MatchesMagic(tag, "ANMF") && csz >= 16 {
            // Decode first animation frame bitstream if caller requests static decode.
            sub := payload[16..]
            if sub.Len() >= 8 {
                if MatchesMagic(sub[0..4], "VP8L") {
                    ssz := Cast[int](try ReadU32LE(sub, 4))
                    if 8 + ssz <= sub.Len() {
                        first_img = some(try DecodeVp8lChunk(a, sub[8..8 + ssz], limits))
                        break
                    }
                } else if MatchesMagic(sub[0..4], "VP8 ") {
                    ssz := Cast[int](try ReadU32LE(sub, 4))
                    if 8 + ssz <= sub.Len() {
                        first_img = some(try DecodeVp8Chunk(a, sub[8..8 + ssz], limits))
                        break
                    }
                }
            }
        }
    }

    img := first_img else fail image.Invalid(why: image.Why.BadChunk)
    if has_vp8x && (img.width != vp8x_w || img.height != vp8x_h) {
        fail image.Invalid(why: image.Why.SizeMismatch)
    }
    if has_alph && img.pixels == image.Pixels.Rgb8 {
        return try ApplyAlphPlane(a, img, alph_payload, limits)
    }
    return img
}

ApplyAlphPlane(
    a: &Arena,
    rgb: image.Image,
    alph: []u8,
    limits: Limits,
): image.Error!image.Image from a {
    if alph.Len() < 2 {
        fail image.Invalid(why: image.Why.BadChunk)
    }
    flags := alph[0]
    comp := Cast[int](flags & 0x03)
    filt := Cast[int]((flags >> 2) & 0x03)
    w := rgb.width
    h := rgb.height
    rgba_len := try CheckImageDims(w, h, 4, limits)

    // The alpha plane and a VP8L alpha image are scratch, freed on return.
    var tmp := try a.Sub()
    defer tmp.Free()
    var alpha_plane := try tmp.Slice[u8](0)
    if comp == 0 {
        if alph.Len() - 1 < w * h {
            fail image.Invalid(why: image.Why.Truncated)
        }
        alpha_plane = try tmp.Slice[u8](w * h)
        alpha_plane.CopyFrom(alph[1..1 + w * h])
    } else if comp == 1 {
        // VP8L-compressed alpha omits the 5-byte VP8L signature/dimensions header;
        // reconstruct it cleanly so full VP8L transforms (Predictor, etc.) run.
        // Its RGBA8 image is w * h * 4 bytes, the same bound as the output's.
        fake := try tmp.Slice[u8](alph.Len() + 4)
        fake[0] = 0x2F
        hdr := Trunc[u32](w - 1) | (Trunc[u32](h - 1) << 14)
        fake[1] = Trunc[u8](hdr & 0xFF)
        fake[2] = Trunc[u8]((hdr >> 8) & 0xFF)
        fake[3] = Trunc[u8]((hdr >> 16) & 0xFF)
        fake[4] = Trunc[u8]((hdr >> 24) & 0xFF)
        (mut fake[5..]).CopyFrom(alph[1..])
        al_img := try DecodeVp8lChunk(&tmp, fake[..], limits)
        alpha_plane = try tmp.Slice[u8](w * h)
        for i in 0..w * h {
            alpha_plane[i] = al_img.data[i * 4 + 1]
        }
    } else {
        fail image.Unsupported
    }

    // Apply ALPH spatial filter (0=none, 1=H, 2=V, 3=Gradient).
    if filt == 1 {
        for y in 0..h {
            for x in 1..w {
                alpha_plane[y * w + x] +%= alpha_plane[y * w + x - 1]
            }
        }
    } else if filt == 2 {
        for y in 1..h {
            for x in 0..w {
                alpha_plane[y * w + x] +%= alpha_plane[(y - 1) * w + x]
            }
        }
    } else if filt == 3 {
        for x in 1..w {
            alpha_plane[x] +%= alpha_plane[x - 1]
        }
        for y in 1..h {
            alpha_plane[y * w] +%= alpha_plane[(y - 1) * w]
            for x in 1..w {
                al := Cast[int](alpha_plane[y * w + x - 1])
                at := Cast[int](alpha_plane[(y - 1) * w + x])
                atl := Cast[int](alpha_plane[(y - 1) * w + x - 1])
                alpha_plane[y * w + x] +%= ClampByte(al + at - atl)
            }
        }
    }

    out := try a.Slice[u8](rgba_len)
    for i in 0..w * h {
        out[i * 4] = rgb.data[i * 3]
        out[i * 4 + 1] = rgb.data[i * 3 + 1]
        out[i * 4 + 2] = rgb.data[i * 3 + 2]
        out[i * 4 + 3] = alpha_plane[i]
    }
    return image.Image(width: w, height: h, pixels: image.Pixels.Rgba8, data: out[..])
}

/// Decode auto-detects JPEG, GIF, WebP, or PNG and decodes under limits.
export Decode(a: &Arena, data: []u8, limits: Limits): image.Error!image.Image from a {
    if data.Len() >= 2 && data[0] == 0xFF && data[1] == 0xD8 {
        return try DecodeJpeg(a, data, limits)
    }
    if data.Len() >= 6 && (MatchesMagic(data, "GIF87a") || MatchesMagic(data, "GIF89a")) {
        return try DecodeGif(a, data, limits)
    }
    if data.Len() >= 12 && MatchesMagic(data[0..4], "RIFF") && MatchesMagic(data[8..12], "WEBP") {
        return try DecodeWebp(a, data, limits)
    }
    if data.Len() >= 8 && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47 {
        img := try image.DecodePng(a, data, PngLimitsOf(limits))
        _ = try CheckImageDims(img.width, img.height, 4, limits)
        return img
    }
    fail image.Invalid(why: image.Why.BadSignature)
}
