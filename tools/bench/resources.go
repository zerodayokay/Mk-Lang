// Why: application rows require Mk's std alone. Timing a Kit in that
// table would break the comparison contract.
// What: bench resources compares the release programs from two checked
// stdprofile runs. This Mk-only series stays outside the published tables.
// How: match digests, targets and inputs. Under the machine lock, check
// every output in alternating order and bootstrap paired elapsed ratios.

package main

import (
	"bytes"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"

	"mk/tools/machinelock"
)

type libraryBuild struct {
	Revision    string   `json:"revision"`
	Compiler    string   `json:"compiler"`
	CompilerSHA string   `json:"compiler_sha256"`
	HarnessSHA  string   `json:"workload_sha256"`
	BinarySHA   string   `json:"binary_sha256"`
	OutputSHA   string   `json:"output_sha256"`
	Flags       []string `json:"release_flags"`
	Carriers    int      `json:"carriers"`
	Inspection  struct {
		Target string `json:"target"`
		CPU    string `json:"cpu"`
	} `json:"inspection"`
}

type libraryInput struct {
	Build libraryBuild
	Exe   string
	Lines map[string]string
}

func resourceInput(dir string) (libraryInput, error) {
	var in libraryInput
	dir, err := filepath.Abs(dir)
	if err != nil {
		return in, err
	}
	report, err := os.ReadFile(filepath.Join(dir, "report.json"))
	if err != nil {
		return in, err
	}
	var r struct {
		Version int          `json:"version"`
		Build   libraryBuild `json:"build"`
	}
	if err := jsonv2.Unmarshal(report, &r); err != nil {
		return in, err
	}
	in.Build = r.Build
	b := in.Build
	if r.Version != 1 || b.Revision == "" || b.Compiler == "" || len(b.CompilerSHA) != 64 || len(b.HarnessSHA) != 64 ||
		b.Inspection.Target == "" || b.Inspection.CPU == "" || b.Carriers != 1 ||
		!slices.Equal(b.Flags, []string{"--release", "--pgo", "off", "-j", "2"}) {
		return in, fmt.Errorf("%s: expected a single-carrier stdprofile release report", dir)
	}
	in.Exe = filepath.Join(dir, "release")
	if runtime.GOOS == "windows" {
		in.Exe += ".exe"
	}
	text := filepath.Join(dir, "release.txt")
	if b.BinarySHA == "" || fileSHA(in.Exe) != b.BinarySHA || b.OutputSHA == "" || fileSHA(text) != b.OutputSHA {
		return in, fmt.Errorf("%s: missing or changed release program or output", dir)
	}
	raw, err := os.ReadFile(text)
	if err != nil {
		return in, err
	}
	in.Lines = map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		line = strings.TrimSpace(line)
		words := strings.Fields(line)
		if len(words) < 4 || in.Lines[words[0]] != "" {
			return in, fmt.Errorf("%s: incomplete or repeated workload", text)
		}
		for k, prefix := range []string{"items=", "checksum="} {
			v, ok := strings.CutPrefix(words[k+1], prefix)
			n, err := strconv.ParseUint(v, 10, 64)
			if !ok || err != nil || k == 0 && n == 0 {
				return in, fmt.Errorf("%s: invalid %s in %q", text, prefix, line)
			}
		}
		in.Lines[words[0]] = line
	}
	return in, nil
}

type libraryCase struct {
	Names    [2]string    `json:"workloads"`
	Identity string       `json:"input_and_checksum"`
	Seconds  [2][]float64 `json:"seconds"`
	Stats    [2]summary   `json:"summary"`
	Ratios   []float64    `json:"head_over_base"`
	Median   float64      `json:"median_ratio"`
	CI       interval     `json:"paired_interval"`
}

func libraryPair(name string, inputs [2]libraryInput) (libraryCase, error) {
	var c libraryCase
	a, b, both := strings.Cut(name, "=")
	if !both {
		b = a
	}
	// Only alternate implementations of the same specified task may
	// be compared, even if unrelated workloads happen to sum alike.
	if a != b && name != "collation=keys" && name != "append=reserved" {
		return c, fmt.Errorf("unrelated workloads %q", name)
	}
	if inputs[0].Build.HarnessSHA != inputs[1].Build.HarnessSHA || inputs[0].Build.Inspection != inputs[1].Build.Inspection {
		return c, fmt.Errorf("different workload, target or CPU")
	}
	c.Names = [2]string{a, b}
	for i, key := range c.Names {
		line, ok := inputs[i].Lines[key]
		if !ok {
			return c, fmt.Errorf("missing workload %q", key)
		}
		id := strings.Join(strings.Fields(line)[1:3], " ")
		if i == 1 && id != c.Identity {
			return c, fmt.Errorf("%s: different items or checksum", name)
		}
		c.Identity = id
	}
	return c, nil
}

