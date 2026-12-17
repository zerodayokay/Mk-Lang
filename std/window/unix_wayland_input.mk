// Why: Wayland delivers touch and text input through separate
// protocol objects attached to a seat and a window surface.
//
// What: Wayland touch and text-input state, listeners, and window hooks.
//
// How: resolve libwayland-client on the Unix window thread and
// translate wl_touch and zwp_text_input_v3 callbacks into window events.

import std.atomic
import std.core
import std.raw
import std.rt
import std.sys

// ============================================================================
// Linux Wayland (wl_touch + zwp_text_input_v3)
// ============================================================================

struct WlMessage {
    name: uint
    signature: uint
    types: uint
}

struct WlInterface {
    name: uint
    version: i32
    method_count: i32
    methods: uint
    event_count: i32
    events: uint
}

struct WlState {
    rec: uint
    display: uint
    surface: uint
    registry: uint
    seat: uint
    touch: uint
    ti_mgr: uint
    ti: uint
    ti_active: bool
    touch_ids: [32]i32
    touch_used: [32]bool
    pending_preedit: *u8
    pending_preedit_len: int
    pending_cs: i32
    pending_ce: i32
    has_preedit: bool
    pending_commit: *u8
    pending_commit_len: int
    has_commit: bool
}

struct WlApi {
    wl_registry_iface: uint
    wl_seat_iface: uint
    wl_touch_iface: uint
    wl_surface_iface: uint
    ti_mgr_iface: uint
    ti_iface: uint
    marshal_ctor_ver: uint
    marshal_array: uint
    add_listener: uint
    proxy_destroy: uint
    roundtrip: uint
    reg_listener: [2]uint
    seat_listener: [2]uint
    touch_listener: [7]uint
    ti_listener: [6]uint
    null_types: [4]uint
    mgr_get_types: [2]uint
    surf_types: [1]uint
    mgr_methods: [2]WlMessage
    ti_methods: [8]WlMessage
    ti_events: [6]WlMessage
    ti_mgr_iface_data: WlInterface
    ti_iface_data: WlInterface
}

var WlPtr: atomic.Atomic[uint] = atomic.Atomic[uint].New(0)
var WlFailed: atomic.Atomic[u8] = atomic.Atomic[u8].New(0)

Wl(): *WlApi {
    unsafe "WlPtr stays allocated on ProcessHeap after EnsureWlApi succeeds" {
        return raw.FromAddr[WlApi](WlPtr.Load(atomic.Acquire))
    }
}

WlMarshalCtorVer(proxy: uint, opcode: u32, args: *u64, iface: uint, ver: u32): uint {
    unsafe "Wl() holds resolved libwayland-client function pointers" {
        return raw.FnFromAddr[fn(uint, u32, *u64, uint, u32): uint]((*Wl()).marshal_ctor_ver)(
            proxy,
            opcode,
            args,
            iface,
            ver,
        )
    }
}

WlMarshalArray(proxy: uint, opcode: u32, args: *u64) {
    unsafe "Wl() holds resolved libwayland-client function pointers" {
        raw.FnFromAddr[fn(uint, u32, *u64)]((*Wl()).marshal_array)(proxy, opcode, args)
    }
}

WlAddListener(proxy: uint, vtable: *uint, data: uint): i32 {
    unsafe "Wl() holds resolved libwayland-client function pointers" {
        return raw.FnFromAddr[fn(uint, *uint, uint): i32]((*Wl()).add_listener)(proxy, vtable, data)
    }
}

WlProxyDestroy(proxy: uint) {
    unsafe "Wl() holds resolved libwayland-client function pointers" {
        raw.FnFromAddr[fn(uint)]((*Wl()).proxy_destroy)(proxy)
    }
}

WlRoundtrip(dpy: uint): i32 {
    unsafe "Wl() holds resolved libwayland-client function pointers" {
        return raw.FnFromAddr[fn(uint): i32]((*Wl()).roundtrip)(dpy)
    }
}

