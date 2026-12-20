// Why: one transfer, with retries, resume, uploads and curl's exit codes.
// What: Run, RunIn, Attempt, Upload, Collect and the Failure set.
// How: every attempt runs under --max-time; a retryable failure waits
// --retry-delay and tries again, and every failure is reported with the
// exit code curl gives it.

import httpkit
import std.fs
import std.hash
import std.http
import std.math
import std.net
import std.time
import std.url
import src.cookie
import src.origin

// the buffer a streamed body is read through, and the chunk written per read
const BodyBuffer = 32768

error Truncated(got: i64)
error LocalFile(why: fs.Error)
error Refused(status: int)
error Http3Required
error WrongRange

/// Why one attempt failed.
type Failure = http.Error | url.Error | fs.Error | Truncated | Refused | LocalFile | Http3Required | WrongRange

/// Runs job against c: one attempt, then up to job.retry more after a
/// retryable failure, all under job.max_time when it is set. Writes the
/// response, the messages and the exit code into res; never fails, so it
/// can be a task of its own. Allocates one arena on h for the transfer and
/// res's texts on h.
export Run(c: &http.Client, h: &Heap, io: Io, job: &Job, addrs: &origin.Addrs, res: mut Outcome) {
    RunIn(c, h, h.Alloc(), io, job, addrs, res)
}

/// Run with res's texts on al, which may be a budget smaller than the
/// response: a text that does not fit fails the transfer with exit code 27,
/// as curl's out of memory. Not a task of its own, since al stays on the
/// caller's side.
export RunIn(
    c: &http.Client,
    h: &Heap,
    al: &Alloc,
    io: Io,
    job: &Job,
    addrs: &origin.Addrs,
    res: mut Outcome,
) {
    var a := Arena.New(h) else {
        Report(al, res, job, 27, "out of memory")
        return
    }
    defer a.Free()
    scope s := io.Scope() {
        if d := job.max_time {
            s.CancelAfter(d)
        }
        var tries := 0
        for {
            tries += 1
            Attempt(&a, c, io, job, al, res) else e {
                if s.Expired() {
                    text := a.Fmt(
                        "timed out after {tries} attempt(s)",
                        (tries),
                    ) else { "timed out" }
                    Report(al, res, job, 28, text)
                    return
                }
                (code, text: described) := Describe(&a, e)
                // a refusal by --deny is reported as Refused, so say both
                text := if code == 7 && job.deny { "connection refused, or denied by --deny" } else { described }
                if tries > job.retry || !Retryable(code) {
                    Report(al, res, job, code, text)
                    return
                }
                // sleep no longer than the deadline leaves: past it the retry could not run
                wait := job.retry_delay
                if left := s.Remaining() {
                    if left.Nanos() <= wait.Nanos() {
                        Report(
                            al,
                            res,
                            job,
                            28,
                            a.Fmt(
                                "{text}; giving up after {tries} attempt(s), as the next would start past --max-time",
                                (text, tries),
                            ) else { "giving up" },
                        )
                        return
                    }
                }
                Note(
                    al,
                    res,
                    job,
                    a.Fmt(
                        "attempt {tries} failed: {text}; retrying",
                        (tries, text),
                    ) else { "retrying" },
                )
                io.Sleep(wait) else {
                    Report(al, res, job, 28, "timed out while waiting to retry")
                    return
                }
                continue
            }
            return
        }
    }
}

// Retryable is whether a failure with this exit code may pass on a second
// try: a refused or reset connection, a closed or cut transfer, a 5xx.
Retryable(code: int): bool {
    return code == 7 || code == 18 || code == 52 || code == 56 || code == 22
}

