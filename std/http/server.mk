// Why: ServeWith hides its internally bound net.Listener, so binding an
// ephemeral port ("127.0.0.1:0") leaves callers unable to learn which port the
// OS assigned.
//
// What: linear view Server (Listen, ListenIn, Addr, Port, Serve, ServeChan,
// Close) and ServeWithAddr, exposing the bound net.Addr before accepting clients.
//
// How: wraps net.Listen and ServeOn/ServeChan in safe Mk without breaking the
// existing five-argument ServeWith signature.

import std.net

/// A bound HTTP listener ready to serve with ServeWith's engine. Calling
/// Listen or ListenIn (for instance with port 0) lets the caller inspect
/// Addr() or Port() before calling Serve; Close releases the listener.
export linear view struct Server {
    h: &Heap
    io: Io
    l: net.Listener
}

/// Binds addr for HTTP serving; inspect Addr() or Port() before Serve. O(1)
/// runtime call; allocates nothing. Fails with net.Listen's error.
export Server.Listen(sys: &System, addr: str): Error!Server from sys.heap {
    return try Server.ListenIn(sys.heap, sys.io, addr)
}

/// As Listen, taking explicit heap and Io so a task may construct and share
/// it. O(1) runtime call; allocates nothing. Fails with net.Listen's error.
export Server.ListenIn(h: &Heap, io: Io, addr: str): Error!Server from h {
    l := try net.Listen(io, addr)
    return Server(h, io, l)
}

/// The listener's bound address (useful when bound to port 0). O(1);
/// allocates nothing.
export Server.Addr(&self): net.Addr {
    return self.l.Addr()
}

/// The listener's bound TCP port, 0 when unknown or Unix-domain. O(1);
/// allocates nothing.
export Server.Port(&self): int {
    return self.l.Port()
}

/// Serves every accepted connection with o's settings as ServeOn does until
/// cancelled. O(bytes served) per connection; each connection allocates one
/// arena from self's heap, reset after each response. Fails with Accept's
/// Closed or InvalidAddress; other Accept errors wait and try again.
export Server.Serve[C: Share](
    &self,
    o: &ServerOptions,
    c: &C,
    handle: fn(c: &C, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void,
): Error!void {
    try ServeOn(self.h, self.io, &self.l, o, c, handle)
}

/// Serves every accepted connection with o's settings and ServeChan's relay
/// channel until cancelled. O(bytes served) per connection; each connection
/// allocates one arena from rh, reset after each response. Fails with
/// Accept's Closed or InvalidAddress; other Accept errors wait and try again.
export Server.ServeChan[C: Share, T: Send](
    &self,
    rh: &Heap into ch,
    ch: &Chan[T],
    o: &ServerOptions,
    c: &C,
    handle: fn(
        c: &C,
        h: &Heap into ch,
        ch: &Chan[T],
        a: &Arena,
        io: Io,
        req: &Request,
        res: mut Response,
        link: &Link,
    ): Error!void,
): Error!void {
    try ServeChan(rh, self.io, &self.l, o, c, ch, handle)
}

/// Closes the server's listener. O(1) runtime call; allocates nothing.
export Server.Close(self) {
    Server(l, ..) := self
    l.Close()
}

/// Binds addr, sends the listener's bound net.Addr onto bound once listening
/// (closing bound if net.Listen fails), then serves with o's settings until
/// cancelled. Taking h and io rather than &System allows running in a child
/// task. O(bytes served) per connection; each connection allocates one arena
/// from h, reset after each response. Fails with net.Listen's error, bound's
/// Closed or Canceled on Send, or Accept's Closed or InvalidAddress.
export ServeWithAddr[C: Share](
    h: &Heap,
    io: Io,
    addr: str,
    o: &ServerOptions,
    bound: &Chan[net.Addr],
    c: &C,
    handle: fn(c: &C, a: &Arena, io: Io, req: &Request, res: mut Response, link: &Link): Error!void,
): Error!void {
    l := net.Listen(io, addr) else e {
        bound.Close()
        fail e
    }
    defer l.Close()
    try bound.Send(io, l.Addr())
    try ServeOn(h, io, &l, o, c, handle)
}
