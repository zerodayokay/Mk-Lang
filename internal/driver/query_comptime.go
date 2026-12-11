// Why: generator failures and compile-time cost are hard to attribute from emitted source alone.
// What: evaluation costs and the links between declarations, emit calls, and generator invocations.
// How: keep the evaluator's actual results only during the requested check and sort by step count.
package driver

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

type evalCost struct {
	item        types.ItemID
	site        source.Span
	steps, fuel uint64
	reads       types.ReadSet
	generator   bool
}
type GenerationTotals struct {
	Functions    int    `json:"functions"`
	Declarations int    `json:"other_declarations"`
	Steps        uint64 `json:"steps"`
	MIRTextBytes int    `json:"mir_text_bytes"`
	ObjectBytes  *int   `json:"object_bytes,omitempty"`
}
type ComptimeReport struct {
	Totals      *GenerationTotals `json:"totals,omitempty"`
	Version     int               `json:"version"`
	Evaluations []Evaluation      `json:"evaluations,omitempty"`
	Generated   []Generation      `json:"generated,omitempty"`
	Files       []Expansion       `json:"files,omitempty"`
}
type Evaluation struct {
	Item      string   `json:"item"`
	Site      string   `json:"site"`
	Steps     uint64   `json:"steps"`
	Fuel      uint64   `json:"fuel"`
	Generator bool     `json:"generator,omitempty"`
	Inputs    []string `json:"inputs,omitempty"`
}
type Generation struct {
	MIRTextBytes int              `json:"mir_text_bytes"`
	MIROps       int              `json:"mir_ops"`
	Origins      []GenerationLink `json:"origins,omitempty"`
	Item         string           `json:"item"`
	Generator    string           `json:"generator"`
	Invocation   string           `json:"invocation"`
	Emitter      string           `json:"emitter"`
	Output       string           `json:"output"`
	Sealed       bool             `json:"sealed"`
}
type Expansion struct {
	Path string `json:"path"`
	Text string `json:"text"`
}

