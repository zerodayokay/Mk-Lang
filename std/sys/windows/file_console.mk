// Why: Windows console input requires ReadConsoleW UTF-16 decoding with
// surrogate and UTF-8 carry state, and synchronous positioned I/O on overlapped
// handles requires a reusable pool of manual-reset Win32 events.
//
// What: ConInState, ConsoleRead, ConsoleReadLocked, IsCharDevice, EvState,
// EvPage, EvTake, and EvGive.
//
// How: serializes console reads under an atomic spinlock with 7-byte UTF-8 and
// high-surrogate carry, and pools 64 manual-reset events in a lazily committed
// page.

import std.raw

// ConIn is the console's read carry: one per process, because a process
// has one console input buffer. pend holds the UTF-8 bytes that did not fit
// the last read's buffer (bits 0 to 55, first byte lowest, their count at
// 56 to 59); hi a high surrogate that ended the last read without its low
// half (0 for none). lock admits one reader at a time (a Cas from 0 to 1,
// released by Store(0): the release/acquire edge that hands pend and hi
// from one reader to the next; both are only read and written under it).
//
// At most 5 bytes are ever pending (ConsoleRead's bound), so 7 fit: a 1-
// or 2-byte read of an unpaired surrogate followed by a 3-byte scalar keeps
// 4 or 5, which a 3-byte store would run into the count's bits (ConRead
// step 4).
struct ConInState {
    lock: raw.Atomic[u32]
    pend: raw.Atomic[u64]
    hi: raw.Atomic[u32]
}

var ConIn: ConInState = Zero[ConInState]()

const ConPendMax: int = 7

// ConUnits bounds one ReadConsoleW (2 KiB of stack).
const ConUnits: int = 1024

// ConsoleRead reads a console as UTF-8: ReadFile on a console returns bytes
// in the input code page (GetConsoleCP, OEM 437 or 850 by default), so its
// non-ASCII input would not be UTF-8. This reads UTF-16 with
// ReadConsoleW and converts it, as Rust's std::sys::windows::stdio and
// Go's os.File on a console do:
//
// - At most buf.Len() / 3 units per call (a BMP unit is at most 3 bytes),
//   at least 1. One call decodes at most want + 1 units (a kept high
//   surrogate, or the one more unit read after a lone one), so it makes at
//   most 3 * want + 3 bytes: at most 3 more than buf holds when buf.Len()
//   >= 3, at most 5 more for a 1-byte buffer. The rest is kept (ConIn.pend)
//   and returned first, alone, by the next read.
// - A read that ends with success and no unit is ERROR_OPERATION_ABORTED:
//   CancelSynchronousIo (ThreadInterrupt) ends a console read that way
//   (measured on Windows 11: ReadConsoleW returns TRUE, 0
//   units, last error 995), and Rust's stdio.rs retries the same answer as
//   a Ctrl+C (not measured here). It is Canceled, never end of input (a 0
//   would make an interrupted pool read of standard input look like end of
//   input); ReadSync repeats it, as Linux ReadSync repeats EINTR, and the
//   pool repeats it when its job was not cancelled.
// - A high surrogate that ends a read waits for its low half in the next
//   read (when it is the only unit, one more unit is read now); an
//   unpaired surrogate becomes U+FFFD, as in every other UTF-16 decode of
//   std.sys.
// - Ctrl+Z as the first unit of a read is end of input (0), as Go and Rust
//   read it.
// - CancelSynchronousIo ends the wait with ERROR_OPERATION_ABORTED
//   (Canceled), so a pool read of standard input can be interrupted.
ConsoleRead(h: uint, buf: mut []u8): OsResult {
    if buf.Len() == 0 {
        return Ok(0)
    }
    // Edge: the Cas from 0 is the acquire of pend and hi (ConInState); the
    // Store(0) below the release.
    for !(ConIn.lock.Load() == 0 && ConIn.lock.Cas(0, 1)) {
        ThreadYield()
    }
    r := ConsoleReadLocked(h, buf)
    ConIn.lock.Store(0)
    return r
}

