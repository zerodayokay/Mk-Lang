// Why: std.fs makes directories that only one account reaches and tells who
// reaches an existing path, and std.sim must be able to answer both.
//
// What: MakePrivateDir, HoldDir, ReachOf and OwnerOf with their twins for a
// handle, EntryAt, and ReachJob's walk to the root.
//
// How: one pool job each, as call.mk's. ReachJob resolves the path, or takes
// that of the handle, and asks std.sys's OthersAt or OthersOf for what is there
// and then OthersAt for each directory above it:
// one that others may rename or replace makes a closed path movable, and one
// that nobody else passes closes everything below it.

import std.core
import std.raw
import std.sys

// ReachPath is the longest resolved path ReachJob looks at.
const ReachPath: int = 8192

/// MakePrivateDir makes the directory p with rights of its own from its first
/// moment (std.sys's contract). Pool, cancellable before the call starts;
/// O(1) system calls; allocates nothing.
export MakePrivateDir(io: Io, p: []u8): core.IoResult {
    var a := CallOf(core.IoOpMakePrivateDir, core.IoRoutePool, 0, PrivateDirJob)
    a.p = raw.Data(p)
    a.pn = p.Len()
    return Run(io, mut a)
}

PrivateDirJob(a: *core.IoCallArgs) {
    Set(a, sys.MakePrivateDir(In(a)))
}

/// HoldDir opens the directory p to keep it (std.sys's contract), or with made
/// makes it as MakePrivateDir does and keeps it from that step on: value its
/// runtime handle, closed with core.IoClose or Abandon. Pool, cancellable
/// before the call starts; a handle the call made is always wrapped or closed.
/// O(1) system calls; allocates one HandleRec on the runtime heap.
export HoldDir(io: Io, p: []u8, made: bool): core.IoResult {
    var a := CallOf(core.IoOpHoldDir, core.IoRoutePool, 0, HoldDirJob)
    a.p = raw.Data(p)
    a.pn = p.Len()
    a.w.a = if made { 1 } else { 0 }
    r := Run(io, mut a)
    // An Io that is not native (std.sim) answers with its own runtime handle.
    if r.err != core.SysErr.None || !core.IsNative(io) {
        return r
    }
    os := Trunc[uint](r.value)
    h := NewHandle(os, false)
    if h == 0 {
        _ = sys.Close(os)
        return core.IoResult(value: 0, err: core.SysErr.Other, os: 0)
    }
    return core.IoResult(value: Trunc[i64](h), err: core.SysErr.None, os: 0)
}

HoldDirJob(a: *core.IoCallArgs) {
    var made := false
    unsafe "a is the call's live record" {
        made = (*a).w.a == 1
    }
    Set(a, if made { sys.HoldPrivateDir(In(a)) } else { sys.HoldDir(In(a)) })
}

/// ReachOf tells who reaches what is at p: value is a core.IoReach*. Pool,
/// cancellable before the call starts; O(1) system calls for each directory
/// above p; allocates nothing.
export ReachOf(io: Io, p: []u8): core.IoResult {
    var a := CallOf(core.IoOpReach, core.IoRoutePool, 0, ReachJob)
    a.p = raw.Data(p)
    a.pn = p.Len()
    return Run(io, mut a)
}

/// OwnerOf tells who owns what is at p: value is a core.IoOwner*. Pool,
/// cancellable before the call starts; O(1) system calls; allocates nothing.
export OwnerOf(io: Io, p: []u8): core.IoResult {
    var a := CallOf(core.IoOpReach, core.IoRoutePool, 0, ReachJob)
    a.w.a = 1
    a.p = raw.Data(p)
    a.pn = p.Len()
    return Run(io, mut a)
}

/// ReachOfHandle is ReachOf for the directory that h has open: its own rights
/// are read from h, and those above from the path that h has now. h can be a
/// file for OwnerOfHandle.
export ReachOfHandle(io: Io, h: uint): core.IoResult {
    var a := CallOf(core.IoOpReach, core.IoRoutePool, h, ReachJob)
    return Run(io, mut a)
}

/// OwnerOfHandle is OwnerOf for the file or directory that h has open.
export OwnerOfHandle(io: Io, h: uint): core.IoResult {
    var a := CallOf(core.IoOpReach, core.IoRoutePool, h, ReachJob)
    a.w.a = 1
    return Run(io, mut a)
}

/// HandlePath is call.mk's RealPath for what h has open. Pool; O(1) system
/// calls; allocates nothing.
export HandlePath(io: Io, h: uint, out: mut []u8): core.IoResult {
    var a := CallOf(core.IoOpRealPath, core.IoRoutePool, h, HandlePathJob)
    a.out = raw.DataMut(out)
    a.outn = out.Len()
    return Run(io, mut a)
}

HandlePathJob(a: *core.IoCallArgs) {
    unsafe "a is the call's live record" {
        Set(a, sys.HandlePath((*a).os, Out(a)))
    }
}