// Attempt makes one request for job and writes its result into res.
Attempt(
    a: &Arena,
    c: &http.Client,
    io: Io,
    job: &Job,
    al: &Alloc,
    res: mut Outcome,
): Failure!void *job into a {
    var u := try url.Parse(a, job.link, none)
    if job.h3_only && u.Scheme() != "https" {
        fail Http3Required
    }
    if job.query.Len() > 0 {
        q := u.Query()
        joined := if q.Len() > 1 { try a.Fmt("{q}&{job.query}", (q, job)) } else { job.query }
        u = try u.Set(a, url.Part.Search, joined)
    }
    var headers := List[http.Header].New(a)
    for h in job.headers {
        try headers.Push(h)
    }
    if v := job.cookie {
        try headers.Push(http.Header(name: "Cookie", value: v))
    }
    if v := job.since {
        try headers.Push(http.Header(name: "If-Modified-Since", value: v))
    }
    var resume_from: i64 = 0
    if path := job.output {
        if job.resume {
            try headers.Push(http.Header(name: "Accept-Encoding", value: "identity"))
            resume_from = try Existing(io, path)
            if resume_from > 0 {
                try headers.Push(http.Header(
                    name: "Range",
                    value: try a.Fmt("bytes={resume_from}-", (resume_from)),
                ))
            }
        }
    }
    method := if job.method.Len() > 0 { job.method } else if job.head { "HEAD" } else if job.body.Len() > 0 || job.data_file.IsSome() { "POST" } else { "GET" }
    req := http.ClientRequest(method, url: &u, headers: headers.Done()[..], body: job.body)
    if job.verbose {
        Verbose(a, al, res, &req, u.Path())
    }
    if path := job.output {
        try Save(a, c, io, job, &req, path, resume_from, al, res)
        return
    }
    if path := job.data_file {
        try Upload(a, c, io, job, &req, path, al, res)
        return
    }
    if job.versioned && (job.include || job.head || job.verbose || job.h3_only) {
        var x := try Do(a, c, io, job, &req)
        onerr x.Abandon()
        version := x.Version()
        status := x.status
        hs := x.headers
        data := try Collect(a, mut x, some(job.fetch_limit))
        try x.Close(io)
        try Received(a, al, res, job, version, status, hs)
        if !job.head {
            try PrintBody(a, al, res, job, data)
        }
    } else {
        reply := try c.Fetch(a, io, &req)
        try Received(a, al, res, job, http.HttpVersion.Http11, reply.status, reply.headers)
        if !job.head {
            try PrintBody(a, al, res, job, reply.body)
        }
    }
}

Do(
    a: &Arena,
    c: &http.Client,
    io: Io,
    job: &Job,
    req: &http.ClientRequest,
): Failure!http.Exchange from a, c {
    x := try c.Do(a, io, req)
    if job.h3_only && x.Version() != http.HttpVersion.Http3 {
        x.Abandon()
        fail Http3Required
    }
    return x
}

// Upload sends the file at path as the request's body through a Reader,
// with its size as Content-Length or, under --chunked, chunked, and keeps
// the response's body as Fetch would.
Upload(
    a: &Arena into a,
    c: &http.Client,
    io: Io,
    job: &Job,
    req: &http.ClientRequest,
    path: str,
    al: &Alloc,
    res: mut Outcome,
): Failure!void {
    var f := fs.Open(io, path) else e fail LocalFile(why: e)
    onerr f.Abandon()
    size := f.Size(io) else e fail LocalFile(why: e)
    len: ?i64 = if job.chunked { none } else { some(size) }
    var buf: [BodyBuffer]u8 = [0; BodyBuffer]
    var body := f.Reader(io, mut buf[..])
    var x := try c.DoStreaming(a, io, req, mut body, len)
    onerr x.Abandon()
    if job.h3_only && x.Version() != http.HttpVersion.Http3 {
        fail Http3Required
    }
    try f.Close(io)
    try Received(a, al, res, job, x.Version(), x.status, x.headers)
    data := try Collect(a, mut x, none)
    try x.Close(io)
    try PrintBody(a, al, res, job, data)
}

