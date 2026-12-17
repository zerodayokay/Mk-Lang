// Why: verify RootScope exact shadow-stack multi-slab growth, LIFO scoping,
// opaque Get/Set/Visit relocation across calls, and EnterExternalStack /
// active-carrier fallback from custom switched stacks without rogue tasks.
//
// What: unit and integration tests for std.runtime shadow-stack and external
// stack registration primitives.
//
// How: recursive root scopes exercise chunked slab growth and shrink, opaque
// helper calls verify no register caching across Visit, and inline asm stack
// switches onto heap buffers test task/carrier resolution on shared and
// pinned carriers.

import std.raw
import std.rt
import std.sys
import std.task

struct RootHandle {
    addr: u64
}

struct Small3 {
    a: u16
    b: u8
}

PushRecursive(rs: &RootScope, depth: int, base: u64, delta: u64) {
    if depth <= 0 {
        return
    }
    var r := rs.Push(base + Trunc[u64](depth))
    defer r.Pop()
    if depth == 1 {
        Assert(rs.Len() >= 1)
        seen := raw.Atomic[int].New(0)
        // Expected relocation is verified on the stack unwind below.
        rs.Visit(fn(slot: mut u64) {
            *slot = *slot + delta
            _ = seen.Add(1)
        })
        Assert(seen.Load() == rs.Len())
    } else {
        PushRecursive(rs, depth - 1, base, delta)
    }
    Assert(r.Get() == base + Trunc[u64](depth) + delta)
}

RelocateThroughCall(rs: &RootScope, delta: u64) {
    rs.Visit(fn(slot: mut u64) {
        *slot = *slot + delta
    })
}

MutateAndRelocate(rs: &RootScope, ptr_root: &Root[*u8], val_root: &Root[u64], step: u64) {
    a := (*ptr_root).Get()
    b := (*val_root).Get()
    RelocateThroughCall(rs, step)
    a2 := (*ptr_root).Get()
    b2 := (*val_root).Get()
    Assert(raw.Addr(a2) == raw.Addr(a) + Trunc[uint](step))
    Assert(b2 == b + step)
}

CallOnCustomStack(new_sp: uint, fn_addr: uint, arg: uint) {
    if Target.arch == Arch.X64 {
        unsafe "switches SP to caller-owned 16-byte aligned custom stack and restores it on return" {
            asm("push rbx\nmov rbx, rsp\nmov rsp, r8\nsub rsp, 32\nmov rdi, rax\nmov rcx, rax\ncall r9\nmov rsp, rbx\npop rbx",
                in("r8") new_sp, in("r9") fn_addr, in("rax") arg, out("rdi") _, clobber_abi("C"))
        }
    } else if Target.arch == Arch.Arm64 {
        unsafe "switches SP to caller-owned 16-byte aligned custom stack and restores it on return" {
            asm("sub sp, sp, #16\nstr x19, [sp]\nmov x19, sp\nmov sp, x2\nblr x1\nmov sp, x19\nldr x19, [sp]\nadd sp, sp, #16",
                in("x0") arg, in("x1") fn_addr, in("x2") new_sp, clobber_abi("C"))
        }
    }
}

struct ExtProbeState {
    do_yield: bool
    got_slot: uint
    got_lo: uint
    got_hi: uint
    got_rem: uint
    got_from_c: bool
    got_on_mk: bool
    got_has_io: bool
    got_tid: u64
    got_root: u64
}

ExtStackTarget(arg: uint) {
    unsafe "arg points to the caller stack frame's ExtProbeState alive across the synchronous CallOnCustomStack" {
        st := raw.FromAddr[ExtProbeState](arg)
        if (*st).do_yield {
            if y_io := TaskIo() {
                y_io.Yield() else {}
            }
        }
        (*st).got_slot = raw.Addr(rt.CurrentSlot())
        b := StackBounds()
        (*st).got_lo = b.lo
        (*st).got_hi = b.hi
        (*st).got_rem = StackRemaining()
        (*st).got_from_c = task.FromCNeeded()
        (*st).got_on_mk = rt.IsExternalStackAddr(rt.StackPointer())
        if cur_io := TaskIo() {
            _ = cur_io
            (*st).got_has_io = true
        } else {
            (*st).got_has_io = false
        }
        (*st).got_tid = sys.ThreadId()
        m := rt.HeapAlloc(128, 8)
        if !raw.IsNull(m) {
            rt.HeapFree(m, 128, 8)
        }
        var rs := RootScope.NewWithSlab(4)
        defer rs.Free()
        var r := rs.Push(u64(77))
        defer r.Pop()
        rs.Visit(fn(slot: mut u64) {
            *slot = *slot + 23
        })
        (*st).got_root = r.Get()
    }
}