// One pair consists of one whole process per build. Rotate AB then BA.
// Exclude warmups from every statistic, including the ratio distribution.
func (c *libraryCase) pairs(n int, measure func(i int) (float64, error)) error {
	for pair := -3; pair < n; pair++ {
		var t [2]float64
		for k := range 2 {
			i := (pair + 3 + k) & 1
			v, err := measure(i)
			if err != nil {
				return err
			}
			if v <= 0 {
				return fmt.Errorf("nonpositive elapsed time")
			}
			t[i] = v
		}
		if pair < 0 {
			continue
		}
		for i := range 2 {
			c.Seconds[i] = append(c.Seconds[i], t[i])
		}
		c.Ratios = append(c.Ratios, t[1]/t[0])
	}
	for i := range 2 {
		c.Stats[i] = summarize(c.Seconds[i])
	}
	c.Median = median(c.Ratios)
	c.CI = pairedCI(c.Ratios)
	return nil
}

func checkLibraryOutput(got, want string, reps int) error {
	lines := strings.Split(strings.ReplaceAll(got, "\r\n", "\n"), "\n")
	if len(lines) != reps {
		return fmt.Errorf("got %d rows, want %d", len(lines), reps)
	}
	for i, s := range lines {
		if s != want {
			return fmt.Errorf("repetition %d: got %q, want %q", i+1, s, want)
		}
	}
	return nil
}

type libraryReport struct {
	Facts       facts           `json:"facts"`
	Builds      [2]libraryBuild `json:"builds"`
	Repetitions int             `json:"repetitions"`
	Pairs       int             `json:"pairs"`
	Results     []libraryCase   `json:"results"`
}

func (r *libraryReport) measure(inputs [2]libraryInput) error {
	env := append(runEnv(os.Environ()), "MK_CARRIERS=1")
	for i := range r.Results {
		c := &r.Results[i]
		r.Facts.BusyLater = mergeBusy(r.Facts.BusyLater, busyNow())
		err := c.pairs(r.Pairs, func(j int) (float64, error) {
			x := inputs[j]
			args := []string{strconv.Itoa(r.Repetitions), c.Names[j]}
			got, d, err := runOnceEnv(x.Exe, args, env)
			if err != nil {
				return 0, err
			}
			return d.Seconds(), checkLibraryOutput(got, x.Lines[c.Names[j]], r.Repetitions)
		})
		if err != nil {
			return fmt.Errorf("%s: %w", c.Names[0], err)
		}
	}
	r.Facts.BusyLater = mergeBusy(r.Facts.BusyLater, busyNow())
	return nil
}

func (r libraryReport) markdown() []byte {
	var b bytes.Buffer
	fmt.Fprint(&b, "# Mk workload comparison\n\n")
	fmt.Fprintf(&b, "tools/bench resources on %s, %s. Affinity %s, one carrier. Three warmups per program followed by %d pairs in alternating order, %d repetitions per process. Every output was checked.\n\n", r.Facts.CPU, r.Facts.OS, r.Facts.Affinity, r.Pairs, r.Repetitions)
	for i, h := range r.Builds {
		fmt.Fprintf(&b, "- %s used %s with %s on %s (%s). Source %s.\n", []string{"Base", "Head"}[i], h.Compiler, strings.Join(h.Flags, " "), h.Inspection.Target, h.Inspection.CPU, h.Revision)
	}
	if len(r.Facts.Busy)+len(r.Facts.BusyLater) > 0 {
		fmt.Fprint(&b, "\nCompeting processes were detected. Discard this timing and rerun on a quiet machine.\n")
	}
	fmt.Fprint(&b, "\nThe medians include startup, workload setup, measurement and output. The ratio is the median of paired head/base elapsed times with a 95% bootstrap interval. Results belong to this Mk workload only.\n\n")
	fmt.Fprint(&b, "| Base | Head | Base median | Head median | Ratio | Interval |\n|---|---|---:|---:|---:|---:|\n")
	for _, c := range r.Results {
		fmt.Fprintf(&b, "| %s | %s | %s | %s | %.4f | %.4f–%.4f |\n", c.Names[0], c.Names[1], fmtSec(c.Stats[0].Median), fmtSec(c.Stats[1].Median), c.Median, c.CI.Lo, c.CI.Hi)
	}
	return b.Bytes()
}