PrintBody(a: &Arena, al: &Alloc, res: mut Outcome, job: &Job, data: []u8): OutOfMemory!void {
    text := str.From(data) else {
        n := data.Len()
        Note(
            al,
            res,
            job,
            a.Fmt(
                "binary body of {n} bytes not shown; save it with -o FILE",
                (n),
            ) else { "binary body not shown" },
        )
        return
    }
    try res.out.Push(al, text)
}

// Collect reads the rest of x's body into a, growing its buffer by
// doubling.
Collect(a: &Arena, x: mut http.Exchange, limit: ?int): Failure![]u8 from a {
    var buf: [BodyBuffer]u8 = [0; BodyBuffer]
    var body := x.Body(mut buf[..])
    max := limit else { 9223372036854775807 }
    var data := try a.Slice[u8](math.Min(BodyBuffer, max))
    var n := 0
    for {
        if n == data.Len() {
            if n == max {
                var extra: [1]u8 = [0]
                got := try body.Read(mut extra[..])
                if got > 0 {
                    fail http.TooLarge
                }
                break
            }
            bigger := try a.Slice[u8](n + math.Min(n, max - n))
            (mut bigger[..n]).CopyFrom(data[..n])
            data = bigger
        }
        got := body.Read(mut data[n..]) else {
            if limit.IsSome() {
                fail ReadError
            }
            fail Truncated(got: i64(n))
        }
        if got == 0 {
            break
        }
        n += got
    }
    return data[..n]
}

// Existing is the size of the file at path, 0 when there is none.
Existing(io: Io, path: str): fs.Error!i64 {
    info := fs.Stat(io, path) else e {
        match e {
            fs.NotFound { return 0 }
            _ { fail e }
        }
    }
    return info.size
}

// Save streams the body of req's response into path through Client.Do,
// appending only the exact suffix after checking the returned range.
Save(
    a: &Arena into a,
    c: &http.Client,
    io: Io,
    job: &Job,
    req: &http.ClientRequest,
    path: str,
    from: i64,
    al: &Alloc,
    res: mut Outcome,
): Failure!void {
    var x := try Do(a, c, io, job, req)
    onerr x.Abandon()
    try Received(a, al, res, job, x.Version(), x.status, x.headers)
    var expected: ?i64 = none
    if job.resume && (x.status < 300 || x.status == 416) {
        action := httpkit.Resume(x.status, x.headers, from) else fail WrongRange
        match action {
            .Complete {
                try x.Close(io)
                if try Existing(io, path) != from { fail WrongRange }
                try Summary(a, io, al, res, job, path, "already complete")
                return
            }
            .Restart {}
            .Append(count) { expected = some(count) }
        }
    }
    if x.status >= 300 {
        try x.Close(io)
        return
    }
    var opts := fs.DefaultOptions
    opts.write = true
    if expected.IsNone() {
        opts.create = true
        opts.truncate = true
    }
    var f := try fs.OpenWith(io, path, opts)
    onerr f.Abandon()
    if expected.IsSome() && (try f.Seek(io, 0, fs.Whence.End)) != from { fail WrongRange }
    var buf: [BodyBuffer]u8 = Zero()
    var body := x.Body(mut buf[..])
    CopyResponse(io, mut body, mut f, expected) else e {
        // Roll back a rejected suffix. A fresh, interrupted download
        // keeps its prefix so the next attempt can ask for the rest.
        if expected.IsSome() { try f.Truncate(io.NoCancel(), from) }
        try f.Close(io.NoCancel())
        fail e
    }
    try f.Close(io)
    try x.Close(io)
    try Summary(a, io, al, res, job, path, if expected.IsSome() { "resumed" } else { "saved" })
}

// A response without Content-Length can still promise an exact suffix.
// Stop before writing an overlong chunk, even at the signed size limit.
CopyResponse(io: Io, body: mut Reader, f: mut fs.File, expected: ?i64): Failure!void {
    var got: i64 = 0
    var chunk: [BodyBuffer]u8 = Zero()
    for {
        n := body.Read(mut chunk[..]) else fail Truncated(got)
        if n == 0 { break }
        if left := expected {
            if i64(n) > left - got { fail WrongRange }
        }
        try f.WriteAll(io, chunk[..n])
        got += i64(n)
    }
    if want := expected {
        if got != want { fail Truncated(got) }
    }
}

