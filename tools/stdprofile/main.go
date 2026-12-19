// Why: a fixed workload can silently start repeating work inside std.
// What: stdprofile lists instrumented function entries and checks an
// optional budget on extra entries between two runs.
// How: read .mkprof with the compiler's decoder. Compare only identical
// symbols, control-flow checksums and counter layouts. Keep counts exact,
// even when the change exceeds a signed machine word.

package main

import (
	"bufio"
	"cmp"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"slices"
	"strconv"
	"strings"

	"mk/internal/pgo"
)

type row struct {
	Symbol  string `json:"symbol"`
	Entries uint64 `json:"entries"`
	Base    uint64 `json:"base"`
	Extra   uint64 `json:"extra"`
	State   string `json:"state"`
	Over    bool   `json:"over"`
}

type report struct {
	Prefix       string  `json:"prefix"`
	Strict       bool    `json:"strict"`
	Profile      string  `json:"profile"`
	Baseline     string  `json:"baseline,omitempty"`
	Limit        *uint64 `json:"max_extra,omitempty"`
	Matched      int     `json:"matched"`
	Incomparable int     `json:"incomparable"`
	Over         int     `json:"over"`
	Rows         []row   `json:"rows"`
}

func read(path, prefix string) (map[string]pgo.Record, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	p, err := pgo.Read(f)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	out := make(map[string]pgo.Record)
	for _, r := range p.Records {
		if !strings.HasPrefix(r.Key, prefix) {
			continue
		}
		if _, found := out[r.Key]; found {
			return nil, fmt.Errorf("%s: multiple checksums for %q, supply a single build", path, r.Key)
		}
		if len(r.Counts) == 0 {
			return nil, fmt.Errorf("%s: no entry counter for %q", path, r.Key)
		}
		out[r.Key] = r
	}
	return out, nil
}

func (rep *report) compare(now, base map[string]pgo.Record) {
	for key, r := range now {
		entry := row{Symbol: key, Entries: r.Counts[0]}
		old, ok := base[key]
		switch {
		case base == nil:
			entry.State = "current"
		case !ok:
			entry.State = "added"
		case r.Checksum != old.Checksum || len(r.Counts) != len(old.Counts):
			entry.State = "changed"
		default:
			entry.State = "matched"
			rep.Matched++
			entry.Base = old.Counts[0]
			if entry.Entries > entry.Base {
				entry.Extra = entry.Entries - entry.Base
				if rep.Limit != nil && entry.Extra > *rep.Limit {
					entry.Over = true
					rep.Over++
				}
			}
		}
		rep.Rows = append(rep.Rows, entry)
	}
	for key, r := range base {
		if _, ok := now[key]; !ok {
			rep.Rows = append(rep.Rows, row{Symbol: key, Base: r.Counts[0], State: "removed"})
		}
	}
	if base != nil {
		rep.Incomparable = len(rep.Rows) - rep.Matched
	}
	slices.SortFunc(rep.Rows, func(a, b row) int {
		return cmp.Or(cmp.Compare(b.Extra, a.Extra), cmp.Compare(b.Entries, a.Entries), cmp.Compare(a.Symbol, b.Symbol))
	})
}

