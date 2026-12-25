// Why: a mechanical rewrite of the standard library, a kit or a package must
// leave the program as it was, and "it still checks" does not say so.
//
// What: mirdiff compares the middle form of every body of two versions of a
// tree, by name: `go run ./tools/mirdiff -old DIR -new DIR [-std std]
// [-target all]`. It prints how many are equal as they stand, how many are
// equal but for temporaries that only carry a value, and the ones that differ
// or exist on one side only, with the first lines that differ. Exit 1 when any
// does, 2 when a side does not check.
//
// How: driver.Session.BodyTexts over a check of each side with the same
// compiler, once per target: code for another target is checked but not
// lowered, so one target alone does not see all of it. Under go run the kits
// are not beside the binary: set MK_KITS for a package that uses one. A
// rewrite that changes a loop's form (mk fix's for-bind and for-in) or an if's
// (value-arm) numbers the blocks anew and is listed as different.

package main

import (
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"
	"strings"

	"mk/internal/driver"
)

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr)) }

func run(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("mirdiff", flag.ContinueOnError)
	fs.SetOutput(stderr)
	old := fs.String("old", "", "the tree before: a package directory, or a std directory with -std")
	now := fs.String("new", "", "the tree after")
	std := fs.String("std", "", "compare the std modules under this one (std for all)")
	target := fs.String("target", "", "a target, or all for every one the manifest of -old selects modules for (default: the host's)")
	show := fs.Int("show", 20, "how many differing bodies to print; 0 prints their names only")
	lines := fs.Int("lines", 6, "how many differing lines of each to print")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *old == "" || *now == "" || fs.NArg() > 0 {
		fmt.Fprintln(stderr, "mirdiff: -old and -new are needed, and nothing else")
		return 2
	}
	config := func(dir string) driver.Config {
		cfg := driver.Config{Root: dir}
		if *std != "" {
			cfg = driver.Config{StdTests: *std, StdDir: dir}
		}
		return cfg
	}
	cfg := config(*old)
	switch *target {
	case "", "all":
	default:
		t, names, ok := driver.TargetNamed(*target)
		if !ok {
			fmt.Fprintf(stderr, "mirdiff: unknown target %q (one of %s)\n", *target, strings.Join(names, ", "))
			return 2
		}
		cfg.Target = t
	}
	targets, err := driver.FixTargets(cfg)
	if err != nil {
		fmt.Fprintln(stderr, "mirdiff:", err)
		return 2
	}
	if *target != "all" {
		targets = targets[:1]
	}
	status := 0
	for _, t := range targets {
		var sides [2]map[string]driver.BodyText
		for i, dir := range []string{*old, *now} {
			cfg := config(dir)
			cfg.Target = t
			texts, report, err := driver.CheckedBodies(cfg)
			if err != nil {
				fmt.Fprintf(stderr, "mirdiff: %s: %v\n", dir, err)
				return 2
			}
			if report != "" {
				fmt.Fprintf(stderr, "mirdiff: %s does not check for %s:\n%s", dir, t.Name, report)
				return 2
			}
			sides[i] = texts
		}
		if d := compare(stdout, t.Name, sides[0], sides[1], *show, *lines); d > 0 {
			status = 1
		}
	}
	return status
}

// compare prints the summary for one target and the bodies that differ, and
// returns how many do.
func compare(w io.Writer, target string, old, now map[string]driver.BodyText, show, lines int) int {
	exact, normal := 0, 0
	var only, differ []string
	for _, k := range slices.Sorted(maps.Keys(old)) {
		n, ok := now[k]
		switch {
		case !ok:
			only = append(only, "- "+k)
		case n.Exact == old[k].Exact:
			exact++
		case n.Normal == old[k].Normal:
			normal++
		default:
			differ = append(differ, k)
		}
	}
	for _, k := range slices.Sorted(maps.Keys(now)) {
		if _, ok := old[k]; !ok {
			only = append(only, "+ "+k)
		}
	}
	fmt.Fprintf(w, "%s: %d bodies the same, %d the same but for carried temporaries, %d differ, %d on one side only\n",
		target, exact, normal, len(differ), len(only))
	for _, k := range only {
		fmt.Fprintln(w, " ", k)
	}
	for i, k := range differ {
		fmt.Fprintln(w, " ", k)
		if i < show {
			printDiff(w, old[k].Normal, now[k].Normal, lines)
		}
	}
	return len(differ) + len(only)
}

// printDiff prints the lines from the first that differs on, on both sides.
func printDiff(w io.Writer, old, now string, lines int) {
	// Locals are numbered by appearance, so the declarations differ whenever
	// a statement does: the blocks say more.
	o, n := blocks(old), blocks(now)
	at := 0
	for at < len(o) && at < len(n) && o[at] == n[at] {
		at++
	}
	for _, side := range []struct {
		mark string
		l    []string
	}{{"-", o}, {"+", n}} {
		for _, l := range side.l[at:min(at+lines, len(side.l))] {
			fmt.Fprintln(w, "    "+side.mark+" "+strings.TrimSpace(l))
		}
	}
}

func blocks(body string) []string {
	if i := strings.Index(body, "\n  bb0"); i >= 0 {
		body = body[i+1:]
	}
	return strings.Split(body, "\n")
}
