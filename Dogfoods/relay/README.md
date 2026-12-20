# Relay

The relay reads repeated connection fields with `std.http.Values` and checks each token with the [HTTP Kit](../../kits/httpkit/README.md). If your compiler was built from source, set `MK_KITS` to the absolute path of the repository's `kits` directory.

An offline reverse proxy and load generator. Pick HTTP/1.1, cleartext HTTP/2,
or TLS HTTP/3 independently on each side. The program opens two loopback
listeners and forwards uploads to an in-process echo origin. The load client
checks the actual HTTP version of each hop, the echoed bytes and the status.

```sh
cd Dogfoods/relay
mk run -- load h1 h2 16 32768 0
mk run -- load h2 h3 1 1024 0 ../fetch/cases/data/tls
mk run -- load h2 h2 8 8192 50
mk run -- slow h2 h1 1 32768 0
mk run -- goaway h1 h2 2 128 0
mk run -- sim-loss h3 h1 1 2048 0 ../fetch/cases/data/tls
```

After the mode and protocol pair, give the number of parallel requests
(1–16), the upload bytes per request (0–65,536) and the percentage to
cancel (0–100, rounded down to a whole request). For HTTP/3, give a directory
containing `root.pem`, `server.pem` and `server.key`. The examples use
the public loopback test identity from [fetch](../fetch).

To run separate processes, start the origin in one terminal and the
relay in another. Both bind to IPv4 loopback and stop on Ctrl+C.

```sh
mk run -- origin h2 8091
mk run -- serve h1 h2 8090 8091
curl http://127.0.0.1:8090/echo
```

The serve command can also use another loopback origin on its specified
port. The built-in standalone origin accepts GET and echoes the body of
POST requests to `/echo`.

### Check a file range

```sh
mk run -- upload stream ../pack/cases/data/tar/noise.bin 41 5019
mk run -- upload metered ../pack/cases/data/tar/noise.bin 41 5019
mk run -- upload datagram ../pack/cases/data/tar/noise.bin 41 5019
mk run -- upload rebind ../pack/cases/data/tar/noise.bin 41 5019
mk run -- upload mux ../pack/cases/data/tar/noise.bin 41 5019 ../fetch/cases/data/tls
mk run -- upload retry ../pack/cases/data/tar/noise.bin 41 5019 ../fetch/cases/data/tls
```

Choose a file, a byte offset and a length up to 65,536 bytes. The client
reads the expected bytes independently. The loopback receiver checks every
byte and the end of the range before acknowledging the transfer.

- `stream` sends a vectored HTTP/1.1 header and the selected range directly
  from the file. The receiver switches from a one-byte read to a buffered
  body reader, with the requested length as its limit. The handler commits
  the verified length to a single-slot channel before sending its reply.
  The caller checks both the reply and the committed length.
- `metered` sends the same request through a transport that forwards socket
  buffer settings and counts all completed writes, including the headers.
- `datagram` uses two connected UDP sockets on IPv4 loopback. It requests
  and checks the Don't Fragment setting on the sender. Each group of up
  to four packets carries at most 4 KiB of data. The receiver accepts any
  order in that group and checks indices, lengths, bytes and peer before
  acknowledging it. A header-only packet represents an empty range.
- `rebind` uses the same packet checks on a seeded simulated network.
  It drops the first greeting, changes the sender port and replies to
  the address observed on the retry. Neither mode contacts an external
  endpoint.
- `mux` and `retry` use QUIC with the `mk-range/1` application protocol.
  They require the same local certificate directory as HTTP/3. In `retry`
  the receiver rejects an initial proposal. The client checks the reset
  code before opening a fresh stream on the same connection.

### Read a running proxy's metrics

Start the proxy with `mk run -- serve h1 h2 8090 8091 --metrics`. The
listening address is flushed to stdout even when a parent process reads
it through a pipe. Port zero asks the OS to choose a port. With this option
the following GET paths are local, and scrapes do not count as traffic.

