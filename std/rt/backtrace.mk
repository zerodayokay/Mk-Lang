// Why: a panic report that names only the panic site leaves the reader to
// guess how the program got there; the backtrace lists the calls.
//
// What: BacktraceWanted and WriteBacktrace, with FnSite (a Mk function's
// row in Rt.func_table), StdIn, Significant, InImage, ChainFrames and
// StackRange.
//
// How: after the report's first line, one line per frame of the reporting
// thread's stack: a Mk function's name and the file of its definition, from
// Rt.func_table (each row site is an FnSite, internal/codegen functable.go);
// a frame outside the image (a system DLL, a code region) prints its
// address. A frame in the image with no site (a support routine, a thunk,
// a function the compiler made, such as Main's report wrapper) has no
// line, and neither have the frames below the last one outside std.task,
// std.rt and std.sys: the start of Main or of a task, the same in every
// program. The frames come from sys.UnwindFrames
// (Windows: RtlVirtualUnwind, as FaultOwner walks, plus JIT tables registered
// via CodeRegion.RegisterUnwind), or on Linux and macOS from the frame chain
// when the build has frame pointers on (with an in-process .eh_frame unwinder
// hooked lazily when vm.CodeRegion.RegisterUnwind registers JIT frames); with
// frame pointers off and no registered JIT unwind table, the report says so.
// The walk stops at a frame it cannot unwind. Frames carry no line numbers
// (the line tables are not read); the site keeps its exact line.
//
// The backtrace is written unless MK_BACKTRACE is 0 or off (in the
// environment the process started with). The report's first line
// is unchanged, and every reader that compares a report (the corpus, the
// driver's panic tests) reads it up to the line "backtrace:".

import std.raw
import std.sys

// FramePointers is the build's --frame-pointers setting (a constant of
// every pack). O(1); allocates nothing.
FramePointers(): bool

// FramePointer reads rbp (x29 on aarch64) by inline asm: under
// --frame-pointers the head of the frame chain. O(1); allocates nothing.
FramePointer(): uint

// FnSite is a Mk function's row site: its Site, then its name's length,
// then the name's bytes, at FnNameAt (codegen's fnSite).
struct FnSite {
    site: Site
    nlen: u32
}

// FnNameAt is the offset of an FnSite's name bytes.
const FnNameAt: int = 28

// BacktraceFrames is the most frames a backtrace walks.
const BacktraceFrames: int = 64

/// BacktraceWanted is whether the report gets its backtrace: yes unless
/// MK_BACKTRACE is 0 or off. O(environment); allocates nothing.
export BacktraceWanted(): bool {
    // Byte compares, not ==: no string compare code joins every program's
    // report (hello's budget).
    if v := Env("MK_BACKTRACE") {
        b := v.AsBytes()
        return !(b.Len() == 1 && b[0] == 48 || b.Len() == 3 && b[0] == 111 && b[1] == 102 && b[2] == 102)
    }
    return true
}

// Under is whether file lies under the directory d ("std/rt/"), by bytes.
Under(file: str, d: str): bool {
    f := file.AsBytes()
    p := d.AsBytes()
    if f.Len() < p.Len() {
        return false
    }
    for i in 0..p.Len() {
        if f[i] != p[i] {
            return false
        }
    }
    return true
}

// StdIn is whether row is a std function's whose file lies under std's
// directory d ("std/rt/"). A row is std's by its empty name: codegen's
// funcRows gives std's rows none (hello's budget) and every other Mk
// function's row one, so a package's own std/ directory is not std.
StdIn(row: *Site, d: str): bool {
    unsafe "row is a Mk function's FnSite (codegen's funcRows), alive for the process" {
        return (*raw.PtrCast[Site, FnSite](row)).nlen == 0 && Under((*row).file, d)
    }
}

// Significant is whether a frame's row names code outside the start of
// Main and of tasks: a site that is not std.task's, std.rt's or std.sys's.
Significant(row: *Site): bool {
    return !raw.IsNull(row) && !(StdIn(
        row,
        "std/task/",
    ) || StdIn(row, "std/rt/") || StdIn(row, "std/sys/"))
}

// InImage is whether pc lies in the executable image Init recorded.
InImage(pc: uint): bool {
    // Edge: Init's stores, before any task or report.
    hi := Trunc[uint](Rt.image_hi.Load())
    return hi != 0 && pc >= Trunc[uint](Rt.image_lo.Load()) && pc < hi
}

var JitBacktraceHook: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var JitEhUnregHook: raw.Atomic[u64] = raw.Atomic[u64].New(0)

