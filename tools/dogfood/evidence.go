// Why: an import, a source reference, an instrumented symbol and a passing
// case answer different questions about a library.
// What: LibraryEvidence ties each reference declaration and each Kit item
// used by an application to source sites and verified execution by target.
// How: retain the complete lists in JSON and summarize them in Markdown.
// An unavailable table or a skipped case never supplies execution evidence.

package main

import (
	"fmt"
	"maps"
	"slices"
	"strings"
)

type LibraryEvidence struct {
	Targets    []TargetEvidence    `json:"targets"`
	Operations []OperationEvidence `json:"operations"`
	Sources    map[string][]Use    `json:"sources"` // application -> resolved items and sites
}

type TargetEvidence struct {
	Target   string `json:"target"`
	Selected int    `json:"selected"`
	Passed   int    `json:"passed"`
	Failed   int    `json:"failed"`
	Skipped  int    `json:"skipped"`
	Other    int    `json:"other"`
	Profiled int    `json:"passed_with_profile"`
	Observed int    `json:"observed_std_functions"`
}

type OperationEvidence struct {
	Lookup       string   `json:"lookup,omitempty"` // search label for CHECKS.md, never an identity
	ID           string   `json:"id"`               // reference section and declaration, or the canonical Kit item key
	Kit          string   `json:"kit,omitempty"`
	References   []string `json:"applications,omitempty"`
	Tests        []string `json:"test_sites_in,omitempty"`
	Generated    []string `json:"generated_sites_in,omitempty"`
	Instrumented bool     `json:"instrumented"`
	Targets      []string `json:"executed_on,omitempty"`
	Cases        []string `json:"executed_by,omitempty"`
	Verdict      string   `json:"verdict,omitempty"` // only reference declarations have a policy verdict
}

// operationLookup lets a reader find a public method under its declared
// module (including aliases) or a Kit item without copying a build hash.
// Distinct resolved packages can have the same label. Always retain id
// for attribution and comparison.
func operationLookup(id string, lc *LineCov) string {
	if lc.Item != nil {
		if f, ok := funcOfItem(lc.Item); ok {
			return f.String()
		}
		return ""
	}
	if prefix, rest, ok := strings.Cut(id, "."); ok && lc.Kit != "" &&
		(prefix == lc.Kit || strings.HasPrefix(prefix, lc.Kit+"_")) {
		return "kit." + lc.Kit + "." + rest
	}
	return ""
}

func (e *LibraryEvidence) addSource(app string, uses []Use) {
	if e.Sources == nil {
		e.Sources = map[string][]Use{}
	}
	e.Sources[app] = uses
}

func (e *LibraryEvidence) finish(c *coverage, report *Report) {
	for _, target := range c.hosted {
		counts := TargetEvidence{Target: target}
		for _, app := range report.Dogfoods {
			for _, r := range app.Runs {
				if r.Target != target {
					continue
				}
				for _, result := range r.Cases {
					counts.Selected++
					switch result.Status {
					case "pass":
						counts.Passed++
						if result.Profiled {
							counts.Profiled++
						}
					case "skip":
						counts.Skipped++
					case "fail":
						counts.Failed++
					default:
						counts.Other++
					}
				}
			}
		}
		for _, lc := range c.lines {
			if lc.Item.Executable() && slices.Contains(lc.ExecOn, target) {
				counts.Observed++
			}
		}
		e.Targets = append(e.Targets, counts)
	}
	add := func(id string, lc *LineCov) {
		e.Operations = append(e.Operations, OperationEvidence{
			ID: id, Lookup: operationLookup(id, lc), Kit: lc.Kit, References: lc.Refs, Tests: lc.TestRefs, Generated: lc.GenRefs,
			Instrumented: lc.Present, Targets: lc.ExecOn, Cases: lc.Exec, Verdict: lc.Verdict,
		})
	}
	for _, lc := range c.lines {
		add(lc.Item.ID(), lc)
	}
	for _, key := range slices.Sorted(maps.Keys(c.kits)) {
		add(key, c.kits[key])
	}
}

func (e *LibraryEvidence) write(b *strings.Builder) {
	if len(e.Targets) == 0 {
		return
	}
	fmt.Fprint(b, "\n## Application cases\n\nEach selected case has one outcome per target, even when it runs several seeds. The last two columns count passing cases with a readable profile and distinct standard library function declarations with a positive entry count in those cases. A program can pass without writing a profile, for example when the case expects an early process exit.\n\n")
	fmt.Fprint(b, "| Target | Selected | Passed | Failed | Skipped | Other | Passed with profile | Functions observed |\n|---|---:|---:|---:|---:|---:|---:|---:|\n")
	for _, t := range e.Targets {
		fmt.Fprintf(b, "| %s | %d | %d | %d | %d | %d | %d | %d |\n", t.Target, t.Selected, t.Passed, t.Failed, t.Skipped, t.Other, t.Profiled, t.Observed)
	}
	e.writeKits(b)
	fmt.Fprint(b, "\n## Reading the declarations\n\nThe reference tables show up to three examples per cell. The JSON includes all resolved sites, applications and passing cases for each declaration. Application tests and generated code have separate labels. A missing counter leaves execution unknown. Hardware-specific declarations follow the targets of their restricted cases.\n")
}

func (e *LibraryEvidence) writeKits(b *strings.Builder) {
	type usage struct {
		apps                     []string
		direct, tests, generated int
		entered                  map[string]int
	}
	kits := map[string]*usage{}
	for _, op := range e.Operations {
		if op.Kit == "" {
			continue
		}
		k := kits[op.Kit]
		if k == nil {
			k = &usage{entered: map[string]int{}}
			kits[op.Kit] = k
		}
		for _, app := range op.References {
			k.apps = addOnce(k.apps, app)
		}
		if len(op.Tests) > 0 {
			k.tests++
		}
		if len(op.Generated) > 0 {
			k.generated++
		}
		if len(op.References) > 0 {
			k.direct++
			for _, target := range op.Targets {
				k.entered[target]++
			}
		}
	}
	if len(kits) == 0 {
		return
	}
	fmt.Fprint(b, "\n## Kits used by applications\n\nEach row counts distinct items by source of the reference. An item can occur in several columns. The target columns count directly referenced items whose profile symbol was entered by a passing case. Generic instances share their declaration key. Types can be referenced without an executable symbol. The table includes only Kits reached by the source queries.\n\n")
	fmt.Fprint(b, "| Kit | Applications | Direct | Tests | Generated |")
	for _, t := range e.Targets {
		fmt.Fprintf(b, " %s |", t.Target)
	}
	fmt.Fprint(b, "\n|---|---|---:|---:|---:|", strings.Repeat("---:|", len(e.Targets)), "\n")
	for _, name := range slices.Sorted(maps.Keys(kits)) {
		k := kits[name]
		slices.Sort(k.apps)
		fmt.Fprintf(b, "| %s | %s | %d | %d | %d |", cell(name), orDash(cell(strings.Join(k.apps, ", "))), k.direct, k.tests, k.generated)
		for _, t := range e.Targets {
			fmt.Fprintf(b, " %d |", k.entered[t.Target])
		}
		fmt.Fprintln(b)
	}
}
