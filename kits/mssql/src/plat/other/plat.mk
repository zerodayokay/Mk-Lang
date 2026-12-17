// Why: non-Windows targets (Linux and macOS) must compile kits/mssql cleanly
// with zero unsafe code while reporting clear Unsupported errors when callers
// request Windows Named Pipes or Windows SSPI integrated authentication.
//
// What: zero-unsafe portable stubs matching the exact Windows plat module API
// (DialPipe, SspiSession, SspiInit, Step, Close, SspiError/SspiErr/SspiNotSupported).
//
// How: returns net.Unsupported and SspiNotSupported directly without OS calls.

import std.net

/// SSPI security API failure carrying a status code and step name.
export error SspiErr(status: i32, step: str)

/// Platform does not support Windows SSPI authentication.
export error SspiNotSupported

/// Error union returned by SspiInit and SspiSession.Step.
export type SspiError = SspiErr | SspiNotSupported | Canceled | OutOfMemory

/// Stub SSPI session handle for non-Windows targets. Linear: end with Close.
export linear struct SspiSession {
    unused: u8
}

/// Named pipes are only supported on Windows.
export DialPipe(h: &Heap, io: Io, pipe_name: str): net.Error!net.Conn from h {
    _ = h
    _ = io
    _ = pipe_name
    fail net.Unsupported
}

/// Windows SSPI is only supported on Windows.
export SspiInit(
    a: &Arena,
    io: Io,
    spn: str,
    domain: str,
    user: str,
    password: str,
    use_creds: bool,
): SspiError!(session: SspiSession, token: []u8, done: bool) from a {
    _ = a
    _ = io
    _ = spn
    _ = domain
    _ = user
    _ = password
    _ = use_creds
    fail SspiNotSupported
}

/// Stub SSPI step for non-Windows targets.
export SspiSession.Step(
    mut self,
    a: &Arena,
    io: Io,
    spn: str,
    server_token: []u8,
): SspiError!(token: []u8, done: bool) from a {
    _ = a
    _ = io
    _ = spn
    _ = server_token
    fail SspiNotSupported
}

/// Releases the stub SSPI session.
export SspiSession.Close(self, io: Io) {
    _ = io
    SspiSession(..) := self
}
