// Why: keep the deterministic std.sim mock Redis server modular and well under
// the 1,200-line file cap by separating Hash, List, Set, Sorted Set, Stream,
// and Lua Scripting command handlers from the core mock server loop.
//
// What: ExecMockHashAndList and ExecMockCmdMore for tests_sim_mock.mk.
//
// How: pure safe Mk handlers mutating SimDb and encoding RESP2/RESP3 responses
// according to the connection's negotiated proto3 flag.

ExecMockHashAndList(
    alloc: &Alloc,
    a: &Arena,
    db: mut SimDb,
    cmd: str,
    args: []Value,
    proto3: bool,
    out: mut HeapList[u8],
): OutOfMemory!bool {
    if CmdIs(cmd, "HSET") && args.Len() >= 4 {
        key := args[1].AsStr() else { "" }
        var added: i64 = 0
        var i := 2
        for i + 1 < args.Len() {
            fld := args[i].AsStr() else { "" }
            val := args[i + 1].AsStr() else { "" }
            var found := -1
            for idx, e in db.hashes.Items() {
                if e.k.EqStr(key) && e.f.EqStr(fld) {
                    found = idx
                    break
                }
            }
            if found >= 0 {
                db.hashes.ItemsMut()[found].v = MockStr.From(val)
            } else {
                try db.hashes.Push(
                    alloc,
                    MockHash(k: MockStr.From(key), f: MockStr.From(fld), v: MockStr.From(val)),
                )
                added += 1
            }
            i += 2
        }
        try WriteInt(alloc, out, added)
        return true
    }
    if CmdIs(cmd, "HGET") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        fld := args[2].AsStr() else { "" }
        for e in db.hashes.Items() {
            if e.k.EqStr(key) && e.f.EqStr(fld) {
                try AppendBulkStr(alloc, out, e.v.Str())
                return true
            }
        }
        try WriteNull(alloc, out, proto3)
        return true
    }
    if CmdIs(cmd, "HGETALL") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var cnt := 0
        for e in db.hashes.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        if proto3 {
            try WriteFrameHdr(alloc, out, b'%', cnt)
        } else {
            try WriteFrameHdr(alloc, out, b'*', cnt * 2)
        }
        for e in db.hashes.Items() {
            if e.k.EqStr(key) {
                try AppendBulkStr(alloc, out, e.f.Str())
                try AppendBulkStr(alloc, out, e.v.Str())
            }
        }
        return true
    }
    if CmdIs(cmd, "HMGET") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        try WriteFrameHdr(alloc, out, b'*', args.Len() - 2)
        for i in 2..args.Len() {
            fld := args[i].AsStr() else { "" }
            var found := false
            for e in db.hashes.Items() {
                if e.k.EqStr(key) && e.f.EqStr(fld) {
                    try AppendBulkStr(alloc, out, e.v.Str())
                    found = true
                    break
                }
            }
            if !found {
                try WriteNull(alloc, out, proto3)
            }
        }
        return true
    }
    if CmdIs(cmd, "HEXISTS") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        fld := args[2].AsStr() else { "" }
        var has := false
        for e in db.hashes.Items() {
            if e.k.EqStr(key) && e.f.EqStr(fld) {
                has = true
                break
            }
        }
        try WriteInt(alloc, out, if has { 1 } else { 0 })
        return true
    }
    if CmdIs(cmd, "HINCRBY") && args.Len() >= 4 {
        key := args[1].AsStr() else { "" }
        fld := args[2].AsStr() else { "" }
        delta := args[3].AsInt() else { 0 }
        var found := -1
        for idx, e in db.hashes.Items() {
            if e.k.EqStr(key) && e.f.EqStr(fld) {
                found = idx
                break
            }
        }
        cur := if found >= 0 { db.hashes.Items()[found].v.Str().ParseInt() else { 0 } } else { 0 }
        next := cur + delta
        s := try a.Fmt("{next}")
        if found >= 0 {
            db.hashes.ItemsMut()[found].v = MockStr.From(s)
        } else {
            try db.hashes.Push(
                alloc,
                MockHash(k: MockStr.From(key), f: MockStr.From(fld), v: MockStr.From(s)),
            )
        }
        try WriteInt(alloc, out, next)
        return true
    }
    if CmdIs(cmd, "HLEN") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var cnt: i64 = 0
        for e in db.hashes.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try WriteInt(alloc, out, cnt)
        return true
    }
    if CmdIs(cmd, "HDEL") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        var removed: i64 = 0
        for i in 2..args.Len() {
            fld := args[i].AsStr() else { "" }
            var idx := 0
            for idx < db.hashes.Len() {
                if db.hashes.Items()[idx].k.EqStr(key) && db.hashes.Items()[idx].f.EqStr(fld) {
                    _ = db.hashes.SwapRemove(idx)
                    removed += 1
                } else {
                    idx += 1
                }
            }
        }
        try WriteInt(alloc, out, removed)
        return true
    }
    if CmdIs(cmd, "HSCAN") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        var cnt := 0
        for e in db.hashes.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try {
            WriteFrameHdr(alloc, out, b'*', 2)
            AppendBulkStr(alloc, out, "0")
            WriteFrameHdr(alloc, out, b'*', cnt * 2)
        }
        for e in db.hashes.Items() {
            if e.k.EqStr(key) {
                try AppendBulkStr(alloc, out, e.f.Str())
                try AppendBulkStr(alloc, out, e.v.Str())
            }
        }
        return true
    }
    if (CmdIs(cmd, "LPUSH") || CmdIs(cmd, "RPUSH")) && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        is_left := CmdIs(cmd, "LPUSH")
        for i in 2..args.Len() {
            v := args[i].AsStr() else { "" }
            item := MockList(k: MockStr.From(key), v: MockStr.From(v))
            if is_left {
                try db.lists.Insert(alloc, 0, item)
            } else {
                try db.lists.Push(alloc, item)
            }
        }
        var cnt: i64 = 0
        for e in db.lists.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try WriteInt(alloc, out, cnt)
        return true
    }
    if (CmdIs(cmd, "LPOP") || CmdIs(cmd, "RPOP")) && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        is_left := CmdIs(cmd, "LPOP")
        var found := -1
        for i, e in db.lists.Items() {
            if e.k.EqStr(key) {
                found = i
                if is_left { break }
            }
        }
        if found < 0 {
            try WriteNull(alloc, out, proto3)
            return true
        }
        popped := db.lists.Remove(found)
        try AppendBulkStr(alloc, out, popped.v.Str())
        return true
    }
    if CmdIs(cmd, "LRANGE") && args.Len() >= 4 {
        key := args[1].AsStr() else { "" }
        var cnt := 0
        for e in db.lists.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try WriteFrameHdr(alloc, out, b'*', cnt)
        for e in db.lists.Items() {
            if e.k.EqStr(key) {
                try AppendBulkStr(alloc, out, e.v.Str())
            }
        }
        return true
    }
    if CmdIs(cmd, "LLEN") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var cnt: i64 = 0
        for e in db.lists.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try WriteInt(alloc, out, cnt)
        return true
    }
    if (CmdIs(cmd, "BLPOP") || CmdIs(cmd, "BRPOP")) && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        is_left := CmdIs(cmd, "BLPOP")
        var found := -1
        for i, e in db.lists.Items() {
            if e.k.EqStr(key) {
                found = i
                if is_left { break }
            }
        }
        if found < 0 {
            try WriteNull(alloc, out, proto3)
            return true
        }
        popped := db.lists.Remove(found)
        try {
            WriteFrameHdr(alloc, out, b'*', 2)
            AppendBulkStr(alloc, out, key)
            AppendBulkStr(alloc, out, popped.v.Str())
        }
        return true
    }
    return false
}

