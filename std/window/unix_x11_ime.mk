// Why: X11 needs an input context to place an IME composition at
// the active window and caret.
//
// What: X11 input-method loading, focus, caret positioning, and cleanup.
//
// How: resolve Xlib on the Unix window thread and keep XIM and XIC
// handles on the window record until cleanup.

import std.atomic
import std.core
import std.raw
import std.rt
import std.sys

// ============================================================================
// Linux X11 (XIM / XIC spot positioning & focus)
// ============================================================================

struct X11Point {
    x: i16
    y: i16
}

struct X11Api {
    xopen_im: uint
    xclose_im: uint
    xcreate_ic: uint
    xset_ic_values: uint
    xva_list: uint
    xdestroy_ic: uint
    xset_ic_focus: uint
    xunset_ic_focus: uint
    xfree: uint
}

var X11Ptr: atomic.Atomic[uint] = atomic.Atomic[uint].New(0)
var X11Failed: atomic.Atomic[u8] = atomic.Atomic[u8].New(0)

X11(): *X11Api {
    unsafe "X11Ptr stays allocated on ProcessHeap after EnsureX11Api succeeds" {
        return raw.FromAddr[X11Api](X11Ptr.Load(atomic.Acquire))
    }
}

var XStrInputStyle: [11]u8 = [105, 110, 112, 117, 116, 83, 116, 121, 108, 101, 0]
var XStrClientWin: [13]u8 = [99, 108, 105, 101, 110, 116, 87, 105, 110, 100, 111, 119, 0]
var XStrFocusWin: [12]u8 = [102, 111, 99, 117, 115, 87, 105, 110, 100, 111, 119, 0]
var XStrPreeditAttr: [18]u8 = [
    112,
    114,
    101,
    101,
    100,
    105,
    116,
    65,
    116,
    116,
    114,
    105,
    98,
    117,
    116,
    101,
    115,
    0,
]
var XStrSpotLoc: [13]u8 = [115, 112, 111, 116, 76, 111, 99, 97, 116, 105, 111, 110, 0]

X11Fail(h: uint): bool {
    if h != 0 {
        sys.DlClose(h)
    }
    X11Failed.Store(1, atomic.Release)
    return false
}

X11Sym(h: uint, name: str): ?uint {
    s := GlfwSymbol(h, name) else return none
    return some(s)
}

EnsureX11Api(): bool {
    if Target.os != core.Os.Linux {
        return false
    }
    if X11Ptr.Load(atomic.Acquire) != 0 {
        return true
    }
    if X11Failed.Load(atomic.Acquire) != 0 {
        return false
    }
    lib := sys.DlOpen("libX11.so.6", 0)
    if lib.err != core.SysErr.None {
        return X11Fail(0)
    }
    h := Trunc[uint](lib.value)
    s_open := X11Sym(h, "XOpenIM") else return X11Fail(h)
    s_close := X11Sym(h, "XCloseIM") else return X11Fail(h)
    s_create := X11Sym(h, "XCreateIC") else return X11Fail(h)
    s_setv := X11Sym(h, "XSetICValues") else return X11Fail(h)
    s_va := X11Sym(h, "XVaCreateNestedList") else return X11Fail(h)
    s_dest := X11Sym(h, "XDestroyIC") else return X11Fail(h)
    s_foc := X11Sym(h, "XSetICFocus") else return X11Fail(h)
    s_unfoc := X11Sym(h, "XUnsetICFocus") else return X11Fail(h)
    s_free := X11Sym(h, "XFree") else return X11Fail(h)
    unsafe "libX11 function addresses live for the lifetime of the process" {
        mem := rt.ProcessHeap().Alloc().Bytes(SizeOf[X11Api](), AlignOf[X11Api]())
        if raw.IsNull(mem) {
            return X11Fail(h)
        }
        x := raw.PtrCast[u8, X11Api](mem)
        raw.Write(x, X11Api(
            xopen_im: s_open,
            xclose_im: s_close,
            xcreate_ic: s_create,
            xset_ic_values: s_setv,
            xva_list: s_va,
            xdestroy_ic: s_dest,
            xset_ic_focus: s_foc,
            xunset_ic_focus: s_unfoc,
            xfree: s_free,
        ))
        X11Ptr.Store(raw.Addr(x), atomic.Release)
        return true
    }
}

