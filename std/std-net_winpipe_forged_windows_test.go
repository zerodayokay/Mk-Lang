// Why: a WinPipe peer is another process that writes whatever bytes it
// likes, so a handle frame may name a handle number that is live in the
// receiver; only a second real process shows what the receiver does with
// a number from a foreign handle table.
//
// What: TestWinPipeForgedHandlesCrossProcess, table-driven over a forged
// pushed frame, a forged pulled frame and a genuine SendHandles transfer.
//
// How: builds one Mk program with mk.exe from the repository root; its
// "serve" mode owns a shared-memory section (the victim), prints its handle
// number, accepts one client and reports what RecvHandles returned and
// whether the victim is still open; the other modes dial and forge or send,
// and "serve-late" accepts only once its input ends.

package std

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"mk/internal/childproc"
)

const winPipeForgedPkg = `const Package = pkg.Package(
    name: "pipeforge",
    bins: [pkg.Bin(name: "pipeforge", root: "src/main", link_script: "", cpu: "", subsystem: "console")],
    deps: [],
    c_sources: [],
    c_imports: [],
    asm_sources: [],
    targets: [],
    unsafe_modules: ["src/main"],
    links: [],
)
`

const winPipeForgedMain = `import std.net
import std.vm

// ParseU reads s as a decimal number; 0 for anything else.
ParseU(s: str): u64 {
    var v: u64 = 0
    for c in s.AsBytes() {
        if c < 48 || c > 57 {
            return 0
        }
        v = v * 10 + u64(c - 48)
    }
    return v
}

// PutLE writes the n low bytes of v at b[off..], least significant first.
PutLE(b: mut []u8, off: int, v: u64, n: int) {
    for i in 0..n {
        b[off + i] = Trunc[u8]((v >> Cast[u64](8 * i)) & 0xFF)
    }
}

// Live reports whether h is an open section handle of this process.
Live(h: uint): bool {
    pid := net.WinCurrentPid() else {
        return false
    }
    d := net.DuplicateHandle(h, pid) else {
        return false
    }
    unsafe "d is a duplicate this process owns" {
        r := vm.SharedRegion.FromHandle(d) else {
            return true
        }
        r.Release()
    }
    return true
}

// Serve owns a victim section, accepts one client on name, receives one
// handle frame (taking pushed frames when trust) and reports the result.
Serve(sys: &System, name: str, trust: bool): WriteError|OutOfMemory!int {
    io := sys.io
    a := sys.heap.Alloc()
    var out := sys.Stdout()
    var srv := net.ListenWinPipe(io, name) else {
        try Print(mut out, "listen-err\n")
        try out.Flush()
        return 1
    }
    defer srv.Close()
    unsafe "the victim is a section this process owns" {
        reg := vm.SharedRegion.New(65536) else {
            try Print(mut out, "region-err\n")
            try out.Flush()
            return 2
        }
        defer reg.Release()
        victim := reg.Handle()
        try Print(mut out, "READY {victim}\n", (victim: victim))
        try out.Flush()
        var conn := srv.Accept(io) else e {
            try Print(mut out, "accept-err {e}\n", (e: e))
            try out.Flush()
            return 3
        }
        defer conn.Close()
        if trust {
            conn.TrustPushedHandles()
        }
        var got := HeapList[uint].New(a)
        defer got.Free(a)
        var buf: [16]u8 = [0; 16]
        n := conn.RecvHandles(a, io, mut buf[..], mut got) else { -1 }
        var hits := 0
        for h in got.Items() {
            if h == victim {
                hits += 1
            }
        }
        live := if Live(victim) { 1 } else { 0 }
        try Print(mut out, "RESULT n={n} got={g} raw={hits} live={live}\n", (n: n, g: got.Len(), hits: hits, live: live))
        if n > 0 && got.Len() == 1 && got[0] != victim {
            r2 := vm.SharedRegion.FromHandle(got[0]) else {
                try Print(mut out, "CONTENT none\n")
                try out.Flush()
                return 0
            }
            var b: [5]u8 = [0; 5]
            r2.View().CopyIn(0, mut b[..])
            r2.Release()
            text := str.From(b[..]) else { "bad" }
            try Print(mut out, "CONTENT {text}\n", (text: text))
        }
        try out.Flush()
    }
    return 0
}

// Forge dials name and writes one frame of the given kind ("push" or
// "pull") naming v, then waits for the server to hang up.
Forge(sys: &System, name: str, kind: str, v: u64): WriteError!int {
    io := sys.io
    var out := sys.Stdout()
    var c := net.DialWinPipe(io, name) else {
        try Print(mut out, "dial-err\n")
        try out.Flush()
        return 1
    }
    defer c.Close()
    // A push frame: header, one handle word, payload. A pull frame names
    // its claim token first: header, token word, handle word, payload;
    // both words are v.
    var f: [36]u8 = [0; 36]
    push := kind == "push"
    magic: u64 = if push { 0x4D4B_4850 } else { 0x4D4B_4851 }
    PutLE(mut f[..], 0, magic, 4)
    PutLE(mut f[..], 4, 1, 4)
    PutLE(mut f[..], 8, 4, 8)
    PutLE(mut f[..], 16, v, 8)
    end := if push { 28 } else { 36 }
    if !push {
        PutLE(mut f[..], 24, v, 8)
    }
    PutLE(mut f[..], end - 4, 0x6174_6164, 4)
    c.WriteAll(io, f[0..end]) else {
        try Print(mut out, "write-err\n")
        try out.Flush()
        return 2
    }
    var t: [4]u8 = [0; 4]
    _ = c.Read(io, mut t[..]) else { 0 }
    try Print(mut out, "FORGED\n")
    try out.Flush()
    return 0
}

// Deliver sends hs beside "data" with PushHandles when push, else with
// SendHandles.
Deliver(c: &net.WinPipe, io: Io, push: bool, hs: []uint): net.Error!void {
    if push {
        try c.PushHandles(io, "data".AsBytes(), hs)
    } else {
        try c.SendHandles(io, "data".AsBytes(), hs)
    }
}

// SendOne dials name and sends a section holding "hello" with SendHandles,
// or PushHandles when push, then waits for the server to hang up.
SendOne(sys: &System, name: str, push: bool): WriteError!int {
    io := sys.io
    var out := sys.Stdout()
    var c := net.DialWinPipe(io, name) else {
        try Print(mut out, "dial-err\n")
        try out.Flush()
        return 1
    }
    defer c.Close()
    unsafe "the section is this process's own" {
        reg := vm.SharedRegion.New(65536) else {
            try Print(mut out, "region-err\n")
            try out.Flush()
            return 2
        }
        defer reg.Release()
        reg.View().CopyOut(0, "hello".AsBytes())
        hs: [1]uint = [reg.Handle()]
        Deliver(&c, io, push, hs[..]) else e {
            try Print(mut out, "send-err {e}\n", (e: e))
            try out.Flush()
            return 3
        }
        var t: [4]u8 = [0; 4]
        _ = c.Read(io, mut t[..]) else { 0 }
    }
    try Print(mut out, "SENT\n")
    try out.Flush()
    return 0
}

// ServeLate listens on name, prints READY 0, reads its input to the end
// (a client may connect meanwhile) and only then accepts one client,
// reporting what Accept returned.
ServeLate(sys: &System, name: str): WriteError|OutOfMemory!int {
    io := sys.io
    var out := sys.Stdout()
    var srv := net.ListenWinPipe(io, name) else {
        try Print(mut out, "listen-err\n")
        try out.Flush()
        return 1
    }
    defer srv.Close()
    try Print(mut out, "READY 0\n")
    try out.Flush()
    var inp := sys.Stdin()
    var b: [64]u8 = [0; 64]
    _ = inp.ReadAll(mut b[..]) else { 0 }
    var conn := srv.Accept(io) else e {
        try Print(mut out, "ACCEPT-ERR {e}\n", (e: e))
        try out.Flush()
        return 0
    }
    defer conn.Close()
    try Print(mut out, "ACCEPT pid={p}\n", (p: conn.PeerPid()))
    try out.Flush()
    return 0
}

export Main(sys: &System): WriteError|OutOfMemory!int {
    mode := sys.args[1]
    if mode == "serve-late" {
        return try ServeLate(sys, sys.args[2])
    }
    if mode == "serve" {
        return try Serve(sys, sys.args[2], false)
    }
    if mode == "serve-trust" {
        return try Serve(sys, sys.args[2], true)
    }
    if mode == "forge" {
        return try Forge(sys, sys.args[2], sys.args[3], ParseU(sys.args[4]))
    }
    if mode == "send" {
        return try SendOne(sys, sys.args[2], false)
    }
    if mode == "push" {
        return try SendOne(sys, sys.args[2], true)
    }
    return 9
}
`

