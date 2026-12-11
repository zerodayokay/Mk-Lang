// Why: an editor needs to expose the private borrow checker's answer without changing an API.
// What: structured source and destination paths and a proposed export.
// How: project a copy of the positional boundary onto the public flow grammar.

package driver

import (
	"path/filepath"
	"slices"
	"strings"

	"mk/internal/types"
)

type FlowEdge struct {
	Source      string `json:"source"`
	Destination string `json:"destination"`
	Behind      bool   `json:"behind,omitempty"`
	Exclusive   bool   `json:"exclusive,omitempty"`
}

// CheckReplacement validates an editor's proposed text against the current
// session's other buffers. Neither the buffers nor the disk are changed.
func (s *Session) CheckReplacement(path, text string) bool {
	return s.ReplacementImpact(path, text) == ""
}

// ReplacementImpact checks every caller visible to the current root.
func (s *Session) ReplacementImpact(path, text string) string {
	cfg := s.cfg
	cfg.MaxDiags = 0 // Count distinct affected bodies even beyond the display cap.
	ov := overlay{base: cfg.ReadFile, files: map[string]string{filepath.Clean(path): text}}
	cfg.ReadFile = ov.read
	cfg.GenView = false
	ns, err := s.child(cfg)
	if err != nil {
		return err.Error()
	}
	res := ns.Check()
	if !ov.wasRead(filepath.Clean(path)) {
		return "the edited file was outside the checked root"
	}
	if len(res.Report.Diags) > 0 {
		d := res.Report.Diags[0].Diag
		first := ns.pos(d.At.Start, d.At.File).String() + " " + d.Code.String() + " " + d.Message
		seen := map[types.ItemID]bool{}
		var names []string
		for _, row := range res.Report.Diags {
			at := row.Diag.At
			m, fi := ns.moduleOfFile(at.File)
			id := ns.unitAt(m, fi, at.Start)
			if id == types.NoItem || seen[id] {
				continue
			}
			seen[id] = true
			if len(names) < 4 {
				names = append(names, ns.w.items.Get(id).Key.String())
			}
		}
		if len(names) == 0 {
			return first
		}
		if len(seen) > len(names) {
			names = append(names, "...")
		}
		return "Bodies with diagnostics (" + itoaQ(len(seen)) + ") " + strings.Join(names, ", ") + ". " + first
	}
	if ExitStatus(res.Report) != 0 {
		return "the edited root did not check"
	}
	return ""
}

type FlowReport struct {
	Version     int        `json:"version"`
	Mode        string     `json:"mode"`
	Edges       []FlowEdge `json:"edges"`
	Ends        []string   `json:"ends,omitempty"`
	Preview     string     `json:"preview"`
	Wider       string     `json:"wider,omitempty"`
	Limitations []string   `json:"limitations,omitempty"`
}

func (qx *queryIndex) targetName(s *types.Signature, p types.ParamIndex, path []types.FieldStep) string {
	return qx.paramName(s, p) + qx.fieldPath(s, types.Source{Param: p, Path: path})
}
func (qx *queryIndex) intoNames(s *types.Signature, p types.Param) []string {
	var names []string
	for _, t := range p.AllIntoTargets() {
		names = append(names, qx.targetName(s, t.Param, t.Path))
	}
	return names
}
func (qx *queryIndex) storeText(s *types.Signature, x types.Store) string {
	return "*" + qx.paramName(s, x.From) + " into " + qx.targetName(s, x.Into, x.IntoPath)
}

func (qx *queryIndex) fieldAt(t types.TypeID, index uint32) (string, types.TypeID) {
	tab := qx.w.tab
	for t != types.NoType {
		ty := tab.Get(t)
		switch ty.Kind {
		case types.KRef, types.KMut, types.KOptional, types.KErrorUnion:
			t = ty.Elem
			continue
		case types.KNamed:
			if d, ok := qx.w.items.Get(ty.Item).Decl.(*types.StructDecl); ok && int(index) < len(d.Fields) {
				f := d.Fields[index]
				return qx.str(f.Name), f.Type
			}
		case types.KRecord:
			if int(index) < len(ty.Fields) {
				f := ty.Fields[index]
				return qx.str(f.Name), f.Type
			}
		}
		break
	}
	return "?", types.NoType
}

func (qx *queryIndex) boundaryLines(s *types.Signature) []string {
	f := qx.flowReport(qEntry{}, s)
	var out []string
	hasResult := false
	for _, e := range f.Edges {
		if e.Destination == "result" || strings.HasPrefix(e.Destination, "result.") {
			hasResult = true
			out = append(out, e.Destination+" from "+e.Source+" (inferred)")
		} else {
			out = append(out, e.Source+" into "+e.Destination+" (inferred)")
		}
	}
	if !hasResult && len(f.Limitations) == 0 {
		out = append(out, "result holds no loan (inferred)")
	}
	for _, p := range f.Ends {
		out = append(out, "ends "+p+" (inferred)")
	}
	return append(out, f.Limitations...)
}

