// Why: a direct-mapped translation cache can waste pages when several
// records compete for one slot. Replaying the request log measures that
// cost before choosing a capacity.
// What: a cache layout planner using real pages, with an independent tag
// array. A page holds a one-byte tag only. Nothing here is called as code.
// How: reserve one directory page and one page per slot. Reclaim a
// colliding page before accepting its new tag. Compare every lookup with
// the tag array, including the last read of each live page.

import std.runtime
import std.vm

export const MaxSlots = 256
export error Mismatch
export type Problem = Mismatch | vm.Error | Canceled
export struct Stats {
    export hits: int
    export misses: int
    export evictions: int
    export live: int
}

Allocate(kind: str, bytes: int): Problem!vm.CodeRegion {
    unsafe "the host owns the private pages exclusively and never converts their addresses to functions" {
        match kind {
            "eager" { return try vm.CodeRegion.New(bytes) }
            "sparse" { return try vm.CodeRegion.Reserve(bytes) }
            "aligned" { return try vm.CodeRegion.ReserveAligned(bytes, 1 << 17) }
            _ { fail vm.Misaligned }
        }
    }
}

Prepare(region: mut vm.CodeRegion, page: int): Problem!void {
    unsafe "page zero is committed before its header is written and no slice is live" {
        try region.Commit(0, page)
        var writer := try region.Edit()
        defer writer.Done()
        var data := writer.Bytes()
        data[0] = b'W'
        data[1] = b'L'
        writer.Flush(0, 2)
    }
}

CheckDirectory(region: mut vm.CodeRegion, page: int): Problem!void {
    unsafe "the directory is still committed and the last page claim has ended" {
        var writer := try region.EditRange(0, page)
        defer writer.Done()
        bytes := writer.Bytes()
        if bytes.Len() != page || bytes[0] != b'W' || bytes[1] != b'L' {
            fail Mismatch
        }
    }
}

CheckTag(slot: mut vm.CodeSlice, page: int, tag: u8): Problem!void {
    unsafe "the live tag identifies a committed page owned exclusively by this slice" {
        var reader := try slot.EditRange(0, page)
        defer reader.Done()
        data := reader.Bytes()
        if data.Len() != page || data[0] != tag {
            fail Mismatch
        }
    }
}

ReplaceTag(slot: mut vm.CodeSlice, page: int, tag: u8): Problem!void {
    unsafe "commit precedes access and the writer ends before the exclusive claim does" {
        try slot.Commit(0, page)
        var writer := try slot.Edit()
        defer writer.Done()
        var data := writer.Bytes()
        if data[0] != 0 {
            fail Mismatch
        }
        data[0] = tag
        writer.Flush(0, 1)
    }
}

Visit(region: &vm.CodeRegion, index: int, old: u8, tag: u8, stats: mut Stats): Problem!void {
    unsafe "one whole page belongs to this slot and no writer spans a change in commit state" {
        page := vm.PageSize()
        offset := page * (index + 1)
        var slot := try region.Split(offset, page)
        defer slot.Done()
        if slot.Entry(0) != region.Entry(offset) {
            fail Mismatch
        }
        if old != 0 {
            try CheckTag(mut slot, page, old)
            if old == tag {
                stats.hits += 1
                return
            }
            try slot.Decommit(0, page)
            stats.evictions += 1
        } else {
            stats.live += 1
        }
        stats.misses += 1
        try ReplaceTag(mut slot, page, tag)
    }
}

Audit(region: &vm.CodeRegion, tags: []u8): Problem!int {
    unsafe "each live tag owns a committed page and inspection ends before the next claim" {
        page := vm.PageSize()
        var live := 0
        for i in 0..tags.Len() {
            if tags[i] != 0 {
                var slot := try region.Split((i + 1) * page, page)
                defer slot.Done()
                try CheckTag(mut slot, page, tags[i])
                live += 1
            }
        }
        return live
    }
}

export Plan(io: Io, kind: str, slots: int, requests: []u8): Problem!Stats {
    unsafe "the region stays private, metadata is never executed and all writers and claims end before decommit" {
        if slots < 1 || slots > MaxSlots || requests.Len() > 4096 {
            fail vm.Misaligned
        }
        page := vm.PageSize()
        n := page * (slots + 1)
        var region := try Allocate(kind, n)
        defer region.Release()
        if region.Size() != n || (kind == "aligned" && region.Entry(0) % (1 << 17) != 0) {
            fail Mismatch
        }
        try Prepare(mut region, page)
        var tags: [MaxSlots]u8 = [0; MaxSlots]
        var stats := Zero[Stats]()
        var count := 0
        for value in requests {
            if value == 255 {
                fail vm.Misaligned
            }
            try runtime.YieldIfNeeded(io)
            tag := value + 1
            index := int(value) % slots
            try Visit(&region, index, tags[index], tag, mut stats)
            tags[index] = tag
            count += 1
        }
        if count == 0 {
            fail vm.Misaligned
        }
        try CheckDirectory(mut region, page)
        actual := try Audit(&region, tags[..slots])
        if actual != stats.live || stats.misses != stats.live + stats.evictions || count != stats.misses + stats.hits {
            fail Mismatch
        }
        try region.Decommit(0, n)
        return stats
    }
}