// winPipeForgedBuild builds the program once per test binary run.
func winPipeForgedBuild(t *testing.T) string {
	t.Helper()
	root := sandboxRepoRoot(t)
	mkBin := filepath.Join(root, "mk.exe")
	if _, err := os.Stat(mkBin); err != nil {
		t.Fatalf("mk.exe not built at the repository root: %v", err)
	}
	tmp := t.TempDir()
	pkgDir := filepath.Join(tmp, "pkg")
	if err := os.MkdirAll(filepath.Join(pkgDir, "src", "main"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pkgDir, "pkg.mk"), []byte(winPipeForgedPkg), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pkgDir, "src", "main", "main.mk"), []byte(winPipeForgedMain), 0o644); err != nil {
		t.Fatal(err)
	}
	cache := os.Getenv("MK_CACHE")
	if cache == "" {
		cache = filepath.Join(tmp, "cache")
	}
	exe := filepath.Join(tmp, "pipeforge.exe")
	build := exec.Command(mkBin, "build", "-o", exe, ".")
	build.Dir = pkgDir
	build.Env = append(os.Environ(),
		"MK_STD="+filepath.Join(root, "std"),
		"MK_KITS="+filepath.Join(root, "kits"),
		"MK_CACHE="+cache,
		"MK_WORK="+filepath.Join(tmp, "work"),
	)
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("mk build failed: %v\n%s", err, out)
	}
	return exe
}

