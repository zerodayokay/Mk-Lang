// Why: Unix window requests and input hooks run on the Unix window thread.
//
// What: ExecuteUnixRpc, UnixInitWindowImeTouch, UnixCleanupWindowImeTouch,
// UnixImeFocus, ApplyUnixImeRect, and helpers shared by the Unix backends.
//
// How: GLFW handles clipboard and monitor requests. Input dispatch
// selects Wayland or X11 on Linux and Cocoa on macOS.

import std.atomic
import std.core
import std.raw
import std.rt
import std.sys

// CStringBytes returns a []u8 slice over a NUL-terminated C string.
CStringLen(p: *u8): int {
    if raw.IsNull(p) {
        return 0
    }
    var n := 0
    unsafe "caller passes a NUL-terminated C string" {
        for raw.Read(raw.Offset(p, n)) != 0 {
            n += 1
        }
    }
    return n
}

IsValidUtf8Slice(raw_s: []u8): bool {
    _ = str.From(raw_s) else return false
    return true
}

FnToUint[F: Plain](f: F): uint {
    val := f
    unsafe "caller asserts F is a scalar function pointer matching uint width" {
        return raw.Read(raw.PtrCast[F, uint](raw.Of(&val)))
    }
}

DanglingBytes(): *u8 {
    unsafe "non-null dangling address used only for zero-length views" {
        return raw.FromAddr[u8](1)
    }
}

CopyValidUtf8ToHeap(h: &Heap, src_p: *u8, n: int): (ptr: *u8, len: int, ok: bool) {
    if n <= 0 || raw.IsNull(src_p) {
        return (ptr: DanglingBytes(), len: 0, ok: true)
    }
    unsafe "src_p has at least n readable bytes owned on the window thread" {
        raw_s := raw.Slice(src_p, n)
        if !IsValidUtf8Slice(raw_s) {
            return (ptr: DanglingBytes(), len: 0, ok: true)
        }
        out_p := h.Alloc().Bytes(n, 1)
        if raw.IsNull(out_p) {
            return (ptr: DanglingBytes(), len: 0, ok: false)
        }
        dst := raw.SliceMut(out_p, n)
        for i in 0..n {
            dst[i] = raw_s[i]
        }
        return (ptr: out_p, len: n, ok: true)
    }
}

// ExecuteUnixRpc runs clipboard and monitor RPCs on the Linux/macOS window thread.
ExecuteUnixRpc(r: *WindowRec, p: *RpcPacket) {
    if !UnixWindowTarget() {
        return
    }
    unsafe "r and p are live on the Unix window thread" {
        w := (*r).native_handle.Load(atomic.Acquire)
        if w == 0 {
            (*p).err_kind = RpcErrClosed
            return
        }
        g := Glfw()
        if (*p).op == RpcGetClipboard {
            _ = (*g).get_error(raw.Null[*u8]())
            cstr := (*g).get_clipboard_string(w)
            if raw.IsNull(cstr) {
                err := (*g).get_error(raw.Null[*u8]())
                if err != 0 && err != 0x00010009 {
                    (*p).err_kind = RpcErrOs
                    (*p).os_code = i64(err)
                    return
                }
                (*p).out_len = 0
                return
            }
            n := CStringLen(cstr)
            res := CopyValidUtf8ToHeap(rt.ProcessHeap(), cstr, n)
            if !res.ok {
                (*p).err_kind = RpcErrOutOfMemory
                return
            }
            (*p).out_ptr = res.ptr
            (*p).out_len = res.len
            return
        }
        if (*p).op == RpcSetClipboard {
            _ = (*g).get_error(raw.Null[*u8]())
            var empty_cstr: [1]u8 = [0]
            c_in := if !raw.IsNull((*p).in_ptr) { (*p).in_ptr } else { raw.Data(&empty_cstr) }
            (*g).set_clipboard_string(w, c_in)
            err := (*g).get_error(raw.Null[*u8]())
            if err != 0 {
                (*p).err_kind = RpcErrOs
                (*p).os_code = i64(err)
            }
            return
        }
        if (*p).op == RpcMonitorInfo {
            var mon := (*g).get_window_monitor(w)
            if mon == 0 {
                var wx: i32 = 0
                var wy: i32 = 0
                var ww: i32 = 0
                var wh: i32 = 0
                (*g).get_window_pos(w, raw.OfMut(mut wx), raw.OfMut(mut wy))
                (*g).get_window_size(w, raw.OfMut(mut ww), raw.OfMut(mut wh))
                mon = UnixMonitor(wx, wy, ww, wh)
                if mon == 0 {
                    mon = (*g).get_primary_monitor()
                }
            }
            if mon == 0 {
                (*p).err_kind = RpcErrUnsupported
                return
            }
            var scale := UnixContentScale(w)
            if (*g).get_monitor_content_scale != 0 {
                var sx: f32 = 0.0
                var sy: f32 = 0.0
                raw.FnFromAddr[fn(uint, *f32, *f32)]((*g).get_monitor_content_scale)(
                    mon,
                    raw.OfMut(mut sx),
                    raw.OfMut(mut sy),
                )
                if sx > 0.0 {
                    scale = sx
                }
            }
            mode := (*g).get_video_mode(mon)
            var hz := 60
            var mw := 0
            var mh := 0
            if !raw.IsNull(mode) {
                if (*mode).refresh_rate > 0 {
                    hz = int((*mode).refresh_rate)
                }
                mw = int((*mode).width)
                mh = int((*mode).height)
            }
            if Target.os == core.Os.Macos {
                MacRefineMonitorInfo(w, mut scale, mut hz, mut mw, mut mh)
            }
            dpi := Cast[int](Cast[f64](scale) * 96.0 + 0.5)
            (*p).mon = MonitorInfo(dpi, scale, refresh_hz: hz, width: mw, height: mh)
            return
        }
        (*p).err_kind = RpcErrUnsupported
    }
}

// UnixInitWindowImeTouch attaches Wayland, X11 or Cocoa IME and touch hooks to w.
UnixInitWindowImeTouch(r: *WindowRec, w: uint) {
    if Target.os == core.Os.Linux {
        if WlTryInitWindow(r, w) {
            return
        }
        X11TryInitWindow(r, w)
        return
    }
    if Target.os == core.Os.Macos {
        MacInitWindow(r, w)
    }
}

UnixCleanupWindowImeTouch(r: *WindowRec) {
    if Target.os == core.Os.Linux {
        WlCleanupWindow(r)
        X11CleanupWindow(r)
        return
    }
    if Target.os == core.Os.Macos {
        MacCleanupWindow(r)
    }
}

UnixImeFocus(r: *WindowRec, focused: bool) {
    if Target.os == core.Os.Linux {
        X11FocusWindow(r, focused)
        return
    }
    if Target.os == core.Os.Macos {
        unsafe "r is owned on the Unix thread" {
            if !focused && (*r).unix_marked {
                (*r).unix_marked = false
                empty: [0]u8 = []
                EmitImeBytes(r, sys.Now(), TagImePreedit, &empty, 0, 0)
            }
        }
    }
}

ApplyUnixImeRect(r: *WindowRec, w: uint) {
    _ = w
    if Target.os == core.Os.Linux {
        WlUpdateImeRect(r)
        X11UpdateImeRect(r)
        return
    }
    // macOS queries WindowRec.ime_x/y/w/h dynamically inside firstRectForCharacterRange:actualRange:.
}