RunExtProbeWith(
    expected_lo: uint,
    expected_hi: uint,
    top: uint,
    expect_on_mk: bool,
    do_yield: bool,
) {
    slot_addr := raw.Addr(rt.CurrentSlot())
    tid := sys.ThreadId()
    var probe := ExtProbeState(
        do_yield,
        got_lo: 1,
        got_hi: 1,
        got_from_c: true,
        ..zero
    )
    var f: fn(uint) = ExtStackTarget
    var fn_addr: uint = 0
    unsafe "f is a non-capturing function pointer" {
        fn_addr = raw.Read(raw.PtrCast[fn(uint), uint](raw.Of(&f)))
    }
    CallOnCustomStack(top, fn_addr, raw.Addr(raw.OfMut(mut probe)))
    Assert(probe.got_slot == slot_addr)
    Assert(probe.got_lo == expected_lo)
    Assert(probe.got_hi == expected_hi)
    Assert(probe.got_from_c == false)
    Assert(probe.got_has_io == true)
    if !do_yield {
        Assert(probe.got_tid == tid)
    }
    Assert(probe.got_root == 100)
    if expected_lo != 0 {
        Assert(probe.got_rem > 0 && probe.got_rem <= expected_hi - expected_lo)
    } else {
        Assert(probe.got_rem == 0)
    }
    Assert(probe.got_on_mk == expect_on_mk)
}

RunExtProbe(expected_lo: uint, expected_hi: uint, top: uint, expect_on_mk: bool) {
    RunExtProbeWith(expected_lo, expected_hi, top, expect_on_mk, false)
}

test "RootScope grows across multiple slabs, relocates via Visit, and enforces LIFO shrink" (sys: &System) {
    var rs := RootScope.New()
    defer rs.Free()
    Assert(rs.Len() == 0 && rs.Slabs() == 0)

    PushRecursive(&rs, 220, 0x10000, 0x4000)
    Assert(rs.Len() == 0)
    // Excess slabs beyond a single spare are freed when shrinking back.
    Assert(rs.Slabs() <= 2)

    // Pushing across > 64 roots on default slab capacity creates multiple contiguous slabs.
    var rs2 := RootScope.NewWithSlab(4)
    defer rs2.Free()
    PushRecursive(&rs2, 40, 1000, 50)
    Assert(rs2.Len() == 0)
    Assert(rs2.Slabs() <= 2)
}

test "RootScope Visit visits multiple slabs and preserves insertion order across Get and Set" (sys: &System) {
    var rs := RootScope.NewWithSlab(2)
    defer rs.Free()

    var r1 := rs.Push(u64(10))
    defer r1.Pop()
    var r2 := rs.Push(u64(20))
    defer r2.Pop()
    Assert(rs.Slabs() == 1)

    var r3 := rs.Push(u64(30))
    defer r3.Pop()
    Assert(rs.Slabs() == 2 && rs.Len() == 3)

    var r4 := rs.Push(u64(40))
    defer r4.Pop()
    var r5 := rs.Push(u64(50))
    defer r5.Pop()
    Assert(rs.Slabs() == 2 && rs.Len() == 5)

    var r6 := rs.Push(u64(60))
    defer r6.Pop()
    var r7 := rs.Push(u64(70))
    defer r7.Pop()
    Assert(rs.Slabs() == 3 && rs.Len() == 7)

    r3.Set(u64(300))

    order := raw.Atomic[int].New(0)
    rs.Visit(fn(slot: mut u64) {
        idx := order.Add(1)
        *slot = *slot + Trunc[u64](idx + 1)
    })
    Assert(order.Load() == 7)
    Assert(r1.Get() == 11)
    Assert(r2.Get() == 22)
    Assert(r3.Get() == 303)
    Assert(r4.Get() == 44)
    Assert(r5.Get() == 55)
    Assert(r6.Get() == 66)
    Assert(r7.Get() == 77)
}

test "Root supports Plain 64-bit values, raw pointers, smaller Plain values, and prevents register caching across calls" (sys: &System) {
    var rs := RootScope.New()
    defer rs.Free()

    unsafe "raw pointers fabricated for address relocation arithmetic only" {
        var rp := rs.Push(raw.FromAddr[u8](0x100000))
        defer rp.Pop()
        var rv := rs.Push(u64(0x200000))
        defer rv.Pop()

        MutateAndRelocate(&rs, &rp, &rv, 0x1000)
        MutateAndRelocate(&rs, &rp, &rv, 0x2000)
        Assert(raw.Addr(rp.Get()) == 0x103000)
        Assert(rv.Get() == 0x203000)
    }

    var rh := rs.Push(RootHandle(addr: 999))
    defer rh.Pop()
    var r32 := rs.Push(u32(12))
    defer r32.Pop()
    var r16 := rs.Push(u16(50))
    defer r16.Pop()
    var r8 := rs.Push(u8(7))
    defer r8.Pop()
    var rs3 := rs.Push(Small3(a: 300, b: 9))
    defer rs3.Pop()
    rs.Visit(fn(slot: mut u64) {
        *slot = *slot + 1
    })
    Assert(rh.Get().addr == 1000)
    Assert(r32.Get() == 13)
    Assert(r16.Get() == 51)
    Assert(r8.Get() == 8)
    Assert(rs3.Get().a == 301 && rs3.Get().b == 9)

    // Slab capacities above MaxRootSlabSlots clamp cleanly without failing.
    var clamped := RootScope.NewWithSlab(5000)
    defer clamped.Free()
    var rc := clamped.Push(u64(5))
    defer rc.Pop()
    Assert(rc.Get() == 5)
}

