// Why: std.atomic's SharedBytes performs tear-free, mixed-width atomic and
// unordered operations over shared byte ranges (for VMs, JS SharedArrayBuffer,
// Wasm linear memory, and IPC rings), where LLVM's typed Atomic[T] forbids
// overlapping accesses of different widths. std.atomic holds no unsafe code,
// so the inline-assembly primitives live here in std.core.
//
// What: SharedBytesCore with SharedBytesFromMut, SharedBytesFromSlice,
// SharedBytesLen, SharedBytesSub, and width-exact Load, Store, Swap, Add,
// Sub, And, Or, Xor, Cas, Copy, and Fill for 1, 2, 4, and 8 byte elements.
//
// How: every access checks byte bounds and address alignment against the
// element width before emitting one hardware-width inline asm instruction
// (x86-64 mov/xchg/lock xadd/lock cmpxchg; aarch64 ldr/str/ldar/stlr/
// ldaxr+stlxr). Inline asm prevents LLVM from widening, tearing, merging, or
// applying same-width atomic alias assumptions across mixed-width accesses.
// The order o is std.atomic's Order value: 0 relaxed, 1 acquire, 2 release,
// 3 acq_rel, 4 seq_cst, 5 unordered.

import std.raw

/// Backing view for std.atomic.SharedBytes: a raw pointer and byte length over
/// interior-mutable shared bytes. Send and Share so concurrent tasks and OS
/// threads can share &SharedBytes while its lifetime borrows the backing slice.
export view struct SharedBytesCore {
    ptr: *u8
    len: int
    marker: [0]&raw.Atomic[u8]
}

unsafe impl Send for SharedBytesCore {}
unsafe impl Share for SharedBytesCore {}

/// Borrows a mutable byte slice exclusively as a SharedBytesCore.
export SharedBytesFromMut(buf: mut []u8): SharedBytesCore from buf {
    return SharedBytesCore(ptr: raw.DataMut(buf), len: buf.Len(), marker: [])
}

/// Borrows a shared slice of 1-byte atomic cells as a SharedBytesCore.
export SharedBytesFromSlice[T](buf: []T): SharedBytesCore from buf {
    if SizeOf[T]() != 1 || AlignOf[T]() != 1 {
        raw.Fail(1, "SharedBytes: backing element must be 1 byte")
    }
    p := raw.Data(buf)
    unsafe "p points to buf.Len() bytes of interior-mutable 1-byte cells kept alive by the from-buf loan" {
        return SharedBytesCore(ptr: raw.PtrCast[T, u8](p), len: buf.Len(), marker: [])
    }
}

/// Byte length of the shared byte range.
export SharedBytesLen(c: &SharedBytesCore): int {
    return c.len
}

/// Returns a sub-view over [start, end), panicking with code 2 if out of range.
export SharedBytesSub(c: &SharedBytesCore, start: int, end: int): SharedBytesCore from c {
    if start < 0 || end < start || end > c.len {
        raw.Fail(2, "SharedBytes.Sub: range out of bounds")
    }
    unsafe "start lies in [0, c.len] and the returned view borrows c" {
        return SharedBytesCore(ptr: raw.Offset(c.ptr, start), len: end - start, marker: [])
    }
}

// Bounds- and alignment-checked pointer to one element of `width` bytes at `off`.
ElemPtr(c: &SharedBytesCore, off: int, width: int): *u8 {
    if off < 0 || width > c.len || off > c.len - width {
        raw.Fail(2, "SharedBytes: offset out of range")
    }
    var p := c.ptr
    unsafe "off is within [0, c.len - width] of the borrowed shared buffer" {
        p = raw.Offset(c.ptr, off)
    }
    if (raw.Addr(p) & Cast[uint](width - 1)) != 0 {
        raw.Fail(1, "SharedBytes: misaligned offset")
    }
    return p
}