// winPipeForgedRun starts the server, hands its victim handle number to
// the client arguments built by client, runs the client and returns the
// server's output after READY.
func winPipeForgedRun(t *testing.T, exe, serve, pipe string, client func(victim string) []string) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	srv := exec.CommandContext(ctx, exe, serve, pipe)
	stdout, err := srv.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	srv.Stderr = os.Stderr
	if err := childproc.Start(srv); err != nil {
		t.Fatal(err)
	}
	r := bufio.NewReader(stdout)
	first, err := r.ReadString('\n')
	if err != nil || !strings.HasPrefix(first, "READY ") {
		_ = srv.Process.Kill()
		_ = srv.Wait()
		t.Fatalf("server did not start: %q %v", first, err)
	}
	victim := strings.TrimSpace(strings.TrimPrefix(first, "READY "))
	cctx, ccancel := context.WithTimeout(ctx, 30*time.Second)
	defer ccancel()
	cli := exec.CommandContext(cctx, exe, client(victim)...)
	cliOut := make(chan string, 1)
	go func() {
		b, _ := cli.CombinedOutput()
		cliOut <- string(b)
	}()
	var rest strings.Builder
	for {
		line, rerr := r.ReadString('\n')
		rest.WriteString(line)
		if rerr != nil {
			break
		}
	}
	werr := srv.Wait()
	co := <-cliOut
	if werr != nil {
		t.Fatalf("server failed: %v\nserver: %s\nclient: %s", werr, rest.String(), co)
	}
	t.Logf("victim %s; server: %s; client: %s", victim, strings.TrimSpace(rest.String()), strings.TrimSpace(co))
	return rest.String()
}

func TestWinPipeForgedHandlesCrossProcess(t *testing.T) {
	exe := winPipeForgedBuild(t)
	cases := []struct {
		name   string
		serve  string
		client func(pipe, victim string) []string
		want   []string
	}{
		{
			// A pushed frame the receiver did not opt into is refused
			// before any handle word is read as a local handle.
			name:   "forged push",
			serve:  "serve",
			client: func(pipe, victim string) []string { return []string{"forge", pipe, "push", victim} },
			want:   []string{"n=-1 got=0 raw=0 live=1"},
		},
		{
			// A pulled frame's words name handles in the sender's table:
			// whatever they name there, the victim is never returned or
			// closed.
			name:   "forged pull",
			serve:  "serve",
			client: func(pipe, victim string) []string { return []string{"forge", pipe, "pull", victim} },
			want:   []string{"raw=0 live=1"},
		},
		{
			// A genuine transfer between two processes delivers a new
			// local handle to the sender's section.
			name:   "genuine send",
			serve:  "serve",
			client: func(pipe, victim string) []string { return []string{"send", pipe} },
			want:   []string{"n=4 got=1 raw=0 live=1", "CONTENT hello"},
		},
		{
			// TrustPushedHandles means pushed words are taken as written,
			// the victim's included: a receiver trusts only its broker.
			name:   "forged push, trusted",
			serve:  "serve-trust",
			client: func(pipe, victim string) []string { return []string{"forge", pipe, "push", victim} },
			want:   []string{"n=4 got=1 raw=1 live=1"},
		},
		{
			// A broker's PushHandles reaches a receiver that trusts it.
			name:   "genuine push, trusted",
			serve:  "serve-trust",
			client: func(pipe, victim string) []string { return []string{"push", pipe} },
			want:   []string{"n=4 got=1 raw=0 live=1", "CONTENT hello"},
		},
		{
			// Without TrustPushedHandles a genuine push is refused too.
			name:   "genuine push, untrusted",
			serve:  "serve",
			client: func(pipe, victim string) []string { return []string{"push", pipe} },
			want:   []string{"n=-1 got=0 raw=0 live=1"},
		},
		{
			// A genuine SendHandles frame still arrives at a trusting
			// receiver: trust adds push frames, it does not change pulls.
			name:   "genuine send, trusted",
			serve:  "serve-trust",
			client: func(pipe, victim string) []string { return []string{"send", pipe} },
			want:   []string{"n=4 got=1 raw=0 live=1", "CONTENT hello"},
		},
	}
	for i, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			pipe := fmt.Sprintf(`\\.\pipe\mk-pipeforge-%d-%d-%d`, os.Getpid(), time.Now().UnixNano(), i)
			out := winPipeForgedRun(t, exe, c.serve, pipe, func(victim string) []string { return c.client(pipe, victim) })
			for _, w := range c.want {
				if !strings.Contains(out, w) {
					t.Errorf("server output lacks %q:\n%s", w, out)
				}
			}
		})
	}
}
