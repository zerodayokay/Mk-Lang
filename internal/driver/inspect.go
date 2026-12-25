// Why: generic instances may share code, disappear after optimization, or retain indirect calls.
// What: an inspection of the instances and native object bodies of a selected function.
// How: observe the actual pre-link packs with LTO off and decode only the relevant objects.
package driver

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"mk/internal/childproc"
	"mk/internal/codegen"
	"mk/internal/mir"
	"mk/internal/mono"
)

type Inspection struct {
	ProfileData string           `json:"profile_data,omitempty"`
	Profile     string           `json:"profile"`
	CPU         string           `json:"cpu"`
	Version     int              `json:"version"`
	Target      string           `json:"target"`
	Optimized   bool             `json:"optimized"`
	LTO         bool             `json:"lto"`
	Instances   []InstanceReport `json:"instances"`
}
type InstanceReport struct {
	Source        string         `json:"source,omitempty"`
	PGO           string         `json:"pgo"`
	EntryCount    uint64         `json:"entry_count"`
	ProfiledSites int            `json:"profiled_sites"`
	Bin           string         `json:"bin"`
	Item          string         `json:"item"`
	Name          string         `json:"name"`
	Symbol        string         `json:"symbol"`
	Shared        string         `json:"shared_with,omitempty"`
	MIROps        uint32         `json:"mir_ops"`
	GenericArgs   int            `json:"generic_args"`
	ConstantArgs  int            `json:"constant_args"`
	Captures      int            `json:"capture_environments"`
	TailCalls     int            `json:"tail_calls"`
	Allocators    []string       `json:"mir_allocators,omitempty"`
	GeneratedBy   string         `json:"generated_by,omitempty"`
	Remarks       []Optimization `json:"remarks,omitempty"`
	StaticCalls   int            `json:"mir_direct"`
	DynamicCalls  int            `json:"mir_indirect"`
	Dispatch      string         `json:"tail_dispatch,omitempty"`
	Bodies        []MachineBody  `json:"bodies,omitempty"`
	Note          string         `json:"note,omitempty"`
}
type MachineBody struct {
	Symbol          string `json:"symbol"`
	Bytes           int    `json:"bytes"`
	Instructions    int    `json:"instructions"`
	Indirect        int    `json:"indirect_calls"`
	IndirectJumps   int    `json:"indirect_jumps"`
	VectorRegisters int    `json:"vector_register_instructions"`
	Digest          string `json:"sha256"`
}
type inspection struct {
	selected map[string]bool
	report   Inspection
	subject  string
	machine  bool
}

func Inspect(cfg Config, subject string, machine bool) (Inspection, Result, error) {
	return inspect(cfg, subject, machine, nil)
}

func inspect(cfg Config, subject string, machine bool, selected map[string]bool) (Inspection, Result, error) {
	x := &inspection{selected: selected, subject: subject, machine: machine, report: Inspection{Version: 1, Optimized: cfg.Profile.Optimized()}}
	cfg.inspect = x
	if machine {
		cfg.NoCache = true
	}
	x.report.Profile = cfg.Profile.String()
	cfg.LTOOff = true
	cfg.GenView = false
	s, err := NewSession(cfg)
	if err != nil {
		return Inspection{}, Result{}, err
	}
	x.report.Target = s.cfg.Target.Name
	dir, err := os.MkdirTemp("", "mk-inspect-")
	if err != nil {
		return Inspection{}, Result{}, err
	}
	defer os.RemoveAll(dir)
	res, _, err := s.Build(dir)
	return x.report, res, err
}