| Path | Representation |
| --- | --- |
| `/metrics` | Prometheus text with counters, a gauge and cumulative buckets |
| `/metrics.json` | The same series with integer values and the last sampled trace reference, if any |

Without `--metrics`, these paths reach the configured origin as usual.
The two labels are the configured front and back protocols. The
[telemetry Kit](../../kits/telemetry/README.md) keeps five series. They
count proxied requests, handler failures and active calls, and measure
request body bytes and handler duration in nanoseconds. A forwarded
upstream error status is still a completed exchange. If a metric would
overflow, the request continues with that reading unchanged.

The duration histogram can retain one sampled `traceparent` supplied
by a client. Use the JSON endpoint only where readers may see these
identifiers. Invalid or repeated fields produce no new exemplar. The
proxy never uses trace IDs or request paths as labels.

The cancellation case uses HTTP/2 on both sides. It abandons selected
responses after their heads arrive, waits for the origin to observe the
failed writes and checks that every relay handler has returned. The
`goaway` mode serves one upload, stops and joins the HTTP/2 origin, and
starts another origin on the same listener. It checks that the relay's
existing client can reach the new round.
The `sim-loss` mode runs on a seeded `std.sim` network with 10% datagram
loss and requires an HTTP/3 hop.

The relay filters connection-specific fields on both hops and uses its
configured origin for authority. It forwards parsed path and query bytes
when the URL parser preserves them. The server API buffers uploads. On
downloads, the relay reads and flushes one block at a time using two
4 KiB buffers per handler. The response API copies each block into the
handler arena, so the relay caps that retained response data at 64 KiB.
A shared gate limits active forwards to 16 across all connections. Each
handler owns one linear permit and keeps its retained byte count with it.
The same deferred cleanup subtracts those bytes and releases the permit
on completion, error or cancellation.
The slow reader consumes 257 bytes at a time with an 8 KiB HTTP/2 receive
window. Its output reports the configured limits and, for a single request,
the peak total of admitted request bodies and retained response copies.

Run the offline cases from the repository root with
`go run ./tools/dogfood run -only relay`. The cases compare transfer
counts and byte totals. A run fails if any expected exchange, origin
validation, or cancellation is missing.

## Section 18 lines