func (qx *queryIndex) comptimeAnswer(a *QueryAnswer) *QueryAnswer {
	r := &ComptimeReport{Version: 1}
	a.Comptime = r
	pos := func(sp source.Span) string { return qx.s.pos(sp.Start, sp.File).String() }
	evaluation := func(cost evalCost) Evaluation {
		ev := Evaluation{Item: qx.keyText(qx.w.items.Get(cost.item).Key), Site: pos(cost.site), Steps: cost.steps, Fuel: cost.fuel, Generator: cost.generator}
		for _, read := range cost.reads.Sorted() {
			ev.Inputs = append(ev.Inputs, strings.TrimSpace(read.Kind.String()+" "+qx.keyText(read.Key)+" "+read.Name))
		}
		return ev
	}
	if a.Query == "generated-by" {
		r.Totals = new(GenerationTotals)
	}
	for _, m := range qx.s.pkgMods() {
		if m.std || m.mod == nil {
			continue
		}
		switch a.Query {
		case "expand":
			if a.Subject != "" && a.Subject != qx.modPath(m.path) && a.Subject != m.path && a.Subject != lastSeg(m.path) {
				continue
			}
			if f, ok := qx.w.sm.ByPath(genVirtualPath(qx.w, m)); ok {
				r.Files = append(r.Files, Expansion{f.Path, f.Contents()})
				a.Answer = append(a.Answer, "// "+f.Path, f.Contents())
			}
		case "comptime-cost":
			for _, cost := range m.costs {
				r.Evaluations = append(r.Evaluations, evaluation(cost))
			}
		case "generated-by":
			generators := map[source.Span]string{}
			selected := map[source.Span]bool{}
			printer := mir.Printer{Types: qx.w.tab, Items: qx.w.items}
			for _, cost := range m.costs {
				if cost.generator {
					generators[cost.site] = qx.keyText(qx.w.items.Get(cost.item).Key)
				}
			}
			for _, id := range m.mod.Items {
				it := qx.w.items.Get(id)
				o := it.Origin
				if o == nil && it.Owner != types.NoItem {
					o = qx.w.items.Get(it.Owner).Origin
				}
				if o == nil {
					continue
				}
				genName := generators[o.Gen]
				if run, ok := qx.w.items.ByKey(o.GenRun); ok {
					if d, ok := qx.w.items.Get(run).Decl.(*types.GenDecl); ok && d.Generator != types.NoItem {
						genName = qx.keyText(qx.w.items.Get(d.Generator).Key)
					}
				}
				subj := a.Subject
				name := strings.ReplaceAll(it.Key.String(), ":", ".")
				if name != subj && qx.displayName(it) != subj && genName != subj && !strings.HasSuffix(genName, "."+subj) && !strings.HasSuffix(name, "."+subj) {
					continue
				}
				selected[o.Gen] = true
				if it.Kind == types.KindFunc || it.Kind == types.KindLiteral {
					r.Totals.Functions++
				} else {
					r.Totals.Declarations++
				}
				g := Generation{Item: name, Generator: genName, Invocation: pos(o.Gen), Emitter: pos(o.Emitter), Output: pos(o.Output), Sealed: o.Sealed}
				if b := qx.bodyOf(id); b != nil {
					g.MIRTextBytes = len(printer.Print(b))
					r.Totals.MIRTextBytes += g.MIRTextBytes
					for _, bl := range b.Blocks {
						g.MIROps += len(bl.Stmts) + 1
					}
				}
				g.Origins = qx.s.GenerationLinks(qx.w.sm.File(it.Span.File).Path, it.Span.Start, false)
				r.Generated = append(r.Generated, g)
			}
			// Count each matched invocation once even when many items match.
			for _, cost := range m.costs {
				if cost.generator && selected[cost.site] {
					r.Evaluations = append(r.Evaluations, evaluation(cost))
					r.Totals.Steps += cost.steps
				}
			}
		}
	}
	var lines []string
	switch a.Query {
	case "comptime-cost":
		slices.SortFunc(r.Evaluations, func(x, y Evaluation) int {
			return cmp.Or(cmp.Compare(y.Steps, x.Steps), cmp.Compare(x.Site, y.Site), cmp.Compare(x.Item, y.Item), cmp.Compare(x.Fuel, y.Fuel), slices.Compare(x.Inputs, y.Inputs))
		})
		for _, ev := range r.Evaluations {
			lines = append(lines, fmt.Sprintf("%s %s: %d steps, fuel %d, %d inputs", ev.Site, ev.Item, ev.Steps, ev.Fuel, len(ev.Inputs)))
		}
		if len(lines) == 0 {
			lines = append(lines, "no evaluator requests recorded in package modules")
		}
	case "generated-by":
		if len(r.Generated) > 0 {
			t := r.Totals
			lines = append(lines, fmt.Sprintf("%d functions, %d other declarations, %d generator steps, %d MIR text bytes", t.Functions, t.Declarations, t.Steps, t.MIRTextBytes))
		}
		for _, g := range r.Generated {
			lines = append(lines, g.Item+" at "+g.Output+" from "+g.Generator+" invoked at "+g.Invocation+" emitted at "+g.Emitter+", MIR ops "+itoaQ(g.MIROps))
		}
		if len(lines) == 0 {
			a.Found = false
			lines = append(lines, "no generated items match "+a.Subject)
		}
	case "expand":
		if len(a.Answer) == 0 {
			a.Answer = []string{"// no generated files"}
			if a.Subject != "" {
				a.Found = false
			}
		}
		return a
	}
	a.capLines(lines)
	return a
}

// MeasureGenerated counts separate symbols in the optimized pre-link objects.
// Group by binary and symbol to avoid charging a shared body twice.
func (a *QueryAnswer) MeasureGenerated(cfg Config) (Result, error) {
	if a.Comptime == nil || a.Comptime.Totals == nil || len(a.Comptime.Generated) == 0 {
		return Result{}, usagef("no generated items selected")
	}
	selected := make(map[string]bool)
	for _, g := range a.Comptime.Generated {
		selected[g.Item] = true
	}
	cfg.Profile = ProfileRelease
	report, res, err := inspect(cfg, "*", true, selected)
	if err != nil || ExitStatus(res.Report) != 0 {
		return res, err
	}
	total := 0
	seen := map[[2]string]bool{}
	for _, inst := range report.Instances {
		if strings.HasPrefix(inst.Note, "object disassembly unavailable") {
			return res, fmt.Errorf("%s", inst.Note)
		}
		for _, body := range inst.Bodies {
			key := [2]string{inst.Bin, body.Symbol}
			if !seen[key] {
				seen[key] = true
				total += body.Bytes
			}
		}
	}
	a.Comptime.Totals.ObjectBytes = &total
	a.Answer[0] += fmt.Sprintf(", %d object bytes (release, LTO off)", total)
	return res, nil
}
