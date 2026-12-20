// Why: WebP images wrap VP8 lossy or VP8L lossless payloads inside a RIFF
// container, optionally combining VP8X extended headers and ALPH alpha planes.
//
// What: DecodeWebp and Decode (auto-sniffing JPEG, GIF, WebP, and PNG, all
// under the caller's limits).
//
// How: validates RIFF/WEBP framing, parses VP8X/ALPH/VP8L/VP8 chunks with
// dimension and size bounds, and applies ALPH alpha filtering when present.

import std.image

/// DecodeWebp returns a still image or the first displayed animation frame.
/// Partial frames use a transparent RGBA8 canvas. A full opaque VP8 frame
/// retains its RGB8 representation. Later animation frames stay unread.
export DecodeWebp(a: &Arena, data: []u8, limits: Limits): image.Error!image.Image from a {
    file := try WebpFile.Open(data, limits)
    if !file.animated {
        return try DecodeWebpPayload(a, file.data, file.width, file.height, limits)
    }
    first := (try NextWebpFrame(
        file.data,
        0,
        file.width,
        file.height,
    )) else fail image.Invalid(why: image.Why.BadImage)
    if first.w == file.width && first.h == file.height {
        return try DecodeWebpPayload(a, first.data, first.w, first.h, limits)
    }
    var tmp := try a.Sub()
    defer tmp.Free()
    pic := try DecodeWebpPayload(&tmp, first.data, first.w, first.h, limits)
    canvas := try a.Slice[u8](file.width * file.height * 4)
    DrawWebp(canvas, file.width, &first, pic, true, Zero[FrameRect]())
    return image.Image(
        width: file.width,
        height: file.height,
        pixels: image.Pixels.Rgba8,
        data: canvas[..],
    )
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
        // The alpha plane uses the VP8L body without its dimension header.
        al_img := try DecodeVp8lBody(&tmp, alph[1..], w, h, limits)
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
            if y > 0 {
                alpha_plane[y * w] +%= alpha_plane[(y - 1) * w]
            }
            for x in 1..w {
                alpha_plane[y * w + x] +%= alpha_plane[y * w + x - 1]
            }
        }
    } else if filt == 2 {
        for x in 1..w {
            alpha_plane[x] +%= alpha_plane[x - 1]
        }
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
