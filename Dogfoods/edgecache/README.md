# edgecache

Replay a small HTTPS gateway's cache decisions from a local plan, inspect
a capture or verify an origin certificate against explicit trust anchors.
Every case runs offline. The origin is a versioned catalog and the clock
advances only when the plan says so. The HTTP/1.1 request parser and
response serializer process real message bytes in memory. This models
HTTP after TLS termination. It never dials a host.

The [HTTP Kit](../../kits/httpkit/README.md) reads the revision tag and checks the actual request fields against the selected representation. A conditional hit still carries the cache policy and ETag. When using a source build set `MK_KITS` to the absolute path of the checkout's `kits` directory.

## Try it

Build with `mk build -o edgecache Dogfoods/edgecache`. From this directory
run one of the following commands with the resulting executable.

```text
edgecache replay cases/plans/publish.txt
edgecache inspect cases/plans/pipeline.hex
edgecache verify cases/plans/root.pem cases/plans/chain.pem LOCALHOST 1700000000
```

## Replay

Use one command per line. Empty lines and lines starting with `#` are
ignored. Names are case sensitive. A URL is a single token. Only HTTPS is
accepted. User names and passwords are refused. Cache keys retain the
serialized nondefault port, path and entire query including a bare `?`.
Fragments never reach the origin. A publication receives a fresh
validator `"vN"` where N counts publications starting at one.

| Command | Effect |
| --- | --- |
| `PUBLISH URL SECONDS public TEXT` | Install UTF-8 content. A fresh cache entry keeps its previous revision until refresh, expiry or invalidation. |
| `PUBLISH URL SECONDS private TEXT` | Invalidate the shared copy and serve directly. A zero lifetime also bypasses the cache. |
| `GET URL` | Replay a retrieval and verify its serialized response. |
| `IF N URL` | Send a conditional GET. A matching revision returns 304 without a body. |
| `AUTH URL` | Send a fixed synthetic authorization field and bypass the shared copy. |
| `REFRESH URL` | Require origin validation. Renew the lifetime on a match, replace the entry on a change. |
| `REPEAT N URL` | Run N GETs, printing details only for a single request. |
| `ADVANCE SECONDS` | Move the clock and remove all expired entries, including those expiring exactly now. |
| `PURGE URL` | Remove the cached copy. |
| `REVOKE URL` | Delete a publication and any cached copy. |
| `CLEAR` | Empty the cache and retain the catalog and counters. |
| `LIMIT BYTES` | Set the byte limit and evict the least recently used copies until they fit. |
| `REPORT` | Print the current counters. A final report is automatic. |

The default cache holds 8 KiB of body data and at most 16 entries. Up to
64 origins or paths can be published together. Each lifetime or clock
step is at most one day, a body at most 32 KiB and a URL at most 2048
bytes. Plans allow 4096 lines and 4096 requests. Per-request arena storage
is reset between requests, including the 4096-request hot loop. Counters
measure transferred body bytes and cache decisions without wall-clock
thresholds. This is an explicit cache policy for controlled fixtures.
It does not implement arbitrary response directives or a full HTTP cache.

## Inspect

Each non-comment line contains one hex-encoded stream of HTTP requests.
One reader stays alive across pipelined requests. A malformed or partial
message rejects the entire capture. Each request is limited to 4096 head
plus decoded body bytes. Output counts messages, payload bytes and requests
with authorization or a nonempty query. No headers or bodies are logged.

## Verify

Supply separate root and leaf-first PEM files, a DNS name or IP literal
(bracket IPv6), and a Unix time in seconds. DNS names go through strict
IDNA. The fixtures are the public Mk benchmark certificates from
`std/x509/tests_system.mk`. This tests experimental `std.x509` path and
hostname verification with a fixed trust store and time. It does not
test a live TLS handshake, revocation or the host's system trust store.

All input files are UTF-8, at most 256 KiB each. Exit 0 indicates success,
1 indicates rejected input or a failed check and 2 indicates incorrect
command-line usage.

## Section 18 lines

```text
// std.fs
fs.Open(io: Io, p: str): fs.Error!File
File.Read(mut self, io: Io, buf: mut []u8): fs.Error!int
File.Abandon(self)
// std.proc
proc.Exit(code: int): never
// std.encoding
encoding.HexDecode(a: &Arena, s: str): encoding.Error|OutOfMemory![]u8 from a
// std.http
http.ReadRequest(a: &Arena, io: Io, r: mut Reader, limit: int): http.Error!Request from a
Request.Header(&self, name: str): ?str from self
Response.New(a: &Arena): Response
Response.Status(mut self, code: int)
Response.Header(mut self, name: str, value: str): OutOfMemory!void
Response.Body(mut self, data: []u8): OutOfMemory!void
Response.Send(&self, io: Io, w: mut Writer): http.Error!void
// std.net
net.ParseAddr(s: str): net.Error!Addr
// std.time
time.FromUnix(seconds: i64, nanos: i64): Time
// std.url
url.Parse(a: &Arena, input: str into a, base: ?&Url): url.Error|OutOfMemory!Url from a, input
Url.Href(&self): str from self
Url.Scheme(&self): str from self
Url.Username(&self): str from self
Url.Password(&self): str from self
Url.Hostname(&self): str from self
Url.Origin(&self, a: &Arena): OutOfMemory!str from a
url.DomainToAscii(a: &Arena, domain: str, strict: bool): url.Error|OutOfMemory!str from a
// std.x509
x509.ParsePem(a: &Arena, pem: str): x509.Error!List[Certificate] from a
x509.Verify(a: &Arena, io: Io, chain: []Certificate, roots: &Pool, now: time.Time, host: str): x509.Error!void
Pool.New(certs: []Certificate): Pool from certs
Certificate.PublicKey(&self): crypto.Error!crypto.PublicKey from self
```
