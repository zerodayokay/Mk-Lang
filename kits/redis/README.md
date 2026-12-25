# redis

Pure-Mk, zero-`unsafe` Redis client kit supporting both **RESP3** and **RESP2** over TCP, Unix domain sockets, and TLS 1.2 / 1.3 (`std.tls`). Built with linear connection/transaction/pipeline/pool handles, reusable heap I/O buffers (zero per-command heap allocation), strict DoS decoder limits, transparent RESP3 `>` push-frame interception, and full deterministic `std.sim` test coverage.

## Install

Add `redis` offline from the toolchain's `kits/` directory:

```sh
mk install --kit redis
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "myapp",
    mk: "0.16",
    bins: [pkg.Bin(name: "myapp", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "redis", kit: "redis")],
)
```

Then `import redis` in any module of your package. Zero `unsafe_deps`, zero C sources, and zero external native libraries required. See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Quick start

### Single connection (automatic RESP3 with RESP2 fallback)

```mk
import redis
import std.time

export Main(sys: &System): redis.Error|WriteError!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    // Connects with HELLO 3 and falls back transparently to RESP2 + AUTH on older servers.
    var client := try redis.ConnectUrl(sys.heap, &arena, sys.io, "redis://127.0.0.1:6379/0")
    defer client.Close(sys.io)

    opts := redis.SetOpts(ex: some(time.Seconds(60)), ..zero)
    _ = try client.Set(sys.io, "greeting", "hello from Mk", &opts)

    if val := try client.Get(&arena, sys.io, "greeting") {
        try sys.Print("greeting = {val}\n")
    }
}
```

### Explicit configuration, ACL auth, Unix sockets, and TLS

```mk
import redis

ConnectTls(sys: &System, ca_pem: str): redis.Error!redis.Client from sys {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    cfg := redis.Config(
        host: "redis.internal",
        port: 6380,
        username: some("app"),
        password: some("s3cr3t"),
        client_name: some("billing-worker"),
        tls: true,
        tls_ca_pem: some(ca_pem),
        ..zero
    )
    return try redis.Connect(sys.heap, &arena, sys.io, &cfg)
}
```

URL syntax supports `redis://`, `rediss://`, and `unix://` with percent-decoded credentials, `/db`, IPv6 hosts, and query parameters (`protocol=2|3|auto`, `db=N`, `client_name=...`, `tls_skip_verify=true`, `tls_server_name=...`, `connect_timeout=5s`):

```mk
cfg := try redis.ParseUrl(&arena, "rediss://alice:p%40ss@redis.example.com:6380/2?protocol=3&client_name=api")
```

### Pipelining

Queue commands into the client's reusable send buffer, then flush once and decode replies in order. `Exec` retains the complete result in the supplied arena.

```mk
var pipe := client.Pipeline()
onerr pipe.Discard()
for _ in 0..100 {
    try pipe.Incr("requests:total")
}
try pipe.Get("requests:total")
replies := try pipe.Exec(&arena, sys.io)
total := try replies[100].AsStr()
```

#### Limit replies and reuse scratch

Use `ExecBounded(a, io, max_bytes)` for a small batch with a known reply ceiling. It returns the same slice as `Exec`. For a long batch, use `Flush` and reset scratch storage after processing each value. Give this example a caller-bounded slice of keys and a dedicated scratch arena.

```mk
import redis

export CountHits(
    client: mut redis.Client,
    scratch: mut Arena,
    io: Io,
    keys: []str,
): redis.ReplyError!int {
    var pipe := client.Pipeline()
    onerr pipe.Discard()
    for key in keys {
        try pipe.Get(key)
    }
    var replies := try pipe.Flush(io, 1048576)
    onerr replies.Discard()
    var hits := 0
    for value := try replies.Next(&scratch, io) {
        try value.Check()
        if !value.IsNull() {
            hits += 1
        }
        scratch.Reset()
    }
    try replies.Close(io)
    return hits
}
```

`ExecBounded`, `Flush`, `Replies.Next` and `Replies.Close` use the `redis.ReplyError` set, which adds `ReplyLimit` to `redis.Error`. A single oversized frame still gives `FrameTooLarge`.

The allowance counts RESP bytes consumed across the batch. This includes CRLF, bulk payloads, nested values, attributes and skipped pushes. Prefetched bytes for a later command do not count. Individual `Limits` still apply. A negative allowance or fewer than three bytes per command fails with `ReplyLimit` before sending. If the replies exceed the allowance after sending, the client stays dirty. A canceled read, malformed reply or failed allocation during decoding also leaves it dirty. Pool release discards it. Commands may already have run, so check application state before repeating a write.