// Summary reports a saved file by its size and CRC-32, read back from disk.
Summary(
    a: &Arena,
    io: Io,
    al: &Alloc,
    res: mut Outcome,
    job: &Job,
    path: str,
    how: str,
): fs.Error|OutOfMemory!void {
    if job.silent {
        return
    }
    var f := try fs.Open(io, path)
    onerr f.Abandon()
    var crc := hash.Crc32State.New()
    var size: i64 = 0
    var buf: [BodyBuffer]u8 = [0; BodyBuffer]
    for {
        n := try f.Read(io, mut buf[..])
        if n == 0 {
            break
        }
        crc.Bytes(buf[..n])
        size += i64(n)
    }
    try f.Close(io)
    sum := crc.Sum()
    try res.out.Push(
        al,
        try a.Fmt("{how} {path}: {size} bytes, crc32 {sum:08x}\n", (how, path, size, sum)),
    )
}

// Received checks a response's status and keeps what the caller prints of
// its head: the head itself under --include, and every Set-Cookie for the
// jar.
Received(
    a: &Arena,
    al: &Alloc,
    res: mut Outcome,
    job: &Job,
    version: http.HttpVersion,
    status: int,
    headers: []http.Header,
): Failure!void {
    for value in http.Values(headers, "Set-Cookie") {
        if value.Len() > cookie.MaxCookieBytes { continue }
        try res.cookies.Push(al, try a.Fmt("{value}\n", (value)))
    }
    protocol := match version {
        .Http2 { "HTTP/2" }
        .Http3 { "HTTP/3" }
        _ { "HTTP/1.1" }
    }
    if job.include || job.head {
        try res.out.Push(al, try a.Fmt("{protocol} {status}\n", (protocol, status)))
        for h in headers {
            if !h.name.StartsWith(":") {
                try res.out.Push(al, try a.Fmt("{h.name}: {h.value}\n", (h)))
            }
        }
        try res.out.Push(al, "\n")
    }
    if job.verbose {
        if job.versioned {
            try res.err.Push(al, try a.Fmt("< {protocol} {status}\n", (protocol, status)))
        } else {
            try res.err.Push(al, try a.Fmt("< {status}\n", (status)))
        }
    }
    if job.fail_status && status >= 400 {
        fail Refused(status)
    }
}

// Verbose writes the request line and headers to res's error text.
Verbose(a: &Arena, al: &Alloc, res: mut Outcome, req: &http.ClientRequest, path: str) {
    line := a.Fmt("> {req.method} {path}\n", (req, path)) else return
    res.err.Push(al, line) else {}
    for h in req.headers {
        text := a.Fmt("> {h.name}: {h.value}\n", (h)) else return
        res.err.Push(al, text) else {}
    }
}

// Report ends a transfer with code and message.
Report(al: &Alloc, res: mut Outcome, job: &Job, code: int, text: str) {
    res.code = code
    res.err.Push(al, "fetch: ") else {}
    res.err.Push(al, job.shown) else {}
    res.err.Push(al, ": ") else {}
    res.err.Push(al, text) else {}
    res.err.Push(al, "\n") else {}
}

// Note adds an informational line, unless --silent.
Note(al: &Alloc, res: mut Outcome, job: &Job, text: str) {
    if job.silent {
        return
    }
    res.err.Push(al, "fetch: ") else {}
    res.err.Push(al, job.shown) else {}
    res.err.Push(al, ": ") else {}
    res.err.Push(al, text) else {}
    res.err.Push(al, "\n") else {}
}