var WlStrTiMgrName: [26]u8 = [
    122,
    119,
    112,
    95,
    116,
    101,
    120,
    116,
    95,
    105,
    110,
    112,
    117,
    116,
    95,
    109,
    97,
    110,
    97,
    103,
    101,
    114,
    95,
    118,
    51,
    0,
]
var WlStrTiName: [18]u8 = [
    122,
    119,
    112,
    95,
    116,
    101,
    120,
    116,
    95,
    105,
    110,
    112,
    117,
    116,
    95,
    118,
    51,
    0,
]
var WlStrSeatName: [8]u8 = [119, 108, 95, 115, 101, 97, 116, 0]

var WlStrDestroy: [8]u8 = [100, 101, 115, 116, 114, 111, 121, 0]
var WlStrGetTi: [15]u8 = [103, 101, 116, 95, 116, 101, 120, 116, 95, 105, 110, 112, 117, 116, 0]
var WlStrEnable: [7]u8 = [101, 110, 97, 98, 108, 101, 0]
var WlStrDisable: [8]u8 = [100, 105, 115, 97, 98, 108, 101, 0]
var WlStrSetSurr: [21]u8 = [
    115,
    101,
    116,
    95,
    115,
    117,
    114,
    114,
    111,
    117,
    110,
    100,
    105,
    110,
    103,
    95,
    116,
    101,
    120,
    116,
    0,
]
var WlStrSetCause: [22]u8 = [
    115,
    101,
    116,
    95,
    116,
    101,
    120,
    116,
    95,
    99,
    104,
    97,
    110,
    103,
    101,
    95,
    99,
    97,
    117,
    115,
    101,
    0,
]
var WlStrSetContent: [17]u8 = [
    115,
    101,
    116,
    95,
    99,
    111,
    110,
    116,
    101,
    110,
    116,
    95,
    116,
    121,
    112,
    101,
    0,
]
var WlStrSetCursor: [21]u8 = [
    115,
    101,
    116,
    95,
    99,
    117,
    114,
    115,
    111,
    114,
    95,
    114,
    101,
    99,
    116,
    97,
    110,
    103,
    108,
    101,
    0,
]
var WlStrCommit: [7]u8 = [99, 111, 109, 109, 105, 116, 0]
var WlStrEnter: [6]u8 = [101, 110, 116, 101, 114, 0]
var WlStrLeave: [6]u8 = [108, 101, 97, 118, 101, 0]
var WlStrPreedit: [15]u8 = [112, 114, 101, 101, 100, 105, 116, 95, 115, 116, 114, 105, 110, 103, 0]
var WlStrCommitStr: [14]u8 = [99, 111, 109, 109, 105, 116, 95, 115, 116, 114, 105, 110, 103, 0]
var WlStrDelSurr: [24]u8 = [
    100,
    101,
    108,
    101,
    116,
    101,
    95,
    115,
    117,
    114,
    114,
    111,
    117,
    110,
    100,
    105,
    110,
    103,
    95,
    116,
    101,
    120,
    116,
    0,
]
var WlStrDone: [5]u8 = [100, 111, 110, 101, 0]

var WlSigEmpty: [1]u8 = [0]
var WlSigNo: [3]u8 = [110, 111, 0]
var WlSigSii: [4]u8 = [115, 105, 105, 0]
var WlSigU: [2]u8 = [117, 0]
var WlSigUu: [3]u8 = [117, 117, 0]
var WlSigIiii: [5]u8 = [105, 105, 105, 105, 0]
var WlSigO: [2]u8 = [111, 0]
var WlSigQsi: [5]u8 = [63, 115, 105, 105, 0]
var WlSigQs: [3]u8 = [63, 115, 0]

CStrEq(a: *u8, b: *u8): bool {
    if raw.IsNull(a) || raw.IsNull(b) {
        return false
    }
    var i := 0
    unsafe "a and b point to NUL-terminated C strings" {
        for {
            ca := raw.Read(raw.Offset(a, i))
            cb := raw.Read(raw.Offset(b, i))
            if ca != cb {
                return false
            }
            if ca == 0 {
                return true
            }
            i += 1
        }
    }
}