ConsoleReadLocked(h: uint, buf: mut []u8): OsResult {
    // Edge: none; pend and hi are read and written only under ConIn.lock, whose
    // Cas and Store order them (ConInState).
    pw := ConIn.pend.Load()
    np := Trunc[int](pw >> 56)
    if np > 0 {
        // Bytes left from the last read come first, alone.
        var n := 0
        for n < np && n < buf.Len() {
            buf[n] = Trunc[u8](pw >> (n * 8))
            n += 1
        }
        rest := (pw & 0xFF_FFFF_FFFF_FFFF) >> (n * 8)
        // Edge: none; under ConIn.lock (ConInState).
        ConIn.pend.Store(rest | (Trunc[u64](np - n) << 56))
        return Ok(i64(n))
    }
    hi := ConIn.hi.Load()
    var units: [ConUnits]u16 = [0; ConUnits]
    var start := 0
    if hi != 0 {
        units[0] = Trunc[u16](hi)
        start = 1
    }
    var want := buf.Len() / 3
    if want < 1 {
        want = 1
    }
    if want > ConUnits - 2 - start {
        want = ConUnits - 2 - start
    }
    var got: u32 = 0
    unsafe "kernel32; units has room for want units after start" {
        // Cleared first, so a 0-unit success is judged by this call's own
        // error, not a stale one.
        SetLastError(0)
        if ReadConsoleW(h, raw.Offset(
            raw.DataMut(mut units),
            start,
        ), Trunc[u32](want), raw.OfMut(mut got),
            raw.Null[u8]()) == 0 {
            return Fail(GetLastError())
        }
        if got == 0 && GetLastError() == 995 {
            // Interrupted (above): hi stays kept.
            return Fail(995)
        }
    }
    var total := start + int(got)
    if start == 0 && got > 0 && units[0] == 0x1A {
        return Ok(0)
    }
    if total == 1 && units[0] >= 0xD800 && units[0] < 0xDC00 {
        // A lone high surrogate: its low half is the next unit.
        var more: u32 = 0
        unsafe "kernel32; units[1] is free" {
            SetLastError(0)
            ok := ReadConsoleW(
                h,
                raw.Offset(raw.DataMut(mut units), 1),
                1,
                raw.OfMut(mut more),
                raw.Null[u8](),
            )
            if ok == 0 || (more == 0 && GetLastError() == 995) {
                e := GetLastError()
                // Edge: none; under ConIn.lock (ConInState).
                ConIn.hi.Store(u32(units[0]))
                return Fail(e)
            }
        }
        total += int(more)
    }
    var keep: u64 = 0
    if total > 1 && units[total - 1] >= 0xD800 && units[total - 1] < 0xDC00 {
        keep = u64(units[total - 1])
        total -= 1
    }
    // Decode16 reads one unit past a high surrogate: units[total] is 0
    // there (a kept surrogate is overwritten with the sentinel).
    units[total] = 0
    var n := 0
    var pend: u64 = 0
    var npend := 0
    var i := 0
    unsafe "units holds total units and a 0 after them" {
        p := raw.Data(&units)
        for i < total {
            (c, w) := Decode16(p, i)
            i += w
            var tmp: [4]u8 = [0; 4]
            m := PutScalar(mut tmp, 0, c)
            for j in 0..m {
                if n < buf.Len() {
                    buf[n] = tmp[j]
                    n += 1
                } else if npend < ConPendMax {
                    // npend <= 5 by the bound in ConsoleRead's comment; the
                    // test only keeps a broken bound from overwriting the
                    // count.
                    pend = pend | (u64(tmp[j]) << (npend * 8))
                    npend += 1
                }
            }
        }
    }
    // Edge: none; under ConIn.lock, released by ConsoleRead's Store(0) after
    // these.
    ConIn.pend.Store(pend | (Trunc[u64](npend) << 56))
    ConIn.hi.Store(Trunc[u32](keep))
    return Ok(i64(n))
}

// IsCharDevice: GetFileType says FILE_TYPE_CHAR (a console is one).
IsCharDevice(h: uint): bool {
    unsafe "a kernel32 call that passes no memory, only values and handles" {
        return GetFileType(h) == 2
    }
}

// The event pool of PosIo: EvSlots manual-reset events made on first use
// and kept, in a page made on first use (a Cas publishes it; a loser
// releases its own page). Slot i: the busy word at i * 16 (0 free, 1
// taken: the Cas takes it and EvGive's Store(0) hands it on, the
// release/acquire edge of a lock, which also publishes the event handle
// at i * 16 + 8). ReadFile and WriteFile reset the event before they start
// (the OVERLAPPED contract), so a slot's event is reused as is. With every
// slot taken, a temporary event is made and closed.
struct EvState {
    page: raw.Atomic[u64]
}

var Ev: EvState = EvState(page: raw.Atomic[u64].New(0))

const EvSlots: int = 64

EvPage(): *u8 {
    unsafe "the pool page, published by the Cas" {
        // Edge: the winner's Cas publishes the committed page; a Load that
        // reads it sees it.
        p := Ev.page.Load()
        if p != 0 {
            return raw.FromAddr[u8](Trunc[uint](p))
        }
        q := Reserve(4096, 4096)
        if raw.IsNull(q) || !Commit(q, 4096) {
            FreeMap(q, 4096)
            return raw.Null[u8]()
        }
        // Edge: the Cas from 0 publishes this page to every later Load.
        if Ev.page.Cas(0, u64(raw.Addr(q))) {
            return q
        }
        Release(q, 4096)
        return raw.FromAddr[u8](Trunc[uint](Ev.page.Load()))
    }
}

// EvTake is an event for one PosIo: a pool slot (slot >= 0), else a
// temporary one (slot -1); ev 0 when none could be made.
EvTake(): (slot: int, ev: uint) {
    pg := EvPage()
    unsafe "kernel32; the pool page's slots" {
        if !raw.IsNull(pg) {
            for i in 0..EvSlots {
                b := raw.PtrCast[u8, raw.Atomic[u32]](raw.Offset(pg, i * 16))
                // Edge: the Cas gives the slot to one thread (acquire); the
                // Store(0) that frees it is the release.
                if (*b).Load() != 0 || !(*b).Cas(0, 1) {
                    continue
                }
                var e := Trunc[uint](Get64(pg, i * 16 + 8))
                if e == 0 {
                    e = CreateEventW(raw.Null[u8](), 1, 0, raw.Null[u16]())
                    if e == 0 {
                        // Edge: the Store(0) frees the slot (release).
                        (*b).Store(0)
                        break
                    }
                    Put64(pg, i * 16 + 8, u64(e))
                }
                return (slot: i, ev: e)
            }
        }
        return (slot: -1, ev: CreateEventW(raw.Null[u8](), 1, 0, raw.Null[u16]()))
    }
}

// EvGive returns EvTake's event.
EvGive(slot: int, ev: uint) {
    unsafe "kernel32; the slot this thread took" {
        if slot < 0 {
            _ = CloseHandle(ev)
            return
        }
        (*raw.PtrCast[u8, raw.Atomic[u32]](raw.Offset(EvPage(), slot * 16))).Store(0)
    }
}
