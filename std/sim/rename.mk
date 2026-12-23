// Why: a rename is how a program publishes a file, so a simulated disk must
// answer it as the real one does, and leave its names alone when it fails.
//
// What: DiskRename, behind the Io's rename entry and its form that replaces
// nothing, and DiskExchange.
//
// How: the checks come first, in the order of rename(2). A directory takes
// every path below it along, and all new paths are built before the first
// one changes.

import std.core

// Without replace, an entry at dst is Exists and stays.
DiskRename(w: mut World, src: str, dst: str, replace: bool): core.IoResult {
    var sb: [4096]u8 = [0; 4096]
    var db: [4096]u8 = [0; 4096]
    sl := CleanPath(src, mut sb)
    dl := CleanPath(dst, mut db)
    if sl < 0 || dl < 0 {
        return Fail(core.SysErr.InvalidPath)
    }
    sp := sb[0..sl]
    dp := db[0..dl]
    si := FindNode(&w, sp)
    if si < 0 {
        return Fail(core.SysErr.NotFound)
    }
    if IsRoot(dp) {
        return Fail(core.SysErr.Denied)
    }
    e := ParentErr(&w, dp)
    if e != core.SysErr.None {
        return Fail(e)
    }
    if !replace && FindNode(&w, dp) >= 0 {
        return Fail(core.SysErr.Exists)
    }
    if BytesEq(sp, dp) {
        return Ok(0)
    }
    skind := w.nodes.Get(si).kind
    di := FindNode(&w, dp)
    if di >= 0 {
        dkind := w.nodes.Get(di).kind
        if dkind == NDir && skind == NFile {
            return Fail(core.SysErr.IsDirectory)
        }
        if dkind == NFile && skind == NDir {
            return Fail(core.SysErr.NotDirectory)
        }
        if dkind == NDir && HasChild(&w, dp) {
            return FailOs(39)
        }
    }
    // A regular file has no subtree. Reserve before touching either
    // name, then reuse the path buffer for same-size or shorter names.
    if skind == NFile {
        path := mut w.nodes.Mut(si).path
        if !path.Reserve(dp.Len()) {
            return Fail(core.SysErr.NoSpace)
        }
        path.Truncate(0)
        _ = AppendBytes(path, dp)
        if di >= 0 {
            Unlink(w, di)
        }
        WatchEmit(w, core.IoWatchRename, dp)
        return Ok(0)
    }
    if dp.Len() > sp.Len() && BytesEq(dp[0..sp.Len()], sp) && dp[sp.Len()] == b'/' {
        return FailOs(22)
    }
    // Build every new path before changing anything, so out of memory
    // leaves the namespace as it was.
    var moved := Vec[int].Empty()
    var fresh := Vec[Vec[u8]].Empty()
    for i in 0..w.nodes.Len() {
        n := w.nodes.Get(i)
        if n.kind == 0 || !n.linked {
            continue
        }
        np := n.path.View()
        var tail := -1
        if i == si {
            tail = np.Len()
        } else if np.Len() > sp.Len() && BytesEq(np[0..sp.Len()], sp) && np[sp.Len()] == b'/' {
            tail = sp.Len()
        }
        if tail < 0 {
            continue
        }
        var q := Vec[u8].Empty()
        fits := dp.Len() + np.Len() - tail <= MaxPath
        ok := fits && AppendBytes(mut q, dp) && AppendBytes(mut q, np[tail..])
        if !ok || !moved.Push(i) || !fresh.Push(q) {
            q.Free()
            for k in 0..fresh.Len() {
                fresh.Mut(k).Free()
            }
            fresh.Free()
            moved.Free()
            return Fail(if fits { core.SysErr.NoSpace } else { core.SysErr.InvalidPath })
        }
    }
    if di >= 0 {
        Unlink(w, di)
    }
    for k in 0..moved.Len() {
        n := w.nodes.Mut(moved.Get(k))
        n.path.Free()
        n.path = fresh.Get(k)
    }
    fresh.Free()
    moved.Free()
    WatchEmit(w, core.IoWatchRename, dp)
    return Ok(0)
}

// DiskExchange lets two files change places. A directory, whose tree would
// have to move along, is Unsupported.
DiskExchange(w: mut World, a: str, b: str): core.IoResult {
    var ab: [4096]u8 = [0; 4096]
    var bb: [4096]u8 = [0; 4096]
    al := CleanPath(a, mut ab)
    bl := CleanPath(b, mut bb)
    if al < 0 || bl < 0 {
        return Fail(core.SysErr.InvalidPath)
    }
    ap := ab[0..al]
    bp := bb[0..bl]
    ai := FindNode(&w, ap)
    bi := FindNode(&w, bp)
    if ai < 0 || bi < 0 {
        return Fail(core.SysErr.NotFound)
    }
    if w.nodes.Get(ai).kind != NFile || w.nodes.Get(bi).kind != NFile {
        return Fail(core.SysErr.Unsupported)
    }
    if ai == bi {
        return Ok(0)
    }
    x := w.nodes.Get(ai).path
    w.nodes.Mut(ai).path = w.nodes.Get(bi).path
    w.nodes.Mut(bi).path = x
    WatchEmit(w, core.IoWatchRename, ap)
    WatchEmit(w, core.IoWatchRename, bp)
    return Ok(0)
}