WlFail(h: uint): bool {
    if h != 0 {
        sys.DlClose(h)
    }
    WlFailed.Store(1, atomic.Release)
    return false
}

WlSym(h: uint, name: str): ?uint {
    s := GlfwSymbol(h, name) else return none
    return some(s)
}

EnsureWlApi(): bool {
    if Target.os != core.Os.Linux {
        return false
    }
    if WlPtr.Load(atomic.Acquire) != 0 {
        return true
    }
    if WlFailed.Load(atomic.Acquire) != 0 {
        return false
    }
    lib := sys.DlOpen("libwayland-client.so.0", 0)
    if lib.err != core.SysErr.None {
        return WlFail(0)
    }
    h := Trunc[uint](lib.value)
    ctor := WlSym(h, "wl_proxy_marshal_array_constructor_versioned") else return WlFail(h)
    marr := WlSym(h, "wl_proxy_marshal_array") else return WlFail(h)
    addl := WlSym(h, "wl_proxy_add_listener") else return WlFail(h)
    pdest := WlSym(h, "wl_proxy_destroy") else return WlFail(h)
    rtrip := WlSym(h, "wl_display_roundtrip") else return WlFail(h)
    reg_if := WlSym(h, "wl_registry_interface") else return WlFail(h)
    seat_if := WlSym(h, "wl_seat_interface") else return WlFail(h)
    touch_if := WlSym(h, "wl_touch_interface") else return WlFail(h)
    surf_if := WlSym(h, "wl_surface_interface") else return WlFail(h)
    unsafe "libwayland-client symbols and static interface descriptors are pinned for the process" {
        mem := rt.ProcessHeap().Alloc().Bytes(SizeOf[WlApi](), AlignOf[WlApi]())
        if raw.IsNull(mem) {
            return WlFail(h)
        }
        wla := raw.PtrCast[u8, WlApi](mem)
        raw.Write(wla, WlApi(
            wl_registry_iface: reg_if,
            wl_seat_iface: seat_if,
            wl_touch_iface: touch_if,
            wl_surface_iface: surf_if,
            ti_mgr_iface: 0,
            ti_iface: 0,
            marshal_ctor_ver: ctor,
            marshal_array: marr,
            add_listener: addl,
            proxy_destroy: pdest,
            roundtrip: rtrip,
            reg_listener: [FnToUint(WlOnRegGlobal), FnToUint(WlOnRegRemove)],
            seat_listener: [FnToUint(WlOnSeatCaps), FnToUint(WlOnSeatName)],
            touch_listener: [
                FnToUint(WlOnTouchDown),
                FnToUint(WlOnTouchUp),
                FnToUint(WlOnTouchMotion),
                FnToUint(WlOnTouchFrame),
                FnToUint(WlOnTouchCancel),
                FnToUint(WlOnTouchShape),
                FnToUint(WlOnTouchOrient),
            ],
            ti_listener: [
                FnToUint(WlOnTiEnter),
                FnToUint(WlOnTiLeave),
                FnToUint(WlOnTiPreedit),
                FnToUint(WlOnTiCommitStr),
                FnToUint(WlOnTiDelSurr),
                FnToUint(WlOnTiDone),
            ],
            null_types: [0; 4],
            mgr_get_types: [0, seat_if],
            surf_types: [surf_if],
            mgr_methods: [Zero[WlMessage](); 2],
            ti_methods: [Zero[WlMessage](); 8],
            ti_events: [Zero[WlMessage](); 6],
            ti_mgr_iface_data: WlInterface(
                name: 0,
                version: 1,
                method_count: 2,
                methods: 0,
                event_count: 0,
                events: 0,
            ),
            ti_iface_data: WlInterface(
                name: 0,
                version: 1,
                method_count: 8,
                methods: 0,
                event_count: 6,
                events: 0,
            ),
        ))
        (*wla).ti_iface = raw.Addr(raw.Of(&(*wla).ti_iface_data))
        (*wla).ti_mgr_iface = raw.Addr(raw.Of(&(*wla).ti_mgr_iface_data))
        (*wla).mgr_get_types[0] = (*wla).ti_iface

        null_t := raw.Addr(raw.Data(&(*wla).null_types))
        (*wla).mgr_methods[0] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrDestroy)),
            signature: raw.Addr(raw.Data(&WlSigEmpty)),
            types: 0,
        )
        (*wla).mgr_methods[1] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrGetTi)),
            signature: raw.Addr(raw.Data(&WlSigNo)),
            types: raw.Addr(raw.Data(&(*wla).mgr_get_types)),
        )
        (*wla).ti_mgr_iface_data = WlInterface(
            name: raw.Addr(raw.Data(&WlStrTiMgrName)),
            version: 1,
            method_count: 2,
            methods: raw.Addr(raw.Data(&(*wla).mgr_methods)),
            event_count: 0,
            events: 0,
        )

        (*wla).ti_methods[0] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrDestroy)),
            signature: raw.Addr(raw.Data(&WlSigEmpty)),
            types: 0,
        )
        (*wla).ti_methods[1] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrEnable)),
            signature: raw.Addr(raw.Data(&WlSigEmpty)),
            types: 0,
        )
        (*wla).ti_methods[2] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrDisable)),
            signature: raw.Addr(raw.Data(&WlSigEmpty)),
            types: 0,
        )
        (*wla).ti_methods[3] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrSetSurr)),
            signature: raw.Addr(raw.Data(&WlSigSii)),
            types: null_t,
        )
        (*wla).ti_methods[4] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrSetCause)),
            signature: raw.Addr(raw.Data(&WlSigU)),
            types: null_t,
        )
        (*wla).ti_methods[5] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrSetContent)),
            signature: raw.Addr(raw.Data(&WlSigUu)),
            types: null_t,
        )
        (*wla).ti_methods[6] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrSetCursor)),
            signature: raw.Addr(raw.Data(&WlSigIiii)),
            types: null_t,
        )
        (*wla).ti_methods[7] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrCommit)),
            signature: raw.Addr(raw.Data(&WlSigEmpty)),
            types: 0,
        )

        surf_t := raw.Addr(raw.Data(&(*wla).surf_types))
        (*wla).ti_events[0] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrEnter)),
            signature: raw.Addr(raw.Data(&WlSigO)),
            types: surf_t,
        )
        (*wla).ti_events[1] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrLeave)),
            signature: raw.Addr(raw.Data(&WlSigO)),
            types: surf_t,
        )
        (*wla).ti_events[2] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrPreedit)),
            signature: raw.Addr(raw.Data(&WlSigQsi)),
            types: null_t,
        )
        (*wla).ti_events[3] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrCommitStr)),
            signature: raw.Addr(raw.Data(&WlSigQs)),
            types: null_t,
        )
        (*wla).ti_events[4] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrDelSurr)),
            signature: raw.Addr(raw.Data(&WlSigUu)),
            types: null_t,
        )
        (*wla).ti_events[5] = WlMessage(
            name: raw.Addr(raw.Data(&WlStrDone)),
            signature: raw.Addr(raw.Data(&WlSigU)),
            types: null_t,
        )
        (*wla).ti_iface_data = WlInterface(
            name: raw.Addr(raw.Data(&WlStrTiName)),
            version: 1,
            method_count: 8,
            methods: raw.Addr(raw.Data(&(*wla).ti_methods)),
            event_count: 6,
            events: raw.Addr(raw.Data(&(*wla).ti_events)),
        )
        WlPtr.Store(raw.Addr(wla), atomic.Release)
        return true
    }
}

