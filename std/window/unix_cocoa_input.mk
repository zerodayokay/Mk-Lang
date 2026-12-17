// Why: Cocoa supplies IME composition, touch and display details
// through the native view and screen behind a GLFW window.
//
// What: Cocoa window hooks, text input and touch callbacks, and
// MacRefineMonitorInfo.
//
// How: resolve the Objective-C runtime on the Unix window thread,
// install callbacks on the GLFW view, and query its screen directly.

import std.atomic
import std.core
import std.raw
import std.rt
import std.sys

// ============================================================================
// macOS Cocoa (NSTextInputClient swizzle, NSEvent touch IDs, ProMotion Hz)
// ============================================================================

struct NsRange {
    location: u64
    length: u64
}

struct NsPoint {
    x: f64
    y: f64
}

struct NsSize {
    width: f64
    height: f64
}

struct NsRect {
    origin: NsPoint
    size: NsSize
}

struct MacTouchSlot {
    used: bool
    identity: uint
    id: u32
}

struct MacTouchState {
    next_id: u32
    slots: [32]MacTouchSlot
}

struct MacApi {
    swizzled: bool
    msg_send: uint
    msg_send_stret: uint
    get_class: uint
    sel_reg: uint
    get_method: uint
    method_get_imp: uint
    method_set_imp: uint
    class_add_method: uint
    sel_screen: uint
    sel_backing_scale: uint
    sel_max_fps: uint
    sel_responds: uint
    sel_content_view: uint
    sel_window: uint
    sel_string: uint
    sel_utf8: uint
    sel_len_enc: uint
    sel_bounds: uint
    sel_is_flipped: uint
    sel_conv_to_screen: uint
    sel_all_touches: uint
    sel_touches_phase: uint
    sel_all_objs: uint
    sel_count: uint
    sel_obj_at: uint
    sel_identity: uint
    sel_loc_in_view: uint
    orig_set_marked: uint
    orig_unmark: uint
    orig_insert_text: uint
    orig_first_rect: uint
    orig_touches_began: uint
    orig_touches_moved: uint
    orig_touches_ended: uint
    orig_touches_cancelled: uint
}

var MacPtr: atomic.Atomic[uint] = atomic.Atomic[uint].New(0)
var MacFailed: atomic.Atomic[u8] = atomic.Atomic[u8].New(0)

Mac(): *MacApi {
    unsafe "MacPtr stays allocated on ProcessHeap after EnsureMacApi succeeds" {
        return raw.FromAddr[MacApi](MacPtr.Load(atomic.Acquire))
    }
}