/// EntryAt tells what the entry name inside the directory h (HoldDir) is itself,
/// who owns it, who reaches it and how many names it has, in w as
/// core.IoOpEntryAt says. All of it comes from one look at the entry. Pool, cancellable before the call starts;
/// O(1) system calls for each directory above it; allocates nothing.
export EntryAt(io: Io, h: uint, name: []u8, w: mut core.IoWords): core.IoResult {
    var a := CallOf(core.IoOpEntryAt, core.IoRoutePool, h, EntryJob)
    a.p = raw.Data(name)
    a.pn = name.Len()
    r := Run(io, mut a)
    w.a = a.w.a
    w.b = a.w.b
    w.c = a.w.c
    w.d = a.w.d
    return r
}

EntryJob(a: *core.IoCallArgs) {
    name := In(a)
    var os: uint = 0
    unsafe "a is the call's live record" {
        os = (*a).os
    }
    var b: [8192]u8 = [0; 8192]
    var r := sys.HandlePath(os, mut b)
    if r.err != core.SysErr.None {
        Set(a, r)
        return
    }
    var n := Trunc[int](r.value)
    if n + 1 + name.Len() > ReachPath {
        Set(a, sys.OsResult(value: 0, err: core.SysErr.InvalidPath, os: 0))
        return
    }
    sep := if Target.os == Os.Windows { b'\\' } else { b'/' }
    if n > 0 && b[n - 1] != sep {
        b[n] = sep
        n += 1
    }
    for x in name {
        b[n] = x
        n += 1
    }
    p := b[0..n]
    var w := core.IoWords(a: 0, b: 0, c: 0, d: 0)
    r = sys.EntryAt(os, name, p, mut w)
    if r.err == core.SysErr.None {
        w.b = OwnerIn(r.value).value
        r = ReachWalk(p, r.value)
        w.c = r.value
        unsafe "a is the call's live record" {
            (*a).w = w
        }
        r.value = 0
    }
    Set(a, r)
}

ReachJob(a: *core.IoCallArgs) {
    var owner := false
    var open := false
    var os: uint = 0
    unsafe "a is the call's live record" {
        owner = (*a).w.a == 1
        open = (*a).h != 0
        os = (*a).os
    }
    var b: [8192]u8 = [0; 8192]
    var r := if open { sys.HandlePath(os, mut b) } else { sys.RealPath(In(a), mut b) }
    if r.err == core.SysErr.None {
        n := Trunc[int](r.value)
        if n >= ReachPath {
            r.value = if owner { core.IoOwnerUnknown } else { core.IoReachUnknown }
        } else {
            p := b[0..n]
            r = if open { sys.OthersOf(os, p, false) } else { sys.OthersAt(p, false) }
            if r.err == core.SysErr.None {
                r = if owner { OwnerIn(r.value) } else { ReachWalk(p, r.value) }
            }
        }
    }
    Set(a, r)
}

// OwnerIn is the core.IoOwner* in OthersAt's bits.
OwnerIn(bits: i64): sys.OsResult {
    v := if (bits & core.IoOthersOwnerUnknown) != 0 {
        core.IoOwnerUnknown
    } else if (bits & core.IoOthersOwner) != 0 {
        core.IoOwnerAnother
    } else {
        core.IoOwnerOwn
    }
    return sys.OsResult(value: v, err: core.SysErr.None, os: 0)
}

// ReachWalk is ReachJob for the resolved path p, where OthersAt's bits are own.
// A directory above that cannot be told leaves an open path open. A closed one
// above closes everything below it but what another account owns, which that
// one can hold open, and what others can get to from elsewhere
// (core.IoOthersUnknown).
ReachWalk(p: []u8, own: i64): sys.OsResult {
    var r := sys.OsResult(value: 0, err: core.SysErr.None, os: 0)
    var reach := if own == 0 {
        core.IoReachPrivate
    } else if (own & core.IoOthersIn) != 0 {
        core.IoReachOthers
    } else {
        core.IoReachUnknown
    }
    var closes := (own & (core.IoOthersUnknown | core.IoOthersOwner)) == 0
    var n := ReachAbove(p)
    for n > 0 && reach != core.IoReachUnknown {
        r = sys.OthersAt(p[0..n], true)
        if r.err != core.SysErr.None {
            return r
        }
        if r.value == core.IoOthersOut {
            reach = if closes { core.IoReachPrivate } else { reach }
        } else if (r.value & core.IoOthersIn) != 0 {
            reach = if reach == core.IoReachOthers { reach } else { core.IoReachMovable }
        } else if (r.value & core.IoOthersUnknown) != 0 && reach != core.IoReachOthers {
            reach = core.IoReachUnknown
        }
        closes = closes && (r.value & core.IoOthersUnknown) == 0
        n = ReachAbove(p[0..n])
    }
    r.value = reach
    return r
}

// ReachAbove is the length of the path of the directory that holds p, 0 when
// p is a root ("/", "C:\").
ReachAbove(p: []u8): int {
    windows := Target.os == Os.Windows
    sep := if windows { b'\\' } else { b'/' }
    root := if windows { 3 } else { 1 }
    var n := p.Len()
    if n <= root {
        return 0
    }
    n -= 1
    for n > 0 && p[n] != sep {
        n -= 1
    }
    return if n < root { root } else { n }
}