```text
Slice[T].CopyFrom(mut self, src: []T) *src into self
Heap.Alloc(&self): &Alloc
interface Free {
str.EndsWith(self, suffix: str): bool
str.From(bytes: []u8): Utf8Error!str
Reader.ReadAll(mut self, buf: mut []u8): ReadError!int
System.Print[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
System.PrintErr[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
Arena.New(h: &Heap): OutOfMemory!Arena
Arena.Free(self) ends self
Reader.Read(mut self, buf: mut []u8): ReadError!int
Io.Scope(self): Scope
Io.Sleep(self, d: time.Duration): Canceled!void
Scope.Cancel(&self)
Scope.CancelAfter(&self, d: time.Duration)

// std.atomic
AtomicInt.New(n: i64): AtomicInt
AtomicInt.Add(&self, n: i64): i64
AtomicInt.Load(&self): i64
AtomicInt.Store(&self, n: i64)

// std.fs
fs.Open(io: Io, p: str): fs.Error!File
File.ReadAt(&self, io: Io, pos: i64, buf: mut []u8): fs.Error!int
File.Abandon(self)
File.Size(&self, io: Io): fs.Error!i64
fs.ReadText(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory!str from a

// std.net
net.Bind(io: Io, addr: str): net.Error!Datagram
Datagram.Connect(&self, io: Io, to: Addr): net.Error!void
Datagram.LocalAddr(&self): Addr
Datagram.SetBuffers(&self, recv: int, send: int): net.Error!void
Datagram.SetDontFragment(&self): net.Error!void
Datagram.DontFragment(&self): net.Error!bool
Datagram.Share(self): SharedDatagram
Datagram.Close(self)
SharedDatagram.Send(&self, io: Io, data: []u8, to: ?Addr): net.Error!void
SharedDatagram.SendBatch(&self, io: Io, buf: []u8, seg: int, to: ?Addr): net.Error!void
SharedDatagram.Recv(&self, io: Io, buf: mut []u8): net.Error!(n: int, peer: Addr)
SharedDatagram.TryRecv(&self, io: Io, buf: mut []u8): net.Error!?(n: int, peer: Addr)
SharedDatagram.Port(&self): int
SharedDatagram.LocalAddr(&self): Addr
SharedDatagram.Close(self)
Stream.SetBuffers(&self, recv: int, send: int): net.Error!void
linear struct SharedDatagram {
error StreamReset(code: u64)
error MuxClosed(code: u64, app: bool, peer: bool)
type Error = Refused | Reset | AddrInUse | Unreachable | InvalidAddress | Os | Canceled | Closed | time.TimedOut | Unsupported | SecureFailed | StreamReset | MuxClosed | OutOfMemory
net.Dial(io: Io, addr: str): net.Error!Stream
Listener.Addr(&self): Addr
Stream.WriteVectored(&self, io: Io, bufs: [][]u8): net.Error!int
Stream.SendFile(&self, io: Io, file: &fs.File, offset: i64, len: i64): net.Error!i64
Stream.Reader(&self, io: Io, buf: mut []u8): Reader from self, buf
Stream.Close(self)
net.ParseAddr(s: str): net.Error!Addr
Stream.Conn(self): Conn
Conn.Read(&self, io: Io, buf: mut []u8): net.Error!int
Conn.WriteAll(&self, io: Io, data: []u8): net.Error!void
Conn.WriteVectored(&self, io: Io, bufs: [][]u8): net.Error!int
Conn.SendFile(&self, io: Io, file: &fs.File, offset: i64, len: i64): net.Error!i64
Conn.Shutdown(&self, io: Io, how: Shutdown): net.Error!void
Conn.Reader(&self, io: Io, buf: mut []u8): Reader from self, buf
Conn.PeerAddr(&self): ?Addr
Conn.SetBuffers(&self, recv: int, send: int): net.Error!void
Conn.Close(self, io: Io): net.Error!void
Conn.Abandon(self)
net.ReserveConn[T: Transport + Send + Share](h: &Heap): OutOfMemory!ConnSlot[T] from h
net.FillBufferedConn[T: Transport + BufferedTransport + Send + Share](slot: ConnSlot[T], t: T): Conn from slot, t
interface BufferedTransport {
interface Transport {
MuxStream.Id(&self): i64
Mux.Open(&self, io: Io, uni: bool, wait: bool): net.Error!?MuxStream
Mux.Accept(&self, io: Io, uni: bool, wait: bool): net.Error!?MuxStream
Mux.Read(&self, io: Io, s: &MuxStream, buf: mut []u8, wait: bool): net.Error!?int
Mux.Write(&self, io: Io, s: &MuxStream, data: []u8, fin: bool): net.Error!void
Mux.Credit(&self, s: &MuxStream, total: i64)
Mux.Wait(&self, io: Io, ids: []i64, incoming: bool): net.Error!MuxReady
Mux.Reset(&self, s: &MuxStream, code: u64)
Mux.Stop(&self, s: &MuxStream, code: u64)
Mux.Release(&self, s: MuxStream)
Mux.Limits(&self): MuxLimits
Mux.Usable(&self, io: Io): bool
Mux.PeerAddr(&self): ?Addr
Mux.Close(self, io: Io, code: u64): net.Error!void
Mux.Abandon(self)
MuxListener.Run(&self, io: Io): net.Error!void
MuxListener.Accept(&self, io: Io): net.Error!Mux
MuxListener.Port(&self): int
MuxListener.Close(self)
MuxDialer.Dial(&self, h: &Heap, io: Io, to: Addr, host: str, alpn: str): net.Error!Mux from h
MuxServer.Listen(&self, h: &Heap, io: Io, addr: str, alpn: str): net.Error!MuxListener from h, self
enum MuxReady {
struct MuxLimits {
linear struct MuxStream {
linear view struct Mux {
linear view struct MuxListener {
plain view struct MuxDialer {
plain view struct MuxServer {
enum Shutdown {
struct Addr {
net.Listen(io: Io, addr: str): net.Error!Listener
Listener.Port(&self): int
Listener.Close(self)

// std.proc
proc.WaitSignal(io: Io, s: Signal): Canceled!void

// std.sync
Chan[T].New(a: &Alloc, capacity: int): OutOfMemory!Chan[T]
Chan[T].TrySend(&self, x: T into self): Closed!?T
Chan[T].Recv(&self, io: Io): Canceled|Closed!T
Chan[T].Close(&self)
Chan[T].Free(self, a: &Alloc)
Mutex[T].New(x: T): Mutex[T]
Mutex[T].Lock(&self, io: Io): Canceled!Guard[T]
Semaphore.New(permits: int): Semaphore
Semaphore.AcquirePermit(&self, io: Io, n: int): Canceled!Permit from self
Permit.Release(self)

// std.http
http.ServeChan[C: Share, T: Send](h: &Heap into ch, io: Io, l: &net.Listener, o: &ServerOptions, c: &C, ch: &Chan[T], handle: fn(c: &C, h: &Heap into ch, ch: &Chan[T], a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): http.Error!void): http.Error!void
error Protocol(code: u64)
Link.PeerAddr(&self): ?net.Addr
Link.ReadBody(&self, io: Io, buf: mut []u8): http.Error!int
Link.SetBodyLimit(&self, max_bytes: i64)
Link.BodyReader(&self, io: Io, buf: mut []u8): Reader from self, buf
Client.New(h: &Heap, l: ClientLimits): Client from h, l
Client.Do(&self, a: &Arena, io: Io, req: &ClientRequest): http.Error!Exchange from a, self
Client.Fetch(&self, a: &Arena, io: Io, req: &ClientRequest): http.Error!Reply from a
Client.Drive(&self, io: Io): Canceled!void
Client.Stop(&self)
Client.Close(self)
Exchange.Version(&self): HttpVersion
Exchange.Body(mut self, buf: mut []u8): Reader from self, buf
Exchange.Close(self, io: Io): http.Error!void
Exchange.Abandon(self)
http.ServeOn[C: Share](h: &Heap, io: Io, l: &net.Listener, o: &ServerOptions, c: &C, handle: fn(c: &C, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): http.Error!void): http.Error!void
Response.Status(mut self, code: int)
Response.Header(mut self, name: str, value: str): OutOfMemory!void
Response.Body(mut self, data: []u8): OutOfMemory!void
Response.Flush(mut self, io: Io, link: &Link): http.Error!void
Link.Version(&self): HttpVersion

// std.quic
quic.Connector(c: &Config): net.MuxDialer from c
quic.Acceptor(c: &Config): net.MuxServer from c

// std.crypto
crypto.ParsePrivateKey(der: []u8): crypto.Error!PrivateKey

// std.encoding
encoding.ParsePem(a: &Arena, text: str into a): encoding.Error|OutOfMemory!List[PemBlock] from a, text

// std.sim
Sim.Run(mut self)
Sim.Blackhole(mut self, port: int, on: bool)
Sim.Rebind(mut self, port: int)
Sim.New(a: &Arena, seed: u64): OutOfMemory!Sim from a
Sim.Io(&self): Io
Sim.SetNetFaults(mut self, f: NetFaults)
Sim.Free(self)

// std.url
url.Parse(a: &Arena, input: str into a, base: ?&Url): url.Error|OutOfMemory!Url from a, input
Url.Path(&self): str from self
Url.Query(&self): str from self

// std.x509
x509.ParsePem(a: &Arena, pem: str): x509.Error!List[Certificate] from a
Pool.New(certs: []Certificate): Pool from certs

// std.tls
tls.Acceptor(c: &Config): net.Secure from c
```
