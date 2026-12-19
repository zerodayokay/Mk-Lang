// Why: a hot function can use substantial CPU even when entered once.
// What: an optional Linux perf recording of the same checked workload.
// How: sample the child process in user space. Check each repetition,
// save the raw profile and count self samples by executable symbol.

package main

import (
	"bytes"
	"cmp"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"

	"mk/tools/machinelock"
)

type selfSamples struct {
	Symbol string `json:"symbol"`
	Count  int    `json:"samples"`
}

type sampling struct {
	Captured    string        `json:"captured"`
	Machine     string        `json:"machine"`
	File        string        `json:"file"`
	BinarySHA   string        `json:"binary_sha256"`
	Perf        string        `json:"perf_version"`
	Record      []string      `json:"record_args"`
	Repetitions int           `json:"verified_repetitions"`
	Samples     int           `json:"executable_self_samples"`
	Symbols     []selfSamples `json:"symbols"`
}

func checkRepetitions(data []byte, n int) error {
	limits, err := parseLimits("")
	if err != nil {
		return err
	}
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")
	width := len(limits)
	if n < 1 || len(lines) != n*width {
		return fmt.Errorf("expected %d runs of %d rows, got %d rows", n, width, len(lines))
	}
	for i := range n {
		rows, err := parseReadings(strings.Join(lines[i*width:(i+1)*width], "\n"))
		if err != nil {
			return fmt.Errorf("repetition %d: %w", i+1, err)
		}
		over, err := checkReadings(rows, limits)
		if err != nil {
			return fmt.Errorf("repetition %d: %w", i+1, err)
		}
		if len(over) > 0 {
			return fmt.Errorf("repetition %d: over budget: %v", i+1, over)
		}
	}
	return nil
}

// perf report with --no-children -n -t '|' --sort dso,symbol emits
// overhead, self sample count, DSO, symbol and optional extra columns.
// Retain unknown addresses in the raw report. A stripped binary alone
// cannot provide the requested per-symbol evidence.
func sampleRows(text, bin string) ([]selfSamples, int, error) {
	counts := map[string]int{}
	total := 0
	named := false
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Split(line, "|")
		if len(fields) < 4 || strings.TrimSpace(fields[2]) != bin {
			continue
		}
		n, err := strconv.Atoi(strings.TrimSpace(fields[1]))
		if err != nil || n <= 0 || n > math.MaxInt-total {
			return nil, 0, fmt.Errorf("invalid perf sample count %q", fields[1])
		}
		name := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(fields[3]), "[.]"))
		if strings.HasPrefix(name, "mk.") {
			named = true
		}
		total += n
		counts[name] += n
	}
	if !named {
		return nil, 0, fmt.Errorf("no named Mk self samples in %s, check --debug and repetition count", bin)
	}
	rows := make([]selfSamples, 0, len(counts))
	for symbol, count := range counts {
		rows = append(rows, selfSamples{symbol, count})
	}
	slices.SortFunc(rows, func(a, b selfSamples) int {
		return cmp.Or(cmp.Compare(b.Count, a.Count), cmp.Compare(a.Symbol, b.Symbol))
	})
	return rows, total, nil
}

func (s sampling) markdown() []byte {
	var b bytes.Buffer
	fmt.Fprintf(&b, "# CPU samples\n\n%s on %s with %s. Sampling covered %d verified repetitions on one carrier. The table lists the most frequent self samples in the executable (%d total). Other objects and call stacks are available in the raw profile.\n\n",
		mdText(s.Captured), mdText(s.Machine), mdText(s.Perf), s.Repetitions, s.Samples)
	fmt.Fprint(&b, "| Self samples | Symbol |\n|---:|---|\n")
	for _, v := range s.Symbols[:min(20, len(s.Symbols))] {
		fmt.Fprintf(&b, "| %d | <code>%s</code> |\n", v.Count, mdText(v.Symbol))
	}
	return b.Bytes()
}

func sampleCPU(bin, dir, machine string, n int) ([]byte, error) {
	if runtime.GOOS != "linux" {
		return nil, fmt.Errorf("CPU sampling requires a Linux host with perf")
	}
	perf, err := exec.LookPath("perf")
	if err != nil {
		return nil, err
	}
	if err := machinelock.CheckEnv(); err != nil {
		return nil, err
	}
	lock, err := machinelock.Acquire(machinelock.DefaultPath(), nil)
	if err != nil {
		return nil, err
	}
	defer lock.Release()
	s := sampling{File: bin, Machine: machine, Captured: time.Now().UTC().Format(time.RFC3339Nano)}
	s.BinarySHA, err = fileHash(bin)
	if err != nil {
		return nil, err
	}
	runPerf := func(file string, args ...string) ([]byte, error) {
		cmd := exec.Command(perf, args...)
		cmd.Dir = dir
		cmd.Env = append(os.Environ(), "LC_ALL=C", "MK_CARRIERS=1", "DEBUGINFOD_URLS=", "PERF_BUILDID_DIR="+filepath.Join(dir, "build-id"))
		return capture(cmd, filepath.Join(dir, file))
	}
	b, err := runPerf("perf-version.txt", "--version")
	if err != nil {
		return nil, err
	}
	s.Perf = strings.TrimSpace(string(b))
	s.Record = []string{"record", "--user-callchains", "--no-buildid-cache", "-e", "cpu-clock:u", "-F", "997",
		"--call-graph", "dwarf", "-o", "perf.data", "--", bin, strconv.Itoa(n)}
	b, err = runPerf("workload.txt", s.Record...)
	if err != nil {
		return nil, err
	}
	if err := checkRepetitions(b, n); err != nil {
		return nil, err
	}
	s.Repetitions = n
	b, err = runPerf("perf-report.txt", "report", "-i", "perf.data", "--stdio", "--no-children", "--percent-limit", "0",
		"--call-graph", "none", "-n", "-t", "|", "--sort", "dso,symbol", "--no-demangle")
	if err != nil {
		return nil, err
	}
	s.Symbols, s.Samples, err = sampleRows(string(b), filepath.Base(bin))
	if err != nil {
		return nil, err
	}
	md := s.markdown()
	if err := os.WriteFile(filepath.Join(dir, "samples.md"), md, 0600); err != nil {
		return nil, err
	}
	if err := dumpJSON(filepath.Join(dir, "samples.json"), s); err != nil {
		return nil, err
	}
	return md, nil
}

func sampleCmd(args []string, w, errw io.Writer) int {
	fs := flag.NewFlagSet("stdprofile sample", flag.ContinueOnError)
	fs.SetOutput(errw)
	bin := fs.String("bin", "", "Linux workload built with --release --debug --pgo off")
	out := fs.String("out", "", "fresh directory outside the checkout")
	n := fs.Int("runs", 512, "repetitions from 1 to 4096")
	machine := fs.String("machine", "unspecified", "machine and OS description for the report")
	if err := fs.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return 0
		}
		return 2
	}
	if fs.NArg() != 0 || *bin == "" || *out == "" || *n < 1 || *n > 4096 {
		fs.Usage()
		return 2
	}
	path, err := filepath.Abs(*bin)
	if err == nil {
		var dir string
		dir, err = freshDir(*out)
		if err == nil {
			var md []byte
			md, err = sampleCPU(path, dir, *machine, *n)
			if err == nil {
				_, err = w.Write(md)
			}
		}
	}
	if err != nil {
		fmt.Fprintln(errw, err)
		return 2
	}
	return 0
}
