// Why: browser shells need IME preedit/commit streams, UTF-8 clipboard I/O,
// pointer/touch IDs and monitor DPI/refresh metrics alongside core input.
// What: shared UTF-8/UTF-16/IME payload helpers plus Win32 IME, clipboard,
// WM_POINTER/WM_TOUCH and monitor RPC handlers.
// How: EmitImeBytes clones UTF-8 payloads into the process heap and
// EmitImeCopy pushes them (counting the event lost when the copy could not
// be allocated), freed on ring drop; Win32 handlers translate IMM32,
// CF_UNICODETEXT, GetPointerInfo/GetTouchInputInfo and
// MonitorFromWindow/EnumDisplaySettingsW on the thread.

import c.windows
import std.core
import std.raw
import std.rt

// EmitImeBytes allocates a heap copy of utf8 and pushes an IME RawEvent.
EmitImeBytes(r: *WindowRec, at_nanos: i64, tag: u8, utf8: []u8, cstart: int, cend: int) {
    n := utf8.Len()
    var buf := raw.Null[u8]()
    if n > 0 {
        unsafe "the process heap outlives every window" {
            buf = rt.ProcessHeap().Alloc().Bytes(n, 1)
        }
    }
    EmitImeCopy(r, at_nanos, tag, buf, utf8, cstart, cend)
}

// EmitImeCopy copies utf8 into buf, the process-heap block EmitImeBytes
// allocated for it (null when that failed or utf8 is empty), and pushes an
// IME RawEvent owning buf; a failed allocation counts the event as lost,
// after any pending coalesced event, which is older.
EmitImeCopy(r: *WindowRec, at_nanos: i64, tag: u8, buf: *u8, utf8: []u8, cstart: int, cend: int) {
    n := utf8.Len()
    unsafe "r is a live WindowRec owned by the active window thread" {
        h := rt.ProcessHeap()
        var p0: u64 = 0
        if n > 0 {
            if raw.IsNull(buf) {
                (*r).acc.Drop(&(*r).ring, at_nanos)
                _ = (*r).acc.Flush(&(*r).ring)
                (*r).event_waker.Wake()
                return
            }
            dst := raw.SliceMut(buf, n)
            for i in 0..n {
                dst[i] = utf8[i]
            }
            p0 = Trunc[u64](raw.Addr(buf))
        }
        var p1: u64 = 0
        if tag == TagImePreedit {
            p1 = u64(Trunc[u32](ClampI32(cstart))) | (u64(Trunc[u32](ClampI32(cend))) << 32)
        }
        ev := RawEvent(
            at_nanos,
            tag,
            b0: 0,
            b1: 0,
            b2: 0,
            u32_0: Trunc[u32](n),
            p0,
            p1,
        )
        res := (*r).acc.RecordOwned(&(*r).ring, ev)
        if !res.pushed {
            FreeImePayload(h, ev)
        }
        if (*r).acc.Flush(&(*r).ring) || res.pushed || res.wrote {
            (*r).event_waker.Wake()
        }
    }
}

// Utf16CodeUnitCount returns how many UTF-16 code units src encodes.
Utf16CodeUnitCount(src: []u8): int {
    n := src.Len()
    var i := 0
    var units := 0
    for i < n {
        b0 := u32(src[i])
        if b0 < 0x80 {
            units += 1
            i += 1
        } else if (b0 & 0xE0) == 0xC0 && i + 1 < n {
            units += 1
            i += 2
        } else if (b0 & 0xF0) == 0xE0 && i + 2 < n {
            units += 1
            i += 3
        } else if (b0 & 0xF8) == 0xF0 && i + 3 < n {
            units += 2
            i += 4
        } else {
            units += 1
            i += 1
        }
    }
    return units
}