`Replies.Next` returns `none` after the last command. A Redis null is a value. Server errors also arrive as values, and the typed getters or `Check` report their error kind. `Remaining()` reports the number of outstanding replies in constant time. `Close(io)` reads any remaining replies one at a time under the same limit. It skips command errors. If you need every outcome, call `Next` for each command. A failed close leaves the loan with you. End it with `Discard()`, which performs no I/O. In the example, an early error discards the unread part of the batch.

The byte ceiling bounds wire data. Decoded values need extra space for descriptors, container growth and the arena's chunks. `ExecBounded` also allocates one result slot per command before sending. `Next` uses space proportional to the current decoded result and temporary storage for interleaved messages. The caller must release or reset its result arena, including after failure.

For requests, use `Pipeline.Len()` and `Bytes()` to track the count and encoded length in constant time. Limit individual arguments too. Queueing and the public encoders take linear time in the encoded bytes. A failed append preserves the old length and contents, though capacity can increase. After a flush the client shrinks idle buffers larger than 256 KiB while preserving any unread suffix. The pool retires a client that still exceeds this threshold.

### Optimistic transactions (`WATCH` / `MULTI` / `EXEC`)

`Tx` exclusively borrows `mut Client` until consumed by `Exec`, `Discard`, or `DiscardOrIgnore`. A `WATCH` key conflict returns `none` cleanly:

```mk
keys: [1]str = ["account:42"]
try client.Watch(sys.io, &keys)

var tx := try client.Multi(sys.io)
onerr tx.DiscardOrIgnore(sys.io)
try tx.IncrBy(sys.io, "account:42", -50)
try tx.Get(sys.io, "account:42")

if results := try tx.Exec(&arena, sys.io) {
    new_balance := try results[1].AsStr()
    _ = new_balance
}
```

### Pub/Sub (normalized across RESP3 `>` push and RESP2 `*` arrays)

```mk
var sub := try redis.ConnectPubSubUrl(sys.heap, &arena, sys.io, "redis://127.0.0.1:6379/0")
defer sub.Close(sys.io)

channels: [1]str = ["events"]
try sub.Subscribe(sys.io, &channels)

for {
    arena.Reset()
    ev := try sub.NextEvent(&arena, sys.io)
    match ev {
        .Message(channel, payload) {
            _ = channel
            _ = payload
        }
        .Subscribed(..) | .Unsubscribed(..) | .Pong(..) | .PMessage(..) | .SMessage(..) {}
    }
}
```

`NextEvent` is cancel-safe while idle: cancelling a deadline scope before the first byte of the next event arrives leaves `PubSub` untainted and ready for subsequent calls.

### Concurrent connection pool

`Pool` is `Send` and `Share`, bounds total concurrent connections with `std.sync.Semaphore`, reuses warm idle connections LIFO, runs periodic `PING` health checks, restores logical database selection on release, and automatically discards connections tainted by cancellation or I/O errors:

```mk
conn_cfg := redis.Config(host: "127.0.0.1", port: 6379, ..zero)
pool_cfg := redis.PoolConfig(conn: conn_cfg, max_conns: 16, min_idle: 2, ..zero)
pool := try redis.OpenPool(sys.heap, sys.io, &pool_cfg)
defer pool.Close(sys.io)

var lease := try pool.Acquire(sys.io)
defer lease.Release(sys.io)
_ = try lease.Client().Incr(sys.io, "hits")
```

## API overview