var MacStrLib: [25]u8 = [
    47,
    117,
    115,
    114,
    47,
    108,
    105,
    98,
    47,
    108,
    105,
    98,
    111,
    98,
    106,
    99,
    46,
    65,
    46,
    100,
    121,
    108,
    105,
    98,
    0,
]
var MacSelScreen: [7]u8 = [115, 99, 114, 101, 101, 110, 0]
var MacSelScale: [19]u8 = [
    98,
    97,
    99,
    107,
    105,
    110,
    103,
    83,
    99,
    97,
    108,
    101,
    70,
    97,
    99,
    116,
    111,
    114,
    0,
]
var MacSelFps: [23]u8 = [
    109,
    97,
    120,
    105,
    109,
    117,
    109,
    70,
    114,
    97,
    109,
    101,
    115,
    80,
    101,
    114,
    83,
    101,
    99,
    111,
    110,
    100,
    0,
]
var MacSelResponds: [20]u8 = [
    114,
    101,
    115,
    112,
    111,
    110,
    100,
    115,
    84,
    111,
    83,
    101,
    108,
    101,
    99,
    116,
    111,
    114,
    58,
    0,
]
var MacSelContentView: [12]u8 = [99, 111, 110, 116, 101, 110, 116, 86, 105, 101, 119, 0]
var MacSelWindow: [7]u8 = [119, 105, 110, 100, 111, 119, 0]
var MacSelString: [7]u8 = [115, 116, 114, 105, 110, 103, 0]
var MacSelUtf8: [11]u8 = [85, 84, 70, 56, 83, 116, 114, 105, 110, 103, 0]
var MacSelBounds: [7]u8 = [98, 111, 117, 110, 100, 115, 0]
var MacSelFlipped: [10]u8 = [105, 115, 70, 108, 105, 112, 112, 101, 100, 0]
var MacSelAllObjs: [11]u8 = [97, 108, 108, 79, 98, 106, 101, 99, 116, 115, 0]
var MacSelCount: [6]u8 = [99, 111, 117, 110, 116, 0]
var MacSelObjAt: [15]u8 = [111, 98, 106, 101, 99, 116, 65, 116, 73, 110, 100, 101, 120, 58, 0]
var MacSelIdentity: [9]u8 = [105, 100, 101, 110, 116, 105, 116, 121, 0]
var MacSelLocInView: [16]u8 = [
    108,
    111,
    99,
    97,
    116,
    105,
    111,
    110,
    73,
    110,
    86,
    105,
    101,
    119,
    58,
    0,
]
var MacClsView: [16]u8 = [71, 76, 70, 87, 67, 111, 110, 116, 101, 110, 116, 86, 105, 101, 119, 0]
var MacSelUnmark: [11]u8 = [117, 110, 109, 97, 114, 107, 84, 101, 120, 116, 0]
var MacSelInsert: [29]u8 = [
    105,
    110,
    115,
    101,
    114,
    116,
    84,
    101,
    120,
    116,
    58,
    114,
    101,
    112,
    108,
    97,
    99,
    101,
    109,
    101,
    110,
    116,
    82,
    97,
    110,
    103,
    101,
    58,
    0,
]
var MacSelTouchBegan: [23]u8 = [
    116,
    111,
    117,
    99,
    104,
    101,
    115,
    66,
    101,
    103,
    97,
    110,
    87,
    105,
    116,
    104,
    69,
    118,
    101,
    110,
    116,
    58,
    0,
]
var MacSelTouchMoved: [23]u8 = [
    116,
    111,
    117,
    99,
    104,
    101,
    115,
    77,
    111,
    118,
    101,
    100,
    87,
    105,
    116,
    104,
    69,
    118,
    101,
    110,
    116,
    58,
    0,
]
var MacSelTouchEnded: [23]u8 = [
    116,
    111,
    117,
    99,
    104,
    101,
    115,
    69,
    110,
    100,
    101,
    100,
    87,
    105,
    116,
    104,
    69,
    118,
    101,
    110,
    116,
    58,
    0,
]
var MacSelTouchCancelled: [27]u8 = [
    116,
    111,
    117,
    99,
    104,
    101,
    115,
    67,
    97,
    110,
    99,
    101,
    108,
    108,
    101,
    100,
    87,
    105,
    116,
    104,
    69,
    118,
    101,
    110,
    116,
    58,
    0,
]

var MacStrLenEncZ: [28]u8 = [
    108,
    101,
    110,
    103,
    116,
    104,
    79,
    102,
    66,
    121,
    116,
    101,
    115,
    85,
    115,
    105,
    110,
    103,
    69,
    110,
    99,
    111,
    100,
    105,
    110,
    103,
    58,
    0,
]
var MacStrConvScreenZ: [21]u8 = [
    99,
    111,
    110,
    118,
    101,
    114,
    116,
    82,
    101,
    99,
    116,
    84,
    111,
    83,
    99,
    114,
    101,
    101,
    110,
    58,
    0,
]
var MacStrTouchesPhaseZ: [29]u8 = [
    116,
    111,
    117,
    99,
    104,
    101,
    115,
    77,
    97,
    116,
    99,
    104,
    105,
    110,
    103,
    80,
    104,
    97,
    115,
    101,
    58,
    105,
    110,
    86,
    105,
    101,
    119,
    58,
    0,
]
var MacStrSetMarkedZ: [46]u8 = [
    115,
    101,
    116,
    77,
    97,
    114,
    107,
    101,
    100,
    84,
    101,
    120,
    116,
    58,
    115,
    101,
    108,
    101,
    99,
    116,
    101,
    100,
    82,
    97,
    110,
    103,
    101,
    58,
    114,
    101,
    112,
    108,
    97,
    99,
    101,
    109,
    101,
    110,
    116,
    82,
    97,
    110,
    103,
    101,
    58,
    0,
]
var MacStrFirstRectZ: [40]u8 = [
    102,
    105,
    114,
    115,
    116,
    82,
    101,
    99,
    116,
    70,
    111,
    114,
    67,
    104,
    97,
    114,
    97,
    99,
    116,
    101,
    114,
    82,
    97,
    110,
    103,
    101,
    58,
    97,
    99,
    116,
    117,
    97,
    108,
    82,
    97,
    110,
    103,
    101,
    58,
    0,
]
var MacStrTypeVoidEvent: [8]u8 = [118, 64, 58, 64, 0, 0, 0, 0]