// Utf8EncodeSlice encodes UTF-8 src into UTF-16 dst and returns code units written.
Utf8EncodeSlice(src: []u8, dst: mut []u16): int {
    n := src.Len()
    cap := dst.Len()
    var i := 0
    var out := 0
    for i < n && out < cap {
        b0 := u32(src[i])
        if b0 < 0x80 {
            dst[out] = Trunc[u16](b0)
            out += 1
            i += 1
        } else if (b0 & 0xE0) == 0xC0 && i + 1 < n {
            cp := ((b0 & 0x1F) << 6) | (u32(src[i + 1]) & 0x3F)
            dst[out] = Trunc[u16](cp)
            out += 1
            i += 2
        } else if (b0 & 0xF0) == 0xE0 && i + 2 < n {
            cp := ((b0 & 0x0F) << 12) | ((u32(src[i + 1]) & 0x3F) << 6) | (u32(src[i + 2]) & 0x3F)
            dst[out] = Trunc[u16](cp)
            out += 1
            i += 3
        } else if (b0 & 0xF8) == 0xF0 && i + 3 < n {
            if out + 2 > cap {
                break
            }
            cp := ((b0 & 0x07) << 18) | ((u32(src[i + 1]) & 0x3F) << 12) | ((u32(src[i + 2]) & 0x3F) << 6) | (u32(src[i + 3]) & 0x3F)
            v := cp - 0x10000
            dst[out] = Trunc[u16](0xD800 + (v >> 10))
            dst[out + 1] = Trunc[u16](0xDC00 + (v & 0x3FF))
            out += 2
            i += 4
        } else {
            dst[out] = 0xFFFD
            out += 1
            i += 1
        }
    }
    return out
}

// Utf8LenOfScalar returns the UTF-8 byte count of one code point.
Utf8ScalarBytes(cp: u32): int {
    if cp < 0x80 { return 1 }
    if cp < 0x800 { return 2 }
    if cp < 0x10000 { return 3 }
    return 4
}

// Utf16Step decodes one scalar starting at src[i] and returns (scalar, units_consumed).
Utf16NextScalar(src: []u16, i: int): (cp: u32, step: int) {
    w := u32(src[i])
    if w >= 0xD800 && w <= 0xDBFF {
        if i + 1 < src.Len() {
            lo := u32(src[i + 1])
            if lo >= 0xDC00 && lo <= 0xDFFF {
                cp := 0x10000 + ((w - 0xD800) << 10) + (lo - 0xDC00)
                return (cp, step: 2)
            }
        }
        return (cp: 0xFFFD, step: 1)
    }
    if w >= 0xDC00 && w <= 0xDFFF {
        return (cp: 0xFFFD, step: 1)
    }
    return (cp: w, step: 1)
}

// Utf8LengthOfUtf16 computes exact UTF-8 byte length of NUL-or-slice-bounded UTF-16.
Utf8LengthOfUtf16(src: []u16, units: int): int {
    var i := 0
    var bytes := 0
    for i < units {
        if src[i] == 0 {
            break
        }
        s := Utf16NextScalar(src, i)
        bytes += Utf8ScalarBytes(s.cp)
        i += s.step
    }
    return bytes
}

// Utf16DecodeToUtf8 decodes UTF-16 units into dst and returns UTF-8 bytes written.
Utf16DecodeToUtf8(src: []u16, units: int, dst: mut []u8): int {
    var i := 0
    var out := 0
    for i < units {
        if src[i] == 0 {
            break
        }
        s := Utf16NextScalar(src, i)
        cp := s.cp
        if cp < 0x80 {
            dst[out] = Trunc[u8](cp)
            out += 1
        } else if cp < 0x800 {
            dst[out] = Trunc[u8](0xC0 | (cp >> 6))
            dst[out + 1] = Trunc[u8](0x80 | (cp & 0x3F))
            out += 2
        } else if cp < 0x10000 {
            dst[out] = Trunc[u8](0xE0 | (cp >> 12))
            dst[out + 1] = Trunc[u8](0x80 | ((cp >> 6) & 0x3F))
            dst[out + 2] = Trunc[u8](0x80 | (cp & 0x3F))
            out += 3
        } else {
            dst[out] = Trunc[u8](0xF0 | (cp >> 18))
            dst[out + 1] = Trunc[u8](0x80 | ((cp >> 12) & 0x3F))
            dst[out + 2] = Trunc[u8](0x80 | ((cp >> 6) & 0x3F))
            dst[out + 3] = Trunc[u8](0x80 | (cp & 0x3F))
            out += 4
        }
        i += s.step
    }
    return out
}

// Utf16IdxToUtf8Offset maps a UTF-16 code-unit cursor offset to a UTF-8 byte offset.
Utf16IdxToUtf8Offset(src: []u16, units: int, idx_u16: int): int {
    limit := if idx_u16 < 0 { 0 } else if idx_u16 > units { units } else { idx_u16 }
    var i := 0
    var bytes := 0
    for i < limit {
        s := Utf16NextScalar(src, i)
        if i + s.step > limit && s.step == 2 {
            // Cursor sits mid-surrogate: keep byte offset at scalar boundary.
            break
        }
        bytes += Utf8ScalarBytes(s.cp)
        i += s.step
    }
    return bytes
}