func (x *inspection) collect(w *world, bin string, in *mono.Instances, u *codegen.Unit, cfg codegen.Config, objects []string, clang string) {
	packs := map[int][]int{}
	x.report.CPU = cfg.CPU
	if cfg.PGO != nil {
		x.report.ProfileData = w.cfg.PGOFile
		if x.report.ProfileData == "" {
			x.report.ProfileData = DefaultProfile
		}
	}
	qx := &queryIndex{w: w}
	names := map[string]string{}
	for _, inst := range in.List {
		names[inst.Symbol] = inst.Name
	}
	for i, inst := range in.List {
		it := w.items.Get(inst.Item)
		key := strings.ReplaceAll(it.Key.String(), ":", ".")
		if x.selected != nil && !x.selected[key] {
			continue
		}
		if x.subject != "*" && !strings.HasPrefix(key, x.subject+".") && !strings.Contains(key, "."+x.subject+".") && key != x.subject && !strings.HasSuffix(key, "."+x.subject) && inst.Symbol != x.subject {
			continue
		}
		f := u.Funcs[i]
		row := InstanceReport{MIROps: inst.Ops, GenericArgs: inst.Generics, ConstantArgs: len(inst.Args) - inst.Generics, Bin: bin, Item: key, Name: inst.Name, Symbol: inst.Symbol}
		if it.Span.File.IsValid() {
			row.Source = w.sm.Position(it.Span.StartPos()).String()
		}
		row.PGO, row.EntryCount, row.ProfiledSites = codegen.ProfileDecision(u, i, cgEnv{w}, cfg)
		if it.Origin != nil {
			row.GeneratedBy = it.Origin.GenRun.String()
		}
		if f.Alias > 0 {
			row.Shared = u.Funcs[f.Alias-1].Symbol
			row.Note = "shared implementation"
		}
		if f.Body != nil {
			if sig := qx.funcSig(inst.Item); sig != nil {
				row.Captures = max(0, int(f.Body.ParamCount)-len(sig.Params))
			}
			for _, block := range f.Body.Blocks {
				t := block.Term
				if t.Kind != mir.TermCall && t.Kind != mir.TermTailCall {
					continue
				}
				if t.Kind == mir.TermTailCall {
					row.TailCalls++
				}
				switch t.Callee.Kind {
				case mir.CallDirect:
					if qx.assertHook(t.Callee.Fn.Item) {
						continue
					}
					row.StaticCalls++
					if qx.allocRoot(t.Callee.Fn.Item) {
						at, _ := qx.at(f.Body, t.Span)
						row.Allocators = append(row.Allocators, qx.name(t.Callee.Fn.Item)+" at "+at)
					}
				case mir.CallValue, mir.CallInterface:
					row.DynamicCalls++
				}
			}
			if x.machine && f.Pack >= 0 && f.Pack < len(objects) {
				row.Dispatch = codegen.TailDispatch(u, i, cgEnv{w}, cfg)
				packs[f.Pack] = append(packs[f.Pack], len(x.report.Instances))
			}
		} else if row.Shared == "" {
			row.Note = "external or intrinsic"
		}
		x.report.Instances = append(x.report.Instances, row)
	}
	tool := filepath.Join(filepath.Dir(clang), "llvm-objdump"+filepath.Ext(clang))
	for pack, ids := range packs {
		remarks, remarkErr := readOptimizations(objects[pack]+".remarks", names)
		data, err := childproc.Output(exec.Command(tool, "-d", objects[pack]))
		bodies := decodeBodies(data)
		for _, i := range ids {
			row := &x.report.Instances[i]
			if err != nil {
				row.Note = "object disassembly unavailable: " + err.Error()
				continue
			}
			if remarkErr != nil {
				row.Note = "optimization record unavailable: " + remarkErr.Error()
			}
			row.Remarks = append(row.Remarks, remarks[row.Symbol]...)
			row.Remarks = append(row.Remarks, remarks[row.Symbol+"$pnone"]...)
			for _, body := range bodies {
				if body.Symbol == row.Symbol || strings.HasPrefix(body.Symbol, row.Symbol+"$") || strings.HasPrefix(body.Symbol, row.Symbol+".llvm.") {
					row.Bodies = append(row.Bodies, body)
				}
			}
			if len(row.Bodies) == 0 {
				row.Note = "no separate object symbol found"
			}
		}
	}
}

// Count encoded instructions, excluding trailing alignment nops. Hash the
// unrelocated instruction bytes so comparisons concern this object alone.
func decodeBodies(data []byte) []MachineBody {
	var out []MachineBody
	var b MachineBody
	var code, padding []byte
	pads := 0
	finish := func() {
		if len(code) > 0 && b.Symbol != "" {
			b.Bytes = len(code)
			b.Digest = fmt.Sprintf("%x", sha256.Sum256(code))
			out = append(out, b)
		}
		b = MachineBody{}
		code = nil
		padding = nil
		pads = 0
	}
	for _, raw := range bytes.Split(data, []byte{'\n'}) {
		line := strings.TrimSpace(string(raw))
		if strings.HasSuffix(line, ">:") {
			finish()
			_, sym, _ := strings.Cut(line, "<")
			b.Symbol = strings.TrimSuffix(sym, ">:")
			continue
		}
		if b.Symbol == "" {
			continue
		}
		_, tail, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		fields := strings.Fields(tail)
		var encoded []byte
		for len(fields) > 0 {
			word := fields[0]
			if len(word) != 2 && len(word) != 8 {
				break
			}
			op, err := hex.DecodeString(word)
			if err != nil {
				break
			}
			encoded = append(encoded, op...)
			fields = fields[1:]
		}
		if len(fields) == 0 || len(encoded) == 0 {
			continue
		}
		op := fields[0]
		if strings.HasPrefix(op, "nop") {
			padding = append(padding, encoded...)
			pads++
			continue
		}
		code = append(code, padding...)
		code = append(code, encoded...)
		b.Instructions += pads + 1
		pads = 0
		padding = nil
		if op == "blr" || strings.HasPrefix(op, "call") && strings.Contains(tail, "*") {
			b.Indirect++
		}
		if op == "br" || strings.HasPrefix(op, "jmp") && strings.Contains(tail, "*") {
			b.IndirectJumps++
		}
		if strings.Contains(tail, "%xmm") || strings.Contains(tail, "%ymm") || strings.Contains(tail, "%zmm") {
			b.VectorRegisters++
		}
	}
	finish()
	return out
}
