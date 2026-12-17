// Why: under M:N scheduling a heap block is often allocated on one carrier
// and freed on another; the heap must stay correct and reuse such blocks.
// What: RT-Heap-OneOwner and RT-HeapRemoteFree (run by std/rt-sched_harness_test.go),
// with the helpers HmSize, HmFill, HmCheck, HmChurn and HmFreeAll.
// How: tasks fill each block with a pattern of its owner and check it before
// the free, so a block handed to two owners at once shows as a bad pattern.

import std.raw
import std.rt

// HmSize is the size of block k of seed: 1 to 8,192 bytes over the classes.
HmSize(x: u64): int {
    return 1 + Trunc[int]((x % 8192) >> ((x >> 60) % 8))
}

// HmFill writes tag into every 8-byte word of p's first n bytes (at least
// one byte: the low byte of tag).
HmFill(p: *u8, n: int, tag: u64) {
    unsafe "p holds n bytes" {
        for i in 0..n {
            raw.Write(raw.Offset(p, i), Trunc[u8](tag >> Trunc[u64]((i & 7) * 8)))
        }
    }
}

HmCheck(p: *u8, n: int, tag: u64): bool {
    unsafe "p holds n bytes" {
        for i in 0..n {
            if raw.Read(raw.Offset(p, i)) != Trunc[u8](tag >> Trunc[u64]((i & 7) * 8)) {
                return false
            }
        }
    }
    return true
}

// HmChurn keeps up to 32 live blocks of random sizes for n steps, checking
// each block's pattern before it frees it.
HmChurn(io: Io, seed: u64, n: int, bad: &raw.Atomic[u32]) {
    var live: [32]*u8 = [raw.Null[u8](); 32]
    var size: [32]int = [0; 32]
    var tag: [32]u64 = [0; 32]
    var x := seed
    for k in 0..n {
        x = Mix(x)
        i := Trunc[int](x & 31)
        if !raw.IsNull(live[i]) {
            if !HmCheck(live[i], size[i], tag[i]) {
                _ = bad.Add(1)
            }
            rt.HeapFree(live[i], size[i], 8)
            live[i] = raw.Null[u8]()
        }
        if x & 64 != 0 {
            n2 := HmSize(Mix(x))
            p := rt.HeapAlloc(n2, 8)
            if raw.IsNull(p) {
                _ = bad.Add(1)
            } else {
                HmFill(p, n2, x)
                live[i] = p
                size[i] = n2
                tag[i] = x
            }
        }
        if k % 997 == 0 {
            YieldNow()
        }
    }
    for i in 0..32 {
        if !raw.IsNull(live[i]) {
            if !HmCheck(live[i], size[i], tag[i]) {
                _ = bad.Add(1)
            }
            rt.HeapFree(live[i], size[i], 8)
        }
    }
}

test "RT-Heap-OneOwner 8 tasks churn blocks of every class across carriers" (sys: &System) {
    bad := raw.Atomic[u32].New(0)
    scope s := sys.io.Scope() {
        for k in 0..8 {
            s.go HmChurn(sys.io, Trunc[u64](k) * 0x1234_5678 + 1, 40_000, &bad)
        }
    }
    Assert(bad.Load() == 0)
}

// HmFreeAll frees the blocks of addrs[from..to] after checking them; each
// address is a block of HmSize(tag) bytes with the pattern tag = index.
HmFreeAll(io: Io, addrs: uint, from: int, to: int, bad: &raw.Atomic[u32]) {
    YieldNow()
    unsafe "addrs is the block's array of addresses, alive until the scope ends" {
        a := raw.FromAddr[uint](addrs)
        for i in from..to {
            p := raw.FromAddr[u8](raw.Read(raw.Offset(a, i)))
            n := HmSize(Mix(Trunc[u64](i) + 1))
            if !HmCheck(p, n, Trunc[u64](i) + 1) {
                _ = bad.Add(1)
            }
            rt.HeapFree(p, n, 8)
        }
    }
}

test "RT-HeapRemoteFree blocks freed by tasks on other carriers are reused, and the heap stops growing" (sys: &System) {
    bad := raw.Atomic[u32].New(0)
    var addrs: [4096]uint = [0; 4096]
    var segs: [6]int = [0; 6]
    for round in 0..6 {
        for i in 0..4096 {
            n := HmSize(Mix(Trunc[u64](i) + 1))
            p := rt.HeapAlloc(n, 8)
            Assert(!raw.IsNull(p))
            HmFill(p, n, Trunc[u64](i) + 1)
            unsafe "only p's address is stored; nothing is dereferenced" {
                addrs[i] = raw.Addr(p)
            }
        }
        unsafe "the array outlives the scope" {
            base := raw.Addr(raw.Data(&addrs))
            scope s := sys.io.Scope() {
                for k in 0..8 {
                    s.go HmFreeAll(sys.io, base, k * 512, k * 512 + 512, &bad)
                }
            }
        }
        segs[round] = rt.HeapSegments()
    }
    Assert(bad.Load() == 0)
    // After the first rounds the segments are reused: the last three rounds
    // add none.
    Assert(segs[5] == segs[2])
}