// Utf8IdxToUtf16Offset maps a UTF-8 byte offset to a UTF-16 code-unit offset.
Utf8IdxToUtf16Offset(src: []u8, utf8_idx: int): int {
    limit := if utf8_idx < 0 { 0 } else if utf8_idx > src.Len() { src.Len() } else { utf8_idx }
    var i := 0
    var units := 0
    for i < limit {
        b0 := u32(src[i])
        if b0 < 0x80 {
            units += 1
            i += 1
        } else if (b0 & 0xE0) == 0xC0 && i + 1 < src.Len() {
            units += 1
            i += 2
        } else if (b0 & 0xF0) == 0xE0 && i + 2 < src.Len() {
            units += 1
            i += 3
        } else if (b0 & 0xF8) == 0xF0 && i + 3 < src.Len() {
            units += 2
            i += 4
        } else {
            units += 1
            i += 1
        }
    }
    return units
}

// ApplyWinImeRect positions both the Win32 IMM32 composition and candidate windows.
ApplyWinImeRect(r: *WindowRec, hwnd: windows.Hwnd) {
    if Target.os != core.Os.Windows || raw.IsNull(hwnd) {
        return
    }
    unsafe "hwnd and r are live on the Win32 window thread" {
        himc := windows.ImmGetContext(hwnd)
        if raw.IsNull(himc) {
            return
        }
        x := (*r).ime_x
        y := (*r).ime_y
        w := (*r).ime_w
        h := (*r).ime_h
        area := windows.Rect(left: x, top: y, right: x + w, bottom: y + h)
        var cf := Zero[windows.Compositionform]()
        cf.dw_style = Trunc[u32](windows.CfsForcePosition)
        cf.pt_current_pos = windows.Point(x, y)
        cf.rc_area = area
        _ = windows.ImmSetCompositionWindow(himc, raw.Of(&cf))

        var cand := Zero[windows.Candidateform]()
        cand.dw_index = 0
        cand.dw_style = Trunc[u32](windows.CfsExclude)
        cand.pt_current_pos = windows.Point(x, y: y + h)
        cand.rc_area = area
        _ = windows.ImmSetCandidateWindow(himc, raw.Of(&cand))
        _ = windows.ImmReleaseContext(hwnd, himc)
    }
}

HandleWinImeStart(r: *WindowRec, hwnd: windows.Hwnd) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "r is a live WindowRec on the Win32 window thread" {
        (*r).ime_composing = true
    }
    ApplyWinImeRect(r, hwnd)
}

HandleWinImeEnd(r: *WindowRec, at_nanos: i64) {
    unsafe "r is a live WindowRec on the Win32 window thread" {
        (*r).ime_composing = false
        if (*r).ime_has_preedit {
            (*r).ime_has_preedit = false
            empty: [0]u8 = []
            EmitImeBytes(r, at_nanos, TagImePreedit, &empty, 0, 0)
        }
    }
}