func run(args []string, w, errw io.Writer) int {
	if len(args) > 0 {
		switch args[0] {
		case "resources":
			return resourceCmd(args[1:], w, errw)
		case "sample":
			return sampleCmd(args[1:], w, errw)
		case "history":
			return historyCmd(args[1:], w, errw)
		}
	}
	var rep report
	fs := flag.NewFlagSet("stdprofile", flag.ContinueOnError)
	fs.SetOutput(errw)
	fs.StringVar(&rep.Prefix, "prefix", "mk.std.", "symbol prefix to include")
	fs.StringVar(&rep.Baseline, "base", "", "baseline .mkprof from the same workload")
	fs.Func("max-extra", "allowed extra entries per matched symbol (requires -base)", func(value string) error {
		n, err := strconv.ParseUint(value, 10, 64)
		if err == nil {
			rep.Limit = &n
		}
		return err
	})
	fs.BoolVar(&rep.Strict, "strict", false, "require every selected symbol to match (requires -base)")
	markdown := fs.Bool("markdown", false, "write a Markdown table")
	top := fs.Int("top", 20, "maximum text or Markdown rows (0 for all, always show over-budget rows)")
	asJSON := fs.Bool("json", false, "print all rows as JSON")
	fs.Usage = func() {
		fmt.Fprintln(errw, "usage: stdprofile [flags] current.mkprof")
		fmt.Fprintln(errw, "       stdprofile resources -mk path -out dir")
		fmt.Fprintln(errw, "       stdprofile history [-json] older-dir newer-dir ...")
		fmt.Fprintln(errw, "       stdprofile sample -bin path -out dir")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return 0
		}
		return 2
	}
	if fs.NArg() != 1 || *top < 0 || rep.Prefix == "" {
		fs.Usage()
		return 2
	}
	if (rep.Limit != nil || rep.Strict) && rep.Baseline == "" {
		fmt.Fprintln(errw, "-max-extra and -strict require -base")
		return 2
	}
	if *asJSON && *markdown {
		fmt.Fprintln(errw, "choose either -json or -markdown")
		return 2
	}
	rep.Profile = fs.Arg(0)
	now, err := read(rep.Profile, rep.Prefix)
	if err != nil {
		fmt.Fprintln(errw, err)
		return 2
	}
	var base map[string]pgo.Record
	if rep.Baseline != "" {
		base, err = read(rep.Baseline, rep.Prefix)
		if err != nil {
			fmt.Fprintln(errw, err)
			return 2
		}
	}
	if len(now) == 0 && len(base) == 0 {
		fmt.Fprintf(errw, "%s: no symbols with prefix %q\n", rep.Profile, rep.Prefix)
		return 2
	}
	rep.compare(now, base)
	if *asJSON {
		err = json.NewEncoder(w).Encode(rep)
	} else {
		err = rep.table(w, *top, *markdown)
	}
	if err != nil {
		fmt.Fprintln(errw, err)
		return 2
	}
	if base != nil && rep.Matched == 0 {
		fmt.Fprintln(errw, "no comparable symbols")
		return 2
	}
	if rep.Strict && rep.Incomparable != 0 {
		fmt.Fprintln(errw, "incomparable symbols in strict comparison")
		return 2
	}
	if rep.Over > 0 {
		return 1
	}
	return 0
}

// Markdown still recognizes links and emphasis inside inline HTML. Escape
// those delimiters and HTML in one pass, including the backslashes used
// to print control characters on one line.
var markdownEscapes = strings.NewReplacer(
	"<", "&lt;", ">", "&gt;", "&", "&amp;", "'", "&#39;", "\"", "&#34;",
	"|", "&#124;", "`", "&#96;", "\\", "&#92;", "~", "&#126;",
	"*", "&#42;", "_", "&#95;", "[", "&#91;", "]", "&#93;",
	"$", "&#36;", "@", "&#64;", "#", "&#35;", "/", "&#47;",
	"www.", "www&#46;",
)

func (rep *report) table(out io.Writer, top int, markdown bool) error {
	w := bufio.NewWriter(out)
	if len(rep.Rows) == 1 {
		fmt.Fprint(w, "1 symbol")
	} else {
		fmt.Fprintf(w, "%d symbols", len(rep.Rows))
	}
	if rep.Baseline != "" {
		fmt.Fprintf(w, ", %d matched, %d incomparable, %d over budget", rep.Matched, rep.Incomparable, rep.Over)
	}
	if markdown {
		fmt.Fprint(w, "\n\n| Entries | Base | Extra | State | Symbol |\n|---:|---:|---:|---|---|\n")
	} else {
		fmt.Fprintln(w, "\n     entries         base        extra  state      symbol")
	}
	for i, r := range rep.Rows {
		if top > 0 && i >= top && !r.Over {
			continue
		}
		entries, before, extra := strconv.FormatUint(r.Entries, 10), "-", "-"
		if r.State == "removed" {
			entries = "-"
		}
		if r.State == "matched" || r.State == "removed" {
			before = strconv.FormatUint(r.Base, 10)
		}
		if r.State == "matched" {
			extra = strconv.FormatUint(r.Extra, 10)
		}
		state := r.State
		if r.Over {
			state = "over"
		}
		// A profile key can contain any UTF-8, including newlines.
		symbol := strconv.Quote(r.Symbol)
		symbol = symbol[1 : len(symbol)-1]
		if markdown {
			symbol = markdownEscapes.Replace(symbol)
			fmt.Fprintf(w, "| %s | %s | %s | %s | <code>%s</code> |\n", entries, before, extra, state, symbol)
		} else {
			fmt.Fprintf(w, "%12s %12s %12s  %-10s %s\n", entries, before, extra, state, symbol)
		}
	}
	return w.Flush()
}

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr)) }
