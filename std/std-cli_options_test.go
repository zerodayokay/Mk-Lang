// Why: cli.Options accepts an imported const, so a single-file fixture
// cannot cover the generator, its input types and the generated parser.
// What: command lines, help, errors, memory and rejected rule tables.
// How: compile a two-module application against the checked-out std.

package std

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const optionRules = `import std.cli

export const Rules: []cli.Option = [
    cli.Option(field: "count", short: b'n', min: some(1), max: some(64), env: some("COUNT"), fallback: some("4"), ..zero),
    cli.Option(field: "mode", choices: some(["ascii", "utf8"]), env: some("MODE"), ..zero),
    cli.Option(field: "command", command: true, choices: some(["list", "show"]), ..zero),
    cli.Option(field: "tag", short: b't', ..zero),
    cli.Option(field: "port", min: some(1), max: some(65535), ..zero),
    cli.Option(field: "fast", group: some("speed"), short: b'f', ..zero),
    cli.Option(field: "slow", group: some("speed"), ..zero),
    cli.Option(field: "help", short: b'h', ..zero),
]
`

const optionProgram = `import std.cli
import std.mem
import src.schema

struct Opts {
    /// Number of records
    export count: int
    export mode: ?str
    export command: str
    export tag: []str
    export port: []int
    export fast: bool
    export slow: bool
    export help: bool
    export words: []str
}

gen cli.Options(Opts, schema.Rules)

const Env: [](name: str, value: str) = [
    (name: "COUNT", value: "bad"),
    (name: "COUNT", value: "17"),
    (name: "MODE", value: "utf8"),
]

const Valid: []str = [
    "-n", "2", "--fast", "list", "--port=65535", "first", "-t", "",
    "--count=64", "-t=second", "-f=false", "--port", "1", "--", "-n", "show",
]
const One: []str = ["list"]
const Help: []str = ["-h"]

test "options parse aliases, repeatable arguments, defaults, commands and end markers" (sys: &System) {
    x := try Opts.ParseEnv(sys.arena, Valid, Env)
    Assert(x.count == 64 && x.mode.Must() == "utf8" && !x.fast && !x.slow)
    Assert(x.tag.Len() == 2 && x.tag[0] == "" && x.tag[1] == "second")
    Assert(x.port.Len() == 2 && x.port[0] == 65535 && x.port[1] == 1)
    Assert(x.command == "list" && x.words.Len() == 3)
    Assert(x.words[0] == "first" && x.words[1] == "-n" && x.words[2] == "show")
    Assert((try Opts.ParseEnv(sys.arena, One, Env)).count == 17)
    Assert((try Opts.ParseEnv(sys.arena, Valid, Env[..1])).count == 64)
    Assert((try Opts.Parse(sys.arena, One)).count == 4)
    Assert((try Opts.Parse(sys.arena, Help)).help)
}

Problem(a: &Arena, argv: []str, want: cli.Reason, f: int, at: int, v: int) {
    _ = Opts.Parse(a, argv) else e {
        match e {
            cli.UsageError(reason, field, option, arg) {
                Assert(reason == want && field == f && option == at && arg == v)
                return
            }
            OutOfMemory { Panic("unexpected refusal") }
        }
    }
    Panic("unexpected success")
}

test "options report the field, option and offending argument" (sys: &System) {
    a := sys.arena
    Problem(a, &["list", "--port", "65536"], cli.Reason.InvalidValue, 4, 1, 2)
    Problem(a, &["list", "--port=-1"], cli.Reason.InvalidValue, 4, 1, 1)
    Problem(a, &["list", "--mode=other"], cli.Reason.InvalidValue, 1, 1, 1)
    Problem(a, &["list", "--fast=1"], cli.Reason.InvalidValue, 5, 1, 1)
    Problem(a, &["-h", "-n", "0"], cli.Reason.InvalidValue, 0, 1, 2)
    Problem(a, &["show", "-f", "--slow"], cli.Reason.Conflict, 6, 2, 2)
    Problem(a, &["show", "--tag"], cli.Reason.MissingValue, 3, 1, 1)
    Problem(a, &["-n", "2"], cli.Reason.MissingOption, 2, -1, -1)
    Problem(a, &["-n", "2", "bogus"], cli.Reason.InvalidValue, 2, 2, 2)
    Problem(a, &["--more"], cli.Reason.UnknownOption, -1, 0, 0)
    Problem(a, &["show", "-X"], cli.Reason.UnknownOption, -1, 1, 1)
    _ = Opts.ParseEnv(a, One, Env[..1]) else e {
        match e {
            cli.UsageError(reason, field, option, arg) {
                Assert(reason == cli.Reason.InvalidEnvironment && field == 0 && option == -1 && arg == 0)
                return
            }
            OutOfMemory { Panic("unexpected refusal") }
        }
    }
    Panic("accepted malformed environment value")
}

test "options print the validated spellings and descriptions" (sys: &System) {
    var text := Text.New(sys.arena)
    var out := text.Writer()
    try Opts.Usage(mut out)
    try out.Flush()
    Assert(text.Str().StartsWith("  -n, --count <int> (min 1) (max 64) (default 4) (env COUNT)\n    Number of records\n"))
    Assert(!text.Str().Find("<command> (required) [list | show]").IsNone())
    Assert(!text.Str().Find("--port <int> (repeatable)").IsNone())
    var names := Text.New(sys.arena)
    var w := names.Writer()
    try Opts.Completions(mut w)
    try w.Flush()
    Assert(names.Str() == "-n\n--count\n--mode\nlist\nshow\n-t\n--tag\n--port\n-f\n--fast\n--slow\n-h\n--help\n")
}

test "options borrow contiguous words without copying a long argument" (sys: &System) {
    var text := Text.New(sys.arena)
    for _ in 0..4096 {
        try text.Push("abcd")
    }
    argv := ["list", "--count=4", "one", text.Str()]
    counter := mem.Counting.New(sys.heap.Alloc())
    var arena := try Arena.NewIn(counter.Alloc())
    defer arena.Free()
    initial := counter.Bytes()
    got := try Opts.Parse(&arena, argv[..])
    Assert(got.words.Len() == 2 && got.words[1] == text.Str())
    Assert(counter.Peak() == initial)
}

test "options return refused growth and permit a clean retry" (sys: &System) {
    var args := List[str].New(sys.arena)
    try args.Push("list")
    for _ in 0..512 {
        try args.Push("--tag=elm")
        try args.Push("--port=17")
        try args.Push("abc")
    }
    for persistent in [false, true] {
        var at := 1
        for {
            counter := mem.Counting.New(sys.heap.Alloc())
            f := if persistent { mem.Failing.NewFrom(
                counter.Alloc(),
                at,
            ) } else { mem.Failing.New(counter.Alloc(), at) }
            var arena := try Arena.NewIn(f.Alloc())
            match Opts.Parse(&arena, args[..]) {
                ok(x) {
                    Assert(f.Failed() == 0 && x.tag.Len() == 512 && x.port.Len() == 512 && x.words.Len() == 512)
                    Assert(x.port[511] == 17 && x.tag[511] == "elm" && x.words[511] == "abc")
                }
                err(OutOfMemory) { Assert(f.Failed() > 0) }
                err(_) { Panic("valid command rejected") }
            }
            arena.Free()
            Assert(counter.Live() == 0 && counter.Bytes() == 0)
            if f.Failed() == 0 {
                Assert(at > 3)
                break
            }
            at += 1
        }
    }
}

export Main(sys: &System) {}
`