WlTryBindTextInput(st: *WlState) {
    unsafe "st owns seat and ti_mgr on the Unix window thread" {
        if (*st).ti != 0 || (*st).seat == 0 || (*st).ti_mgr == 0 {
            return
        }
        wla := Wl()
        var args: [2]u64 = [0, Trunc[u64]((*st).seat)]
        ti := WlMarshalCtorVer((*st).ti_mgr, 1, raw.Data(&args), (*wla).ti_iface, 1)
        if ti != 0 {
            (*st).ti = ti
            _ = WlAddListener(ti, raw.Data(&(*wla).ti_listener), raw.Addr(st))
        }
    }
}

WlOnRegGlobal(data: uint, reg: uint, name: u32, iface: *u8, ver: u32) {
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        wla := Wl()
        if (*st).seat == 0 && CStrEq(iface, raw.Data(&WlStrSeatName)) {
            bind_ver := if ver < 7 { ver } else { 7 }
            var args: [4]u64 = [
                u64(name),
                Trunc[u64]((*raw.FromAddr[WlInterface]((*wla).wl_seat_iface)).name),
                u64(bind_ver),
                0,
            ]
            seat := WlMarshalCtorVer(reg, 0, raw.Data(&args), (*wla).wl_seat_iface, bind_ver)
            if seat != 0 {
                (*st).seat = seat
                _ = WlAddListener(seat, raw.Data(&(*wla).seat_listener), data)
                WlTryBindTextInput(st)
            }
            return
        }
        if (*st).ti_mgr == 0 && CStrEq(iface, raw.Data(&WlStrTiMgrName)) {
            var args: [4]u64 = [u64(name), Trunc[u64](raw.Addr(raw.Data(&WlStrTiMgrName))), 1, 0]
            mgr := WlMarshalCtorVer(reg, 0, raw.Data(&args), (*wla).ti_mgr_iface, 1)
            if mgr != 0 {
                (*st).ti_mgr = mgr
                WlTryBindTextInput(st)
            }
        }
    }
}