| Category | Exports |
|---|---|
| **Config & URLs** | `Protocol` (`Auto`, `Resp2`, `Resp3`), `Limits`, `DefaultLimits`, `Config`, `DefaultConfig`, `PoolConfig`, `DefaultPoolConfig`, `ParseUrl` |
| **RESP2 + RESP3 Codec** | `Value` (`Null`, `SimpleStr`, `Bulk`, `Int`, `Bool`, `Double`, `BigNum`, `Verbatim`, `Array`, `Map`, `Set`, `Push`, `ServerErr`), `MapEntry`, `Arg`, `EncodeCommand`, `EncodeStrCommand`, `DecodeResp`, `Value.{AsStr,AsBytes,AsInt,AsF64,AsBool,AsArray,AsMap,AsMapOrPairs,IsNull,IsOk,Check,KindName}` |
| **Client & Handshake** | `Client`, `Connect`, `ConnectUrl`, `ConnectTransport`, `Client.{Do,DoStr,DoRaw,Protocol,IsDirty,Db,Close,Abandon}` |
| **Server & Strings** | `Ping`, `PingMsg`, `Echo`, `DbSize`, `FlushDb`, `SelectDb`, `Info`, `Get`, `GetBytes`, `Set`, `SetBytes`, `SetOpts`, `SetEx`, `SetNx`, `MGet`, `MGetBytes`, `MSet`, `Incr`, `IncrBy`, `IncrByFloat`, `Decr`, `DecrBy`, `Append`, `StrLen` |
| **Keys & Hashes** | `Del`, `Unlink`, `Exists`, `Expire`, `PExpire`, `Ttl`, `PTtl`, `KeyType`, `Rename`, `Scan`, `ScanOpts`, `ScanPage`, `HGet`, `HGetBytes`, `HSet`, `HSetPairs`, `HDel`, `HGetAll`, `HMGet`, `HExists`, `HIncrBy`, `HLen`, `HScan`, `HScanPage` |
| **Lists, Sets & ZSets** | `LPush`, `RPush`, `LPop`, `RPop`, `LRange`, `LLen`, `BLPop`, `BRPop`, `SAdd`, `SRem`, `SMembers`, `SIsMember`, `SCard`, `SScan`, `ZAdd`, `ZAddOpts`, `ZRem`, `ZRange`, `ZRangeWithScores`, `ZScore`, `ZRank`, `ZCard`, `ZIncrBy`, `ZScan`, `ZMember` |
| **Streams & Lua** | `XAdd`, `XAddOpts`, `XRange`, `XRead`, `XReadOpts`, `XLen`, `XGroupCreate`, `XReadGroup`, `XAck`, `StreamEntry`, `StreamResult`, `StreamPos`, `ScriptSha1`, `Eval`, `EvalSha`, `ScriptLoad`, `EvalOrLoad` |
| **Pipeline, Tx & Pub/Sub** | `Pipeline` (`Client.Pipeline`, `Cmd`, `Get`, `Set`, `Incr`, ..., `Len`, `Bytes`, `Exec`, `ExecBounded`, `Flush`, `Discard`), `Replies` (`Remaining`, `Next`, `Close`, `Discard`), `Tx` (`Watch`, `Unwatch`, `Multi`, `Exec`, `Discard`, `DiscardOrIgnore`), `PubSub` (`IntoPubSub`, `ConnectPubSub`, `ConnectPubSubUrl`, `Subscribe`, `PSubscribe`, `SSubscribe`, `Unsubscribe`, `PUnsubscribe`, `SUnsubscribe`, `Ping`, `NextEvent`, `PubSubEvent`), `Publish`, `PublishBytes`, `SPublish` |
| **Pooling** | `Pool`, `PooledConn`, `PoolStats`, `OpenPool`, `OpenPoolUrl`, `Pool.{New,Acquire,TryAcquire,Stats,Close}`, `PooledConn.{Client,Release,Discard}` |
| **Errors & Helpers** | `Error`, `RedisError`, `ReplyError`, `ReplyLimit`, `ErrorText`, `ServerError`, `WrongType`, `NoAuth`, `BusyGroup`, `NoScript`, `ProtocolError`, `FrameTooLarge`, `NestingTooDeep`, `UnexpectedReply`, `DirtyConn`, `PoolClosed`, `PoolExhausted`, `InvalidUrl`, `ErrorKind`, `ErrorMessage`, `IsWrongType`, `IsNoAuth`, `IsNoScript`, `IsBusyGroup`, `IsTransient` |

## Testing

### Offline codec & deterministic `std.sim` tests

Run all offline tests (zero external servers required):

```sh
mk test kits/redis
```

### Live Redis integration tests & benchmarks

With `MK_REDIS_URL` set, run `mk test --strict --show-output --run "LIVE bounded" kits/redis` to check ordered success and error replies, an exact byte limit, early close and connection reuse under both protocols. Without the variable this test returns early.

Point `MK_REDIS_URL` (and optionally `MK_REDIS_ACL_URL` for password/ACL testing) at running Redis 7+ instances:

```sh
MK_REDIS_URL=redis://127.0.0.1:6379/0 \
MK_REDIS_ACL_URL=redis://:mkpass123@127.0.0.1:6380/0 \
mk test kits/redis
```
