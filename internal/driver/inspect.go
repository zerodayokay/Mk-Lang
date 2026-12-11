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

	"mk/internal/codegen"
	"mk/internal/mir"
	"mk/internal/mono"
)

type Inspection struct {
	Version   int              `json:"version"`
	Target    string           `json:"target"`
	Optimized bool             `json:"optimized"`
	LTO       bool             `json:"lto"`
	Instances []InstanceReport `json:"instances"`
}
type InstanceReport struct {
	Bin          string        `json:"bin"`
	Item         string        `json:"item"`
	Name         string        `json:"name"`
	Symbol       string        `json:"symbol"`
	Shared       string        `json:"shared_with,omitempty"`
	StaticCalls  int           `json:"mir_direct"`
	DynamicCalls int           `json:"mir_indirect"`
	Dispatch     string        `json:"tail_dispatch,omitempty"`
	Bodies       []MachineBody `json:"bodies,omitempty"`
	Note         string        `json:"note,omitempty"`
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
	report  Inspection
	subject string
	machine bool
}

func Inspect(cfg Config, subject string, machine bool) (Inspection, Result, error) {
	x := &inspection{subject: subject, machine: machine, report: Inspection{Version: 1, Optimized: cfg.Profile.Optimized()}}
	cfg.inspect = x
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
	for i, inst := range in.List {
		it := w.items.Get(inst.Item)
		key := strings.ReplaceAll(it.Key.String(), ":", ".")
		if key != x.subject && !strings.HasSuffix(key, "."+x.subject) && inst.Symbol != x.subject {
			continue
		}
		f := u.Funcs[i]
		row := InstanceReport{Bin: bin, Item: key, Name: inst.Name, Symbol: inst.Symbol}
		if f.Alias > 0 {
			row.Shared = u.Funcs[f.Alias-1].Symbol
			row.Note = "shared implementation"
		}
		if f.Body != nil {
			for _, block := range f.Body.Blocks {
				t := block.Term
				if t.Kind != mir.TermCall && t.Kind != mir.TermTailCall {
					continue
				}
				switch t.Callee.Kind {
				case mir.CallDirect:
					row.StaticCalls++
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
		data, err := exec.Command(tool, "-d", objects[pack]).Output()
		bodies := decodeBodies(data)
		for _, i := range ids {
			row := &x.report.Instances[i]
			if err != nil {
				row.Note = "object disassembly unavailable: " + err.Error()
				continue
			}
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