func (qx *queryIndex) flowReport(e qEntry, s *types.Signature) *FlowReport {
	f := &FlowReport{Version: 1, Mode: "automatic", Edges: []FlowEdge{}}
	if s.Flows.Declared {
		f.Mode = "declared"
	}
	c := *s
	c.Exported = true
	c.Params = slices.Clone(s.Params)
	if !s.Exported && !s.Flows.Declared && s.Boundary != nil {
		f.Mode = "inferred"
		qx.projectBoundary(&c, f)
	} else {
		addSources := func(dst string, srcs []types.Source) {
			for _, x := range srcs {
				f.Edges = append(f.Edges, FlowEdge{Source: qx.targetName(s, x.Param, x.Path), Destination: dst, Behind: x.Behind})
			}
		}
		addSources("result", s.Flows.Sources)
		for _, field := range s.Flows.Fields {
			name, _ := qx.fieldAt(s.Result, field.Field)
			addSources("result."+name, field.Sources)
		}
		for i, p := range s.Params {
			for _, target := range qx.intoNames(s, p) {
				f.Edges = append(f.Edges, FlowEdge{Source: qx.paramName(s, types.ParamIndex(i+1)), Destination: target})
			}
		}
		for _, x := range s.Flows.Stores {
			f.Edges = append(f.Edges, FlowEdge{Source: "*" + qx.paramName(s, x.From), Destination: qx.targetName(s, x.Into, x.IntoPath), Behind: true})
		}
	}
	for _, p := range c.Flows.Ends {
		f.Ends = append(f.Ends, qx.paramName(s, p))
	}
	if e.name != "" {
		f.Preview = qx.sigLine(e.name, &c)
		if len(c.Flows.Fields) > 0 && len(c.Flows.Sources) > 0 {
			c.Flows.Fields = nil
			f.Wider = qx.sigLine(e.name, &c)
		}
	}
	return f
}

func (qx *queryIndex) projectBoundary(c *types.Signature, f *FlowReport) {
	b := c.Boundary
	c.Flows = types.Flows{Ends: slices.Clone(b.MustEndOnSuccess)}
	for i := range c.Params {
		c.Params[i].Into = types.NoParam
		c.Params[i].IntoTargets = nil
	}
	path := func(p types.ParamIndex, indices []uint32) []types.FieldStep {
		t := c.Params[p-1].Type
		var steps []types.FieldStep
		for _, i := range indices {
			_, t = qx.fieldAt(t, i)
			if t == types.NoType {
				f.Limitations = append(f.Limitations, "unresolved field path")
				return nil
			}
			steps = append(steps, types.FieldStep{Field: i, Type: t})
		}
		return steps
	}
	visit := func(pair types.OriginPair, dest string, add func(types.Source)) {
		bits := pair.Shared.Clone()
		bits.Union(pair.Exclusive)
		bits.ForEach(func(id uint32) {
			o := b.Origin(id)
			if o.Param == types.NoParam {
				if o.Kind != types.OriginStaticRO {
					f.Limitations = append(f.Limitations, "non-parameter origin for "+dest)
				}
				return
			}
			src := types.Source{Param: o.Param, Behind: o.Kind != types.OriginHeld, Path: path(o.Param, o.Path)}
			name := qx.targetName(c, src.Param, src.Path)
			if src.Behind && len(src.Path) == 0 {
				name = "*" + name
				if strings.HasPrefix(dest, "result") {
					f.Limitations = append(f.Limitations, "wildcard origin "+name+" widened to its parameter")
				}
			}
			f.Edges = append(f.Edges, FlowEdge{Source: name, Destination: dest, Behind: src.Behind, Exclusive: pair.Exclusive.Has(id)})
			add(src)
		})
	}
	for _, r := range b.Returns {
		dest := "result"
		if !r.Whole {
			name, _ := qx.fieldAt(c.Result, r.Field)
			dest += "." + name
		}
		var srcs []types.Source
		visit(r.OriginPair, dest, func(src types.Source) {
			srcs = append(srcs, src)
			if !slices.ContainsFunc(c.Flows.Sources, func(a types.Source) bool { return a.Param == src.Param && slices.Equal(a.Path, src.Path) }) {
				c.Flows.Sources = append(c.Flows.Sources, src)
			}
		})
		if !r.Whole && len(srcs) > 0 {
			c.Flows.Fields = append(c.Flows.Fields, types.FieldSources{Field: r.Field, Sources: srcs})
		}
	}
	c.Flows.Declared = len(c.Flows.Sources) > 0
	for _, w := range b.Writes {
		steps := path(w.Param, w.Path)
		visit(w.OriginPair, qx.targetName(c, w.Param, steps), func(src types.Source) {
			if src.Behind {
				c.Flows.Stores = append(c.Flows.Stores, types.Store{From: src.Param, Into: w.Param, IntoPath: steps})
			} else {
				p := &c.Params[src.Param-1]
				p.IntoTargets = append(p.IntoTargets, types.IntoTarget{Param: w.Param, Path: steps})
			}
		})
	}
	if !b.WriteGlobal.IsEmpty() {
		f.Limitations = append(f.Limitations, "global write cannot be expressed as a parameter store")
	}
}