WlOnRegRemove(data: uint, reg: uint, name: u32) {
    _ = data
    _ = reg
    _ = name
}

WlOnSeatCaps(data: uint, seat: uint, caps: u32) {
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        wla := Wl()
        has_touch := (caps & 4) != 0
        if has_touch && (*st).touch == 0 {
            var args: [1]u64 = [0]
            t := WlMarshalCtorVer(seat, 3, raw.Data(&args), (*wla).wl_touch_iface, 1)
            if t != 0 {
                (*st).touch = t
                _ = WlAddListener(t, raw.Data(&(*wla).touch_listener), data)
            }
        } else if !has_touch && (*st).touch != 0 {
            WlProxyDestroy((*st).touch)
            (*st).touch = 0
        }
    }
}

WlOnSeatName(data: uint, seat: uint, name: *u8) {
    _ = data
    _ = seat
    _ = name
}

WlFixedToClientX(r: *WindowRec, fx: i32): f32 {
    unsafe "r is live on the Unix thread" {
        return Cast[f32]((Cast[f64](fx) / 256.0) * (*r).unix_pixel_scale[0])
    }
}

WlFixedToClientY(r: *WindowRec, fy: i32): f32 {
    unsafe "r is live on the Unix thread" {
        return Cast[f32]((Cast[f64](fy) / 256.0) * (*r).unix_pixel_scale[1])
    }
}

WlFindTouchSlot(st: *WlState, id: i32, alloc_if_missing: bool): int {
    unsafe "st is live on the Unix thread" {
        var free_idx := -1
        for i in 0..32 {
            if (*st).touch_used[i] {
                if (*st).touch_ids[i] == id {
                    return i
                }
            } else if free_idx < 0 {
                free_idx = i
            }
        }
        if alloc_if_missing && free_idx >= 0 {
            (*st).touch_used[free_idx] = true
            (*st).touch_ids[free_idx] = id
            return free_idx
        }
        return -1
    }
}

WlOnTouchDown(
    data: uint,
    touch: uint,
    serial: u32,
    time_ms: u32,
    surface: uint,
    id: i32,
    x: i32,
    y: i32,
) {
    _ = touch
    _ = serial
    _ = time_ms
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if surface != (*st).surface || (*st).rec == 0 {
            return
        }
        if WlFindTouchSlot(st, id, true) < 0 {
            return
        }
        r := raw.FromAddr[WindowRec]((*st).rec)
        tid := 1 + Trunc[u32](id)
        EmitEvent(
            r,
            sys.Now(),
            EventKind.Touch(
                phase: TouchPhase.Begin,
                x: WlFixedToClientX(r, x),
                y: WlFixedToClientY(r, y),
                id: tid,
            ),
            true,
        )
    }
}