MacSym(h: uint, name: str): ?uint {
    s := GlfwSymbol(h, name) else return none
    return some(s)
}

MacFail(): bool {
    MacFailed.Store(1, atomic.Release)
    return false
}

EnsureMacApi(): bool {
    if Target.os != core.Os.Macos {
        return false
    }
    if MacPtr.Load(atomic.Acquire) != 0 {
        return true
    }
    if MacFailed.Load(atomic.Acquire) != 0 {
        return false
    }
    lib := sys.DlOpen("/usr/lib/libobjc.A.dylib", 0)
    if lib.err != core.SysErr.None {
        return MacFail()
    }
    h := Trunc[uint](lib.value)
    s_send := MacSym(h, "objc_msgSend") else return MacFail()
    s_cls := MacSym(h, "objc_getClass") else return MacFail()
    s_sel := MacSym(h, "sel_registerName") else return MacFail()
    s_gm := MacSym(h, "class_getInstanceMethod") else return MacFail()
    s_mi := MacSym(h, "method_getImplementation") else return MacFail()
    s_msi := MacSym(h, "method_setImplementation") else return MacFail()
    s_cam := MacSym(h, "class_addMethod") else return MacFail()
    s_stret := GlfwSymbol(h, "objc_msgSend_stret") else { 0 }
    unsafe "libobjc symbols stay loaded in the process" {
        mem := rt.ProcessHeap().Alloc().Bytes(SizeOf[MacApi](), AlignOf[MacApi]())
        if raw.IsNull(mem) {
            return MacFail()
        }
        mc := raw.PtrCast[u8, MacApi](mem)
        sel_reg := raw.FnFromAddr[fn(*u8): uint](s_sel)
        raw.Write(mc, MacApi(
            swizzled: false,
            msg_send: s_send,
            msg_send_stret: if s_stret != 0 { s_stret } else { s_send },
            get_class: s_cls,
            sel_reg: s_sel,
            get_method: s_gm,
            method_get_imp: s_mi,
            method_set_imp: s_msi,
            class_add_method: s_cam,
            sel_screen: sel_reg(raw.Data(&MacSelScreen)),
            sel_backing_scale: sel_reg(raw.Data(&MacSelScale)),
            sel_max_fps: sel_reg(raw.Data(&MacSelFps)),
            sel_responds: sel_reg(raw.Data(&MacSelResponds)),
            sel_content_view: sel_reg(raw.Data(&MacSelContentView)),
            sel_window: sel_reg(raw.Data(&MacSelWindow)),
            sel_string: sel_reg(raw.Data(&MacSelString)),
            sel_utf8: sel_reg(raw.Data(&MacSelUtf8)),
            sel_len_enc: sel_reg(raw.Data(&MacStrLenEncZ)),
            sel_bounds: sel_reg(raw.Data(&MacSelBounds)),
            sel_is_flipped: sel_reg(raw.Data(&MacSelFlipped)),
            sel_conv_to_screen: sel_reg(raw.Data(&MacStrConvScreenZ)),
            sel_all_touches: 0,
            sel_touches_phase: sel_reg(raw.Data(&MacStrTouchesPhaseZ)),
            sel_all_objs: sel_reg(raw.Data(&MacSelAllObjs)),
            sel_count: sel_reg(raw.Data(&MacSelCount)),
            sel_obj_at: sel_reg(raw.Data(&MacSelObjAt)),
            sel_identity: sel_reg(raw.Data(&MacSelIdentity)),
            sel_loc_in_view: sel_reg(raw.Data(&MacSelLocInView)),
            orig_set_marked: 0,
            orig_unmark: 0,
            orig_insert_text: 0,
            orig_first_rect: 0,
            orig_touches_began: 0,
            orig_touches_moved: 0,
            orig_touches_ended: 0,
            orig_touches_cancelled: 0,
        ))
        MacPtr.Store(raw.Addr(mc), atomic.Release)
        return true
    }
}