const XThreadPairs: int = 4
const XThreadSlotsPerPair: int = 32
const XThreadItemsPerPair: int = 1024

// HmXProducer allocates mixed-size blocks and hands pointers lock-free to its
// consumer task while reusing freed slots across waves.
HmXProducer(
    io: Io,
    pair: int,
    addrs: uint,
    sizes: uint,
    tags: uint,
    states: uint,
    bad: &raw.Atomic[u32],
) {
    unsafe "backing arrays outlive the scope" {
        a := raw.FromAddr[uint](addrs)
        sz := raw.FromAddr[int](sizes)
        tg := raw.FromAddr[u64](tags)
        st := raw.FromAddr[raw.Atomic[u32]](states)
        base := pair * XThreadSlotsPerPair
        var x := Trunc[u64](pair) *% 0x9E37_79B9_7F4A_7C15 +% 17
        for i in 0..XThreadItemsPerPair {
            idx := base + (i % XThreadSlotsPerPair)
            sp := raw.Offset(st, idx)
            // Edge: acquire Load waits for consumer to finish Free on reused slot.
            for (*sp).LoadOrd(1) != 0 {
                YieldNow()
            }
            x = Mix(x)
            n := HmSize(x)
            p := rt.HeapAlloc(n, 8)
            if raw.IsNull(p) {
                // Edge: atomic error counter incremented on OOM.
                _ = bad.Add(1)
                // Edge: release Store 2 signals error entry to consumer.
                (*sp).StoreOrd(2, 2)
                continue
            }
            HmFill(p, n, x)
            raw.Write(raw.Offset(a, idx), raw.Addr(p))
            raw.Write(raw.Offset(sz, idx), n)
            raw.Write(raw.Offset(tg, idx), x)
            // Edge: release Store 1 publishes pointer, size, tag, and pattern before consumer frees.
            (*sp).StoreOrd(1, 2)
            if (i & 15) == 15 {
                YieldNow()
            }
        }
    }
}

// HmXConsumer claims blocks produced on another carrier, verifies their
// pattern, and frees them lock-free via HeapFree -> FreeRemote.
HmXConsumer(
    io: Io,
    pair: int,
    addrs: uint,
    sizes: uint,
    tags: uint,
    states: uint,
    bad: &raw.Atomic[u32],
) {
    unsafe "backing arrays outlive the scope" {
        a := raw.FromAddr[uint](addrs)
        sz := raw.FromAddr[int](sizes)
        tg := raw.FromAddr[u64](tags)
        st := raw.FromAddr[raw.Atomic[u32]](states)
        base := pair * XThreadSlotsPerPair
        for i in 0..XThreadItemsPerPair {
            idx := base + (i % XThreadSlotsPerPair)
            sp := raw.Offset(st, idx)
            // Edge: acquire Load observes published block address, size, tag, and pattern.
            var s := (*sp).LoadOrd(1)
            for s == 0 {
                YieldNow()
                // Edge: acquire Load re-checks slot after yielding.
                s = (*sp).LoadOrd(1)
            }
            if s == 1 {
                p := raw.FromAddr[u8](raw.Read(raw.Offset(a, idx)))
                n := raw.Read(raw.Offset(sz, idx))
                tag := raw.Read(raw.Offset(tg, idx))
                if !HmCheck(p, n, tag) {
                    // Edge: atomic error counter incremented on pattern mismatch.
                    _ = bad.Add(1)
                }
                rt.HeapFree(p, n, 8)
            }
            // Edge: release Store 0 lets producer reuse the slot.
            (*sp).StoreOrd(0, 2)
        }
    }
}

test "RT-Heap-XThreadStress concurrent cross-carrier allocators and remote freers keep memory valid and bounded" (sys: &System) {
    bad := raw.Atomic[u32].New(0)
    total := XThreadPairs * XThreadSlotsPerPair
    var addrs: [128]uint = [0; 128]
    var sizes: [128]int = [0; 128]
    var tags: [128]u64 = [0; 128]
    var states: [128]u32 = [0; 128]
    Assert(SizeOf[raw.Atomic[u32]]() == SizeOf[u32]())
    var segs_wave: [3]int = [0; 3]
    for wave in 0..3 {
        unsafe "stack buffers outlive the scope" {
            a_base := raw.Addr(raw.Data(&addrs))
            s_base := raw.Addr(raw.Data(&sizes))
            t_base := raw.Addr(raw.Data(&tags))
            st_base := raw.Addr(raw.Data(&states))
            scope s := sys.io.Scope() {
                for p in 0..XThreadPairs {
                    s.go HmXProducer(sys.io, p, a_base, s_base, t_base, st_base, &bad)
                    s.go HmXConsumer(sys.io, p, a_base, s_base, t_base, st_base, &bad)
                }
            }
        }
        segs_wave[wave] = rt.HeapSegments()
    }
    // Edge: relaxed Load after scope join observes all atomic bad increments.
    Assert(bad.Load() == 0)
    Assert(total == 128)
    Assert(segs_wave[2] <= segs_wave[0] + 1)
}