WlOnTouchUp(data: uint, touch: uint, serial: u32, time_ms: u32, id: i32) {
    _ = touch
    _ = serial
    _ = time_ms
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        slot := WlFindTouchSlot(st, id, false)
        if slot < 0 || (*st).rec == 0 {
            return
        }
        (*st).touch_used[slot] = false
        r := raw.FromAddr[WindowRec]((*st).rec)
        EmitEvent(
            r,
            sys.Now(),
            EventKind.Touch(phase: TouchPhase.End, x: 0.0, y: 0.0, id: 1 + Trunc[u32](id)),
            true,
        )
    }
}

WlOnTouchMotion(data: uint, touch: uint, time_ms: u32, id: i32, x: i32, y: i32) {
    _ = touch
    _ = time_ms
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if WlFindTouchSlot(st, id, false) < 0 || (*st).rec == 0 {
            return
        }
        r := raw.FromAddr[WindowRec]((*st).rec)
        EmitEvent(
            r,
            sys.Now(),
            EventKind.Touch(
                phase: TouchPhase.Move,
                x: WlFixedToClientX(r, x),
                y: WlFixedToClientY(r, y),
                id: 1 + Trunc[u32](id),
            ),
            false,
        )
    }
}

WlOnTouchFrame(data: uint, touch: uint) {
    _ = data
    _ = touch
}

WlOnTouchCancel(data: uint, touch: uint) {
    _ = touch
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if (*st).rec == 0 {
            return
        }
        r := raw.FromAddr[WindowRec]((*st).rec)
        at := sys.Now()
        for i in 0..32 {
            if (*st).touch_used[i] {
                (*st).touch_used[i] = false
                EmitEvent(
                    r,
                    at,
                    EventKind.Touch(
                        phase: TouchPhase.Cancel,
                        x: 0.0,
                        y: 0.0,
                        id: 1 + Trunc[u32]((*st).touch_ids[i]),
                    ),
                    true,
                )
            }
        }
    }
}

WlOnTouchShape(data: uint, touch: uint, id: i32, major: i32, minor: i32) {
    _ = data
    _ = touch
    _ = id
    _ = major
    _ = minor
}

WlOnTouchOrient(data: uint, touch: uint, id: i32, orient: i32) {
    _ = data
    _ = touch
    _ = id
    _ = orient
}

WlSendCursorRect(st: *WlState, r: *WindowRec) {
    unsafe "st and r are live on the Unix window thread" {
        if (*st).ti == 0 || !(*st).ti_active {
            return
        }
        sx := if (*r).unix_pixel_scale[0] > 0.0 { (*r).unix_pixel_scale[0] } else { 1.0 }
        sy := if (*r).unix_pixel_scale[1] > 0.0 { (*r).unix_pixel_scale[1] } else { 1.0 }
        lx := Cast[i32](Cast[f64]((*r).ime_x) / sx + 0.5)
        ly := Cast[i32](Cast[f64]((*r).ime_y) / sy + 0.5)
        lw := Cast[i32](Cast[f64]((*r).ime_w) / sx + 0.5)
        lh := Cast[i32](Cast[f64]((*r).ime_h) / sy + 0.5)
        var rargs: [4]u64 = [
            u64(Trunc[u32](lx)),
            u64(Trunc[u32](ly)),
            u64(Trunc[u32](lw)),
            u64(Trunc[u32](lh)),
        ]
        WlMarshalArray((*st).ti, 6, raw.Data(&rargs))
        var cargs: [1]u64 = [0]
        WlMarshalArray((*st).ti, 7, raw.Data(&cargs))
    }
}

WlOnTiEnter(data: uint, ti: uint, surface: uint) {
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if surface != (*st).surface || (*st).rec == 0 {
            return
        }
        (*st).ti_active = true
        var eargs: [1]u64 = [0]
        WlMarshalArray(ti, 1, raw.Data(&eargs))
        WlSendCursorRect(st, raw.FromAddr[WindowRec]((*st).rec))
    }
}

