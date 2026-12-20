// Why: invalid requests should leave no live mappings.
// What: the cache command validates and bounds a request trace.
// How: read the keys into a fixed array before reserving any pages.

import src.host
import std.vm

Cache(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 5 {
        fail Invalid
    }
    capacity := try Number(args[3])
    if capacity < 1 || capacity > u64(host.MaxSlots) {
        fail Invalid
    }
    kind := args[2]
    if kind != "sparse" && kind != "eager" && kind != "aligned" {
        fail Invalid
    }
    var keys: [MaxOps]u8 = [0; MaxOps]
    var count := 0
    for token in args[4].Words() {
        value := try Number(token)
        if value > 254 || count == MaxOps {
            fail Invalid
        }
        keys[count] = Cast[u8](value)
        count += 1
    }
    if count == 0 { fail Invalid }
    stats := host.Plan(sys.io, kind, Cast[int](capacity), keys[..count]) else e {
        match e {
            host.Mismatch { fail Disagree }
            vm.Misaligned { fail Invalid }
            vm.Unsupported { fail Unavailable }
            vm.Os { fail Unavailable }
            OutOfMemory { fail OutOfMemory }
            Canceled { fail Canceled }
            _ { fail Unavailable }
        }
    }
    try sys.Print(
        "hits {hits} misses {misses} evicted {evictions} live {live}\n",
        (hits: stats.hits, misses: stats.misses, evictions: stats.evictions, live: stats.live),
    )
}
