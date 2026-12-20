// Why: a 206 with the wrong offset cannot extend a local file.
// What: selection and restart decisions for partial responses.
// How: compare the selected offsets with a byte-by-byte predicate and
// independently vary every field of a complete response.

import std.http

Pick(value: str, n: i64): Selection {
    hs := [http.Header(name: "range", value)]
    return SelectRange(hs[..], n).Must()
}

CheckInterval(choice: Selection, size: int, lo: int, hi: int) {
    match choice {
        .Whole { Assert(hi < lo) }
        .Unsatisfied { Assert((size == 0 || lo >= size) && hi >= lo) }
        .Partial(first, end) {
            Assert(first >= 0 && first < end && end <= i64(size))
            for i in 0..size {
                Assert((lo <= i && i <= hi) == (first <= i64(i) && i64(i) < end))
            }
        }
    }
}

test "HTTP Kit byte range intervals and suffixes" (sys: &System) {
    var scratch := try sys.arena.Sub()
    defer scratch.Free()
    for size in 0..17 {
        for start in 0..20 {
            for last in 0..20 {
                scratch.Reset()
                value := try scratch.Fmt("bytes={start}-{last}", (start, last))
                CheckInterval(Pick(value, i64(size)), size, start, last)
            }
            scratch.Reset()
            prefix := try scratch.Fmt("BYTES={start}-", (start))
            suffix := try scratch.Fmt("bytes=-{start}", (start))
            CheckInterval(Pick(prefix, i64(size)), size, start, size + 20)
            CheckInterval(Pick(suffix, i64(size)), size, size - start, size)
        }
    }
}

test "HTTP Kit range grammar and signed boundaries" {
    max: i64 = 9223372036854775807
    for value in ["bytes=+2-", "bytes=1-2,3-4", "bytes=1-0", "bytes=-", "bytes= --4",
        "pages=1-4", "bytes=1--4", "bytes=1-2x", "bytes=92233720368547758099-92233720368547758098"] {
        match Pick(value, max) {
            .Whole {}
            _ { Assert(false) }
        }
    }
    for value in [
        "bytes=-0009223372036854775808",
        "bytes=0-9223372036854775807",
        "bytes=0-9223372036854775808",
    ] {
        match Pick(value, max) {
            .Partial(first, end) { Assert(first == 0 && end == max) }
            _ { Assert(false) }
        }
    }
    repeated := [
        http.Header(name: "Range", value: "bytes=1-"),
        http.Header(name: "range", value: "bytes=0-"),
    ]
    match try SelectRange(repeated[..], max) {
        .Whole {}
        _ { Assert(false) }
    }
    match SelectRange(repeated[..], -1) {
        err(Invalid(problem)) { Assert(problem == Problem.Range) }
        ok(_) { Assert(false) }
    }
}

InvalidResume(code: int, n: i64, hs: []http.Header) {
    match Resume(code, hs, n) {
        err(Invalid(problem)) { Assert(problem == Problem.Range) }
        ok(_) { Assert(false) }
    }
}

test "HTTP Kit resume accepts only the requested suffix" {
    ok_part := http.Header(name: "Content-Range", value: "bytes 3-5/6")
    valid := [ok_part, http.Header(name: "Content-Length", value: "3")]
    match try Resume(206, valid[..], 3) {
        .Append(count) { Assert(count == 3) }
        _ { Assert(false) }
    }
    match try Resume(200, valid[..0], 3) {
        .Restart {}
        _ { Assert(false) }
    }
    done := [http.Header(name: "content-range", value: "BYTES */3")]
    match try Resume(416, done[..], 3) {
        .Complete {}
        _ { Assert(false) }
    }
    InvalidResume(416, 2, done[..])
    InvalidResume(416, 4, done[..])
    InvalidResume(416, 3, valid[..])
    InvalidResume(200, 3, valid[..])
    InvalidResume(206, 0, valid[..])
    InvalidResume(206, 3, valid[..0])
    InvalidResume(204, 3, valid[..0])
    for value in ["bytes 3-6/6", "bytes 3-4/6", "bytes 4-5/6", "bytes 2-5/6", "bytes 3-5/*",
        "bytes 3-5/9223372036854775808", "bytes +3-5/6", "other 3-5/6", "bytes 3-5/6,3-5/6", "bytes 3-5/0"] {
        bad := [http.Header(name: "Content-Range", value)]
        InvalidResume(206, 3, bad[..])
    }
    for h in [ok_part, http.Header(name: "Content-Encoding", value: "gzip"),
        http.Header(name: "Content-Length", value: "4"),
        http.Header(name: "Content-Type", value: "Multipart/ByteRanges; boundary=part")] {
        bad := [ok_part, h]
        InvalidResume(206, 3, bad[..])
    }
    dup := [ok_part, valid[1], valid[1]]
    InvalidResume(206, 3, dup[..])
    top := [http.Header(
        name: "Content-Range",
        value: "bytes 9223372036854775806-9223372036854775806/9223372036854775807",
    )]
    match try Resume(206, top[..], 9223372036854775806) {
        .Append(count) { Assert(count == 1) }
        _ { Assert(false) }
    }
}