// SetJitUnwindHooks installs the JIT .eh_frame unwinder and cleanup hooks on
// the first vm.CodeRegion.RegisterUnwind call, leaving programs that never
// register JIT unwind tables completely free of .eh_frame code.
export SetJitUnwindHooks(bt: fn(mut []uint): int, unreg: fn(uint)) {
    var btw: u64 = 0
    var uw: u64 = 0
    unsafe "function values fit in 8 bytes and are stored atomically before publishing" {
        btw = raw.Read(raw.PtrCast[fn(mut []uint): int, u64](raw.Of(&bt)))
        uw = raw.Read(raw.PtrCast[fn(uint), u64](raw.Of(&unreg)))
    }
    // Edge: seq_cst; publishes unregister hook before backtrace hook enables EhUnregister/WriteBacktrace callers.
    JitEhUnregHook.Store(uw)
    JitBacktraceHook.Store(btw)
}

/// EhUnregister notifies the JIT `.eh_frame` registry to remove entries for
/// x_base when hooks have been installed; no-op otherwise.
export EhUnregister(x_base: uint) {
    // Edge: seq_cst; pairs with SetJitUnwindHooks's Store when JIT unwind tables are registered.
    w := JitEhUnregHook.Load()
    if w == 0 {
        return
    }
    unsafe "w was stored by SetJitUnwindHooks" {
        var f := raw.Read(raw.PtrCast[u64, fn(uint)](raw.Of(&w)))
        f(x_base)
    }
}

InJitPc(pc: uint): bool {
    return sys.InCodeRegion(pc) || sys.InCodeRegion(pc -% 1)
}

/// WriteBacktrace writes the running thread's frames to standard error:
/// "backtrace:" then one line per frame, from the first frame outside the
/// report's own code (std.rt and std.sys) to the last outside the start
/// of Main or of a task; or "backtrace: frame
/// pointers were off" on a target walked by the frame chain when the build
/// has none (and no registered JIT `.eh_frame` applies). Reads only inside
/// the running stack's bounds. O(frames x rows); allocates nothing.
export WriteBacktrace() {
    var pcs: [64]uint = [0; 64]
    w := Writer()
    // A target with no unwinder of its own needs the frame chain; a
    // constant, so Windows links no chain walk (hello's budget).
    chain := !sys.UnwindsFrames
    // Edge: seq_cst; pairs with SetJitUnwindHooks before walking registered JIT .eh_frame tables.
    btw := JitBacktraceHook.Load()
    var n := -1
    if btw != 0 {
        unsafe "btw was stored by SetJitUnwindHooks" {
            var jit_walk := raw.Read(raw.PtrCast[u64, fn(mut []uint): int](raw.Of(&btw)))
            n = jit_walk(mut pcs)
        }
    }
    if n < 0 && chain && !FramePointers() {
        w("backtrace: frame pointers were off\n".AsBytes())
        return
    }
    // The header first: a fault in the walk (a nested panic at stage 2,
    // which only exits) leaves it and the report's line written.
    w("backtrace:\n".AsBytes())
    if n < 0 {
        n = if chain { ChainFrames(mut pcs, FramePointer()) } else { sys.UnwindFrames(mut pcs) }
    }
    // The frames below the last Significant one are the start of Main or
    // of a task, the same in every program: left out. A walk that filled
    // pcs may have stopped short of the start, and one with no
    // Significant frame (a panic in the start itself) is all start: both
    // keep them.
    var end := n
    if n < BacktraceFrames {
        var i := n
        for i > 0 && !Significant(FaultSite(pcs[i - 1] -% 1, 0)) {
            i -= 1
        }
        if i > 0 {
            end = i
        }
    }
    var skipping := true
    for i in 0..end {
        // Every frame is a return address, past its call: the call is at
        // pc - 1, inside the caller even when the call is its last
        // instruction.
        pc := pcs[i]
        row := FaultSite(pc -% 1, 0)
        // The line's pieces: "  ", the name, " (", the file, ")\n"; or
        // "  ", 0x and the address in hex, and "\n" outside Mk code.
        var hex: [18]u8 = [48; 18]
        var parts: [5]str = ["  ", "", " (", "", ")\n"]
        if raw.IsNull(row) {
            // Code of the image with no site is a support routine, a
            // thunk or a function the compiler made (Main's report
            // wrapper): nothing a reader wrote, so no line. A frame inside
            // a vm.CodeRegion stops internal-frame skipping so JIT frames print.
            if InJitPc(pc) {
                skipping = false
            } else if skipping || InImage(pc) {
                continue
            }
            // The digits from the last, as many as the address needs (a
            // loop of data-dependent length stays a small loop), then 0x.
            var x := pc
            var k := 17
            for {
                d := Trunc[u8](x & 15)
                hex[k] = if d < 10 { 48 + d } else { 87 + d }
                x = x >> 4
                k -= 1
                if x == 0 || k < 2 {
                    break
                }
            }
            hex[k] = 120
            hex[k - 1] = 48
            unsafe "hex[k - 1..18] is ASCII" {
                parts[1] = raw.Str(raw.Offset(raw.Data(&hex), k - 1), 19 - k)
            }
            parts[2] = ""
            parts[4] = "\n"
        } else {
            unsafe "row's site is a Mk function's FnSite (codegen's funcRows): its name's bytes follow it, alive for the process" {
                f := raw.PtrCast[Site, FnSite](row)
                parts[1] = raw.Str(raw.Offset(raw.PtrCast[Site, u8](row), FnNameAt), int((*f).nlen))
                parts[3] = (*row).file
                if (*f).nlen == 0 {
                    // std's rows carry no name (hello's budget): the file.
                    parts[2] = ""
                    parts[4] = "\n"
                }
            }
            if skipping {
                if StdIn(row, "std/rt/") || StdIn(row, "std/sys/") {
                    continue
                }
                skipping = false
            }
        }
        // Each piece in order, as the report's long form is.
        for p in parts {
            w(p.AsBytes())
        }
    }
}