test "EnterExternalStack and WithExternalStack resolve task and bounds from a switched custom stack [env MK_CARRIERS=1]" (sys: &System) {
    if Target.arch != Arch.X64 && Target.arch != Arch.Arm64 {
        return
    }
    stack_size := 65536
    mem := rt.HeapAlloc(stack_size, 16)
    Assert(!raw.IsNull(mem))
    defer rt.HeapFree(mem, stack_size, 16)

    lo := raw.Addr(mem)
    hi := lo + Trunc[uint](stack_size)
    top := hi & ~Trunc[uint](15)

    // Registered external stack with explicit [lo, hi) bounds.
    var ext := EnterExternalStack(lo, hi)
    defer ext.Leave()
    RunExtProbe(lo, hi, top, true)

    // Nested WithExternalStack overrides bounds and restores outer bounds on exit.
    stack2 := rt.HeapAlloc(stack_size, 16)
    Assert(!raw.IsNull(stack2))
    defer rt.HeapFree(stack2, stack_size, 16)
    lo2 := raw.Addr(stack2)
    hi2 := lo2 + Trunc[uint](stack_size)
    top2 := hi2 & ~Trunc[uint](15)
    WithExternalStack(lo2, hi2, fn() {
        RunExtProbe(lo2, hi2, top2, true)
    })

    // Outer registration must be restored after WithExternalStack returns.
    RunExtProbe(lo, hi, top, true)
}

test "EnterExternalStack works with zero unknown bounds and active-carrier fallback without spawning rogue tasks [env MK_CARRIERS=1]" (sys: &System) {
    if Target.arch != Arch.X64 && Target.arch != Arch.Arm64 {
        return
    }
    stack_size := 65536
    mem := rt.HeapAlloc(stack_size, 16)
    Assert(!raw.IsNull(mem))
    defer rt.HeapFree(mem, stack_size, 16)

    lo := raw.Addr(mem)
    hi := lo + Trunc[uint](stack_size)
    top := hi & ~Trunc[uint](15)

    // Fallback without EnterExternalStack still resolves active carrier / slot and avoids FromCNeeded rogue tasks.
    RunExtProbe(0, 0, top, false)

    // Registration with unknown (0, 0) bounds resolves task without failing StackBounds.
    WithExternalStack(0, 0, fn() {
        RunExtProbe(0, 0, top, false)
    })
}

DedicatedExtProbe(lo: uint, hi: uint, top: uint) {
    WithExternalStack(lo, hi, fn() {
        RunExtProbe(lo, hi, top, true)
    })
}

test "EnterExternalStack resolves properly on Dedicated and Thread pinned carriers and after yielding" (sys: &System) {
    if Target.arch != Arch.X64 && Target.arch != Arch.Arm64 {
        return
    }
    stack_size := 65536
    mem := rt.HeapAlloc(stack_size, 16)
    Assert(!raw.IsNull(mem))
    defer rt.HeapFree(mem, stack_size, 16)
    lo := raw.Addr(mem)
    hi := lo + Trunc[uint](stack_size)
    top := hi & ~Trunc[uint](15)

    // Verify across yields/sleeps and yielding directly while on the custom stack.
    YieldIfNeeded(sys.io).Must()
    WithExternalStack(lo, hi, fn() {
        RunExtProbe(lo, hi, top, true)
        RunExtProbeWith(lo, hi, top, true, true)
    })

    dio := Dedicated(sys.io)
    scope s := dio.Scope() {
        s.go DedicatedExtProbe(lo, hi, top)
    }

    j := Thread(sys.io, fn(tio: Io) {
        _ = tio
        t_size := 65536
        mem2 := rt.HeapAlloc(t_size, 16)
        Assert(!raw.IsNull(mem2))
        defer rt.HeapFree(mem2, t_size, 16)
        tlo := raw.Addr(mem2)
        thi := tlo + Trunc[uint](t_size)
        ttop := thi & ~Trunc[uint](15)
        WithExternalStack(tlo, thi, fn() {
            RunExtProbe(tlo, thi, ttop, true)
        })
    })
    j.Join(sys.io).Must()
}