MacFindRecByView(ns_view: uint): *WindowRec {
    if ns_view == 0 || MacPtr.Load(atomic.Acquire) == 0 {
        unsafe "null sentinel on non-match" {
            return raw.Null[WindowRec]()
        }
    }
    unsafe "ns_view is a live GLFWContentView on carrier zero" {
        mc := Mac()
        ns_win := raw.FnFromAddr[fn(uint, uint): uint]((*mc).msg_send)(ns_view, (*mc).sel_window)
        if ns_win == 0 {
            return raw.Null[WindowRec]()
        }
        var cur := ThreadWinHead.Load(atomic.Relaxed)
        for cur != 0 {
            r := raw.FromAddr[WindowRec](cur)
            if (*r).unix_ime_ctx == ns_win {
                return r
            }
            cur = (*r).win_next
        }
        return raw.Null[WindowRec]()
    }
}

MacExtractUtf8(obj: uint): (ptr: *u8, len: int) {
    if obj == 0 || MacPtr.Load(atomic.Acquire) == 0 {
        return (ptr: DanglingBytes(), len: 0)
    }
    unsafe "obj is an Objective-C NSString or NSAttributedString" {
        mc := Mac()
        var ns_str := obj
        has_string := raw.FnFromAddr[fn(uint, uint, uint): u8]((*mc).msg_send)(
            obj,
            (*mc).sel_responds,
            (*mc).sel_string,
        )
        if has_string != 0 {
            ns_str = raw.FnFromAddr[fn(uint, uint): uint]((*mc).msg_send)(obj, (*mc).sel_string)
        }
        if ns_str == 0 {
            return (ptr: DanglingBytes(), len: 0)
        }
        // NSUTF8StringEncoding = 4.
        n := raw.FnFromAddr[fn(uint, uint, u64): uint]((*mc).msg_send)(ns_str, (*mc).sel_len_enc, 4)
        cptr := raw.FnFromAddr[fn(uint, uint): *u8]((*mc).msg_send)(ns_str, (*mc).sel_utf8)
        if raw.IsNull(cptr) || n == 0 {
            return (ptr: DanglingBytes(), len: 0)
        }
        return (ptr: cptr, len: Cast[int](n))
    }
}

