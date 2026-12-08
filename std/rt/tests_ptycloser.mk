// Why: CloseOnThread knows the closing thread it starts only by the value
// sys.ThreadStart gives, a thread id on Windows, and a handle of the
// process can have the same value; starting the thread must leave every
// handle of the process open.
//
// What: the Windows block RT-Pty-Closer, which closes pseudo-consoles
// through CloseOnThread while pipes hold every handle value up to past the
// ids threads started now get.
//
// How: the consoles are opened first (their pipe ends closed, as PtyClose
// asks), then a started thread's id sets how far the pipes go, then each
// console is closed on its thread, and each pipe is checked by a byte
// written to it and read back from it.

import std.core
import std.raw
import std.sys

// PcConsoles is how many consoles the block closes, each on its own thread.
const PcConsoles: int = 8
// PcPast is how far past a started thread's id the pipes' handle values go.
const PcPast: uint = 65536
// PcMaxPipes bounds the pipes the block opens (handle values up to about
// 8 times as many).
const PcMaxPipes: int = 40000

// PcIdle is the entry of the thread whose id sets how far the pipes go.
PcIdle(arg: *u8) {
}

// PcSlot is pipe i's word in the block's table: 2i the read end, 2i + 1
// the write end.
PcSlot(t: *u8, i: int): *uint {
    unsafe "t holds 2 * PcMaxPipes words, from HeapAlloc" {
        return raw.PtrCast[u8, uint](raw.Offset(t, i * SizeOf[uint]()))
    }
}

// PcRun is the block's body, outside it so that sys names the module (a
// test block's sys names its System): 0 when every pipe still works, else
// how many do not, or 1,000,000 + the step that failed.
PcRun(): int {
    if Target.os != core.Os.Windows {
        return 0
    }
    var hpc: [8]uint = [0; 8]
    var opened := 0
    for i in 0..PcConsoles {
        var ends := core.IoWords(a: 0, b: 0, c: 0, d: 0)
        r := sys.PtyOpen(80, 25, mut ends)
        if r.err == core.SysErr.Unsupported {
            break
        }
        if r.err != core.SysErr.None {
            return 1_000_001
        }
        _ = sys.Close(Trunc[uint](ends.a))
        _ = sys.Close(Trunc[uint](ends.b))
        hpc[i] = Trunc[uint](r.value)
        opened += 1
    }
    probe := sys.ThreadStart(PcIdle, raw.Null[u8](), 65536)
    if probe.err != core.SysErr.None {
        return 1_000_002
    }
    top := Trunc[uint](probe.value) + PcPast
    t := HeapAlloc(2 * PcMaxPipes * SizeOf[uint](), AlignOf[uint]())
    if raw.IsNull(t) {
        return 1_000_003
    }
    var n := 0
    for n < PcMaxPipes {
        p := sys.Pipe()
        if p.err != core.SysErr.None {
            break
        }
        unsafe "slots 2n and 2n + 1 are in the table" {
            raw.Write(PcSlot(t, 2 * n), Trunc[uint](p.value))
            raw.Write(PcSlot(t, 2 * n + 1), Trunc[uint](p.os))
        }
        n += 1
        if Trunc[uint](p.value) > top && Trunc[uint](p.os) > top {
            break
        }
    }
    var bad := 0
    for i in 0..opened {
        if !CloseOnThread(hpc[i]) {
            bad += 1
        }
    }
    for i in 0..n {
        var r: uint = 0
        var w: uint = 0
        unsafe "slots 2i and 2i + 1 are in the table" {
            r = raw.Read(PcSlot(t, 2 * i))
            w = raw.Read(PcSlot(t, 2 * i + 1))
        }
        one: [1]u8 = [Trunc[u8](i % 251)]
        var got: [1]u8 = [0]
        wr := sys.WriteSync(w, &one, -1)
        if wr.err != core.SysErr.None || wr.value != 1 {
            bad += 1
        } else {
            rd := sys.ReadOnce(r, mut got, -1)
            if rd.err != core.SysErr.None || rd.value != 1 || got[0] != one[0] {
                bad += 1
            }
        }
        _ = sys.Close(r)
        _ = sys.Close(w)
    }
    HeapFree(t, 2 * PcMaxPipes * SizeOf[uint](), AlignOf[uint]())
    return bad
}

test "RT-Pty-Closer closing consoles on their threads leaves every handle open" {
    Assert(PcRun() == 0)
}