EmitWinImmField(r: *WindowRec, himc: windows.Himc, at_nanos: i64, gcs: u32, tag: u8) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "himc is a live IMM32 context on the Win32 window thread" {
        byte_len := windows.ImmGetCompositionStringW(himc, gcs, raw.Null[void](), 0)
        if byte_len < 0 {
            return
        }
        units := int(byte_len / 2)
        if units == 0 {
            if tag == TagImePreedit && (*r).ime_has_preedit {
                (*r).ime_has_preedit = false
                empty: [0]u8 = []
                EmitImeBytes(r, at_nanos, TagImePreedit, &empty, 0, 0)
            }
            return
        }
        h := rt.ProcessHeap()
        wptr := h.Alloc().Bytes(units * 2, AlignOf[u16]())
        if raw.IsNull(wptr) {
            return
        }
        defer h.Alloc().FreeBytes(wptr, units * 2, AlignOf[u16]())
        got_bytes := windows.ImmGetCompositionStringW(
            himc,
            gcs,
            raw.PtrCast[u8, void](wptr),
            Trunc[u32](units * 2),
        )
        if got_bytes <= 0 {
            return
        }
        var got_units := int(got_bytes / 2)
        if got_units > units {
            got_units = units
        }
        wslice := raw.Slice(raw.PtrCast[u8, u16](wptr), got_units)
        u8_len := Utf8LengthOfUtf16(wslice, got_units)
        var cstart := 0
        if tag == TagImePreedit {
            cpos := windows.ImmGetCompositionStringW(
                himc,
                Trunc[u32](windows.GcsCursorpos),
                raw.Null[void](),
                0,
            )
            if cpos >= 0 {
                cstart = Utf16IdxToUtf8Offset(wslice, got_units, int(cpos & 0xFFFF))
            }
            (*r).ime_has_preedit = true
        }
        if u8_len == 0 {
            empty: [0]u8 = []
            EmitImeBytes(r, at_nanos, tag, &empty, cstart, cstart)
            return
        }
        uptr := h.Alloc().Bytes(u8_len, 1)
        if raw.IsNull(uptr) {
            return
        }
        defer h.Alloc().FreeBytes(uptr, u8_len, 1)
        uslice := raw.SliceMut(uptr, u8_len)
        written := Utf16DecodeToUtf8(wslice, got_units, uslice)
        EmitImeBytes(r, at_nanos, tag, raw.Slice(uptr, written), cstart, cstart)
    }
}

WinReleaseImm(hwnd: windows.Hwnd, himc: windows.Himc) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "hwnd and himc are live on the Win32 window thread" {
        _ = windows.ImmReleaseContext(hwnd, himc)
    }
}

WinCloseClipboard() {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "clipboard was opened on the Win32 window thread" {
        _ = windows.CloseClipboard()
    }
}

WinGlobalUnlock(hg: windows.Hglobal) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "hg was locked via GlobalLock" {
        _ = windows.GlobalUnlock(hg)
    }
}

HandleWinImeComposition(r: *WindowRec, hwnd: windows.Hwnd, at_nanos: i64, lp: windows.Lparam) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "hwnd and r are live on the Win32 window thread" {
        if lp == 0 {
            if (*r).ime_has_preedit {
                (*r).ime_has_preedit = false
                empty: [0]u8 = []
                EmitImeBytes(r, at_nanos, TagImePreedit, &empty, 0, 0)
            }
            return
        }
        himc := windows.ImmGetContext(hwnd)
        if raw.IsNull(himc) {
            return
        }
        defer WinReleaseImm(hwnd, himc)
        lp_u := Trunc[u64](lp)
        has_result := (lp_u & u64(windows.GcsResultstr)) != 0
        has_comp := (lp_u & u64(windows.GcsCompstr)) != 0
        if has_result {
            EmitWinImmField(r, himc, at_nanos, Trunc[u32](windows.GcsResultstr), TagImeCommit)
            if !has_comp {
                (*r).ime_has_preedit = false
            }
        }
        if has_comp {
            EmitWinImmField(r, himc, at_nanos, Trunc[u32](windows.GcsCompstr), TagImePreedit)
        }
    }
}

// IsTouchPromotedMouse reports whether the current message carries Win32's
// touch-synthesized mouse signature (MI_WP_SIGNATURE | 0x80).
IsTouchPromotedMouse(): bool {
    if Target.os != core.Os.Windows {
        return false
    }
    unsafe "GetMessageExtraInfo reads thread-local input metadata" {
        extra := Trunc[u64](windows.GetMessageExtraInfo())
        return (extra & 0xFFFFFF80) == 0xFF515780
    }
}

// WinPointerToClient converts screen pixel coordinates into client pixel floats.
WinPointerToClient(hwnd: windows.Hwnd, sx: i32, sy: i32): (x: f32, y: f32) {
    if Target.os != core.Os.Windows {
        return (x: 0.0, y: 0.0)
    }
    var pt := windows.Point(x: sx, y: sy)
    unsafe "hwnd is live on the Win32 window thread" {
        _ = windows.ScreenToClient(hwnd, raw.OfMut(mut pt))
    }
    return (x: Cast[f32](pt.x), y: Cast[f32](pt.y))
}