MacUtf8ByteOffsetAtUtf16(bytes: []u8, utf16_idx: u64): int {
    var i := 0
    var units: u64 = 0
    n := bytes.Len()
    for i < n && units < utf16_idx {
        b0 := u32(bytes[i])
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
    return i
}

MacCountScalars(bytes: []u8): int {
    var i := 0
    var count := 0
    n := bytes.Len()
    for i < n {
        b0 := u32(bytes[i])
        count += 1
        if b0 < 0x80 { i += 1 } else if (b0 & 0xE0) == 0xC0 { i += 2 } else if (b0 & 0xF0) == 0xE0 { i += 3 } else { i += 4 }
    }
    return count
}

MacOnSetMarkedText(
    self_view: uint,
    sel: uint,
    str_obj: uint,
    sel_range: NsRange,
    rep_range: NsRange,
) {
    unsafe "called by Cocoa AppKit on carrier zero with GLFWContentView self_view" {
        r := MacFindRecByView(self_view)
        if !raw.IsNull(r) {
            got := MacExtractUtf8(str_obj)
            if got.len > 0 && !raw.IsNull(got.ptr) {
                raw_s := raw.Slice(got.ptr, got.len)
                if IsValidUtf8Slice(raw_s) {
                    cs := MacUtf8ByteOffsetAtUtf16(raw_s, sel_range.location)
                    ce := MacUtf8ByteOffsetAtUtf16(raw_s, sel_range.location + sel_range.length)
                    (*r).unix_marked = true
                    EmitImeBytes(r, sys.Now(), TagImePreedit, raw_s, cs, ce)
                }
            } else {
                (*r).unix_marked = false
                empty: [0]u8 = []
                EmitImeBytes(r, sys.Now(), TagImePreedit, &empty, 0, 0)
            }
        }
        mc := Mac()
        if (*mc).orig_set_marked != 0 {
            raw.FnFromAddr[fn(uint, uint, uint, NsRange, NsRange)]((*mc).orig_set_marked)(
                self_view,
                sel,
                str_obj,
                sel_range,
                rep_range,
            )
        }
    }
}

MacOnUnmarkText(self_view: uint, sel: uint) {
    unsafe "called by Cocoa AppKit on carrier zero" {
        r := MacFindRecByView(self_view)
        if !raw.IsNull(r) && (*r).unix_marked {
            (*r).unix_marked = false
            empty: [0]u8 = []
            EmitImeBytes(r, sys.Now(), TagImePreedit, &empty, 0, 0)
        }
        mc := Mac()
        if (*mc).orig_unmark != 0 {
            raw.FnFromAddr[fn(uint, uint)]((*mc).orig_unmark)(self_view, sel)
        }
    }
}

MacOnInsertText(self_view: uint, sel: uint, str_obj: uint, rep_range: NsRange) {
    unsafe "called by Cocoa AppKit on carrier zero" {
        r := MacFindRecByView(self_view)
        if !raw.IsNull(r) {
            got := MacExtractUtf8(str_obj)
            if got.len > 0 && !raw.IsNull(got.ptr) {
                raw_s := raw.Slice(got.ptr, got.len)
                if IsValidUtf8Slice(raw_s) && ((*r).unix_marked || MacCountScalars(raw_s) > 1) {
                    (*r).unix_marked = false
                    EmitImeBytes(r, sys.Now(), TagImeCommit, raw_s, 0, 0)
                    return
                }
            } else if (*r).unix_marked {
                (*r).unix_marked = false
                empty: [0]u8 = []
                EmitImeBytes(r, sys.Now(), TagImePreedit, &empty, 0, 0)
            }
        }
        mc := Mac()
        if (*mc).orig_insert_text != 0 {
            raw.FnFromAddr[fn(uint, uint, uint, NsRange)]((*mc).orig_insert_text)(
                self_view,
                sel,
                str_obj,
                rep_range,
            )
        }
    }
}

MacMsgRect(obj: uint, sel: uint): NsRect {
    unsafe "Mac() msg_send / msg_send_stret matches target C ABI for NsRect" {
        mc := Mac()
        if Target.arch == core.Arch.Arm64 {
            return raw.FnFromAddr[fn(uint, uint): NsRect]((*mc).msg_send)(obj, sel)
        }
        return raw.FnFromAddr[fn(uint, uint): NsRect]((*mc).msg_send_stret)(obj, sel)
    }
}

MacConvRectToScreen(win: uint, rect: NsRect): NsRect {
    unsafe "Mac() msg_send / msg_send_stret matches target C ABI for NsRect" {
        mc := Mac()
        if Target.arch == core.Arch.Arm64 {
            return raw.FnFromAddr[fn(uint, uint, NsRect): NsRect]((*mc).msg_send)(
                win,
                (*mc).sel_conv_to_screen,
                rect,
            )
        }
        return raw.FnFromAddr[fn(uint, uint, NsRect): NsRect]((*mc).msg_send_stret)(
            win,
            (*mc).sel_conv_to_screen,
            rect,
        )
    }
}

MacOnFirstRect(self_view: uint, sel: uint, range: NsRange, actual: *NsRange): NsRect {
    unsafe "called by Cocoa AppKit on carrier zero" {
        mc := Mac()
        r := MacFindRecByView(self_view)
        if !raw.IsNull(r) {
            sx := if (*r).unix_pixel_scale[0] > 0.0 { (*r).unix_pixel_scale[0] } else { 1.0 }
            sy := if (*r).unix_pixel_scale[1] > 0.0 { (*r).unix_pixel_scale[1] } else { 1.0 }
            lx := Cast[f64]((*r).ime_x) / sx
            ly := Cast[f64]((*r).ime_y) / sy
            lw := Cast[f64]((*r).ime_w) / sx
            lh := Cast[f64]((*r).ime_h) / sy
            bounds := MacMsgRect(self_view, (*mc).sel_bounds)
            flipped := raw.FnFromAddr[fn(uint, uint): u8]((*mc).msg_send)(
                self_view,
                (*mc).sel_is_flipped,
            ) != 0
            cy := if flipped { ly } else { bounds.size.height - (ly + lh) }
            local_rc := NsRect(origin: NsPoint(x: lx, y: cy), size: NsSize(width: lw, height: lh))
            if !raw.IsNull(actual) {
                raw.Write(actual, range)
            }
            return MacConvRectToScreen((*r).unix_ime_ctx, local_rc)
        }
        if (*mc).orig_first_rect != 0 {
            return raw.FnFromAddr[fn(uint, uint, NsRange, *NsRange): NsRect]((*mc).orig_first_rect)(
                self_view,
                sel,
                range,
                actual,
            )
        }
        return NsRect(origin: NsPoint(x: 0.0, y: 0.0), size: NsSize(width: 0.0, height: 0.0))
    }
}

MacMapTouchId(ts: *MacTouchState, identity: uint, phase: TouchPhase): u32 {
    unsafe "ts belongs to the active window on carrier zero" {
        for i in 0..32 {
            if (*ts).slots[i].used && (*ts).slots[i].identity == identity {
                tid := (*ts).slots[i].id
                match phase {
                    TouchPhase.End | TouchPhase.Cancel { (*ts).slots[i].used = false }
                    _ {}
                }
                return tid
            }
        }
        for i in 0..32 {
            if !(*ts).slots[i].used {
                (*ts).next_id += 1
                if (*ts).next_id == 0 {
                    (*ts).next_id = 1
                }
                tid := (*ts).next_id
                match phase {
                    TouchPhase.End | TouchPhase.Cancel { return tid }
                    _ {
                        (*ts).slots[i] = MacTouchSlot(used: true, identity, id: tid)
                        return tid
                    }
                }
            }
        }
        return 1
    }
}

MacDispatchTouchEvent(self_view: uint, ns_event: uint, phase: TouchPhase, ns_phase_mask: u64) {
    unsafe "self_view and ns_event are live Objective-C objects on carrier zero" {
        r := MacFindRecByView(self_view)
        if raw.IsNull(r) || (*r).unix_touch_aux == 0 {
            return
        }
        mc := Mac()
        ts := raw.FromAddr[MacTouchState]((*r).unix_touch_aux)
        set_obj := raw.FnFromAddr[fn(uint, uint, u64, uint): uint]((*mc).msg_send)(
            ns_event,
            (*mc).sel_touches_phase,
            ns_phase_mask,
            self_view,
        )
        if set_obj == 0 {
            return
        }
        arr := raw.FnFromAddr[fn(uint, uint): uint]((*mc).msg_send)(set_obj, (*mc).sel_all_objs)
        if arr == 0 {
            return
        }
        cnt := raw.FnFromAddr[fn(uint, uint): uint]((*mc).msg_send)(arr, (*mc).sel_count)
        bounds := MacMsgRect(self_view, (*mc).sel_bounds)
        flipped := raw.FnFromAddr[fn(uint, uint): u8]((*mc).msg_send)(
            self_view,
            (*mc).sel_is_flipped,
        ) != 0
        at := sys.Now()
        immediate := match phase {
            TouchPhase.Move { false }
            _ { true }
        }
        for i in 0..Cast[int](cnt) {
            touch_obj := raw.FnFromAddr[fn(uint, uint, uint): uint]((*mc).msg_send)(
                arr,
                (*mc).sel_obj_at,
                Cast[uint](i),
            )
            if touch_obj == 0 {
                continue
            }
            ident := raw.FnFromAddr[fn(uint, uint): uint]((*mc).msg_send)(
                touch_obj,
                (*mc).sel_identity,
            )
            pt := raw.FnFromAddr[fn(uint, uint, uint): NsPoint]((*mc).msg_send)(
                touch_obj,
                (*mc).sel_loc_in_view,
                self_view,
            )
            ly := if flipped { pt.y } else { bounds.size.height - pt.y }
            px := Cast[f32](pt.x * (*r).unix_pixel_scale[0])
            py := Cast[f32](ly * (*r).unix_pixel_scale[1])
            tid := MacMapTouchId(ts, ident, phase)
            EmitEvent(r, at, EventKind.Touch(phase, x: px, y: py, id: tid), immediate)
        }
    }
}

MacOnTouchesBegan(self_view: uint, sel: uint, ev: uint) {
    MacDispatchTouchEvent(self_view, ev, TouchPhase.Begin, 1)
    unsafe "calls saved AppKit IMP on carrier zero" {
        orig := (*Mac()).orig_touches_began
        if orig != 0 {
            raw.FnFromAddr[fn(uint, uint, uint)](orig)(self_view, sel, ev)
        }
    }
}

MacOnTouchesMoved(self_view: uint, sel: uint, ev: uint) {
    MacDispatchTouchEvent(self_view, ev, TouchPhase.Move, 2)
    unsafe "calls saved AppKit IMP on carrier zero" {
        orig := (*Mac()).orig_touches_moved
        if orig != 0 {
            raw.FnFromAddr[fn(uint, uint, uint)](orig)(self_view, sel, ev)
        }
    }
}

MacOnTouchesEnded(self_view: uint, sel: uint, ev: uint) {
    MacDispatchTouchEvent(self_view, ev, TouchPhase.End, 8)
    unsafe "calls saved AppKit IMP on carrier zero" {
        orig := (*Mac()).orig_touches_ended
        if orig != 0 {
            raw.FnFromAddr[fn(uint, uint, uint)](orig)(self_view, sel, ev)
        }
    }
}

MacOnTouchesCancelled(self_view: uint, sel: uint, ev: uint) {
    MacDispatchTouchEvent(self_view, ev, TouchPhase.Cancel, 16)
    unsafe "calls saved AppKit IMP on carrier zero" {
        orig := (*Mac()).orig_touches_cancelled
        if orig != 0 {
            raw.FnFromAddr[fn(uint, uint, uint)](orig)(self_view, sel, ev)
        }
    }
}

MacSwizzleMethod(mc: *MacApi, cls: uint, sel_name: *u8, new_imp: uint, orig_out: *uint) {
    unsafe "called once during Cocoa setup on carrier zero" {
        sel := raw.FnFromAddr[fn(*u8): uint]((*mc).sel_reg)(sel_name)
        m := raw.FnFromAddr[fn(uint, uint): uint]((*mc).get_method)(cls, sel)
        if m != 0 {
            raw.Write(
                orig_out,
                raw.FnFromAddr[fn(uint, uint): uint]((*mc).method_set_imp)(m, new_imp),
            )
        } else {
            _ = raw.FnFromAddr[fn(uint, uint, uint, *u8): u8]((*mc).class_add_method)(
                cls,
                sel,
                new_imp,
                raw.Data(&MacStrTypeVoidEvent),
            )
        }
    }
}

MacInstallSwizzles() {
    if !EnsureMacApi() {
        return
    }
    unsafe "installs Objective-C IMP overrides on GLFWContentView on carrier zero" {
        mc := Mac()
        if (*mc).swizzled {
            return
        }
        (*mc).swizzled = true
        cls := raw.FnFromAddr[fn(*u8): uint]((*mc).get_class)(raw.Data(&MacClsView))
        if cls == 0 {
            return
        }
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacStrSetMarkedZ),
            FnToUint(MacOnSetMarkedText),
            raw.OfMut(mut (*mc).orig_set_marked),
        )
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacSelUnmark),
            FnToUint(MacOnUnmarkText),
            raw.OfMut(mut (*mc).orig_unmark),
        )
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacSelInsert),
            FnToUint(MacOnInsertText),
            raw.OfMut(mut (*mc).orig_insert_text),
        )
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacStrFirstRectZ),
            FnToUint(MacOnFirstRect),
            raw.OfMut(mut (*mc).orig_first_rect),
        )
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacSelTouchBegan),
            FnToUint(MacOnTouchesBegan),
            raw.OfMut(mut (*mc).orig_touches_began),
        )
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacSelTouchMoved),
            FnToUint(MacOnTouchesMoved),
            raw.OfMut(mut (*mc).orig_touches_moved),
        )
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacSelTouchEnded),
            FnToUint(MacOnTouchesEnded),
            raw.OfMut(mut (*mc).orig_touches_ended),
        )
        MacSwizzleMethod(
            mc,
            cls,
            raw.Data(&MacSelTouchCancelled),
            FnToUint(MacOnTouchesCancelled),
            raw.OfMut(mut (*mc).orig_touches_cancelled),
        )
    }
}