// Bounds- and alignment-checked pointer to `count` elements of `width` bytes at `off`.
SpanPtr(c: &SharedBytesCore, off: int, width: int, count: int): *u8 {
    if count < 0 {
        raw.Fail(2, "SharedBytes: negative count")
    }
    if off < 0 || off > c.len || count > (c.len - off) / width {
        raw.Fail(2, "SharedBytes: range out of bounds")
    }
    var p := c.ptr
    unsafe "off is within [0, c.len] and count * width fits in c.len - off" {
        p = raw.Offset(c.ptr, off)
    }
    if count > 0 && (raw.Addr(p) & Cast[uint](width - 1)) != 0 {
        raw.Fail(1, "SharedBytes: misaligned offset")
    }
    return p
}

// ---- Width 1: u8 ----

RawLoad8(p: *u8, const o: u8): u8 {
    var v: u32 = 0
    if Target.arch == Arch.Arm64 {
        if o == 5 {
            unsafe "p is an in-bounds 1-byte address in shared bytes" {
                asm("ldrb {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
            }
        } else if o == 0 {
            unsafe "p is an in-bounds 1-byte address in shared bytes" {
                asm("ldrb {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an in-bounds 1-byte address in shared bytes" {
                asm("ldarb {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        }
        return Trunc[u8](v)
    }
    if o == 5 {
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("movzx {v:e}, byte ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
        }
    } else {
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("movzx {v:e}, byte ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
        }
    }
    return Trunc[u8](v)
}

RawStore8(p: *u8, v: u8, const o: u8) {
    var w := u32(v)
    if Target.arch == Arch.Arm64 {
        if o == 5 || o == 0 {
            unsafe "p is an in-bounds 1-byte address in shared bytes" {
                asm("strb {w:w}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an in-bounds 1-byte address in shared bytes" {
                asm("stlrb {w:w}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        }
        return
    }
    if o == 4 {
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("xchg byte ptr [{p}], {w:l}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
        }
        _ = w
        return
    }
    unsafe "p is an in-bounds 1-byte address in shared bytes" {
        asm("mov byte ptr [{p}], {w:l}", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
    }
}

export SharedBytesLoad8(c: &SharedBytesCore, off: int, const o: u8): u8 {
    return RawLoad8(ElemPtr(c, off, 1), o)
}

export SharedBytesStore8(c: &SharedBytesCore, off: int, v: u8, const o: u8) {
    RawStore8(ElemPtr(c, off, 1), v, o)
}

export SharedBytesSwap8(c: &SharedBytesCore, off: int, v: u8): u8 {
    p := ElemPtr(c, off, 1)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var st: u32 = 0
        w := u32(v)
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("1:\nldaxrb {old:w}, [{p}]\nstlxrb {st:w}, {w:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, st: out(reg) st, p: in(reg) p, w: in(reg) w, options(nostack))
        }
        _ = st
        return Trunc[u8](old)
    }
    var w := u32(v)
    unsafe "p is an in-bounds 1-byte address in shared bytes" {
        asm("xchg byte ptr [{p}], {w:l}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
    }
    return Trunc[u8](w)
}

export SharedBytesAdd8(c: &SharedBytesCore, off: int, v: u8): u8 {
    p := ElemPtr(c, off, 1)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        w := u32(v)
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("1:\nldaxrb {old:w}, [{p}]\nadd {tmp:w}, {old:w}, {w:w}\nstlxrb {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, w: in(reg) w, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u8](old)
    }
    var w := u32(v)
    unsafe "p is an in-bounds 1-byte address in shared bytes" {
        asm("lock xadd byte ptr [{p}], {w:l}", p: in(reg) p, w: inout(reg) w, options(nostack))
    }
    return Trunc[u8](w)
}

export SharedBytesSub8(c: &SharedBytesCore, off: int, v: u8): u8 {
    return SharedBytesAdd8(c, off, 0 -% v)
}

export SharedBytesAnd8(c: &SharedBytesCore, off: int, v: u8): u8 {
    p := ElemPtr(c, off, 1)
    m := u32(v)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("1:\nldaxrb {old:w}, [{p}]\nand {tmp:w}, {old:w}, {m:w}\nstlxrb {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, m: in(reg) m, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u8](old)
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an in-bounds 1-byte address in shared bytes" {
        asm("movzx eax, byte ptr [{p}]\n2:\nmov {tmp:e}, eax\nand {tmp:l}, {m:l}\nlock cmpxchg byte ptr [{p}], {tmp:l}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, m: in(reg) m, options(nostack))
    }
    _ = tmp
    return Trunc[u8](old)
}

export SharedBytesOr8(c: &SharedBytesCore, off: int, v: u8): u8 {
    p := ElemPtr(c, off, 1)
    m := u32(v)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("1:\nldaxrb {old:w}, [{p}]\norr {tmp:w}, {old:w}, {m:w}\nstlxrb {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, m: in(reg) m, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u8](old)
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an in-bounds 1-byte address in shared bytes" {
        asm("movzx eax, byte ptr [{p}]\n2:\nmov {tmp:e}, eax\nor {tmp:l}, {m:l}\nlock cmpxchg byte ptr [{p}], {tmp:l}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, m: in(reg) m, options(nostack))
    }
    _ = tmp
    return Trunc[u8](old)
}

export SharedBytesXor8(c: &SharedBytesCore, off: int, v: u8): u8 {
    p := ElemPtr(c, off, 1)
    m := u32(v)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("1:\nldaxrb {old:w}, [{p}]\neor {tmp:w}, {old:w}, {m:w}\nstlxrb {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, m: in(reg) m, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u8](old)
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an in-bounds 1-byte address in shared bytes" {
        asm("movzx eax, byte ptr [{p}]\n2:\nmov {tmp:e}, eax\nxor {tmp:l}, {m:l}\nlock cmpxchg byte ptr [{p}], {tmp:l}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, m: in(reg) m, options(nostack))
    }
    _ = tmp
    return Trunc[u8](old)
}

export SharedBytesCas8(c: &SharedBytesCore, off: int, expected: u8, replacement: u8): u8 {
    p := ElemPtr(c, off, 1)
    rep := u32(replacement)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var st: u32 = 0
        exp := u32(expected)
        unsafe "p is an in-bounds 1-byte address in shared bytes" {
            asm("1:\nldaxrb {old:w}, [{p}]\ncmp {old:w}, {exp:w}\nb.ne 2f\nstlxrb {st:w}, {rep:w}, [{p}]\ncbnz {st:w}, 1b\nb 3f\n2:\nclrex\n3:", old: out(reg) old, st: out(reg) st, p: in(reg) p, exp: in(reg) exp, rep: in(reg) rep, options(nostack))
        }
        _ = st
        return Trunc[u8](old)
    }
    var cur := u32(expected)
    unsafe "p is an in-bounds 1-byte address in shared bytes" {
        asm("lock cmpxchg byte ptr [{p}], {rep:l}", p: in(reg) p, cur: inout("eax") cur, rep: in(reg) rep, options(nostack))
    }
    return Trunc[u8](cur)
}

// ---- Width 2: u16 ----

RawLoad16(p: *u8, const o: u8): u16 {
    var v: u32 = 0
    if Target.arch == Arch.Arm64 {
        if o == 5 {
            unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
                asm("ldrh {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
            }
        } else if o == 0 {
            unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
                asm("ldrh {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
                asm("ldarh {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        }
        return Trunc[u16](v)
    }
    if o == 5 {
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("movzx {v:e}, word ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
        }
    } else {
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("movzx {v:e}, word ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
        }
    }
    return Trunc[u16](v)
}

RawStore16(p: *u8, v: u16, const o: u8) {
    var w := u32(v)
    if Target.arch == Arch.Arm64 {
        if o == 5 || o == 0 {
            unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
                asm("strh {w:w}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
                asm("stlrh {w:w}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        }
        return
    }
    if o == 4 {
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("xchg word ptr [{p}], {w:x}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
        }
        _ = w
        return
    }
    unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
        asm("mov word ptr [{p}], {w:x}", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
    }
}

export SharedBytesLoad16(c: &SharedBytesCore, off: int, const o: u8): u16 {
    return RawLoad16(ElemPtr(c, off, 2), o)
}

export SharedBytesStore16(c: &SharedBytesCore, off: int, v: u16, const o: u8) {
    RawStore16(ElemPtr(c, off, 2), v, o)
}

export SharedBytesSwap16(c: &SharedBytesCore, off: int, v: u16): u16 {
    p := ElemPtr(c, off, 2)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var st: u32 = 0
        w := u32(v)
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("1:\nldaxrh {old:w}, [{p}]\nstlxrh {st:w}, {w:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, st: out(reg) st, p: in(reg) p, w: in(reg) w, options(nostack))
        }
        _ = st
        return Trunc[u16](old)
    }
    var w := u32(v)
    unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
        asm("xchg word ptr [{p}], {w:x}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
    }
    return Trunc[u16](w)
}

export SharedBytesAdd16(c: &SharedBytesCore, off: int, v: u16): u16 {
    p := ElemPtr(c, off, 2)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        w := u32(v)
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("1:\nldaxrh {old:w}, [{p}]\nadd {tmp:w}, {old:w}, {w:w}\nstlxrh {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, w: in(reg) w, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u16](old)
    }
    var w := u32(v)
    unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
        asm("lock xadd word ptr [{p}], {w:x}", p: in(reg) p, w: inout(reg) w, options(nostack))
    }
    return Trunc[u16](w)
}

export SharedBytesSub16(c: &SharedBytesCore, off: int, v: u16): u16 {
    return SharedBytesAdd16(c, off, 0 -% v)
}

export SharedBytesAnd16(c: &SharedBytesCore, off: int, v: u16): u16 {
    p := ElemPtr(c, off, 2)
    m := u32(v)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("1:\nldaxrh {old:w}, [{p}]\nand {tmp:w}, {old:w}, {m:w}\nstlxrh {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, m: in(reg) m, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u16](old)
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
        asm("movzx eax, word ptr [{p}]\n2:\nmov {tmp:e}, eax\nand {tmp:x}, {m:x}\nlock cmpxchg word ptr [{p}], {tmp:x}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, m: in(reg) m, options(nostack))
    }
    _ = tmp
    return Trunc[u16](old)
}

export SharedBytesOr16(c: &SharedBytesCore, off: int, v: u16): u16 {
    p := ElemPtr(c, off, 2)
    m := u32(v)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("1:\nldaxrh {old:w}, [{p}]\norr {tmp:w}, {old:w}, {m:w}\nstlxrh {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, m: in(reg) m, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u16](old)
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
        asm("movzx eax, word ptr [{p}]\n2:\nmov {tmp:e}, eax\nor {tmp:x}, {m:x}\nlock cmpxchg word ptr [{p}], {tmp:x}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, m: in(reg) m, options(nostack))
    }
    _ = tmp
    return Trunc[u16](old)
}

export SharedBytesXor16(c: &SharedBytesCore, off: int, v: u16): u16 {
    p := ElemPtr(c, off, 2)
    m := u32(v)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("1:\nldaxrh {old:w}, [{p}]\neor {tmp:w}, {old:w}, {m:w}\nstlxrh {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, m: in(reg) m, options(nostack))
        }
        _ = tmp
        _ = st
        return Trunc[u16](old)
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
        asm("movzx eax, word ptr [{p}]\n2:\nmov {tmp:e}, eax\nxor {tmp:x}, {m:x}\nlock cmpxchg word ptr [{p}], {tmp:x}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, m: in(reg) m, options(nostack))
    }
    _ = tmp
    return Trunc[u16](old)
}

export SharedBytesCas16(c: &SharedBytesCore, off: int, expected: u16, replacement: u16): u16 {
    p := ElemPtr(c, off, 2)
    rep := u32(replacement)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var st: u32 = 0
        exp := u32(expected)
        unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
            asm("1:\nldaxrh {old:w}, [{p}]\ncmp {old:w}, {exp:w}\nb.ne 2f\nstlxrh {st:w}, {rep:w}, [{p}]\ncbnz {st:w}, 1b\nb 3f\n2:\nclrex\n3:", old: out(reg) old, st: out(reg) st, p: in(reg) p, exp: in(reg) exp, rep: in(reg) rep, options(nostack))
        }
        _ = st
        return Trunc[u16](old)
    }
    var cur := u32(expected)
    unsafe "p is an aligned in-bounds 2-byte address in shared bytes" {
        asm("lock cmpxchg word ptr [{p}], {rep:x}", p: in(reg) p, cur: inout("eax") cur, rep: in(reg) rep, options(nostack))
    }
    return Trunc[u16](cur)
}

// ---- Width 4: u32 ----

RawLoad32(p: *u8, const o: u8): u32 {
    var v: u32 = 0
    if Target.arch == Arch.Arm64 {
        if o == 5 {
            unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
                asm("ldr {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
            }
        } else if o == 0 {
            unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
                asm("ldr {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
                asm("ldar {v:w}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        }
        return v
    }
    if o == 5 {
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("mov {v:e}, dword ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
        }
    } else {
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("mov {v:e}, dword ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
        }
    }
    return v
}

RawStore32(p: *u8, v: u32, const o: u8) {
    var w := v
    if Target.arch == Arch.Arm64 {
        if o == 5 || o == 0 {
            unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
                asm("str {w:w}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
                asm("stlr {w:w}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        }
        return
    }
    if o == 4 {
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("xchg dword ptr [{p}], {w:e}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
        }
        _ = w
        return
    }
    unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
        asm("mov dword ptr [{p}], {w:e}", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
    }
}

export SharedBytesLoad32(c: &SharedBytesCore, off: int, const o: u8): u32 {
    return RawLoad32(ElemPtr(c, off, 4), o)
}

export SharedBytesStore32(c: &SharedBytesCore, off: int, v: u32, const o: u8) {
    RawStore32(ElemPtr(c, off, 4), v, o)
}

export SharedBytesSwap32(c: &SharedBytesCore, off: int, v: u32): u32 {
    p := ElemPtr(c, off, 4)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("1:\nldaxr {old:w}, [{p}]\nstlxr {st:w}, {v:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = st
        return old
    }
    var w := v
    unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
        asm("xchg dword ptr [{p}], {w:e}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
    }
    return w
}

export SharedBytesAdd32(c: &SharedBytesCore, off: int, v: u32): u32 {
    p := ElemPtr(c, off, 4)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("1:\nldaxr {old:w}, [{p}]\nadd {tmp:w}, {old:w}, {v:w}\nstlxr {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var w := v
    unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
        asm("lock xadd dword ptr [{p}], {w:e}", p: in(reg) p, w: inout(reg) w, options(nostack))
    }
    return w
}

export SharedBytesSub32(c: &SharedBytesCore, off: int, v: u32): u32 {
    return SharedBytesAdd32(c, off, 0 -% v)
}

export SharedBytesAnd32(c: &SharedBytesCore, off: int, v: u32): u32 {
    p := ElemPtr(c, off, 4)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("1:\nldaxr {old:w}, [{p}]\nand {tmp:w}, {old:w}, {v:w}\nstlxr {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
        asm("mov eax, dword ptr [{p}]\n2:\nmov {tmp:e}, eax\nand {tmp:e}, {v:e}\nlock cmpxchg dword ptr [{p}], {tmp:e}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, v: in(reg) v, options(nostack))
    }
    _ = tmp
    return old
}

export SharedBytesOr32(c: &SharedBytesCore, off: int, v: u32): u32 {
    p := ElemPtr(c, off, 4)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("1:\nldaxr {old:w}, [{p}]\norr {tmp:w}, {old:w}, {v:w}\nstlxr {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
        asm("mov eax, dword ptr [{p}]\n2:\nmov {tmp:e}, eax\nor {tmp:e}, {v:e}\nlock cmpxchg dword ptr [{p}], {tmp:e}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, v: in(reg) v, options(nostack))
    }
    _ = tmp
    return old
}

export SharedBytesXor32(c: &SharedBytesCore, off: int, v: u32): u32 {
    p := ElemPtr(c, off, 4)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var tmp: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("1:\nldaxr {old:w}, [{p}]\neor {tmp:w}, {old:w}, {v:w}\nstlxr {st:w}, {tmp:w}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var old: u32 = 0
    var tmp: u32 = 0
    unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
        asm("mov eax, dword ptr [{p}]\n2:\nmov {tmp:e}, eax\nxor {tmp:e}, {v:e}\nlock cmpxchg dword ptr [{p}], {tmp:e}\njne 2b", old: out("eax") old, tmp: out(reg) tmp, p: in(reg) p, v: in(reg) v, options(nostack))
    }
    _ = tmp
    return old
}

export SharedBytesCas32(c: &SharedBytesCore, off: int, expected: u32, replacement: u32): u32 {
    p := ElemPtr(c, off, 4)
    if Target.arch == Arch.Arm64 {
        var old: u32 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
            asm("1:\nldaxr {old:w}, [{p}]\ncmp {old:w}, {exp:w}\nb.ne 2f\nstlxr {st:w}, {rep:w}, [{p}]\ncbnz {st:w}, 1b\nb 3f\n2:\nclrex\n3:", old: out(reg) old, st: out(reg) st, p: in(reg) p, exp: in(reg) expected, rep: in(reg) replacement, options(nostack))
        }
        _ = st
        return old
    }
    var cur := expected
    unsafe "p is an aligned in-bounds 4-byte address in shared bytes" {
        asm("lock cmpxchg dword ptr [{p}], {rep:e}", p: in(reg) p, cur: inout("eax") cur, rep: in(reg) replacement, options(nostack))
    }
    return cur
}

// ---- Width 8: u64 ----

RawLoad64(p: *u8, const o: u8): u64 {
    var v: u64 = 0
    if Target.arch == Arch.Arm64 {
        if o == 5 {
            unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
                asm("ldr {v:x}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
            }
        } else if o == 0 {
            unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
                asm("ldr {v:x}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
                asm("ldar {v:x}, [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
            }
        }
        return v
    }
    if o == 5 {
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("mov {v:r}, qword ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(readonly, nostack, preserves_flags))
        }
    } else {
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("mov {v:r}, qword ptr [{p}]", v: lateout(reg) v, p: in(reg) p, options(nostack, preserves_flags))
        }
    }
    return v
}

RawStore64(p: *u8, v: u64, const o: u8) {
    var w := v
    if Target.arch == Arch.Arm64 {
        if o == 5 || o == 0 {
            unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
                asm("str {w:x}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        } else {
            unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
                asm("stlr {w:x}, [{p}]", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
            }
        }
        return
    }
    if o == 4 {
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("xchg qword ptr [{p}], {w:r}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
        }
        _ = w
        return
    }
    unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
        asm("mov qword ptr [{p}], {w:r}", p: in(reg) p, w: in(reg) w, options(nostack, preserves_flags))
    }
}

export SharedBytesLoad64(c: &SharedBytesCore, off: int, const o: u8): u64 {
    return RawLoad64(ElemPtr(c, off, 8), o)
}

export SharedBytesStore64(c: &SharedBytesCore, off: int, v: u64, const o: u8) {
    RawStore64(ElemPtr(c, off, 8), v, o)
}

export SharedBytesSwap64(c: &SharedBytesCore, off: int, v: u64): u64 {
    p := ElemPtr(c, off, 8)
    if Target.arch == Arch.Arm64 {
        var old: u64 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("1:\nldaxr {old:x}, [{p}]\nstlxr {st:w}, {v:x}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = st
        return old
    }
    var w := v
    unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
        asm("xchg qword ptr [{p}], {w:r}", p: in(reg) p, w: inout(reg) w, options(nostack, preserves_flags))
    }
    return w
}

export SharedBytesAdd64(c: &SharedBytesCore, off: int, v: u64): u64 {
    p := ElemPtr(c, off, 8)
    if Target.arch == Arch.Arm64 {
        var old: u64 = 0
        var tmp: u64 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("1:\nldaxr {old:x}, [{p}]\nadd {tmp:x}, {old:x}, {v:x}\nstlxr {st:w}, {tmp:x}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var w := v
    unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
        asm("lock xadd qword ptr [{p}], {w:r}", p: in(reg) p, w: inout(reg) w, options(nostack))
    }
    return w
}

export SharedBytesSub64(c: &SharedBytesCore, off: int, v: u64): u64 {
    return SharedBytesAdd64(c, off, 0 -% v)
}

export SharedBytesAnd64(c: &SharedBytesCore, off: int, v: u64): u64 {
    p := ElemPtr(c, off, 8)
    if Target.arch == Arch.Arm64 {
        var old: u64 = 0
        var tmp: u64 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("1:\nldaxr {old:x}, [{p}]\nand {tmp:x}, {old:x}, {v:x}\nstlxr {st:w}, {tmp:x}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var old: u64 = 0
    var tmp: u64 = 0
    unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
        asm("mov rax, qword ptr [{p}]\n2:\nmov {tmp:r}, rax\nand {tmp:r}, {v:r}\nlock cmpxchg qword ptr [{p}], {tmp:r}\njne 2b", old: out("rax") old, tmp: out(reg) tmp, p: in(reg) p, v: in(reg) v, options(nostack))
    }
    _ = tmp
    return old
}

export SharedBytesOr64(c: &SharedBytesCore, off: int, v: u64): u64 {
    p := ElemPtr(c, off, 8)
    if Target.arch == Arch.Arm64 {
        var old: u64 = 0
        var tmp: u64 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("1:\nldaxr {old:x}, [{p}]\norr {tmp:x}, {old:x}, {v:x}\nstlxr {st:w}, {tmp:x}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var old: u64 = 0
    var tmp: u64 = 0
    unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
        asm("mov rax, qword ptr [{p}]\n2:\nmov {tmp:r}, rax\nor {tmp:r}, {v:r}\nlock cmpxchg qword ptr [{p}], {tmp:r}\njne 2b", old: out("rax") old, tmp: out(reg) tmp, p: in(reg) p, v: in(reg) v, options(nostack))
    }
    _ = tmp
    return old
}

export SharedBytesXor64(c: &SharedBytesCore, off: int, v: u64): u64 {
    p := ElemPtr(c, off, 8)
    if Target.arch == Arch.Arm64 {
        var old: u64 = 0
        var tmp: u64 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("1:\nldaxr {old:x}, [{p}]\neor {tmp:x}, {old:x}, {v:x}\nstlxr {st:w}, {tmp:x}, [{p}]\ncbnz {st:w}, 1b", old: out(reg) old, tmp: out(reg) tmp, st: out(reg) st, p: in(reg) p, v: in(reg) v, options(nostack))
        }
        _ = tmp
        _ = st
        return old
    }
    var old: u64 = 0
    var tmp: u64 = 0
    unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
        asm("mov rax, qword ptr [{p}]\n2:\nmov {tmp:r}, rax\nxor {tmp:r}, {v:r}\nlock cmpxchg qword ptr [{p}], {tmp:r}\njne 2b", old: out("rax") old, tmp: out(reg) tmp, p: in(reg) p, v: in(reg) v, options(nostack))
    }
    _ = tmp
    return old
}

export SharedBytesCas64(c: &SharedBytesCore, off: int, expected: u64, replacement: u64): u64 {
    p := ElemPtr(c, off, 8)
    if Target.arch == Arch.Arm64 {
        var old: u64 = 0
        var st: u32 = 0
        unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
            asm("1:\nldaxr {old:x}, [{p}]\ncmp {old:x}, {exp:x}\nb.ne 2f\nstlxr {st:w}, {rep:x}, [{p}]\ncbnz {st:w}, 1b\nb 3f\n2:\nclrex\n3:", old: out(reg) old, st: out(reg) st, p: in(reg) p, exp: in(reg) expected, rep: in(reg) replacement, options(nostack))
        }
        _ = st
        return old
    }
    var cur := expected
    unsafe "p is an aligned in-bounds 8-byte address in shared bytes" {
        asm("lock cmpxchg qword ptr [{p}], {rep:r}", p: in(reg) p, cur: inout("rax") cur, rep: in(reg) replacement, options(nostack))
    }
    return cur
}

// ---- Element-wise tear-free bulk copy and fill ----

CopyDown(dst: *u8, src: *u8, byte_len: int): bool {
    da := raw.Addr(dst)
    sa := raw.Addr(src)
    return da > sa && da - sa < Cast[uint](byte_len)
}

StepPtr(base: *u8, byte_off: int): *u8 {
    unsafe "byte_off lies within the SpanPtr-verified shared byte range" {
        return raw.Offset(base, byte_off)
    }
}

export SharedBytesCopy8(
    dst: &SharedBytesCore,
    dst_off: int,
    src: &SharedBytesCore,
    src_off: int,
    count: int,
) {
    d := SpanPtr(dst, dst_off, 1, count)
    s := SpanPtr(src, src_off, 1, count)
    if count == 0 {
        return
    }
    if CopyDown(d, s, count) {
        var i := count - 1
        for i >= 0 {
            RawStore8(StepPtr(d, i), RawLoad8(StepPtr(s, i), 5), 5)
            i -= 1
        }
        return
    }
    for i in 0..count {
        RawStore8(StepPtr(d, i), RawLoad8(StepPtr(s, i), 5), 5)
    }
}

export SharedBytesFill8(dst: &SharedBytesCore, dst_off: int, v: u8, count: int) {
    d := SpanPtr(dst, dst_off, 1, count)
    for i in 0..count {
        RawStore8(StepPtr(d, i), v, 5)
    }
}

export SharedBytesCopy16(
    dst: &SharedBytesCore,
    dst_off: int,
    src: &SharedBytesCore,
    src_off: int,
    count: int,
) {
    d := SpanPtr(dst, dst_off, 2, count)
    s := SpanPtr(src, src_off, 2, count)
    if count == 0 {
        return
    }
    if CopyDown(d, s, count * 2) {
        var i := count - 1
        for i >= 0 {
            RawStore16(StepPtr(d, i * 2), RawLoad16(StepPtr(s, i * 2), 5), 5)
            i -= 1
        }
        return
    }
    for i in 0..count {
        RawStore16(StepPtr(d, i * 2), RawLoad16(StepPtr(s, i * 2), 5), 5)
    }
}

export SharedBytesFill16(dst: &SharedBytesCore, dst_off: int, v: u16, count: int) {
    d := SpanPtr(dst, dst_off, 2, count)
    for i in 0..count {
        RawStore16(StepPtr(d, i * 2), v, 5)
    }
}

export SharedBytesCopy32(
    dst: &SharedBytesCore,
    dst_off: int,
    src: &SharedBytesCore,
    src_off: int,
    count: int,
) {
    d := SpanPtr(dst, dst_off, 4, count)
    s := SpanPtr(src, src_off, 4, count)
    if count == 0 {
        return
    }
    if CopyDown(d, s, count * 4) {
        var i := count - 1
        for i >= 0 {
            RawStore32(StepPtr(d, i * 4), RawLoad32(StepPtr(s, i * 4), 5), 5)
            i -= 1
        }
        return
    }
    for i in 0..count {
        RawStore32(StepPtr(d, i * 4), RawLoad32(StepPtr(s, i * 4), 5), 5)
    }
}

export SharedBytesFill32(dst: &SharedBytesCore, dst_off: int, v: u32, count: int) {
    d := SpanPtr(dst, dst_off, 4, count)
    for i in 0..count {
        RawStore32(StepPtr(d, i * 4), v, 5)
    }
}

export SharedBytesCopy64(
    dst: &SharedBytesCore,
    dst_off: int,
    src: &SharedBytesCore,
    src_off: int,
    count: int,
) {
    d := SpanPtr(dst, dst_off, 8, count)
    s := SpanPtr(src, src_off, 8, count)
    if count == 0 {
        return
    }
    if CopyDown(d, s, count * 8) {
        var i := count - 1
        for i >= 0 {
            RawStore64(StepPtr(d, i * 8), RawLoad64(StepPtr(s, i * 8), 5), 5)
            i -= 1
        }
        return
    }
    for i in 0..count {
        RawStore64(StepPtr(d, i * 8), RawLoad64(StepPtr(s, i * 8), 5), 5)
    }
}

export SharedBytesFill64(dst: &SharedBytesCore, dst_off: int, v: u64, count: int) {
    d := SpanPtr(dst, dst_off, 8, count)
    for i in 0..count {
        RawStore64(StepPtr(d, i * 8), v, 5)
    }
}