/// The exit code and message for a failed transfer, curl's codes where
/// curl has one: 3 a bad URL, 6 an unknown host, 7 a refused or denied
/// connection, 8 a reply that is not HTTP, 18 a body cut short, 22 a status of 400 or more under
/// --fail, 23 a file that cannot be written, 28 a timeout, 33 an incompatible
/// resume response, 35 a failed
/// TLS handshake, 26 a body file that cannot be read, 47 too many redirects, 52 no reply, 56 a reset, 60 a
/// certificate that does not verify, 63 a body past --fetch-limit, 65 a
/// streamed body a redirect asks for again, 27 a response past
/// --max-memory.
Describe(a: &Arena, e: Failure): (code: int, text: str) from a {
    text := a.Fmt("{e}", (e)) else { "error" }
    return match e {
        url.BadUrl | url.BadHost | url.IdnaUnsupported | http.BadUrl { (
            code: 3,
            text: a.Fmt("bad URL: {e}", (e)) else { text },
        ) }
        net.InvalidAddress { (code: 6, text: "could not resolve or parse the host") }
        net.Refused | net.Unreachable { (code: 7, text: "connection refused") }
        net.Unsupported { (code: 7, text: "connection not allowed") }
        WrongRange { (code: 33, text: "the response does not match the saved byte range") }
        Truncated(got) { (
            code: 18,
            text: a.Fmt("transfer closed after {got} body bytes", (got)) else { "transfer closed" },
        ) }
        Refused(status) { (
            code: 22,
            text: a.Fmt("the server answered {status}", (status)) else { "error status" },
        ) }
        http.ProxyRefused(code) { (
            code: 56,
            text: a.Fmt(
                "proxy refused CONNECT with HTTP status {code}",
                (code),
            ) else { "proxy refused CONNECT" },
        ) }
        http.Status(code) { (
            code: 22,
            text: a.Fmt("the server answered {code}", (code)) else { "error status" },
        ) }
        time.TimedOut { (code: 28, text: "timed out") }
        net.SecureFailed(why) { Secure(why) }
        http.TooManyRedirects { (code: 47, text: "too many redirects") }
        http.BodyNotReplayable { (
            code: 65,
            text: "the redirect asks for the body again, and a streamed body cannot be sent twice",
        ) }
        LocalFile(why) { (
            code: 26,
            text: a.Fmt(
                "cannot read the body file: {why}",
                (why),
            ) else { "cannot read the body file" },
        ) }
        Closed { (code: 52, text: "the server closed the connection without a reply") }
        net.Reset | ReadError { (code: 56, text: "the connection failed while receiving") }
        http.BadRequest { (code: 8, text: "the reply is not HTTP/1.1") }
        http.TooLarge { (code: 63, text: "the body is larger than --fetch-limit") }
        http.NoSecureTransport { (code: 1, text: "https is not available") }
        Http3Required { (code: 7, text: "an HTTP/3 connection is required") }
        OutOfMemory { (code: 27, text: "out of memory: the response does not fit in --max-memory") }
        fs.NotFound | fs.Denied | fs.IsDirectory | fs.NotDirectory | fs.NoSpace | fs.InvalidPath | fs.Exists { (
            code: 23,
            text: a.Fmt("cannot write the output file: {e}", (e)) else { text },
        ) }
        _ { (code: 1, text) }
    }
}

// Secure is the exit code and message of a failed TLS connection.
Secure(why: net.SecureFailure): (code: int, text: str) {
    return match why {
        .Handshake { (code: 35, text: "the TLS handshake failed") }
        .BadCertificate { (code: 60, text: "the server's certificate is malformed or misused") }
        .UnknownAuthority { (
            code: 60,
            text: "the server's certificate is not signed by a trusted root",
        ) }
        .Expired { (code: 60, text: "the server's certificate has expired") }
        .NameMismatch { (code: 60, text: "the server's certificate does not name the host") }
        .Protocol { (code: 35, text: "the TLS peer broke the protocol") }
        _ { (code: 35, text: "the TLS connection failed") }
    }
}
