# Coverage of reference section 18

Generated on 2026-12-20 with mk 0.14.1 commit e3ca8685a92a for x86_64-windows and x86_64-linux. [Reproduce this report](README.md#library-coverage).

The table below compares application references with entries in release builds compiled with `--pgo-gen`. Test and generated sites appear separately. Only passing cases with a positive entry count supply execution evidence. A reference without an instrumented body is labeled separately and says nothing about execution. See [the exemptions](EXEMPT.md) for exceptions and alternate checks.

Of 2318 declarations, 1345 meet the criteria, 115 have exemptions and 858 have gaps.

- Static references: mk query uses --json.

## Application cases

Each selected case has one outcome per target, even when it runs several seeds. The last two columns count passing cases with a readable profile and distinct standard library function declarations with a positive entry count in those cases. A program can pass without writing a profile, for example when the case expects an early process exit.

| Target | Selected | Passed | Failed | Skipped | Other | Passed with profile | Functions observed |
|---|---:|---:|---:|---:|---:|---:|---:|
| x86_64-windows | 1452 | 1442 | 0 | 10 | 0 | 1430 | 1153 |
| x86_64-linux | 1452 | 1417 | 0 | 35 | 0 | 1405 | 1075 |

## Kits used by applications

Each row counts distinct items by source of the reference. An item can occur in several columns. The target columns count directly referenced items whose profile symbol was entered by a passing case. Generic instances share their declaration key. Types can be referenced without an executable symbol. The table includes only Kits reached by the source queries.

| Kit | Applications | Direct | Tests | Generated | x86_64-windows | x86_64-linux |
|---|---|---:|---:|---:|---:|---:|
| archive | pack | 16 | 0 | 0 | 7 | 7 |
| config | cron, ledger, procman | 17 | 0 | 8 | 7 | 7 |
| geometry | scene, tracer | 52 | 11 | 0 | 45 | 34 |
| httpkit | edgecache, fetch, notes, relay | 33 | 0 | 0 | 19 | 19 |
| intl | ledger | 11 | 0 | 0 | 7 | 7 |
| sandbox | procman | 3 | 0 | 0 | 1 | 1 |
| sql | ledger | 11 | 1 | 14 | 3 | 3 |
| sqlite | ledger | 7 | 2 | 0 | 1 | 1 |
| telemetry | relay | 24 | 6 | 0 | 0 | 0 |

## Reading the declarations

The reference tables show up to three examples per cell. The JSON includes all resolved sites, applications and passing cases for each declaration. Application tests and generated code have separate labels. A missing counter leaves execution unknown. Hardware-specific declarations follow the targets of their restricted cases.

## prelude

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `struct System {` | procman, textkit | bigcalc, chat, cron and 41 more | - | covered (referenced) |
| `System.Stdout(&self): Writer` | textkit | bigcalc, chat, cron and 15 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2147 more | covered (executed) |
| `System.Stderr(&self): Writer` | procman, textkit | kvd, ledgercheck, lox and 7 more | bigcalc/cert_der_deep (windows), bigcalc/cert_show_garbage (windows), bigcalc/cert_show_missing (windows) and 1949 more | covered (executed) |
| `System.Print[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void` | recovery, relay, textkit | bigcalc, chat, cron and 22 more | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 699 more | covered (executed) |
| `System.PrintErr[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void` | procman, recovery, relay and 1 more | bigcalc, chat, cron and 19 more | bigcalc/cert_der_deep (windows), bigcalc/cert_show_garbage (windows), bigcalc/cert_show_missing (windows) and 1126 more | covered (executed) |
| `System.Stdin(&self): Reader` | textkit | bigcalc, cron, fm and 7 more | bigcalc/decode_bad_base64 (windows), bigcalc/decode_base64url (windows), bigcalc/enc_open_128 (windows) and 638 more | covered (executed) |
| `System.Env(&self, name: str): ?str from self` | procman | cron, ledger, libprobe and 1 more | cron/bench (windows), cron/check-badzones (windows), cron/check-errors (windows) and 261 more | covered (executed) |
| `System.EnvEntries(&self, a: &Arena): OutOfMemory![](key: str, value: str) from a, self` | - | - | - | gap: no dogfood references it |
| `nosuspend noalloc noblock nopanic nocallback nocollect str.Len(self): int` | textkit | bigcalc, chat, cron and 39 more | - | covered by reference (no instrumented body found) |
| `str.Byte(self, i: int): u8` | textkit | bigcalc, chat, cron and 28 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2410 more | covered (executed) |
| `nosuspend noalloc noblock nopanic nocallback nocollect str.AsBytes(self): []u8` | textkit | bigcalc, chat, cron and 29 more | - | covered by reference (no instrumented body found) |
| `str.Find(self, sub: str): ?int` | textkit | bigcalc, chat, cron and 31 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2059 more | covered (executed) |
| `str.Has(self, sub: str): bool` | textkit | chat, cron, fetch and 6 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 379 more | covered (executed) |
| `str.StartsWith(self, prefix: str): bool` | textkit | bigcalc, chat, cron and 22 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 1724 more | covered (executed) |
| `str.EndsWith(self, suffix: str): bool` | textkit | chat, edgecache, fm and 6 more | bigcalc/cert_der_pem (windows), bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows) and 461 more | covered (executed) |
| `str.Trim(self): str` | textkit | bigcalc, chat, cron and 14 more | bigcalc/cert_der_deep (windows), bigcalc/cert_der_pem (windows), bigcalc/cert_show_chain (windows) and 746 more | covered (executed) |
| `str.Split(self, sep: str): Split from self, sep` | textkit | cron, edgecache, fetch and 9 more | cron/bench (windows), cron/check-badzones (windows), cron/check-errors (windows) and 469 more | covered (executed) |
| `str.SplitOnce(self, sep: str): ?(before: str, after: str) from self` | - | edgecache, fetch, recovery and 1 more | edgecache/cleartext (windows), edgecache/evict (windows), edgecache/hot (windows) and 178 more | covered (executed) |
| `str.Lines(self): Lines` | textkit | chat, cron, edgecache and 13 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 621 more | covered (executed) |
| `str.Words(self): Words` | textkit | kernel, libprobe, lox and 6 more | libprobe/check-duplicate (windows), libprobe/check-missing (windows), libprobe/check-no-search (windows) and 168 more | covered (executed) |
| `str.Scalars(self): Scalars` | lox, textkit | fm, libprobe, lox and 2 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 310 more | covered (executed) |
| `str.ParseInt(self): ParseError!i64` | lox, textkit | bigcalc, chat, cron and 33 more | bigcalc/calc_bits (windows), bigcalc/enc_open_128 (windows), bigcalc/enc_open_prk (windows) and 1262 more | covered (executed) |
| `str.ParseFloat(self): ParseError!f64` | lox, textkit | imgproc, lox, scene and 2 more | imgproc/bench (windows), imgproc/extra-color-auto (windows), imgproc/extra-color-scalar (windows) and 193 more | covered (executed) |
| `str.ParseFloatPrefix(self): (value: f64, used: int)` | - | - | - | gap: no dogfood references it |
| `str.From(bytes: []u8): Utf8Error!str` | textkit | bigcalc, chat, edgecache and 19 more | bigcalc/bench (windows), bigcalc/calc_bits (windows), bigcalc/cert_der_deep (windows) and 1092 more | covered (executed) |
| `str.FromC(p: *u8): str` | notes | notes | notes/backup (windows), notes/backup-locked (windows), notes/bench (windows) and 39 more | covered (executed) |
| `str.ToLower(self, a: &Arena): OutOfMemory!str from a` | textkit | fetch, mgrep, relay and 1 more | fetch/cookies (windows), fetch/cookies (linux), mgrep/fold (windows) and 51 more | covered (executed) |
| `str.ToUpper(self, a: &Arena): OutOfMemory!str from a` | textkit | cron, textkit | cron/run-jobs (windows), cron/run-jobs-16 (windows), cron/run-jobs (linux) and 3 more | covered (executed) |
| `str.Replace(self, a: &Arena, old: str, new: str): OutOfMemory!str from a` | - | - | - | exempt (EXEMPT.md line 20) |
| `f64.Bits(self): u64` | lox, tracer | bigcalc, lox, tracer | bigcalc/calc_bits (windows), bigcalc/calc_bits (linux), imgproc/ascii-ppm-blur (windows) and 219 more | covered (executed) |
| `f64.FromBits(b: u64): f64` | lox, tracer | lox, tracer | bigcalc/calc_bits (windows), bigcalc/calc_bits (linux), imgproc/ascii-ppm-blur (windows) and 197 more | covered (executed) |
| `f32.Bits(self): u32` | imgproc | imgproc, scene, tracer and 1 more | imgproc/ascii-ppm-blur (windows), imgproc/bench (windows), imgproc/carriers-1 (windows) and 97 more | covered (executed) |
| `f32.FromBits(b: u32): f32` | imgproc, tracer | imgproc, tracer, test: scene | imgproc/extra-color-scalar (windows), imgproc/extra-gray-scalar (windows), imgproc/extra-color-scalar (linux) and 29 more | covered (executed) |
| `Split.Next(mut self): ?str from self.text` | textkit | cron, edgecache, fetch and 9 more | cron/bench (windows), cron/check-badzones (windows), cron/check-errors (windows) and 469 more | covered (executed) |
| `Lines.Next(mut self): ?str from self.text` | textkit | chat, cron, edgecache and 13 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 621 more | covered (executed) |
| `Words.Next(mut self): ?str from self.text` | textkit | kernel, libprobe, lox and 6 more | libprobe/check-duplicate (windows), libprobe/check-missing (windows), libprobe/check-no-search (windows) and 168 more | covered (executed) |
| `Scalars.Next(mut self): ?char` | lox, textkit | fm, libprobe, lox and 2 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 310 more | covered (executed) |
| `nosuspend noalloc noblock nopanic nocallback nocollect Slice[T].Len(&self): int` | orderbook | bigcalc, chat, cron and 49 more | - | covered by reference (no instrumented body found) |
| `Slice[T].Get(&self, i: int): ?&T` | orderbook | cron, orderbook, raft | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 97 more | covered (executed) |
| `Slice[T].GetMut(mut self, i: int): ?mut T` | orderbook | cron, orderbook, raft | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 97 more | covered (executed) |
| `Slice[T].Partition(mut self, const keep: fn(&T): bool): int` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 37 more | covered (executed) |
| `Slice[T].SelectNth(mut self, i: int, const less: fn(&T, &T): bool): bool` | orderbook | orderbook | orderbook/csv-files (windows), orderbook/synth-small (windows), orderbook/csv-files (linux) and 1 more | covered (executed) |
| `Slice[T].TopK(mut self, k: int, const less: fn(&T, &T): bool): int` | orderbook | orderbook | orderbook/band-full (windows), orderbook/basic (windows), orderbook/compact (windows) and 11 more | covered (executed) |
| `Slice[T].Sort(mut self, const less: fn(&T, &T): bool)` | lox, orderbook | bigcalc, fm, kvd and 7 more | bigcalc/run_script (windows), bigcalc/run_script (linux), fetch/bench (windows) and 250 more | covered (executed) |
| `Slice[T].SortStable(mut self, a: &Alloc, const less: fn(&T, &T): bool): OutOfMemory!void` | orderbook, textkit | textkit, test: orderbook | textkit/sort-fold (windows), textkit/sort-memory-ok (windows), textkit/sort-numeric (windows) and 11 more | covered (executed) |
| `Slice[T].SortStableInPlace(mut self, const less: fn(&T, &T): bool)` | lox, textkit | lox, textkit | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 37 more | covered (executed) |
| `Slice[T].Search[K](&self, key: &K, const less: fn(&T, &K): bool): int` | lox, orderbook | lox, orderbook | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 81 more | covered (executed) |
| `Slice[T].Swap(mut self, i: int, j: int)` | - | bigcalc | bigcalc/calc_bits (windows), bigcalc/calc_bits (linux) | covered (executed) |
| `Slice[T].Reverse(mut self)` | orderbook | orderbook | orderbook/band-full (windows), orderbook/basic (windows), orderbook/compact (windows) and 9 more | covered (executed) |
| `Slice[T].Fill(mut self, x: T into self)` | orderbook | fetch, orderbook, tracer | fetch/bench (windows), fetch/decoders (windows), fetch/no-decoder (windows) and 128 more | covered (executed) |
| `Slice[T].CopyFrom(mut self, src: []T) *src into self` | orderbook | bigcalc, chat, fetch and 14 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 1312 more | covered (executed) |
| `Slice[T].Has(&self, x: &T): bool` | - | bigcalc, fetch, kvd and 4 more | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_expired (windows), bigcalc/cert_verify_ip (windows) and 521 more | covered (executed) |
| `Slice[T].Index(&self, x: &T): ?int` | orderbook | orderbook, raft | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_expired (windows), bigcalc/cert_verify_ip (windows) and 569 more | covered (executed) |
| `Slice[T].SplitAt(mut self, i: int): (left: mut []T, right: mut []T) from self` | imgproc, orderbook | imgproc, kvd, orderbook | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/run_mem_limit (windows) and 189 more | covered (executed) |
| `Slice[T].GetPair(mut self, i: int, j: int): ?(a: mut T, b: mut T) from self` | orderbook | orderbook | orderbook/stops (windows), orderbook/stops (linux) | covered (executed) |
| `Slice[T].GetManyMut3(mut self, i: int, j: int, k: int): ?(a: mut T, b: mut T, c: mut T) from self` | - | - | - | gap: no dogfood references it |
| `Slice[T].GetManyMut[const N: int](mut self, idx: [N]int): ?[N]mut T from self` | - | - | - | gap: no dogfood references it |
| `Slice[T].Chunks(&self, n: int): Chunks[T] from self` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 35 more | covered (executed) |
| `Slice[T].ChunksMut(mut self, n: int): ChunksMut[T] from self` | imgproc, orderbook | fetch, imgproc, kvd and 3 more | fetch/bench (windows), fetch/h2-parallel-16 (windows), fetch/h3-parallel-16 (windows) and 311 more | covered (executed) |
| `Slice[T].IterMut(mut self): SliceIterMut[T] from self` | - | - | - | gap: no dogfood references it |
| `Chunks[T].Next(mut self): ?[]T from self.xs` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 35 more | covered (executed) |
| `ChunksMut[T].Next(mut self): ?mut []T from self.ptr` | imgproc, orderbook | fetch, imgproc, kvd and 3 more | fetch/bench (windows), fetch/h2-parallel-16 (windows), fetch/h3-parallel-16 (windows) and 311 more | covered (executed) |
| `SliceIterMut[T].Next(mut self): ?mut T from self.ptr` | - | - | - | gap: no dogfood references it |
| `List[T].New(a: &Arena): List[T]` | lox, textkit | bigcalc, chat, cron and 38 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2597 more | covered (executed) |
| `List[T].Push(mut self, x: T into self): OutOfMemory!void` | lox, textkit | bigcalc, chat, cron and 37 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 1609 more | covered (executed) |
| `List[T].Pop(mut self): ?T` | lox | bigcalc, fm, lox and 3 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 251 more | covered (executed) |
| `List[T].Len(&self): int` | lox, textkit | bigcalc, chat, cron and 25 more | - | gap: referenced, not executed by any case |
| `List[T].Clear(mut self)` | lox, textkit | lox, sketch, textkit and 1 more | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 223 more | covered (executed) |
| `List[T].Truncate(mut self, n: int)` | orderbook | orderbook, sketch | orderbook/band-full (windows), orderbook/basic (windows), orderbook/compact (windows) and 14 more | covered (executed) |
| `List[T].Resize(mut self, n: int, x: T into self): OutOfMemory!void` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 35 more | covered (executed) |
| `List[T].Extend(mut self, xs: []T): OutOfMemory!void *xs into self` | - | sketch | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 162 more | covered (executed) |
| `List[T].Insert(mut self, i: int, x: T into self): OutOfMemory!void` | lox | lox | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 41 more | covered (executed) |
| `List[T].Remove(mut self, i: int): T` | lox | bigcalc, fetch, lox | bigcalc/run_script (windows), bigcalc/run_script (linux), lox/bench (windows) and 19 more | covered (executed) |
| `List[T].Done(self): mut []T` | textkit | bigcalc, chat, cron and 23 more | bigcalc/calc_bits (windows), bigcalc/hash_stdin (windows), bigcalc/key_public_ed25519 (windows) and 775 more | covered (executed) |
| `List[T].WithCapacity(a: &Arena, n: int): OutOfMemory!List[T]` | orderbook | orderbook | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 65 more | covered (executed) |
| `List[T].Cap(&self): int` | orderbook | test: orderbook | - | gap: referenced only by tests or generated code |
| `List[T].Reserve(mut self, n: int): OutOfMemory!void` | - | - | - | gap: no dogfood references it |
| `List[T].ShrinkToFit(mut self)` | orderbook | orderbook | orderbook/band-full (windows), orderbook/basic (windows), orderbook/compact (windows) and 11 more | covered (executed) |
| `Map[K, V].New(a: &Arena): Map[K, V]` | lox, orderbook | kvd, lox, orderbook and 2 more | cron/config-next (windows), cron/config-sources (windows), cron/config-unknown (windows) and 331 more | covered (executed) |
| `Map[K, V].NewKeyed(a: &Arena, key: HashKey): Map[K, V]` | orderbook | orderbook, pack, test: pack | orderbook/account-missing (windows), orderbook/bad-id (windows), orderbook/bad-price (windows) and 65 more | covered (executed) |
| `Map[K, V].Get(&self, k: &K): ?&V` | lox, orderbook | kvd, lox, orderbook and 3 more | kvd/admin-missing (windows), kvd/admin-usage (windows), kvd/bench (windows) and 207 more | covered (executed) |
| `Map[K, V].GetMut(mut self, k: &K): ?mut V` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 35 more | covered (executed) |
| `Map[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void` | lox, orderbook | kvd, lox, orderbook and 4 more | cron/config-next (windows), cron/config-sources (windows), cron/config-unknown (windows) and 227 more | covered (executed) |
| `Map[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 31 more | covered (executed) |
| `Map[K, V].Ensure(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self` | lox, orderbook | lox, orderbook, pack | lox/profile (windows), lox/profile (linux), orderbook/account-missing (windows) and 41 more | covered (executed) |
| `Map[K, V].Has(&self, k: &K): bool` | orderbook | kvd, orderbook, relay and 1 more | cron/config-next (windows), cron/config-sources (windows), cron/config-unknown (windows) and 155 more | covered (executed) |
| `Map[K, V].Entry(mut self, k: &K): MapEntry[K, V] from self, k` | - | - | pack/archive-checksum (windows), pack/archive-entries (windows), pack/archive-pax (windows) and 17 more | gap: executed, but no dogfood's own source references it |
| `Map[K, V].KeyHash(&self, k: &K): u64` | - | - | - | gap: no dogfood references it |
| `Map[K, V].GetHashed(&self, hash: u64, k: &K): ?&V` | - | - | - | gap: no dogfood references it |
| `Map[K, V].Remove(mut self, k: &K): ?V` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 39 more | covered (executed) |
| `Map[K, V].Len(&self): int` | lox, orderbook | lox, orderbook, test: pack and 1 more | lox/profile (windows), lox/profile (linux), orderbook/account-missing (windows) and 43 more | covered (executed) |
| `Map[K, V].Iter(&self): MapIter[K, V]` | lox, orderbook | lox, orderbook | - | gap: referenced, not executed by any case |
| `Map[K, V].IterMut(mut self): MapIterMut[K, V] from self` | - | - | - | gap: no dogfood references it |
| `Map[K, V].WithCapacity(a: &Arena, n: int): OutOfMemory!Map[K, V]` | - | - | - | gap: no dogfood references it |
| `Map[K, V].Cap(&self): int` | - | - | - | gap: no dogfood references it |
| `Map[K, V].Reserve(mut self, n: int): OutOfMemory!void` | - | - | - | gap: no dogfood references it |
| `Map[K, V].ShrinkToFit(mut self)` | - | - | - | gap: no dogfood references it |
| `Map[K, V].Clear(mut self)` | - | - | - | gap: no dogfood references it |
| `MapIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.map` | kvd, lox, orderbook | kvd, lox, orderbook | kvd/demo-hold (windows), kvd/demo-hold-idle (windows), kvd/demo-many (windows) and 45 more | covered (executed) |
| `MapIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.map` | - | - | - | gap: no dogfood references it |
| `MapEntry[K, V].Found(&self): bool` | - | - | - | gap: no dogfood references it |
| `MapEntry[K, V].Value(mut self): ?mut V from self` | - | - | pack/archive-checksum (windows), pack/archive-entries (windows), pack/archive-pax (windows) and 17 more | gap: executed, but no dogfood's own source references it |
| `MapEntry[K, V].Insert(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self` | - | - | pack/archive-checksum (windows), pack/archive-entries (windows), pack/archive-pax (windows) and 17 more | gap: executed, but no dogfood's own source references it |
| `Set[T].New(a: &Arena): Set[T]` | lox, notes, orderbook | bigcalc, fetch, lox and 3 more | bigcalc/run_script (windows), bigcalc/run_script (linux), fetch/alt-svc (windows) and 341 more | covered (executed) |
| `Set[T].NewKeyed(a: &Arena, key: HashKey): Set[T]` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/bad-id (windows), orderbook/bad-price (windows) and 61 more | covered (executed) |
| `Set[T].Add(mut self, x: T into self): OutOfMemory!bool` | lox, notes, orderbook | bigcalc, fetch, lox and 3 more | bigcalc/run_script (windows), bigcalc/run_script (linux), fetch/compressed-br-h2 (windows) and 109 more | covered (executed) |
| `Set[T].Has(&self, x: &T): bool` | lox, notes, orderbook | lox, notes, orderbook | lox/gc-pressure (windows), lox/gc-stress (windows), lox/lists (windows) and 73 more | covered (executed) |
| `Set[T].Remove(mut self, x: &T): bool` | lox, orderbook | lox, orderbook | lox/gc-pressure (windows), lox/gc-stress (windows), lox/lists (windows) and 65 more | covered (executed) |
| `Set[T].Len(&self): int` | notes | notes, test: orderbook | notes/bench (windows), notes/client-session (windows), notes/load-1 (windows) and 7 more | covered (executed) |
| `Set[T].Iter(&self): SetIter[T]` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `SetIter[T].Next(mut self): ?&T from self.t` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `Set[T].WithCapacity(a: &Arena, n: int): OutOfMemory!Set[T]` | - | - | - | gap: no dogfood references it |
| `Set[T].Cap(&self): int` | - | - | - | gap: no dogfood references it |
| `Set[T].Reserve(mut self, n: int): OutOfMemory!void` | - | - | - | gap: no dogfood references it |
| `Set[T].ShrinkToFit(mut self)` | - | - | - | gap: no dogfood references it |
| `Set[T].Clear(mut self)` | - | - | - | gap: no dogfood references it |
| `Text.New(a: &Arena): Text` | lox, textkit | bigcalc, chat, cron and 24 more | bigcalc/cert_der_leaf (windows), bigcalc/cert_der_pem (windows), bigcalc/cert_show_chain (windows) and 1129 more | covered (executed) |
| `Text.Push(mut self, s: str): OutOfMemory!void` | lox, textkit | bigcalc, cron, fetch and 19 more | bigcalc/cert_der_leaf (windows), bigcalc/cert_der_pem (windows), bigcalc/cert_show_chain (windows) and 685 more | covered (executed) |
| `Text.PushChar(mut self, c: char): OutOfMemory!void` | lox, textkit | fm, lox, notes and 1 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 108 more | covered (executed) |
| `Text.PushReplaced(mut self, s: str, old: str, new: str): OutOfMemory!void` | - | - | - | exempt (EXEMPT.md line 21) |
| `Text.Str(&self): str` | lox, textkit | bigcalc, chat, cron and 23 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 648 more | covered (executed) |
| `Text.Len(&self): int` | - | test: chat, test: procman, test: textkit | ledger/locale-de (windows), ledger/locale-en (windows), ledger/precision (windows) and 3 more | gap: referenced only by tests or generated code |
| `Text.Done(self): str` | textkit | bigcalc, cron, fetch and 9 more | bigcalc/cert_der_leaf (windows), bigcalc/cert_der_pem (windows), bigcalc/cert_show_chain (windows) and 932 more | covered (executed) |
| `Text.Clear(mut self)` | lox, textkit | cron, lox, notes and 3 more | chat/web (windows), chat/web-h2 (windows), chat/web-many-carriers (windows) and 194 more | covered (executed) |
| `Text.Drain(mut self, n: int)` | textkit | textkit | textkit/convert-labels (windows), textkit/convert-labels-stdin (windows), textkit/fold-full (windows) and 107 more | covered (executed) |
| `Text.Writer(mut self): Writer` | lox, textkit | chat, edgecache, fetch and 17 more | bigcalc/cert_der_leaf (windows), bigcalc/cert_der_pem (windows), bigcalc/cert_show_chain (windows) and 860 more | covered (executed) |
| `HeapList[T].New(a: &Alloc): HeapList[T]` | cron, orderbook, textkit | bigcalc, chat, cron and 13 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 832 more | covered (executed) |
| `HeapList[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void` | cron, mgrep, orderbook and 1 more | bigcalc, chat, cron and 13 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 752 more | covered (executed) |
| `HeapList[T].Pop(mut self): ?T` | orderbook | kernel, orderbook, scene | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 107 more | covered (executed) |
| `HeapList[T].Len(&self): int` | mgrep, orderbook, textkit | bigcalc, chat, fetch and 11 more | - | gap: referenced, not executed by any case |
| `HeapList[T].Remove(mut self, i: int): T` | orderbook | chat, kernel, orderbook | chat/basic (windows), chat/basic-one-carrier (windows), chat/errors (windows) and 93 more | covered (executed) |
| `HeapList[T].SwapRemove(mut self, i: int): T` | - | - | - | gap: no dogfood references it |
| `HeapList[T].Truncate(mut self, n: int)` | - | - | - | gap: no dogfood references it |
| `HeapList[T].Resize(mut self, a: &Alloc, n: int, x: T into self): OutOfMemory!void` | - | - | - | gap: no dogfood references it |
| `HeapList[T].Insert(mut self, a: &Alloc, i: int, x: T into self): OutOfMemory!void` | orderbook | orderbook | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 66 more | covered (executed) |
| `HeapList[T].Extend(mut self, a: &Alloc, xs: []T): OutOfMemory!void *xs into self` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 101 more | covered (executed) |
| `HeapList[T].Clear(mut self)` | orderbook | bigcalc, orderbook | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 123 more | covered (executed) |
| `HeapList[T].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapList[T]` | mgrep | mgrep | mgrep/before (windows), mgrep/bench (windows), mgrep/big (windows) and 69 more | covered (executed) |
| `HeapList[T].Cap(&self): int` | - | - | - | gap: no dogfood references it |
| `HeapList[T].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void` | - | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 43 more | gap: executed, but no dogfood's own source references it |
| `HeapList[T].ShrinkToFit(mut self, a: &Alloc)` | - | - | - | gap: no dogfood references it |
| `HeapList[T].Free(self, a: &Alloc)` | cron, mgrep, orderbook and 1 more | bigcalc, chat, cron and 14 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 900 more | covered (executed) |
| `HeapList[T].FreeEmpty(self, a: &Alloc)` | orderbook | orderbook, scene | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 93 more | covered (executed) |
| `HeapList[T].FreeEach(self, a: &Alloc, const release: fn(T))` | - | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 99 more | covered (executed) |
| `HeapMap[K, V].New(a: &Alloc): HeapMap[K, V]` | kvd | kvd | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 43 more | covered (executed) |
| `HeapMap[K, V].NewKeyed(a: &Alloc, key: HashKey): HeapMap[K, V]` | kvd | kvd | kvd/bench (windows), kvd/bench (linux) | covered (executed) |
| `HeapMap[K, V].Get(&self, k: &K): ?&V` | kvd | kvd | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 15 more | covered (executed) |
| `HeapMap[K, V].GetMut(mut self, k: &K): ?mut V` | kvd | kvd | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 39 more | covered (executed) |
| `HeapMap[K, V].Set(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!void` | kvd | kvd | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 39 more | covered (executed) |
| `HeapMap[K, V].Replace(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!?V` | kvd | kvd | kvd/bench (windows), kvd/bench (linux) | covered (executed) |
| `HeapMap[K, V].Ensure(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self` | kvd | kvd | kvd/bench (windows), kvd/bench (linux) | covered (executed) |
| `HeapMap[K, V].Has(&self, k: &K): bool` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].Entry(mut self, k: &K): HeapMapEntry[K, V] from self, k` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].KeyHash(&self, k: &K): u64` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].GetHashed(&self, hash: u64, k: &K): ?&V` | - | - | - | gap: no dogfood references it |
| `HeapMapEntry[K, V].Found(&self): bool` | - | - | - | gap: no dogfood references it |
| `HeapMapEntry[K, V].Value(mut self): ?mut V from self` | - | - | - | gap: no dogfood references it |
| `HeapMapEntry[K, V].Insert(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].Remove(mut self, k: &K): ?V` | kvd | kvd | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 39 more | covered (executed) |
| `HeapMap[K, V].Len(&self): int` | kvd | kvd | kvd/demo-hold (windows), kvd/demo-hold-idle (windows), kvd/demo-many (windows) and 3 more | covered (executed) |
| `HeapMap[K, V].Iter(&self): MapIter[K, V]` | kvd | kvd | - | gap: referenced, not executed by any case |
| `HeapMap[K, V].IterMut(mut self): MapIterMut[K, V] from self` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapMap[K, V]` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].Cap(&self): int` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].ShrinkToFit(mut self, a: &Alloc)` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].Clear(mut self)` | - | - | - | gap: no dogfood references it |
| `HeapMap[K, V].Free(self, a: &Alloc)` | kvd | kvd | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 17 more | covered (executed) |
| `HeapMap[K, V].FreeEmpty(self, a: &Alloc)` | kvd | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 25 more | covered (executed) |
| `HeapMap[K, V].FreeEach(self, a: &Alloc, const release: fn(K, V))` | kvd | kvd | kvd/bench (windows), kvd/bench (linux) | covered (executed) |
| `TextMap[V].New(a: &Alloc): TextMap[V]` | kvd | bigcalc, kvd | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 79 more | covered (executed) |
| `TextMap[V].NewKeyed(a: &Alloc, key: HashKey): TextMap[V]` | kvd | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 29 more | covered (executed) |
| `TextMap[V].Get(&self, k: str): ?&V` | kvd | bigcalc, kvd | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/err_no_variable (windows) and 39 more | covered (executed) |
| `TextMap[V].GetMut(mut self, k: str): ?mut V` | kvd | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 35 more | covered (executed) |
| `TextMap[V].Set(mut self, a: &Alloc, k: str, v: V into self): OutOfMemory!void` | kvd | bigcalc, kvd | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/run_mem_within (windows) and 45 more | covered (executed) |
| `TextMap[V].Replace(mut self, a: &Alloc, k: str, v: V into self): OutOfMemory!?V` | kvd | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 21 more | covered (executed) |
| `TextMap[V].Ensure(mut self, a: &Alloc, k: str, v: V into self): OutOfMemory!mut V from self` | kvd | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 23 more | covered (executed) |
| `TextMap[V].Has(&self, k: str): bool` | - | - | - | gap: no dogfood references it |
| `TextMap[V].Entry(mut self, k: str): TextMapEntry[V] from self, k` | - | - | - | gap: no dogfood references it |
| `TextMap[V].KeyHash(&self, k: str): u64` | - | - | - | gap: no dogfood references it |
| `TextMap[V].GetHashed(&self, hash: u64, k: str): ?&V` | - | - | - | gap: no dogfood references it |
| `TextMapEntry[V].Found(&self): bool` | - | - | - | gap: no dogfood references it |
| `TextMapEntry[V].Value(mut self): ?mut V from self` | - | - | - | gap: no dogfood references it |
| `TextMapEntry[V].Insert(mut self, a: &Alloc, v: V into self): OutOfMemory!mut V from self` | - | - | - | gap: no dogfood references it |
| `TextMap[V].Remove(mut self, a: &Alloc, k: str): ?V` | kvd | kvd | kvd/bench (windows), kvd/sim (windows), kvd/sim-carriers16 (windows) and 11 more | covered (executed) |
| `TextMap[V].Len(&self): int` | kvd | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 29 more | covered (executed) |
| `TextMap[V].Iter(&self): TextMapIter[V]` | kvd | bigcalc, kvd | - | gap: referenced, not executed by any case |
| `TextMap[V].IterMut(mut self): TextMapIterMut[V] from self` | - | - | - | gap: no dogfood references it |
| `TextMap[V].WithCapacity(a: &Alloc, n: int): OutOfMemory!TextMap[V]` | - | - | - | gap: no dogfood references it |
| `TextMap[V].Cap(&self): int` | - | - | - | gap: no dogfood references it |
| `TextMap[V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void` | - | - | - | gap: no dogfood references it |
| `TextMap[V].ShrinkToFit(mut self, a: &Alloc)` | - | - | - | gap: no dogfood references it |
| `TextMap[V].Clear(mut self, a: &Alloc)` | - | - | - | gap: no dogfood references it |
| `TextMapIter[V].Next(mut self): ?(key: str, value: &V) from self.map` | kvd | bigcalc, kvd | bigcalc/run_script (windows), bigcalc/run_script (linux), kvd/bench (windows) and 33 more | covered (executed) |
| `TextMapIterMut[V].Next(mut self): ?(key: str, value: mut V) from self.map` | - | - | - | gap: no dogfood references it |
| `TextMap[V].Free(self, a: &Alloc)` | kvd | bigcalc, kvd | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 101 more | covered (executed) |
| `TextMap[V].FreeEmpty(self, a: &Alloc)` | kvd | kvd | kvd/bench (windows), kvd/bench (linux) | covered (executed) |
| `TextMap[V].FreeEach(self, a: &Alloc, const release: fn(V))` | kvd | kvd | kvd/bench (windows), kvd/bench (linux) | covered (executed) |
| `HeapText.New(a: &Alloc): HeapText` | kvd, textkit | chat, fetch, fm and 6 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 347 more | covered (executed) |
| `HeapText.Push(mut self, a: &Alloc, s: str): OutOfMemory!void` | kvd, textkit | chat, fetch, fm and 4 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 309 more | covered (executed) |
| `HeapText.Set(mut self, a: &Alloc, s: str): OutOfMemory!void` | kvd, textkit | fm, kvd, procman and 1 more | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 68 more | covered (executed) |
| `HeapText.Clear(mut self)` | kvd | fm, kvd, procman | fm/interrupt (windows), fm/session (windows), fm/shell-input (windows) and 17 more | covered (executed) |
| `HeapText.Len(&self): int` | kvd | fetch, fm, kvd | fetch/alt-svc (windows), fetch/bad-url (windows), fetch/bench (windows) and 174 more | covered (executed) |
| `HeapText.Str(&self): str` | kvd, textkit | chat, fetch, fm and 6 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 320 more | covered (executed) |
| `HeapText.Free(self, a: &Alloc)` | kvd, textkit | chat, fetch, fm and 6 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 347 more | covered (executed) |
| `Box[T].New(a: &Alloc, x: T): OutOfMemory!Box[T] from a, x` | kvd, orderbook | kvd, orderbook | chat/record-close (windows), chat/record-idle (windows), chat/web (windows) and 201 more | covered (executed) |
| `Box[T].Ref(&self): &T` | kvd, orderbook | kvd, orderbook | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 153 more | covered (executed) |
| `Box[T].Mut(mut self): mut T` | kvd, orderbook | kvd, orderbook | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 111 more | covered (executed) |
| `Box[T].Take(self, a: &Alloc): T` | kvd, orderbook | kvd, orderbook | chat/record-close (windows), chat/record-idle (windows), chat/web (windows) and 155 more | covered (executed) |
| `Box[T].Free(self, a: &Alloc)` | kvd, orderbook | kvd, orderbook | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 63 more | covered (executed) |
| `Arena.New(h: &Heap): OutOfMemory!Arena` | lox, relay, textkit | bigcalc, chat, cron and 17 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2832 more | covered (executed) |
| `Arena.NewIn(a: &Alloc): OutOfMemory!Arena from a` | ledger, textkit | imgproc, ledger, ledgercheck and 9 more | imgproc/proof-budget (windows), imgproc/proof-gray (windows), imgproc/proof-large (windows) and 215 more | covered (executed) |
| `Arena.Put[T](&self, x: T into self): OutOfMemory!mut T from self` | lox | chat, fetch, lox and 2 more | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 239 more | covered (executed) |
| `Arena.Slice[T](&self, n: int): OutOfMemory!mut []T` | imgproc, textkit | bigcalc, chat, cron and 23 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 1901 more | covered (executed) |
| `Arena.SliceAligned[T](&self, n: int, align: int): OutOfMemory!mut []T` | - | - | - | exempt (EXEMPT.md line 18) |
| `Arena.BytesUninit(&self, n: int): OutOfMemory!mut []u8` | ledger | ledger, orderbook, test: textkit | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 191 more | covered (executed) |
| `Arena.Dup(&self, s: str): OutOfMemory!str from self` | ledger, textkit | bigcalc, chat, cron and 28 more | bigcalc/bench (windows), bigcalc/run_boundaries (windows), bigcalc/run_keep_going (windows) and 1120 more | covered (executed) |
| `Arena.Fmt[A: Fields[Format] + Plain](&self, const f: str, args: A): OutOfMemory!str from self` | textkit | bigcalc, chat, cron and 24 more | - | covered by reference (no instrumented body found) |
| `Arena.Sub(&self): OutOfMemory!Arena` | ledger, lox, notes and 1 more | fetch, kvd, ledger and 14 more | bigcalc/bench (windows), bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows) and 1163 more | covered (executed) |
| `Arena.Alloc(&self): &Alloc` | kvd | kvd, recovery, test: orderbook | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2683 more | covered (executed) |
| `Arena.Mark(&self): ArenaMark` | - | - | - | gap: no dogfood references it |
| `Arena.Rewind(mut self, mark: ArenaMark) ends self` | - | - | - | gap: no dogfood references it |
| `Arena.Reset(mut self) ends self` | ledger, textkit | bigcalc, cron, edgecache and 13 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 682 more | covered (executed) |
| `Arena.Trim(mut self) ends self` | - | - | - | gap: no dogfood references it |
| `Arena.Free(self) ends self` | ledger, lox, relay and 1 more | bigcalc, chat, cron and 30 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 1643 more | covered (executed) |
| `Heap.Alloc(&self): &Alloc` | kernel, textkit | bigcalc, chat, cron and 27 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2832 more | covered (executed) |
| `Alloc.Bytes(&self, n: int, align: int): *u8` | - | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 54 more | gap: executed, but no dogfood's own source references it |
| `Alloc.FreeBytes(&self, p: *u8, n: int, align: int)` | - | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 54 more | gap: executed, but no dogfood's own source references it |
| `Print[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void` | kernel, orderbook, textkit | bigcalc, chat, cron and 15 more | - | covered by reference (no instrumented body found) |
| `Swap[T](a: mut T, b: mut T) *a into b, *b into a` | - | imgproc, lox | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/err_no_inverse (windows) and 240 more | covered (executed) |
| `Replace[T](dst: mut T, x: T into dst): T` | kvd | chat, imgproc, lox and 2 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 391 more | covered (executed) |
| `Writer.Str(mut self, s: str): WriteError!void` | cron, kernel, ledger and 1 more | bigcalc, chat, cron and 28 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2488 more | covered (executed) |
| `Writer.Bytes(mut self, b: []u8): WriteError!void` | kernel, mgrep, textkit | bigcalc, chat, fetch and 8 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 2824 more | covered (executed) |
| `Writer.Buffered(&self): []u8 from self` | - | - | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 33 more | gap: executed, but no dogfood's own source references it |
| `Writer.Flush(mut self): WriteError!void` | cron, kernel, textkit | chat, cron, fetch and 15 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 477 more | covered (executed) |
| `Reader.Read(mut self, buf: mut []u8): ReadError!int` | mgrep, relay, textkit | bigcalc, chat, fetch and 5 more | bigcalc/encode_base64 (windows), bigcalc/encode_base64url (windows), bigcalc/encode_hex (windows) and 789 more | covered (executed) |
| `Reader.ReadAll(mut self, buf: mut []u8): ReadError!int` | mgrep, textkit | bigcalc, mgrep, pack | bigcalc/encode_base64 (windows), bigcalc/encode_base64url (windows), bigcalc/encode_hex (windows) and 117 more | covered (executed) |
| `Reader.ReadBounded(mut self, a: &Arena, limit: int): ReadError\|OutOfMemory!?[]u8 from a` | mgrep, textkit | mgrep, textkit | mgrep/stdin (windows), mgrep/stdin-count (windows), mgrep/stdin (linux) and 39 more | covered (executed) |
| `Reader.Line(mut self, a: &Arena): ReadError\|OutOfMemory!?str from a` | cron, lox, mgrep and 1 more | bigcalc, cron, fm and 6 more | bigcalc/bench (windows), bigcalc/run_boundaries (windows), bigcalc/run_keep_going (windows) and 108 more | covered (executed) |
| `Reader.Until(mut self, delim: u8, buf: mut []u8): ReadError!int` | mgrep, textkit | chat, kvd, textkit | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 211 more | covered (executed) |
| `Reader.Of(b: []u8): Reader from b` | - | edgecache, fetch, test: ledger and 4 more | edgecache/evict (windows), edgecache/host (windows), edgecache/hot (windows) and 21 more | exempt (EXEMPT.md line 19) |
| `interface Format {` | textkit | bigcalc, cron, fetch and 18 more | - | covered (referenced) |
| `interface Eq {` | - | bigcalc, chat, lox and 9 more | - | covered (referenced) |
| `interface Ord {` | - | bigcalc, orderbook | - | covered (referenced) |
| `interface Hash {` | - | pack, raft, gen: lox and 1 more | - | covered (referenced) |
| `interface Free {` | kvd, textkit | bigcalc, chat, cron and 19 more | - | covered (referenced) |
| `Hasher.Bytes(mut self, b: []u8)` | pack | pack | cron/config-next (windows), cron/config-sources (windows), cron/config-unknown (windows) and 17 more | covered (executed) |
| `Hasher.U64(mut self, x: u64)` | - | raft, gen: lox | bigcalc/run_script (windows), bigcalc/run_script (linux), cron/config-next (windows) and 127 more | covered (executed) |
| `HashKey.New(io: Io): Canceled!HashKey` | kvd, textkit | kvd, pack, textkit | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 65 more | covered (executed) |
| `HashKey.Of(k0: u64, k1: u64): HashKey` | kvd, orderbook | kvd, orderbook, test: kvd and 1 more | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 79 more | covered (executed) |
| `interface Slice[T] {` | - | bigcalc, chat, cron and 50 more | - | covered (referenced) |
| `struct Cell[T: Plain] {` | lox | lox, orderbook | - | covered (referenced) |
| `Cell[T].New(x: T): Cell[T]` | lox | lox, orderbook | - | gap: referenced, not executed by any case |
| `Cell[T].Load(&self): T` | lox | lox, orderbook | bigcalc/run_mem_limit (windows), bigcalc/run_mem_within (windows), bigcalc/run_mem_limit (linux) and 680 more | covered (executed) |
| `Cell[T].Store(&self, x: T into self)` | lox | lox, orderbook | bigcalc/run_mem_limit (windows), bigcalc/run_mem_within (windows), bigcalc/run_mem_limit (linux) and 776 more | covered (executed) |
| `Path.New(a: &Arena, bytes: []u8): OutOfMemory!Path from a` | mgrep | fm, mgrep | fetch/cert-system-roots (linux), fetch/handshake-unknown-root (linux), fetch/tls-unknown-root (linux) and 127 more | covered (executed) |
| `Path.AsBytes(&self): []u8 from self.bytes` | mgrep | fm, mgrep | fm/batch-raw-names (windows), fm/batch-raw-names (linux), mgrep/bench (windows) and 31 more | covered (executed) |
| `Path.Str(&self): ?str from self.bytes` | mgrep, recovery | fm, mgrep, pack and 3 more | fetch/cert-system-roots (linux), fetch/handshake-unknown-root (linux), fetch/tls-unknown-root (linux) and 127 more | covered (executed) |
| `Path.Join(&self, a: &Arena, part: str): OutOfMemory!Path from a` | mgrep | mgrep | mgrep/bench (windows), mgrep/carriers1 (windows), mgrep/carriers16 (windows) and 29 more | covered (executed) |
| `Path.Base(&self): Path from self.bytes` | mgrep | fm, mgrep | fm/batch-raw-names (windows), fm/interrupt (windows), fm/selftest (windows) and 80 more | covered (executed) |
| `Path.Parent(&self): ?Path from self.bytes` | mgrep | mgrep | mgrep/missing (windows), mgrep/missing (linux) | covered (executed) |
| `Path.Format(&self, w: mut Writer): WriteError!void` | mgrep | fm, mgrep | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 8 more | covered (executed) |
| `Io.Scope(self): Scope` | chat, recovery, relay | bigcalc, chat, cron and 17 more | - | covered by reference (no instrumented body found) |
| `Io.ScopeOf[E](self): Scope[E]` | chat | chat | - | covered by reference (no instrumented body found) |
| `Io.ScopeWith(self, l: Limits): Scope` | chat, cron | chat, cron, imgproc | - | covered by reference (no instrumented body found) |
| `Io.NoCancel(self): Io` | chat, cron | chat, cron, fetch and 5 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 470 more | covered (executed) |
| `Io.Sleep(self, d: time.Duration): Canceled!void` | chat, cron, recovery and 1 more | chat, cron, fetch and 8 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 273 more | covered (executed) |
| `Io.Random(self, buf: mut []u8): Canceled!void` | - | - | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows), bigcalc/enc_seal_ephemeral (linux) and 331 more | exempt (reference; executed) (EXEMPT.md line 17) |
| `Io.Yield(self): Canceled!void` | chat | bigcalc, chat, imgproc and 2 more | bigcalc/err_rep_too_deep (windows), bigcalc/run_max_time (windows), bigcalc/run_script (windows) and 293 more | covered (executed) |
| `Scope.Cancel(&self)` | chat, cron, recovery and 1 more | chat, cron, fetch and 13 more | - | covered by reference (no instrumented body found) |
| `Scope.CancelAfter(&self, d: time.Duration)` | chat, cron, fetch and 3 more | bigcalc, chat, cron and 7 more | - | covered by reference (no instrumented body found) |
| `Scope.Expired(&self): bool` | chat, cron, fetch and 2 more | bigcalc, chat, cron and 5 more | - | covered by reference (no instrumented body found) |
| `Scope.Remaining(&self): ?time.Duration` | fetch | fetch | - | covered by reference (no instrumented body found) |
| `struct Limits {` | chat, cron, imgproc | chat, cron, imgproc | - | covered (referenced) |
| `enum StackSize {` | chat, imgproc | chat, cron, imgproc | - | covered (referenced) |
| `struct TargetInfo {` | - | cron, fm, imgproc and 2 more | - | covered (referenced) |
| `enum Arch {` | imgproc | imgproc | - | covered (referenced) |
| `enum Os {` | - | cron, fm, mgrep and 1 more | - | covered (referenced) |

## std.fs

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Os(code: i64)` | kvd, pack | fm, kvd, pack and 1 more | - | covered (referenced) |
| `error Unsupported` | kvd, pack | kvd, pack, recovery | - | covered (referenced) |
| `type Error = NotFound \| Exists \| Denied \| IsDirectory \| NotDirectory \| NoSpace \| InvalidPath \| Utf8Error \| Os \| Canceled \| Unsupported` | kvd, mgrep, pack | bigcalc, chat, cron and 18 more | - | covered (referenced) |
| `fs.Rename(io: Io, src: str, dst: str): fs.Error!void` | kvd, pack, procman | bigcalc, fm, kvd and 4 more | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows), bigcalc/enc_seal_ephemeral (linux) and 146 more | covered (executed) |
| `fs.Remove(io: Io, p: str): fs.Error!void` | kvd, pack, procman | kvd, pack, procman and 1 more | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 57 more | covered (executed) |
| `fs.ReadText(a: &Arena, io: Io, p: str): fs.Error\|OutOfMemory!str from a` | cron, fetch, mgrep and 3 more | chat, cron, fetch and 15 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 624 more | covered (executed) |
| `fs.ReadBytes(a: &Arena, io: Io, p: str): fs.Error\|OutOfMemory![]u8 from a` | cron, fetch, mgrep and 1 more | bigcalc, cron, fetch and 10 more | bigcalc/cert_der_deep (windows), bigcalc/cert_der_leaf (windows), bigcalc/cert_der_pem (windows) and 1179 more | covered (executed) |
| `fs.WriteAll(io: Io, p: str, data: []u8): fs.Error!void` | cron, fetch, kvd and 2 more | cron, fetch, fm and 15 more | cron/run-jobs (windows), cron/run-jobs-16 (windows), cron/run-jobs (linux) and 57 more | covered (executed) |
| `fs.WriteAtomic(a: &Arena, io: Io, path: str, data: []u8): fs.Error\|OutOfMemory!void` | recovery | recovery | recovery/cancel (windows), recovery/capacity (windows), recovery/damage (windows) and 17 more | covered (executed) |
| `fs.StageAtomic(a: &Arena, io: Io, path: str, buf: mut []u8): fs.Error\|OutOfMemory!StagedFile from a, path, buf` | orderbook | orderbook | orderbook/csv-files (windows), orderbook/csv-unwritable (windows), orderbook/json-file (windows) and 25 more | covered (executed) |
| `StagedFile.Writer(mut self): Writer from self` | orderbook | orderbook | orderbook/csv-files (windows), orderbook/json-file (windows), orderbook/csv-files (linux) and 1 more | covered (executed) |
| `StagedFile.Commit(self): CommitResult` | orderbook | orderbook | orderbook/csv-files (windows), orderbook/json-file (windows), orderbook/csv-files (linux) and 1 more | covered (executed) |
| `StagedFile.Abandon(self)` | orderbook | orderbook | recovery/faults (windows), recovery/faults (linux) | covered (executed) |
| `enum CommitResult {` | orderbook | orderbook | - | covered (referenced) |
| `fs.SyncDir(io: Io, p: str): fs.Error!void` | - | recovery | orderbook/csv-files (windows), orderbook/json-file (windows), orderbook/csv-files (linux) and 21 more | covered (executed) |
| `fs.Open(io: Io, p: str): fs.Error!File` | edgecache, fetch, ledger and 4 more | bigcalc, edgecache, fetch and 11 more | bigcalc/bench (windows), bigcalc/encode_base64 (windows), bigcalc/encode_base64url (windows) and 717 more | covered (executed) |
| `fs.Create(io: Io, p: str): fs.Error!File` | kvd, pack | bigcalc, chat, fm and 8 more | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows), bigcalc/enc_seal_ephemeral (linux) and 107 more | covered (executed) |
| `File.Read(mut self, io: Io, buf: mut []u8): fs.Error!int` | edgecache, fetch, mgrep and 1 more | bigcalc, edgecache, fetch and 2 more | bigcalc/hash_all (windows), bigcalc/hash_carriers1 (windows), bigcalc/hash_carriers16 (windows) and 157 more | covered (executed) |
| `File.Write(mut self, io: Io, data: []u8): fs.Error!int` | kvd, pack | kvd, pack | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows), bigcalc/enc_seal_ephemeral (linux) and 206 more | covered (executed) |
| `File.ReadAt(&self, io: Io, pos: i64, buf: mut []u8): fs.Error!int` | kvd, mgrep, pack and 1 more | kvd, mgrep, pack and 1 more | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/sim (windows) and 139 more | covered (executed) |
| `File.WriteAt(&self, io: Io, pos: i64, data: []u8): fs.Error!int` | kvd, pack, recovery | kvd, pack, recovery | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 41 more | covered (executed) |
| `File.WriteAll(mut self, io: Io, data: []u8): fs.Error!void` | fetch, kvd, pack and 1 more | bigcalc, fetch, kvd and 5 more | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows), bigcalc/enc_seal_ephemeral (linux) and 194 more | covered (executed) |
| `File.Sync(mut self, io: Io): fs.Error!void` | kvd, pack, recovery | bigcalc, chat, kvd and 5 more | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows), bigcalc/enc_seal_ephemeral (linux) and 124 more | covered (executed) |
| `File.SyncData(&self, io: Io): fs.Error!void` | recovery | recovery | orderbook/csv-files (windows), orderbook/json-file (windows), orderbook/csv-files (linux) and 21 more | covered (executed) |
| `File.Writer(mut self, io: Io, buf: mut []u8): Writer from self, buf` | kvd, pack | chat, fm, kvd and 4 more | chat/operator (windows), chat/operator (linux), fm/interrupt (windows) and 99 more | covered (executed) |
| `File.Reader(mut self, io: Io, buf: mut []u8): Reader from self, buf` | fetch, ledger, mgrep and 2 more | bigcalc, fetch, fm and 8 more | bigcalc/bench (windows), bigcalc/encode_base64 (windows), bigcalc/encode_base64url (windows) and 515 more | covered (executed) |
| `File.Close(self, io: Io): fs.Error!void` | cron, fetch, kvd and 4 more | bigcalc, chat, cron and 15 more | bigcalc/bench (windows), bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows) and 705 more | covered (executed) |
| `File.Abandon(self)` | cron, edgecache, fetch and 6 more | bigcalc, chat, cron and 19 more | cron/run-second-instance (windows), cron/run-second-instance (linux), edgecache/certificate (windows) and 223 more | covered (executed) |
| `File.Adopt(p: rt.Passed): File` | - | - | - | exempt (EXEMPT.md line 132) |
| `fs.MakeDir(io: Io, p: str): fs.Error!void` | kvd, pack, procman and 2 more | kvd, pack, procman and 4 more | fm/batch (windows), fm/batch-fail (windows), fm/batch-raw-names (windows) and 131 more | covered (executed) |
| `fs.Stat(io: Io, p: str): fs.Error!Info` | cron, fetch, mgrep and 2 more | cron, fetch, fm and 6 more | cron/run-jobs (windows), cron/run-jobs-16 (windows), cron/run-timeout (windows) and 284 more | covered (executed) |
| `Dir.Open(io: Io, p: str): fs.Error!Dir` | mgrep, pack, procman and 1 more | mgrep, pack, procman and 3 more | fetch/cert-system-roots (linux), fetch/handshake-unknown-root (linux), fetch/tls-unknown-root (linux) and 67 more | covered (executed) |
| `Dir.Next(mut self, a: &Arena, io: Io): fs.Error\|OutOfMemory!?Entry from a` | mgrep, pack, procman and 1 more | mgrep, pack, procman and 3 more | fetch/cert-system-roots (linux), fetch/handshake-unknown-root (linux), fetch/tls-unknown-root (linux) and 65 more | covered (executed) |
| `Dir.Close(self)` | mgrep, pack, procman and 1 more | mgrep, pack, procman and 3 more | fetch/cert-system-roots (linux), fetch/handshake-unknown-root (linux), fetch/tls-unknown-root (linux) and 65 more | covered (executed) |
| `fs.OpenWith(io: Io, p: str, o: Options): fs.Error!File` | cron, fetch, kvd and 1 more | cron, fetch, kvd and 2 more | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 165 more | covered (executed) |
| `fs.OpenPath(io: Io, p: &Path, o: Options): fs.Error!File` | fm | fm | fm/batch-raw-names (windows), fm/batch-raw-names (linux) | covered (executed) |
| `File.Seek(mut self, io: Io, pos: i64, from: Whence): fs.Error!i64` | kvd, recovery | fetch, kvd, recovery | fetch/resume (windows), fetch/resume-range (windows), fetch/resume (linux) and 43 more | covered (executed) |
| `File.Size(&self, io: Io): fs.Error!i64` | fetch, kvd, recovery | fetch, kvd, recovery | fetch/form-upload (windows), fetch/upload (windows), fetch/upload-chunked (windows) and 49 more | covered (executed) |
| `File.Truncate(mut self, io: Io, size: i64): fs.Error!void` | kvd, recovery | fetch, kvd, recovery | fetch/resume-range (windows), fetch/resume-range (linux), kvd/bench (windows) and 31 more | covered (executed) |
| `File.Lock(&self, io: Io, mode: LockMode): fs.Error!void` | cron, kvd, recovery | cron, kvd, recovery | cron/run-second-instance (windows), cron/run-second-instance (linux), kvd/bench (windows) and 31 more | covered (executed) |
| `File.TryLock(&self, io: Io, mode: LockMode): fs.Error!bool` | cron, kvd, recovery | cron, kvd, recovery | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 79 more | covered (executed) |
| `File.Unlock(&self, io: Io): fs.Error!void` | cron, kvd, recovery | cron, kvd, recovery | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 51 more | covered (executed) |
| `fs.Map(io: Io, f: &File, offset: i64, len: int): fs.Error!Mapping` | kvd | kvd | kvd/demo-timeouts (windows), kvd/serve-damaged-snap (windows), kvd/sim (windows) and 19 more | covered (executed) |
| `Mapping.Bytes(&self): []u8 from self` | kvd | kvd | kvd/demo-timeouts (windows), kvd/serve-damaged-snap (windows), kvd/snap-damaged (windows) and 11 more | covered (executed) |
| `Mapping.Unmap(self)` | kvd | kvd | kvd/demo-timeouts (windows), kvd/serve-damaged-snap (windows), kvd/snap-damaged (windows) and 11 more | covered (executed) |
| `fs.Walk(h: &Heap, io: Io, root: str): fs.Error\|OutOfMemory!Walker from h` | fm | fm | fm/batch (windows), fm/batch-raw-names (windows), fm/cp-ok (windows) and 21 more | covered (executed) |
| `Walker.Next(mut self, a: &Arena, io: Io): fs.Error\|OutOfMemory!?WalkEntry from a` | fm | fm | fm/batch (windows), fm/batch-raw-names (windows), fm/cp-ok (windows) and 19 more | covered (executed) |
| `Walker.SkipDir(mut self)` | fm | fm | fm/batch (windows), fm/interrupt (windows), fm/selftest (windows) and 8 more | covered (executed) |
| `Walker.Close(self)` | fm | fm | fm/batch (windows), fm/batch-raw-names (windows), fm/cp-ok (windows) and 19 more | covered (executed) |
| `fs.MakeDirAll(io: Io, p: str): fs.Error!void` | fm | fm, pack | fm/batch (windows), fm/batch-fail (windows), fm/batch-raw-names (windows) and 22 more | covered (executed) |
| `fs.RemoveAll(io: Io, p: str): fs.Error!void` | fm | fm | fm/batch (windows), fm/batch-raw-names (windows), fm/selftest (windows) and 6 more | covered (executed) |
| `fs.Copy(io: Io, src: str, dst: str): fs.Error!i64` | fm | fm | fm/batch (windows), fm/cp-ok (windows), fm/selftest (windows) and 6 more | covered (executed) |
| `fs.CreateTemp(a: &Arena, io: Io, dir: str, prefix: str): fs.Error\|OutOfMemory!(file: File, path: str) from a` | pack | pack | pack/bench (windows), pack/create-budget-fits (windows), pack/create-gzip-stats (windows) and 39 more | covered (executed) |
| `fs.TempDir(a: &Arena, io: Io): fs.Error\|OutOfMemory!str from a` | fm | fm | fm/session (windows), fm/session (linux) | covered (executed) |
| `fs.Symlink(io: Io, target: str, link: str): fs.Error!void` | - | fm | fm/batch-link (linux), fm/session-link (linux) | gap: not executed on x86_64-windows |
| `fs.ReadLink(a: &Arena, io: Io, p: str): fs.Error\|OutOfMemory!str from a` | - | fm | fetch/cert-system-roots (linux), fetch/handshake-unknown-root (linux), fetch/tls-unknown-root (linux) and 2 more | gap: not executed on x86_64-windows |
| `fs.RealPath(a: &Arena, io: Io, p: str): fs.Error\|OutOfMemory!str from a` | - | pack | pack/archive-tar (windows), pack/archive-zip (windows), pack/archive-tar (linux) and 1 more | covered (executed) |
| `fs.StatLink(io: Io, p: str): fs.Error!Info` | fm | fm | fm/batch (windows), fm/batch-raw-names (windows), fm/cp-into-itself (windows) and 29 more | covered (executed) |
| `fs.StatPath(io: Io, p: &Path): fs.Error!Info` | fm | fm | fm/batch-raw-names (windows), fm/batch-raw-names (linux) | covered (executed) |
| `fs.SetModified(io: Io, p: str, t: time.Time): fs.Error!void` | pack | fm, pack | fm/batch (windows), fm/batch-raw-names (windows), fm/batch (linux) and 14 more | covered (executed) |
| `fs.SetPermissions(io: Io, p: str, perm: Permissions): fs.Error!void` | pack | pack | pack/untar-pax-extract (windows), pack/untar-zst-extract (windows), pack/untar-zz-cut-extract (windows) and 5 more | covered (executed) |
| `fs.Cwd(a: &Arena, io: Io): fs.Error\|OutOfMemory!str from a` | fm | fm | fm/pwd (windows), fm/pwd (linux) | covered (executed) |
| `fs.Absolute(a: &Arena, io: Io, p: str): fs.Error\|OutOfMemory!str from a` | fm | fm | fm/batch (windows), fm/cp-into-itself (windows), fm/cp-ok (windows) and 13 more | covered (executed) |
| `fs.Watch(a: &Arena, io: Io, path: str, opts: WatchOptions): fs.Error!Watcher` | - | - | - | gap: no dogfood references it |
| `Watcher.Next(mut self, a: &Arena, io: Io): fs.Error\|OutOfMemory!WatchEvent from a` | - | - | - | gap: no dogfood references it |
| `Watcher.Close(self, io: Io)` | - | - | - | gap: no dogfood references it |
| `struct WatchOptions {` | - | - | - | gap: no dogfood references it |
| `enum WatchKind {` | - | - | - | gap: no dogfood references it |
| `struct WatchEvent {` | - | - | - | gap: no dogfood references it |
| `struct Options {` | cron, kvd | cron, fetch, fm and 1 more | - | covered (referenced) |
| `enum Whence {` | kvd | fetch, kvd, recovery | - | covered (referenced) |
| `enum LockMode {` | cron, kvd | cron, kvd, recovery | - | covered (referenced) |
| `enum Kind {` | fm, pack | fm, mgrep, orderbook and 3 more | - | covered (referenced) |
| `struct Permissions {` | pack | fm, pack | - | covered (referenced) |
| `struct WalkEntry {` | fm | fm | - | covered (referenced) |
| `struct Entry {` | mgrep, pack, procman | mgrep, pack, procman and 2 more | - | covered (referenced) |
| `struct Info {` | fm, mgrep, pack and 1 more | fetch, fm, mgrep and 4 more | - | covered (referenced) |

## std.net

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Os(code: i64)` | kvd | kvd | - | covered (referenced) |
| `error Unsupported` | kvd | fetch, kvd | - | covered (referenced) |
| `error SecureFailed(why: SecureFailure)` | - | fetch | - | covered (referenced) |
| `error StreamReset(code: u64)` | - | - | - | exempt (EXEMPT.md line 73) |
| `error MuxClosed(code: u64, app: bool, peer: bool)` | - | - | - | exempt (EXEMPT.md line 74) |
| `type Error = Refused \| Reset \| AddrInUse \| Unreachable \| InvalidAddress \| Os \| Canceled \| Closed \| time.TimedOut \| Unsupported \| SecureFailed \| StreamReset \| MuxClosed \| OutOfMemory` | kvd | chat, kvd, procman and 1 more | - | covered (referenced) |
| `net.Listen(io: Io, addr: str): net.Error!Listener` | chat, fetch, kvd and 1 more | chat, fetch, kvd and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 277 more | covered (executed) |
| `net.Dial(io: Io, addr: str): net.Error!Stream` | chat, fetch, kvd | chat, fetch, kvd and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 265 more | covered (executed) |
| `Listener.Accept(&self, io: Io): net.Error!Stream` | chat, fetch, kvd | chat, fetch, kvd and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 280 more | covered (executed) |
| `Listener.Port(&self): int` | chat, fetch, kvd and 1 more | chat, fetch, kvd and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 271 more | covered (executed) |
| `Listener.Addr(&self): Addr` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 33 more | gap: executed, but no dogfood's own source references it |
| `Listener.Close(self)` | chat, fetch, kvd and 1 more | chat, fetch, kvd and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 289 more | covered (executed) |
| `Stream.Read(&self, io: Io, buf: mut []u8): net.Error!int` | chat, kvd | chat, kvd, procman | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 47 more | covered (executed) |
| `Stream.Write(&self, io: Io, data: []u8): net.Error!int` | chat, kvd | chat, kvd | chat/slow-consumer (windows), chat/slow-consumer (linux), kvd/bench (windows) and 3 more | covered (executed) |
| `Stream.WriteAll(&self, io: Io, data: []u8): net.Error!void` | chat, kvd | chat, kvd, procman | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 57 more | covered (executed) |
| `Stream.WriteVectored(&self, io: Io, bufs: [][]u8): net.Error!int` | - | - | - | gap: no dogfood references it |
| `Stream.SendFile(&self, io: Io, file: &fs.File, offset: i64, len: i64): net.Error!i64` | - | - | - | gap: no dogfood references it |
| `Stream.Reader(&self, io: Io, buf: mut []u8): Reader from self, buf` | chat, kvd | chat, kvd, procman | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 71 more | covered (executed) |
| `Stream.Writer(&self, io: Io, buf: mut []u8): Writer from self, buf` | chat, kvd | chat, kvd | chat/web (windows), chat/web-many-carriers (windows), chat/web-one-carrier (windows) and 51 more | covered (executed) |
| `Stream.Close(self)` | chat, kvd | chat, kvd, procman | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 97 more | covered (executed) |
| `net.ParseAddr(s: str): net.Error!Addr` | edgecache, kvd, raft | edgecache, kvd, raft | edgecache/bad-address (windows), edgecache/wrong-ip (windows), edgecache/bad-address (linux) and 63 more | covered (executed) |
| `net.Resolve(a: &Arena, io: Io, host: str): net.Error\|OutOfMemory!List[Addr] from a` | kvd, raft | kvd, raft | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 185 more | covered (executed) |
| `Addr.Format(&self, w: mut Writer): WriteError!void` | kvd, raft | kvd, notes, raft | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 241 more | covered (executed) |
| `net.Bind(io: Io, addr: str): net.Error!Datagram` | raft | raft | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 61 more | covered (executed) |
| `Datagram.Send(&self, io: Io, data: []u8, to: Addr): net.Error!void` | raft | raft | raft/bench (windows), raft/crash-seeds (windows), raft/crash-verbose (windows) and 39 more | covered (executed) |
| `Datagram.Recv(&self, io: Io, buf: mut []u8): net.Error!(n: int, peer: Addr)` | raft | raft | raft/bench (windows), raft/crash-seeds (windows), raft/crash-verbose (windows) and 39 more | covered (executed) |
| `Datagram.Connect(&self, io: Io, to: Addr): net.Error!void` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 85) |
| `Datagram.LocalAddr(&self): Addr` | - | - | - | exempt (EXEMPT.md line 86) |
| `Datagram.SetBuffers(&self, recv: int, send: int): net.Error!void` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 17 more | exempt (reference; executed) (EXEMPT.md line 87) |
| `Datagram.SetDontFragment(&self): net.Error!void` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 17 more | exempt (reference; executed) (EXEMPT.md line 97) |
| `Datagram.DontFragment(&self): net.Error!bool` | - | - | - | exempt (EXEMPT.md line 98) |
| `Datagram.Share(self): SharedDatagram` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 17 more | exempt (reference; executed) (EXEMPT.md line 88) |
| `Datagram.Port(&self): int` | raft | raft | raft/bench (windows), raft/crash-seeds (windows), raft/crash-verbose (windows) and 41 more | covered (executed) |
| `Datagram.Close(self)` | raft | raft | raft/bench (windows), raft/crash-seeds (windows), raft/crash-verbose (windows) and 41 more | covered (executed) |
| `SharedDatagram.Send(&self, io: Io, data: []u8, to: ?Addr): net.Error!void` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 89) |
| `SharedDatagram.SendBatch(&self, io: Io, buf: []u8, seg: int, to: ?Addr): net.Error!void` | - | - | fetch/h3-fallback (windows), fetch/sim-h3-loss (windows), fetch/sim-h3-loss (linux) | exempt (reference; executed) (EXEMPT.md line 90) |
| `SharedDatagram.Recv(&self, io: Io, buf: mut []u8): net.Error!(n: int, peer: Addr)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 17 more | exempt (reference; executed) (EXEMPT.md line 91) |
| `SharedDatagram.TryRecv(&self, io: Io, buf: mut []u8): net.Error!?(n: int, peer: Addr)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 92) |
| `SharedDatagram.Port(&self): int` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 9 more | exempt (reference; executed) (EXEMPT.md line 93) |
| `SharedDatagram.LocalAddr(&self): Addr` | - | - | - | exempt (EXEMPT.md line 94) |
| `SharedDatagram.Close(self)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 17 more | exempt (reference; executed) (EXEMPT.md line 95) |
| `Stream.SetNoDelay(&self, on: bool): net.Error!void` | kvd | kvd | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 59 more | covered (executed) |
| `Stream.SetKeepAlive(&self, idle: ?time.Duration): net.Error!void` | kvd | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 15 more | covered (executed) |
| `Stream.SetBuffers(&self, recv: int, send: int): net.Error!void` | - | - | - | exempt (EXEMPT.md line 99) |
| `Stream.Shutdown(&self, io: Io, how: Shutdown): net.Error!void` | chat | chat | chat/record-close (windows), chat/web (windows), chat/web-many-carriers (windows) and 5 more | covered (executed) |
| `Stream.LocalAddr(&self): Addr` | - | chat | chat/record-close (windows), chat/record-idle (windows), chat/record-close (linux) and 1 more | covered (executed) |
| `Stream.PeerAddr(&self): Addr` | - | chat | chat/record-close (windows), chat/record-idle (windows), chat/record-close (linux) and 1 more | covered (executed) |
| `Stream.Conn(self): Conn` | chat, fetch | chat, fetch | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 229 more | covered (executed) |
| `net.ListenWith(io: Io, addr: str, o: ListenOptions): net.Error!Listener` | kvd | kvd | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-admin-bad (windows) and 13 more | covered (executed) |
| `net.ListenUnix(io: Io, path: str): net.Error!Listener` | kvd | kvd | kvd/demo-admin (windows), kvd/demo-admin-bad (windows), kvd/demo-admin (linux) and 1 more | covered (executed) |
| `net.DialUnix(io: Io, path: str): net.Error!Stream` | kvd | kvd | kvd/admin-missing (windows), kvd/demo-admin (windows), kvd/admin-missing (linux) and 1 more | covered (executed) |
| `Stream.SendHandles(&self, io: Io, data: []u8, handles: []Pass): net.Error!void` | - | - | - | exempt (EXEMPT.md line 78) |
| `Stream.RecvHandles(&self, a: &Alloc, io: Io, buf: mut []u8, into: mut HeapList[Passed]): net.Error!int` | - | - | - | exempt (EXEMPT.md line 79) |
| `Passed.Close(self)` | - | - | - | exempt (EXEMPT.md line 80) |
| `Passed.Adopt(p: rt.Passed): Passed` | - | - | - | exempt (EXEMPT.md line 81) |
| `net.WinCurrentPid(): net.Error!u32` | - | - | - | gap: no dogfood references it |
| `net.DuplicateHandle(handle: uint, target_pid: u32): net.Error!uint` | - | - | - | gap: no dogfood references it |
| `net.ListenWinPipe(io: Io, name: str): net.Error!WinPipeListener` | - | - | - | gap: no dogfood references it |
| `net.ListenWinPipeWith(io: Io, name: str, sddl: str): net.Error!WinPipeListener` | - | - | - | gap: no dogfood references it |
| `WinPipeListener.Accept(mut self, io: Io): net.Error!WinPipe` | - | - | - | gap: no dogfood references it |
| `WinPipeListener.Close(self)` | - | - | - | gap: no dogfood references it |
| `net.DialWinPipe(io: Io, name: str): net.Error!WinPipe` | - | - | - | gap: no dogfood references it |
| `WinPipe.PeerPid(&self): u32` | - | - | - | gap: no dogfood references it |
| `WinPipe.Read(mut self, io: Io, buf: mut []u8): net.Error!int` | - | - | - | gap: no dogfood references it |
| `WinPipe.WriteAll(&self, io: Io, data: []u8): net.Error!void` | - | - | - | gap: no dogfood references it |
| `WinPipe.SendHandles(&self, io: Io, data: []u8, handles: []uint): net.Error!void` | - | - | - | gap: no dogfood references it |
| `WinPipe.PushHandles(&self, io: Io, data: []u8, handles: []uint): net.Error!void` | - | - | - | gap: no dogfood references it |
| `WinPipe.TrustPushedHandles(mut self)` | - | - | - | gap: no dogfood references it |
| `WinPipe.RecvHandles(mut self, a: &Alloc, io: Io, buf: mut []u8, into: mut HeapList[uint]): net.Error!int` | - | - | - | gap: no dogfood references it |
| `WinPipe.Close(self)` | - | - | - | gap: no dogfood references it |
| `Conn.Read(&self, io: Io, buf: mut []u8): net.Error!int` | chat | chat | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 229 more | covered (executed) |
| `Conn.WriteAll(&self, io: Io, data: []u8): net.Error!void` | chat | chat | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 229 more | covered (executed) |
| `Conn.WriteVectored(&self, io: Io, bufs: [][]u8): net.Error!int` | - | - | relay/parallel-upload (windows), relay/parallel-upload (linux) | gap: executed, but no dogfood's own source references it |
| `Conn.SendFile(&self, io: Io, file: &fs.File, offset: i64, len: i64): net.Error!i64` | - | - | - | gap: no dogfood references it |
| `Conn.Shutdown(&self, io: Io, how: Shutdown): net.Error!void` | chat | chat | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 65 more | covered (executed) |
| `Conn.Reader(&self, io: Io, buf: mut []u8): Reader from self, buf` | fetch | fetch | fetch/bad-url (windows), fetch/bench (windows), fetch/cookies (windows) and 103 more | covered (executed) |
| `Conn.Writer(&self, io: Io, buf: mut []u8): Writer from self, buf` | chat, fetch | chat, fetch | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 169 more | covered (executed) |
| `Conn.PeerAddr(&self): ?Addr` | chat | chat | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 103 more | covered (executed) |
| `Conn.SetBuffers(&self, recv: int, send: int): net.Error!void` | - | - | - | gap: no dogfood references it |
| `Conn.Close(self, io: Io): net.Error!void` | chat, fetch | chat, fetch | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 209 more | covered (executed) |
| `Conn.Abandon(self)` | chat, fetch | chat, fetch | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 229 more | covered (executed) |
| `net.NewConn[T: Transport + Send + Share](h: &Heap, t: T): OutOfMemory!Conn from h, t` | chat | chat | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 13 more | covered (executed) |
| `net.ReserveConn[T: Transport + Send + Share](h: &Heap): OutOfMemory!ConnSlot[T] from h` | chat | chat | chat/record-close (windows), chat/record-idle (windows), chat/web (windows) and 49 more | covered (executed) |
| `ConnSlot[T].Fill(self, t: T): Conn from self, t` | chat | chat | chat/record-close (windows), chat/record-idle (windows), chat/web (windows) and 17 more | covered (executed) |
| `net.FillBufferedConn[T: Transport + BufferedTransport + Send + Share](slot: ConnSlot[T], t: T): Conn from slot, t` | - | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 21 more | gap: executed, but no dogfood's own source references it |
| `ConnSlot[T].Free(self, a: &Alloc)` | chat | chat | chat/record-close (windows), chat/record-idle (windows), chat/record-close (linux) and 11 more | covered (executed) |
| `interface BufferedTransport {` | - | - | - | gap: no dogfood references it |
| `interface Transport {` | chat | chat | - | covered (referenced) |
| `Secure.Of[T: Share](c: core.ErasedCall): Secure from c` | - | - | - | exempt (EXEMPT.md line 75) |
| `Secure.OfAlpn[T: Share](c: core.TypedCall[fn(&T, h: &Heap into conn, io: Io, conn: Conn, host: str): net.Error!Conn from h, conn], n: core.TypedCall[fn(&T, h: &Heap into conn, io: Io, conn: Conn, host: str, offer: []str): net.Error!(conn: Conn, chosen: int) from h, conn]): Secure from c, n` | - | - | - | gap: exempt from reference only, and not executed by any case (EXEMPT.md line 76) |
| `Secure.Connect(&self, h: &Heap into conn, io: Io, conn: Conn, host: str): net.Error!Conn from h, conn` | fetch | fetch | fetch/handshake (windows), fetch/tls (windows), fetch/tls-expired (windows) and 15 more | covered (executed) |
| `Secure.Negotiate(&self, h: &Heap into conn, io: Io, conn: Conn, host: str, offer: []str): net.Error!(conn: Conn, chosen: int) from h, conn` | - | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 77) |
| `MuxStream.Id(&self): i64` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 100) |
| `Mux.Open(&self, io: Io, uni: bool, wait: bool): net.Error!?MuxStream` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 101) |
| `Mux.Accept(&self, io: Io, uni: bool, wait: bool): net.Error!?MuxStream` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 102) |
| `Mux.Read(&self, io: Io, s: &MuxStream, buf: mut []u8, wait: bool): net.Error!?int` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 103) |
| `Mux.Write(&self, io: Io, s: &MuxStream, data: []u8, fin: bool): net.Error!void` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 104) |
| `Mux.Credit(&self, s: &MuxStream, total: i64)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 105) |
| `Mux.Wait(&self, io: Io, ids: []i64, incoming: bool): net.Error!MuxReady` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 106) |
| `Mux.Reset(&self, s: &MuxStream, code: u64)` | - | - | - | exempt (EXEMPT.md line 107) |
| `Mux.Stop(&self, s: &MuxStream, code: u64)` | - | - | - | exempt (EXEMPT.md line 108) |
| `Mux.Release(&self, s: MuxStream)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 109) |
| `Mux.Limits(&self): MuxLimits` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 110) |
| `Mux.Usable(&self, io: Io): bool` | - | - | fetch/h3-parallel-16 (windows), fetch/h3-parallel-16 (linux) | gap: executed, but no dogfood's own source references it |
| `Mux.PeerAddr(&self): ?Addr` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | gap: executed, but no dogfood's own source references it |
| `Mux.Close(self, io: Io, code: u64): net.Error!void` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 111) |
| `Mux.Abandon(self)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | gap: executed, but no dogfood's own source references it |
| `MuxListener.Run(&self, io: Io): net.Error!void` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 116) |
| `MuxListener.Accept(&self, io: Io): net.Error!Mux` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 117) |
| `MuxListener.Port(&self): int` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 9 more | exempt (reference; executed) (EXEMPT.md line 118) |
| `MuxListener.Close(self)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 119) |
| `MuxDialer.Dial(&self, h: &Heap, io: Io, to: Addr, host: str, alpn: str): net.Error!Mux from h` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 120) |
| `MuxServer.Listen(&self, h: &Heap, io: Io, addr: str, alpn: str): net.Error!MuxListener from h, self` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 121) |
| `Mux.Of[T: MuxEngine + Send + Share](h: &Heap, b: core.SealedBox): Mux from h, b` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-hello (windows) and 13 more | exempt (reference; executed) (EXEMPT.md line 125) |
| `MuxListener.Of[T: MuxListening + Send + Share](h: &Heap, b: core.SealedBox): MuxListener from h, b` | - | - | - | gap: exempt from reference only, and not executed by any case (EXEMPT.md line 126) |
| `MuxDialer.Of[T: Share](c: core.ErasedCall): MuxDialer from c` | - | - | - | gap: exempt from reference only, and not executed by any case (EXEMPT.md line 127) |
| `MuxServer.Of[T: Share](c: core.ErasedCall): MuxServer from c` | - | - | - | gap: exempt from reference only, and not executed by any case (EXEMPT.md line 128) |
| `enum MuxReady {` | - | - | - | exempt (EXEMPT.md line 112) |
| `struct MuxLimits {` | - | - | - | exempt (EXEMPT.md line 113) |
| `linear struct MuxStream {` | - | - | - | exempt (EXEMPT.md line 114) |
| `linear view struct Mux {` | - | - | - | exempt (EXEMPT.md line 115) |
| `linear view struct MuxListener {` | - | - | - | exempt (EXEMPT.md line 122) |
| `plain view struct MuxDialer {` | - | - | - | exempt (EXEMPT.md line 123) |
| `plain view struct MuxServer {` | - | - | - | exempt (EXEMPT.md line 124) |
| `linear struct SharedDatagram {` | - | - | - | exempt (EXEMPT.md line 96) |
| `struct ListenOptions {` | kvd | kvd | - | covered (referenced) |
| `enum Shutdown {` | - | chat | - | covered (referenced) |
| `enum Pass {` | - | - | - | exempt (EXEMPT.md line 82) |
| `enum Passed {` | - | - | - | exempt (EXEMPT.md line 83) |
| `enum SecureFailure {` | fetch | fetch | - | covered (referenced) |
| `struct Addr {` | kvd, raft | chat, edgecache, fetch and 2 more | - | covered (referenced) |

## std.proc

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `proc.WaitSignal(io: Io, s: Signal): Canceled!void` | cron, kvd, procman and 1 more | chat, cron, kvd and 3 more | cron/run-detach (windows), cron/run-interrupt (windows), cron/run-jobs (windows) and 72 more | covered (executed) |
| `proc.Exit(code: int): never` | edgecache, fetch, procman and 1 more | edgecache, fetch, fm and 3 more | edgecache/bad-address (windows), edgecache/cleartext (windows), edgecache/early (windows) and 444 more | covered (executed) |
| `enum Signal {` | cron, kvd, procman | chat, cron, kvd and 3 more | - | covered (referenced) |
| `enum StdStream {` | procman | - | - | gap: no dogfood references it |
| `error NotFound` | procman | procman | - | covered (referenced) |
| `error Denied` | procman | procman | - | covered (referenced) |
| `error TooLarge` | procman | procman | - | covered (referenced) |
| `error Os(code: i64)` | procman | procman | - | covered (referenced) |
| `error Unsupported` | procman | procman | - | covered (referenced) |
| `type Error = NotFound \| Denied \| TooLarge \| Os \| Canceled \| OutOfMemory \| Unsupported` | procman | chat, fm, procman | - | covered (referenced) |
| `proc.Run(a: &Arena, io: Io, args: []str, input: []u8, limit: int): proc.Error!Output from a` | procman | procman | procman/bench (windows), procman/run-crash (windows), procman/run-fail (windows) and 40 more | covered (executed) |
| `proc.Executable(a: &Arena, io: Io): proc.Error!str from a` | procman | - | - | gap: no dogfood references it |
| `proc.Supervise[E](sys: &System, workers: int, l: &net.Listener, const worker: fn(&System, &net.Listener): E!void): E\|proc.Error!void` | procman | procman | procman/status-pool (windows), procman/status-pool-carriers (windows), procman/status-pool (linux) and 1 more | covered (executed) |
| `proc.IsWorker(sys: &System): bool` | procman | procman | procman/bench (windows), procman/procfile-missing (windows), procman/start-binary (windows) and 38 more | covered (executed) |
| `proc.Pipe(io: Io): proc.Error!(r: PipeReader, w: PipeWriter)` | chat, cron, procman | chat, cron | chat/web-h2 (windows), chat/web-h2 (linux), cron/run-jobs (windows) and 3 more | covered (executed) |
| `PipeReader.Read(&self, io: Io, buf: mut []u8): proc.Error!int` | chat, cron, procman | chat, cron | chat/web-h2 (windows), chat/web-h2 (linux), cron/run-interrupt (windows) and 11 more | covered (executed) |
| `PipeReader.Reader(&self, io: Io, buf: mut []u8): Reader from self, buf` | cron, procman | cron | cron/run-interrupt (windows), cron/run-jobs (windows), cron/run-jobs-16 (windows) and 9 more | covered (executed) |
| `PipeReader.Close(self)` | chat, cron, procman | chat, cron, fm | chat/web-h2 (windows), chat/web-h2 (linux), cron/run-interrupt (windows) and 11 more | covered (executed) |
| `PipeWriter.WriteAll(&self, io: Io, data: []u8): proc.Error!void` | cron, procman | cron | chat/web-h2 (windows), chat/web-h2 (linux), cron/run-jobs (windows) and 3 more | covered (executed) |
| `PipeWriter.Writer(&self, io: Io, buf: mut []u8): Writer from self, buf` | chat, cron, procman | chat, cron | chat/web-h2 (windows), chat/web-h2 (linux), cron/run-jobs (windows) and 3 more | covered (executed) |
| `PipeWriter.Close(self)` | chat, cron, procman | chat, cron, fm | chat/web-h2 (windows), chat/web-h2 (linux), cron/run-jobs (windows) and 3 more | covered (executed) |
| `proc.Spawn(a: &Arena, io: Io, c: &Command): proc.Error!(child: Child, stdin: ?PipeWriter, stdout: ?PipeReader, stderr: ?PipeReader)` | cron, procman | cron, fm | cron/run-detach (windows), cron/run-interrupt (windows), cron/run-jobs (windows) and 58 more | covered (executed) |
| `proc.Inherited(a: &Alloc, io: Io, into: mut HeapList[net.Passed]): proc.Error!int` | procman | - | - | exempt (EXEMPT.md line 136) |
| `Child.Wait(self, io: Io): proc.Error!Status` | cron, procman | cron, fm | cron/run-detach (windows), cron/run-interrupt (windows), cron/run-jobs (windows) and 15 more | covered (executed) |
| `Child.Signal(&self, s: Signal): proc.Error!void` | cron, procman | cron | cron/run-interrupt (windows), cron/run-interrupt (linux) | covered (executed) |
| `Child.Kill(&self): proc.Error!void` | cron, procman | cron | cron/run-interrupt (windows), cron/run-timeout (windows), cron/run-timeout (linux) | covered (executed) |
| `Child.Pid(&self): i64` | cron, procman | cron | cron/run-detach (windows), cron/run-interrupt (windows), cron/run-jobs (windows) and 11 more | covered (executed) |
| `Child.Detach(self)` | cron, procman | cron, fm | cron/run-detach (windows), cron/run-detach (linux) | covered (executed) |
| `StdStream.Write(self, io: Io, data: []u8): WriteError!void` | procman | - | - | gap: no dogfood references it |
| `StdStream.Line(self, io: Io, text: str): WriteError\|OutOfMemory!void` | procman | - | - | gap: no dogfood references it |
| `Pty.Open(io: Io, cols: int, rows: int): proc.Error!Pty` | fm, procman | fm | fm/session (windows), fm/shell-input (windows), fm/session (linux) and 1 more | covered (executed) |
| `Pty.Resize(&self, io: Io, cols: int, rows: int): proc.Error!void` | fm, procman | fm | fm/shell-input (windows), fm/shell-input (linux) | covered (executed) |
| `Pty.Read(&self, io: Io, buf: mut []u8): proc.Error!int` | fm, procman | fm | fm/session (windows), fm/shell-input (windows), fm/session (linux) and 1 more | covered (executed) |
| `Pty.WriteAll(&self, io: Io, data: []u8): proc.Error!void` | fm, procman | fm | fm/shell-input (windows), fm/shell-input (linux) | covered (executed) |
| `Pty.Close(self)` | fm, procman | fm | fm/session (windows), fm/shell-input (windows), fm/session (linux) and 1 more | covered (executed) |
| `struct Command {` | cron, fm, procman | cron, fm | - | covered (referenced) |
| `enum Pass {` | procman | - | - | exempt (EXEMPT.md line 137) |
| `enum Env {` | cron, procman | cron | - | covered (referenced) |
| `enum Stdio {` | cron, procman | cron | - | covered (referenced) |
| `struct Status {` | cron, procman | cron, fm | - | covered (referenced) |
| `struct Output {` | procman | procman | - | covered (referenced) |

## std.sync

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `Shared[T].New(h: &Heap, x: T): OutOfMemory!Shared[T] from h, x` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 83 more | covered (executed) |
| `Shared[T].Clone(&self): Shared[T] from self.ptr` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 77 more | covered (executed) |
| `Shared[T].Ref(&self): &T` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 77 more | covered (executed) |
| `Shared[T].Free(self, h: &Heap)` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 83 more | covered (executed) |
| `linear view struct SpinQueue[T: Send] {` | chat | - | - | gap: no dogfood references it |
| `SpinQueue[T].New(h: &Heap): OutOfMemory!SpinQueue[T]` | chat | - | - | gap: no dogfood references it |
| `SpinQueue[T].Push(&self, item: T into self): OutOfMemory!void` | chat | - | - | gap: no dogfood references it |
| `SpinQueue[T].Pop(&self): ?T` | chat | - | - | gap: no dogfood references it |
| `SpinQueue[T].Len(&self): int` | chat | - | - | gap: no dogfood references it |
| `SpinQueue[T].IsEmpty(&self): bool` | chat | - | - | gap: no dogfood references it |
| `SpinQueue[T].CloseEach(self, const release: fn(T))` | chat | - | - | gap: no dogfood references it |
| `SpinQueue[T].Close(self)` | chat | - | - | gap: no dogfood references it |
| `Mutex[T].New(x: T): Mutex[T]` | chat, cron, kvd and 2 more | chat, cron, kvd and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 443 more | covered (executed) |
| `Mutex[T].Lock(&self, io: Io): Canceled!Guard[T]` | chat, cron, kvd and 2 more | chat, cron, kvd and 5 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 421 more | covered (executed) |
| `Mutex[T].Into(self): T` | chat, cron, kvd | chat, cron, kvd and 1 more | - | gap: referenced, not executed by any case |
| `Guard[T].Ref(&self): &T` | chat, kvd, mgrep | chat, kvd, mgrep and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 325 more | covered (executed) |
| `Guard[T].Mut(mut self): mut T` | chat, cron, kvd and 1 more | chat, cron, kvd and 4 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 367 more | covered (executed) |
| `Guard[T].Store(mut self, x: T into self)` | chat, kvd | chat, kvd | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 33 more | covered (executed) |
| `Guard[T].Unlock(self)` | chat, cron, kvd and 1 more | chat, cron, kvd and 5 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 421 more | covered (executed) |
| `Chan[T].New(a: &Alloc, capacity: int): OutOfMemory!Chan[T]` | chat, mgrep, recovery | chat, kvd, mgrep and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 272 more | covered (executed) |
| `Chan[T].Send(&self, io: Io, x: T into self): Canceled\|Closed!void` | chat, mgrep, recovery | chat, kvd, mgrep and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 200 more | covered (executed) |
| `Chan[T].TrySend(&self, x: T into self): Closed!?T` | chat | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 31 more | gap: executed, but no dogfood's own source references it |
| `Chan[T].Recv(&self, io: Io): Canceled\|Closed!T` | chat, mgrep, recovery | chat, kvd, mgrep and 4 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 232 more | covered (executed) |
| `Chan[T].Close(&self)` | chat, mgrep, recovery | chat, kvd, mgrep and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 222 more | covered (executed) |
| `Chan[T].Free(self, a: &Alloc)` | chat, mgrep, recovery | chat, kvd, mgrep and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 270 more | covered (executed) |
| `Chan[T].FreeEmpty(self, a: &Alloc)` | chat | chat | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 89 more | covered (executed) |
| `Chan[T].FreeEach(self, a: &Alloc, const release: fn(T))` | chat | chat | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 55 more | covered (executed) |
| `RwLock[T].New(x: T): RwLock[T]` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 81 more | covered (executed) |
| `RwLock[T].Lock(&self, io: Io): Canceled!Guard[T]` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 79 more | covered (executed) |
| `RwLock[T].LockRead(&self, io: Io): Canceled!ReadGuard[T]` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 75 more | covered (executed) |
| `RwLock[T].Into(self): T` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 79 more | covered (executed) |
| `ReadGuard[T].Ref(&self): &T` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 73 more | covered (executed) |
| `ReadGuard[T].Unlock(self)` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 75 more | covered (executed) |
| `sync.Select[R: Fields[Selectable] + Plain](io: Io, chans: R): Canceled!int` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 59 more | covered (executed) |
| `Semaphore.New(permits: int): Semaphore` | chat, mgrep, recovery and 1 more | chat, mgrep, recovery and 2 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 213 more | covered (executed) |
| `Semaphore.AcquirePermit(&self, io: Io, n: int): Canceled!Permit from self` | chat, recovery, relay | recovery, relay | recovery/cancel (windows), recovery/capacity (windows), recovery/workers (windows) and 21 more | covered (executed) |
| `Semaphore.TryAcquirePermit(&self, n: int): ?Permit from self` | chat, recovery | recovery, test: relay | recovery/cancel (windows), recovery/capacity (windows), recovery/workers (windows) and 3 more | covered (executed) |
| `Permit.Release(self)` | chat, recovery, relay | recovery, relay, test: relay | recovery/cancel (windows), recovery/capacity (windows), recovery/workers (windows) and 21 more | covered (executed) |
| `Semaphore.Acquire(&self, io: Io, n: int): Canceled!void` | chat, mgrep | chat, mgrep | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 139 more | covered (executed) |
| `Semaphore.TryAcquire(&self, n: int): bool` | chat, mgrep | chat, mgrep, test: mgrep and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 151 more | covered (executed) |
| `Semaphore.Release(&self, n: int)` | chat, mgrep | chat, mgrep, test: mgrep | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 202 more | covered (executed) |
| `Notify.New(): Notify` | chat, kvd, mgrep | chat, kvd, mgrep | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 347 more | covered (executed) |
| `Notify.NotifyOne(&self)` | chat, kvd, mgrep | chat, kvd, mgrep | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 199 more | covered (executed) |
| `Notify.NotifyAll(&self)` | chat, kvd | chat, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 123 more | covered (executed) |
| `Notify.Wait(&self, io: Io): Canceled!void` | chat, kvd, mgrep | chat, kvd, mgrep and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 201 more | covered (executed) |
| `Barrier.New(n: int): Barrier` | chat, raft | chat, kvd, raft and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 115 more | covered (executed) |
| `Barrier.Wait(&self, io: Io): Canceled!bool` | chat, raft | chat, kvd, raft and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 77 more | covered (executed) |
| `Once[T].New(): Once[T]` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 97 more | covered (executed) |
| `Once[T].Get(&self, io: Io, const init: fn(): T): Canceled!&T from self` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 57 more | covered (executed) |
| `Once[T].Into(self): ?T` | chat, raft | chat, raft | - | gap: referenced, not executed by any case |
| `interface Selectable {` | chat | chat, test: mgrep | - | covered (referenced) |

## std.atomic

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `AtomicInt.New(n: i64): AtomicInt` | chat, fetch, kernel and 3 more | chat, fetch, kernel and 5 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 142 more | covered (executed) |
| `AtomicInt.Add(&self, n: i64): i64` | chat, kernel, kvd and 2 more | chat, kernel, kvd and 3 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 134 more | covered (executed) |
| `AtomicInt.Load(&self): i64` | chat, fetch, kernel and 3 more | chat, fetch, kernel and 4 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 111 more | covered (executed) |
| `AtomicInt.Store(&self, n: i64)` | chat, fetch, kvd and 1 more | chat, fetch, kvd and 1 more | chat/drill (windows), chat/drill (linux), fetch/deny-loopback (windows) and 29 more | covered (executed) |
| `AtomicBool.New(b: bool): AtomicBool` | chat, kernel | chat, fm, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 61 more | covered (executed) |
| `AtomicBool.Load(&self): bool` | chat, kernel | chat, fm, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 59 more | covered (executed) |
| `AtomicBool.Store(&self, b: bool)` | chat, kernel | chat, fm, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 61 more | covered (executed) |
| `AtomicBool.Swap(&self, b: bool): bool` | chat | chat | chat/slow-consumer (windows), chat/web (windows), chat/web-errors (windows) and 15 more | covered (executed) |
| `Atomic[T].New(x: T): Atomic[T]` | chat, kernel, raft | chat, kernel, procman and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 154 more | covered (executed) |
| `Atomic[T].Load(&self, const o: Order): T requires o.CanLoad()` | chat, kernel, raft | chat, kernel, procman and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 146 more | covered (executed) |
| `Atomic[T].Store(&self, x: T, const o: Order) requires o.CanStore()` | chat, kernel, raft | chat, kernel, raft | chat/drill (windows), chat/web (windows), chat/web-errors (windows) and 69 more | covered (executed) |
| `Atomic[T].Swap(&self, x: T, const o: Order): T requires o.CanModify()` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 97 more | covered (executed) |
| `Atomic[T].CompareExchange(&self, old: T, new: T, const success: Order, const failure: Order): (ok: bool, value: T) requires success.CanModify() requires failure.CanLoad() && failure.CanModify()` | chat, raft | chat, procman, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 132 more | covered (executed) |
| `Atomic[T].CompareExchangeWeak(&self, old: T, new: T, const success: Order, const failure: Order): (ok: bool, value: T) requires success.CanModify() requires failure.CanLoad() && failure.CanModify()` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 93 more | covered (executed) |
| `Atomic[T].FetchAdd(&self, x: T, const o: Order): T requires o.CanModify()` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 101 more | covered (executed) |
| `Atomic[T].FetchSub(&self, x: T, const o: Order): T requires o.CanModify()` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 63 more | covered (executed) |
| `Atomic[T].FetchAnd(&self, x: T, const o: Order): T requires o.CanModify()` | chat, raft | chat, raft | chat/drill (windows), chat/drill (linux), raft/bench (windows) and 45 more | covered (executed) |
| `Atomic[T].FetchOr(&self, x: T, const o: Order): T requires o.CanModify()` | chat, raft | chat, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 97 more | covered (executed) |
| `Atomic[T].FetchXor(&self, x: T, const o: Order): T requires o.CanModify()` | chat, raft | chat, raft | chat/drill (windows), chat/drill (linux), raft/bench (windows) and 41 more | covered (executed) |
| `Atomic[T].Wait(&self, io: Io, expected: T): Canceled!void requires SizeOf[T]() == 4` | chat | - | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | gap: executed, but no dogfood's own source references it |
| `Atomic[T].Wake(&self, all: bool) requires SizeOf[T]() == 4` | chat | - | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | gap: executed, but no dogfood's own source references it |
| `Atomic128.New(lo: u64, hi: u64): Atomic128` | chat | - | - | gap: no dogfood references it |
| `Atomic128.Load(&self, const o: Order): (lo: u64, hi: u64) requires o.CanLoad()` | chat | - | - | gap: no dogfood references it |
| `Atomic128.Store(&self, lo: u64, hi: u64, const o: Order) requires o.CanStore()` | chat | - | - | gap: no dogfood references it |
| `Atomic128.Swap(&self, lo: u64, hi: u64, const o: Order): (lo: u64, hi: u64) requires o.CanModify()` | chat | - | - | gap: no dogfood references it |
| `Atomic128.CompareExchange(&self, old_lo: u64, old_hi: u64, new_lo: u64, new_hi: u64, const success: Order, const failure: Order): (ok: bool, lo: u64, hi: u64) requires success.CanModify() requires failure.CanLoad() && failure.CanModify()` | chat | - | - | gap: no dogfood references it |
| `Spin[T].New(x: T): Spin[T]` | chat, kernel | chat, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 61 more | covered (executed) |
| `Spin[T].Lock(&self): SpinGuard[T]` | chat, kernel | chat, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 45 more | covered (executed) |
| `Spin[T].Into(self): T` | chat, kernel | chat, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 57 more | covered (executed) |
| `SpinGuard[T].Ref(&self): &T` | chat, kernel | chat, kernel | chat/bench (windows), chat/drill (windows), chat/shutdown-connected (windows) and 7 more | covered (executed) |
| `SpinGuard[T].Mut(mut self): mut T` | chat, kernel | chat, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 45 more | covered (executed) |
| `SpinGuard[T].Store(mut self, x: T into self)` | chat, kernel | chat, kernel | chat/drill (windows), chat/drill (linux) | covered (executed) |
| `SpinGuard[T].Unlock(self)` | chat, kernel | chat, kernel | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 45 more | covered (executed) |
| `const Relaxed: Order = Order(v: 0)` | chat, kernel, raft | chat, kernel, raft | - | covered (referenced) |
| `const Acquire: Order = Order(v: 1)` | chat, kernel, raft | chat, kernel, raft | - | covered (referenced) |
| `const Release: Order = Order(v: 2)` | chat, kernel, raft | chat, kernel, raft | - | covered (referenced) |
| `const AcqRel: Order = Order(v: 3)` | chat, raft | chat, raft | - | covered (referenced) |
| `const SeqCst: Order = Order(v: 4)` | chat, raft | chat, procman, raft | - | covered (referenced) |
| `Order.CanLoad(self): bool` | chat, raft | chat, raft | chat/drill (windows), chat/drill (linux) | covered (executed) |
| `Order.CanStore(self): bool` | chat, raft | chat, raft | chat/drill (windows), chat/drill (linux) | covered (executed) |
| `Order.CanFence(self): bool` | chat, raft | chat, raft | chat/drill (windows), chat/drill (linux) | covered (executed) |
| `Order.CanModify(self): bool` | chat | - | - | gap: no dogfood references it |
| `atomic.Fence(const o: Order) requires o.CanFence()` | chat, kernel, raft | chat, kernel, raft | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 99 more | covered (executed) |
| `const Unordered: Order = Order(v: 5)` | chat | - | - | gap: no dogfood references it |
| `atomic.Pause()` | chat | - | - | gap: no dogfood references it |
| `view struct SharedBytes {` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FromMut(buf: mut []u8): SharedBytes from buf` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FromAtomic(buf: []Atomic[u8]): SharedBytes from buf` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Len(&self): int` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Sub(&self, start: int, end: int): SharedBytes from self` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Load8(&self, off: int, const o: Order): u8 requires o.CanLoad()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Store8(&self, off: int, v: u8, const o: Order) requires o.CanStore()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Swap8(&self, off: int, v: u8): u8` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAdd8(&self, off: int, v: u8): u8` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchSub8(&self, off: int, v: u8): u8` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAnd8(&self, off: int, v: u8): u8` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchOr8(&self, off: int, v: u8): u8` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchXor8(&self, off: int, v: u8): u8` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.CompareExchange8(&self, off: int, expected: u8, replacement: u8): (ok: bool, value: u8)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Copy8(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Fill8(&self, dst_off: int, v: u8, count: int)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Load16(&self, off: int, const o: Order): u16 requires o.CanLoad()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Store16(&self, off: int, v: u16, const o: Order) requires o.CanStore()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Swap16(&self, off: int, v: u16): u16` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAdd16(&self, off: int, v: u16): u16` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchSub16(&self, off: int, v: u16): u16` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAnd16(&self, off: int, v: u16): u16` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchOr16(&self, off: int, v: u16): u16` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchXor16(&self, off: int, v: u16): u16` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.CompareExchange16(&self, off: int, expected: u16, replacement: u16): (ok: bool, value: u16)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Copy16(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Fill16(&self, dst_off: int, v: u16, count: int)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Load32(&self, off: int, const o: Order): u32 requires o.CanLoad()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Store32(&self, off: int, v: u32, const o: Order) requires o.CanStore()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Swap32(&self, off: int, v: u32): u32` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAdd32(&self, off: int, v: u32): u32` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchSub32(&self, off: int, v: u32): u32` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAnd32(&self, off: int, v: u32): u32` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchOr32(&self, off: int, v: u32): u32` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchXor32(&self, off: int, v: u32): u32` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.CompareExchange32(&self, off: int, expected: u32, replacement: u32): (ok: bool, value: u32)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Copy32(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Fill32(&self, dst_off: int, v: u32, count: int)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Load64(&self, off: int, const o: Order): u64 requires o.CanLoad()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Store64(&self, off: int, v: u64, const o: Order) requires o.CanStore()` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Swap64(&self, off: int, v: u64): u64` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAdd64(&self, off: int, v: u64): u64` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchSub64(&self, off: int, v: u64): u64` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchAnd64(&self, off: int, v: u64): u64` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchOr64(&self, off: int, v: u64): u64` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.FetchXor64(&self, off: int, v: u64): u64` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.CompareExchange64(&self, off: int, expected: u64, replacement: u64): (ok: bool, value: u64)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Copy64(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)` | chat | - | - | gap: no dogfood references it |
| `SharedBytes.Fill64(&self, dst_off: int, v: u64, count: int)` | chat | - | - | gap: no dogfood references it |

## std.time

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `time.Seconds(n: i64): Duration` | cron, fetch, kvd and 2 more | chat, cron, fetch and 6 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 402 more | covered (executed) |
| `time.Millis(n: i64): Duration` | cron, kvd, procman and 2 more | bigcalc, chat, cron and 10 more | bigcalc/run_max_time (windows), bigcalc/run_max_time (linux), chat/bad-hex (windows) and 204 more | covered (executed) |
| `Duration.Nanos(self): i64` | cron, fetch, kvd and 3 more | chat, cron, fetch and 6 more | bigcalc/run_max_time (windows), bigcalc/run_max_time (linux), chat/bad-hex (windows) and 517 more | covered (executed) |
| `time.Now(io: Io): Instant` | kvd, procman, raft and 1 more | imgproc, kvd, procman and 3 more | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 526 more | covered (executed) |
| `Instant.Since(self, earlier: Instant): Duration` | kvd, procman, raft and 1 more | imgproc, kvd, procman and 3 more | chat/web (windows), chat/web-h2 (windows), chat/web-many-carriers (windows) and 192 more | covered (executed) |
| `time.Minutes(n: i64): Duration` | cron, procman, raft | cron | cron/zone-berlin (windows), cron/zone-lord-howe (windows), cron/zone-new-york-2007 (windows) and 3 more | covered (executed) |
| `time.Hours(n: i64): Duration` | cron, fetch, procman and 1 more | cron, fetch | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 45 more | covered (executed) |
| `time.Micros(n: i64): Duration` | kvd, procman, raft and 1 more | kvd, recovery | kvd/bench (windows), kvd/bench (linux), recovery/capacity (windows) and 3 more | covered (executed) |
| `time.Nanos(n: i64): Duration` | cron, procman, raft | chat, cron | cron/run-second-instance (windows), cron/run-timeout (windows), cron/run-second-instance (linux) and 19 more | covered (executed) |
| `Duration.Format(&self, w: mut Writer): WriteError!void` | cron, procman, raft | cron | cron/check-zones (windows), cron/run-timeout (windows), cron/check-zones (linux) and 1 more | covered (executed) |
| `time.ParseDuration(s: str): ParseError!Duration` | cron, fetch, procman and 1 more | cron, fetch | cron/check-errors (windows), cron/check-zones (windows), cron/config-next (windows) and 49 more | covered (executed) |
| `time.Wall(io: Io): Time` | cron, fetch, kvd and 2 more | bigcalc, cron, fetch and 1 more | bigcalc/cert_verify_now (windows), bigcalc/cert_verify_now (linux), chat/web-h2 (windows) and 235 more | covered (executed) |
| `time.FromUnix(seconds: i64, nanos: i64): Time` | cron, edgecache, fetch and 4 more | cron, edgecache, fetch and 5 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 433 more | covered (executed) |
| `Time.Unix(self): i64` | fetch, procman, raft | fetch, test: cron | cron/check-errors (windows), cron/run-local-zone (windows), cron/run-log-unwritable (windows) and 28 more | covered (executed) |
| `Time.UnixNanos(self): i64` | cron, kvd, ledger and 2 more | cron, kvd, ledger and 2 more | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_expired (windows), bigcalc/cert_verify_ip (windows) and 188 more | covered (executed) |
| `Time.Add(self, d: Duration): Time` | cron, fetch, procman and 1 more | cron, fetch, test: fetch | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 27 more | covered (executed) |
| `Time.Sub(self, t: Time): Duration` | cron, procman, raft | cron | cron/bench (windows), cron/run-second-instance (windows), cron/run-timeout (windows) and 9 more | covered (executed) |
| `Time.In(self, z: &Zone): Date` | cron, fm, procman and 1 more | cron, fm | cron/bench (windows), cron/config-next (windows), cron/next-autumn (windows) and 47 more | covered (executed) |
| `Time.Format(&self, w: mut Writer): WriteError!void` | cron, kvd, ledger and 2 more | bigcalc, cron, fetch and 3 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_chain (linux) and 81 more | covered (executed) |
| `const MinCivilDay: i64 = -784_353_015_833` | procman, raft | - | - | gap: no dogfood references it |
| `const MaxCivilDay: i64 = 784_351_576_776` | procman, raft | - | - | gap: no dogfood references it |
| `CivilDate.New(year: i32, month: int, day: int): OutOfRange!CivilDate` | cron, procman, raft | cron, test: cron | cron/bench (windows), cron/config-next (windows), cron/next-autumn (windows) and 27 more | covered (executed) |
| `CivilDate.FromDays(days: i64): OutOfRange!CivilDate` | procman, raft | - | pack/archive-zip (windows), pack/archive-zip (linux) | gap: executed, but no dogfood's own source references it |
| `CivilDate.Days(self): i64` | cron, procman, raft | cron | cron/bench (windows), cron/config-next (windows), cron/next-autumn (windows) and 27 more | covered (executed) |
| `CivilDate.Fields(self): (year: i32, month: int, day: int)` | cron, procman, raft | cron | cron/bench (windows), cron/config-next (windows), cron/next-autumn (windows) and 15 more | covered (executed) |
| `CivilDate.Weekday(self): int` | cron, procman, raft | cron | cron/bench (windows), cron/config-next (windows), cron/next-autumn (windows) and 13 more | covered (executed) |
| `CivilDate.DaysInMonth(self): int` | procman, raft | - | - | gap: no dogfood references it |
| `CivilDate.AddDays(self, delta: i64): OutOfRange!CivilDate` | cron, procman, raft | cron | cron/bench (windows), cron/config-next (windows), cron/next-autumn (windows) and 13 more | covered (executed) |
| `Date.Time(self): Time` | cron, procman, raft | cron | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 131 more | covered (executed) |
| `time.FromDate(year: i32, month: int, day: int, hour: int, minute: int, second: int, nanos: int, z: &Zone): time.Error!Time` | procman, raft | - | - | gap: no dogfood references it |
| `Zone.Utc(): Zone` | cron, procman, raft | cron, fm, test: cron | cron/zone-berlin (windows), cron/zone-lord-howe (windows), cron/zone-new-york-2007 (windows) and 10 more | covered (executed) |
| `Zone.Fixed(offset_seconds: i32): Zone` | procman, raft | fm | fm/batch (windows), fm/batch (linux), fm/batch-link (linux) | covered (executed) |
| `Zone.FromTzif(a: &Arena, name: str, data: []u8): time.Error\|OutOfMemory!Zone from a` | cron, procman, raft | cron | cron/bench (windows), cron/check-badzones (windows), cron/check-zones (windows) and 66 more | covered (executed) |
| `Zone.Load(a: &Arena, io: Io, name: str, embedded: ?Database): time.Error\|OutOfMemory!Zone from a` | cron, procman, raft | cron, test: cron | cron/bench (windows), cron/check-badzones (windows), cron/check-zones (windows) and 49 more | covered (executed) |
| `Zone.Local(a: &Arena, io: Io): time.Error\|OutOfMemory!Zone from a` | cron, fm, procman and 1 more | cron, fm | cron/check-errors (windows), cron/run-local-zone (windows), cron/run-log-unwritable (windows) and 35 more | covered (executed) |
| `Zone.OffsetAtSec(&self, unix_sec: i64): i32` | procman, raft | - | - | gap: no dogfood references it |
| `Zone.PeriodAtSec(&self, unix_sec: i64): Period` | cron, procman, raft | cron | cron/bench (windows), cron/config-next (windows), cron/next-spring (windows) and 11 more | covered (executed) |
| `Zone.ResolveSec(&self, local_sec: i64): time.Error!i64` | procman, raft | - | - | gap: no dogfood references it |
| `Zone.ResolveAllSec(&self, local_sec: i64): (count: int, t0: i64, t1: i64)` | cron, procman, raft | cron | cron/bench (windows), cron/config-next (windows), cron/next-autumn (windows) and 13 more | covered (executed) |
| `time.LocalName(a: &Arena, io: Io): ?str from a` | cron, procman, raft | cron | cron/check-errors (windows), cron/run-local-zone (windows), cron/run-log-unwritable (windows) and 3 more | covered (executed) |
| `time.ParseRfc3339(s: str): ParseError!Time` | cron, ledger, procman and 1 more | bigcalc, cron, fm and 2 more | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_expired (windows), bigcalc/cert_verify_ip (windows) and 56 more | covered (executed) |
| `time.ParseHttpDate(s: str): ParseError!Time` | fetch, procman, raft | fetch | fetch/alt-svc (windows), fetch/bad-url (windows), fetch/bench (windows) and 163 more | covered (executed) |
| `time.FormatHttpDate(a: &Arena, t: Time): OutOfMemory!str from a` | fetch, procman, raft | fetch | fetch/range-stale-tag (windows), fetch/range-validator (windows), fetch/time-cond-304 (windows) and 5 more | covered (executed) |
| `error TimedOut` | kvd, procman, raft | chat, fetch, fm and 1 more | - | covered (referenced) |
| `error BadName` | cron, procman, raft | cron | - | covered (referenced) |
| `error BadData` | cron, procman, raft | cron | - | covered (referenced) |
| `error NotFound` | cron, procman, raft | cron | - | covered (referenced) |
| `error NoDatabase` | cron, procman, raft | cron | - | covered (referenced) |
| `error Skipped` | cron, procman, raft | cron | - | covered (referenced) |
| `error Repeated` | cron, procman, raft | cron | - | covered (referenced) |
| `error OutOfRange` | cron, procman, raft | cron | - | covered (referenced) |
| `type Error = BadName \| BadData \| NotFound \| NoDatabase \| Skipped \| Repeated \| OutOfRange \| Canceled` | procman, raft | cron, fm | - | covered (referenced) |
| `struct Date {` | cron, fm, procman and 1 more | cron, fm | - | covered (referenced) |
| `struct Period {` | procman, raft | cron | - | covered (referenced) |
| `const PeriodNoStart: i64 = NoStart` | procman, raft | - | - | gap: no dogfood references it |
| `const PeriodNoEnd: i64 = NoEnd` | procman, raft | - | - | gap: no dogfood references it |
| `struct Database {` | cron, procman, raft | cron | - | covered (referenced) |

## std.mmio

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `mmio.Load[T: Plain](p: *T): T` | kernel | kernel | - | exempt (execution) (EXEMPT.md line 27) |
| `mmio.Store[T: Plain](p: *T, x: T)` | kernel | kernel | - | exempt (execution) (EXEMPT.md line 28) |
| `mmio.Fence()` | kernel | kernel | - | exempt (execution) (EXEMPT.md line 29) |
| `Reg[T].New(addr: uint): Reg[T]` | kernel | kernel | - | exempt (execution) (EXEMPT.md line 30) |
| `Reg[T].Read(&self): T` | kernel | kernel | - | exempt (execution) (EXEMPT.md line 31) |
| `Reg[T].Write(&self, x: T)` | kernel | kernel | - | exempt (execution) (EXEMPT.md line 32) |

## std.math

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `math.AddOverflow[T: Integer](a: T, b: T): (value: T, overflow: bool)` | - | - | - | gap: no dogfood references it |
| `math.SubOverflow[T: Integer](a: T, b: T): (value: T, overflow: bool)` | - | - | - | gap: no dogfood references it |
| `math.MulOverflow[T: Integer](a: T, b: T): (value: T, overflow: bool)` | - | - | - | gap: no dogfood references it |
| `math.WrapI32(x: f64): i32` | - | - | - | gap: no dogfood references it |
| `math.WrapU32(x: f64): u32` | - | - | - | gap: no dogfood references it |
| `math.CastSat[T: Integer](x: f64): T` | - | - | - | gap: no dogfood references it |
| `math.CastSatF32[T: Integer](x: f32): T` | - | - | - | gap: no dogfood references it |
| `math.MulWide(a: u64, b: u64): (hi: u64, lo: u64)` | - | - | - | gap: no dogfood references it |
| `math.DivWide(hi: u64, lo: u64, d: u64): (q: u64, r: u64)` | - | - | - | gap: no dogfood references it |
| `math.AddCarry(x: u64, y: u64, c: u64): (sum: u64, carry: u64)` | - | - | - | gap: no dogfood references it |
| `math.SubBorrow(x: u64, y: u64, b: u64): (diff: u64, borrow: u64)` | - | - | - | gap: no dogfood references it |
| `math.Min[T: Ord + Plain](a: T, b: T): T` | imgproc, mgrep | fetch, imgproc, mgrep and 3 more | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h2-cancel (windows) and 373 more | covered (executed) |
| `math.Max[T: Ord + Plain](a: T, b: T): T` | imgproc | imgproc, raft, tracer and 1 more | imgproc/ascii-pgm-invert (windows), imgproc/ascii-ppm-blur (windows), imgproc/bench (windows) and 307 more | covered (executed) |
| `math.Abs(x: f64): f64` | imgproc | imgproc, tracer | imgproc/ascii-ppm-blur (windows), imgproc/bench (windows), imgproc/carriers-1 (windows) and 113 more | covered (executed) |
| `math.Sqrt(x: f64): f64` | imgproc | imgproc, tracer | imgproc/ascii-ppm-blur (windows), imgproc/bad-kernel (windows), imgproc/bench (windows) and 137 more | covered (executed) |
| `Rng.New(seed: u64): Rng` | raft | imgproc, raft | imgproc/bench (windows), imgproc/proof-budget (windows), imgproc/proof-large (windows) and 51 more | covered (executed) |
| `Rng.FromIo(io: Io): Canceled!Rng` | raft | raft | raft/bench (windows), raft/crash-seeds (windows), raft/crash-verbose (windows) and 41 more | covered (executed) |
| `Rng.U64(mut self): u64` | raft | raft | imgproc/bench (windows), imgproc/proof-budget (windows), imgproc/proof-large (windows) and 51 more | covered (executed) |
| `Rng.Below(mut self, n: u64): u64` | raft | imgproc, raft | imgproc/bench (windows), imgproc/proof-budget (windows), imgproc/proof-large (windows) and 51 more | covered (executed) |
| `Rng.Float(mut self): f64` | raft | raft | raft/bench (windows), raft/crash-seeds (windows), raft/faults (windows) and 29 more | covered (executed) |
| `Rng.Fill(mut self, buf: mut []u8)` | raft | raft | raft/faults (windows), raft/tasks-verbose (windows), raft/faults (linux) and 1 more | covered (executed) |
| `math.Floor(x: f64): f64` | tracer | tracer, test: tracer | tracer/plot-every (windows), tracer/table-f64 (windows), tracer/plot-every (linux) and 1 more | covered (executed) |
| `math.Ceil(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/table-f64 (windows), tracer/plot-every (linux) and 1 more | covered (executed) |
| `math.Round(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/table-f64 (windows), tracer/plot-every (linux) and 1 more | covered (executed) |
| `math.RoundEven(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/table-f64 (windows), tracer/plot-every (linux) and 1 more | covered (executed) |
| `math.RoundToZero(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/table-f64 (windows), tracer/plot-every (linux) and 1 more | covered (executed) |
| `math.Fract(x: f64): f64` | tracer | tracer | tracer/bench (windows), tracer/carriers-1 (windows), tracer/carriers-16 (windows) and 21 more | covered (executed) |
| `math.Mod(x: f64, y: f64): f64` | tracer | tracer | tracer/missing-dir (windows), tracer/plot-ascii (windows), tracer/render-16 (windows) and 7 more | covered (executed) |
| `math.Pow(x: f64, y: f64): f64` | tracer | tracer | tracer/bench (windows), tracer/carriers-1 (windows), tracer/carriers-16 (windows) and 35 more | covered (executed) |
| `math.Exp(x: f64): f64` | tracer | tracer | tracer/plot-f64 (windows), tracer/table-f32 (windows), tracer/table-f64 (windows) and 3 more | covered (executed) |
| `math.Exp2(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Expm1(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Log(x: f64): f64` | tracer | tracer | tracer/plot-nan (windows), tracer/table-f32 (windows), tracer/table-f64 (windows) and 3 more | covered (executed) |
| `math.Log2(x: f64): f64` | tracer | tracer | tracer/table-f32 (windows), tracer/table-f64 (windows), tracer/table-f32 (linux) and 1 more | covered (executed) |
| `math.Log10(x: f64): f64` | tracer | tracer | tracer/plot-ascii (windows), tracer/plot-every (windows), tracer/plot-every-f32 (windows) and 15 more | covered (executed) |
| `math.Log1p(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Sin(x: f64): f64` | tracer | tracer | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 41 more | covered (executed) |
| `math.Cos(x: f64): f64` | tracer | tracer | tracer/bad-face (windows), tracer/bad-grid (windows), tracer/bench (windows) and 31 more | covered (executed) |
| `math.Tan(x: f64): f64` | tracer | tracer | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 33 more | covered (executed) |
| `math.Asin(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Acos(x: f64): f64` | tracer | tracer | tracer/bench (windows), tracer/carriers-1 (windows), tracer/carriers-16 (windows) and 25 more | covered (executed) |
| `math.Atan(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Atan2(y: f64, x: f64): f64` | tracer | tracer | tracer/bench (windows), tracer/carriers-1 (windows), tracer/carriers-16 (windows) and 25 more | covered (executed) |
| `math.Sinh(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Cosh(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Tanh(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Asinh(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Acosh(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Atanh(x: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/plot-every-f32 (windows), tracer/table-f32 (windows) and 5 more | covered (executed) |
| `math.Hypot(x: f64, y: f64): f64` | tracer | tracer | tracer/bad-camera (windows), tracer/bench (windows), tracer/carriers-1 (windows) and 31 more | covered (executed) |
| `math.Cbrt(x: f64): f64` | tracer | tracer | tracer/bench (windows), tracer/carriers-1 (windows), tracer/carriers-16 (windows) and 21 more | covered (executed) |
| `math.Fma(x: f64, y: f64, z: f64): f64` | tracer | tracer | tracer/plot-ascii (windows), tracer/table-f64 (windows), tracer/table-some (windows) and 3 more | covered (executed) |
| `math.CopySign(x: f64, sign: f64): f64` | tracer | tracer | tracer/bench (windows), tracer/carriers-1 (windows), tracer/carriers-16 (windows) and 25 more | covered (executed) |
| `math.FrExp(x: f64): (frac: f64, exp: int)` | tracer | tracer | tracer/plot-every (windows), tracer/table-f64 (windows), tracer/table-some (windows) and 3 more | covered (executed) |
| `math.LdExp(frac: f64, exp: int): f64` | tracer | tracer | tracer/bench (windows), tracer/carriers-1 (windows), tracer/carriers-16 (windows) and 27 more | covered (executed) |
| `math.NextAfter(x: f64, toward: f64): f64` | tracer | tracer | tracer/plot-every (windows), tracer/table-f64 (windows), tracer/plot-every (linux) and 1 more | covered (executed) |
| `math.IsNan(x: f64): bool` | tracer | scene, tracer | scene/bench (windows), scene/check-bad-scene (windows), scene/check-camera (windows) and 47 more | covered (executed) |
| `math.IsInf(x: f64): bool` | tracer | scene, tracer | scene/bench (windows), scene/check-bad-scene (windows), scene/check-camera (windows) and 19 more | covered (executed) |
| `math.IsFinite(x: f64): bool` | tracer | tracer | tracer/bad-camera (windows), tracer/bad-face (windows), tracer/bad-grid (windows) and 61 more | covered (executed) |
| `math.SqrtF32(x: f32): f32` | tracer | tracer | scene/bench (windows), scene/check-bad-scene (windows), scene/check-camera (windows) and 13 more | covered (executed) |
| `math.FloorF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.CeilF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.RoundF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.RoundEvenF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.RoundToZeroF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.FractF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.ModF32(x: f32, y: f32): f32` | tracer | tracer | tracer/table-f32 (windows), tracer/table-f32 (linux) | covered (executed) |
| `math.PowF32(x: f32, y: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.ExpF32(x: f32): f32` | tracer | tracer | tracer/table-f32 (windows), tracer/table-f32 (linux) | covered (executed) |
| `math.Exp2F32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.Expm1F32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.LogF32(x: f32): f32` | tracer | tracer | tracer/table-f32 (windows), tracer/table-f32 (linux) | covered (executed) |
| `math.Log2F32(x: f32): f32` | tracer | tracer | tracer/table-f32 (windows), tracer/table-f32 (linux) | covered (executed) |
| `math.Log10F32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.Log1pF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.SinF32(x: f32): f32` | tracer | scene, tracer | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `math.CosF32(x: f32): f32` | tracer | tracer | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `math.TanF32(x: f32): f32` | tracer | tracer | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `math.AsinF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.AcosF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.AtanF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.Atan2F32(y: f32, x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.SinhF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.CoshF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.TanhF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.AsinhF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.AcoshF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.AtanhF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.HypotF32(x: f32, y: f32): f32` | tracer | tracer | tracer/table-f32 (windows), tracer/table-f32 (linux) | covered (executed) |
| `math.CbrtF32(x: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.FmaF32(x: f32, y: f32, z: f32): f32` | tracer | tracer | tracer/table-f32 (windows), tracer/table-some (windows), tracer/table-f32 (linux) and 1 more | covered (executed) |
| `math.CopySignF32(x: f32, sign: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.FrExpF32(x: f32): (frac: f32, exp: int)` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/table-some (windows) and 3 more | covered (executed) |
| `math.LdExpF32(frac: f32, exp: int): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/table-some (windows) and 3 more | covered (executed) |
| `math.NextAfterF32(x: f32, toward: f32): f32` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.IsNanF32(x: f32): bool` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/table-some (windows) and 3 more | covered (executed) |
| `math.IsInfF32(x: f32): bool` | tracer | tracer | tracer/plot-every-f32 (windows), tracer/table-f32 (windows), tracer/plot-every-f32 (linux) and 1 more | covered (executed) |
| `math.IsFiniteF32(x: f32): bool` | tracer | tracer | scene/bench (windows), scene/check-bad-scene (windows), scene/check-camera (windows) and 15 more | covered (executed) |
| `math.LeadingZeros64(x: u64): int` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 23 more | covered (executed) |
| `math.LeadingZeros32(x: u32): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.LeadingZeros16(x: u16): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.LeadingZeros8(x: u8): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.TrailingZeros64(x: u64): int` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 23 more | covered (executed) |
| `math.TrailingZeros32(x: u32): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.TrailingZeros16(x: u16): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.TrailingZeros8(x: u8): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.OnesCount64(x: u64): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.OnesCount32(x: u32): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.OnesCount16(x: u16): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.OnesCount8(x: u8): int` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.RotateLeft64(x: u64, n: int): u64` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 21 more | covered (executed) |
| `math.RotateLeft32(x: u32, n: int): u32` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 19 more | covered (executed) |
| `math.RotateLeft16(x: u16, n: int): u16` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.RotateLeft8(x: u8, n: int): u8` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.RotateRight64(x: u64, n: int): u64` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.RotateRight32(x: u32, n: int): u32` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 19 more | covered (executed) |
| `math.RotateRight16(x: u16, n: int): u16` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.RotateRight8(x: u8, n: int): u8` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.ReverseBits64(x: u64): u64` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.ReverseBits32(x: u32): u32` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 19 more | covered (executed) |
| `math.ReverseBits16(x: u16): u16` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.ReverseBits8(x: u8): u8` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.ReverseBytes64(x: u64): u64` | tracer | tracer | tracer/bits (windows), tracer/bits (linux) | covered (executed) |
| `math.ReverseBytes32(x: u32): u32` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 19 more | covered (executed) |
| `math.ReverseBytes16(x: u16): u16` | tracer | tracer | tracer/bits (windows), tracer/render-16 (windows), tracer/bits (linux) and 1 more | covered (executed) |
| `math.Gcd(a: u64, b: u64): u64` | tracer | tracer | tracer/bench (windows), tracer/bits (windows), tracer/carriers-1 (windows) and 33 more | covered (executed) |
| `math.CheckedPow(x: i64, n: u32): ?i64` | tracer | tracer | tracer/bad-grid (windows), tracer/bench (windows), tracer/bits (windows) and 25 more | covered (executed) |
| `math.CheckedPowU64(x: u64, n: u32): ?u64` | tracer | tracer | tracer/bad-grid (windows), tracer/bench (windows), tracer/bits (windows) and 25 more | covered (executed) |
| `math.ShortestDigits(x: f64): Digits` | - | - | - | gap: no dogfood references it |
| `math.ShortestDigitsInto(out: mut []u8, x: f64): (len: int, exp: int)` | - | - | - | gap: no dogfood references it |
| `math.ExactDigits(x: f64, n: int, mode: DigitMode): Digits` | - | - | - | gap: no dogfood references it |
| `struct Digits {` | - | - | - | gap: no dogfood references it |
| `enum DigitMode {` | - | - | - | gap: no dogfood references it |
| `interface Integer {` | - | - | - | gap: no dogfood references it |

## std.decimal

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `struct Decimal {` | - | ledger | - | covered (referenced) |
| `enum Rounding {` | - | ledger, orderbook | - | covered (referenced) |
| `error Syntax(offset: int)` | - | - | - | gap: no dogfood references it |
| `error InvalidScale(scale: int)` | - | - | - | gap: no dogfood references it |
| `error Inexact` | - | ledger | - | covered (referenced) |
| `error Overflow` | - | - | - | gap: no dogfood references it |
| `decimal.New(coefficient: i64, scale: int): InvalidScale!Decimal` | ledger | ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 23 more | covered (executed) |
| `decimal.Parse(s: str): Syntax\|InvalidScale\|Overflow!Decimal` | ledger, orderbook | ledger, orderbook | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 77 more | covered (executed) |
| `Decimal.Coefficient(self): i64` | ledger, orderbook | ledger, orderbook | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 75 more | covered (executed) |
| `Decimal.Scale(self): int` | ledger, orderbook | ledger, orderbook | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 75 more | covered (executed) |
| `Decimal.Rescale(self, scale: int, mode: Rounding): InvalidScale\|Overflow\|Inexact!Decimal` | ledger, orderbook | ledger, orderbook | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 75 more | covered (executed) |
| `Decimal.Add(self, other: Decimal): Overflow!Decimal` | ledger | ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 23 more | covered (executed) |
| `Decimal.Sub(self, other: Decimal): Overflow!Decimal` | - | - | - | gap: no dogfood references it |
| `Decimal.Mul(self, other: Decimal): InvalidScale\|Overflow!Decimal` | - | - | - | gap: no dogfood references it |
| `Decimal.Cmp(self, other: Decimal): int` | ledger | ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 25 more | covered (executed) |
| `Decimal.Eq(&self, other: &Decimal): bool` | - | - | - | gap: no dogfood references it |
| `Decimal.Less(&self, other: &Decimal): bool` | - | - | - | gap: no dogfood references it |
| `Decimal.Hash(&self, h: mut Hasher)` | - | - | - | gap: no dogfood references it |
| `Decimal.FormatInto(self, buf: mut [21]u8): str from buf` | ledger | ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 23 more | covered (executed) |
| `Decimal.Format(&self, w: mut Writer): WriteError!void` | ledger | ledger | ledger/audit (windows), ledger/export (windows), ledger/sheet (windows) and 3 more | covered (executed) |

## std.simd

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `Vec[T, N].Splat(x: T): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc, gen: ledgercheck, gen: mgrep | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Zero(): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Iota(): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].FromArray(a: [N]T): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ToArray(self): [N]T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].FromSlice(xs: []T, i: int): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc, gen: ledgercheck, gen: mgrep | - | covered by reference (no instrumented body found) |
| `Vec[T, N].FromSliceOr(xs: []T, i: int, fill: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].CopyTo(self, xs: mut []T, i: int) requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].CopyToMasked(self, xs: mut []T, i: int, m: Mask[T, N]) requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Gather[I: Lane](xs: []T, idx: Vec[I, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Lane(self, const i: int): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires i >= 0 && i < N` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].With(self, const i: int, x: T): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires i >= 0 && i < N` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Shuffle(self, b: Vec[T, N], const idx: [N]int): Vec[T, N] from self, b requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Reverse(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Broadcast(self, const i: int): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires i >= 0 && i < N` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Rotate(self, const k: int): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires k >= 0 && k < N` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Slide(self, prev: Vec[T, N], const k: int): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires k >= 0 && k <= N` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].InterleaveLo(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].InterleaveHi(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].DeinterleaveEven(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].DeinterleaveOdd(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceSum(self): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceSumWrap(self): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceSumWide(self): i64 requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceMin(self): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceMax(self): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceAnd(self): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceOr(self): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ReduceXor(self): T requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Min(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Max(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Abs(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].AbsWrap(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].AddSat(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].SubSat(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].MulHigh(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].DivTrunc(self, b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ShlEach(self, k: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].ShrEach(self, k: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Fma(self, b: Vec[T, N], c: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Sqrt(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Floor(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Ceil(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].RoundEven(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].RoundToZero(self): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].WidenLo[U: Lane, const M: int](self): Vec[U, M] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires M * 2 == N && M >= 2 && SizeOf[U]() == 2 * SizeOf[T]()` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].WidenHi[U: Lane, const M: int](self): Vec[U, M] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires M * 2 == N && M >= 2 && SizeOf[U]() == 2 * SizeOf[T]()` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].MulWidenLo[U: Lane, const M: int](self, b: Vec[T, N]): Vec[U, M] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires M * 2 == N && M >= 2 && SizeOf[U]() == 2 * SizeOf[T]()` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].MulWidenHi[U: Lane, const M: int](self, b: Vec[T, N]): Vec[U, M] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires M * 2 == N && M >= 2 && SizeOf[U]() == 2 * SizeOf[T]()` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].NarrowSat[U: Lane, const M: int](self, b: Vec[T, N]): Vec[U, M] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires M == 2 * N && M <= 64 && 2 * SizeOf[U]() == SizeOf[T]()` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Cast[U: Lane](self): Vec[U, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Trunc[U: Lane](self): Vec[U, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].CastSat[U: Lane](self): Vec[U, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Vec[T, N].Reinterpret[U: Lane, const M: int](self): Vec[U, M] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64 requires M * SizeOf[U]() == N * SizeOf[T]() && M >= 2 && M <= 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Mask[T, N].FromBits(b: u64): Mask[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Mask[T, N].Bits(self): u64 requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc, gen: ledgercheck, gen: mgrep | - | covered by reference (no instrumented body found) |
| `Mask[T, N].Any(self): bool requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Mask[T, N].All(self): bool requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Mask[T, N].CountSet(self): int requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Mask[T, N].FirstSet(self): ?int requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Mask[T, N].Select(self, a: Vec[T, N], b: Vec[T, N]): Vec[T, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `Mask[T, N].Cast[U: Lane](self): Mask[U, N] requires N == 2 \|\| N == 4 \|\| N == 8 \|\| N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `simd.Lookup16[const N: int](idx: Vec[u8, N], table: Vec[u8, 16]): Vec[u8, N] requires N == 16 \|\| N == 32 \|\| N == 64` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `simd.Lanes[T: Lane](): int` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `simd.Cpu(): CpuFeatures` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `CpuFeatures.Of(const names: str): CpuFeatures` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `CpuFeatures.Has(&self, const name: str): bool` | imgproc | imgproc | - | covered by reference (no instrumented body found) |
| `CpuFeatures.HasAll(&self, other: &CpuFeatures): bool` | imgproc | imgproc | imgproc/ascii-pgm-invert (windows), imgproc/ascii-ppm-blur (windows), imgproc/bad-header (windows) and 145 more | covered (executed) |
| `simd.Dispatch[F: Plain](choices: []Choice[F], base: F): F` | imgproc | imgproc | imgproc/ascii-pgm-invert (windows), imgproc/ascii-ppm-blur (windows), imgproc/bad-header (windows) and 123 more | covered (executed) |
| `simd.IndexByte(s: []u8, b: u8): ?int` | mgrep | mgrep, gen: ledgercheck, gen: mgrep and 1 more | bigcalc/bench (windows), bigcalc/run_script (windows), bigcalc/run_wide (windows) and 689 more | covered (executed) |
| `simd.IndexAny(s: []u8, set: []u8): ?int` | mgrep | mgrep, gen: orderbook | ledgercheck/export (windows), ledgercheck/filter (windows), ledgercheck/signed-values (windows) and 25 more | covered (executed) |
| `simd.Count(s: []u8, b: u8): int` | mgrep | mgrep | mgrep/before (windows), mgrep/bench (windows), mgrep/big (windows) and 73 more | covered (executed) |
| `simd.Equal(a: []u8, b: []u8): bool` | imgproc, mgrep | imgproc, mgrep, gen: ledgercheck and 1 more | chat/shutdown-connected (windows), chat/shutdown-connected (linux), edgecache/evict (windows) and 166 more | covered (executed) |
| `simd.Compare(a: []u8, b: []u8): int` | imgproc, mgrep | imgproc, mgrep | imgproc/compare-differ (windows), imgproc/compare-differ (linux), mgrep/bench (windows) and 193 more | covered (executed) |
| `simd.ValidUtf8(s: []u8): bool` | mgrep | mgrep | bigcalc/cert_der_leaf (windows), bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows) and 1202 more | covered (executed) |
| `simd.ValidWtf8(s: []u8): bool` | - | - | textkit/norm-wtf8-hex (windows), textkit/norm-wtf8-hex (linux) | gap: executed, but no dogfood's own source references it |
| `simd.IsAscii(s: []u8): bool` | - | - | textkit/fold-specialcasing (windows), textkit/fold-specialcasing (linux) | gap: executed, but no dogfood's own source references it |
| `simd.Utf16Len(s: str): int` | - | - | textkit/utf16-encode (windows), textkit/utf16-encode-big-bom (windows), textkit/utf16-encode-hex (windows) and 3 more | gap: executed, but no dogfood's own source references it |
| `simd.Utf16LenBytes(b: []u8): int` | - | - | textkit/utf16-encode (windows), textkit/utf16-encode-big-bom (windows), textkit/utf16-encode-hex (windows) and 3 more | gap: executed, but no dogfood's own source references it |
| `simd.LastIndexByte(s: []u8, b: u8): ?int` | - | - | - | gap: no dogfood references it |
| `simd.Dot[T: Lane](a: []T, b: []T): T` | imgproc | imgproc | imgproc/ascii-ppm-blur (windows), imgproc/bench (windows), imgproc/carriers-1 (windows) and 53 more | covered (executed) |
| `simd.Sum[T: Lane](xs: []T): T` | imgproc | imgproc | imgproc/chain-color-auto (windows), imgproc/chain-color-scalar (windows), imgproc/chain-color-v128 (windows) and 39 more | covered (executed) |
| `interface Lane {` | imgproc | imgproc | - | covered (referenced) |
| `struct Choice[F] {` | imgproc | imgproc | - | covered (referenced) |

## std.free

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `free.Heap(): &Heap` | kernel | kernel | - | exempt (execution) (EXEMPT.md line 36) |
| `struct PanicInfo {` | kernel | kernel | - | covered (referenced) |

## std.mem

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `type AllocTable = core.AllocTable` | - | - | - | gap: no dogfood references it |
| `mem.OffsetOf[T](field: str): int` | - | - | - | gap: no dogfood references it |
| `mem.Prefetch[T](p: &T, write: bool)` | - | - | - | gap: no dogfood references it |
| `mem.Zeroed[T](): T` | - | - | - | gap: no dogfood references it |
| `mem.AsBytes[T](p: &T): []u8 from p` | - | - | - | gap: no dogfood references it |
| `mem.SliceAsBytes[T](xs: []T): []u8 from xs` | - | - | - | gap: no dogfood references it |
| `mut view struct Fixed {` | - | bigcalc, chat, cron and 11 more | - | covered (referenced) |
| `Fixed.New(buf: mut []u8): Fixed` | cron, imgproc, kernel and 1 more | bigcalc, chat, cron and 11 more | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 490 more | covered (executed) |
| `Fixed.Alloc(&self): &Alloc from self` | cron, imgproc, kernel and 1 more | bigcalc, chat, cron and 11 more | bigcalc/run_mem_limit (windows), bigcalc/run_mem_within (windows), bigcalc/run_mem_limit (linux) and 344 more | covered (executed) |
| `Fixed.Reset(mut self) ends self` | imgproc, kernel | imgproc, kernel | imgproc/ascii-pgm-invert (windows), imgproc/ascii-ppm-blur (windows), imgproc/bench (windows) and 213 more | covered (executed) |
| `mut view struct FixedHeap {` | - | - | - | gap: no dogfood references it |
| `FixedHeap.New(buf: mut []u8): FixedHeap` | - | - | - | gap: no dogfood references it |
| `FixedHeap.Alloc(&self): &Alloc from self` | - | - | - | gap: no dogfood references it |
| `FixedHeap.Reset(mut self) ends self` | - | - | - | gap: no dogfood references it |
| `mut view struct Fallback {` | - | - | - | gap: no dogfood references it |
| `Fallback.New(inner: &Alloc, buf: mut []u8): Fallback from inner, buf` | - | - | - | gap: no dogfood references it |
| `Fallback.Alloc(&self): &Alloc from self` | - | - | - | gap: no dogfood references it |
| `Fallback.Reset(mut self) ends self` | - | - | - | gap: no dogfood references it |
| `mut view struct Counting {` | - | chat, kvd, orderbook and 9 more | - | covered (referenced) |
| `Counting.New(inner: &Alloc): Counting` | orderbook, pack | chat, kvd, orderbook and 9 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 326 more | covered (executed) |
| `Counting.Alloc(&self): &Alloc from self` | orderbook, pack | chat, kvd, orderbook and 9 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 326 more | covered (executed) |
| `Counting.Bytes(&self): int` | orderbook, pack | orderbook, pack, test: ledger and 4 more | orderbook/band (windows), orderbook/band-full (windows), orderbook/basic (windows) and 47 more | covered (executed) |
| `Counting.Live(&self): int` | orderbook, pack | chat, orderbook, pack and 5 more | chat/basic (windows), chat/basic-one-carrier (windows), chat/many-carriers (windows) and 84 more | covered (executed) |
| `Counting.Peak(&self): int` | orderbook, pack | chat, kvd, orderbook and 7 more | chat/basic (windows), chat/basic-one-carrier (windows), chat/many-carriers (windows) and 90 more | covered (executed) |
| `Counting.Totals(&self): (alloc_requests: int, grow_requests: int, granted_bytes: int)` | - | test: mgrep, test: orderbook | - | gap: referenced only by tests or generated code |
| `mut view struct Limit {` | - | imgproc, ledger, ledgercheck and 3 more | - | covered (referenced) |
| `Limit.New(inner: &Alloc, max: int): Limit` | ledger, ledgercheck | imgproc, ledger, ledgercheck and 3 more | imgproc/proof-budget (windows), imgproc/proof-gray (windows), imgproc/proof-large (windows) and 149 more | covered (executed) |
| `Limit.Alloc(&self): &Alloc from self` | ledger, ledgercheck | imgproc, ledger, ledgercheck and 3 more | imgproc/proof-budget (windows), imgproc/proof-gray (windows), imgproc/proof-large (windows) and 149 more | covered (executed) |
| `Limit.Bytes(&self): int` | ledgercheck | imgproc, ledgercheck, test: ledgercheck and 1 more | imgproc/proof-budget (windows), imgproc/proof-gray (windows), imgproc/proof-large (windows) and 119 more | covered (executed) |
| `Limit.Left(&self): int` | - | - | - | gap: no dogfood references it |
| `mut view struct Failing {` | - | test: ledger, test: mgrep, test: orderbook and 1 more | - | gap: referenced only by tests or generated code |
| `Failing.New(inner: &Alloc, at: int): Failing` | orderbook | test: ledger, test: mgrep, test: orderbook and 1 more | - | gap: referenced only by tests or generated code |
| `Failing.NewFrom(inner: &Alloc, at: int): Failing` | orderbook | test: ledger, test: mgrep, test: orderbook and 1 more | - | gap: referenced only by tests or generated code |
| `Failing.Alloc(&self): &Alloc from self` | orderbook | test: ledger, test: mgrep, test: orderbook and 1 more | - | gap: referenced only by tests or generated code |
| `Failing.Requests(&self): int` | orderbook | test: mgrep, test: orderbook, test: textkit | - | gap: referenced only by tests or generated code |
| `Failing.Failed(&self): int` | orderbook | test: ledger, test: mgrep, test: orderbook and 1 more | - | gap: referenced only by tests or generated code |
| `mem.Null(): &Alloc` | pack | pack, test: pack | pack/fingerprint-bad (windows), pack/fingerprint-bad-base64 (windows), pack/fingerprint-base64 (windows) and 121 more | covered (executed) |
| `mem.Custom(ctx: *u8, table: &AllocTable): Alloc from table` | - | - | - | gap: no dogfood references it |
| `Pool[T].New(a: &Arena): Pool[T]` | lox, orderbook | lox, orderbook | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 113 more | covered (executed) |
| `Pool[T].Add(mut self, x: T into self): OutOfMemory!Handle[T]` | lox, orderbook | lox, orderbook | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 109 more | covered (executed) |
| `Pool[T].Get(&self, h: Handle[T]): ?&T` | lox, orderbook | lox, orderbook | lox/arith (windows), lox/bench (windows), lox/control (windows) and 95 more | covered (executed) |
| `Pool[T].GetMut(mut self, h: Handle[T]): ?mut T` | lox, orderbook | lox, orderbook | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 47 more | covered (executed) |
| `Pool[T].Free(mut self, h: Handle[T]): bool` | orderbook | orderbook | orderbook/budget (windows), orderbook/carriers-1 (windows), orderbook/carriers-16 (windows) and 5 more | covered (executed) |
| `nosuspend noalloc noblock nopanic nocallback nocollect Pool[T].Len(&self): int` | lox, orderbook | lox, orderbook | - | gap: referenced, not executed by any case |
| `Pool[T].Iter(&self): PoolIter[T] from self` | orderbook | orderbook | - | gap: referenced, not executed by any case |
| `Pool[T].IterMut(mut self): PoolIterMut[T] from self` | lox | lox | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 9 more | covered (executed) |
| `PoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool` | orderbook | orderbook | orderbook/band-full (windows), orderbook/basic (windows), orderbook/compact (windows) and 15 more | covered (executed) |
| `PoolIterMut[T].Next(mut self): ?(handle: Handle[T], value: mut T) from self.pool` | lox | lox | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 9 more | covered (executed) |
| `Pool[T].Sweep(mut self, const keep: fn(Handle[T], &T): bool): int` | lox, orderbook | lox, orderbook | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 17 more | covered (executed) |
| `Pool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self` | lox, orderbook | lox, orderbook | lox/gc-frames (windows), lox/lists (windows), lox/gc-frames (linux) and 43 more | covered (executed) |
| `Pool[T].GetManyMut3(mut self, h: Handle[T], k: Handle[T], m: Handle[T]): ?(a: mut T, b: mut T, c: mut T) from self` | - | - | - | gap: no dogfood references it |
| `Pool[T].GetManyMut[const N: int](mut self, handles: [N]Handle[T]): ?[N]mut T from self` | - | - | - | gap: no dogfood references it |
| `struct DomainHandle[D, T] {` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `view struct DomainPool[D, T: Plain] {` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `DomainPool[D, T].New(a: &Arena): DomainPool[D, T]` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `DomainPool[D, T].Add(mut self, value: T into self): OutOfMemory!DomainHandle[D, T]` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `DomainPool[D, T].Get(&self, h: DomainHandle[D, T]): ?&T` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `DomainPool[D, T].GetMut(mut self, h: DomainHandle[D, T]): ?mut T` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `DomainPool[D, T].Free(mut self, h: DomainHandle[D, T]): bool` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `nosuspend noalloc DomainPool[D, T].Len(&self): int` | - | test: orderbook | - | gap: referenced only by tests or generated code |
| `enum Completion[T, E] {` | - | - | - | gap: no dogfood references it |
| `linear struct Outcome[T, E] {` | - | - | - | gap: no dogfood references it |
| `nosuspend noalloc Outcome[T, E].New(result: Completion[T, E]): Outcome[T, E] from result` | - | - | - | gap: no dogfood references it |
| `nosuspend noalloc Outcome[T, E].Take(self): Completion[T, E] from self` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].New(a: &Alloc): HeapPool[T]` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!Handle[T]` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Get(&self, h: Handle[T]): ?&T` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].GetMut(mut self, h: Handle[T]): ?mut T` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].GetManyMut3(mut self, h: Handle[T], k: Handle[T], m: Handle[T]): ?(a: mut T, b: mut T, c: mut T) from self` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].GetManyMut[const N: int](mut self, handles: [N]Handle[T]): ?[N]mut T from self` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Take(mut self, h: Handle[T]): ?T` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Replace(mut self, h: Handle[T], x: T into self): (ok: bool, value: T)` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].FreeWith(mut self, h: Handle[T], const release: fn(T)): bool` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Remove(mut self, h: Handle[T]): bool` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Len(&self): int` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Iter(&self): HeapPoolIter[T] from self` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].IterMut(mut self): HeapPoolIterMut[T] from self` | - | - | - | gap: no dogfood references it |
| `HeapPoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool` | - | - | - | gap: no dogfood references it |
| `HeapPoolIterMut[T].Next(mut self): ?(handle: Handle[T], value: mut T) from self.pool` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Sweep(mut self, const keep: fn(Handle[T], &T): bool): int` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].SweepWith(mut self, const keep: fn(Handle[T], &T): bool, const release: fn(T)): int` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].Free(self, a: &Alloc)` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].FreeEmpty(self, a: &Alloc)` | - | - | - | gap: no dogfood references it |
| `HeapPool[T].FreeEach(self, a: &Alloc, const release: fn(T))` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].New[C, E](h: &Heap, ctx: mut C, const build: fn(a: &Arena into a, ctx: mut C): E!Root from a): E\|OutOfMemory!FrozenArena[Root]` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].Next[C, E](&self, ctx: mut C, const build: fn(a: &Arena into a, v: &Root, ctx: mut C): E!Root from a): E\|OutOfMemory!FrozenArena[Root]` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].Clone(&self): FrozenArena[Root]` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].With[S, C](&self, side: S, ctx: mut C, const f: fn(v: &Root, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].WithView[A, U: Plain, S, C](&self, arg: A, const make: fn(v: &Root, arg: A): U from v, arg, side: S, ctx: mut C, const f: fn(u: &U, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].Free(self): bool` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].HeldBy(&self, block: fn(int, int): int): int` | - | - | - | gap: no dogfood references it |
| `FrozenArena[Root].HeldForSlice(n: int, block: fn(int, int): int): int` | - | - | - | gap: no dogfood references it |

## std.coll

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `SmallList[T, N].New(a: &Arena): SmallList[T, N]` | lox, orderbook | lox | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 9 more | covered (executed) |
| `SmallList[T, N].Push(mut self, x: T into self): OutOfMemory!void` | lox, orderbook | lox | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 9 more | covered (executed) |
| `SmallList[T, N].Pop(mut self): ?T` | lox, orderbook | lox | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 9 more | covered (executed) |
| `SmallList[T, N].Get(&self, i: int): ?&T` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].GetMut(mut self, i: int): ?mut T` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Set(mut self, i: int, x: T into self)` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Insert(mut self, i: int, x: T into self): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Remove(mut self, i: int): T` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Extend(mut self, xs: []T): OutOfMemory!void *xs into self` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Len(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Cap(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].IsSpilled(&self): bool` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].AsSlice(&self): []T from self` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].AsMutSlice(mut self): mut []T from self` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Iter(&self): SmallListIter[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].IterMut(mut self): SliceIterMut[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `SmallList[T, N].Clear(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].New(a: &Alloc): HeapSmallList[T, N]` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Pop(mut self): ?T` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Get(&self, i: int): ?&T` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].GetMut(mut self, i: int): ?mut T` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Set(mut self, i: int, x: T into self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Replace(mut self, i: int, x: T into self): T` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Insert(mut self, a: &Alloc, i: int, x: T into self): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Remove(mut self, i: int): T` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Extend(mut self, a: &Alloc, xs: []T): OutOfMemory!void *xs into self` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Len(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Cap(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].IsSpilled(&self): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].AsSlice(&self): []T from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].AsMutSlice(mut self): mut []T from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Iter(&self): SmallListIter[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].IterMut(mut self): SliceIterMut[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Clear(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].Free(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].FreeEmpty(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapSmallList[T, N].FreeEach(self, a: &Alloc, const release: fn(T))` | orderbook | - | - | gap: no dogfood references it |
| `SmallListIter[T].Next(mut self): ?&T from self.xs` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].New(a: &Arena): Deque[T]` | lox, mgrep, orderbook | lox, mgrep, orderbook | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 187 more | covered (executed) |
| `Deque[T].Push(mut self, x: T into self): OutOfMemory!void` | lox, mgrep, orderbook | lox, mgrep, orderbook | lox/bench (windows), lox/deep-recursion (windows), lox/deep-recursion-limit (windows) and 83 more | covered (executed) |
| `Deque[T].PushFront(mut self, x: T into self): OutOfMemory!void` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 33 more | covered (executed) |
| `Deque[T].Pop(mut self): ?T` | lox, mgrep, orderbook | lox, mgrep, orderbook | lox/arith (windows), lox/bench (windows), lox/control (windows) and 65 more | covered (executed) |
| `Deque[T].PopFront(mut self): ?T` | mgrep, orderbook | mgrep, orderbook | mgrep/before (windows), mgrep/carriers1 (windows), mgrep/carriers16 (windows) and 65 more | covered (executed) |
| `Deque[T].Get(&self, i: int): ?&T` | lox, mgrep, orderbook | lox, mgrep, orderbook | lox/deep-recursion (windows), lox/deep-recursion-limit (windows), lox/repl (windows) and 25 more | covered (executed) |
| `Deque[T].GetMut(mut self, i: int): ?mut T` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].Len(&self): int` | lox, mgrep, orderbook | lox, mgrep, orderbook | - | gap: referenced, not executed by any case |
| `Deque[T].Iter(&self): DequeIter[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].IterMut(mut self): DequeIterMut[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].AsSlices(&self): (front: []T, back: []T) from self` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].Clear(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].WithCapacity(a: &Arena, n: int): OutOfMemory!Deque[T]` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].Cap(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].Reserve(mut self, n: int): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `Deque[T].ShrinkToFit(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].New(a: &Alloc): HeapDeque[T]` | orderbook, raft | orderbook, raft, test: raft | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 135 more | covered (executed) |
| `HeapDeque[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void` | orderbook, raft | orderbook, raft, test: raft | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 131 more | covered (executed) |
| `HeapDeque[T].PushFront(mut self, a: &Alloc, x: T into self): OutOfMemory!void` | orderbook, raft | orderbook, raft | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 49 more | covered (executed) |
| `HeapDeque[T].Pop(mut self): ?T` | orderbook, raft | orderbook, raft | fetch/h2-chunked-flush (windows), fetch/h2-chunked-flush (linux), orderbook/account-missing (windows) and 39 more | covered (executed) |
| `HeapDeque[T].PopFront(mut self): ?T` | orderbook, raft | orderbook, raft, test: raft | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 115 more | covered (executed) |
| `HeapDeque[T].Get(&self, i: int): ?&T` | orderbook, raft | orderbook, raft | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 31 more | covered (executed) |
| `HeapDeque[T].GetMut(mut self, i: int): ?mut T` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].Len(&self): int` | orderbook, raft | orderbook, raft, test: raft | - | gap: referenced, not executed by any case |
| `HeapDeque[T].Iter(&self): DequeIter[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].IterMut(mut self): DequeIterMut[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].AsSlices(&self): (front: []T, back: []T) from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].Clear(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapDeque[T]` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].Cap(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].ShrinkToFit(mut self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapDeque[T].Free(self, a: &Alloc)` | orderbook, raft | orderbook, raft, test: raft | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 133 more | covered (executed) |
| `HeapDeque[T].FreeEmpty(self, a: &Alloc)` | orderbook, raft | raft | raft/bench (windows), raft/crash-seeds (windows), raft/crash-verbose (windows) and 37 more | covered (executed) |
| `HeapDeque[T].FreeEach(self, a: &Alloc, const release: fn(T))` | orderbook, raft | orderbook, raft | orderbook/band (windows), orderbook/band-full (windows), orderbook/basic (windows) and 73 more | covered (executed) |
| `DequeIter[T].Next(mut self): ?&T from self.ring` | orderbook | - | - | gap: no dogfood references it |
| `DequeIterMut[T].Next(mut self): ?mut T from self.ptr` | orderbook | - | - | gap: no dogfood references it |
| `FixedRing[T, N].New(slots: [N]T): FixedRing[T, N]` | orderbook | - | - | gap: no dogfood references it |
| `FixedRing[T, N].Len(&self): int` | chat, orderbook | chat, test: kernel | - | gap: referenced, not executed by any case |
| `FixedRing[T, N].TryPush(mut self, x: T into self): ?T from x` | kernel, orderbook | kernel | chat/basic (windows), chat/basic-one-carrier (windows), chat/bench (windows) and 31 more | covered (executed) |
| `FixedRing[T, N].Overwrite(mut self, x: T into self): ?T` | chat, orderbook | chat | chat/basic (windows), chat/basic-one-carrier (windows), chat/bench (windows) and 31 more | covered (executed) |
| `FixedRing[T, N].PopFront(mut self): ?T` | kernel, orderbook | kernel, test: kernel | - | gap: referenced, not executed by any case |
| `FixedRing[T, N].Get(&self, i: int): ?&T from self` | chat, orderbook | chat | chat/basic (windows), chat/basic-one-carrier (windows), chat/many-carriers (windows) and 5 more | covered (executed) |
| `FixedRing[T, N].AsSlices(&self): (front: []T, back: []T) from self` | chat, orderbook | chat | chat/basic (windows), chat/basic-one-carrier (windows), chat/bench (windows) and 31 more | covered (executed) |
| `FixedRing[T, N].Clear(mut self)` | chat, orderbook | chat | - | gap: referenced, not executed by any case |
| `PriorityQueue[T].New(a: &Arena): PriorityQueue[T]` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/bad-id (windows), orderbook/bad-price (windows) and 61 more | covered (executed) |
| `PriorityQueue[T].Push(mut self, x: T into self): OutOfMemory!void` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 33 more | covered (executed) |
| `PriorityQueue[T].Pop(mut self): ?T` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 33 more | covered (executed) |
| `PriorityQueue[T].Peek(&self): ?&T` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 39 more | covered (executed) |
| `PriorityQueue[T].Len(&self): int` | orderbook | orderbook | - | gap: referenced, not executed by any case |
| `PriorityQueue[T].Sweep(mut self, const keep: fn(&T): bool): int` | orderbook | orderbook | - | gap: referenced, not executed by any case |
| `PriorityQueue[T].Clear(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].New(a: &Alloc): HeapPriorityQueue[T]` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].Pop(mut self): ?T` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].Peek(&self): ?&T` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].Len(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].SweepWith(mut self, const keep: fn(&T): bool, const release: fn(T)): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].Clear(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].Free(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].FreeEmpty(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapPriorityQueue[T].FreeEach(self, a: &Alloc, const release: fn(T))` | orderbook | - | - | gap: no dogfood references it |
| `BTree[K, V].New(a: &Arena): BTree[K, V]` | lox, orderbook | lox, orderbook | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 113 more | covered (executed) |
| `BTree[K, V].Get(&self, k: &K): ?&V` | lox, orderbook | lox, orderbook | lox/bench (windows), lox/control (windows), lox/deep-recursion (windows) and 65 more | covered (executed) |
| `BTree[K, V].GetMut(mut self, k: &K): ?mut V` | lox, orderbook | lox | lox/bench (windows), lox/control (windows), lox/gc-frames (windows) and 13 more | covered (executed) |
| `BTree[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void` | lox, orderbook | lox, test: orderbook | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 49 more | covered (executed) |
| `BTree[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V` | lox, orderbook | lox, orderbook | lox/define (windows), lox/define (linux), orderbook/account-missing (windows) and 29 more | covered (executed) |
| `BTree[K, V].Ensure(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 39 more | covered (executed) |
| `BTree[K, V].Has(&self, k: &K): bool` | lox, orderbook | lox | lox/repl (windows), lox/repl (linux) | covered (executed) |
| `BTree[K, V].Remove(mut self, k: &K): ?V` | lox, orderbook | lox, orderbook | lox/repl (windows), lox/repl (linux), orderbook/rejects (windows) and 1 more | covered (executed) |
| `BTree[K, V].Len(&self): int` | lox, orderbook | lox, orderbook | - | gap: referenced, not executed by any case |
| `BTree[K, V].First(&self): ?(key: &K, value: &V) from self` | orderbook | - | - | gap: no dogfood references it |
| `BTree[K, V].Last(&self): ?(key: &K, value: &V) from self` | orderbook | - | - | gap: no dogfood references it |
| `BTree[K, V].Iter(&self): BTreeIter[K, V]` | lox, orderbook | lox, orderbook, test: orderbook | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 25 more | covered (executed) |
| `BTree[K, V].IterMut(mut self): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `BTree[K, V].Range(&self, lo: &K, hi: &K): BTreeIter[K, V] from self` | lox, orderbook | lox | lox/repl (windows), lox/repl (linux) | covered (executed) |
| `BTree[K, V].RangeMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `BTree[K, V].RangeInclusive(&self, lo: &K, hi: &K): BTreeIter[K, V] from self` | orderbook | orderbook | orderbook/band-full (windows), orderbook/band-full (linux) | covered (executed) |
| `BTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `BTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self` | orderbook | - | lox/repl (windows), lox/repl (linux), orderbook/band-full (windows) and 1 more | gap: executed, but no dogfood's own source references it |
| `BTree[K, V].RangeBoundsMut(mut self, lo: Bound[K], hi: Bound[K]): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `BTreeIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.tree` | lox, orderbook | lox, orderbook, test: orderbook | lox/bench (windows), lox/gc-frames (windows), lox/gc-limit (windows) and 55 more | covered (executed) |
| `BTreeIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.tree` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].New(a: &Alloc): HeapBTree[K, V]` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/bad-id (windows), orderbook/bad-price (windows) and 61 more | covered (executed) |
| `HeapBTree[K, V].Get(&self, k: &K): ?&V` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 29 more | covered (executed) |
| `HeapBTree[K, V].GetMut(mut self, k: &K): ?mut V` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 39 more | covered (executed) |
| `HeapBTree[K, V].Set(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].Replace(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!?V` | orderbook | orderbook | orderbook/compact (windows), orderbook/compact (linux) | covered (executed) |
| `HeapBTree[K, V].Ensure(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/bad-record (windows), orderbook/bad-side (windows) and 57 more | covered (executed) |
| `HeapBTree[K, V].Has(&self, k: &K): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].Remove(mut self, k: &K): ?V` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 35 more | covered (executed) |
| `HeapBTree[K, V].Len(&self): int` | orderbook | orderbook | - | gap: referenced, not executed by any case |
| `HeapBTree[K, V].First(&self): ?(key: &K, value: &V) from self` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/bad-record (windows), orderbook/bad-side (windows) and 57 more | covered (executed) |
| `HeapBTree[K, V].Last(&self): ?(key: &K, value: &V) from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].Iter(&self): BTreeIter[K, V]` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 41 more | covered (executed) |
| `HeapBTree[K, V].IterMut(mut self): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].Range(&self, lo: &K, hi: &K): BTreeIter[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].RangeMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].RangeInclusive(&self, lo: &K, hi: &K): BTreeIter[K, V] from self` | orderbook | orderbook | orderbook/band-full (windows), orderbook/band-full (linux) | covered (executed) |
| `HeapBTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self` | orderbook | - | orderbook/band-full (windows), orderbook/band-full (linux) | gap: executed, but no dogfood's own source references it |
| `HeapBTree[K, V].RangeBoundsMut(mut self, lo: Bound[K], hi: Bound[K]): BTreeIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBTree[K, V].Free(self, a: &Alloc)` | orderbook | orderbook | orderbook/account-missing (windows), orderbook/bad-id (windows), orderbook/bad-price (windows) and 25 more | covered (executed) |
| `HeapBTree[K, V].FreeEmpty(self, a: &Alloc)` | orderbook | orderbook | orderbook/compact (windows), orderbook/rejects (windows), orderbook/compact (linux) and 1 more | covered (executed) |
| `HeapBTree[K, V].FreeEach(self, a: &Alloc, const release: fn(K, V))` | orderbook | orderbook | orderbook/band (windows), orderbook/band-full (windows), orderbook/basic (windows) and 33 more | covered (executed) |
| `IndexMap[K, V].New(a: &Arena): IndexMap[K, V]` | orderbook, textkit | textkit, test: orderbook, test: textkit | textkit/uniq-adjacent (windows), textkit/uniq-count-fold (windows), textkit/uniq-key (windows) and 9 more | covered (executed) |
| `IndexMap[K, V].NewKeyed(a: &Arena, key: HashKey): IndexMap[K, V]` | orderbook, textkit | textkit | textkit/uniq-global (windows), textkit/uniq-global-field (windows), textkit/uniq-repeated (windows) and 3 more | covered (executed) |
| `IndexMap[K, V].Get(&self, k: &K): ?&V` | orderbook | - | - | gap: no dogfood references it |
| `IndexMap[K, V].GetMut(mut self, k: &K): ?mut V` | orderbook | - | - | gap: no dogfood references it |
| `IndexMap[K, V].Has(&self, k: &K): bool` | orderbook | - | - | gap: no dogfood references it |
| `IndexMap[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void` | orderbook | test: orderbook | - | gap: referenced only by tests or generated code |
| `IndexMap[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V` | orderbook | - | - | gap: no dogfood references it |
| `IndexMap[K, V].Ensure(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self` | orderbook | - | - | gap: no dogfood references it |
| `IndexMap[K, V].Remove(mut self, k: &K): ?V` | orderbook | test: orderbook | - | gap: referenced only by tests or generated code |
| `IndexMap[K, V].Len(&self): int` | orderbook | test: orderbook | - | gap: referenced only by tests or generated code |
| `IndexMap[K, V].Cap(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `IndexMap[K, V].Reserve(mut self, n: int): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `IndexMap[K, V].Entry(mut self, k: &K): IndexMapEntry[K, V] from self, k` | orderbook, textkit | textkit | textkit/uniq-global (windows), textkit/uniq-global-field (windows), textkit/uniq-repeated (windows) and 3 more | covered (executed) |
| `IndexMapEntry[K, V].Found(&self): bool` | orderbook | - | - | gap: no dogfood references it |
| `IndexMapEntry[K, V].Value(mut self): ?mut V from self` | orderbook, textkit | textkit | textkit/uniq-global (windows), textkit/uniq-global-field (windows), textkit/uniq-repeated (windows) and 3 more | covered (executed) |
| `IndexMapEntry[K, V].Insert(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self` | orderbook, textkit | textkit | textkit/uniq-global (windows), textkit/uniq-global-field (windows), textkit/uniq-repeated (windows) and 3 more | covered (executed) |
| `IndexMap[K, V].Iter(&self): IndexMapIter[K, V]` | orderbook, textkit | textkit, test: orderbook | - | gap: referenced, not executed by any case |
| `IndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `IndexMapIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.t` | orderbook, textkit | textkit, test: orderbook | textkit/uniq-global (windows), textkit/uniq-global-field (windows), textkit/uniq-repeated (windows) and 3 more | covered (executed) |
| `IndexMapIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.slots` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].New(a: &Alloc): HeapIndexMap[K, V]` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].NewKeyed(a: &Alloc, key: HashKey): HeapIndexMap[K, V]` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Get(&self, k: &K): ?&V` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].GetMut(mut self, k: &K): ?mut V` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Has(&self, k: &K): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Set(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Replace(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!?V` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Ensure(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Remove(mut self, k: &K): ?V` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Len(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Cap(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Entry(mut self, k: &K): HeapIndexMapEntry[K, V] from self, k` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMapEntry[K, V].Found(&self): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMapEntry[K, V].Value(mut self): ?mut V from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMapEntry[K, V].Insert(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Iter(&self): IndexMapIter[K, V]` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].Free(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].FreeEmpty(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapIndexMap[K, V].FreeEach(self, a: &Alloc, const release: fn(K, V))` | orderbook | - | - | gap: no dogfood references it |
| `coll.NextSetBit(words: []u64, bits: int, start: int): ?int` | chat, orderbook | chat | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 45 more | covered (executed) |
| `Bitset.New(a: &Arena, bits: int): OutOfMemory!Bitset` | orderbook, raft | imgproc, orderbook, raft | imgproc/proof-gray (windows), imgproc/proof-large (windows), imgproc/proof-one (windows) and 113 more | covered (executed) |
| `Bitset.Set(mut self, i: int)` | orderbook, raft | imgproc, orderbook, raft | imgproc/proof-gray (windows), imgproc/proof-large (windows), imgproc/proof-one (windows) and 105 more | covered (executed) |
| `Bitset.Remove(mut self, i: int)` | orderbook, raft | orderbook, raft | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 79 more | covered (executed) |
| `Bitset.Has(&self, i: int): bool` | orderbook, raft | orderbook, raft | orderbook/account-missing (windows), orderbook/bad-record (windows), orderbook/bad-side (windows) and 95 more | covered (executed) |
| `Bitset.Count(&self): int` | orderbook, raft | imgproc, orderbook, raft | imgproc/proof-gray (windows), imgproc/proof-large (windows), imgproc/proof-one (windows) and 89 more | covered (executed) |
| `Bitset.Len(&self): int` | orderbook, raft | orderbook, raft | orderbook/account-missing (windows), orderbook/band (windows), orderbook/band-full (windows) and 81 more | covered (executed) |
| `Bitset.ClearAll(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `Bitset.Difference(mut self, other: &Bitset)` | orderbook | - | - | gap: no dogfood references it |
| `Bitset.NextSetBit(&self, start: int): ?int` | orderbook | - | - | gap: no dogfood references it |
| `Bitset.IterOnes(&self): BitsetIterOnes from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.New(a: &Alloc): HeapBitset` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Cap(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Resize(mut self, a: &Alloc, bits: int): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Set(mut self, a: &Alloc, i: int): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Remove(mut self, i: int)` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Has(&self, i: int): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Count(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Len(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.ClearAll(mut self)` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Difference(mut self, other: &HeapBitset)` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.NextSetBit(&self, start: int): ?int` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Union(mut self, a: &Alloc, other: &HeapBitset): OutOfMemory!void` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Intersect(mut self, other: &HeapBitset)` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.IterOnes(&self): BitsetIterOnes from self` | orderbook | - | - | gap: no dogfood references it |
| `HeapBitset.Free(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `BitsetIterOnes.Next(mut self): ?int` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].New(a: &Arena): BTreeSet[T]` | orderbook | - | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 77 more | gap: executed, but no dogfood's own source references it |
| `BTreeSet[T].Add(mut self, x: T into self): OutOfMemory!bool` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Has(&self, x: &T): bool` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Remove(mut self, x: &T): bool` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Take(mut self, x: &T): ?T` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Len(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].First(&self): ?&T from self` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Last(&self): ?&T from self` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Iter(&self): BTreeSetIter[T]` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Range(&self, lo: &T, hi: &T): BTreeSetIter[T] from self` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].IsSubset(&self, other: &BTreeSet[T]): bool` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].IsDisjoint(&self, other: &BTreeSet[T]): bool` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Union(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Intersection(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].Difference(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSet[T].SymmetricDifference(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSetIter[T].Next(mut self): ?&T from self.tree` | orderbook | - | - | gap: no dogfood references it |
| `BTreeSetOpIter[T].Next(mut self): ?&T from self.a, self.b` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].New(a: &Alloc): HeapSet[T]` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Has(&self, x: &T): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Remove(mut self, x: &T): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Take(mut self, x: &T): ?T` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Len(&self): int` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Iter(&self): HeapSetIter[T]` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].IsSubset(&self, other: &HeapSet[T]): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].IsDisjoint(&self, other: &HeapSet[T]): bool` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Union(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Intersection(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Difference(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].SymmetricDifference(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].Free(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].FreeEmpty(self, a: &Alloc)` | orderbook | - | - | gap: no dogfood references it |
| `HeapSet[T].FreeEach(self, a: &Alloc, const release: fn(T))` | orderbook | - | - | gap: no dogfood references it |
| `HeapSetIter[T].Next(mut self): ?&T from self.t` | orderbook | - | - | gap: no dogfood references it |
| `HeapSetOpIter[T].Next(mut self): ?&T from self.a, self.b` | orderbook | - | - | gap: no dogfood references it |

## std.text

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `text.Graphemes(s: str): Clusters` | textkit | fm, textkit | fm/bench (windows), fm/interrupt (windows), fm/selftest (windows) and 26 more | covered (executed) |
| `Clusters.Next(mut self): ?str from self.text` | textkit | fm, textkit | fm/bench (windows), fm/interrupt (windows), fm/selftest (windows) and 26 more | covered (executed) |
| `text.Normalize(a: &Arena, s: str, form: Form): OutOfMemory!str from a` | ledgercheck, textkit | ledgercheck, textkit | edgecache/certificate (windows), edgecache/early (windows), edgecache/keys (windows) and 81 more | covered (executed) |
| `text.FoldCase(a: &Arena, s: str): OutOfMemory!str from a` | textkit | textkit | textkit/fold-full (windows), textkit/fold-hex (windows), textkit/grep-fixed (windows) and 15 more | covered (executed) |
| `text.Width(s: str): int` | mgrep, textkit | fm, mgrep, textkit | fm/bench (windows), fm/interrupt (windows), fm/selftest (windows) and 96 more | covered (executed) |
| `text.ToUtf16(a: &Arena, s: str): OutOfMemory![]u16 from a` | textkit | textkit | textkit/utf16-encode (windows), textkit/utf16-encode-big-bom (windows), textkit/utf16-encode-hex (windows) and 3 more | covered (executed) |
| `text.FromUtf16(a: &Arena, units: []u16): Utf8Error\|OutOfMemory!str from a` | textkit | textkit | textkit/utf16-decode-big (windows), textkit/utf16-decode-bom (windows), textkit/utf16-decode-hex (windows) and 5 more | covered (executed) |
| `text.WordBounds(s: str): Bounds` | fm, textkit | fm, textkit | fm/bench (windows), fm/session (windows), fm/view-budget (windows) and 24 more | covered (executed) |
| `text.SentenceBounds(s: str): Bounds` | textkit | textkit | textkit/sentences-basic (windows), textkit/sentences-from (windows), textkit/sentences-marks (windows) and 9 more | covered (executed) |
| `Bounds.Next(mut self): ?int` | fm, textkit | fm, textkit | fm/bench (windows), fm/session (windows), fm/view-budget (windows) and 36 more | covered (executed) |
| `text.ParagraphBounds(s: str): Bounds` | textkit | - | - | exempt (EXEMPT.md line 141) |
| `text.BidiLevels(a: &Arena, s: str, dir: Direction): OutOfMemory!Levels from a, s` | textkit | - | - | exempt (EXEMPT.md line 142) |
| `Levels.Base(&self): u8` | textkit | - | - | exempt (EXEMPT.md line 143) |
| `Levels.At(&self, i: int): u8` | textkit | - | - | exempt (EXEMPT.md line 144) |
| `Levels.Line(&self, a: &Arena, start: int, end: int): OutOfMemory![]Run from a` | textkit | - | - | exempt (EXEMPT.md line 145) |
| `text.Mirror(c: char): ?char` | textkit | - | - | exempt (EXEMPT.md line 146) |
| `text.LineBreaks(s: str): Breaks` | textkit | - | - | exempt (EXEMPT.md line 147) |
| `Breaks.Next(mut self): ?(at: int, mandatory: bool)` | textkit | - | - | exempt (EXEMPT.md line 148) |
| `Capped.New(buf: mut []u8): Capped from buf` | textkit | fetch, ledgercheck, test: ledger | chat/record-close (windows), chat/record-idle (windows), chat/web-bad-addr (windows) and 63 more | exempt (EXEMPT.md line 44) |
| `Capped.Writer(mut self): Writer from self` | textkit | fetch, ledgercheck, test: ledger | chat/record-close (windows), chat/record-idle (windows), chat/web-bad-addr (windows) and 63 more | exempt (EXEMPT.md line 45) |
| `Capped.Bytes(&self): []u8 from self` | textkit | fetch, ledgercheck | chat/record-close (windows), chat/record-idle (windows), chat/web-bad-addr (windows) and 47 more | exempt (EXEMPT.md line 46) |
| `Capped.Dropped(&self): int` | textkit | fetch, ledgercheck, test: ledger | chat/record-close (windows), chat/record-idle (windows), chat/web-bad-addr (windows) and 49 more | exempt (EXEMPT.md line 47) |
| `Capped.Reset(mut self)` | textkit | - | - | exempt (EXEMPT.md line 48) |
| `Sink[S].New(write: fn(mut S, []u8): WriteError!void): Sink[S]` | kernel, mgrep, textkit | fetch, kernel, mgrep and 4 more | - | exempt (execution) (EXEMPT.md line 42) |
| `Sink[S].Writer(&self, s: mut S, buf: mut []u8): Writer from self, s, buf` | kernel, mgrep, textkit | fetch, kernel, mgrep and 4 more | fetch/form-upload (windows), fetch/form-upload (linux), mgrep/before (windows) and 75 more | covered (executed) (EXEMPT.md line 43) |
| `Source[S].New(fill: fn(mut S, Io, mut []u8): ReadError!int): Source[S]` | textkit | ledgercheck, test: ledgercheck | - | covered by reference (no instrumented body found) |
| `Source[S].Reader(&self, io: Io, s: mut S, buf: mut []u8): Reader from self, s, buf` | textkit | ledgercheck, test: ledgercheck | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 151 more | covered (executed) |
| `enum Form {` | textkit | ledgercheck, textkit | - | covered (referenced) |
| `enum Direction {` | textkit | - | - | exempt (EXEMPT.md line 149) |
| `struct Run {` | textkit | - | - | exempt (EXEMPT.md line 150) |
| `text.CategoryOf(c: char): Category` | textkit | - | - | gap: no dogfood references it |
| `text.ScriptOf(c: char): Script` | textkit | - | - | gap: no dogfood references it |
| `text.ScriptExtensions(c: char): []Script` | textkit | - | - | gap: no dogfood references it |
| `text.Has(c: char, p: Property): bool` | textkit | - | textkit/fold-turkish (windows), textkit/fold-turkish (linux) | gap: executed, but no dogfood's own source references it |
| `text.UnicodeVersion(): str` | textkit | - | - | gap: no dogfood references it |

## std.ascii

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `nosuspend noalloc ascii.IsAlpha(c: u8): bool` | - | ledger | chat/web (windows), chat/web-bad-addr (windows), chat/web-errors (windows) and 372 more | covered (executed) |
| `nosuspend noalloc ascii.IsDigit(c: u8): bool` | - | ledger | chat/web (windows), chat/web-bad-addr (windows), chat/web-errors (windows) and 378 more | covered (executed) |
| `nosuspend noalloc ascii.Lower(c: u8): u8` | - | - | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 217 more | gap: executed, but no dogfood's own source references it |
| `nosuspend noalloc ascii.HexValue(c: u8): ?u8` | - | - | chat/web (windows), chat/web-bad-addr (windows), chat/web-errors (windows) and 229 more | gap: executed, but no dogfood's own source references it |
| `nosuspend noalloc ascii.EqualFold(a: []u8, b: []u8): bool` | - | fetch, pack | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 239 more | covered (executed) |

## std.binary

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `struct Order {` | - | - | - | gap: no dogfood references it |
| `error Bounds(offset: int, needed: int, remaining: int)` | - | - | - | gap: no dogfood references it |
| `Order.U16(self, src: []u8, at: int): Bounds!u16` | - | - | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/sim (windows) and 39 more | gap: executed, but no dogfood's own source references it |
| `Order.U32(self, src: []u8, at: int): Bounds!u32` | - | kvd, test: scene | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/serve-damaged-snap (windows) and 45 more | covered (executed) |
| `Order.U64(self, src: []u8, at: int): Bounds!u64` | - | kvd | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/serve-damaged-snap (windows) and 35 more | covered (executed) |
| `Order.I16(self, src: []u8, at: int): Bounds!i16` | - | - | - | gap: no dogfood references it |
| `Order.I32(self, src: []u8, at: int): Bounds!i32` | - | - | - | gap: no dogfood references it |
| `Order.I64(self, src: []u8, at: int): Bounds!i64` | - | kvd | kvd/demo-timeouts (windows), kvd/sim (windows), kvd/sim-carriers16 (windows) and 9 more | covered (executed) |
| `Order.PutU16(self, dst: mut []u8, at: int, x: u16): Bounds!void` | - | kvd, test: kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 27 more | covered (executed) |
| `Order.PutU32(self, dst: mut []u8, at: int, x: u32): Bounds!void` | - | kvd, scene, test: kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 55 more | covered (executed) |
| `Order.PutU64(self, dst: mut []u8, at: int, x: u64): Bounds!void` | - | kvd, test: kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 55 more | covered (executed) |
| `Order.PutI16(self, dst: mut []u8, at: int, x: i16): Bounds!void` | - | - | - | gap: no dogfood references it |
| `Order.PutI32(self, dst: mut []u8, at: int, x: i32): Bounds!void` | - | - | - | gap: no dogfood references it |
| `Order.PutI64(self, dst: mut []u8, at: int, x: i64): Bounds!void` | - | - | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 25 more | gap: executed, but no dogfood's own source references it |
| `view struct Cursor {` | - | kvd | - | covered (referenced) |
| `Cursor.New(data: []u8, order: Order): Cursor from data` | - | kvd | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/sim (windows) and 31 more | covered (executed) |
| `Cursor.Position(&self): int` | - | kvd | kvd/serve-corrupt-log (windows), kvd/sim (windows), kvd/sim-carriers16 (windows) and 23 more | covered (executed) |
| `Cursor.Remaining(&self): int` | - | kvd | kvd/serve-corrupt-log (windows), kvd/wal-check-corrupt (windows), kvd/wal-dump-corrupt (windows) and 3 more | covered (executed) |
| `Cursor.Take(mut self, n: int): Bounds![]u8 from self.data` | - | kvd | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/sim (windows) and 31 more | covered (executed) |
| `Cursor.U16(mut self): Bounds!u16` | - | kvd | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/sim (windows) and 31 more | covered (executed) |
| `Cursor.U32(mut self): Bounds!u32` | - | kvd | kvd/demo-timeouts (windows), kvd/serve-corrupt-log (windows), kvd/sim (windows) and 31 more | covered (executed) |
| `Cursor.U64(mut self): Bounds!u64` | - | kvd | kvd/demo-timeouts (windows), kvd/sim (windows), kvd/sim-carriers16 (windows) and 13 more | covered (executed) |
| `Cursor.I16(mut self): Bounds!i16` | - | - | - | gap: no dogfood references it |
| `Cursor.I32(mut self): Bounds!i32` | - | - | - | gap: no dogfood references it |
| `Cursor.I64(mut self): Bounds!i64` | - | - | - | gap: no dogfood references it |
| `view struct Writer {` | - | kvd | - | covered (referenced) |
| `Writer.New(data: mut []u8, order: Order): Writer from data` | - | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 27 more | covered (executed) |
| `Writer.Position(&self): int` | - | - | - | gap: no dogfood references it |
| `Writer.Remaining(&self): int` | - | - | - | gap: no dogfood references it |
| `Writer.Bytes(mut self, src: []u8): Bounds!void` | - | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 27 more | covered (executed) |
| `Writer.PutU16(mut self, x: u16): Bounds!void` | - | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 23 more | covered (executed) |
| `Writer.PutU32(mut self, x: u32): Bounds!void` | - | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 25 more | covered (executed) |
| `Writer.PutU64(mut self, x: u64): Bounds!void` | - | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 27 more | covered (executed) |
| `Writer.PutI16(mut self, x: i16): Bounds!void` | - | - | - | gap: no dogfood references it |
| `Writer.PutI32(mut self, x: i32): Bounds!void` | - | - | - | gap: no dogfood references it |
| `Writer.PutI64(mut self, x: i64): Bounds!void` | - | kvd | kvd/bench (windows), kvd/demo (windows), kvd/demo-admin (windows) and 25 more | covered (executed) |

## std.hash

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `hash.Xx(data: []u8): u64` | kvd | kvd, raft | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-hold (windows) and 49 more | covered (executed) |
| `hash.Xx64(data: []u8, seed: u64): u64` | kvd | kvd, test: kvd | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-hold (windows) and 71 more | covered (executed) |
| `hash.Crc32(data: []u8): u32` | fetch, kvd | fetch, imgproc, kvd and 2 more | fetch/bench (windows), fetch/decoders (windows), fetch/no-decoder (windows) and 148 more | covered (executed) |
| `hash.Crc32c(data: []u8): u32` | recovery | recovery | recovery/cancel (windows), recovery/capacity (windows), recovery/damage (windows) and 17 more | covered (executed) |
| `hash.Sip13(data: []u8, key: HashKey): u64` | kvd | kvd | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-hold (windows) and 33 more | covered (executed) |
| `hash.Sha256(data: []u8): [32]u8` | ledgercheck, pack | bigcalc, ledgercheck, pack and 3 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ip (windows) and 193 more | covered (executed) |
| `hash.Sha512(data: []u8): [64]u8` | pack | bigcalc, pack, test: pack | bigcalc/hash_stdin (windows), bigcalc/key_public_ed25519 (windows), bigcalc/key_show_ed25519 (windows) and 57 more | covered (executed) |
| `hash.Blake3(data: []u8): [32]u8` | pack | pack | pack/bench (windows), pack/create-budget-fits (windows), pack/create-gzip-stats (windows) and 43 more | covered (executed) |
| `Crc32State.New(): Crc32State` | fetch, kvd | fetch, kvd | fetch/decoders (windows), fetch/download (windows), fetch/form-upload (windows) and 107 more | covered (executed) |
| `Crc32State.Bytes(mut self, data: []u8)` | fetch, kvd | fetch, kvd | fetch/decoders (windows), fetch/download (windows), fetch/form-upload (windows) and 59 more | covered (executed) |
| `Crc32State.Sum(self): u32` | fetch, kvd | fetch, kvd | fetch/decoders (windows), fetch/download (windows), fetch/form-upload (windows) and 59 more | covered (executed) |
| `Crc32cState.New(): Crc32cState` | - | - | - | gap: no dogfood references it |
| `Crc32cState.Bytes(mut self, data: []u8)` | - | - | - | gap: no dogfood references it |
| `Crc32cState.Sum(self): u32` | - | - | - | gap: no dogfood references it |
| `Xx64State.New(seed: u64): Xx64State` | kvd | kvd, test: kvd | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-hold (windows) and 25 more | covered (executed) |
| `Xx64State.Bytes(mut self, data: []u8)` | kvd | kvd, test: kvd | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-hold (windows) and 25 more | covered (executed) |
| `Xx64State.Sum(self): u64` | kvd | kvd, test: kvd | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-hold (windows) and 25 more | covered (executed) |
| `Sip13State.New(key: HashKey): Sip13State` | - | - | - | exempt (EXEMPT.md line 154) |
| `Sip13State.Bytes(mut self, data: []u8)` | - | - | - | exempt (EXEMPT.md line 155) |
| `Sip13State.Sum(self): u64` | - | - | - | exempt (EXEMPT.md line 156) |
| `Sha256State.New(): Sha256State` | ledgercheck, pack | bigcalc, ledgercheck, pack and 1 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ip (windows) and 351 more | covered (executed) |
| `Sha256State.Bytes(mut self, data: []u8)` | ledgercheck, pack | bigcalc, ledgercheck, pack and 1 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ip (windows) and 339 more | covered (executed) |
| `Sha256State.Sum(self): [32]u8` | ledgercheck, pack | bigcalc, ledgercheck, pack and 1 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ip (windows) and 291 more | covered (executed) |
| `Sha512State.New(): Sha512State` | pack | bigcalc, pack, test: pack | bigcalc/hash_all (windows), bigcalc/hash_carriers1 (windows), bigcalc/hash_carriers16 (windows) and 99 more | covered (executed) |
| `Sha512State.Bytes(mut self, data: []u8)` | pack | bigcalc, pack, test: pack | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 167 more | covered (executed) |
| `Sha512State.Sum(self): [64]u8` | pack | bigcalc, pack, test: pack | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 117 more | covered (executed) |
| `Blake3State.New(): Blake3State` | pack | pack, test: pack | pack/bench (windows), pack/create-budget (windows), pack/create-budget-compress (windows) and 37 more | covered (executed) |
| `Blake3State.Bytes(mut self, data: []u8)` | pack | pack | pack/bench (windows), pack/create-budget (windows), pack/create-budget-compress (windows) and 37 more | covered (executed) |
| `Blake3State.Sum(self): [32]u8` | pack | pack | pack/bench (windows), pack/create-budget (windows), pack/create-budget-compress (windows) and 37 more | covered (executed) |
| `hash.Sha1(data: []u8): [20]u8` | bigcalc, fetch | bigcalc, fetch | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/hash_stdin (windows) and 13 more | covered (executed) |
| `hash.Sha384(data: []u8): [48]u8` | bigcalc | bigcalc | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 15 more | covered (executed) |
| `Sha1State.New(): Sha1State` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/hash_all (windows) and 45 more | covered (executed) |
| `Sha1State.Bytes(mut self, data: []u8)` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/hash_all (windows) and 39 more | covered (executed) |
| `Sha1State.Sum(self): [20]u8` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/hash_all (windows) and 45 more | covered (executed) |
| `Sha384State.New(): Sha384State` | bigcalc | bigcalc | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 81 more | covered (executed) |
| `Sha384State.Bytes(mut self, data: []u8)` | bigcalc | bigcalc | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 77 more | covered (executed) |
| `Sha384State.Sum(self): [48]u8` | bigcalc | bigcalc | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 27 more | covered (executed) |

## std.json

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Syntax(offset: int)` | notes | notes | - | covered (referenced) |
| `error Mismatch(offset: int)` | notes, textkit | ledgercheck, notes, textkit and 3 more | - | covered (referenced) |
| `error Depth(offset: int)` | notes | ledgercheck, notes | - | covered (referenced) |
| `error DuplicateKey(offset: int)` | notes | ledgercheck | - | covered (referenced) |
| `error TooManyKeys(offset: int)` | notes | ledgercheck | - | covered (referenced) |
| `error UnknownKey(offset: int)` | notes | ledgercheck | - | covered (referenced) |
| `type Error = Syntax \| Mismatch \| Depth \| DuplicateKey \| TooManyKeys \| UnknownKey \| OutOfMemory` | notes, textkit | notes, textkit, gen: ledgercheck and 2 more | - | covered (referenced) |
| `json.ParseDom(a: &Arena, text: str into a): json.Error!DomValue from a, text` | notes, textkit | notes, textkit, test: orderbook | notes/bench (windows), notes/client-add (windows), notes/client-debug-log (windows) and 29 more | covered (executed) |
| `json.Codec(g: mut Gen, t: Type)` | ledgercheck, notes, orderbook | ledgercheck, notes, orderbook | - | exempt (execution) (EXEMPT.md line 52) |
| `json.DomCodec(g: mut Gen, t: Type)` | notes | notes | - | exempt (execution) (EXEMPT.md line 53) |
| `DomValue.Get(&self, key: str): ?&DomValue` | notes, textkit | notes, textkit, test: orderbook | notes/bench (windows), notes/client-debug-log (windows), notes/client-session (windows) and 17 more | covered (executed) |
| `DomValue.Int(&self): ?i64` | notes | notes, test: orderbook | notes/bench (windows), notes/client-session (windows), notes/import (windows) and 7 more | covered (executed) |
| `DomValue.Float(&self): ?f64` | notes | notes | notes/bench (windows), notes/client-session (windows), notes/load-1 (windows) and 5 more | covered (executed) |
| `DomValue.F32(&self): ?f32` | notes | - | - | gap: no dogfood references it |
| `DomValue.Str(&self): ?str` | notes, textkit | notes, textkit | notes/client-debug-log (windows), notes/client-session (windows), notes/import (windows) and 11 more | covered (executed) |
| `DomValue.Format(&self, w: mut Writer): WriteError!void` | notes | notes | notes/bench (windows), notes/client-add (windows), notes/client-debug-log (windows) and 17 more | covered (executed) |
| `nosuspend noalloc DecodeOptions.Default(): DecodeOptions` | ledgercheck, notes | ledgercheck, notes | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 77 more | covered (executed) |
| `nosuspend noalloc Decoder.New(text: str): Decoder from text` | notes | gen: ledgercheck, gen: notes, gen: orderbook | - | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `nosuspend noalloc Decoder.With(text: str, opts: DecodeOptions): Decoder from text` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 77 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `nosuspend noalloc Decoder.Offset(&self): int` | notes | - | - | gap: no dogfood references it |
| `Decoder.Peek(mut self): json.Syntax!Kind` | notes | - | - | gap: no dogfood references it |
| `Decoder.End(mut self): json.Syntax!void` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/empty (windows) and 63 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.Mismatched(mut self): json.Error` | notes | - | ledgercheck/deep (windows), ledgercheck/syntax (windows), ledgercheck/type (windows) and 3 more | gap: executed, but no dogfood's own source references it |
| `Decoder.ReadNull(mut self): json.Error!void` | notes | - | - | gap: no dogfood references it |
| `Decoder.TryNull(mut self): json.Syntax!bool` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/filter (windows), ledgercheck/keys (windows), ledgercheck/mismatch (windows) and 25 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.ReadBool(mut self): json.Error!bool` | notes | gen: ledgercheck | ledgercheck/filter (windows), ledgercheck/keys (windows), ledgercheck/mismatch (windows) and 25 more | gap: referenced only by generated code (gen/) of ledgercheck |
| `Decoder.ReadIntRange(mut self, lo: i64, hi: i64): json.Error!i64` | notes | - | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 73 more | gap: executed, but no dogfood's own source references it |
| `Decoder.ReadUintRange(mut self, hi: u64): json.Error!u64` | notes | - | - | gap: no dogfood references it |
| `Decoder.ReadI64(mut self): json.Error!i64` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 73 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.ReadU64(mut self): json.Error!u64` | notes | - | - | gap: no dogfood references it |
| `Decoder.ReadNumber(mut self): json.Error!str from self.text` | notes | - | - | gap: no dogfood references it |
| `Decoder.ReadF64(mut self): json.Error!f64` | notes | gen: notes | - | gap: referenced only by generated code (gen/) of notes |
| `Decoder.ReadF32(mut self): json.Error!f32` | notes | - | - | gap: no dogfood references it |
| `Decoder.ReadStr(mut self, a: &Arena): json.Error!str from a` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 73 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.ReadStrBorrowed(mut self, a: &Arena): json.Error!str from a, self.text` | notes | - | - | gap: no dogfood references it |
| `Decoder.BeginObject(mut self, a: &Arena): json.Error!ObjectCursor from a` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 77 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.NextKey(mut self, a: &Arena, o: mut ObjectCursor): json.Error!?str from a, self.text` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/control (windows), ledgercheck/debit (windows), ledgercheck/deep (windows) and 77 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.Repeated(&self, o: &ObjectCursor): json.DuplicateKey!void` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/duplicate (windows), ledgercheck/duplicate (linux) | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.SkipUnknown(mut self, a: &Arena into o, o: mut ObjectCursor, key: str): json.Error!void` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/unknown (windows), ledgercheck/unknown (linux) | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.BeginArray(mut self): json.Error!ArrayCursor` | notes | gen: ledgercheck, gen: notes, gen: orderbook | notes/client-add (windows), notes/client-debug-log (windows), notes/client-gzip (windows) and 7 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.NextElem(mut self, c: mut ArrayCursor): json.Syntax!bool` | notes | gen: ledgercheck, gen: notes, gen: orderbook | notes/client-add (windows), notes/client-debug-log (windows), notes/client-gzip (windows) and 7 more | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `Decoder.SkipValue(mut self, a: &Arena): json.Error!void` | notes | - | - | gap: no dogfood references it |
| `nosuspend noalloc ObjectCursor.Open(&self): int` | notes | gen: ledgercheck, gen: notes, gen: orderbook | ledgercheck/required (windows), ledgercheck/required (linux) | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |
| `ObjectCursor.Key(&self): int` | notes | - | - | gap: no dogfood references it |
| `nosuspend noalloc ObjectCursor.Count(&self): int` | notes | - | - | gap: no dogfood references it |
| `nosuspend noalloc ArrayCursor.Open(&self): int` | notes | - | - | gap: no dogfood references it |
| `nosuspend noalloc ArrayCursor.Count(&self): int` | notes | - | - | gap: no dogfood references it |
| `enum Kind {` | notes | - | - | gap: no dogfood references it |
| `enum DomValue {` | notes, textkit | notes, textkit, gen: notes | - | covered (referenced) |
| `struct DomMember {` | notes | notes, gen: notes | - | covered (referenced) |
| `struct DecodeOptions {` | notes | ledgercheck, notes, gen: ledgercheck and 2 more | - | covered (referenced) |
| `interface Json {` | notes, orderbook | notes, orderbook, gen: ledgercheck and 2 more | - | covered (referenced) |
| `interface Decode {` | notes | gen: ledgercheck, gen: notes, gen: orderbook | - | gap: referenced only by generated code (gen/) of ledgercheck, notes, orderbook |

## std.http

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error BadRequest(offset: int)` | notes | fetch, notes | - | covered (referenced) |
| `error TooLarge` | notes | fetch, notes, relay | - | covered (referenced) |
| `error Status(code: int)` | notes | fetch, notes, relay | - | covered (referenced) |
| `error NoSecureTransport` | notes | fetch | - | covered (referenced) |
| `error BodyNotReplayable` | fetch, notes | fetch | - | covered (referenced) |
| `error TooManyRedirects` | notes | fetch | - | covered (referenced) |
| `error BadUrl` | notes | fetch | - | covered (referenced) |
| `error ProxyRefused(code: int)` | notes | - | - | exempt (EXEMPT.md line 160) |
| `error Protocol(code: u64)` | notes | - | - | gap: no dogfood references it |
| `type Error = BadRequest \| TooLarge \| Status \| net.Error \| OutOfMemory \| ReadError \| WriteError \| NoSecureTransport \| BodyNotReplayable \| TooManyRedirects \| BadUrl \| ProxyRefused \| Protocol` | notes | chat, edgecache, fetch and 3 more | - | covered (referenced) |
| `http.ReadRequest(a: &Arena, io: Io, r: mut Reader, limit: int): http.Error!Request from a` | edgecache, fetch, notes | edgecache, fetch, notes | edgecache/evict (windows), edgecache/host (windows), edgecache/hot (windows) and 135 more | covered (executed) |
| `http.Serve[C: Share](sys: &System, addr: str, limit: int, c: &C, handle: fn(c: &C, a: &Arena, io: Io, req: &Request, res: mut Response): http.Error!void): http.Error!void` | notes | notes | notes/serve-bad-addr (windows), notes/serve-bad-addr (linux) | covered (executed) |
| `http.Fetch(a: &Arena, io: Io, method: str, url: str, headers: []Header, body: []u8, limit: int): http.Error!Reply from a` | notes | notes | notes/bench (windows), notes/client-add (windows), notes/client-debug-log (windows) and 13 more | covered (executed) |
| `Request.Header(&self, name: str): ?str from self` | edgecache, fetch, notes | edgecache, fetch, notes | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 129 more | covered (executed) |
| `Request.Param(&self, name: str): ?str from self` | notes | notes | notes/client-debug-log (windows), notes/client-session (windows), notes/replay-api (windows) and 7 more | covered (executed) |
| `Request.ParamInt(&self, name: str): ?i64` | notes | notes | notes/client-debug-log (windows), notes/client-session (windows), notes/replay-api (windows) and 7 more | covered (executed) |
| `Response.New(a: &Arena): Response` | edgecache, notes | edgecache, notes | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 97 more | covered (executed) |
| `Response.Status(mut self, code: int)` | edgecache, fetch, notes and 1 more | chat, edgecache, fetch and 2 more | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 93 more | covered (executed) |
| `Response.Version(&self): HttpVersion` | notes | relay | relay/cancel-storm (windows), relay/forwarding-headers (windows), relay/goaway (windows) and 15 more | covered (executed) |
| `Response.Secure(&self): bool` | notes | relay | relay/cancel-storm (windows), relay/forwarding-headers (windows), relay/goaway (windows) and 15 more | covered (executed) |
| `Response.Header(mut self, name: str, value: str): OutOfMemory!void` | edgecache, fetch, notes and 1 more | chat, edgecache, fetch and 2 more | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 87 more | covered (executed) |
| `Response.Body(mut self, data: []u8): OutOfMemory!void` | edgecache, fetch, notes and 1 more | chat, edgecache, fetch and 2 more | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 91 more | covered (executed) |
| `Response.Writer(mut self): Writer from self` | notes | chat | chat/web (windows), chat/web-h2 (windows), chat/web-many-carriers (windows) and 7 more | covered (executed) |
| `Response.Send(&self, io: Io, w: mut Writer): http.Error!void` | edgecache, notes | edgecache, notes | edgecache/evict (windows), edgecache/hot (windows), edgecache/keys (windows) and 23 more | covered (executed) |
| `http.Dispatch[C](a: &Arena, io: Io, routes: []Route[C], c: &C, req: &Request, res: mut Response): http.Error!void *routes into a` | notes | notes | notes/bench (windows), notes/client-add (windows), notes/client-debug-log (windows) and 23 more | covered (executed) |
| `Client.New(h: &Heap, l: ClientLimits): Client from h, l` | chat, fetch, notes and 1 more | chat, fetch, relay and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 235 more | covered (executed) |
| `Client.Do(&self, a: &Arena, io: Io, req: &ClientRequest): http.Error!Exchange from a, self` | chat, fetch, notes and 1 more | chat, fetch, relay | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 153 more | covered (executed) |
| `Client.Fetch(&self, a: &Arena, io: Io, req: &ClientRequest): http.Error!Reply from a` | chat, fetch, notes and 1 more | chat, fetch, test: relay | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 95 more | covered (executed) |
| `Client.DoStreaming(&self, a: &Arena, io: Io, req: &ClientRequest, body: mut Reader, len: ?i64): http.Error!Exchange from a, self` | fetch, notes | fetch | fetch/upload (windows), fetch/upload-chunked (windows), fetch/upload-not-replayable (windows) and 3 more | covered (executed) |
| `Client.Drive(&self, io: Io): Canceled!void` | fetch, notes, relay | fetch, relay | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 29 more | covered (executed) |
| `Client.WaitDriving(&self, io: Io): Canceled!bool` | fetch, notes | fetch, relay | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 29 more | covered (executed) |
| `Client.Stop(&self)` | fetch, notes, relay | fetch, relay | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 29 more | covered (executed) |
| `Client.Close(self)` | chat, fetch, notes and 1 more | chat, fetch, relay and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 235 more | covered (executed) |
| `Exchange.Body(mut self, buf: mut []u8): Reader from self, buf` | chat, fetch, notes and 1 more | chat, fetch, relay | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 133 more | covered (executed) |
| `Exchange.Close(self, io: Io): http.Error!void` | chat, fetch, notes and 1 more | chat, fetch, relay | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 129 more | covered (executed) |
| `Exchange.Abandon(self)` | chat, fetch, notes and 1 more | chat, fetch, relay | fetch/cut-download (windows), fetch/cut-fetch (windows), fetch/fail-download (windows) and 19 more | covered (executed) |
| `Exchange.Version(&self): HttpVersion` | chat, fetch, notes and 1 more | chat, fetch, relay | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 59 more | covered (executed) |
| `http.ServeWith[C: Share](sys: &System, addr: str, o: &ServerOptions, c: &C, handle: fn(c: &C, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): http.Error!void): http.Error!void` | chat, notes | chat | chat/web-bad-addr (windows), chat/web-bad-addr (linux) | covered (executed) |
| `http.ServeOn[C: Share](h: &Heap, io: Io, l: &net.Listener, o: &ServerOptions, c: &C, handle: fn(c: &C, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): http.Error!void): http.Error!void` | fetch, notes, relay | fetch, relay | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 77 more | covered (executed) |
| `http.ServeChan[C: Share, T: Send](h: &Heap into ch, io: Io, l: &net.Listener, o: &ServerOptions, c: &C, ch: &Chan[T], handle: fn(c: &C, h: &Heap into ch, ch: &Chan[T], a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): http.Error!void): http.Error!void` | notes | - | - | exempt (EXEMPT.md line 161) |
| `Response.Flush(mut self, io: Io, link: &Link): http.Error!void` | chat, notes, relay | chat, fetch, relay | chat/web (windows), chat/web-h2 (windows), chat/web-many-carriers (windows) and 25 more | covered (executed) |
| `Link.Version(&self): HttpVersion` | chat, notes, relay | chat, relay | chat/web (windows), chat/web-h2 (windows), chat/web-many-carriers (windows) and 25 more | covered (executed) |
| `Link.PeerAddr(&self): ?net.Addr` | notes | - | - | gap: no dogfood references it |
| `Link.ReadBody(&self, io: Io, buf: mut []u8): http.Error!int` | notes | - | - | gap: no dogfood references it |
| `Link.SetBodyLimit(&self, max_bytes: i64)` | notes | - | - | gap: no dogfood references it |
| `Link.BodyReader(&self, io: Io, buf: mut []u8): Reader from self, buf` | notes | - | - | gap: no dogfood references it |
| `Link.Takeover(&self): ?Taken` | chat, notes | chat | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 13 more | covered (executed) |
| `Taken.Abandon(self)` | chat, notes | chat | chat/web (windows), chat/web-many-carriers (windows), chat/web-one-carrier (windows) and 7 more | covered (executed) |
| `struct ClientRequest {` | fetch, notes | chat, fetch, relay and 1 more | - | covered (referenced) |
| `linear struct Exchange {` | fetch, notes | chat, fetch, relay | - | covered (referenced) |
| `struct ClientLimits {` | fetch, notes | chat, fetch, relay | - | covered (referenced) |
| `struct ServerOptions {` | chat, notes | chat, fetch, notes and 1 more | - | covered (referenced) |
| `enum HttpVersion {` | notes | chat, fetch, relay and 1 more | - | covered (referenced) |
| `struct Header {` | fetch, notes | chat, edgecache, fetch and 4 more | - | covered (referenced) |
| `struct Request {` | fetch, notes | chat, edgecache, fetch and 3 more | - | covered (referenced) |
| `struct Reply {` | fetch, notes | chat, fetch, notes and 1 more | - | covered (referenced) |
| `linear struct Taken {` | chat, notes | chat | - | covered (referenced) |
| `struct Route[C] {` | notes | notes | - | covered (referenced) |

## std.regex

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Syntax(offset: int)` | mgrep, textkit | mgrep, textkit | - | covered (referenced) |
| `error TooLarge` | mgrep | mgrep, textkit | - | covered (referenced) |
| `type Error = Syntax \| TooLarge \| OutOfMemory` | mgrep, textkit | mgrep, textkit | - | covered (referenced) |
| `regex.Compile(a: &Arena, pattern: str): regex.Error!Regex from a` | mgrep, textkit | mgrep, textkit | mgrep/bench (windows), mgrep/column (windows), mgrep/count-regex (windows) and 51 more | covered (executed) |
| `regex.Matcher(g: mut Gen, t: Type, pattern: str)` | ledgercheck, mgrep | ledgercheck, mgrep | - | exempt (execution) (EXEMPT.md line 57) |
| `Regex.IsMatch(&self, s: str): bool` | mgrep, textkit | mgrep, textkit | mgrep/bench (windows), mgrep/column (windows), mgrep/count-regex (windows) and 37 more | covered (executed) |
| `Regex.Find(&self, s: str): ?Match` | mgrep, textkit | mgrep, textkit | mgrep/column (windows), mgrep/heading (windows), mgrep/patterns (windows) and 9 more | covered (executed) |
| `Regex.FindAll(&self, a: &Arena, s: str): OutOfMemory!List[Match] from a` | mgrep, textkit | mgrep, textkit | mgrep/bench (windows), mgrep/column (windows), mgrep/count-regex (windows) and 19 more | covered (executed) |
| `Regex.Group(&self, s: str, m: Match, i: int): ?str from s` | mgrep, textkit | mgrep, textkit | mgrep/group (windows), mgrep/group (linux), textkit/grep-group (windows) and 1 more | covered (executed) |
| `Regex.Replace(&self, a: &Arena, s: str, with: str): OutOfMemory!str from a` | mgrep, textkit | mgrep, textkit | mgrep/replace (windows), mgrep/replace (linux), textkit/grep-replace (windows) and 1 more | covered (executed) |
| `struct Match {` | mgrep, textkit | mgrep, textkit, test: mgrep and 2 more | - | covered (referenced) |

## std.crypto

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error BadTag` | bigcalc, pack | bigcalc, pack | - | covered (referenced) |
| `error BadLength` | bigcalc, pack | bigcalc, pack | - | covered (referenced) |
| `error BadKey` | bigcalc | bigcalc | - | covered (referenced) |
| `error Encrypted` | bigcalc | bigcalc | - | covered (referenced) |
| `error BadEncoding` | bigcalc | bigcalc | - | covered (referenced) |
| `error BadCost` | - | - | - | exempt (EXEMPT.md line 165) |
| `error EntropyUnavailable` | - | - | - | gap: no dogfood references it |
| `type Error = BadTag \| BadLength \| BadKey \| Encrypted \| BadEncoding \| BadCost` | bigcalc | bigcalc, chat, fetch and 2 more | - | covered (referenced) |
| `crypto.Hmac256(key: []u8, data: []u8): [32]u8` | pack | bigcalc, pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 111 more | covered (executed) |
| `crypto.X25519(secret: &[32]u8, point: &[32]u8): [32]u8` | pack | pack, test: pack | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 97 more | covered (executed) |
| `crypto.Random(io: Io, buf: mut []u8): Canceled!void` | pack | bigcalc, pack | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_random_nonce (windows), bigcalc/enc_seal_ephemeral (linux) and 61 more | covered (executed) |
| `crypto.RandomNative(io: Io, buf: mut []u8): crypto.EntropyUnavailable!void` | - | - | - | gap: no dogfood references it |
| `crypto.Equal(a: []u8, b: []u8): bool` | pack | bigcalc, pack, test: pack | bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows), bigcalc/cert_verify_ok (windows) and 167 more | covered (executed) |
| `ChaCha20Poly1305.Seal(key: &[32]u8, nonce: &[12]u8, aad: []u8, plain: []u8, out: mut []u8): crypto.Error!void` | pack | pack | pack/bench (windows), pack/create-sealed (windows), pack/bench (linux) and 1 more | covered (executed) |
| `ChaCha20Poly1305.Open(key: &[32]u8, nonce: &[12]u8, aad: []u8, sealed: []u8, out: mut []u8): crypto.Error!void` | pack | pack | pack/extract-sealed (windows), pack/list-sealed (windows), pack/sum-sealed (windows) and 11 more | covered (executed) |
| `crypto.ChaCha20Block(key: &[32]u8, counter: u32, nonce: &[12]u8): [64]u8` | - | - | - | exempt (EXEMPT.md line 169) |
| `Ed25519.Keypair(io: Io): Canceled![64]u8` | pack | pack | pack/keygen-random (windows), pack/keygen-random (linux) | covered (executed) |
| `Ed25519.FromSeed(seed: &[32]u8): [64]u8` | pack | bigcalc, pack, test: pack | bigcalc/key_public_ed25519 (windows), bigcalc/key_show_ed25519 (windows), bigcalc/sign_ed25519 (windows) and 55 more | covered (executed) |
| `Ed25519.Sign(secret: &[64]u8, msg: []u8): [64]u8` | pack | bigcalc, pack, test: pack | bigcalc/sign_ed25519 (windows), bigcalc/sign_ed25519 (linux), pack/bench (windows) and 7 more | covered (executed) |
| `Ed25519.Verify(public: &[32]u8, msg: []u8, sig: &[64]u8): bool` | pack | bigcalc, pack, test: pack | bigcalc/verify_ed25519 (windows), bigcalc/verify_ed25519_tampered (windows), bigcalc/verify_ed25519 (linux) and 39 more | covered (executed) |
| `Ed25519Public.New(public: &[32]u8): crypto.BadKey!Ed25519Public` | pack | test: pack | - | gap: referenced only by tests or generated code |
| `Ed25519Public.Verify(&self, msg: []u8, sig: &[64]u8): bool` | pack | test: pack | - | gap: referenced only by tests or generated code |
| `crypto.Hmac384(key: []u8, data: []u8): [48]u8` | bigcalc | bigcalc | bigcalc/mac_sha384 (windows), bigcalc/mac_sha384 (linux) | covered (executed) |
| `crypto.Hmac512(key: []u8, data: []u8): [64]u8` | bigcalc | bigcalc | bigcalc/mac_sha512_expect (windows), bigcalc/mac_sha512_expect (linux) | covered (executed) |
| `HmacState.New(h: HashKind, key: []u8): HmacState` | - | - | - | gap: no dogfood references it |
| `HmacState.Write(mut self, data: []u8)` | - | - | - | gap: no dogfood references it |
| `HmacState.Sum(&self, out: mut []u8): crypto.BadLength!int` | - | - | - | gap: no dogfood references it |
| `HmacState.Reset(mut self)` | - | - | - | gap: no dogfood references it |
| `HmacState.Wipe(mut self)` | - | - | - | gap: no dogfood references it |
| `crypto.Pbkdf2(h: HashKind, password: []u8, salt: []u8, iterations: int, out: mut []u8): crypto.BadLength\|crypto.BadCost!void` | - | - | - | gap: no dogfood references it |
| `crypto.HkdfExtract(salt: []u8, ikm: []u8, h: HashKind): Prk` | bigcalc, pack | bigcalc, pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 53 more | covered (executed) |
| `crypto.HkdfExpand(prk: &Prk, info: []u8, out: mut []u8): crypto.Error!void` | bigcalc, pack | bigcalc, pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 89 more | covered (executed) |
| `crypto.HkdfExpandLabel(prk: &Prk, label: str, context: []u8, out: mut []u8): crypto.BadKey\|crypto.BadLength!void` | - | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 49 more | exempt (reference; executed) (EXEMPT.md line 170) |
| `Prk.FromBytes(h: HashKind, key: []u8): crypto.Error!Prk` | bigcalc | bigcalc | bigcalc/enc_open_prk (windows), bigcalc/enc_open_prk (linux), chat/web-h2 (windows) and 51 more | covered (executed) |
| `Prk.Wipe(mut self)` | bigcalc, pack | bigcalc, pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 89 more | covered (executed) |
| `AesGcm.New(key: []u8): crypto.Error!AesGcm` | bigcalc, pack | bigcalc, pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 81 more | covered (executed) |
| `AesGcm.Seal(&self, nonce: &[12]u8, aad: []u8, plain: []u8, out: mut []u8): crypto.Error!int` | bigcalc, pack | bigcalc, pack | bigcalc/enc_seal_128 (windows), bigcalc/enc_seal_ecdh (windows), bigcalc/enc_seal_ephemeral (windows) and 59 more | covered (executed) |
| `AesGcm.Open(&self, nonce: &[12]u8, aad: []u8, sealed: []u8, out: mut []u8): crypto.Error!int` | bigcalc, pack | bigcalc, pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 71 more | covered (executed) |
| `AesGcm.Wipe(mut self)` | bigcalc, pack | bigcalc, pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 81 more | covered (executed) |
| `Aes.New(key: []u8): crypto.BadLength!Aes` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 171) |
| `Aes.Encrypt(&self, block: &[16]u8): crypto.BadKey![16]u8` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 172) |
| `Aes.Decrypt(&self, block: &[16]u8): crypto.BadKey![16]u8` | - | - | - | gap: no dogfood references it |
| `Aes.Wipe(mut self)` | - | - | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 15 more | exempt (reference; executed) (EXEMPT.md line 173) |
| `crypto.AesCbcEncrypt(key: []u8, iv: &[16]u8, plain: []u8, out: mut []u8): crypto.BadLength!int` | - | - | - | gap: no dogfood references it |
| `crypto.AesCbcDecrypt(key: []u8, iv: &[16]u8, cipher: []u8, out: mut []u8): crypto.BadLength\|crypto.BadTag!int` | - | - | - | gap: no dogfood references it |
| `crypto.AesCtr(key: []u8, counter: &[16]u8, counter_bits: int, src: []u8, out: mut []u8): crypto.BadLength!void` | - | - | - | gap: no dogfood references it |
| `crypto.AesKeyWrap(kek: []u8, plain: []u8, out: mut []u8): crypto.BadLength!int` | - | - | - | gap: no dogfood references it |
| `crypto.AesKeyUnwrap(kek: []u8, wrapped: []u8, out: mut []u8): crypto.BadLength\|crypto.BadTag!int` | - | - | - | gap: no dogfood references it |
| `EcSecret.Generate(io: Io, curve: Curve): Canceled\|crypto.Error!EcSecret` | bigcalc | bigcalc | bigcalc/enc_seal_ephemeral (windows), bigcalc/enc_seal_ephemeral (linux) | covered (executed) |
| `EcSecret.FromBytes(curve: Curve, b: []u8): crypto.Error!EcSecret` | bigcalc | bigcalc | bigcalc/enc_open_ephemeral (windows), bigcalc/enc_seal_ecdh (windows), bigcalc/key_public_p256 (windows) and 73 more | covered (executed) |
| `EcSecret.Public(&self, out: mut []u8): crypto.Error!int` | bigcalc | bigcalc | bigcalc/enc_seal_ephemeral (windows), bigcalc/key_public_p256 (windows), bigcalc/key_show_der (windows) and 9 more | covered (executed) |
| `EcSecret.Wipe(mut self)` | bigcalc | bigcalc | bigcalc/enc_open_ephemeral (windows), bigcalc/enc_seal_ecdh (windows), bigcalc/enc_seal_ephemeral (windows) and 17 more | covered (executed) |
| `crypto.EcdhShared(curve: Curve, secret: &EcSecret, peer: []u8, out: mut []u8): crypto.Error!void` | bigcalc | bigcalc | bigcalc/enc_open_ephemeral (windows), bigcalc/enc_seal_ecdh (windows), bigcalc/enc_seal_ephemeral (windows) and 3 more | covered (executed) |
| `crypto.EcdsaSign(secret: &EcSecret, digest: []u8, format: SigFormat, out: mut []u8): crypto.Error!int` | bigcalc | bigcalc | bigcalc/sign_rfc6979_der (windows), bigcalc/sign_rfc6979_fixed (windows), bigcalc/sign_rfc6979_sha384 (windows) and 55 more | covered (executed) |
| `crypto.EcdsaVerify(public: []u8, curve: Curve, digest: []u8, format: SigFormat, sig: []u8): bool` | bigcalc | bigcalc | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 61 more | covered (executed) |
| `EcP384Secret.Generate(io: Io): Canceled\|crypto.Error!EcP384Secret` | - | - | - | gap: no dogfood references it |
| `EcP384Secret.FromBytes(b: []u8): crypto.Error!EcP384Secret` | - | - | - | gap: no dogfood references it |
| `EcP384Secret.Public(&self, out: mut []u8): crypto.Error!int` | - | - | - | gap: no dogfood references it |
| `EcP384Secret.Wipe(mut self)` | - | - | - | gap: no dogfood references it |
| `crypto.EcdhP384(secret: &EcP384Secret, peer: []u8, out: mut []u8): crypto.Error!void` | - | - | - | gap: no dogfood references it |
| `crypto.EcdsaP384Sign(secret: &EcP384Secret, digest: []u8, format: SigFormat, out: mut []u8): crypto.Error!int` | - | - | - | gap: no dogfood references it |
| `crypto.EcdsaP384Verify(public: []u8, digest: []u8, format: SigFormat, sig: []u8): bool` | - | - | - | gap: no dogfood references it |
| `RsaPublic.New(modulus: []u8, exponent: u64): crypto.Error!RsaPublic from modulus` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows) and 27 more | covered (executed) |
| `RsaPrivate.New(modulus: []u8, exponent: u64, private_exponent: []u8): crypto.Error!RsaPrivate` | - | - | - | gap: no dogfood references it |
| `RsaPrivate.Public(&self): crypto.Error!RsaPublic from self` | - | - | - | gap: no dogfood references it |
| `RsaPrivate.Wipe(mut self)` | - | - | - | gap: no dogfood references it |
| `crypto.RsaOaepEncrypt(io: Io, public: &RsaPublic, h: HashKind, label: []u8, plain: []u8, out: mut []u8): Canceled\|crypto.Error!int` | - | - | - | gap: no dogfood references it |
| `crypto.RsaOaepDecrypt(private: &RsaPrivate, h: HashKind, label: []u8, cipher: []u8, out: mut []u8): crypto.Error!int` | - | - | - | gap: no dogfood references it |
| `crypto.RsaPssSign(io: Io, private: &RsaPrivate, h: HashKind, digest: []u8, out: mut []u8): Canceled\|crypto.Error!int` | - | - | - | gap: no dogfood references it |
| `crypto.RsaPkcs1v15Sign(private: &RsaPrivate, h: HashKind, digest: []u8, out: mut []u8): crypto.Error!int` | - | - | - | gap: no dogfood references it |
| `crypto.RsaVerifyPkcs1(public: &RsaPublic, h: HashKind, digest: []u8, sig: []u8): bool` | bigcalc | bigcalc | bigcalc/cert_verify_ip (windows), bigcalc/cert_verify_now (windows), bigcalc/cert_verify_ok (windows) and 13 more | covered (executed) |
| `crypto.RsaVerifyPss(public: &RsaPublic, h: HashKind, digest: []u8, sig: []u8): bool` | bigcalc | bigcalc | bigcalc/verify_rsa_pss (windows), bigcalc/verify_rsa_pss_max_salt (windows), bigcalc/verify_rsa_pss (linux) and 1 more | covered (executed) |
| `crypto.ParsePublicKey(der: []u8): crypto.Error!PublicKey from der` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 99 more | covered (executed) |
| `crypto.ParsePrivateKey(der: []u8): crypto.Error!PrivateKey` | bigcalc, chat, fetch and 1 more | bigcalc, chat, fetch and 1 more | bigcalc/enc_open_ephemeral (windows), bigcalc/enc_seal_ecdh (windows), bigcalc/key_public_ed25519 (windows) and 83 more | covered (executed) |
| `crypto.Wipe(buf: mut []u8)` | bigcalc, pack | bigcalc, pack, test: pack | bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_ephemeral (windows) and 167 more | covered (executed) |
| `crypto.Argon2id(h: &Heap, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, out: mut []u8): crypto.BadLength\|crypto.BadCost\|OutOfMemory!void` | - | - | - | exempt (EXEMPT.md line 166) |
| `crypto.Argon2idVerify(h: &Heap, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, tag: []u8): crypto.BadLength\|crypto.BadCost\|OutOfMemory!bool` | - | - | - | exempt (EXEMPT.md line 167) |
| `crypto.Argon2idAsync(h: &Heap, io: Io, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, out: mut []u8): Canceled\|crypto.BadLength\|crypto.BadCost\|OutOfMemory!void` | - | - | - | gap: no dogfood references it |
| `crypto.Argon2idVerifyAsync(h: &Heap, io: Io, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, tag: []u8): Canceled\|crypto.BadLength\|crypto.BadCost\|OutOfMemory!bool` | - | - | - | gap: no dogfood references it |
| `struct Argon2Cost {` | - | - | - | exempt (EXEMPT.md line 168) |
| `enum Curve {` | bigcalc | bigcalc | - | covered (referenced) |
| `enum HashKind {` | bigcalc, pack | bigcalc, pack | - | covered (referenced) |
| `enum SigFormat {` | bigcalc | bigcalc | - | covered (referenced) |
| `enum PublicKey {` | bigcalc | bigcalc | - | covered (referenced) |
| `enum PrivateKey {` | bigcalc | bigcalc | - | covered (referenced) |

## std.compress

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Corrupt(offset: int)` | pack | pack | - | covered (referenced) |
| `error Truncated` | pack | pack | - | covered (referenced) |
| `error TooLarge` | pack | ledgercheck, pack | - | covered (referenced) |
| `type Error = Corrupt \| Truncated \| TooLarge \| OutOfMemory` | pack | notes, pack | - | covered (referenced) |
| `compress.Inflate(a: &Arena, data: []u8, limit: int): compress.Error![]u8 from a` | pack | pack | pack/extract-sealed (windows), pack/extract-sealed-aes (windows), pack/sum-sealed (windows) and 11 more | covered (executed) |
| `compress.Gunzip(a: &Arena, data: []u8, limit: int): compress.Error![]u8 from a` | notes, pack | notes, pack | notes/client-gzip (windows), notes/client-gzip (linux), pack/verify-bad-digest (windows) and 3 more | covered (executed) |
| `compress.Deflate(a: &Arena, data: []u8): OutOfMemory![]u8 from a` | pack | pack | pack/bench (windows), pack/create-budget-compress (windows), pack/create-budget-fits (windows) and 11 more | covered (executed) |
| `compress.Gzip(a: &Arena, data: []u8): OutOfMemory![]u8 from a` | fetch, notes, pack | fetch, notes, pack | fetch/bench (windows), fetch/decoders (windows), fetch/no-decoder (windows) and 9 more | covered (executed) |
| `Inflater.New(a: &Arena): Inflater` | pack | pack | pack/archive-stream (windows), pack/archive-to-zip (windows), pack/archive-zip-limit (windows) and 13 more | covered (executed) |
| `Inflater.NewGzip(a: &Arena): Inflater` | pack | pack | fetch/decoders (windows), fetch/decoders (linux), pack/extract-bad-digest (windows) and 7 more | covered (executed) |
| `Inflater.Read(mut self, r: mut Reader, buf: mut []u8): compress.Error\|ReadError!int` | pack | pack | pack/archive-stream (windows), pack/archive-to-zip (windows), pack/archive-zip-limit (windows) and 29 more | covered (executed) |
| `Inflater.NewZlib(a: &Arena): Inflater` | pack | pack | fetch/decoders (windows), fetch/decoders (linux), pack/untar-zz (windows) and 19 more | covered (executed) |
| `Inflater.Reader(mut self, r: mut Reader, buf: mut []u8): Reader from self, r, buf` | pack | pack | fetch/decoders (windows), fetch/decoders (linux), pack/untar-gz (windows) and 21 more | covered (executed) |
| `Inflater.Cause(&self): ?compress.Error` | pack | pack | fetch/decoders (windows), fetch/decoders (linux), pack/unzlib-corrupt (windows) and 5 more | covered (executed) |
| `Inflater.Unused(&self): ?[]u8 from self` | pack | - | pack/archive-stream (windows), pack/archive-to-zip (windows), pack/archive-stream (linux) and 1 more | gap: executed, but no dogfood's own source references it |
| `compress.Zlib(a: &Arena, data: []u8): OutOfMemory![]u8 from a` | fetch, ledgercheck, pack | fetch, ledgercheck, pack | fetch/decoders (windows), fetch/decoders (linux), imgproc/proof-gray (windows) and 30 more | covered (executed) |
| `compress.Unzlib(a: &Arena, data: []u8, limit: int): compress.Error![]u8 from a` | ledgercheck, pack | ledgercheck, pack | imgproc/proof-gray (windows), imgproc/proof-large (windows), imgproc/proof-one (windows) and 33 more | covered (executed) |
| `compress.Adler32(data: []u8): u32` | pack | pack, test: pack | fetch/decoders (windows), fetch/decoders (linux), imgproc/proof-gray (windows) and 56 more | covered (executed) |
| `Adler32State.New(): Adler32State` | pack | - | - | exempt (EXEMPT.md line 177) |
| `Adler32State.Bytes(mut self, data: []u8)` | pack | - | - | exempt (EXEMPT.md line 178) |
| `Adler32State.Sum(self): u32` | pack | - | - | exempt (EXEMPT.md line 179) |
| `Encoder.New(a: &Arena, framing: Framing, level: int): OutOfMemory!Encoder from a` | pack | pack | pack/archive-zip (windows), pack/zlib-several (windows), pack/zlib-several-missing (windows) and 7 more | covered (executed) |
| `Encoder.Write(mut self, w: mut Writer, data: []u8): WriteError!void` | pack | pack | pack/archive-zip (windows), pack/zlib-several (windows), pack/zlib-several-missing (windows) and 7 more | covered (executed) |
| `Encoder.Flush(mut self, w: mut Writer): WriteError!void` | pack | pack | pack/zlib-stream (windows), pack/zlib-stream (linux) | covered (executed) |
| `Encoder.Finish(self, w: mut Writer): WriteError!void` | pack | pack | pack/archive-zip (windows), pack/zlib-several (windows), pack/zlib-store (windows) and 5 more | covered (executed) |
| `Encoder.Abandon(self)` | pack | pack | pack/zlib-several-missing (windows), pack/zlib-several-missing (linux) | covered (executed) |
| `ZstdDecoder.New(a: &Arena, window_limit: int): ZstdDecoder` | pack | pack | pack/untar-skippable (windows), pack/untar-window-limit (windows), pack/untar-zst (windows) and 15 more | covered (executed) |
| `ZstdDecoder.NewLazy(a: &Arena, window_limit: int): ZstdDecoder` | pack | - | fetch/decoders (windows), fetch/decoders (linux) | exempt (reference; executed) (EXEMPT.md line 180) |
| `ZstdDecoder.Read(mut self, r: mut Reader, buf: mut []u8): compress.Error\|ReadError!int` | pack | pack | pack/untar-skippable (windows), pack/untar-zst (windows), pack/untar-zst-checksum (windows) and 7 more | covered (executed) |
| `ZstdDecoder.Reader(mut self, r: mut Reader, buf: mut []u8): Reader from self, r, buf` | pack | pack | pack/untar-skippable (windows), pack/untar-window-limit (windows), pack/untar-zst (windows) and 15 more | covered (executed) |
| `ZstdDecoder.ReaderLazy(mut self, r: mut Reader, buf: mut []u8): Reader from self, r, buf` | pack | - | fetch/decoders (windows), fetch/decoders (linux) | exempt (reference; executed) (EXEMPT.md line 181) |
| `ZstdDecoder.Cause(&self): ?compress.Error` | pack | pack | fetch/decoders (windows), fetch/decoders (linux), pack/untar-window-limit (windows) and 7 more | covered (executed) |
| `compress.ZstdCompress(a: &Arena, data: []u8): OutOfMemory![]u8 from a` | pack | - | - | gap: no dogfood references it |
| `compress.ZstdCompressLevel(a: &Arena, data: []u8, level: int): OutOfMemory![]u8 from a` | pack | - | - | gap: no dogfood references it |
| `ZstdEncoder.New(a: &Arena, level: int): OutOfMemory!ZstdEncoder from a` | pack | - | - | gap: no dogfood references it |
| `ZstdEncoder.Write(mut self, w: mut Writer, data: []u8): WriteError!void` | pack | - | - | gap: no dogfood references it |
| `ZstdEncoder.Flush(mut self, w: mut Writer): WriteError!void` | pack | - | - | gap: no dogfood references it |
| `ZstdEncoder.Finish(self, w: mut Writer): WriteError!void` | pack | - | - | gap: no dogfood references it |
| `ZstdEncoder.Abandon(self)` | pack | - | - | gap: no dogfood references it |
| `compress.BrotliCompress(a: &Arena, data: []u8): OutOfMemory![]u8 from a` | pack | - | - | gap: no dogfood references it |
| `compress.BrotliCompressLevel(a: &Arena, data: []u8, level: int): OutOfMemory![]u8 from a` | pack | - | - | gap: no dogfood references it |
| `BrotliEncoder.New(a: &Arena, level: int): OutOfMemory!BrotliEncoder from a` | pack | - | - | gap: no dogfood references it |
| `BrotliEncoder.Write(mut self, w: mut Writer, data: []u8): WriteError!void` | pack | - | - | gap: no dogfood references it |
| `BrotliEncoder.Flush(mut self, w: mut Writer): WriteError!void` | pack | - | - | gap: no dogfood references it |
| `BrotliEncoder.Finish(self, w: mut Writer): WriteError!void` | pack | - | - | gap: no dogfood references it |
| `BrotliEncoder.Abandon(self)` | pack | - | - | gap: no dogfood references it |
| `enum Framing {` | pack | pack | - | covered (referenced) |

## std.cli

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Unknown(arg: int)` | mgrep, notes, pack and 2 more | cron, imgproc, lox and 17 more | - | covered (referenced) |
| `error Missing(field: int)` | mgrep, notes, pack and 2 more | imgproc, lox, mgrep and 5 more | - | covered (referenced) |
| `error Invalid(arg: int)` | mgrep, notes, pack and 2 more | cron, imgproc, lox and 17 more | - | covered (referenced) |
| `type Error = Unknown \| Missing \| Invalid \| OutOfMemory` | mgrep, notes, pack and 2 more | cron, imgproc, mgrep and 15 more | - | covered (referenced) |
| `cli.Args(g: mut Gen, t: Type)` | cron, mgrep, notes and 3 more | chat, cron, imgproc and 8 more | - | exempt (execution) (EXEMPT.md line 61) |
| `struct Option {` | mgrep, notes, pack and 1 more | fm | - | covered (referenced) |
| `enum Reason {` | mgrep, notes, pack and 1 more | fm, gen: fm | - | covered (referenced) |
| `error UsageError(reason: Reason, field: int, option: int, arg: int)` | mgrep, notes, pack and 1 more | fm, gen: fm | - | covered (referenced) |
| `cli.Options(g: mut Gen, t: Type, rules: []Option)` | fm, mgrep, notes and 2 more | fm | - | covered by reference (no instrumented body found) |

## std.log

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `Logger.New(w: mut Writer, level: Level): Logger from w` | kvd, notes, procman | kvd, notes, procman | kvd/bench (windows), kvd/record (windows), kvd/bench (linux) and 116 more | covered (executed) |
| `Logger.NewTimed(io: Io, w: mut Writer, level: Level): Logger from w` | kvd, notes, procman | kvd, notes, procman | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 40 more | covered (executed) |
| `Logger.NewJson(w: mut Writer, level: Level): Logger from w` | notes, procman | - | - | gap: no dogfood references it |
| `Logger.NewJsonTimed(io: Io, w: mut Writer, level: Level): Logger from w` | notes, procman | - | - | gap: no dogfood references it |
| `Logger.WithFormat(self, format: LogFormat): Logger from self` | notes, procman | - | - | gap: no dogfood references it |
| `Logger.Log[A: Fields[Format] + Plain](mut self, level: Level, const f: str, args: A): WriteError!void` | kvd, notes, procman | kvd, notes, procman | kvd/bench (windows), kvd/record (windows), kvd/sim (windows) and 104 more | covered (executed) |
| `Logger.Debug[A: Fields[Format] + Plain](mut self, const f: str, args: A): WriteError!void` | notes, procman | notes, procman | notes/import (windows), notes/import-bad-entry (windows), notes/import-conflict (windows) and 60 more | covered (executed) |
| `Logger.Info[A: Fields[Format] + Plain](mut self, const f: str, args: A): WriteError!void` | kvd, notes, procman | kvd, notes, procman | kvd/bench (windows), kvd/record (windows), kvd/sim (windows) and 44 more | covered (executed) |
| `Logger.Warn[A: Fields[Format] + Plain](mut self, const f: str, args: A): WriteError!void` | kvd, notes, procman | kvd, notes, procman | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 16 more | covered (executed) |
| `Logger.Error[A: Fields[Format] + Plain](mut self, const f: str, args: A): WriteError!void` | kvd, notes, procman | kvd, notes, procman | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 23 more | covered (executed) |
| `Logger.Json(mut self, level: Level, msg: str, attrs: []Field): WriteError!void` | notes, procman | - | - | gap: no dogfood references it |
| `Field.Str(key: str, value: str): Field from key, value` | notes, procman | - | - | gap: no dogfood references it |
| `Field.Int(key: str, value: i64): Field from key` | notes, procman | - | - | gap: no dogfood references it |
| `Field.Bool(key: str, value: bool): Field from key` | notes, procman | - | - | gap: no dogfood references it |
| `Field.Float(key: str, value: f64): Field from key` | notes, procman | - | - | gap: no dogfood references it |
| `log.Stderr(level: Level): Sink` | chat, cron, kvd and 2 more | chat, cron, kvd and 1 more | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 91 more | covered (executed) |
| `log.Stdout(level: Level): Sink` | kvd, notes, procman | kvd | kvd/demo-timeouts (windows), kvd/demo-timeouts (linux) | covered (executed) |
| `log.ToFile(f: &Mutex[fs.File], level: Level): Sink from f` | cron, notes, procman | cron | cron/bench (windows), cron/run-detach (windows), cron/run-interrupt (windows) and 19 more | covered (executed) |
| `struct Sink {` | cron, kvd, notes and 1 more | chat, cron, kvd | - | covered (referenced) |
| `Sink.WithFormat(self, format: LogFormat): Sink from self` | notes, procman | - | - | gap: no dogfood references it |
| `Sink.WithClock(self, io: Io): Sink from self` | notes, procman | - | - | gap: no dogfood references it |
| `Sink.Log[A: Fields[Format] + Plain](&self, io: Io, level: Level, const f: str, args: A): WriteError!void` | kvd, notes, procman | kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 91 more | covered (executed) |
| `Sink.Debug[A: Fields[Format] + Plain](&self, io: Io, const f: str, args: A): WriteError!void` | kvd, notes, procman | kvd | kvd/demo (windows), kvd/demo-admin (windows), kvd/demo-hold (windows) and 11 more | covered (executed) |
| `Sink.Info[A: Fields[Format] + Plain](&self, io: Io, const f: str, args: A): WriteError!void` | chat, cron, kvd and 2 more | chat, cron, kvd | chat/bad-hex (windows), chat/bad-script (windows), chat/basic (windows) and 87 more | covered (executed) |
| `Sink.Warn[A: Fields[Format] + Plain](&self, io: Io, const f: str, args: A): WriteError!void` | chat, cron, kvd and 2 more | chat, cron, kvd | chat/web-origin (windows), chat/web-wait (windows), chat/web-origin (linux) and 12 more | covered (executed) |
| `Sink.Error[A: Fields[Format] + Plain](&self, io: Io, const f: str, args: A): WriteError!void` | chat, cron, kvd and 2 more | chat, cron, kvd | chat/web-bad-addr (windows), chat/web-bad-addr (linux), cron/sim-log-fault (windows) and 3 more | covered (executed) |
| `Sink.Json(&self, io: Io, level: Level, msg: str, attrs: []Field): WriteError!void` | notes, procman | - | - | gap: no dogfood references it |
| `enum Level {` | cron, kvd, notes and 1 more | chat, cron, kvd and 3 more | - | covered (referenced) |
| `enum LogFormat {` | notes, procman | - | - | gap: no dogfood references it |
| `enum FieldValue {` | notes, procman | - | - | gap: no dogfood references it |
| `struct Field {` | notes, procman | - | - | gap: no dogfood references it |

## std.codegen

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `codegen.Snake(a: &Arena, name: str): OutOfMemory!str from a` | - | - | - | gap: no dogfood references it |
| `codegen.Pascal(a: &Arena, name: str): OutOfMemory!str from a` | - | - | - | gap: no dogfood references it |
| `codegen.IsKeyword(w: str): bool` | - | - | - | gap: no dogfood references it |
| `codegen.SafeIdent(a: &Arena, name: str): OutOfMemory!str from a` | - | - | - | gap: no dogfood references it |
| `codegen.Directive(doc: str, key: str): ?str from doc` | - | - | - | gap: no dogfood references it |

## std.dyn

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `dyn.Of(g: mut Gen, i: Type)` | lox | lox | - | exempt (execution) (EXEMPT.md line 65) |
| `dyn.OfShared(g: mut Gen, i: Type)` | - | - | - | gap: no dogfood references it |
| `Ref.Of[T](x: mut T): Ref from x` | lox | lox, gen: lox | lox/arith (windows), lox/bench (windows), lox/compile-errors (windows) and 49 more | covered (executed) |
| `Ref.Mut[T](mut self): mut T from self` | lox | lox, gen: lox | lox/bench (windows), lox/control (windows), lox/define (windows) and 23 more | covered (executed) |
| `Ref.Get[T](&self): &T from self` | lox | lox, gen: lox | lox/bench (windows), lox/control (windows), lox/define (windows) and 23 more | covered (executed) |
| `Ref.Is[T](&self): bool` | lox | lox | lox/gc-pressure (windows), lox/gc-stress (windows), lox/profile (windows) and 3 more | covered (executed) |
| `SharedRef.Of[T: Share](x: &T): SharedRef from x` | - | - | - | gap: no dogfood references it |
| `SharedRef.Get[T](&self): &T from self` | - | - | - | gap: no dogfood references it |
| `SharedRef.Is[T](&self): bool` | - | - | - | gap: no dogfood references it |

## std.dyn.erased

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `Key[T](): u64` | lox | lox | - | covered by reference (no instrumented body found) (EXEMPT.md line 69) |

## std.sim

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error ReplayDiverged` | raft | - | - | gap: no dogfood references it |
| `const DefaultNetFaults: NetFaults = NetFaults(latency_lo: core.DurationOf(LatLo), latency_hi: core.DurationOf(LatHi), ..zero)` | raft | fetch, relay | - | covered (referenced) |
| `const DefaultRecordOptions: RecordOptions = RecordOptions(ordered_concurrent: false, sealed: 0)` | raft | - | - | gap: no dogfood references it |
| `const DefaultReplayOptions: ReplayOptions = ReplayOptions(ordered_concurrent: true, barrier_timeout: core.DurationOf(DefaultBarrierTimeoutNs), sealed: 0)` | raft | - | - | gap: no dogfood references it |
| `Sim.New(a: &Arena, seed: u64): OutOfMemory!Sim from a` | cron, fetch, kvd and 4 more | cron, fetch, fm and 19 more | cron/bench (windows), cron/sim-bad-fault (windows), cron/sim-lock-fault (windows) and 119 more | covered (executed) |
| `Sim.Io(&self): Io` | cron, fetch, kvd and 4 more | cron, fetch, fm and 19 more | cron/bench (windows), cron/sim-lock-fault (windows), cron/sim-log-fault (windows) and 113 more | covered (executed) |
| `Sim.Arena(&self): &Arena from self` | kvd, raft | kvd, raft | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 47 more | covered (executed) |
| `Sim.Advance(mut self, d: time.Duration)` | kvd, raft | kvd, raft | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 9 more | covered (executed) |
| `Sim.Run(mut self)` | kvd, raft | kvd, raft | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 45 more | covered (executed) |
| `Sim.CrashAfterRandomOps(mut self)` | kvd, raft, recovery | kvd, raft, recovery and 5 more | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 13 more | covered (executed) |
| `Sim.Restart(mut self): Io` | kvd, ledger, raft and 1 more | kvd, ledger, raft and 7 more | kvd/sim (windows), kvd/sim-carriers16 (windows), kvd/sim-seed (windows) and 27 more | covered (executed) |
| `Sim.FailNext(mut self, op: Op, f: Fault)` | cron, fetch, kvd and 2 more | cron, fetch, fm and 12 more | cron/sim-lock-fault (windows), cron/sim-log-fault (windows), cron/sim-lock-fault (linux) and 33 more | covered (executed) |
| `Sim.SetNetFaults(mut self, f: NetFaults)` | fetch, raft, relay | fetch, relay | fetch/sim-h3-loss (windows), fetch/sim-h3-loss (linux), relay/sim-loss (windows) and 1 more | covered (executed) |
| `Sim.Blackhole(mut self, port: int, on: bool)` | raft | - | - | exempt (EXEMPT.md line 200) |
| `Sim.Rebind(mut self, port: int)` | raft | - | - | exempt (EXEMPT.md line 201) |
| `Sim.TermInput(mut self, data: []u8, after: time.Duration): OutOfMemory!void` | raft | fm | fm/selftest (windows), fm/selftest (linux) | covered (executed) |
| `Sim.Free(self)` | cron, fetch, kvd and 4 more | cron, fetch, fm and 19 more | cron/bench (windows), cron/sim-bad-fault (windows), cron/sim-lock-fault (windows) and 119 more | covered (executed) |
| `Recorder.New(inner: Io): OutOfMemory!Recorder` | kvd, raft | kvd, raft | kvd/record (windows), kvd/record (linux), raft/bench (windows) and 37 more | covered (executed) |
| `Recorder.NewWith(inner: Io, opts: RecordOptions): OutOfMemory!Recorder` | raft | - | - | gap: no dogfood references it |
| `Recorder.Io(&self): Io` | kvd, raft | kvd, raft | kvd/record (windows), kvd/record (linux), raft/bench (windows) and 37 more | covered (executed) |
| `Recorder.Log(&self, a: &Arena): OutOfMemory![]u8 from a` | kvd, raft | kvd, raft | kvd/record (windows), kvd/record (linux), raft/bench (windows) and 35 more | covered (executed) |
| `Recorder.Free(self)` | kvd, raft | kvd, raft | kvd/record (windows), kvd/record (linux), raft/bench (windows) and 37 more | covered (executed) |
| `Replayer.New(log: []u8): OutOfMemory!Replayer` | kvd, raft | kvd, raft | kvd/record (windows), kvd/replay (windows), kvd/record (linux) and 43 more | covered (executed) |
| `Replayer.NewWith(log: []u8, opts: ReplayOptions): OutOfMemory!Replayer` | raft | - | - | gap: no dogfood references it |
| `Replayer.WithOrderedReplay(log: []u8): OutOfMemory!Replayer` | raft | - | - | gap: no dogfood references it |
| `Replayer.Io(&self): Io` | kvd, raft | kvd, raft | kvd/record (windows), kvd/replay (windows), kvd/record (linux) and 43 more | covered (executed) |
| `Replayer.Diverged(&self): bool` | kvd, raft | kvd, raft | kvd/record (windows), kvd/replay (windows), kvd/record (linux) and 41 more | covered (executed) |
| `Replayer.Check(&self): ReplayDiverged!void` | raft | - | - | gap: no dogfood references it |
| `Replayer.Events(&self, a: &Arena): OutOfMemory![]OpEvent from a` | raft | - | - | gap: no dogfood references it |
| `Replayer.Done(&self): bool` | kvd, raft | kvd, raft | kvd/record (windows), kvd/replay (windows), kvd/record (linux) and 41 more | covered (executed) |
| `Replayer.Free(self)` | kvd, raft | kvd, raft | kvd/record (windows), kvd/replay (windows), kvd/record (linux) and 43 more | covered (executed) |
| `sim.TagTask(io: Io, label: str)` | raft | - | - | gap: no dogfood references it |
| `enum Op {` | cron, fetch, kvd and 1 more | cron, fetch, fm and 12 more | - | covered (referenced) |
| `enum Fault {` | cron, fetch, kvd and 1 more | cron, fetch, fm and 12 more | - | covered (referenced) |
| `struct NetFaults {` | raft | fetch, relay | - | covered (referenced) |
| `struct RecordOptions {` | raft | - | - | gap: no dogfood references it |
| `struct ReplayOptions {` | raft | - | - | gap: no dogfood references it |
| `struct OpEvent {` | raft | - | - | gap: no dogfood references it |

## std.db.sqlite

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Sqlite(code: i32)` | notes | notes, gen: ledger | - | covered (referenced) |
| `error Busy` | notes | notes, gen: ledger | - | covered (referenced) |
| `error Misuse` | notes | notes, gen: ledger | - | covered (referenced) |
| `error Interrupted` | notes | gen: ledger | - | gap: referenced only by generated code (gen/) of ledger |
| `type Error = Sqlite \| Busy \| Misuse \| OutOfMemory \| Canceled \| Interrupted` | notes | notes | - | covered (referenced) |
| `sqlite.Open(a: &Arena, io: Io, path: str): sqlite.Error!Db` | notes | notes, test: notes | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 67 more | covered (executed) |
| `Db.Prepare(&self, a: &Arena, io: Io, sql: str): sqlite.Error!Stmt from self, a` | notes | ledger, notes, test: notes | ledger/audit (windows), ledger/power-cut (windows), ledger/audit (linux) and 33 more | covered (executed) |
| `Db.Exec(&self, io: Io, sql: str): sqlite.Error!void` | notes | ledger, notes, test: ledger and 2 more | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 67 more | covered (executed) |
| `Db.Begin(&self, io: Io): sqlite.Error!void` | notes | ledger, test: ledger | - | gap: referenced, not executed by any case |
| `Db.BeginImmediate(&self, io: Io): sqlite.Error!void` | notes | ledger, test: ledger, gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 25 more | covered (executed) |
| `Db.Commit(&self, io: Io): sqlite.Error!void` | notes | ledger, test: ledger, gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 25 more | covered (executed) |
| `Db.Rollback(&self, io: Io): sqlite.Error!void` | notes | - | - | gap: no dogfood references it |
| `Db.SetBusyTimeout(&self, io: Io, millis: i32): sqlite.Error!void` | notes | - | - | gap: no dogfood references it |
| `Db.EnableWal(&self, io: Io, sync: SyncMode): sqlite.Error!void` | notes | ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 27 more | covered (executed) |
| `Db.Interrupt(&self)` | notes | - | - | gap: no dogfood references it |
| `Db.SetTimeLimit(&self, limit: time.Duration)` | notes | - | - | gap: no dogfood references it |
| `Db.SetStepLimit(&self, steps: i64)` | notes | - | - | gap: no dogfood references it |
| `Db.Changes(&self): i64` | notes | ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 23 more | covered (executed) |
| `Db.LastInsertRowId(&self): i64` | notes | - | - | gap: no dogfood references it |
| `Db.Close(self)` | notes | ledger, notes, test: ledger and 1 more | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 67 more | covered (executed) |
| `Stmt.BindNull(mut self, i: int): sqlite.Error!void` | notes | - | - | gap: no dogfood references it |
| `Stmt.BindInt(mut self, i: int, v: i64): sqlite.Error!void` | notes | ledger, notes, gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 43 more | covered (executed) |
| `Stmt.BindFloat(mut self, i: int, v: f64): sqlite.Error!void` | notes | - | - | gap: no dogfood references it |
| `Stmt.BindText(mut self, i: int, s: str): sqlite.Error!void` | notes | ledger, notes, gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 55 more | covered (executed) |
| `Stmt.BindBlob(mut self, i: int, data: []u8): sqlite.Error!void` | notes | gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 25 more | gap: referenced only by generated code (gen/) of ledger |
| `Stmt.ClearBindings(mut self)` | notes | - | - | gap: no dogfood references it |
| `Stmt.Step(mut self, io: Io): sqlite.Error!bool` | notes | ledger, notes, gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 57 more | covered (executed) |
| `Stmt.ColumnCount(&self): int` | notes | gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 17 more | gap: referenced only by generated code (gen/) of ledger |
| `Stmt.ColumnName(&self, col: int): str from self` | notes | gen: ledger | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 17 more | gap: referenced only by generated code (gen/) of ledger |
| `Stmt.ColumnType(&self, col: int): ValueKind` | notes | - | - | gap: no dogfood references it |
| `Stmt.IsNull(&self, col: int): bool` | notes | - | - | gap: no dogfood references it |
| `Stmt.Int(&self, col: int): i64` | notes | notes, test: notes | notes/backup (windows), notes/backup-locked (windows), notes/bench (windows) and 23 more | covered (executed) |
| `Stmt.Float(&self, col: int): f64` | notes | - | - | gap: no dogfood references it |
| `Stmt.Str(&self, col: int): str from self` | notes | ledger, notes, test: notes | ledger/audit (windows), ledger/power-cut (windows), ledger/audit (linux) and 27 more | covered (executed) |
| `Stmt.Blob(&self, col: int): []u8 from self` | notes | test: notes | - | gap: referenced only by tests or generated code |
| `Stmt.Reset(mut self)` | notes | ledger, notes, test: notes | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 29 more | covered (executed) |
| `Stmt.Close(self)` | notes | ledger, notes, test: notes and 1 more | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 57 more | covered (executed) |
| `WalPool.Open(h: &Heap, a: &Arena, io: Io, path: str, o: &WalOptions): sqlite.Error!WalPool from h` | notes | - | - | gap: no dogfood references it |
| `WalPool.Writer(&self, io: Io): sqlite.Error!WalConn from self` | notes | - | - | gap: no dogfood references it |
| `WalPool.Reader(&self, io: Io): sqlite.Error!WalConn from self` | notes | - | - | gap: no dogfood references it |
| `WalPool.Close(self)` | notes | - | - | gap: no dogfood references it |
| `WalConn.Db(&self): &Db from self` | notes | - | - | gap: no dogfood references it |
| `WalConn.Release(self)` | notes | - | - | gap: no dogfood references it |
| `enum ValueKind {` | notes | - | - | gap: no dogfood references it |
| `enum SyncMode {` | notes | ledger | - | covered (referenced) |
| `struct WalOptions {` | notes | - | - | gap: no dogfood references it |

## std.big

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error TooLarge` | bigcalc | bigcalc | - | covered (referenced) |
| `type Error = ParseError \| TooLarge \| OutOfMemory` | bigcalc | bigcalc | - | covered (referenced) |
| `big.FromI64(a: &Arena, x: i64): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 17 more | covered (executed) |
| `big.FromBytes(a: &Arena, b: []u8): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/cert_der_leaf (windows), bigcalc/cert_show_chain (windows) and 13 more | covered (executed) |
| `big.FromWords(words: []u64, negative: bool): Int from words` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 23 more | covered (executed) |
| `big.Parse(a: &Arena, s: str, base: int, max_digits: int): big.Error!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 49 more | covered (executed) |
| `Int.Clone(&self, a: &Arena): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 25 more | covered (executed) |
| `Int.Words(&self): []u64 from self` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 25 more | covered (executed) |
| `Int.Add(&self, a: &Arena, y: &Int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 19 more | covered (executed) |
| `Int.Sub(&self, a: &Arena, y: &Int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 11 more | covered (executed) |
| `Int.Mul(&self, a: &Arena, y: &Int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 19 more | covered (executed) |
| `Int.DivMod(&self, a: &Arena, y: &Int): OutOfMemory!(q: Int, r: Int) from a` | bigcalc | bigcalc | bigcalc/calc_arith (windows), bigcalc/run_wide (windows), bigcalc/calc_arith (linux) and 1 more | covered (executed) |
| `Int.Mod(&self, a: &Arena, m: &Int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/run_wide (windows) and 3 more | covered (executed) |
| `Int.ModPow(&self, a: &Arena, e: &Int, m: &Int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/run_script (windows) and 5 more | covered (executed) |
| `Int.ModInverse(&self, a: &Arena, m: &Int): OutOfMemory!?Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/err_no_inverse (windows) and 7 more | covered (executed) |
| `Int.Gcd(&self, a: &Arena, y: &Int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/run_wide (windows) and 3 more | covered (executed) |
| `Int.Sqrt(&self, a: &Arena): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_numtheory (windows), bigcalc/run_wide (windows) and 3 more | covered (executed) |
| `Int.Shl(&self, a: &Arena, n: int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/run_boundaries (windows), bigcalc/calc_bits (linux) and 1 more | covered (executed) |
| `Int.Shr(&self, a: &Arena, n: int): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/run_wide (windows), bigcalc/calc_bits (linux) and 1 more | covered (executed) |
| `Int.Neg(&self, a: &Arena): OutOfMemory!Int from a` | bigcalc | bigcalc | bigcalc/calc_arith (windows), bigcalc/calc_bits (windows), bigcalc/calc_numtheory (windows) and 11 more | covered (executed) |
| `Int.Cmp(&self, y: &Int): int` | bigcalc | bigcalc | bigcalc/run_script (windows), bigcalc/run_script (linux) | covered (executed) |
| `Int.Sign(&self): int` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 33 more | covered (executed) |
| `Int.BitLen(&self): int` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 41 more | covered (executed) |
| `Int.Bit(&self, i: int): bool` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/calc_bits (linux) | covered (executed) |
| `Int.ToI64(&self): ?i64` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 35 more | covered (executed) |
| `Int.ToF64(&self): f64` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/calc_bits (linux) | covered (executed) |
| `Int.Bytes(&self, a: &Arena): OutOfMemory![]u8 from a` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/calc_bits (linux) | covered (executed) |
| `Int.Text(&self, a: &Arena, base: int): OutOfMemory!str from a` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/cert_der_leaf (windows), bigcalc/cert_show_chain (windows) and 13 more | covered (executed) |
| `Int.Format(&self, w: mut Writer): WriteError!void` | bigcalc | bigcalc | bigcalc/bench (windows), bigcalc/calc_arith (windows), bigcalc/calc_bits (windows) and 17 more | covered (executed) |

## std.encoding

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error BadInput(offset: int)` | bigcalc, textkit | bigcalc, textkit | - | covered (referenced) |
| `error UnknownLabel` | textkit | textkit | - | covered (referenced) |
| `error Unsupported` | textkit | textkit | - | covered (referenced) |
| `error TooLarge` | bigcalc | bigcalc, textkit | - | covered (referenced) |
| `type Error = BadInput \| UnknownLabel \| Unsupported \| TooLarge` | bigcalc, textkit | bigcalc, chat, fetch and 3 more | - | covered (referenced) |
| `encoding.Base64Encode(a: &Arena, data: []u8, alphabet: Alphabet): OutOfMemory!str from a` | bigcalc, fetch, ledgercheck and 1 more | bigcalc, fetch, ledgercheck and 1 more | bigcalc/calc_bits (windows), bigcalc/enc_seal_128 (windows), bigcalc/enc_seal_random_nonce (windows) and 25 more | covered (executed) |
| `encoding.Base64Decode(a: &Arena, s: str, alphabet: Alphabet): encoding.Error\|OutOfMemory![]u8 from a` | bigcalc, ledgercheck | bigcalc, ledgercheck | bigcalc/calc_bits (windows), bigcalc/enc_open_256_armor (windows), bigcalc/enc_open_wrong_aad (windows) and 23 more | covered (executed) |
| `encoding.Base64EncodeTo(dst: mut []u8, data: []u8, alphabet: Alphabet): int` | bigcalc, pack, textkit | bigcalc, pack, textkit | bigcalc/encode_base64 (windows), bigcalc/encode_base64url (windows), bigcalc/encode_large (windows) and 49 more | covered (executed) |
| `encoding.Base64DecodeTo(dst: mut []u8, s: str, alphabet: Alphabet): encoding.Error!int` | bigcalc, pack | bigcalc, pack | bigcalc/decode_bad_base64 (windows), bigcalc/decode_base64url (windows), bigcalc/decode_bad_base64 (linux) and 41 more | covered (executed) |
| `encoding.Base64Len(n: int, alphabet: Alphabet): int` | bigcalc, pack, textkit | bigcalc, pack, textkit | bigcalc/calc_bits (windows), bigcalc/enc_seal_128 (windows), bigcalc/enc_seal_random_nonce (windows) and 87 more | covered (executed) |
| `encoding.HexEncode(a: &Arena, data: []u8): OutOfMemory!str from a` | bigcalc, fetch, ledgercheck and 1 more | bigcalc, fetch, ledgercheck and 3 more | bigcalc/calc_bits (windows), bigcalc/cert_der_leaf (windows), bigcalc/cert_der_pem (windows) and 97 more | covered (executed) |
| `encoding.HexDecode(a: &Arena, s: str): encoding.Error\|OutOfMemory![]u8 from a` | bigcalc, edgecache, ledgercheck | bigcalc, edgecache, ledgercheck | bigcalc/calc_bits (windows), bigcalc/enc_open_128 (windows), bigcalc/enc_open_256_armor (windows) and 43 more | covered (executed) |
| `encoding.PercentEncode(a: &Arena, s: []u8, set: PercentSet): OutOfMemory!str from a` | fetch | fetch | fetch/url-escape (windows), fetch/url-escape (linux) | covered (executed) |
| `encoding.PercentDecode(a: &Arena, s: str): OutOfMemory![]u8 from a` | fetch | fetch | fetch/url-escape (windows), fetch/url-escape (linux) | covered (executed) |
| `PercentSet.Has(self, b: u8): bool` | - | - | - | exempt (EXEMPT.md line 185) |
| `encoding.Lookup(label: str): encoding.UnknownLabel\|encoding.Unsupported!Encoding` | textkit | textkit | textkit/convert-bad-dump (windows), textkit/convert-base64 (windows), textkit/convert-base64-tail (windows) and 159 more | covered (executed) |
| `Encoding.Name(self): str` | textkit | textkit | textkit/convert-bad-dump (windows), textkit/convert-base64 (windows), textkit/convert-base64-tail (windows) and 149 more | covered (executed) |
| `Encoding.Decode(self, a: &Arena, bytes: []u8): OutOfMemory!str from a` | textkit | textkit | textkit/sentences-from (windows), textkit/sentences-from (linux) | covered (executed) |
| `Encoding.DecodeStrict(self, a: &Arena, bytes: []u8): encoding.BadInput\|OutOfMemory!str from a` | - | - | - | gap: no dogfood references it |
| `Encoding.DecodeKeepBom(self, a: &Arena, bytes: []u8): OutOfMemory!str from a` | - | - | - | exempt (EXEMPT.md line 186) |
| `Encoding.Encode(self, a: &Arena, s: str): encoding.BadInput\|encoding.Unsupported\|OutOfMemory![]u8 from a` | textkit | textkit | textkit/convert-base64 (windows), textkit/convert-base64-tail (windows), textkit/convert-hex-stream (windows) and 137 more | covered (executed) |
| `Encoding.Decoder(self): Decoder` | textkit | textkit | textkit/convert-base64 (windows), textkit/convert-base64-tail (windows), textkit/convert-hex-stream (windows) and 143 more | covered (executed) |
| `Decoder.Push(mut self, a: &Arena, chunk: []u8, last: bool): OutOfMemory!str from a` | textkit | textkit | textkit/convert-base64 (windows), textkit/convert-base64-tail (windows), textkit/convert-hex-stream (windows) and 137 more | covered (executed) |
| `Encoding.StrictDecoder(self): StrictDecoder` | textkit | textkit | textkit/convert-strict (windows), textkit/convert-strict-limit (windows), textkit/convert-strict-ok (windows) and 3 more | covered (executed) |
| `StrictDecoder.Push(mut self, dst: mut []u8, chunk: []u8): encoding.BadInput\|encoding.TooLarge!str from dst` | textkit | textkit | textkit/convert-strict (windows), textkit/convert-strict-ok (windows), textkit/convert-strict (linux) and 1 more | covered (executed) |
| `StrictDecoder.Finish(mut self, dst: mut []u8): encoding.BadInput\|encoding.TooLarge!str from dst` | textkit | textkit | textkit/convert-strict (windows), textkit/convert-strict-ok (windows), textkit/convert-strict (linux) and 1 more | covered (executed) |
| `Encoding.Of(codec: Codec): Encoding` | - | - | - | exempt (EXEMPT.md line 187) |
| `encoding.ParsePem(a: &Arena, text: str into a): encoding.Error\|OutOfMemory!List[PemBlock] from a, text` | bigcalc, chat, fetch and 1 more | bigcalc, chat, fetch and 1 more | bigcalc/cert_der_pem (windows), bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows) and 161 more | covered (executed) |
| `encoding.FormatPem(w: mut Writer, label: str, der: []u8): WriteError!void` | bigcalc | bigcalc | bigcalc/key_public_ed25519 (windows), bigcalc/key_public_p256 (windows), bigcalc/key_public_rsa (windows) and 3 more | covered (executed) |
| `encoding.DerRead(data: []u8): encoding.Error!(value: DerValue, rest: []u8) from data` | bigcalc | bigcalc | bigcalc/cert_der_deep (windows), bigcalc/cert_der_leaf (windows), bigcalc/cert_der_pem (windows) and 169 more | covered (executed) |
| `DerValue.Children(&self): DerIter from self.content` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 139 more | covered (executed) |
| `DerIter.Next(mut self): encoding.Error!?DerValue from self.data` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 139 more | covered (executed) |
| `DerValue.Integer(&self): encoding.Error![]u8 from self.content` | bigcalc | bigcalc | bigcalc/cert_der_leaf (windows), bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows) and 129 more | covered (executed) |
| `DerValue.BitString(&self): encoding.Error![]u8 from self.content` | bigcalc | bigcalc | bigcalc/cert_show_chain (windows), bigcalc/key_show_rsa1024 (windows), bigcalc/cert_show_chain (linux) and 1 more | covered (executed) |
| `DerValue.Boolean(&self): encoding.Error!bool` | bigcalc | bigcalc | bigcalc/cert_der_leaf (windows), bigcalc/cert_show_chain (windows), bigcalc/verify_p384_tampered (windows) and 5 more | covered (executed) |
| `DerWriter.New(a: &Arena): DerWriter from a` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/key_public_ed25519 (windows), bigcalc/key_public_p256 (windows) and 3 more | covered (executed) |
| `DerWriter.Begin(mut self, tag: u32): OutOfMemory!void` | bigcalc | bigcalc | bigcalc/key_public_ed25519 (windows), bigcalc/key_public_p256 (windows), bigcalc/key_public_ed25519 (linux) and 1 more | covered (executed) |
| `DerWriter.End(mut self): encoding.Error!void` | bigcalc | bigcalc | bigcalc/key_public_ed25519 (windows), bigcalc/key_public_p256 (windows), bigcalc/key_public_ed25519 (linux) and 1 more | covered (executed) |
| `DerWriter.Primitive(mut self, tag: u32, content: []u8): OutOfMemory!void` | bigcalc | bigcalc | bigcalc/key_public_ed25519 (windows), bigcalc/key_public_p256 (windows), bigcalc/key_public_ed25519 (linux) and 1 more | covered (executed) |
| `DerWriter.Integer(mut self, magnitude: []u8): OutOfMemory!void` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/calc_bits (linux) | covered (executed) |
| `DerWriter.Bytes(self): encoding.Error![]u8` | bigcalc | bigcalc | bigcalc/calc_bits (windows), bigcalc/key_public_ed25519 (windows), bigcalc/key_public_p256 (windows) and 3 more | covered (executed) |
| `enum PercentSet {` | - | fetch | - | covered (referenced) |
| `struct PemBlock {` | bigcalc | bigcalc, chat, fetch and 1 more | - | covered (referenced) |
| `struct DerValue {` | bigcalc | bigcalc | - | covered (referenced) |
| `struct Codec {` | - | - | - | exempt (EXEMPT.md line 188) |

## std.encoding.cjk

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `cjk.Lookup(label: str): encoding.UnknownLabel!encoding.Encoding` | - | - | - | exempt (EXEMPT.md line 192) |

## std.uuid

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `struct Uuid {` | - | - | - | gap: no dogfood references it |
| `const TextLen: int = 36` | - | - | - | gap: no dogfood references it |
| `error BadLength(want: int, got: int)` | - | - | - | gap: no dogfood references it |
| `error BadSeparator(offset: int)` | - | - | - | gap: no dogfood references it |
| `error BadDigit(offset: int)` | - | - | - | gap: no dogfood references it |
| `error TooSmall(got: int)` | - | - | - | gap: no dogfood references it |
| `uuid.FromBytes(octets: [16]u8): Uuid` | - | - | - | gap: no dogfood references it |
| `Uuid.Bytes(&self): [16]u8` | - | - | - | gap: no dogfood references it |
| `Uuid.IsNil(&self): bool` | - | - | - | gap: no dogfood references it |
| `uuid.Parse(s: str): BadLength\|BadSeparator\|BadDigit!Uuid` | - | - | - | gap: no dogfood references it |
| `uuid.ParseCompact(s: str): BadLength\|BadDigit!Uuid` | - | - | - | gap: no dogfood references it |
| `Uuid.WriteText(&self, dst: mut []u8): TooSmall!str from dst` | - | - | - | gap: no dogfood references it |
| `Uuid.Eq(&self, other: &Uuid): bool` | - | - | - | gap: no dogfood references it |
| `Uuid.Hash(&self, h: mut Hasher)` | - | - | - | gap: no dogfood references it |
| `Uuid.Format(&self, w: mut Writer): WriteError!void` | - | - | - | gap: no dogfood references it |

## std.url

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error BadUrl(offset: int)` | fetch | fetch | - | covered (referenced) |
| `error BadHost` | fetch | fetch | - | covered (referenced) |
| `error IdnaUnsupported` | fetch | fetch | - | covered (referenced) |
| `type Error = BadUrl \| BadHost \| IdnaUnsupported` | fetch | chat, fetch, test: relay | - | covered (referenced) |
| `url.Parse(a: &Arena, input: str into a, base: ?&Url): url.Error\|OutOfMemory!Url from a, input` | chat, edgecache, fetch and 1 more | chat, edgecache, fetch and 2 more | chat/web (windows), chat/web-bad-addr (windows), chat/web-errors (windows) and 225 more | covered (executed) |
| `Url.Href(&self): str from self` | edgecache, fetch | edgecache, fetch | edgecache/evict (windows), edgecache/hot (windows), edgecache/keys (windows) and 19 more | covered (executed) |
| `Url.Scheme(&self): str from self` | edgecache, fetch | edgecache, fetch | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 219 more | covered (executed) |
| `Url.Username(&self): str from self` | edgecache, fetch | edgecache, fetch | edgecache/evict (windows), edgecache/hot (windows), edgecache/keys (windows) and 21 more | covered (executed) |
| `Url.Password(&self): str from self` | edgecache, fetch | edgecache, fetch | edgecache/evict (windows), edgecache/hot (windows), edgecache/keys (windows) and 19 more | covered (executed) |
| `Url.Host(&self): Host from self` | fetch | fetch | fetch/url-base-set (windows), fetch/url-idna (windows), fetch/url-ipv6 (windows) and 7 more | covered (executed) |
| `Url.Hostname(&self): str from self` | edgecache, fetch | edgecache, fetch | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 215 more | covered (executed) |
| `Url.Port(&self): ?u16` | fetch | fetch | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 197 more | covered (executed) |
| `Url.Path(&self): str from self` | fetch, relay | fetch, relay | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 203 more | covered (executed) |
| `Url.Query(&self): str from self` | fetch, relay | fetch, relay | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 191 more | covered (executed) |
| `Url.Fragment(&self): str from self` | fetch | fetch | fetch/url-base-set (windows), fetch/url-idna (windows), fetch/url-ipv6 (windows) and 7 more | covered (executed) |
| `Url.Origin(&self, a: &Arena): OutOfMemory!str from a` | edgecache, fetch | edgecache, fetch | edgecache/evict (windows), edgecache/hot (windows), edgecache/keys (windows) and 19 more | covered (executed) |
| `Url.Set(&self, a: &Arena, part: Part, value: str): url.Error\|OutOfMemory!Url from a` | fetch | fetch | fetch/echo-request (windows), fetch/url-base-set (windows), fetch/echo-request (linux) and 1 more | covered (executed) |
| `Url.Format(&self, w: mut Writer): WriteError!void` | fetch | fetch | fetch/url-base-set (windows), fetch/url-idna (windows), fetch/url-ipv6 (windows) and 7 more | covered (executed) |
| `url.ParseQuery(a: &Arena, s: str): OutOfMemory!List[(name: str, value: str)] from a` | chat, fetch | chat, fetch | chat/web (windows), chat/web-errors (windows), chat/web-h2 (windows) and 25 more | covered (executed) |
| `url.FormatQuery(a: &Arena, pairs: [](name: str, value: str)): OutOfMemory!str from a` | fetch | fetch | fetch/alt-svc (windows), fetch/bad-url (windows), fetch/bench (windows) and 161 more | covered (executed) |
| `url.DomainToAscii(a: &Arena, domain: str, strict: bool): url.Error\|OutOfMemory!str from a` | edgecache, fetch | edgecache, fetch | edgecache/certificate (windows), edgecache/early (windows), edgecache/late (windows) and 7 more | covered (executed) |
| `url.DomainToUnicode(a: &Arena, domain: str): OutOfMemory!str from a` | fetch | fetch | fetch/url-idna (windows), fetch/url-idna (linux) | covered (executed) |
| `enum Host {` | fetch | fetch | - | covered (referenced) |
| `enum Part {` | fetch | fetch | - | covered (referenced) |

## std.websocket

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Protocol(code: u16)` | fetch | fetch | - | covered (referenced) |
| `error TooLarge` | fetch | fetch | - | covered (referenced) |
| `error PeerClosed(code: u16)` | fetch | chat, fetch | - | covered (referenced) |
| `error Handshake(status: int)` | fetch | fetch | - | covered (referenced) |
| `type Error = Protocol \| TooLarge \| PeerClosed \| Handshake \| net.Error \| http.NoSecureTransport \| OutOfMemory` | fetch | chat, fetch | - | covered (referenced) |
| `websocket.Accept(h: &Heap, io: Io, req: &http.Request, t: http.Taken, protocols: []str, const allow: fn(origin: str): bool): websocket.Error!Conn from h, t` | chat | chat | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 13 more | covered (executed) |
| `websocket.AcceptWith(h: &Heap, io: Io, req: &http.Request, t: http.Taken, protocols: []str, opts: Options, const allow: fn(origin: str): bool): websocket.Error!Conn from h, t` | - | - | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 13 more | gap: executed, but no dogfood's own source references it |
| `websocket.Dial(h: &Heap, a: &Arena, io: Io, u: &url.Url, o: &Options): websocket.Error!Conn from h` | chat, fetch | chat, fetch | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 29 more | covered (executed) |
| `Conn.Send(&self, io: Io, kind: Kind, data: []u8): websocket.Error!void` | chat, fetch | chat, fetch | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 23 more | covered (executed) |
| `Conn.Recv(&self, a: &Arena, io: Io): websocket.Error!Message from a` | chat, fetch | chat, fetch | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 23 more | covered (executed) |
| `Conn.Ping(&self, io: Io, data: []u8): websocket.Error!void` | fetch | fetch | fetch/websocket (windows), fetch/websocket (linux) | covered (executed) |
| `Conn.PongCount(&self): u64` | - | - | - | gap: no dogfood references it |
| `Conn.Protocol(&self): ?str from self` | fetch | chat, fetch | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 23 more | covered (executed) |
| `Conn.Close(self, io: Io, code: u16, reason: str): websocket.Error!void` | chat, fetch | chat, fetch | chat/web (windows), chat/web-errors (windows), chat/web-many-carriers (windows) and 21 more | covered (executed) |
| `Conn.Abandon(self)` | chat, fetch | chat, fetch | chat/web-errors (windows), chat/web-shutdown (windows), chat/web-wait (windows) and 9 more | covered (executed) |
| `enum Kind {` | fetch | chat, fetch | - | covered (referenced) |
| `struct Message {` | fetch | chat, fetch | - | covered (referenced) |
| `struct Options {` | fetch | chat, fetch | - | covered (referenced) |

## std.term

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error NotTerminal` | fm | fm | - | covered (referenced) |
| `error Device(code: i64)` | fm | fm | - | covered (referenced) |
| `error Unsupported` | fm | fm | - | covered (referenced) |
| `type Error = NotTerminal \| Device \| Unsupported \| Canceled \| OutOfMemory` | fm | fm | - | covered (referenced) |
| `term.Open(io: Io): term.Error!Term` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.IsTerminal(io: Io, s: Std): bool` | fm | fm | fm/interrupt (windows), fm/no-terminal (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.UseColor(io: Io, s: Std): bool` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `Term.Raw(mut self, io: Io): term.Error!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `Term.Restore(mut self, io: Io): term.Error!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `Term.Size(&self, io: Io): term.Error!(cols: int, rows: int)` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `Term.Read(mut self, a: &Arena, io: Io): term.Error!Event from a` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `Term.ReadSecret(mut self, a: &Arena, io: Io): term.Error!str from a` | fm | fm | fm/selftest (windows), fm/session (windows), fm/selftest (linux) and 1 more | covered (executed) |
| `Term.Writer(mut self, io: Io, buf: mut []u8): Writer from self, buf` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `Term.Close(self, io: Io)` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `Style.Format(&self, w: mut Writer): WriteError!void` | fm | fm | fm/session (linux), fm/session-link (linux), fm/shell-input (linux) | gap: not executed on x86_64-windows |
| `term.Sanitize(w: mut Writer, s: str): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.MoveTo(w: mut Writer, row: int, col: int): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.Clear(w: mut Writer): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.AltScreen(w: mut Writer, on: bool): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.ShowCursor(w: mut Writer, on: bool): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.BracketedPaste(w: mut Writer, on: bool): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.MouseCapture(w: mut Writer, on: bool): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `term.KittyKeys(w: mut Writer, on: bool): WriteError!void` | fm | fm | fm/interrupt (windows), fm/selftest (windows), fm/session (windows) and 6 more | covered (executed) |
| `enum Std {` | fm | fm | - | covered (referenced) |
| `enum Event {` | fm | fm | - | covered (referenced) |
| `enum Key {` | fm | fm | - | covered (referenced) |
| `struct Mods {` | fm | fm | - | covered (referenced) |
| `struct Style {` | fm | fm | - | covered (referenced) |
| `enum Color {` | fm | fm | - | covered (referenced) |

## std.x509

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Malformed(offset: int)` | bigcalc | bigcalc | - | covered (referenced) |
| `error UnknownAuthority` | bigcalc | bigcalc, fetch | - | covered (referenced) |
| `error Expired` | bigcalc | bigcalc, fetch | - | covered (referenced) |
| `error NameMismatch` | bigcalc | bigcalc, fetch | - | covered (referenced) |
| `error BadSignature` | bigcalc | bigcalc, fetch | - | covered (referenced) |
| `error BadUsage` | bigcalc | bigcalc, fetch | - | covered (referenced) |
| `error TooComplex` | bigcalc | bigcalc | - | covered (referenced) |
| `error Unsupported` | bigcalc | bigcalc | - | covered (referenced) |
| `type Error = Malformed \| UnknownAuthority \| Expired \| NameMismatch \| BadSignature \| BadUsage \| TooComplex \| Unsupported \| Canceled \| OutOfMemory` | bigcalc | bigcalc, chat, fetch and 1 more | - | covered (referenced) |
| `x509.Parse(a: &Arena, der: []u8): x509.Error!Certificate from a, der` | bigcalc | bigcalc | bigcalc/cert_show_der (windows), bigcalc/key_show_not_a_key (windows), bigcalc/verify_ed25519_tampered (windows) and 61 more | covered (executed) |
| `x509.ParsePem(a: &Arena, pem: str): x509.Error!List[Certificate] from a` | bigcalc, chat, edgecache and 2 more | bigcalc, chat, edgecache and 2 more | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_garbage (windows) and 97 more | covered (executed) |
| `x509.SystemRoots(a: &Arena, io: Io): x509.Error!Pool from a` | fetch | fetch | fetch/cert-system-roots (windows), fetch/handshake-unknown-root (windows), fetch/tls-unknown-root (windows) and 5 more | covered (executed) |
| `x509.SystemPool(h: &Heap, io: Io): x509.Error!&Pool` | - | - | fetch/handshake-unknown-root (windows), fetch/tls-unknown-root (windows), fetch/websocket-tls-unknown-root (windows) and 3 more | exempt (reference; executed) (EXEMPT.md line 196) |
| `x509.Verify(a: &Arena, io: Io, chain: []Certificate, roots: &Pool, now: time.Time, host: str): x509.Error!void` | bigcalc, edgecache, fetch | bigcalc, edgecache, fetch | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_expired (windows), bigcalc/cert_verify_ip (windows) and 87 more | covered (executed) |
| `x509.VerifyClient(a: &Arena, io: Io, chain: []Certificate, roots: &Pool, now: time.Time): x509.Error!void` | - | - | - | gap: no dogfood references it |
| `Pool.New(certs: []Certificate): Pool from certs` | bigcalc, chat, edgecache and 2 more | bigcalc, chat, edgecache and 2 more | bigcalc/cert_verify_ed25519 (windows), bigcalc/cert_verify_expired (windows), bigcalc/cert_verify_ip (windows) and 287 more | covered (executed) |
| `Certificate.Subject(&self, a: &Arena): OutOfMemory!str from a` | bigcalc, fetch | bigcalc, fetch | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_verify_ed25519 (windows) and 59 more | covered (executed) |
| `Certificate.Issuer(&self, a: &Arena): OutOfMemory!str from a` | bigcalc, fetch | bigcalc, fetch | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_chain (linux) and 11 more | covered (executed) |
| `Certificate.Names(&self, a: &Arena): OutOfMemory!List[str] from a, self *self into a` | bigcalc, fetch | bigcalc, fetch | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_chain (linux) and 11 more | covered (executed) |
| `Certificate.NotBefore(&self): time.Time` | bigcalc, fetch | bigcalc, fetch | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_chain (linux) and 11 more | covered (executed) |
| `Certificate.NotAfter(&self): time.Time` | bigcalc, fetch | bigcalc, fetch | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_chain (linux) and 51 more | covered (executed) |
| `Certificate.Der(&self): []u8 from self` | bigcalc, fetch | bigcalc, fetch | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_chain (linux) and 63 more | covered (executed) |
| `Certificate.PublicKey(&self): crypto.Error!crypto.PublicKey from self` | bigcalc, edgecache | bigcalc, edgecache | bigcalc/cert_show_chain (windows), bigcalc/cert_show_der (windows), bigcalc/cert_show_chain (linux) and 43 more | covered (executed) |
| `struct Certificate {` | bigcalc | bigcalc, chat, fetch and 1 more | - | covered (referenced) |
| `struct Pool {` | bigcalc | bigcalc, chat, edgecache and 2 more | - | covered (referenced) |

## std.tls

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Alert(code: u8)` | fetch | fetch | - | covered (referenced) |
| `error Protocol` | fetch | fetch | - | covered (referenced) |
| `error Unsupported` | fetch | fetch | - | covered (referenced) |
| `type Error = Alert \| Protocol \| Unsupported \| x509.Error \| net.Error` | fetch | fetch | - | covered (referenced) |
| `tls.Client(h: &Heap, io: Io, conn: net.Conn, c: &Config, host: str): tls.Error!Conn from h, conn` | fetch | fetch | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 35 more | covered (executed) |
| `tls.Connector(c: &Config): net.Secure from c` | chat, fetch | chat, fetch | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 161 more | covered (executed) |
| `Conn.Read(&self, io: Io, buf: mut []u8): tls.Error!int` | fetch | fetch | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 23 more | covered (executed) |
| `Conn.WriteAll(&self, io: Io, data: []u8): tls.Error!void` | fetch | fetch | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 23 more | covered (executed) |
| `Conn.Reader(&self, io: Io, buf: mut []u8): Reader from self, buf` | fetch | fetch | fetch/handshake (windows), fetch/handshake-timeout (windows), fetch/tls (windows) and 7 more | covered (executed) |
| `Conn.Writer(&self, io: Io, buf: mut []u8): Writer from self, buf` | fetch | fetch | fetch/handshake (windows), fetch/handshake-timeout (windows), fetch/tls (windows) and 7 more | covered (executed) |
| `Conn.Session(&self, io: Io): Canceled!?Session` | fetch | - | - | gap: no dogfood references it |
| `Conn.Resumed(&self): bool` | fetch | - | - | gap: no dogfood references it |
| `Conn.Alpn(&self): ?str from self` | fetch | fetch | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 21 more | covered (executed) |
| `Conn.ServerName(&self): str from self` | fetch | - | - | gap: no dogfood references it |
| `Conn.PeerCertSubject(&self): str from self` | fetch | - | - | gap: no dogfood references it |
| `Conn.Close(self, io: Io): tls.Error!void` | fetch | fetch | fetch/handshake (windows), fetch/handshake-timeout (windows), fetch/tls (windows) and 7 more | covered (executed) |
| `Conn.Abandon(self)` | fetch | fetch | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 23 more | covered (executed) |
| `tls.Server(h: &Heap, io: Io, conn: net.Conn, c: &Config): tls.Error!Conn from h, conn` | fetch | fetch | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 37 more | covered (executed) |
| `tls.Acceptor(c: &Config): net.Secure from c` | chat, fetch, relay | chat, fetch, relay | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 51 more | covered (executed) |
| `Session.Empty(): Session` | fetch | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 37 more | gap: executed, but no dogfood's own source references it |
| `Session.Wipe(mut self)` | fetch | - | chat/web-h2 (windows), chat/web-h2 (linux), fetch/alt-svc (windows) and 37 more | gap: executed, but no dogfood's own source references it |
| `TicketKey.New(io: Io): Canceled!TicketKey` | fetch | - | - | gap: no dogfood references it |
| `TicketKey.FromBytes(key: [32]u8): TicketKey` | fetch | - | - | gap: no dogfood references it |
| `TicketKey.Wipe(mut self)` | fetch | - | - | gap: no dogfood references it |
| `struct Config {` | fetch | chat, fetch, relay | - | covered (referenced) |
| `struct Identity {` | fetch | chat, fetch, relay | - | covered (referenced) |
| `enum SigningKey {` | fetch | - | - | gap: no dogfood references it |
| `struct CertIdentity {` | fetch | - | - | gap: no dogfood references it |
| `enum Version {` | fetch | fetch | - | covered (referenced) |

## std.quic

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `const Version1: u32 = 0x00000001` | - | - | - | exempt (EXEMPT.md line 205) |
| `quic.Connector(c: &Config): net.MuxDialer from c` | fetch, relay | fetch, relay | fetch/alt-svc (windows), fetch/compressed-br-h3 (windows), fetch/h3-fallback (windows) and 17 more | covered (executed) |
| `quic.Acceptor(c: &Config): net.MuxServer from c` | fetch, relay | fetch, relay | fetch/alt-svc (windows), fetch/compressed-br-h2 (windows), fetch/compressed-br-h3 (windows) and 15 more | covered (executed) |
| `struct Config {` | - | fetch, relay | - | covered (referenced) |

## std.csv

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Quote(line: i64, column: int)` | orderbook | ledger, ledgercheck, orderbook | - | covered (referenced) |
| `error TooLarge(line: i64)` | orderbook | ledger, ledgercheck, orderbook | - | covered (referenced) |
| `type Error = Quote \| TooLarge \| ReadError` | orderbook | orderbook | - | covered (referenced) |
| `Records.New(r: mut Reader, buf: mut []u8, o: &Options): Records from r, buf` | ledger, ledgercheck, orderbook | ledger, ledgercheck, orderbook and 1 more | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 197 more | covered (executed) |
| `Records.Next(mut self): csv.Error!?Record from self` | ledger, ledgercheck, orderbook | ledger, ledgercheck, orderbook and 1 more | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 197 more | covered (executed) |
| `Record.Len(&self): int` | ledger, orderbook | ledger, ledgercheck, orderbook and 1 more | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 195 more | covered (executed) |
| `Record.Field(&self, i: int): ?str from self` | ledger, ledgercheck, orderbook | ledger, ledgercheck, orderbook and 1 more | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 193 more | covered (executed) |
| `Record.Line(&self): i64` | ledger, ledgercheck, orderbook | ledger, ledgercheck, orderbook | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 185 more | covered (executed) |
| `csv.WriteRecord(w: mut Writer, values: []str, o: &Options): WriteError!void` | ledgercheck, orderbook | ledgercheck, orderbook | ledgercheck/export (windows), ledgercheck/filter (windows), ledgercheck/signed-values (windows) and 19 more | covered (executed) |
| `csv.Codec(g: mut Gen, t: Type)` | orderbook | orderbook | - | covered by reference (no instrumented body found) |
| `struct Options {` | orderbook | ledger, ledgercheck, orderbook and 1 more | - | covered (referenced) |

## std.dl

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error NotFound` | libprobe | libprobe | - | covered (referenced) |
| `error Invalid` | libprobe | libprobe | - | covered (referenced) |
| `error InitFailed` | libprobe | libprobe | - | covered (referenced) |
| `error BadName` | libprobe | libprobe | - | covered (referenced) |
| `error Unsupported` | libprobe | libprobe | - | covered (referenced) |
| `error Os(code: i64)` | libprobe | libprobe | - | covered (referenced) |
| `type Error = NotFound \| Invalid \| InitFailed \| BadName \| Unsupported \| Os` | libprobe | libprobe | - | covered (referenced) |
| `dl.Open(io: Io, name: str, search: Search): dl.Error!Library` | libprobe | libprobe | libprobe/call-long-text (windows), libprobe/call-no-symbol (windows), libprobe/call-none (windows) and 24 more | covered (executed) |
| `Library.Symbol(&self, name: str): ?*u8` | libprobe | libprobe | libprobe/call-long-text (windows), libprobe/call-no-symbol (windows), libprobe/call-none (windows) and 9 more | gap: not executed on x86_64-linux |
| `dl.Present[F](io: Io, f: F): bool` | - | - | - | gap: no dogfood references it |
| `Library.Close(self, io: Io)` | libprobe | libprobe | libprobe/call-long-text (windows), libprobe/call-no-symbol (windows), libprobe/call-none (windows) and 8 more | gap: not executed on x86_64-linux |
| `Library.Detach(self)` | libprobe | libprobe | libprobe/open-keep (windows), scene/probe (windows), scene/render-cube-vulkan (windows) | gap: not executed on x86_64-linux |
| `enum Search {` | libprobe | libprobe | - | covered (referenced) |

## std.runtime

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `runtime.Processors(): int` | - | - | - | gap: no dogfood references it |
| `runtime.Carriers(): int` | - | - | - | gap: no dogfood references it |
| `runtime.MonotonicNanos(): u64` | - | - | - | gap: no dogfood references it |
| `runtime.ThreadId(): u64` | - | - | - | gap: no dogfood references it |
| `runtime.StackBounds(): (lo: uint, hi: uint)` | - | - | - | gap: no dogfood references it |
| `runtime.StackRemaining(): uint` | - | - | - | gap: no dogfood references it |
| `runtime.EnterExternalStack(lo: uint, hi: uint): ExternalStack` | - | - | - | gap: no dogfood references it |
| `ExternalStack.Leave(self)` | - | - | - | gap: no dogfood references it |
| `runtime.WithExternalStack(lo: uint, hi: uint, const body: fn())` | - | - | - | gap: no dogfood references it |
| `RootScope.New(): RootScope` | - | - | - | gap: no dogfood references it |
| `RootScope.NewWithSlab(slab_slots: int): RootScope` | - | - | - | gap: no dogfood references it |
| `RootScope.Len(&self): int` | - | - | - | gap: no dogfood references it |
| `RootScope.Slabs(&self): int` | - | - | - | gap: no dogfood references it |
| `RootScope.Push[T: Plain](&self, v: T into self): Root[T] from self requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8` | - | - | - | gap: no dogfood references it |
| `RootScope.Visit(&self, const visitor: fn(mut u64))` | - | - | - | gap: no dogfood references it |
| `RootScope.Free(self)` | - | - | - | gap: no dogfood references it |
| `Root[T].Get(&self): T requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8` | - | - | - | gap: no dogfood references it |
| `Root[T].Set(&self, v: T into self) requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8` | - | - | - | gap: no dogfood references it |
| `Root[T].Pop(self)` | - | - | - | gap: no dogfood references it |
| `linear mut view struct WordRootScope {` | - | - | - | gap: no dogfood references it |
| `linear mut view struct WordRoot {` | - | - | - | gap: no dogfood references it |
| `WordRootScope.New(): WordRootScope` | - | - | - | gap: no dogfood references it |
| `WordRootScope.NewWithSlab(slab_slots: int): WordRootScope` | - | - | - | gap: no dogfood references it |
| `WordRootScope.Len(&self): int` | - | - | - | gap: no dogfood references it |
| `WordRootScope.Slabs(&self): int` | - | - | - | gap: no dogfood references it |
| `WordRootScope.Push(&self, v: u64): WordRoot from self` | - | - | - | gap: no dogfood references it |
| `WordRootScope.Visit(&self, const visitor: fn(mut u64))` | - | - | - | gap: no dogfood references it |
| `WordRootScope.Free(self)` | - | - | - | gap: no dogfood references it |
| `WordRoot.Get(&self): u64` | - | - | - | gap: no dogfood references it |
| `WordRoot.Set(&self, v: u64)` | - | - | - | gap: no dogfood references it |
| `WordRoot.Pop(self)` | - | - | - | gap: no dogfood references it |
| `runtime.Blocking[T: Send](io: Io, state: T, f: fn(T): T): Canceled!T` | - | - | ledger/audit (windows), ledger/export (windows), ledger/locale-de (windows) and 80 more | gap: executed, but no dogfood's own source references it |
| `Stop.Stopped(&self): bool` | - | - | - | gap: no dogfood references it |
| `runtime.BlockingStop[T: Send](io: Io, f: fn(&Stop): T): Canceled!T from io` | - | - | - | gap: no dogfood references it |
| `runtime.YieldIfNeeded(io: Io): Canceled!void` | - | - | - | gap: no dogfood references it |
| `Waker.New(): Waker` | - | - | scene/render-cube-vulkan (windows), sketch/script-close (windows), sketch/script-hidden (windows) and 2 more | gap: executed, but no dogfood's own source references it |
| `Waker.Wait(&self, io: Io): Canceled!void` | - | - | scene/render-cube-vulkan (windows), sketch/script-close (windows), sketch/script-hidden (windows) and 2 more | gap: executed, but no dogfood's own source references it |
| `Waker.Wake(&self)` | - | - | scene/render-cube-vulkan (windows), sketch/script-close (windows), sketch/script-hidden (windows) and 2 more | gap: executed, but no dogfood's own source references it |
| `runtime.AddFaultFilter(f: fn(&FaultContext): FaultAction): FilterId` | - | - | - | gap: no dogfood references it |
| `runtime.RemoveFaultFilter(id: FilterId)` | - | - | - | gap: no dogfood references it |
| `runtime.FaultWriteStderr(data: []u8)` | - | - | - | gap: no dogfood references it |
| `runtime.FaultExit(code: u32): never` | - | - | - | gap: no dogfood references it |
| `FaultContext.Kind(&self): FaultKind` | - | - | - | gap: no dogfood references it |
| `FaultContext.Addr(&self): uint` | - | - | - | gap: no dogfood references it |
| `FaultContext.Pc(&self): uint` | - | - | - | gap: no dogfood references it |
| `FaultContext.Sp(&self): uint` | - | - | - | gap: no dogfood references it |
| `FaultContext.Reg(&self, n: int): u64` | - | - | - | gap: no dogfood references it |
| `FaultContext.SetPc(mut self, pc: uint)` | - | - | - | gap: no dogfood references it |
| `FaultContext.SetSp(mut self, sp: uint)` | - | - | - | gap: no dogfood references it |
| `FaultContext.SetReg(mut self, n: int, v: u64)` | - | - | - | gap: no dogfood references it |
| `runtime.RegCount(): int` | - | - | - | gap: no dogfood references it |
| `runtime.ForeignIo(ctx: *u8, table: &IoTable): Foreign` | - | - | - | gap: no dogfood references it |
| `Foreign.Io(&self): Io` | - | - | - | gap: no dogfood references it |
| `Foreign.Release(self)` | - | - | - | gap: no dogfood references it |
| `runtime.ForeignContext(io: Io): *u8` | - | - | - | gap: no dogfood references it |
| `runtime.Dedicated(io: Io): Io` | - | - | - | gap: no dogfood references it |
| `runtime.Thread(io: Io, f: fn(Io)): Joined` | - | - | - | gap: no dogfood references it |
| `Joined.Join(self, io: Io): Canceled!void` | - | - | - | gap: no dogfood references it |
| `runtime.WithForeignThread[T: Share, C: Plain](arg: &T, ctx: C, foreign_entry: fn(&T), local_body: fn(&T, C)): bool` | - | - | - | gap: no dogfood references it |
| `runtime.TaskIo(): ?Io` | - | - | - | gap: no dogfood references it |
| `runtime.Cycles(): u64` | - | - | - | gap: no dogfood references it |
| `runtime.Likely(cond: bool): bool` | - | - | - | gap: no dogfood references it |
| `runtime.Unlikely(cond: bool): bool` | - | - | - | gap: no dogfood references it |
| `runtime.Cold()` | - | - | - | gap: no dogfood references it |
| `error Unsupported` | - | - | - | gap: no dogfood references it |
| `error OsError(code: i64)` | - | - | - | gap: no dogfood references it |
| `type Error = Unsupported \| OsError` | - | - | - | gap: no dogfood references it |
| `runtime.WriteDump(path: str): runtime.Error!void` | - | - | - | gap: no dogfood references it |
| `runtime.Ready(io: Io, fd: uint, events: u32): Canceled\|runtime.Error!u32` | - | - | - | gap: no dogfood references it |
| `enum FaultKind {` | - | - | - | gap: no dogfood references it |
| `enum FaultAction {` | - | - | - | gap: no dogfood references it |
| `struct PanicInfo {` | - | - | - | gap: no dogfood references it |

## std.vm

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `error Misaligned` | - | - | - | gap: no dogfood references it |
| `error Unsupported` | - | - | - | gap: no dogfood references it |
| `error Os(code: i64)` | - | - | - | gap: no dogfood references it |
| `type Error = OutOfMemory \| Misaligned \| Unsupported \| Os` | - | - | - | gap: no dogfood references it |
| `vm.PageSize(): int` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `vm.QuerySupported(): bool` | - | - | - | gap: no dogfood references it |
| `vm.QueryPage(addr: uint): PageInfo` | - | - | - | gap: no dogfood references it |
| `vm.Reserve(size: int, align: int): vm.Error!Region` | - | - | - | gap: no dogfood references it |
| `Region.Base(&self): uint` | - | - | - | gap: no dogfood references it |
| `Region.Size(&self): int` | - | - | - | gap: no dogfood references it |
| `Region.Commit(&self, offset: int, len: int): vm.Error!void` | - | - | - | gap: no dogfood references it |
| `Region.Decommit(&self, offset: int, len: int)` | - | - | - | gap: no dogfood references it |
| `Region.Protect(&self, offset: int, len: int, p: Prot): vm.Error!void` | - | - | - | gap: no dogfood references it |
| `Region.AsSharedBytes(&self, offset: int, len: int): atomic.SharedBytes from self` | - | - | - | gap: no dogfood references it |
| `Region.QueryPage(&self, offset: int): PageInfo` | - | - | - | gap: no dogfood references it |
| `Region.Release(self)` | - | - | - | gap: no dogfood references it |
| `CodeRegion.New(size: int): vm.Error!CodeRegion` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Reserve(size: int): vm.Error!CodeRegion` | - | - | - | gap: no dogfood references it |
| `CodeRegion.ReserveAligned(size: int, align: int): vm.Error!CodeRegion` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Size(&self): int` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Entry(&self, offset: int): uint` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Commit(mut self, offset: int, len: int): vm.Error!void` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Decommit(mut self, offset: int, len: int): vm.Error!void` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Edit(mut self): vm.Error!CodeWriter from self` | - | - | - | gap: no dogfood references it |
| `CodeRegion.EditRange(mut self, offset: int, len: int): vm.Error!CodeWriter from self` | - | - | - | gap: no dogfood references it |
| `CodeRegion.RegisterUnwind(mut self, offset: int, len: int): vm.Error!void` | - | - | - | gap: no dogfood references it |
| `CodeRegion.UnregisterUnwind(mut self)` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Release(self)` | - | - | - | gap: no dogfood references it |
| `CodeRegion.Split(&self, offset: int, len: int): vm.Error!CodeSlice from self` | - | - | - | gap: no dogfood references it |
| `CodeSlice.Entry(&self, offset: int): uint` | - | - | - | gap: no dogfood references it |
| `CodeSlice.Commit(mut self, offset: int, len: int): vm.Error!void` | - | - | - | gap: no dogfood references it |
| `CodeSlice.Decommit(mut self, offset: int, len: int): vm.Error!void` | - | - | - | gap: no dogfood references it |
| `CodeSlice.Edit(mut self): vm.Error!CodeWriter from self` | - | - | - | gap: no dogfood references it |
| `CodeSlice.EditRange(mut self, offset: int, len: int): vm.Error!CodeWriter from self` | - | - | - | gap: no dogfood references it |
| `CodeSlice.Done(self)` | - | - | - | gap: no dogfood references it |
| `CodeWriter.Bytes(mut self): mut []u8 from self` | - | - | - | gap: no dogfood references it |
| `CodeWriter.Flush(&self, offset: int, len: int)` | - | - | - | gap: no dogfood references it |
| `CodeWriter.Done(self)` | - | - | - | gap: no dogfood references it |
| `nosuspend noalloc VolatileSlice.Len(&self): int` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `VolatileSlice.Slice(&self, offset: int, len: int): VolatileSlice from self` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `VolatileSlice.CopyIn(&self, offset: int, dst: mut []u8)` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `VolatileSlice.CopyOut(&self, offset: int, src: []u8)` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `SharedRegion.New(size: int): vm.Error!SharedRegion` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `SharedRegion.CreateFile(io: Io, path: str, size: int): vm.Error!SharedRegion` | - | - | - | gap: no dogfood references it |
| `SharedRegion.FromHandle(handle: uint): vm.Error!SharedRegion` | - | - | - | gap: no dogfood references it |
| `SharedRegion.FromFile(f: &fs.File): vm.Error!SharedRegion` | - | - | - | gap: no dogfood references it |
| `SharedRegion.AsFile(&self): vm.Error!fs.File` | - | - | - | gap: no dogfood references it |
| `SharedRegion.Handle(&self): uint` | - | - | - | gap: no dogfood references it |
| `SharedRegion.Size(&self): int` | - | - | - | gap: no dogfood references it |
| `SharedRegion.View(&self): VolatileSlice from self` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `SharedRegion.AsSharedBytes(&self): atomic.SharedBytes from self` | - | - | - | gap: no dogfood references it |
| `SharedRegion.Release(self)` | - | test: libprobe | - | gap: referenced only by tests or generated code |
| `struct PageInfo {` | - | - | - | gap: no dogfood references it |
| `enum Prot {` | - | - | - | gap: no dogfood references it |

## std.linux

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `linux.Syscall(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint, a4: uint, a5: uint): (r: uint, errno: int)` | - | - | - | gap: no dogfood references it |
| `linux.Syscall0(nr: uint): (r: uint, errno: int)` | - | - | - | gap: no dogfood references it |
| `linux.Syscall1(nr: uint, a0: uint): (r: uint, errno: int)` | - | - | - | gap: no dogfood references it |
| `linux.Syscall2(nr: uint, a0: uint, a1: uint): (r: uint, errno: int)` | - | - | - | gap: no dogfood references it |
| `linux.Syscall3(nr: uint, a0: uint, a1: uint, a2: uint): (r: uint, errno: int)` | - | - | - | gap: no dogfood references it |
| `linux.Syscall4(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint): (r: uint, errno: int)` | - | - | - | gap: no dogfood references it |
| `linux.Syscall5(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint, a4: uint): (r: uint, errno: int)` | - | - | - | gap: no dogfood references it |

## std.testing

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `testing.Fuzz(f: fn([]u8))` | - | - | - | gap: no dogfood references it |
| `testing.FuzzSys(sys: &System, f: fn(sys: &System, data: []u8))` | - | - | - | gap: no dogfood references it |
| `testing.Bench(f: fn(n: int))` | - | - | - | gap: no dogfood references it |
| `testing.BenchSys(sys: &System, f: fn(sys: &System, n: int))` | - | - | - | gap: no dogfood references it |
| `testing.ExpectPanic(want: str)` | - | - | - | gap: no dogfood references it |
| `testing.LiveHeap(): (count: int, bytes: int)` | - | - | - | gap: no dogfood references it |
| `testing.CheckAllocations(inner: &Alloc, first: int, end: int, persistent: bool, const exercise: fn(f: &mem.Failing, at: int)): testing.AllocationLimit\|testing.AllocationLeak!(points: int, peak: int)` | - | - | - | gap: no dogfood references it |

## std.gpu

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `gpu.Adapters(a: &Arena, io: Io, backend: Backend): Error!List[AdapterInfo] from a` | scene | scene | scene/probe (windows), scene/probe (linux) | covered (executed) |
| `gpu.Open(heap: &Heap, io: Io, o: DeviceOptions): Error!Device from heap` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `gpu.CheckShader(code: ShaderCode, stage: Stage, entry: str): Error!void` | scene, sketch | scene, sketch, test: scene | scene/check-cube (windows), scene/check-shaders (windows), scene/probe (windows) and 5 more | covered (executed) |
| `gpu.ColorOf(format: TextureFormat): ColorTarget` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `gpu.DepthOf(format: TextureFormat, compare: Compare): DepthStencil` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `Device.Abandon(self, io: Io)` | scene, sketch | scene, sketch | - | gap: referenced, not executed by any case |
| `Device.Acquire(mut self, io: Io, sc: mut Swapchain): Error!Acquired from sc` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Device.Backend(&self): Backend` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.Close(self, io: Io): Leaks` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.Encoder(mut self, label: str): Error!Encoder from self` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewBindGroup(mut self, layout: &BindGroupLayout, entries: []BindEntry, label: str): Error!BindGroup` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewBindGroupLayout(mut self, entries: []LayoutEntry, label: str): Error!BindGroupLayout` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewBuffer(mut self, size: int, usage: BufferUsage, label: str): Error!Buffer` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `Device.NewComputePipeline(mut self, io: Io, layout: &PipelineLayout, cs: &Shader, label: str): Error!ComputePipeline` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `Device.NewPipelineLayout(mut self, groups: []&BindGroupLayout, immediates: int, label: str): Error!PipelineLayout` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewRenderPipeline(mut self, io: Io, layout: &PipelineLayout, vs: &Shader, fs: ?&Shader, d: RenderPipelineDesc): Error!RenderPipeline` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewSampler(mut self, d: SamplerDesc): Error!Sampler` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewShader(mut self, code: ShaderCode, stage: Stage, entry: str, label: str): Error!Shader` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewSwapchain(mut self, io: Io, w: &window.Window, o: SwapchainOptions): Error!Swapchain` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Device.NewTexture(mut self, d: TextureDesc): Error!Texture` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.NewView(mut self, t: &Texture, d: ViewDesc): Error!TextureView` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Device.Present(mut self, io: Io, t: SurfaceTexture): Error!Presented` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Device.ReadTexture(mut self, a: &Arena, io: Io, src: TextureRegion, size: Extent): Error![]u8 from a` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 8 more | covered (executed) |
| `Device.Resize(mut self, io: Io, sc: mut Swapchain, width: int, height: int): Error!void` | scene, sketch | scene, sketch | sketch/script-resize (windows) | covered (executed) |
| `Device.SwapchainInfo(&self, sc: &Swapchain): SwapchainInfo` | scene | scene | - | gap: referenced, not executed by any case |
| `Device.TakeMessages(mut self, a: &Arena): OutOfMemory!List[Message] from a` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `Device.WriteBuffer(mut self, b: &Buffer, at: int, data: []u8): Error!void` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `Device.WriteTexture(mut self, dst: TextureRegion, data: []u8, size: Extent): Error!void` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Encoder.Abandon(self)` | scene, sketch | scene, sketch | - | gap: referenced, not executed by any case |
| `Encoder.ComputePass(mut self, label: str): ComputePass from self` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `Encoder.CopyBufferToTexture(mut self, src: &Buffer, layout: DataLayout, dst: TextureRegion, size: Extent)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `Encoder.CopyTextureToBuffer(mut self, src: TextureRegion, dst: &Buffer, layout: DataLayout, size: Extent)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `Encoder.PopDebugGroup(mut self)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Encoder.PushDebugGroup(mut self, label: str)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Encoder.RenderPass(mut self, d: &PassDesc): RenderPass from self` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Encoder.Submit(self): Error!void` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `RenderPass.Draw(mut self, vertices: int, instances: int, first_vertex: int, first_instance: int)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `RenderPass.DrawIndexed(mut self, indices: int, instances: int, first_index: int, base_vertex: int, first_instance: int)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `RenderPass.End(self)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `RenderPass.PopDebugGroup(mut self)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `RenderPass.PushDebugGroup(mut self, label: str)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `RenderPass.SetBindGroup(mut self, index: int, g: &BindGroup, dynamic: []u32)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `RenderPass.SetImmediates(mut self, offset: int, data: []u8)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `RenderPass.SetIndexBuffer(mut self, b: &Buffer, format: IndexFormat, offset: int)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `RenderPass.SetPipeline(mut self, p: &RenderPipeline)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `RenderPass.SetVertexBuffer(mut self, slot: int, b: &Buffer, offset: int)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `ComputePass.Dispatch(mut self, x: int, y: int, z: int)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `ComputePass.End(self)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `ComputePass.PopDebugGroup(mut self)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `ComputePass.PushDebugGroup(mut self, label: str)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `ComputePass.SetBindGroup(mut self, index: int, g: &BindGroup, dynamic: []u32)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `ComputePass.SetImmediates(mut self, offset: int, data: []u8)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `ComputePass.SetPipeline(mut self, p: &ComputePipeline)` | scene | scene | scene/render-post-warp (windows) | covered (executed) |
| `SurfaceTexture.Abandon(self)` | scene, sketch | scene, sketch | - | gap: referenced, not executed by any case |
| `SurfaceTexture.View(&self): &TextureView from self` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Swapchain.Close(self, io: Io, dev: mut Device)` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `BindGroup.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `BindGroupLayout.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Buffer.Close(self, dev: mut Device)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `ComputePipeline.Close(self, dev: mut Device)` | scene | scene | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 5 more | covered (executed) |
| `PipelineLayout.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `RenderPipeline.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Sampler.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Shader.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `Texture.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |
| `TextureView.Close(self, dev: mut Device)` | scene, sketch | scene, sketch | scene/bench (windows), scene/render-cube-d3d12-hw (windows), scene/render-cube-vulkan (windows) and 9 more | covered (executed) |

## std.window

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `window.Open(io: Io, o: WindowOptions): Error!Window` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Window.Close(self)` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Window.Poll(mut self): ?Event from self` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Window.SetFullscreen(&self, f: Fullscreen): Error!void` | scene, sketch | scene, sketch | sketch/script-resize (windows) | covered (executed) |
| `Window.Size(&self): (width: int, height: int)` | scene, sketch | scene, sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Window.Wait(&self, io: Io): Error!void` | scene, sketch | scene, sketch | - | gap: referenced, not executed by any case |
| `Window.Next(mut self, io: Io): Error!Event from self` | sketch | sketch | - | gap: referenced, not executed by any case |
| `Window.Held(&self): InputState` | sketch | sketch | sketch/script-resize (windows), sketch/script-strokes (windows) | covered (executed) |
| `Window.SetTitle(&self, title: str): Error!void` | sketch | sketch | sketch/script-strokes (windows) | covered (executed) |
| `Window.SetCursor(&self, c: Cursor): Error!void` | sketch | sketch | sketch/script-resize (windows) | covered (executed) |
| `Window.SetCursorMode(&self, m: CursorMode): Error!void` | sketch | sketch | sketch/script-resize (windows) | covered (executed) |
| `Window.SetImeRect(&self, x: int, y: int, width: int, height: int): Error!void` | - | - | - | gap: no dogfood references it |
| `Window.GetClipboard(&self, a: &Alloc, io: Io): Error!str from a` | - | - | - | gap: no dogfood references it |
| `Window.SetClipboard(&self, io: Io, text: str): Error!void` | - | - | - | gap: no dogfood references it |
| `Window.MonitorInfo(&self, io: Io): Error!MonitorInfo` | - | - | - | gap: no dogfood references it |
| `Window.Surface(&self): Error!Surface` | sketch | sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Surface.Native(&self): Native` | sketch | sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `Surface.Close(self)` | sketch | sketch | sketch/script-close (windows), sketch/script-hidden (windows), sketch/script-resize (windows) and 1 more | covered (executed) |
| `InputState.IsButtonDown(&self, b: Button): bool` | sketch | sketch | sketch/script-resize (windows), sketch/script-strokes (windows) | covered (executed) |
| `enum TouchPhase {` | - | - | - | gap: no dogfood references it |
| `struct MonitorInfo {` | - | - | - | gap: no dogfood references it |

## std.image

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `image.Compare(a: &Image, b: &Image, tolerance: int): Error!Difference` | scene | imgproc, scene, test: scene and 1 more | imgproc/proof-gray (windows), imgproc/proof-large (windows), imgproc/proof-one (windows) and 13 more | covered (executed) |
| `image.DecodePng(a: &Arena, bytes: []u8, limits: DecodeLimits): Error!Image from a` | scene | imgproc, scene, test: scene | imgproc/proof-gray (windows), imgproc/proof-large (windows), imgproc/proof-one (windows) and 17 more | covered (executed) |
| `image.EncodePng(a: &Arena, img: Image): Error![]u8 from a` | scene, sketch | imgproc, scene, sketch and 1 more | imgproc/proof-budget (windows), imgproc/proof-gray (windows), imgproc/proof-large (windows) and 28 more | covered (executed) |

## std.build

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `build.File(path: str): []u8` | - | scene, sketch, test: scene | - | covered by reference (no instrumented body found) |
| `enum ProfileKind {` | - | - | - | gap: no dogfood references it |

## std.core

| Line | Owned by | Referenced by | Executed by | Verdict |
|---|---|---|---|---|
| `Type.IsMut(&self): bool` | - | - | - | gap: no dogfood references it |
| `Type.ConstArgs(&self): []i64` | - | - | - | gap: no dogfood references it |
| `Type.ArrayLen(&self): int` | - | - | - | gap: no dogfood references it |
| `Type.FnParams(&self): []Param` | - | - | - | gap: no dogfood references it |
| `Type.FnResult(&self): Type` | - | - | - | gap: no dogfood references it |
| `Type.FnError(&self): ?Type` | - | - | - | gap: no dogfood references it |
| `Type.Doc(&self): str` | - | - | - | gap: no dogfood references it |
| `Type.Methods(&self): []Method` | - | - | - | gap: no dogfood references it |
| `Variant.Discr(&self): ?i64` | - | - | - | gap: no dogfood references it |
| `Variant.Doc(&self): str` | - | - | - | gap: no dogfood references it |
| `Method.Doc(&self): str` | - | - | - | gap: no dogfood references it |
| `Method.Flows(&self): []Flow` | - | - | - | gap: no dogfood references it |
| `Method.HasFlows(&self): bool` | - | - | - | gap: no dogfood references it |
| `Flow.Kind(&self): FlowKind` | - | - | - | gap: no dogfood references it |
| `Flow.Param(&self): str` | - | - | - | gap: no dogfood references it |
| `Flow.Path(&self): str` | - | - | - | gap: no dogfood references it |
| `Flow.Field(&self): str` | - | - | - | gap: no dogfood references it |
| `Gen.Seal(mut self)` | - | - | - | gap: no dogfood references it |
| `Gen.Input(&self, path: str): []u8` | - | - | - | gap: no dogfood references it |
| `enum FlowKind {` | - | - | - | gap: no dogfood references it |