WlOnTiLeave(data: uint, ti: uint, surface: uint) {
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if surface != (*st).surface {
            return
        }
        (*st).ti_active = false
        var dargs: [1]u64 = [0]
        WlMarshalArray(ti, 2, raw.Data(&dargs))
        WlMarshalArray(ti, 7, raw.Data(&dargs))
        if (*st).rec != 0 {
            r := raw.FromAddr[WindowRec]((*st).rec)
            if (*r).unix_marked {
                (*r).unix_marked = false
                empty: [0]u8 = []
                EmitImeBytes(r, sys.Now(), TagImePreedit, &empty, 0, 0)
            }
        }
    }
}

WlFreePending(st: *WlState) {
    unsafe "st holds pending buffers allocated from rt.ProcessHeap" {
        a := rt.ProcessHeap().Alloc()
        if !raw.IsNull((*st).pending_preedit) && (*st).pending_preedit_len > 0 {
            a.FreeBytes((*st).pending_preedit, (*st).pending_preedit_len, 1)
        }
        (*st).pending_preedit = raw.Null[u8]()
        (*st).pending_preedit_len = 0
        (*st).has_preedit = false
        if !raw.IsNull((*st).pending_commit) && (*st).pending_commit_len > 0 {
            a.FreeBytes((*st).pending_commit, (*st).pending_commit_len, 1)
        }
        (*st).pending_commit = raw.Null[u8]()
        (*st).pending_commit_len = 0
        (*st).has_commit = false
    }
}

WlOnTiPreedit(data: uint, ti: uint, text: *u8, cursor_begin: i32, cursor_end: i32) {
    _ = ti
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if !raw.IsNull((*st).pending_preedit) && (*st).pending_preedit_len > 0 {
            rt.ProcessHeap().Alloc().FreeBytes((*st).pending_preedit, (*st).pending_preedit_len, 1)
        }
        (*st).pending_preedit = raw.Null[u8]()
        (*st).pending_preedit_len = 0
        n := CStringLen(text)
        res := CopyValidUtf8ToHeap(rt.ProcessHeap(), text, n)
        (*st).pending_preedit = res.ptr
        (*st).pending_preedit_len = res.len
        (*st).pending_cs = if cursor_begin < 0 { 0 } else { cursor_begin }
        (*st).pending_ce = if cursor_end < (*st).pending_cs { (*st).pending_cs } else { cursor_end }
        (*st).has_preedit = res.ok
    }
}

WlOnTiCommitStr(data: uint, ti: uint, text: *u8) {
    _ = ti
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if !raw.IsNull((*st).pending_commit) && (*st).pending_commit_len > 0 {
            rt.ProcessHeap().Alloc().FreeBytes((*st).pending_commit, (*st).pending_commit_len, 1)
        }
        (*st).pending_commit = raw.Null[u8]()
        (*st).pending_commit_len = 0
        n := CStringLen(text)
        res := CopyValidUtf8ToHeap(rt.ProcessHeap(), text, n)
        (*st).pending_commit = res.ptr
        (*st).pending_commit_len = res.len
        (*st).has_commit = res.ok
    }
}

WlOnTiDelSurr(data: uint, ti: uint, before_len: u32, after_len: u32) {
    _ = data
    _ = ti
    _ = before_len
    _ = after_len
}