func pinLibraryCPU(mask uint64) error {
	if runtime.GOOS != "linux" {
		return setAffinity(mask)
	}
	// The Linux table inherits affinity from taskset. Check the actual
	// mask instead of reporting a requested pin as one that happened.
	_, s, ok := strings.Cut(output("taskset", "-p", strconv.Itoa(os.Getpid())), ":")
	got, err := parseMask(strings.TrimSpace(s))
	if !ok || err != nil || mask != got {
		return fmt.Errorf("run the Linux command under taskset %#x", mask)
	}
	return nil
}

func runResourceBench(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("bench resources", flag.ContinueOnError)
	fs.SetOutput(stderr)
	base := fs.String("base", "", "base stdprofile resources directory")
	head := fs.String("head", "", "head stdprofile resources directory")
	out := fs.String("out", "", "fresh destination for timings.json and timings.md")
	mask := fs.String("affinity", "0x4", "one logical CPU, in hex")
	pairs := fs.Int("pairs", 15, "paired runs per workload, at least 10")
	reps := fs.Int("repeat", 256, "workload repetitions per process, from 1 to 4096")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "usage: bench resources -base dir -head dir -out dir [flags] workload ...")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return 0
		}
		return 2
	}
	cpu, err := parseMask(*mask)
	if *base == "" || *head == "" || *out == "" || fs.NArg() == 0 || *pairs < 10 || *reps < 1 || *reps > 4096 || err != nil || cpu&(cpu-1) != 0 {
		fs.Usage()
		return 2
	}
	fail := func(err error) int { fmt.Fprintln(stderr, "bench resources:", err); return 1 }
	var inputs [2]libraryInput
	r := libraryReport{Pairs: *pairs, Repetitions: *reps}
	for i, path := range []string{*base, *head} {
		inputs[i], err = resourceInput(path)
		if err != nil {
			return fail(err)
		}
		r.Builds[i] = inputs[i].Build
	}
	for _, name := range fs.Args() {
		c, err := libraryPair(name, inputs)
		if err != nil {
			return fail(err)
		}
		r.Results = append(r.Results, c)
	}
	wd, err := os.Getwd()
	if err != nil {
		return fail(err)
	}
	root, err := repoRoot(wd)
	if err != nil {
		return fail(err)
	}
	if err := os.Mkdir(*out, 0700); err != nil {
		return fail(err)
	}
	lock, err := acquireLock(machinelock.DefaultPath(), func(s string) { fmt.Fprintln(stderr, s) })
	if err != nil {
		return fail(err)
	}
	defer lock.Release()
	if err := pinLibraryCPU(cpu); err != nil {
		return fail(err)
	}
	r.Facts = gatherFacts(root, &toolchain{})
	r.Facts.Started = time.Now().UTC().Format(time.RFC3339)
	r.Facts.Date = r.Facts.Started[:10]
	r.Facts.Affinity = fmt.Sprintf("%#x", cpu)
	r.Facts.RunEnv += ", MK_CARRIERS=1"
	if err := r.measure(inputs); err != nil {
		return fail(err)
	}
	data, err := json.MarshalIndent(r, "", "  ")
	if err != nil {
		return fail(err)
	}
	if err := os.WriteFile(filepath.Join(*out, "timings.json"), append(data, '\n'), 0600); err != nil {
		return fail(err)
	}
	md := r.markdown()
	if err := os.WriteFile(filepath.Join(*out, "timings.md"), md, 0600); err != nil {
		return fail(err)
	}
	if _, err := stdout.Write(md); err != nil {
		return fail(err)
	}
	if len(r.Facts.Busy)+len(r.Facts.BusyLater) > 0 {
		return fail(fmt.Errorf("competing processes present"))
	}
	return 0
}
