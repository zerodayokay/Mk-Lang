// Why: the absence of a measurement is different from a measured zero.
// What: the Markdown summary and comparable sequences of saved reports.
// How: recheck identities, budgets and profile digests before comparing
// each run with its predecessor. Separate entry counts from resources.

package main

import (
	"bytes"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"mk/internal/pgo"
)

func mdText(s string) string {
	q := strconv.Quote(s)
	return markdownEscapes.Replace(q[1 : len(q)-1])
}

func (r resourceReport) markdown(entries *report) ([]byte, error) {
	var b bytes.Buffer
	h := r.Build
	info := h.Inspection
	fmt.Fprintf(&b, "# Library resources\n\n%s on %s (%s). %s, source %s. Target %s, CPU %s, %d carrier.\n\n",
		mdText(h.Captured), mdText(h.Machine), mdText(h.Host), mdText(h.Compiler), mdText(h.Revision), mdText(info.Target), mdText(info.CPU), h.Carriers)
	fmt.Fprintf(&b, "Release binary %d bytes (%s). Instrumented binary %d bytes (%s). The two runs agree on every reading.\n\n",
		h.Binary, mdText(strings.Join(h.Flags, " ")), h.CountBinary, mdText(strings.Join(h.Instrumented, " ")))
	if len(r.Over) == 0 {
		fmt.Fprint(&b, "All readings are within limits.\n\n")
	} else {
		fmt.Fprint(&b, "## Limits exceeded\n\n")
		for _, v := range r.Over {
			fmt.Fprintf(&b, "- %s %s reached %d with a limit of %d.\n", v.Workload, v.Metric, v.Value, v.Limit)
		}
		fmt.Fprintln(&b)
	}
	fmt.Fprint(&b, "## Work per input\n\nAllocations, growing resize attempts and granted bytes cover the measured interval. Peak includes setup. Held bytes precede cleanup. Live blocks and bytes follow cleanup. A dash means the workload does not measure that quantity.\n\n")
	fmt.Fprint(&b, "| Workload | Items | Checksum | Alloc | Grow | Granted | Start | Held | Peak | Live | Bytes | Other counts |\n|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|\n")
	fixed := []string{"items", "checksum", "alloc", "grow", "granted", "start", "held", "peak", "live", "bytes"}
	for _, name := range slices.Sorted(maps.Keys(r.Rows)) {
		row := r.Rows[name]
		fmt.Fprintf(&b, "| %s |", name)
		for _, key := range fixed {
			if n, ok := row[key]; ok {
				fmt.Fprintf(&b, " %d |", n)
			} else {
				fmt.Fprint(&b, " - |")
			}
		}
		var extra []string
		for _, key := range slices.Sorted(maps.Keys(row)) {
			if !slices.Contains(fixed, key) {
				extra = append(extra, fmt.Sprintf("%s %d", strings.ReplaceAll(key, "_", " "), row[key]))
			}
		}
		fmt.Fprintf(&b, " %s |\n", strings.Join(extra, ", "))
	}
	fmt.Fprintf(&b, "\n## Compiler inspection\n\nRelease inspection disables LTO. The inventory has %d instances and %d direct MIR allocator sites. The counts below describe recorded remarks only. See [the inventory](inspect.json) for the instances and decisions.\n\n", info.Instances, info.AllocatorSites)
	for _, key := range []string{"inline/Passed/Inlined", "inline/Passed/AlwaysInline", "inline/Missed/TooCostly", "loop-vectorize/Passed/Vectorized", "loop-vectorize/Missed/MissedDetails"} {
		fmt.Fprintf(&b, "- %s recorded %d times.\n", strings.ReplaceAll(key, "/", " "), info.Remarks[key])
	}
	fmt.Fprint(&b, "\n## Standard library entries\n\nThe instrumented run counts function entries. Use tools/bench for elapsed time. [All entries](entries.json)\n\n")
	if err := entries.table(&b, 12, true); err != nil {
		return nil, err
	}
	return b.Bytes(), nil
}

func loadSymbols(dir string, build buildInfo, prefix string) (map[string]pgo.Record, error) {
	path := filepath.Join(dir, profileFile)
	digest, err := fileHash(path)
	if err != nil {
		return nil, err
	}
	if digest != build.ProfileSHA {
		return nil, fmt.Errorf("%s: profile digest differs from report", path)
	}
	symbols, err := read(path, prefix)
	if err != nil {
		return nil, err
	}
	if len(symbols) == 0 {
		return nil, fmt.Errorf("%s: no symbols for %q", path, prefix)
	}
	return symbols, nil
}

