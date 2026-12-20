# Interning repeated event IDs

`mapentry <keys> <passes> <rounds> <seed>` starts an empty map for each round. Use a 64-bit unsigned key and token. Visit the same `keys` IDs in the same order on every pass. The table grows without a capacity hint.

A round starts with the given seed plus its zero-based round number. Each pass restarts splitmix64 with that value. Successive outputs are distinct because both the state step and the finalizer permute the 64-bit words. At one-based visit `i` in the round, look up the key. On a miss, store the splitmix64 finalizer of `key XOR i`, without another state step. In both cases add `i * token` to the checksum. Add the map size at the end of the round. Print the sum for all rounds. All arithmetic wraps at 64 bits.

| Row | Distinct IDs | Passes | Misses | Hits per round |
|---|---:|---:|---:|---:|
| `mapentry-hot` | 8 | 512 | 8 | 4,088 |
| `mapentry-mixed` | 4,096 | 2 | 4,096 | 4,096 |
| `mapentry-distinct` | 524,288 | 1 | 524,288 | 0 |

The small working set measures reuse. The large one spends its time inserting and growing. The existing [hashmap](../hashmap) workload also removes keys. This row omits removal and measures lazy initialization.

| Column | Operation | Hash and allocation |
|---|---|---|
| Mk | `Map.Entry`, then `Value` or `Insert` | Fixed public hash, fresh sub-arena per round |
| Mk keyed | Same operations on `Map.NewKeyed` | SipHash-1-3, fresh random key per process, same arena lifetime |
| Rust | `HashMap.entry().or_insert_with()` | RandomState, SipHash-1-3 with random keys, heap |
| Go | Comma-ok lookup, assignment on a miss | Runtime hash with a per-map seed, garbage-collected heap |
| Zig | `AutoHashMap.getOrPut` | Fixed seed, wyhash-based integer hash, fresh page-backed arena per round |
| C# | `CollectionsMarshal.GetValueRefOrAddDefault` on a dictionary | Fixed integer hash, garbage-collected heap |

The fixed hashes give the same bucket choices across processes. The keyed columns randomize them. The inputs are generated locally. A choice of hash for external data needs a separate assessment. No column retains a reference across a later insertion.

Run `go run ./tools/bench verify mapentry-hot mapentry-mixed mapentry-distinct`. Each quick input uses two rounds at the same working set and hit rate as the longer run.
