// Why: one binary, mk, serves every command (build, run, check, test, fmt,
// corpus and the rest); the commands must share flags, path handling and exit
// statuses so they behave alike.
//
// What: main and run (dispatch), the command registry (commands, register),
// parseArgs, compileFlags and its config, eachMember for `./...`, and the
// built-in commands check, test, corpus and version.
//
// How: each command parses its flags, builds a driver.Config, runs a driver
// session, prints, and returns 0 (success), 1 (diagnostics or failures), 2
// (usage or I/O) or 3 (internal error). Commands in other files register
// themselves from their init functions.

// Command mk is the Mk compiler. It holds no compiler logic: every command
// builds a driver.Config, runs a driver session, prints, and returns a
// status.
package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"mk/internal/childproc"
	"mk/internal/driver"
)

func main() {
	// What mk starts ends with mk, also when mk is killed. Where the system
	// refuses, mk works without it.
	_ = childproc.Own()
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

// command is one subcommand.
type command struct {
	name, usage string
	run         func(args []string, stdout, stderr io.Writer) int
}

// commands is the command registry. The built-in commands are listed here in
// usage order; a newer command lives in its own file cmd/mk/<name>.go and
// calls register from that file's init, so commands can be added without
// sharing a file. Go runs the init functions of a package's files in
// file-name order, so nothing here may assign commands after another file has
// registered: builtins are appended.
var commands []command

// extra holds the commands registered by other files, kept apart so that usage
// lists the built-ins first in their order and the rest by name.
var extra []command

// register adds a command from its own file's init. A duplicate name panics at
// start-up, which every test of this package would catch.
func register(c command) {
	for _, have := range append(append([]command(nil), commands...), extra...) {
		if have.name == c.name {
			panic("mk: command registered twice: " + c.name)
		}
	}
	extra = append(extra, c)
	sort.Slice(extra, func(i, j int) bool { return extra[i].name < extra[j].name })
}

// allCommands is the built-ins followed by the registered commands.
func allCommands() []command {
	return append(append([]command(nil), commands...), extra...)
}

func init() {
	commands = []command{
		{"build", "build   [flags] [path]         build the package's bins (or the file) into executables", runBuild},
		{"run", "run     [flags] [path] [-- args...]   build, then run the program", runRun},
		{"check", "check   [flags] [path]         check the package through stage 7; runs clang only for C imports", runCheck},
		{"test", "test    [flags] [path]         build the tests and run each in a child process", runTest},
		{"corpus", "corpus  [flags]                judge every mk block of doc/**/*.md", runCorpus},
		{"cache", "cache   size | clean [path] | prune --packages <dir>...    report, empty or prune the cache", runCache},
		{"profile", "profile merge -o out.mkprof in.mkprof...", runProfile},
		{"version", "version                        mk's build ID, Go version and the toolchain it would use", runVersion},
	}
}

// memberRoots expands a workspace path or --member selection in manifest
// order. With neither, leave the original package or file path alone.
func memberRoots(cfg driver.Config, names []string) ([]string, error) {
	path := strings.ReplaceAll(cfg.Root, `\`, "/")
	expand := strings.HasSuffix(path, "/...")
	if cfg.StdTests != "" {
		if len(names) > 0 {
			return nil, errors.New("--std cannot be combined with --member")
		}
		return []string{cfg.Root}, nil
	}
	if !expand && len(names) == 0 {
		return []string{cfg.Root}, nil
	}
	if expand {
		cfg.Root = filepath.Clean(strings.TrimSuffix(path, "..."))
	}
	if len(names) > 0 {
		return driver.SelectWorkspaceMembers(cfg, names)
	}
	// Bare ./... discovers the same members as a host invocation. Each
	// command then checks the requested target and reports its own diagnostics.
	members, err := driver.WorkspaceMembers(driver.Config{Root: cfg.Root})
	if err != nil || len(members) > 0 {
		return members, err
	}
	return []string{cfg.Root}, nil
}

type memberCommand func(driver.Config, driver.WorkspacePlacement, io.Writer, io.Writer) int

func eachMember(cfg driver.Config, roots []string, serial bool, stdout, stderr io.Writer, run memberCommand) int {
	if len(roots) == 1 {
		cfg.Root = roots[0]
		return run(cfg, driver.WorkspacePlacement{}, stdout, stderr)
	}
	results := make([]memberOutput, len(roots))
	status := 0
	driver.RunWorkspaceMembers(cfg, roots, serial, func(i int, cfg driver.Config, placement driver.WorkspacePlacement) {
		r := &results[i]
		if cfg.Timings != nil {
			cfg.Timings = &r.stderr
		}
		r.status = run(cfg, placement, &r.stdout, &r.stderr)
	}, func(i int, fault string) {
		r := &results[i]
		if fault != "" {
			fmt.Fprintln(&r.stderr, "mk:", fault)
			r.status = 3
		}
		status = max(status, r.status)
		_, outErr := r.stdout.WriteTo(stdout)
		_, errErr := r.stderr.WriteTo(stderr)
		if err := errors.Join(outErr, errErr); err != nil {
			fmt.Fprintf(stderr, "mk: writing workspace member output: %v\n", err)
			status = max(status, 2)
		}
		*r = memberOutput{}
	})
	return status
}

type memberOutput struct {
	stdout, stderr bytes.Buffer
	status         int
}

// run dispatches one command line and returns the exit status. The driver
// turns every ICE into an E0000 itself; the recover here is the last net, so
// that even a panic outside every Guard prints one line and exits 3, never a
// Go stack.
func run(args []string, stdout, stderr io.Writer) (status int) {
	defer func() {
		if r := recover(); r != nil {
			fmt.Fprintln(stderr, "mk: internal compiler error:", r)
			status = 3
		}
	}()
	if len(args) == 0 {
		usage(stderr)
		return 2
	}
	if args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		usage(stdout)
		return 0
	}
	for _, c := range allCommands() {
		if c.name == args[0] {
			return c.run(args[1:], stdout, stderr)
		}
	}
	fmt.Fprintf(stderr, "mk: unknown command %q\n", args[0])
	usage(stderr)
	return 2
}

func usage(w io.Writer) {
	fmt.Fprintln(w, "usage: mk <command> [flags] [path]")
	fmt.Fprintln(w)
	for _, c := range allCommands() {
		fmt.Fprintln(w, "  mk "+c.usage)
	}
}

// errUsage is a command-line error already explained to the user.
var errUsage = errors.New("usage")

// parseArgs parses flags and at most one positional path in any order:
// fs.Parse stops at the first non-flag argument, so the loop takes
// that argument as the path and parses the rest again. "--" ends the flags;
// what follows it is returned as rest when allowRest, and is a usage error
// otherwise.
func parseArgs(fs *flag.FlagSet, args []string, allowRest bool) (path string, rest []string, err error) {
	for i, a := range args {
		if a == "--" {
			if !allowRest {
				return "", nil, fmt.Errorf("unexpected arguments after --")
			}
			rest = append([]string{}, args[i+1:]...)
			args = args[:i]
			break
		}
	}
	for {
		if err := fs.Parse(args); err != nil {
			return "", nil, err
		}
		left := fs.Args()
		if len(left) == 0 {
			return path, rest, nil
		}
		if path != "" {
			return "", nil, fmt.Errorf("more than one path: %s and %s", path, left[0])
		}
		path, args = left[0], left[1:]
	}
}

// compileFlags are the flags every compiling command shares.
type compileFlags struct {
	json        bool
	maxDiags    int
	target      string
	llvm        string
	jobs        int
	timings     bool
	noCache     bool
	offline     bool
	locked      bool
	collections map[string]string
	members     []string
}

func newFlagSet(name string, stderr io.Writer, cf *compileFlags) *flag.FlagSet {
	fs := flag.NewFlagSet("mk "+name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	if cf != nil {
		fs.BoolVar(&cf.json, "json", false, "diagnostics as JSON (see doc/tools.md)")
		fs.IntVar(&cf.maxDiags, "max-diagnostics", -1, "cap on diagnostics; 0 means no cap (default: none for JSON, 50 for text)")
		fs.StringVar(&cf.target, "target", "", "target name (default: the host's)")
		fs.StringVar(&cf.llvm, "llvm", "", "directory holding the LLVM tools")
		fs.IntVar(&cf.jobs, "j", 0, "worker bound (default: the number of CPUs)")
		fs.BoolVar(&cf.timings, "timings", false, "per-stage timings on stderr")
		fs.BoolVar(&cf.noCache, "no-cache", false, "run every stage and write nothing to the cache")
		fs.BoolVar(&cf.offline, "offline", false, "never fetch: url dependencies come from the cache or vendor/ (or MK_OFFLINE=1)")
		fs.BoolVar(&cf.locked, "locked", false, "refuse a dependency version pkg.sum has no line for (E0202 sum-missing), and never write pkg.sum")
		fs.Func("collection", "map a named collection to a directory, `name=dir`; repeatable", func(v string) error {
			col, dir, ok := strings.Cut(v, "=")
			if !ok || col == "" || dir == "" {
				return fmt.Errorf("collection %q must be name=dir", v)
			}
			if cf.collections == nil {
				cf.collections = map[string]string{}
			}
			cf.collections[col] = dir
			return nil
		})
		if name == "check" || name == "build" || name == "test" {
			fs.Func("member", "select a workspace member by `name`; repeatable", func(v string) error {
				if v == "" {
					return errors.New("empty member name")
				}
				cf.members = append(cf.members, v)
				return nil
			})
		}
	}
	return fs
}

// config turns the shared flags into a driver.Config.
func (cf *compileFlags) config(path string, stderr io.Writer) (driver.Config, bool) {
	// GenView: the commands that check a package write its gen/ views (E0904).
	// CacheDir: the per-user cache (cache.go userCacheDir).
	cfg := driver.Config{Root: path, Jobs: cf.jobs, NoCache: cf.noCache, Offline: cf.offline, Locked: cf.locked, LLVMDir: cf.llvm, GenView: true, CacheDir: userCacheDir(), Collections: cf.collections}
	if cf.target != "" {
		t, names, ok := driver.TargetNamed(cf.target)
		if !ok {
			fmt.Fprintf(stderr, "mk: unknown target %q (one of %s)\n", cf.target, strings.Join(names, ", "))
			return cfg, false
		}
		cfg.Target = t
	}
	switch {
	case cf.maxDiags >= 0:
		cfg.MaxDiags = cf.maxDiags
	case cf.json:
		cfg.MaxDiags = 0 // no cap for JSON
	default:
		cfg.MaxDiags = driver.DefaultTextCap
	}
	if cf.timings {
		cfg.Timings = stderr
	}
	if !framePointersEnv(&cfg, stderr) {
		return cfg, false
	}
	return cfg, true
}

// runCheck is `mk check`: JSON to stdout, text to stderr.
func runCheck(args []string, stdout, stderr io.Writer) int {
	var cf compileFlags
	fs := newFlagSet("check", stderr, &cf)
	instances := fs.Bool("instances", false, "force full instance validation and content hashing, including warm modules")
	allTargets := fs.Bool("all-targets", false, "also translate C imports and check pkg.Select modules across every declared target (E0213)")
	path, _, err := parseArgs(fs, args, false)
	if err != nil {
		return usageErr(stderr, fs, err)
	}
	cfg, ok := cf.config(path, stderr)
	if !ok {
		return 2
	}
	cfg.AllTargets = *allTargets
	cfg.CheckInstances = *instances
	cfg.LazyStd = true
	roots, err := memberRoots(cfg, cf.members)
	if err != nil {
		fmt.Fprintf(stderr, "mk check: %v\n", err)
		return 2
	}
	return eachMember(cfg, roots, false, stdout, stderr, func(cfg driver.Config, _ driver.WorkspacePlacement, stdout, stderr io.Writer) int {
		return checkMember(cfg, cf.json, stdout, stderr)
	})
}

func checkMember(cfg driver.Config, asJSON bool, stdout, stderr io.Writer) int {
	s, err := driver.NewSession(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "mk check: %v\n", err)
		return 2
	}
	// Every compiles fix is recompiled before it is offered.
	res, err := s.CheckVerified()
	if err != nil {
		fmt.Fprintf(stderr, "mk check: %v\n", err)
		return 2
	}
	out := stderr
	if asJSON {
		out = stdout
	}
	if err := res.WriteReport(out, asJSON); err != nil {
		fmt.Fprintf(stderr, "mk check: %v\n", err)
		return 2
	}
	_ = res.WriteTimings(cfg.Timings)
	return driver.ExitStatus(res.Report)
}

// testFlags are `mk test`'s own flags.
type testFlags struct {
	compileFlags
	run            string
	timeout        string
	release        bool
	lto            string
	std            string
	sim            string // --sim SEED; "" when absent
	explore, depth int
	replay         string
	prop           bool

	// --fuzz <test name> and --fuzztime.
	fuzz, fuzzTime string
	// --cover and --cover-out <file>.
	cover    bool
	coverOut string
	// --show-output: a passing test's output under its PASS line too.
	showOutput bool
	strict     bool
	// --test-jobs: concurrent test child bound (0 defaults to -j).
	testJobs int
	// --backend (llvm or native).
	backend string
	// GPU shader compilation options.
	emitGPU     string
	dxcPath     string
	requireDXIL bool
}

func newTestFlagSet(stderr io.Writer, tf *testFlags) *flag.FlagSet {
	fs := newFlagSet("test", stderr, &tf.compileFlags)
	fs.BoolVar(&tf.strict, "strict", false, "fail if no tests were selected")
	fs.StringVar(&tf.run, "run", "", "run only the tests whose names contain this substring")
	fs.StringVar(&tf.timeout, "timeout", "60s", "per test child process; 0 disables")
	fs.BoolVar(&tf.release, "release", false, "release profile")
	fs.StringVar(&tf.lto, "lto", "", "on or off: ThinLTO in optimized builds (default: on)")
	fs.StringVar(&tf.std, "std", "", "test std's own test blocks of this module and the modules under it (std for all); takes no path")
	fs.StringVar(&tf.sim, "sim", "", "give every test this seed as MK_SIM_SEED, for a std.sim world it builds, and seed --prop (an unsigned decimal)")
	fs.BoolVar(&tf.prop, "prop", false, "run the property tester over the contracts")
	fs.IntVar(&tf.explore, "explore-schedules", 0, "try up to this many std.sim schedules per test")
	fs.IntVar(&tf.depth, "explore-depth", 8, "branch at the first 1..64 contested std.sim decisions")
	fs.StringVar(&tf.replay, "replay-schedule", "", "replay comma-separated std.sim choices, zero follows the seed")
	fs.StringVar(&tf.fuzz, "fuzz", "", "run the fuzz target of the test of exactly this name under the mutation loop")
	fs.StringVar(&tf.fuzzTime, "fuzztime", "10s", "with --fuzz: how long the loop runs")
	fs.BoolVar(&tf.cover, "cover", false, "count the package's blocks and print line coverage per file")
	fs.StringVar(&tf.coverOut, "cover-out", "", "with --cover: also write the coverage as lcov to this file")
	fs.BoolVar(&tf.showOutput, "show-output", false, "print each passing test's output under its PASS line too")
	fs.IntVar(&tf.testJobs, "test-jobs", 0, "concurrent test child bound (default: -j)")
	fs.StringVar(&tf.backend, "backend", "", "dev backend: llvm (default) or native (direct x86-64 object emitter)")
	fs.StringVar(&tf.emitGPU, "emit-gpu", "", "write compiled GPU shader artifacts (.gpuir/.spv/.spvasm/.hlsl/.dxil) into this directory")
	fs.StringVar(&tf.dxcPath, "dxc", "", "path to dxc executable for Direct3D 12 DXIL shader compilation")
	fs.BoolVar(&tf.requireDXIL, "require-dxil", false, "fail the build if shaders exist and DXC is unavailable")
	return fs
}

// runTest is `mk test`: compile diagnostics go to stderr, as text or
// with --json as the diagnostic document; the test report goes to
// stdout, as text or with --json as one JSON object. Exit 0 when every
// test passed, 1 when one failed, else the compile status.
func runTest(args []string, stdout, stderr io.Writer) int {
	var tf testFlags
	fs := newTestFlagSet(stderr, &tf)
	path, _, err := parseArgs(fs, args, false)
	if err != nil {
		return usageErr(stderr, fs, err)
	}
	cfg, ok := tf.config(path, stderr)
	if !ok {
		return 2
	}
	timeout, err := time.ParseDuration(tf.timeout)
	if err != nil || timeout < 0 {
		fmt.Fprintf(stderr, "mk test: bad --timeout %q\n", tf.timeout)
		return 2
	}
	cfg.TestTimeout = timeout
	cfg.StdTests = tf.std
	cfg.Profile = driver.ProfileTest
	if tf.release {
		cfg.Profile = driver.ProfileRelease
	}
	if !ltoFlag(&cfg, tf.lto, stderr) || !backendFlag(&cfg, tf.backend, stderr) {
		return 2
	}
	cfg.EmitGPUDir = tf.emitGPU
	cfg.DXCPath = tf.dxcPath
	cfg.RequireDXIL = tf.requireDXIL
	if tf.testJobs < 0 {
		fmt.Fprintf(stderr, "mk test: bad --test-jobs %d: must be >= 0\n", tf.testJobs)
		return 2
	}
	opt := driver.TestOptions{Run: tf.run, TestJobs: tf.testJobs, ReleaseWorld: true, Prop: tf.prop, Fuzz: tf.fuzz, Cover: tf.cover || tf.coverOut != ""}
	if tf.explore == 0 && tf.replay == "" {
		fs.Visit(func(f *flag.Flag) {
			if f.Name == "explore-depth" {
				tf.explore = 10000
			}
		})
	}
	if err := opt.Schedules(tf.explore, tf.depth, tf.replay); err != nil {
		fmt.Fprintln(stderr, "mk test:", err)
		return 2
	}
	if opt.FuzzTime, err = time.ParseDuration(tf.fuzzTime); err != nil || opt.FuzzTime <= 0 {
		fmt.Fprintf(stderr, "mk test: bad --fuzztime %q\n", tf.fuzzTime)
		return 2
	}
	if tf.sim != "" {
		seed, err := strconv.ParseUint(tf.sim, 10, 64)
		if err != nil {
			fmt.Fprintf(stderr, "mk test: bad --sim %q: want an unsigned decimal seed\n", tf.sim)
			return 2
		}
		opt.Sim, opt.SimSet = seed, true
	}
	roots, err := memberRoots(cfg, tf.members)
	if err != nil {
		fmt.Fprintf(stderr, "mk test: %v\n", err)
		return 2
	}
	// Coverage names one shared file. WSL also needs one client at a time.
	// --test-jobs=1 serializes member execution too so tests do not contend across members.
	serial := tf.coverOut != "" || tf.emitGPU != "" || tf.testJobs == 1 || runtime.GOOS == "windows" && cfg.Target.Name == "x86_64-linux"
	return eachMember(cfg, roots, serial, stdout, stderr, func(cfg driver.Config, placement driver.WorkspacePlacement, stdout, stderr io.Writer) int {
		return testMember(cfg, tf, opt, placement, stdout, stderr)
	})
}

func testMember(cfg driver.Config, tf testFlags, opt driver.TestOptions, placement driver.WorkspacePlacement, stdout, stderr io.Writer) int {
	s, err := driver.NewSession(cfg)
	if err != nil {
		fmt.Fprintf(stderr, "mk test: %v\n", err)
		return 2
	}
	res, rep, err := placement.Test(s, opt)
	if err != nil {
		fmt.Fprintf(stderr, "mk test: %v\n", err)
		return 2
	}
	if len(res.Report.Diags) > 0 || rep == nil {
		if err := res.WriteReport(stderr, tf.json); err != nil {
			fmt.Fprintf(stderr, "mk test: %v\n", err)
			return 2
		}
		_ = res.WriteTimings(cfg.Timings)
		return driver.ExitStatus(res.Report)
	}
	_ = res.WriteTimings(cfg.Timings)
	if tf.strict && len(rep.Tests) == 0 {
		fmt.Fprintf(stderr, "mk test: no tests selected (filter %q)\n", tf.run)
		return 1
	}
	if tf.fuzz != "" && len(rep.Tests) == 0 {
		fmt.Fprintf(stderr, "mk test: no test named %q\n", tf.fuzz)
		return 1
	}
	if tf.json {
		err = rep.WriteJSON(stdout)
	} else {
		rep.ShowOutput = tf.showOutput
		err = rep.WriteText(stdout, tf.timings)
	}
	if err != nil {
		fmt.Fprintf(stderr, "mk test: %v\n", err)
		return 2
	}
	if opt.Cover && len(rep.Tests) == 0 {
		fmt.Fprintln(stderr, "mk test: no test matched; no coverage written")
	}
	if rep.Cover != nil && !tf.json {
		_ = rep.Cover.WriteText(stdout)
	}
	if tf.coverOut != "" && rep.Cover != nil {
		f, err := os.Create(tf.coverOut)
		if err == nil {
			err = rep.Cover.WriteLcov(f, coverRoot(cfg.Root))
			if cerr := f.Close(); err == nil {
				err = cerr
			}
		}
		if err != nil {
			fmt.Fprintf(stderr, "mk test: --cover-out: %v\n", err)
			return 2
		}
	}
	return rep.ExitStatus()
}

// corpusFlags are corpus.Options, plus -v. -v is accepted (scripts ask for
// one line per unit); corpus.WriteText already prints one line per unit, so
// -v changes no byte of the report (corpus.Options has no Verbose field).
type corpusFlags struct {
	root      string
	all       bool
	only      string
	noPending bool
	build     bool
	json      bool
	verbose   bool
	jobs      int
	// --llvm belongs to every command and --max-diagnostics, --timings to
	// every compiling one; they reach the corpus session's driver.Config.
	llvm     string
	maxDiags int
	timings  bool
	// target is --target: the target every unit is judged for, the
	// host's by default. A unit marked for one host only is skipped on
	// any other.
	target string
}

func newCorpusFlagSet(stderr io.Writer, c *corpusFlags) *flag.FlagSet {
	fs := flag.NewFlagSet("mk corpus", flag.ContinueOnError)
	fs.SetOutput(stderr)
	fs.StringVar(&c.root, "root", "", "repository root (default: found from the working directory)")
	fs.BoolVar(&c.all, "all", false, "also judge the tests/conformance units")
	fs.StringVar(&c.only, "only", "", "a path.Match pattern over document:line")
	fs.BoolVar(&c.noPending, "no-pending", false, "an unlisted pending unit counts as failed")
	fs.BoolVar(&c.build, "build", false, "also build ok units, and link and run those with a Main")
	fs.BoolVar(&c.json, "json", false, "JSON Lines report on stdout")
	fs.BoolVar(&c.verbose, "v", false, "one report line per unit (the text report always prints them)")
	fs.IntVar(&c.jobs, "j", 0, "worker bound (default: the number of CPUs)")
	fs.StringVar(&c.llvm, "llvm", "", "directory holding the LLVM tools")
	fs.IntVar(&c.maxDiags, "max-diagnostics", -1, "cap on diagnostics; 0 means no cap (units are judged uncapped)")
	fs.BoolVar(&c.timings, "timings", false, "per-stage timings on stderr")
	fs.StringVar(&c.target, "target", "", "judge every unit for this target (default: the host's)")
	return fs
}

// driverConfig is the corpus session's driver.Config from the shared flags.
// -j bounds the session's workers too (-j is the worker bound), not
// only the corpus's unit workers. Frame pointers are mk build's
// (framePointersDefault for the host, the corpus's target, or
// MK_FRAME_POINTERS), so the corpus builds and runs what a user's build
// gives; a bad MK_FRAME_POINTERS is reported and the default kept.
func (c *corpusFlags) driverConfig(stderr io.Writer) driver.Config {
	cfg := driver.Config{LLVMDir: c.llvm, Jobs: c.jobs}
	if t, _, ok := driver.TargetNamed(c.target); ok && c.target != "" {
		cfg.Target = t
	}
	if !framePointersEnv(&cfg, stderr) {
		cfg.FramePointers = framePointersDefault(cfg.Target.Name)
	}
	if c.maxDiags > 0 {
		cfg.MaxDiags = c.maxDiags
	}
	if c.timings {
		cfg.Timings = stderr
	}
	return cfg
}

func usageErr(stderr io.Writer, fs *flag.FlagSet, err error) int {
	if errors.Is(err, flag.ErrHelp) {
		return 2
	}
	fmt.Fprintf(stderr, "%s: %v\n", fs.Name(), err)
	return 2
}

func runVersion(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("mk version", flag.ContinueOnError)
	fs.SetOutput(stderr)
	llvm := fs.String("llvm", "", "directory holding the LLVM tools")
	if path, _, err := parseArgs(fs, args, false); err != nil || path != "" {
		if err == nil {
			err = errUsage
		}
		return usageErr(stderr, fs, err)
	}
	fmt.Fprint(stdout, driver.VersionText(*llvm))
	return 0
}

// coverRoot is the package root directory for --cover-out's paths: the
// root, made absolute, or its directory when it is a file.
func coverRoot(root string) string {
	if root == "" {
		root = "."
	}
	abs, err := filepath.Abs(root)
	if err != nil {
		return root
	}
	if st, err := os.Stat(abs); err == nil && !st.IsDir() {
		return filepath.Dir(abs)
	}
	return abs
}