// BtWrite holds sys.FatalWrite's fn value as a word (Writer).
var BtWrite: raw.Atomic[u64] = raw.Atomic[u64].New(0)

// Writer is sys.FatalWrite, called through a word an atomic load reads,
// so the optimizer cannot inline its console code at each of the
// backtrace's writes: every program carries the backtrace, and hello's
// size budget (64 KiB) has no room for those copies.
Writer(): fn([]u8) {
    var f: fn([]u8) = sys.FatalWrite
    unsafe "f's bytes are a fn value's; the word holds them" {
        // Edge: only this thread reads it back (the panicking one); a
        // racing writer stores the same bytes.
        BtWrite.Store(raw.Read(raw.PtrCast[fn([]u8), u64](raw.Of(&f))))
        var b := BtWrite.Load()
        return raw.Read(raw.PtrCast[u64, fn([]u8)](raw.OfMut(mut b)))
    }
}

// ChainFrames follows the frame chain from fp, System V's layout (the
// saved frame pointer at fp, the return address above it), into pcs while
// each frame lies inside the running stack and above the last; the
// number of frames.
ChainFrames(pcs: mut []uint, var fp: uint): int {
    (lo, hi) := StackRange()
    var n := 0
    unsafe "each read is of 16 bytes inside the running stack's bounds" {
        for n < pcs.Len() {
            if fp < lo || fp > hi -% 16 || fp & 7 != 0 {
                break
            }
            next := raw.Read(raw.FromAddr[uint](fp))
            ra := raw.Read(raw.FromAddr[uint](fp + 8))
            if ra == 0 {
                break
            }
            pcs[n] = ra
            n += 1
            if next <= fp {
                break
            }
            fp = next
        }
    }
    return n
}

// StackRangeAt returns the thread or task stack bounds containing sp, checking
// task slots, any registered external stack for CurrentSlot, OS thread bounds,
// and finally SysStackAt when sp lies on the main stack before SysStacks.
export StackRangeAt(sp: uint): (lo: uint, hi: uint) {
    unsafe "sp is a stack address passed as a non-dereferenced key to SlotOf" {
        slot := SlotOf(raw.FromAddr[u8](sp))
        if !raw.IsNull(slot) {
            hi := raw.Addr(slot)
            return (lo: SlotBase(hi + Trunc[uint](HeaderBytes)), hi)
        }
    }
    cur := CurrentSlot()
    if !raw.IsNull(cur) {
        ext := ExternalStackAt(cur, sp)
        if ext.active && ext.lo != 0 {
            return (lo: ext.lo, hi: ext.hi)
        }
        return (lo: 0, hi: 0)
    }
    b := sys.ThreadStackBounds()
    if b.lo != 0 || b.hi != 0 {
        return (lo: b.lo, hi: b.hi)
    }
    return SysStackAt(sp)
}

// StackRange is the running stack: a task's slot below its header, an active
// external stack registration for CurrentSlot, or the thread's own stack, from
// the OS or, where the OS gives none (Linux's main thread), from the recorded
// system stacks; (0, 0) when none is known.
StackRange(): (lo: uint, hi: uint) {
    return StackRangeAt(StackPointer())
}