func optionRoot(t *testing.T) (*cliRoot, string) {
	t.Helper()
	r := newCliRoot(t, optionProgram)
	dir := filepath.Join(r.pkg, "src", "schema")
	if err := os.MkdirAll(dir, 0755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "flags.mk")
	if err := os.WriteFile(path, []byte(optionRules), 0644); err != nil {
		t.Fatal(err)
	}
	return r, path
}

func TestSTDCLI_Options(t *testing.T) {
	r, _ := optionRoot(t)
	for _, mode := range []struct {
		name  string
		flags []string
	}{
		{"dev", nil}, {"native", []string{"--backend", "native"}}, {"release", []string{"--release"}},
	} {
		t.Run(mode.name, func(t *testing.T) {
			args := append([]string{"test", "--strict", "-j", "2", "--run", "options"}, mode.flags...)
			out, status := r.mk(t, append(args, ".")...)
			if status != 0 || !strings.Contains(out, "5 passed, 0 failed") {
				t.Fatalf("exit %d\n%s", status, out)
			}
		})
	}
}

func TestSTDCLI_OptionRules(t *testing.T) {
	r, path := optionRoot(t)
	for _, tc := range []struct{ before, after, want string }{
		{`field: "count"`, `field: "extra"`, "has no field extra"},
		{`field: "tag"`, `field: "port"`, "repeats a field"},
		{"short: b'f'", "short: b'n'", "repeats a field"},
		{"short: b'f'", "short: b'0'", "ASCII letter"},
		{"min: some(1), max: some(64)", "min: some(65), max: some(64)", "minimum exceeds"},
		{`some("4")`, `some("0")`, "outside the permitted range"},
		{`field: "mode"`, `field: "mode", min: some(1)`, "integer options"},
		{`field: "tag"`, `field: "tag", env: some("TAGS")`, "repeated option"},
		{`"ascii", "utf8"`, `"ascii", "ascii"`, "repeated choice"},
		{`"show"`, `"bad command"`, "invalid command name"},
		{`field: "command"`, `field: "command", short: b's'`, "a command needs"},
		{`field: "mode"`, `field: "mode", fallback: some("binary")`, "one of the choices"},
	} {
		src := strings.Replace(optionRules, tc.before, tc.after, 1)
		if src == optionRules {
			t.Fatal(tc.before)
		}
		if err := os.WriteFile(path, []byte(src), 0644); err != nil {
			t.Fatal(err)
		}
		out, status := r.mk(t, "check", "--target=x86_64-windows", ".")
		if status == 0 || !strings.Contains(out, "E0903") || !strings.Contains(out, tc.want) || strings.Contains(out, "E0905") {
			t.Errorf("%q: exit %d, want E0903 with %q\n%s", tc.after, status, tc.want, out)
		}
	}
	// Check the same application with its original imported constant again.
	if err := os.WriteFile(path, []byte(optionRules), 0644); err != nil {
		t.Fatal(err)
	}
	if out, status := r.mk(t, "check", "--target=x86_64-windows", "."); status != 0 {
		t.Fatal(out)
	}
}
