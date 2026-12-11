// Why: replay failures often span the guest, host and scheduler.
// What: mk trace reads an event graph and reports the causes of an event.
// How: verify inputs first, add explicit links, and project the chosen graph.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"strings"

	"mk/internal/trace"
)

func init() {
	register(command{"trace", "trace   file [--links file] [--why ID] [--orders n] [--json]   inspect recorder and guest events", runTrace})
}

func runTrace(args []string, out, stderr io.Writer) int {
	fs := flag.NewFlagSet("mk trace", flag.ContinueOnError)
	fs.SetOutput(stderr)
	orders := fs.Int("orders", 0, "enumerate representative orders of up to 64 events")
	why := fs.String("why", "", "keep only this event and its causes")
	links := fs.String("links", "", "JSON application events and explicit causal links")
	asJSON := fs.Bool("json", false, "emit a reusable JSON graph")
	compare := fs.String("compare", "", "find the first difference against another recording")
	path, _, err := parseArgs(fs, args, false)
	if err != nil {
		return usageErr(stderr, fs, err)
	}
	if path == "" {
		fmt.Fprintln(stderr, "mk trace requires a recording path")
		return 2
	}
	g, err := trace.Read(path, *links)
	if err != nil {
		fmt.Fprintln(stderr, "mk trace:", err)
		return 1
	}
	if *compare != "" {
		other, err := trace.Read(*compare, *links)
		if err != nil {
			fmt.Fprintln(stderr, "mk trace:", err)
			return 1
		}
		if other.Mk != g.Mk || other.Guest != g.Guest || other.App != g.App {
			fmt.Fprintln(stderr, "recording pins differ")
			return 1
		}
		for i, e := range g.Events {
			if i >= len(other.Events) {
				fmt.Fprintln(stderr, "second trace ends before", e.ID)
				return 1
			}
			a, _ := json.Marshal(e)
			b, _ := json.Marshal(other.Events[i])
			if string(a) != string(b) {
				fmt.Fprintf(stderr, "first difference at event %d\n%s\n%s\n", i+1, a, b)
				return 1
			}
		}
		if len(other.Events) > len(g.Events) {
			fmt.Fprintln(stderr, "first trace ends before", other.Events[len(g.Events)].ID)
			return 1
		}
	}
	if *why != "" {
		cone, err := g.Causes(*why)
		if err != nil {
			fmt.Fprintln(stderr, "mk trace:", err)
			return 1
		}
		g = &cone
	}
	if *orders != 0 {
		report, err := g.Explore(*orders)
		if err != nil {
			fmt.Fprintln(stderr, "mk trace:", err)
			return 1
		}
		if *asJSON {
			if err := json.NewEncoder(out).Encode(report); err != nil {
				return 2
			}
		} else {
			for _, order := range report.Orders {
				fmt.Fprintln(out, strings.Join(order, " "))
			}
			fmt.Fprintf(out, "%d representative orders, exhausted=%t\n", len(report.Orders), report.Exhausted)
		}
		return 0
	}
	if *asJSON {
		if err := json.NewEncoder(out).Encode(g); err != nil {
			return 2
		}
		return 0
	}
	if g.Mk != "" {
		fmt.Fprintf(out, "Mk %s Octavian %s app %s\n", g.Mk, g.Guest, g.App)
	}
	if g.Entry != "" {
		fmt.Fprintf(out, "guest entry %q\n", g.Entry)
	}
	modes := map[string]int{}
	for _, e := range g.Events {
		modes[e.Mode]++
		fmt.Fprintf(out, "%s %s %s task=%d start=%d complete=%d", e.ID, e.Kind, e.Mode, e.Task, e.Start, e.Complete)
		if e.Mode == "guest" {
			fmt.Fprint(out, " logical=", e.Logical)
		}
		if e.Error != 0 {
			fmt.Fprint(out, " error=", e.Error)
		}
		if e.Source != "" {
			fmt.Fprintf(out, " at %q", e.Source)
		}
		if len(e.Parents) > 0 {
			fmt.Fprint(out, " <- ", strings.Join(e.Parents, ", "))
		}
		fmt.Fprintln(out)
	}
	fmt.Fprintf(out, "%d events, participation %v\n", len(g.Events), modes)
	return 0
}