X11TryInitWindow(r: *WindowRec, w: uint) {
    if Target.os != core.Os.Linux {
        return
    }
    unsafe "Glfw() is live on the Linux window thread" {
        g := Glfw()
        if (*g).get_x11_display == 0 || (*g).get_x11_window == 0 {
            return
        }
        dpy := raw.FnFromAddr[fn(): uint]((*g).get_x11_display)()
        xwin := raw.FnFromAddr[fn(uint): uint]((*g).get_x11_window)(w)
        if dpy == 0 || xwin == 0 || !EnsureX11Api() {
            return
        }
        x := X11()
        xim := raw.FnFromAddr[fn(uint, uint, uint, uint): uint]((*x).xopen_im)(dpy, 0, 0, 0)
        if xim == 0 {
            return
        }
        // XIMPreeditNothing | XIMStatusNothing = 0x0008 | 0x0400 = 0x0408.
        xic := raw.FnFromAddr[fn(
            uint,
            *u8,
            i32,
            *u8,
            uint,
            *u8,
            uint,
            uint,
        ): uint]((*x).xcreate_ic)(
            xim,
            raw.Data(&XStrInputStyle),
            0x0408,
            raw.Data(&XStrClientWin),
            xwin,
            raw.Data(&XStrFocusWin),
            xwin,
            0,
        )
        if xic == 0 {
            _ = raw.FnFromAddr[fn(uint): i32]((*x).xclose_im)(xim)
            return
        }
        (*r).unix_ime_ctx = xic
        (*r).unix_touch_aux = xim
    }
}

X11FocusWindow(r: *WindowRec, focused: bool) {
    if X11Ptr.Load(atomic.Acquire) == 0 {
        return
    }
    unsafe "r is live on the Linux window thread" {
        xic := (*r).unix_ime_ctx
        if xic == 0 {
            return
        }
        x := X11()
        if focused {
            raw.FnFromAddr[fn(uint)]((*x).xset_ic_focus)(xic)
        } else {
            raw.FnFromAddr[fn(uint)]((*x).xunset_ic_focus)(xic)
        }
    }
}

X11UpdateImeRect(r: *WindowRec) {
    if X11Ptr.Load(atomic.Acquire) == 0 {
        return
    }
    unsafe "r is live on the Linux window thread" {
        xic := (*r).unix_ime_ctx
        if xic == 0 {
            return
        }
        x := X11()
        var pt := X11Point(x: Trunc[i16]((*r).ime_x), y: Trunc[i16]((*r).ime_y + (*r).ime_h))
        nested := raw.FnFromAddr[fn(i32, *u8, *X11Point, uint): uint]((*x).xva_list)(
            0,
            raw.Data(&XStrSpotLoc),
            raw.OfMut(mut pt),
            0,
        )
        if nested != 0 {
            _ = raw.FnFromAddr[fn(uint, *u8, uint, uint): *u8]((*x).xset_ic_values)(
                xic,
                raw.Data(&XStrPreeditAttr),
                nested,
                0,
            )
            _ = raw.FnFromAddr[fn(uint): i32]((*x).xfree)(nested)
        }
    }
}

X11CleanupWindow(r: *WindowRec) {
    if X11Ptr.Load(atomic.Acquire) == 0 {
        return
    }
    unsafe "r owns unix_ime_ctx and unix_touch_aux when X11 is active" {
        x := X11()
        if (*r).unix_ime_ctx != 0 {
            raw.FnFromAddr[fn(uint)]((*x).xdestroy_ic)((*r).unix_ime_ctx)
            (*r).unix_ime_ctx = 0
        }
        if (*r).unix_touch_aux != 0 {
            _ = raw.FnFromAddr[fn(uint): i32]((*x).xclose_im)((*r).unix_touch_aux)
            (*r).unix_touch_aux = 0
        }
    }
}