HandleWinPointerMsg(
    r: *WindowRec,
    hwnd: windows.Hwnd,
    at_nanos: i64,
    msg: u32,
    wp: windows.Wparam,
    lp: windows.Lparam,
): bool {
    if Target.os != core.Os.Windows {
        return false
    }
    pid := Trunc[u32](wp & 0xFFFF)
    wp_u := u64(wp)
    var sx := Trunc[i32](Trunc[i16](lp & 0xFFFF))
    var sy := Trunc[i32](Trunc[i16]((lp >> 16) & 0xFFFF))
    var pi := Zero[windows.PointerInfo]()
    var has_pi := false
    unsafe "hwnd is live and GetPointerInfo queries current pointer state" {
        has_pi = windows.GetPointerInfo(pid, raw.OfMut(mut pi)) != 0
        if has_pi {
            sx = pi.pt_pixel_location.x
            sy = pi.pt_pixel_location.y
        }
    }
    pos := WinPointerToClient(hwnd, sx, sy)
    in_contact := if has_pi { (pi.pointer_flags & 0x00000004) != 0 } else { (wp_u & 0x00040000) != 0 }
    if has_pi && (pi.pointer_type == Trunc[u32](windows.PtMouse) || pi.pointer_type == Trunc[u32](windows.PtPen)) {
        if msg == Trunc[u32](windows.WmPointerupdate) || msg == Trunc[u32](windows.WmPointerenter) {
            EmitEvent(r, at_nanos, EventKind.Pointer(x: pos.x, y: pos.y, id: pid), false)
            return true
        }
        if msg == Trunc[u32](windows.WmPointerdown) || msg == Trunc[u32](windows.WmPointerup) {
            down := msg == Trunc[u32](windows.WmPointerdown)
            EmitEvent(
                r,
                at_nanos,
                EventKind.Button(
                    button: Button.Left,
                    down,
                    x: pos.x,
                    y: pos.y,
                    mods: ReadMods(),
                    id: pid,
                ),
                true,
            )
            return true
        }
        if msg == Trunc[u32](windows.WmPointerleave) {
            EmitEvent(r, at_nanos, EventKind.Hover(inside: false), false)
            return true
        }
        return false
    }
    if msg == Trunc[u32](windows.WmPointerdown) {
        unsafe "r is owned on the Win32 thread" {
            (*r).active_touch_points += 1
        }
        EmitEvent(
            r,
            at_nanos,
            EventKind.Touch(phase: TouchPhase.Begin, x: pos.x, y: pos.y, id: pid),
            true,
        )
        return true
    }
    if msg == Trunc[u32](windows.WmPointerup) {
        unsafe "r is owned on the Win32 thread" {
            if (*r).active_touch_points > 0 {
                (*r).active_touch_points -= 1
            }
        }
        EmitEvent(
            r,
            at_nanos,
            EventKind.Touch(phase: TouchPhase.End, x: pos.x, y: pos.y, id: pid),
            true,
        )
        return true
    }
    if msg == 0x024C {
        unsafe "r is owned on the Win32 thread" {
            if (*r).active_touch_points > 0 {
                (*r).active_touch_points -= 1
            }
        }
        cx := if has_pi { pos.x } else { 0.0 }
        cy := if has_pi { pos.y } else { 0.0 }
        EmitEvent(
            r,
            at_nanos,
            EventKind.Touch(phase: TouchPhase.Cancel, x: cx, y: cy, id: pid),
            true,
        )
        return true
    }
    if msg == Trunc[u32](windows.WmPointerupdate) {
        if in_contact {
            EmitEvent(
                r,
                at_nanos,
                EventKind.Touch(phase: TouchPhase.Move, x: pos.x, y: pos.y, id: pid),
                false,
            )
        } else {
            EmitEvent(r, at_nanos, EventKind.Pointer(x: pos.x, y: pos.y, id: pid), false)
        }
        return true
    }
    return false
}