MacInitWindow(r: *WindowRec, w: uint) {
    if Target.os != core.Os.Macos {
        return
    }
    unsafe "Glfw() is live on carrier zero" {
        g := Glfw()
        if (*g).get_cocoa_window == 0 || !EnsureMacApi() {
            return
        }
        ns_win := raw.FnFromAddr[fn(uint): uint]((*g).get_cocoa_window)(w)
        if ns_win == 0 {
            return
        }
        MacInstallSwizzles()
        (*r).unix_ime_ctx = ns_win
        ts_ptr := rt.ProcessHeap().Alloc().Bytes(SizeOf[MacTouchState](), AlignOf[MacTouchState]())
        if !raw.IsNull(ts_ptr) {
            ts := raw.PtrCast[u8, MacTouchState](ts_ptr)
            raw.Write(
                ts,
                MacTouchState(
                    next_id: 0,
                    slots: [Zero[MacTouchSlot](); 32],
                ),
            )
            (*r).unix_touch_aux = raw.Addr(ts)
        }
    }
}

MacCleanupWindow(r: *WindowRec) {
    unsafe "r owns unix_touch_aux on macOS" {
        (*r).unix_ime_ctx = 0
        if (*r).unix_touch_aux != 0 {
            rt.ProcessHeap().Alloc().FreeBytes(
                raw.FromAddr[u8]((*r).unix_touch_aux),
                SizeOf[MacTouchState](),
                AlignOf[MacTouchState](),
            )
            (*r).unix_touch_aux = 0
        }
    }
}