WlOnTiDone(data: uint, ti: uint, serial: u32) {
    _ = ti
    _ = serial
    if data == 0 {
        return
    }
    unsafe "data is a live WlState on the Unix window thread" {
        st := raw.FromAddr[WlState](data)
        if (*st).rec != 0 {
            r := raw.FromAddr[WindowRec]((*st).rec)
            at := sys.Now()
            if (*st).has_commit {
                cslice := if !raw.IsNull((*st).pending_commit) && (*st).pending_commit_len > 0 {
                    raw.Slice((*st).pending_commit, (*st).pending_commit_len)
                } else {
                    raw.Slice(raw.Null[u8](), 0)
                }
                EmitImeBytes(r, at, TagImeCommit, cslice, 0, 0)
                if !(*st).has_preedit {
                    (*r).unix_marked = false
                }
            }
            if (*st).has_preedit {
                pslice := if !raw.IsNull((*st).pending_preedit) && (*st).pending_preedit_len > 0 {
                    raw.Slice((*st).pending_preedit, (*st).pending_preedit_len)
                } else {
                    raw.Slice(raw.Null[u8](), 0)
                }
                (*r).unix_marked = (*st).pending_preedit_len > 0
                EmitImeBytes(
                    r,
                    at,
                    TagImePreedit,
                    pslice,
                    int((*st).pending_cs),
                    int((*st).pending_ce),
                )
            } else if (*r).unix_marked && !(*st).has_commit {
                (*r).unix_marked = false
                empty: [0]u8 = []
                EmitImeBytes(r, at, TagImePreedit, &empty, 0, 0)
            }
        }
        WlFreePending(st)
    }
}

WlTryInitWindow(r: *WindowRec, w: uint): bool {
    if Target.os != core.Os.Linux {
        return false
    }
    unsafe "Glfw() is initialized on the Unix window thread" {
        g := Glfw()
        if (*g).get_wayland_display == 0 || (*g).get_wayland_surface == 0 {
            return false
        }
        dpy := raw.FnFromAddr[fn(): uint]((*g).get_wayland_display)()
        surf := raw.FnFromAddr[fn(uint): uint]((*g).get_wayland_surface)(w)
        if dpy == 0 || surf == 0 {
            return false
        }
        if !EnsureWlApi() {
            return true
        }
        mem := rt.ProcessHeap().Alloc().Bytes(SizeOf[WlState](), AlignOf[WlState]())
        if raw.IsNull(mem) {
            return true
        }
        st := raw.PtrCast[u8, WlState](mem)
        raw.Write(st, WlState(
            rec: raw.Addr(r),
            display: dpy,
            surface: surf,
            ..zero
        ))
        wla := Wl()
        var args: [1]u64 = [0]
        reg := WlMarshalCtorVer(dpy, 1, raw.Data(&args), (*wla).wl_registry_iface, 1)
        if reg == 0 {
            rt.ProcessHeap().Alloc().FreeBytes(mem, SizeOf[WlState](), AlignOf[WlState]())
            return true
        }
        (*st).registry = reg
        (*r).unix_ime_aux = raw.Addr(st)
        _ = WlAddListener(reg, raw.Data(&(*wla).reg_listener), raw.Addr(st))
        _ = WlRoundtrip(dpy)
        return true
    }
}

WlUpdateImeRect(r: *WindowRec) {
    unsafe "r may own a live WlState on the Unix window thread" {
        if (*r).unix_ime_aux == 0 {
            return
        }
        st := raw.FromAddr[WlState]((*r).unix_ime_aux)
        WlSendCursorRect(st, r)
    }
}

WlCleanupWindow(r: *WindowRec) {
    unsafe "r owns unix_ime_aux when Wayland is active" {
        addr := (*r).unix_ime_aux
        if addr == 0 {
            return
        }
        (*r).unix_ime_aux = 0
        st := raw.FromAddr[WlState](addr)
        WlFreePending(st)
        if (*st).ti != 0 {
            var dargs: [1]u64 = [0]
            WlMarshalArray((*st).ti, 0, raw.Data(&dargs))
            WlProxyDestroy((*st).ti)
        }
        if (*st).ti_mgr != 0 {
            var margs: [1]u64 = [0]
            WlMarshalArray((*st).ti_mgr, 0, raw.Data(&margs))
            WlProxyDestroy((*st).ti_mgr)
        }
        if (*st).touch != 0 {
            WlProxyDestroy((*st).touch)
        }
        if (*st).seat != 0 {
            WlProxyDestroy((*st).seat)
        }
        if (*st).registry != 0 {
            WlProxyDestroy((*st).registry)
        }
        rt.ProcessHeap().Alloc().FreeBytes(
            raw.PtrCast[WlState, u8](st),
            SizeOf[WlState](),
            AlignOf[WlState](),
        )
    }
}