func loadRun(dir string) (resourceReport, error) {
	var r resourceReport
	b, err := os.ReadFile(filepath.Join(dir, "report.json"))
	if err != nil {
		return r, err
	}
	if err := jsonv2.Unmarshal(b, &r); err != nil {
		return r, err
	}
	h := r.Build
	if r.Version != resourceVersion || h.Revision == "" || h.Compiler == "" || h.Host == "" || h.Carriers <= 0 || h.Binary <= 0 || h.CountBinary <= 0 ||
		h.Inspection.Target == "" || h.Inspection.CPU == "" || h.Inspection.Instances <= 0 || len(h.Flags) == 0 || len(h.Instrumented) == 0 ||
		len(h.HarnessSHA) != 64 || len(h.CompilerSHA) != 64 {
		return r, fmt.Errorf("incomplete or unsupported resource report")
	}
	if _, err := time.Parse(time.RFC3339Nano, h.Captured); err != nil {
		return r, err
	}
	ref, err := parseLimits("")
	if err != nil {
		return r, err
	}
	if _, err := checkReadings(r.Limits, ref); err != nil {
		return r, err
	}
	over, err := checkReadings(r.Rows, r.Limits)
	if err != nil {
		return r, err
	}
	if !slices.Equal(r.Over, over) {
		return r, fmt.Errorf("recorded budget verdict differs from readings")
	}
	return r, nil
}

func compatible(a, b buildInfo) bool {
	return a.HarnessSHA == b.HarnessSHA && a.Inspection.Target == b.Inspection.Target && a.Inspection.CPU == b.Inspection.CPU &&
		a.Carriers == b.Carriers && slices.Equal(a.Flags, b.Flags) && slices.Equal(a.Instrumented, b.Instrumented)
}

type history struct {
	Runs        []resourceReport `json:"runs"`
	Comparisons []report         `json:"entry_comparisons"`
}

func compareRuns(dirs []string, prefix string) (history, error) {
	var h history
	var prev map[string]pgo.Record
	for i, dir := range dirs {
		curr, err := loadRun(dir)
		if err != nil {
			return h, fmt.Errorf("%s: %w", dir, err)
		}
		if i > 0 && !compatible(h.Runs[0].Build, curr.Build) {
			return h, fmt.Errorf("%s: different workload, target, CPU, carriers or flags", dir)
		}
		now, err := loadSymbols(dir, curr.Build, prefix)
		if err != nil {
			return h, err
		}
		if i > 0 {
			rep := report{Prefix: prefix, Profile: dir, Baseline: dirs[i-1]}
			rep.compare(now, prev)
			if rep.Matched == 0 {
				return h, fmt.Errorf("%s: no comparable symbols", dir)
			}
			h.Comparisons = append(h.Comparisons, rep)
		}
		prev = now
		h.Runs = append(h.Runs, curr)
	}
	return h, nil
}

func (h history) print(w io.Writer) error {
	var b bytes.Buffer
	fmt.Fprint(&b, "# Resource history\n\nRuns appear in argument order. The table includes all changed readings. Each profile is compared with the preceding run.\n\n")
	fmt.Fprint(&b, "| Run | Recorded | Source | Compiler | Machine | Target | Binary bytes | Over budget |\n|---:|---|---|---|---|---|---:|---:|\n")
	for i, r := range h.Runs {
		v := r.Build
		fmt.Fprintf(&b, "| %d | %s | %s | %s | %s | %s | %d | %d |\n", i+1, mdText(v.Captured), mdText(v.Revision), mdText(v.Compiler), mdText(v.Machine), mdText(v.Inspection.Target), v.Binary, len(r.Over))
	}
	fmt.Fprint(&b, "\n| Workload | Reading |")
	for i := range h.Runs {
		fmt.Fprintf(&b, " Run %d |", i+1)
	}
	fmt.Fprintf(&b, "\n|---|---|%s\n", strings.Repeat("---:|", len(h.Runs)))
	first := h.Runs[0].Rows
	changed := 0
	for _, name := range slices.Sorted(maps.Keys(first)) {
		for _, key := range slices.Sorted(maps.Keys(first[name])) {
			var values []uint64
			for _, r := range h.Runs {
				values = append(values, r.Rows[name][key])
			}
			if slices.Min(values) == slices.Max(values) {
				continue
			}
			changed++
			fmt.Fprintf(&b, "| %s | %s |", name, key)
			for _, v := range values {
				fmt.Fprintf(&b, " %d |", v)
			}
			fmt.Fprintln(&b)
		}
	}
	if changed == 0 {
		fmt.Fprint(&b, "\nAll workload readings agree.\n")
	}
	for i, rep := range h.Comparisons {
		fmt.Fprintf(&b, "\n## Function entries for runs %d and %d\n\n", i+1, i+2)
		if err := rep.table(&b, 10, true); err != nil {
			return err
		}
	}
	_, err := w.Write(b.Bytes())
	return err
}

func historyCmd(args []string, w, errw io.Writer) int {
	fs := flag.NewFlagSet("stdprofile history", flag.ContinueOnError)
	fs.SetOutput(errw)
	prefix := fs.String("prefix", "mk.std.", "function prefix for entry comparisons")
	asJSON := fs.Bool("json", false, "include all rows and symbol comparisons in JSON")
	fs.Usage = func() {
		fmt.Fprintln(errw, "usage: stdprofile history [flags] oldest-dir newer-dir ...")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return 0
		}
		return 2
	}
	if fs.NArg() < 2 || *prefix == "" {
		fs.Usage()
		return 2
	}
	h, err := compareRuns(fs.Args(), *prefix)
	if err == nil {
		if *asJSON {
			err = json.NewEncoder(w).Encode(h)
		} else {
			err = h.print(w)
		}
	}
	if err != nil {
		fmt.Fprintln(errw, err)
		return 2
	}
	return 0
}