HandleWinTouchMsg(
    r: *WindowRec,
    hwnd: windows.Hwnd,
    at_nanos: i64,
    wp: windows.Wparam,
    lp: windows.Lparam,
): bool {
    if Target.os != core.Os.Windows {
        return false
    }
    count := int(Trunc[u16](wp & 0xFFFF))
    if count <= 0 {
        return false
    }
    unsafe "lp is HTOUCHINPUT for count TOUCHINPUT entries on the Win32 thread" {
        htouch := raw.FromAddr[windows.HtouchinputStruct](Trunc[uint](lp))
        h := rt.ProcessHeap()
        sz := count * SizeOf[windows.Touchinput]()
        buf := h.Alloc().Bytes(sz, AlignOf[windows.Touchinput]())
        if raw.IsNull(buf) {
            return false
        }
        defer h.Alloc().FreeBytes(buf, sz, AlignOf[windows.Touchinput]())
        tis := raw.PtrCast[u8, windows.Touchinput](buf)
        if windows.GetTouchInputInfo(
            htouch,
            Trunc[u32](count),
            tis,
            Trunc[i32](SizeOf[windows.Touchinput]()),
        ) == 0 {
            return false
        }
        arr := raw.Slice(tis, count)
        for i in 0..count {
            ti := arr[i]
            pos := WinPointerToClient(hwnd, ti.x / 100, ti.y / 100)
            fl := u64(ti.dw_flags)
            if (fl & 0x0002) != 0 {
                EmitEvent(
                    r,
                    at_nanos,
                    EventKind.Touch(phase: TouchPhase.Begin, x: pos.x, y: pos.y, id: ti.dw_id),
                    true,
                )
            } else if (fl & 0x0004) != 0 {
                EmitEvent(
                    r,
                    at_nanos,
                    EventKind.Touch(phase: TouchPhase.End, x: pos.x, y: pos.y, id: ti.dw_id),
                    true,
                )
            } else if (fl & 0x0001) != 0 {
                EmitEvent(
                    r,
                    at_nanos,
                    EventKind.Touch(phase: TouchPhase.Move, x: pos.x, y: pos.y, id: ti.dw_id),
                    false,
                )
            }
        }
        _ = windows.CloseTouchInputHandle(htouch)
        return true
    }
}

// OpenWinClipboard retries briefly when another process transiently locks the clipboard.
OpenWinClipboard(hwnd: windows.Hwnd): i32 {
    if Target.os != core.Os.Windows {
        return 0
    }
    unsafe "hwnd is a live Win32 window on the window thread" {
        for attempt in 0..10 {
            if windows.OpenClipboard(hwnd) != 0 {
                return 0
            }
            err := Trunc[i32](windows.GetLastError())
            if err != 5 || attempt == 9 {
                return if err != 0 { err } else { 5 }
            }
            windows.Sleep(1)
        }
        return 5
    }
}

ExecuteWinClipboardGet(r: *WindowRec, p: *RpcPacket, hwnd: windows.Hwnd) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "r, p, and hwnd are live on the Win32 window thread" {
        if windows.IsClipboardFormatAvailable(Trunc[u32](windows.CfUnicodetext)) == 0 {
            (*p).out_len = 0
            return
        }
        err := OpenWinClipboard(hwnd)
        if err != 0 {
            (*p).err_kind = RpcErrOs
            (*p).os_code = i64(err)
            return
        }
        defer WinCloseClipboard()
        hmem := windows.GetClipboardData(Trunc[u32](windows.CfUnicodetext))
        if raw.IsNull(hmem) {
            (*p).out_len = 0
            return
        }
        gbytes := windows.GlobalSize(hmem)
        max_units := int(Trunc[i64](gbytes / 2))
        if max_units <= 0 {
            (*p).out_len = 0
            return
        }
        locked := windows.GlobalLock(hmem)
        if raw.IsNull(locked) {
            (*p).err_kind = RpcErrOs
            (*p).os_code = i64(windows.GetLastError())
            return
        }
        defer WinGlobalUnlock(hmem)
        wslice := raw.Slice(raw.PtrCast[void, u16](locked), max_units)
        u8_len := Utf8LengthOfUtf16(wslice, max_units)
        if u8_len == 0 {
            (*p).out_len = 0
            return
        }
        out_p := rt.ProcessHeap().Alloc().Bytes(u8_len, 1)
        if raw.IsNull(out_p) {
            (*p).err_kind = RpcErrOutOfMemory
            return
        }
        written := Utf16DecodeToUtf8(wslice, max_units, raw.SliceMut(out_p, u8_len))
        (*p).out_ptr = out_p
        (*p).out_len = written
    }
}

