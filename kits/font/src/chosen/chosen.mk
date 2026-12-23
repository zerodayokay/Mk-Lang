// Why: on Windows the person's settings and the language decide the font of
// messages and controls, so no file name is right everywhere.
//
// What: Chosen gives the bytes of that font; none on other systems.
//
// How: SystemParametersInfoW describes the font of message boxes, GDI picks
// the face, and GetFontData copies its file. A font of a collection is found
// again by where its tables start.

import c.windows
import std.binary
import std.raw

// The bytes "ttcf" as the DWORD that GetFontData takes.
const Collection: u32 = 0x66637474
const GdiError: u32 = 0xFFFFFFFF
const MaxFile: u32 = 1 << 30

/// The font that the person's system draws its messages with: a font file and
/// the number of the face in it. none when the system does not say.
export Chosen(a: &Arena): OutOfMemory!?(data: []u8, index: int) from a {
    if Target.os != Os.Windows {
        return none
    }
    var m := Zero[windows.Nonclientmetricsw]()
    size := Cast[u32](SizeOf[windows.Nonclientmetricsw]())
    m.cb_size = size
    unsafe "user32 and gdi32 fill or read the structures given; the font and the context stay on this thread and are released" {
        info := raw.PtrCast[windows.Nonclientmetricsw, void](raw.OfMut(mut m))
        if windows.SystemParametersInfoW(
            Cast[u32](windows.SpiGetnonclientmetrics),
            size,
            info,
            0,
        ) == 0 {
            return none
        }
        // For a font of another kind GDI then takes the nearest TrueType font.
        m.lf_message_font.lf_out_precision = Cast[u8](windows.OutTtOnlyPrecis)
        font := raw.PtrCast[
            windows.HfontStruct,
            void,
        ](windows.CreateFontIndirectW(raw.Of(&m.lf_message_font)))
        defer { _ = windows.DeleteObject(font) }
        dc := windows.CreateCompatibleDC(raw.Null())
        defer { _ = windows.DeleteDC(dc) }
        before := windows.SelectObject(dc, font)
        defer { _ = windows.SelectObject(dc, before) }
        return try Copy(a, dc)
    }
}

// Copy reads the file of the font selected in dc. With no font or no context
// GetFontData fails, which is none.
Copy(a: &Arena, dc: windows.Hdc): OutOfMemory!?(data: []u8, index: int) from a {
    unsafe "GetFontData writes at most the given size to a buffer of that size" {
        // From the start of this face's tables, and of the whole collection.
        one := windows.GetFontData(dc, 0, 0, raw.Null(), 0)
        whole := windows.GetFontData(dc, Collection, 0, raw.Null(), 0)
        if one == GdiError || one == 0 || one > MaxFile || (whole != GdiError && whole > MaxFile) {
            return none
        }
        several := whole != GdiError && whole >= one
        table := if several { Collection } else { 0 }
        size := if several { whole } else { one }
        data := try a.Slice[u8](Cast[int](size))
        to := raw.PtrCast[u8, void](raw.DataMut(mut data[..]))
        if windows.GetFontData(dc, table, 0, to, size) != size {
            return none
        }
        return some((data: data[..], index: if several { Index(data[..], whole - one) } else { 0 }))
    }
}

// Index is the place in a collection's list of the face whose tables start at
// offset at, or 0.
Index(data: []u8, at: u32): int {
    count := binary.Big.U32(data, 8) else return 0
    for i in 0..int(count) {
        start := binary.Big.U32(data, 12 + 4 * i) else break
        if start == at {
            return i
        }
    }
    return 0
}
