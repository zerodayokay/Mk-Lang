// Why: a numeric address can end with the same digits as another domain.
// What: accepting a cookie and later selecting it for a request.
// How: keep the clock fixed and inspect only the public jar operations.

import std.time

test "Fetch cookie address suffixes do not establish domain scope" (sys: &System) {
    a := sys.arena
    now := time.FromUnix(1700000000, 0)
    var jar := NewJar(a)
    try jar.Receive(a, "127.0.0.1", "/", "x=1; Domain=0.1", now)
    Assert((try jar.Header(a, "127.0.0.1", "/", false, now)).IsNone())
    try jar.Receive(a, "127.0.0.1", "/", "y=2; Domain=127.0.0.1", now)
    Assert((try jar.Header(a, "127.0.0.1", "/", false, now)).Must() == "y=2")
}

test "Fetch cookie host labels compare without ASCII case" (sys: &System) {
    a := sys.arena
    now := time.FromUnix(1700000000, 0)
    var jar := NewJar(a)
    try jar.Receive(a, "Docs.Example.test", "/a/b", "x=1; Domain=.EXAMPLE.TEST; Max-Age=1", now)
    Assert((try jar.Header(a, "www.example.TEST", "/a/c", false, now)).Must() == "x=1")
    Assert((try jar.Header(a, "www.example.test", "/abc", false, now)).IsNone())
    Assert((try jar.Header(a, "www.example.test", "/a", false, now.Add(time.Seconds(1)))).IsNone())
}