ExecuteWinClipboardSet(p: *RpcPacket, hwnd: windows.Hwnd) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "p and hwnd are live on the Win32 window thread" {
        err := OpenWinClipboard(hwnd)
        if err != 0 {
            (*p).err_kind = RpcErrOs
            (*p).os_code = i64(err)
            return
        }
        defer WinCloseClipboard()
        if windows.EmptyClipboard() == 0 {
            (*p).err_kind = RpcErrOs
            (*p).os_code = i64(windows.GetLastError())
            return
        }
        src := if (*p).in_len > 0 && !raw.IsNull((*p).in_ptr) { raw.Slice(
            (*p).in_ptr,
            (*p).in_len,
        ) } else { raw.Slice((*p).in_ptr, 0) }
        u16_count := Utf16CodeUnitCount(src) + 1
        hmem := windows.GlobalAlloc(Trunc[u32](windows.GmemMoveable), Trunc[u64](u16_count * 2))
        if raw.IsNull(hmem) {
            (*p).err_kind = RpcErrOutOfMemory
            return
        }
        locked := windows.GlobalLock(hmem)
        if raw.IsNull(locked) {
            _ = windows.GlobalFree(hmem)
            (*p).err_kind = RpcErrOs
            (*p).os_code = i64(windows.GetLastError())
            return
        }
        wslice := raw.SliceMut(raw.PtrCast[void, u16](locked), u16_count)
        written := Utf8EncodeSlice(src, wslice)
        wslice[written] = 0
        _ = windows.GlobalUnlock(hmem)
        if raw.IsNull(windows.SetClipboardData(Trunc[u32](windows.CfUnicodetext), hmem)) {
            (*p).err_kind = RpcErrOs
            (*p).os_code = i64(windows.GetLastError())
            _ = windows.GlobalFree(hmem)
        }
    }
}

ExecuteWinMonitorInfo(p: *RpcPacket, hwnd: windows.Hwnd) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "p and hwnd are live on the Win32 window thread" {
        var dpi_u := windows.GetDpiForWindow(hwnd)
        if dpi_u == 0 {
            dpi_u = Trunc[u32](windows.UserDefaultScreenDpi)
        }
        scale := Cast[f32](dpi_u) / 96.0
        var width := 0
        var height := 0
        var hz := 60
        mon := windows.MonitorFromWindow(hwnd, Trunc[u32](windows.MonitorDefaulttonearest))
        if !raw.IsNull(mon) {
            var mix := Zero[windows.Monitorinfoexw]()
            mix.anon0.cb_size = Trunc[u32](SizeOf[windows.Monitorinfoexw]())
            if windows.GetMonitorInfoW(
                mon,
                raw.PtrCast[windows.Monitorinfoexw, windows.Monitorinfo](raw.OfMut(mut mix)),
            ) != 0 {
                width = int(mix.anon0.rc_monitor.right - mix.anon0.rc_monitor.left)
                height = int(mix.anon0.rc_monitor.bottom - mix.anon0.rc_monitor.top)
                var dm := Zero[windows.Devmodew]()
                dm.dm_size = Trunc[u16](SizeOf[windows.Devmodew]())
                if windows.EnumDisplaySettingsW(
                    raw.Data(&mix.sz_device),
                    Trunc[u32](windows.EnumCurrentSettings),
                    raw.OfMut(mut dm),
                ) != 0 {
                    if dm.dm_display_frequency > 1 {
                        hz = int(dm.dm_display_frequency)
                    }
                    if dm.dm_pels_width > 0 && dm.dm_pels_height > 0 {
                        width = int(dm.dm_pels_width)
                        height = int(dm.dm_pels_height)
                    }
                }
            }
        }
        (*p).mon = MonitorInfo(dpi: int(dpi_u), scale, refresh_hz: hz, width, height)
    }
}

// ExecuteWinRpc handles clipboard and monitor RPCs on the Win32 window thread.
ExecuteWinRpc(r: *WindowRec, p: *RpcPacket) {
    if Target.os != core.Os.Windows {
        return
    }
    unsafe "r and p are live on the Win32 window thread" {
        hwnd := (*r).hwnd
        if raw.IsNull(hwnd) {
            (*p).err_kind = RpcErrClosed
            return
        }
        if (*p).op == RpcGetClipboard {
            ExecuteWinClipboardGet(r, p, hwnd)
        } else if (*p).op == RpcSetClipboard {
            ExecuteWinClipboardSet(p, hwnd)
        } else if (*p).op == RpcMonitorInfo {
            ExecuteWinMonitorInfo(p, hwnd)
        } else {
            (*p).err_kind = RpcErrUnsupported
        }
    }
}