ExecMockCmdMore(
    alloc: &Alloc,
    a: &Arena,
    db: mut SimDb,
    cmd: str,
    args: []Value,
    proto3: bool,
    out: mut HeapList[u8],
): OutOfMemory!bool {
    if CmdIs(cmd, "SADD") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        var added: i64 = 0
        for i in 2..args.Len() {
            m := args[i].AsStr() else { "" }
            var exists := false
            for e in db.sets.Items() {
                if e.k.EqStr(key) && e.m.EqStr(m) {
                    exists = true
                    break
                }
            }
            if !exists {
                try db.sets.Push(alloc, MockSet(k: MockStr.From(key), m: MockStr.From(m)))
                added += 1
            }
        }
        try WriteInt(alloc, out, added)
        return true
    }
    if CmdIs(cmd, "SREM") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        var removed: i64 = 0
        for i in 2..args.Len() {
            m := args[i].AsStr() else { "" }
            var idx := 0
            for idx < db.sets.Len() {
                if db.sets.Items()[idx].k.EqStr(key) && db.sets.Items()[idx].m.EqStr(m) {
                    _ = db.sets.SwapRemove(idx)
                    removed += 1
                } else {
                    idx += 1
                }
            }
        }
        try WriteInt(alloc, out, removed)
        return true
    }
    if CmdIs(cmd, "SMEMBERS") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var cnt := 0
        for e in db.sets.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try WriteFrameHdr(alloc, out, if proto3 { b'~' } else { b'*' }, cnt)
        for e in db.sets.Items() {
            if e.k.EqStr(key) {
                try AppendBulkStr(alloc, out, e.m.Str())
            }
        }
        return true
    }
    if CmdIs(cmd, "SISMEMBER") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        m := args[2].AsStr() else { "" }
        var has := false
        for e in db.sets.Items() {
            if e.k.EqStr(key) && e.m.EqStr(m) {
                has = true
                break
            }
        }
        try WriteBool(alloc, out, has, proto3)
        return true
    }
    if CmdIs(cmd, "SCARD") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var cnt: i64 = 0
        for e in db.sets.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try WriteInt(alloc, out, cnt)
        return true
    }
    if CmdIs(cmd, "SSCAN") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        var cnt := 0
        for e in db.sets.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try {
            WriteFrameHdr(alloc, out, b'*', 2)
            AppendBulkStr(alloc, out, "0")
            WriteFrameHdr(alloc, out, b'*', cnt)
        }
        for e in db.sets.Items() {
            if e.k.EqStr(key) {
                try AppendBulkStr(alloc, out, e.m.Str())
            }
        }
        return true
    }
    if CmdIs(cmd, "ZADD") && args.Len() >= 4 {
        key := args[1].AsStr() else { "" }
        var i := 2
        for i < args.Len() {
            tok := args[i].AsStr() else { "" }
            if CmdIs(
                tok,
                "NX",
            ) || CmdIs(tok, "XX") || CmdIs(tok, "GT") || CmdIs(tok, "LT") || CmdIs(tok, "CH") {
                i += 1
            } else {
                break
            }
        }
        var added: i64 = 0
        for i + 1 < args.Len() {
            score := args[i].AsF64() else { 0.0 }
            m := args[i + 1].AsStr() else { "" }
            var found := -1
            for idx, e in db.zsets.Items() {
                if e.k.EqStr(key) && e.m.EqStr(m) {
                    found = idx
                    break
                }
            }
            if found >= 0 {
                db.zsets.ItemsMut()[found].score = score
            } else {
                try db.zsets.Push(alloc, MockZSet(k: MockStr.From(key), m: MockStr.From(m), score))
                added += 1
            }
            i += 2
        }
        try WriteInt(alloc, out, added)
        return true
    }
    if CmdIs(cmd, "ZREM") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        var removed: i64 = 0
        for i in 2..args.Len() {
            m := args[i].AsStr() else { "" }
            var idx := 0
            for idx < db.zsets.Len() {
                if db.zsets.Items()[idx].k.EqStr(key) && db.zsets.Items()[idx].m.EqStr(m) {
                    _ = db.zsets.SwapRemove(idx)
                    removed += 1
                } else {
                    idx += 1
                }
            }
        }
        try WriteInt(alloc, out, removed)
        return true
    }
    if CmdIs(cmd, "ZRANGE") && args.Len() >= 4 {
        key := args[1].AsStr() else { "" }
        with_scores := args.Len() >= 5 && CmdIs(args[4].AsStr() else { "" }, "WITHSCORES")
        var cnt := 0
        for e in db.zsets.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        if with_scores && proto3 {
            try WriteFrameHdr(alloc, out, b'*', cnt)
            for e in db.zsets.Items() {
                if e.k.EqStr(key) {
                    try {
                        WriteFrameHdr(alloc, out, b'*', 2)
                        AppendBulkStr(alloc, out, e.m.Str())
                        WriteDouble(alloc, out, e.score, true)
                    }
                }
            }
        } else if with_scores {
            try WriteFrameHdr(alloc, out, b'*', cnt * 2)
            for e in db.zsets.Items() {
                if e.k.EqStr(key) {
                    try AppendBulkStr(alloc, out, e.m.Str())
                    try AppendBulkF64(alloc, out, e.score)
                }
            }
        } else {
            try WriteFrameHdr(alloc, out, b'*', cnt)
            for e in db.zsets.Items() {
                if e.k.EqStr(key) {
                    try AppendBulkStr(alloc, out, e.m.Str())
                }
            }
        }
        return true
    }
    if CmdIs(cmd, "ZSCORE") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        m := args[2].AsStr() else { "" }
        for e in db.zsets.Items() {
            if e.k.EqStr(key) && e.m.EqStr(m) {
                try WriteDouble(alloc, out, e.score, proto3)
                return true
            }
        }
        try WriteNull(alloc, out, proto3)
        return true
    }
    if CmdIs(cmd, "ZRANK") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        m := args[2].AsStr() else { "" }
        var rank: i64 = 0
        for e in db.zsets.Items() {
            if e.k.EqStr(key) {
                if e.m.EqStr(m) {
                    try WriteInt(alloc, out, rank)
                    return true
                }
                rank += 1
            }
        }
        try WriteNull(alloc, out, proto3)
        return true
    }
    if CmdIs(cmd, "ZCARD") && args.Len() >= 2 {
        key := args[1].AsStr() else { "" }
        var cnt: i64 = 0
        for e in db.zsets.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try WriteInt(alloc, out, cnt)
        return true
    }
    if CmdIs(cmd, "ZINCRBY") && args.Len() >= 4 {
        key := args[1].AsStr() else { "" }
        delta := args[2].AsF64() else { 0.0 }
        m := args[3].AsStr() else { "" }
        var next := delta
        for i in 0..db.zsets.Len() {
            if db.zsets.Items()[i].k.EqStr(key) && db.zsets.Items()[i].m.EqStr(m) {
                db.zsets.ItemsMut()[i].score += delta
                next = db.zsets.Items()[i].score
                break
            }
        }
        try WriteDouble(alloc, out, next, proto3)
        return true
    }
    if CmdIs(cmd, "ZSCAN") && args.Len() >= 3 {
        key := args[1].AsStr() else { "" }
        var cnt := 0
        for e in db.zsets.Items() {
            if e.k.EqStr(key) {
                cnt += 1
            }
        }
        try {
            WriteFrameHdr(alloc, out, b'*', 2)
            AppendBulkStr(alloc, out, "0")
            WriteFrameHdr(alloc, out, b'*', cnt * 2)
        }
        for e in db.zsets.Items() {
            if e.k.EqStr(key) {
                try AppendBulkStr(alloc, out, e.m.Str())
                try AppendBulkF64(alloc, out, e.score)
            }
        }
        return true
    }
    if CmdIs(cmd, "XADD") && args.Len() >= 5 {
        stream := args[1].AsStr() else { "" }
        db.stream_seq += 1
        seq := db.stream_seq
        id := try a.Fmt("1700000000000-{seq}")
        var i := 2
        for i < args.Len() {
            tok := args[i].AsStr() else { "" }
            if CmdIs(tok, "NOMKSTREAM") {
                i += 1
            } else if CmdIs(tok, "MAXLEN") {
                i += 2
                if i < args.Len() && (args[i - 1].AsStr() else { "" }) == "~" {
                    i += 1
                }
            } else {
                break
            }
        }
        fld := if i + 1 < args.Len() { args[i + 1].AsStr() else { "" } } else { "" }
        val := if i + 2 < args.Len() { args[i + 2].AsStr() else { "" } } else { "" }
        try db.streams.Push(
            alloc,
            MockStream(
                s: MockStr.From(stream),
                id: MockStr.From(id),
                f: MockStr.From(fld),
                v: MockStr.From(val),
            ),
        )
        try AppendBulkStr(alloc, out, id)
        return true
    }
    if CmdIs(cmd, "XLEN") && args.Len() >= 2 {
        stream := args[1].AsStr() else { "" }
        var cnt: i64 = 0
        for e in db.streams.Items() {
            if e.s.EqStr(stream) {
                cnt += 1
            }
        }
        try WriteInt(alloc, out, cnt)
        return true
    }
    if CmdIs(cmd, "XRANGE") && args.Len() >= 4 {
        stream := args[1].AsStr() else { "" }
        var cnt := 0
        for e in db.streams.Items() {
            if e.s.EqStr(stream) {
                cnt += 1
            }
        }
        try WriteFrameHdr(alloc, out, b'*', cnt)
        for e in db.streams.Items() {
            if e.s.EqStr(stream) {
                try {
                    WriteFrameHdr(alloc, out, b'*', 2)
                    AppendBulkStr(alloc, out, e.id.Str())
                    WriteFrameHdr(alloc, out, b'*', 2)
                    AppendBulkStr(alloc, out, e.f.Str())
                    AppendBulkStr(alloc, out, e.v.Str())
                }
            }
        }
        return true
    }
    if CmdIs(cmd, "XGROUP") && args.Len() >= 5 {
        stream := args[2].AsStr() else { "" }
        grp := args[3].AsStr() else { "" }
        for e in db.groups.Items() {
            if e.s.EqStr(stream) && e.g.EqStr(grp) {
                try WriteErr(alloc, out, "BUSYGROUP Consumer Group name already exists")
                return true
            }
        }
        try db.groups.Push(alloc, MockGroup(s: MockStr.From(stream), g: MockStr.From(grp)))
        try WriteSimple(alloc, out, "OK")
        return true
    }
    if CmdIs(cmd, "XREAD") || CmdIs(cmd, "XREADGROUP") {
        var stream := ""
        for i in 1..args.Len() {
            if CmdIs(args[i].AsStr() else { "" }, "STREAMS") && i + 1 < args.Len() {
                stream = args[i + 1].AsStr() else { "" }
                break
            }
        }
        var cnt := 0
        for e in db.streams.Items() {
            if e.s.EqStr(stream) {
                cnt += 1
            }
        }
        if cnt == 0 {
            try WriteNull(alloc, out, proto3)
            return true
        }
        if proto3 {
            try WriteFrameHdr(alloc, out, b'%', 1)
            try AppendBulkStr(alloc, out, stream)
        } else {
            try {
                WriteFrameHdr(alloc, out, b'*', 1)
                WriteFrameHdr(alloc, out, b'*', 2)
                AppendBulkStr(alloc, out, stream)
            }
        }
        try WriteFrameHdr(alloc, out, b'*', cnt)
        for e in db.streams.Items() {
            if e.s.EqStr(stream) {
                try {
                    WriteFrameHdr(alloc, out, b'*', 2)
                    AppendBulkStr(alloc, out, e.id.Str())
                    WriteFrameHdr(alloc, out, b'*', 2)
                    AppendBulkStr(alloc, out, e.f.Str())
                    AppendBulkStr(alloc, out, e.v.Str())
                }
            }
        }
        return true
    }
    if CmdIs(cmd, "XACK") && args.Len() >= 4 {
        try WriteInt(alloc, out, i64(args.Len() - 3))
        return true
    }
    if CmdIs(cmd, "SCRIPT") && args.Len() >= 3 {
        script := args[2].AsStr() else { "" }
        sha := try ScriptSha1(a, script)
        try db.scripts.Push(alloc, MockScript(sha: MockStr.From(sha), body: MockStr.From(script)))
        try AppendBulkStr(alloc, out, sha)
        return true
    }
    if CmdIs(cmd, "EVALSHA") && args.Len() >= 3 {
        sha := args[1].AsStr() else { "" }
        var found := false
        for e in db.scripts.Items() {
            if e.sha.EqStr(sha) {
                found = true
                break
            }
        }
        if !found {
            try WriteErr(alloc, out, "NOSCRIPT No matching script. Please use EVAL.")
            return true
        }
        if args.Len() >= 4 {
            try AppendBulkStr(alloc, out, args[args.Len() - 1].AsStr() else { "ok" })
        } else {
            try WriteInt(alloc, out, 42)
        }
        return true
    }
    if CmdIs(cmd, "EVAL") && args.Len() >= 3 {
        if args.Len() >= 4 {
            try AppendBulkStr(alloc, out, args[args.Len() - 1].AsStr() else { "ok" })
        } else {
            try WriteInt(alloc, out, 99)
        }
        return true
    }
    return false
}