MacRefineMonitorInfo(w: uint, scale: mut f32, hz: mut int, mw: mut int, mh: mut int) {
    if Target.os != core.Os.Macos {
        return
    }
    unsafe "Glfw() and Mac API run on carrier zero" {
        g := Glfw()
        if (*g).get_cocoa_window == 0 || !EnsureMacApi() {
            return
        }
        ns_win := raw.FnFromAddr[fn(uint): uint]((*g).get_cocoa_window)(w)
        if ns_win == 0 {
            return
        }
        mc := Mac()
        scr := raw.FnFromAddr[fn(uint, uint): uint]((*mc).msg_send)(ns_win, (*mc).sel_screen)
        if scr == 0 {
            return
        }
        bs := raw.FnFromAddr[fn(uint, uint): f64]((*mc).msg_send)(scr, (*mc).sel_backing_scale)
        if bs > 0.0 {
            *scale = Cast[f32](bs)
            if *mw > 0 && *mh > 0 {
                *mw = Cast[int](Cast[f64](*mw) * bs + 0.5)
                *mh = Cast[int](Cast[f64](*mh) * bs + 0.5)
            }
        }
        if raw.FnFromAddr[fn(uint, uint, uint): u8]((*mc).msg_send)(
            scr,
            (*mc).sel_responds,
            (*mc).sel_max_fps,
        ) != 0 {
            fps := raw.FnFromAddr[fn(uint, uint): i64]((*mc).msg_send)(scr, (*mc).sel_max_fps)
            if fps > 0 {
                *hz = int(fps)
            }
        }
    }
}
